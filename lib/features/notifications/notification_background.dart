import 'dart:developer' as developer;
import 'dart:ui' show DartPluginRegistrant;

import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:lectra/core/database/app_database.dart';
import 'package:lectra/features/attendance/model.dart';
import 'package:lectra/features/attendance/repository.dart';
import 'package:lectra/features/notifications/notification_constants.dart';

/// Handles the Present / Absent / Cancelled buttons on the attendance
/// reminder.
///
/// Because those buttons are configured with `showsUserInterface:
/// false`, Android does not open the app when one is pressed. The
/// plugin instead starts a headless Flutter engine and calls this
/// function in a brand-new isolate — *even if the app is currently
/// open*. That isolate has none of the app's state (no Riverpod, no
/// open database), so this function builds everything it needs itself
/// and tears it down again.
///
/// It must be a top-level function annotated with
/// `@pragma('vm:entry-point')` so it survives release-mode tree
/// shaking and can be found by the plugin.
@pragma('vm:entry-point')
Future<void> reminderActionBackgroundHandler(
  NotificationResponse response,
) async {
  final status = _statusForAction(response.actionId);
  if (status == null) return; // Not one of our buttons.

  // Plugins (path_provider, sqlite, notifications) are registered per
  // isolate; a freshly spawned one must do it explicitly.
  DartPluginRegistrant.ensureInitialized();

  final payload = ReminderPayload.tryParse(response.payload);
  if (payload == null) return;

  final plugin = FlutterLocalNotificationsPlugin();

  // The Settings "Send test reminder" notification exercises the real
  // button path without writing any attendance data.
  if (payload.isTest) {
    await _showConfirmation(
      plugin,
      id: response.id ?? 0,
      title: 'Test successful',
      body: 'The ${status.label} button works — nothing was recorded.',
    );
    return;
  }

  final day = payload.day;
  if (day == null) return;

  AppDatabase? db;
  try {
    db = AppDatabase();
    final repository = AttendanceRepository(db);

    await repository.markAttendance(
      subjectId: payload.subjectId,
      date: day,
      status: status,
    );

    // Attendance is stored per subject per day, so one answer covers
    // every class of that subject today — drop any other pending
    // "did you attend?" prompts for it (e.g. a second lecture later).
    final slotIds = await repository.lectureSlotIdsFor(
      subjectId: payload.subjectId,
      weekday: day.weekday,
    );
    for (final slotId in slotIds) {
      await plugin.cancel(
        id: reminderNotificationId(
          slotId: slotId,
          day: day,
          type: ReminderType.afterEnd,
        ),
      );
    }

    final name = await repository.subjectDisplayName(payload.subjectId);
    await _showConfirmation(
      plugin,
      id: response.id ?? 0,
      title: 'Marked ${status.label.toLowerCase()}',
      body: name ?? 'Attendance saved.',
    );
  } catch (error, stackTrace) {
    developer.log(
      'Could not record attendance from notification',
      name: 'NotificationBackground',
      error: error,
      stackTrace: stackTrace,
      level: 1000,
    );
    await _showConfirmation(
      plugin,
      id: response.id ?? 0,
      title: "Couldn't save attendance",
      body: 'Open Lectra and mark it from the subject page.',
    );
  } finally {
    await db?.close();
  }
}

AttendanceStatus? _statusForAction(String? actionId) {
  switch (actionId) {
    case ReminderActions.markPresent:
      return AttendanceStatus.present;
    case ReminderActions.markAbsent:
      return AttendanceStatus.absent;
    case ReminderActions.markCancelled:
      return AttendanceStatus.cancelled;
  }
  return null;
}

extension on AttendanceStatus {
  String get label => switch (this) {
        AttendanceStatus.present => 'Present',
        AttendanceStatus.absent => 'Absent',
        AttendanceStatus.cancelled => 'Cancelled',
      };
}

/// Shows a short, silent confirmation that disappears by itself.
/// Failing to show it must never matter, so errors are swallowed.
Future<void> _showConfirmation(
  FlutterLocalNotificationsPlugin plugin, {
  required int id,
  required String title,
  required String body,
}) async {
  try {
    await plugin.initialize(
      settings: const InitializationSettings(
        android: AndroidInitializationSettings(ReminderChannels.smallIcon),
      ),
    );
    await plugin.show(
      id: id,
      title: title,
      body: body,
      notificationDetails: const NotificationDetails(
        android: AndroidNotificationDetails(
          ReminderChannels.confirmationsId,
          ReminderChannels.confirmationsName,
          channelDescription: ReminderChannels.confirmationsDescription,
          icon: ReminderChannels.smallIcon,
          importance: Importance.low,
          priority: Priority.low,
          playSound: false,
          enableVibration: false,
          timeoutAfter: 4000,
        ),
      ),
    );
  } catch (error, stackTrace) {
    developer.log(
      'Could not show confirmation notification',
      name: 'NotificationBackground',
      error: error,
      stackTrace: stackTrace,
    );
  }
}
