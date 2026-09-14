import 'dart:developer' as developer;

import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_timezone/flutter_timezone.dart';
import 'package:lectra/features/subjects/model.dart';
import 'package:lectra/features/timetable/model.dart';
import 'package:timezone/data/latest_all.dart' as tz_data;
import 'package:timezone/timezone.dart' as tz;

/// Which of the four reminders a scheduled notification represents,
/// relative to a single class occurrence.
enum ClassReminderType {
  /// 5 minutes before the class starts.
  before,

  /// 5 minutes after the class starts.
  duringStart,

  /// 5 minutes after the class ends — first "mark attendance" nudge.
  afterEnd,

  /// A follow-up nudge a few hours after the class ended, only
  /// meaningful if attendance still hasn't been marked. This is
  /// scheduled unconditionally along with the others, but is
  /// proactively cancelled by [NotificationService.cancelFollowUpsFor]
  /// as soon as the user marks attendance for that occurrence — see
  /// that method's doc comment for why it works this way instead of
  /// checking a condition at fire-time.
  followUp,
}

extension on ClassReminderType {
  int get typeIndex => switch (this) {
        ClassReminderType.before => 0,
        ClassReminderType.duringStart => 1,
        ClassReminderType.afterEnd => 2,
        ClassReminderType.followUp => 3,
      };
}

/// Wraps `flutter_local_notifications` to schedule the four
/// class-reminder notifications the app sends around every lecture
/// occurrence:
///
///  1. 5 minutes before the class starts.
///  2. 5 minutes after the class starts.
///  3. 5 minutes after the class ends (first attendance nudge).
///  4. [followUpDelay] after the class ends, if attendance is still
///     unmarked by then.
///
/// Local notifications can't run app logic at fire-time to check "is
/// attendance marked yet?" — there's no hook for that without a
/// background isolate. Instead, all four are scheduled up front for
/// every upcoming occurrence in the next [lookaheadDays] days, using
/// notification IDs that are deterministic functions of
/// (lecture slot id, occurrence date, reminder type). As soon as the
/// user marks attendance for a given subject/date,
/// [cancelFollowUpsFor] cancels *only* that occurrence's follow-up
/// notification by recomputing the same ID — leaving the reminder
/// scheduled for every other (still-unmarked) occurrence untouched.
class NotificationService {
  NotificationService._();

  static final NotificationService instance = NotificationService._();

  static const String _channelId = 'class_reminders';
  static const String _channelName = 'Class reminders';
  static const String _channelDescription =
      'Reminders before, during, and after your scheduled classes.';

  /// How far ahead to keep notifications scheduled. Re-synced every
  /// time the schedule changes or the app starts, so this is really
  /// just "how much buffer to keep queued" rather than a hard limit.
  static const int lookaheadDays = 14;

  /// How long after a class ends to send the "did you forget to mark
  /// attendance?" follow-up, if it's still unmarked by then.
  static const Duration followUpDelay = Duration(hours: 3);

  final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();

  bool _initialized = false;

  /// Whether exact-time alarm scheduling is actually available.
  ///
  /// On Android 12+ this requires a separate, user-grantable
  /// permission (`SCHEDULE_EXACT_ALARM`/`USE_EXACT_ALARM`). If it's
  /// not granted, asking `flutter_local_notifications` to schedule
  /// with [AndroidScheduleMode.exactAllowWhileIdle] anyway throws at
  /// schedule time. We check the actual grant result up front and
  /// fall back to inexact scheduling instead of crashing/silently
  /// dropping every reminder — a class reminder a few minutes off is
  /// far better than no reminder at all.
  bool _canScheduleExact = false;

  /// Convenience for logging scheduling failures without crashing the
  /// app — a missed reminder shouldn't take down the UI.
  void logNotificationError(Object error, StackTrace stackTrace) {
    developer.log(
      'NotificationService error',
      name: 'NotificationService',
      error: error,
      stackTrace: stackTrace,
      level: 1000, // SEVERE
    );

    // developer.log is safe to call in release builds too (it feeds
    // into `flutter logs`/DevTools/crash-reporting hooks rather than
    // stdout), unlike debugPrint which is stripped in profile/release
    // builds. Gating this behind kDebugMode — as a previous version
    // of this method did — meant every scheduling failure in a
    // released APK (which is how this app ships) vanished with zero
    // trace, so a permission problem could silently zero out every
    // reminder with no way to diagnose it after the fact.
    if (kDebugMode) {
      debugPrint('NotificationService error: $error\n$stackTrace');
    }
  }

  /// Called with a subject id when the user taps a class-reminder
  /// notification. Deliberately a plain callback rather than this
  /// service importing `AppRouter` directly and navigating itself:
  /// `AppRouter` pulls in `SubjectDetailScreen`, which pulls in the
  /// attendance controller, which needs to call into this very
  /// service to cancel follow-up reminders — importing the router
  /// from here would close that into an import cycle. Set from
  /// [lib/app.dart], which already sits above both.
  void Function(int subjectId)? onTapSubject;

  /// Fixed reference date used to derive compact, stable per-day
  /// integers for notification IDs. Any fixed date works; this one
  /// just keeps the resulting numbers small.
  static final DateTime _idEpoch = DateTime(2024, 1, 1);

  Future<void> initialize() async {
    if (_initialized) return;

    tz_data.initializeTimeZones();
    await _configureLocalTimeZone();

    const androidSettings =
        AndroidInitializationSettings('@mipmap/ic_launcher');
    const iosSettings = DarwinInitializationSettings(
      requestAlertPermission: false,
      requestBadgePermission: false,
      requestSoundPermission: false,
    );

    await _plugin.initialize(
      settings: const InitializationSettings(
        android: androidSettings,
        iOS: iosSettings,
      ),
      onDidReceiveNotificationResponse: _onNotificationTapped,
    );

    const androidChannel = AndroidNotificationChannel(
      _channelId,
      _channelName,
      description: _channelDescription,
      importance: Importance.high,
    );
    final androidPlugin = _plugin.resolvePlatformSpecificImplementation
        AndroidFlutterLocalNotificationsPlugin>();
    await androidPlugin?.createNotificationChannel(androidChannel);

    await _requestPermissions();

    _initialized = true;
  }

  /// Reads the device's actual IANA timezone name and points the
  /// `timezone` package's notion of "local" at it.
  ///
  /// Without this, `tz.local` defaults to UTC, and every
  /// [tz.TZDateTime.from] call below silently treats a wall-clock
  /// time like "2:00 PM" as 2:00 PM *UTC* rather than 2:00 PM in the
  /// device's real timezone — shifting every reminder by the local
  /// UTC offset (multiple hours for most users) instead of firing at
  /// the intended time.
  Future<void> _configureLocalTimeZone() async {
    try {
      final locationName = await FlutterTimezone.getLocalTimezone();
      tz.setLocalLocation(tz.getLocation(locationName));
    } catch (error, stackTrace) {
      // If the platform lookup fails for some reason, fall back to
      // UTC rather than crashing initialization — reminders will be
      // off by the device's UTC offset, but the app still functions
      // and this is logged so it's visible instead of silent.
      logNotificationError(error, stackTrace);
    }
  }

  Future<void> _requestPermissions() async {
    final androidPlugin = _plugin.resolvePlatformSpecificImplementation
        AndroidFlutterLocalNotificationsPlugin>();

    final notificationsGranted =
        await androidPlugin?.requestNotificationsPermission();
    if (notificationsGranted == false) {
      logNotificationError(
        StateError(
          'POST_NOTIFICATIONS permission denied — class reminders will '
          'not be shown until the user enables notifications for this '
          'app in system settings.',
        ),
        StackTrace.current,
      );
    }

    // Exact-time scheduling on Android 12+ needs this separate
    // permission; without it, `zonedSchedule` throws instead of
    // silently degrading, so we record whether it was actually
    // granted and use that to choose a schedule mode below rather
    // than assuming success.
    final exactAlarmsGranted =
        await androidPlugin?.requestExactAlarmsPermission();
    _canScheduleExact = exactAlarmsGranted ?? false;
    if (!_canScheduleExact) {
      logNotificationError(
        StateError(
          'Exact alarm permission not granted — falling back to '
          'inexact scheduling, so class reminders may arrive a little '
          'early or late.',
        ),
        StackTrace.current,
      );
    }

    final iosPlugin = _plugin.resolvePlatformSpecificImplementation
        IOSFlutterLocalNotificationsPlugin>();
    final iosGranted = await iosPlugin?.requestPermissions(
      alert: true,
      badge: true,
      sound: true,
    );
    if (iosGranted == false) {
      logNotificationError(
        StateError(
          'iOS notification permission denied — class reminders will '
          'not be shown until the user enables notifications for this '
          'app in Settings.',
        ),
        StackTrace.current,
      );
    }
  }

  static void _onNotificationTapped(NotificationResponse response) {
    final subjectId = int.tryParse(response.payload ?? '');
    if (subjectId == null) return;
    instance.onTapSubject?.call(subjectId);
  }

  /// Recomputes every upcoming occurrence for [entries] over the next
  /// [lookaheadDays] and (re)schedules all four reminders for each
  /// one. Cancels everything first, so this is safe to call any time
  /// the schedule, a subject, or a subject's color/name changes — it
  /// never leaves stale reminders behind for removed classes.
  ///
  /// Each occurrence's scheduling is individually try/caught: if one
  /// occurrence fails (e.g. a transient platform error), the rest of
  /// the sync still proceeds instead of aborting partway through and
  /// leaving everything after the failure point unscheduled — since
  /// `cancelAll()` has already run, an uncaught exception here would
  /// otherwise wipe existing reminders without replacing them.
  Future<void> syncSchedule({
    required List<TimetableEntryItem> entries,
    required Map<int, SubjectItem> subjectsById,
  }) async {
    if (!_initialized) return;

    await _plugin.cancelAll();

    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);

    for (final entry in entries) {
      for (var offset = 0; offset < lookaheadDays; offset++) {
        final occurrenceDay = today.add(Duration(days: offset));
        if (occurrenceDay.weekday != entry.dayOfWeek) continue;

        final subject = subjectsById[entry.subjectId];
        final subjectName = subject?.displayName ?? entry.subjectName;

        final startTime = _atMinutes(occurrenceDay, entry.startMinutes);
        final endTime = _atMinutes(occurrenceDay, entry.endMinutes);

        try {
          await _scheduleIfFuture(
            type: ClassReminderType.before,
            entry: entry,
            occurrenceDay: occurrenceDay,
            fireAt: startTime.subtract(const Duration(minutes: 5)),
            now: now,
            title: 'Upcoming class',
            body: '$subjectName starts in 5 minutes'
                '${entry.room.isNotEmpty ? ' • ${entry.room}' : ''}.',
          );

          await _scheduleIfFuture(
            type: ClassReminderType.duringStart,
            entry: entry,
            occurrenceDay: occurrenceDay,
            fireAt: startTime.add(const Duration(minutes: 5)),
            now: now,
            title: '$subjectName has started',
            body: "Hope it's going well — don't forget to mark "
                'attendance once it wraps up.',
          );

          await _scheduleIfFuture(
            type: ClassReminderType.afterEnd,
            entry: entry,
            occurrenceDay: occurrenceDay,
            fireAt: endTime.add(const Duration(minutes: 5)),
            now: now,
            title: 'Mark your attendance',
            body: '$subjectName just ended — tap to mark whether you '
                'attended.',
          );

          await _scheduleIfFuture(
            type: ClassReminderType.followUp,
            entry: entry,
            occurrenceDay: occurrenceDay,
            fireAt: endTime.add(followUpDelay),
            now: now,
            title: "Still haven't marked attendance?",
            body: "You haven't marked attendance for $subjectName today "
                'yet — tap to do it now.',
          );
        } catch (error, stackTrace) {
          logNotificationError(error, stackTrace);
          // Continue with the next occurrence/entry rather than
          // letting one failure cut the whole sync short.
        }
      }
    }
  }

  Future<void> _scheduleIfFuture({
    required ClassReminderType type,
    required TimetableEntryItem entry,
    required DateTime occurrenceDay,
    required DateTime fireAt,
    required DateTime now,
    required String title,
    required String body,
  }) async {
    if (!fireAt.isAfter(now)) return;

    final id = _notificationId(
      slotId: entry.id,
      occurrenceDay: occurrenceDay,
      type: type,
    );

    await _plugin.zonedSchedule(
      id: id,
      title: title,
      body: body,
      scheduledDate: tz.TZDateTime.from(fireAt, tz.local),
      notificationDetails: const NotificationDetails(
        android: AndroidNotificationDetails(
          _channelId,
          _channelName,
          channelDescription: _channelDescription,
          importance: Importance.high,
          priority: Priority.high,
        ),
        iOS: DarwinNotificationDetails(),
      ),
      // Only ask for exact timing if the permission for it was
      // actually granted (see [_requestPermissions]); otherwise this
      // call throws on Android 12+ instead of scheduling anything.
      // Inexact scheduling still fires — just with a small,
      // OS-determined delay — which is far better than nothing.
      androidScheduleMode: _canScheduleExact
          ? AndroidScheduleMode.exactAllowWhileIdle
          : AndroidScheduleMode.inexactAllowWhileIdle,
      payload: '${entry.subjectId}',
    );
  }

  /// Cancels only the [ClassReminderType.followUp] reminder for the
  /// given subject's occurrence(s) on [date] — called right after the
  /// user marks attendance so they don't get nagged about a class
  /// they've already checked in for. Any other occurrence (past or
  /// future, marked or not) is untouched.
  Future<void> cancelFollowUpsFor({
    required int subjectId,
    required DateTime date,
    required List<TimetableEntryItem> entries,
  }) async {
    if (!_initialized) return;

    final occurrenceDay = DateTime(date.year, date.month, date.day);
    final matchingSlots = entries.where(
      (e) => e.subjectId == subjectId && e.dayOfWeek == occurrenceDay.weekday,
    );

    for (final entry in matchingSlots) {
      final id = _notificationId(
        slotId: entry.id,
        occurrenceDay: occurrenceDay,
        type: ClassReminderType.followUp,
      );
      await _plugin.cancel(id: id);
    }
  }

  DateTime _atMinutes(DateTime day, int minutes) {
    return DateTime(day.year, day.month, day.day, minutes ~/ 60, minutes % 60);
  }

  /// Deterministic notification ID for one (lecture slot, occurrence
  /// date, reminder type) triple. Kept well within the platform's
  /// 32-bit notification ID range for any realistic slot count.
  int _notificationId({
    required int slotId,
    required DateTime occurrenceDay,
    required ClassReminderType type,
  }) {
    final epochDay = occurrenceDay.difference(_idEpoch).inDays;
    return slotId * 1000000 + epochDay * 10 + type.typeIndex;
  }
}