import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lectra/features/attendance/controller.dart';
import 'package:lectra/features/notifications/notification_service.dart';
import 'package:lectra/features/subjects/controller.dart';
import 'package:lectra/features/timetable/controller.dart';

/// Keeps the scheduled class reminders in sync with the subjects list
/// and the weekly timetable.
///
/// This provider only does anything while something is *watching* it.
/// `LectraApp` (lib/app.dart) watches it for the whole life of the
/// app — that watch is what activates class reminders. (An earlier
/// version of the app never watched it, so no reminder was ever
/// scheduled.)
///
/// It re-runs automatically when a subject or the timetable changes,
/// and can be forced to re-run with
/// `ref.invalidate(notificationSchedulerProvider)` — done after the
/// user grants notification permission and when the queue goes stale.
final notificationSchedulerProvider = Provider<void>((ref) {
  final subjects = ref.watch(subjectsControllerProvider).valueOrNull;
  final entries = ref.watch(timetableControllerProvider).valueOrNull;
  if (subjects == null || entries == null) return;

  final attendance = ref.read(attendanceRepositoryProvider);
  final subjectNames = <int, String>{
    for (final s in subjects) s.id: s.displayName,
  };

  // Fire and forget: scheduling must never block the UI. Failures are
  // logged inside the service (and in release builds too).
  NotificationService.instance.syncSchedule(
    entries: entries,
    subjectNames: subjectNames,
    loadMarkedKeys: () => attendance.markedOccurrenceKeys(since: DateTime.now()),
  );
});

/// Current notification permission state, for the Settings screen.
/// Invalidate it after the user may have changed a permission.
final notificationPermissionProvider =
    FutureProvider.autoDispose<ReminderPermissionState>((ref) {
  return NotificationService.instance.permissionState();
});
