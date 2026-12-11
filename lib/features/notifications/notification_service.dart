import 'dart:developer' as developer;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_timezone/flutter_timezone.dart';
import 'package:lectra/features/notifications/notification_background.dart';
import 'package:lectra/features/notifications/notification_constants.dart';
import 'package:lectra/features/notifications/reminder_planner.dart';
import 'package:lectra/features/timetable/model.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:timezone/data/latest_all.dart' as tz_data;
import 'package:timezone/timezone.dart' as tz;

/// What the user has currently allowed, for the Settings screen.
class ReminderPermissionState {
  const ReminderPermissionState({
    required this.notificationsEnabled,
    required this.exactAlarmsAllowed,
  });

  /// Notifications are allowed for the app (Android 13+ runtime
  /// permission, or the per-app switch on older versions).
  final bool notificationsEnabled;

  /// Reminders can fire at the exact minute. If false they still
  /// arrive, but Android may delay them by a few minutes.
  final bool exactAlarmsAllowed;
}

/// Schedules and manages the two class reminders:
///
///  1. 5 minutes **before** a class starts (informational).
///  2. 5 minutes **after** a class ends, with Present / Absent /
///     Cancelled buttons that record attendance without opening the
///     app (handled by [reminderActionBackgroundHandler]).
///
/// What to schedule is decided by [planReminders]; this class only
/// talks to the platform.
class NotificationService {
  NotificationService._();

  static final NotificationService instance = NotificationService._();

  /// Native channel in `MainActivity.kt` for opening system settings
  /// screens that `flutter_local_notifications` can't open itself.
  static const MethodChannel _settingsChannel =
      MethodChannel('lectra/system_settings');

  static const String _askedForPermissionKey =
      'notifications.asked_for_permission';

  final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();

  bool _initialized = false;
  bool _canScheduleExact = true;
  DateTime? _lastSyncAt;

  /// Syncs are queued so two quick schedule changes can never
  /// interleave their cancel/re-schedule steps.
  Future<void> _syncQueue = Future<void>.value();

  /// Called with a subject id when the user taps the body of a
  /// reminder. A plain callback (set from `lib/app.dart`) rather than
  /// navigating from here, because the router imports screens that
  /// import the attendance controller, which imports this service.
  void Function(int subjectId)? onTapSubject;
  int? _pendingTapSubjectId;

  void logNotificationError(Object error, StackTrace stackTrace) {
    developer.log(
      'NotificationService error',
      name: 'NotificationService',
      error: error,
      stackTrace: stackTrace,
      level: 1000,
    );
    if (kDebugMode) {
      debugPrint('NotificationService error: $error\n$stackTrace');
    }
  }

  // ---------------------------------------------------------------
  // Setup
  // ---------------------------------------------------------------

  /// Prepares the plugin and notification channels. Deliberately does
  /// **not** ask for permission: that is requested from the UI after
  /// the first frame (see [requestPermissionOnFirstRun]), where the
  /// system dialog can actually be shown. Never throws, so a platform
  /// problem can't prevent the app from starting.
  Future<void> initialize() async {
    if (_initialized) return;

    try {
      tz_data.initializeTimeZones();
      await _configureLocalTimeZone();

      await _plugin.initialize(
        settings: const InitializationSettings(
          android: AndroidInitializationSettings(ReminderChannels.smallIcon),
          iOS: DarwinInitializationSettings(
            requestAlertPermission: false,
            requestBadgePermission: false,
            requestSoundPermission: false,
          ),
        ),
        onDidReceiveNotificationResponse: _onNotificationResponse,
        onDidReceiveBackgroundNotificationResponse:
            reminderActionBackgroundHandler,
      );

      final android = _android;
      await android?.createNotificationChannel(
        const AndroidNotificationChannel(
          ReminderChannels.remindersId,
          ReminderChannels.remindersName,
          description: ReminderChannels.remindersDescription,
          importance: Importance.high,
        ),
      );
      await android?.createNotificationChannel(
        const AndroidNotificationChannel(
          ReminderChannels.confirmationsId,
          ReminderChannels.confirmationsName,
          description: ReminderChannels.confirmationsDescription,
          importance: Importance.low,
        ),
      );

      _initialized = true;
    } catch (error, stackTrace) {
      logNotificationError(error, stackTrace);
    }
  }

  AndroidFlutterLocalNotificationsPlugin? get _android =>
      _plugin.resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin>();

  IOSFlutterLocalNotificationsPlugin? get _ios =>
      _plugin.resolvePlatformSpecificImplementation<
          IOSFlutterLocalNotificationsPlugin>();

  /// Points the `timezone` package at the device's real timezone.
  /// Without this `tz.local` is UTC and every reminder would fire
  /// shifted by the device's UTC offset.
  Future<void> _configureLocalTimeZone() async {
    try {
      final name = await FlutterTimezone.getLocalTimezone();
      tz.setLocalLocation(tz.getLocation(name));
      return;
    } catch (error, stackTrace) {
      logNotificationError(error, stackTrace);
    }

    // Fallback: pick any known zone with the device's current UTC
    // offset, which is far closer to right than UTC.
    final now = DateTime.now();
    final offsetMs = now.timeZoneOffset.inMilliseconds;
    final nowMs = now.millisecondsSinceEpoch;
    for (final location in tz.timeZoneDatabase.locations.values) {
      if (location.timeZone(nowMs).offset == offsetMs) {
        tz.setLocalLocation(location);
        return;
      }
    }
  }

  // ---------------------------------------------------------------
  // Permissions
  // ---------------------------------------------------------------

  Future<ReminderPermissionState> permissionState() async {
    if (!_initialized) {
      return const ReminderPermissionState(
        notificationsEnabled: false,
        exactAlarmsAllowed: false,
      );
    }
    try {
      final android = _android;
      if (android != null) {
        return ReminderPermissionState(
          notificationsEnabled: await android.areNotificationsEnabled() ?? false,
          exactAlarmsAllowed:
              await android.canScheduleExactNotifications() ?? false,
        );
      }
      final options = await _ios?.checkPermissions();
      return ReminderPermissionState(
        notificationsEnabled: options?.isEnabled ?? false,
        exactAlarmsAllowed: true,
      );
    } catch (error, stackTrace) {
      logNotificationError(error, stackTrace);
      return const ReminderPermissionState(
        notificationsEnabled: false,
        exactAlarmsAllowed: false,
      );
    }
  }

  /// Asks for notification permission once per install, as soon as the
  /// UI is on screen. Returns true if the user's answer changed what
  /// is allowed, so the caller knows to re-sync the schedule.
  ///
  /// Android 13+ shows a system dialog; older versions already have
  /// notifications on, so nothing is shown. After the user has denied
  /// the dialog twice Android stops showing it, which is why Settings
  /// offers [enableNotifications] as a way back.
  Future<bool> requestPermissionOnFirstRun() async {
    if (!_initialized) return false;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool(_askedForPermissionKey) ?? false) return false;

      final before = (await permissionState()).notificationsEnabled;
      if (!before) await _requestNotificationPermission();
      await prefs.setBool(_askedForPermissionKey, true);

      final after = (await permissionState()).notificationsEnabled;
      return after != before;
    } catch (error, stackTrace) {
      logNotificationError(error, stackTrace);
      return false;
    }
  }

  /// Settings "Enable" button: tries the system dialog first and, if
  /// Android won't show it (denied before), opens the app's system
  /// notification settings so the user can switch it on there.
  Future<void> enableNotifications() async {
    if (!_initialized) return;
    try {
      await _requestNotificationPermission();
      final state = await permissionState();
      if (!state.notificationsEnabled) {
        await openNotificationSettings();
      }
    } catch (error, stackTrace) {
      logNotificationError(error, stackTrace);
    }
  }

  /// Opens the "Alarms & reminders" screen so reminders can fire on
  /// the exact minute.
  Future<void> requestExactAlarmPermission() async {
    try {
      await _android?.requestExactAlarmsPermission();
    } catch (error, stackTrace) {
      logNotificationError(error, stackTrace);
    }
  }

  Future<void> openNotificationSettings() async {
    try {
      await _settingsChannel.invokeMethod<bool>('openNotificationSettings');
    } catch (error, stackTrace) {
      logNotificationError(error, stackTrace);
    }
  }

  Future<bool> _requestNotificationPermission() async {
    final android = _android;
    if (android != null) {
      return await android.requestNotificationsPermission() ?? false;
    }
    return await _ios?.requestPermissions(
          alert: true,
          badge: true,
          sound: true,
        ) ??
        false;
  }

  // ---------------------------------------------------------------
  // Taps
  // ---------------------------------------------------------------

  /// Runs when the *body* of a reminder is tapped while the app
  /// process is alive. (Taps on the action buttons go to
  /// [reminderActionBackgroundHandler] instead.)
  static void _onNotificationResponse(NotificationResponse response) {
    final payload = ReminderPayload.tryParse(response.payload);
    if (payload == null || payload.isTest || payload.subjectId < 0) return;
    instance._openSubject(payload.subjectId);
  }

  void _openSubject(int subjectId) {
    final callback = onTapSubject;
    if (callback != null) {
      callback(subjectId);
    } else {
      // The UI isn't ready yet (cold start); app.dart collects it.
      _pendingTapSubjectId = subjectId;
    }
  }

  /// Subject to open because a reminder launched the app from a
  /// terminated state, if any. Consumed once.
  Future<int?> takeLaunchSubjectId() async {
    final pending = _pendingTapSubjectId;
    if (pending != null) {
      _pendingTapSubjectId = null;
      return pending;
    }
    if (!_initialized) return null;
    try {
      final details = await _plugin.getNotificationAppLaunchDetails();
      if (details?.didNotificationLaunchApp != true) return null;
      final payload =
          ReminderPayload.tryParse(details?.notificationResponse?.payload);
      if (payload == null || payload.isTest || payload.subjectId < 0) {
        return null;
      }
      return payload.subjectId;
    } catch (error, stackTrace) {
      logNotificationError(error, stackTrace);
      return null;
    }
  }

  // ---------------------------------------------------------------
  // Scheduling
  // ---------------------------------------------------------------

  /// True when the queued reminders are old enough that the app
  /// should rebuild them (keeps the lookahead window rolling forward
  /// if the app stays alive for a long time).
  bool get isScheduleStale {
    final last = _lastSyncAt;
    return last == null ||
        DateTime.now().difference(last) > const Duration(hours: 6);
  }

  /// Rebuilds the queue of pending reminders from [entries].
  ///
  /// [loadMarkedKeys] is called at the last moment (inside the queue)
  /// so the "already marked" check sees fresh data. Pending reminders
  /// are replaced; a reminder already sitting in the notification
  /// shade is left alone.
  Future<void> syncSchedule({
    required List<TimetableEntryItem> entries,
    required Map<int, String> subjectNames,
    required Future<Set<String>> Function() loadMarkedKeys,
  }) {
    final job = _syncQueue.then((_) async {
      if (!_initialized) return;

      final markedKeys = await loadMarkedKeys();
      final reminders = planReminders(
        entries: entries,
        subjectNames: subjectNames,
        markedKeys: markedKeys,
        now: DateTime.now(),
      );

      // Exact timing needs a permission the user can revoke, and
      // asking for it when it's missing throws — so check right now
      // and fall back to "inexact" (a few minutes' slack) instead of
      // dropping every reminder.
      _canScheduleExact =
          await _android?.canScheduleExactNotifications() ?? true;

      // Only pending alarms: `cancelAll()` would also dismiss an
      // attendance prompt the user hasn't answered yet.
      await _plugin.cancelAllPendingNotifications();

      for (final reminder in reminders) {
        try {
          await _schedule(reminder);
        } catch (error, stackTrace) {
          // One bad reminder must not stop the rest being scheduled.
          logNotificationError(error, stackTrace);
        }
      }
      _lastSyncAt = DateTime.now();
    }).catchError((Object error, StackTrace stackTrace) {
      logNotificationError(error, stackTrace);
    });
    _syncQueue = job;
    return job;
  }

  Future<void> _schedule(PlannedReminder reminder) {
    final isAttendancePrompt = reminder.type == ReminderType.afterEnd;

    return _plugin.zonedSchedule(
      id: reminder.id,
      title: reminder.title,
      body: reminder.body,
      scheduledDate: tz.TZDateTime.from(reminder.fireAt, tz.local),
      notificationDetails: _detailsFor(withActions: isAttendancePrompt),
      androidScheduleMode: _canScheduleExact
          ? AndroidScheduleMode.exactAllowWhileIdle
          : AndroidScheduleMode.inexactAllowWhileIdle,
      payload: reminder.payload,
    );
  }

  NotificationDetails _detailsFor({required bool withActions}) {
    return NotificationDetails(
      android: AndroidNotificationDetails(
        ReminderChannels.remindersId,
        ReminderChannels.remindersName,
        channelDescription: ReminderChannels.remindersDescription,
        icon: ReminderChannels.smallIcon,
        importance: Importance.high,
        priority: Priority.high,
        category: AndroidNotificationCategory.reminder,
        actions: withActions
            ? const <AndroidNotificationAction>[
                // showsUserInterface: false => the app does not open;
                // the press is handled in the background isolate.
                AndroidNotificationAction(
                  ReminderActions.markPresent,
                  'Present',
                  showsUserInterface: false,
                  cancelNotification: true,
                ),
                AndroidNotificationAction(
                  ReminderActions.markAbsent,
                  'Absent',
                  showsUserInterface: false,
                  cancelNotification: true,
                ),
                AndroidNotificationAction(
                  ReminderActions.markCancelled,
                  'Cancelled',
                  showsUserInterface: false,
                  cancelNotification: true,
                ),
              ]
            : null,
      ),
      iOS: const DarwinNotificationDetails(),
    );
  }

  /// Removes the pending (and any on-screen) attendance prompt for a
  /// subject's classes on [date]. Called right after attendance is
  /// marked inside the app so the user isn't asked again.
  Future<void> cancelAttendancePromptsFor({
    required int subjectId,
    required DateTime date,
    required List<TimetableEntryItem> entries,
  }) async {
    if (!_initialized) return;
    final day = DateTime(date.year, date.month, date.day);
    try {
      for (final entry in entries) {
        if (entry.subjectId != subjectId || entry.dayOfWeek != day.weekday) {
          continue;
        }
        await _plugin.cancel(
          id: reminderNotificationId(
            slotId: entry.id,
            day: day,
            type: ReminderType.afterEnd,
          ),
        );
      }
    } catch (error, stackTrace) {
      logNotificationError(error, stackTrace);
    }
  }

  /// Shows an attendance prompt immediately, with working buttons that
  /// record nothing. Lets the user check permissions and the buttons
  /// without waiting for a real class.
  Future<void> showTestReminder() async {
    if (!_initialized) return;
    try {
      await _plugin.show(
        id: 999999999,
        title: 'Did you attend Test Class?',
        body: 'Try the buttons below — nothing will be recorded.',
        notificationDetails: _detailsFor(withActions: true),
        payload: const ReminderPayload.test().encode(),
      );
    } catch (error, stackTrace) {
      logNotificationError(error, stackTrace);
    }
  }
}
