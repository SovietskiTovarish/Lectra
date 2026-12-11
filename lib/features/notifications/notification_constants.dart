/// Constants and tiny pure-Dart helpers shared between the app's main
/// isolate and the *background* isolate that handles notification
/// action buttons (see `notification_background.dart`).
///
/// Keep this file free of Flutter and plugin imports so it stays cheap
/// to load in the background isolate and trivially unit-testable.
library;

/// Android notification channels used by the app.
abstract final class ReminderChannels {
  /// Channel for the "class starts soon" and "mark attendance"
  /// reminders. Heads-up, with sound.
  static const String remindersId = 'class_reminders';
  static const String remindersName = 'Class reminders';
  static const String remindersDescription =
      'A reminder 5 minutes before each class and an attendance prompt '
      '5 minutes after it ends.';

  /// Quiet channel for the short "Marked present" confirmation shown
  /// after the user taps an action button, so confirming never makes
  /// a sound or pops up as a heads-up.
  static const String confirmationsId = 'attendance_confirmations';
  static const String confirmationsName = 'Attendance confirmations';
  static const String confirmationsDescription =
      'Brief confirmation after you mark attendance from a notification.';

  /// Name of the monochrome status-bar icon in
  /// `android/app/src/main/res/drawable/`.
  static const String smallIcon = 'ic_stat_lectra';
}

/// Ids of the buttons shown on the "mark your attendance" reminder.
abstract final class ReminderActions {
  static const String markPresent = 'mark_present';
  static const String markAbsent = 'mark_absent';
  static const String markCancelled = 'mark_cancelled';
}

/// The two reminders sent around every class occurrence.
enum ReminderType {
  /// 5 minutes before the class starts. Informational only.
  before,

  /// 5 minutes after the class ends. Carries the Present / Absent /
  /// Cancelled action buttons.
  afterEnd,
}

/// Minutes before a class starts that the heads-up is sent.
const int reminderLeadMinutes = 5;

/// Minutes after a class ends that the attendance prompt is sent.
const int reminderAfterEndMinutes = 5;

/// What a notification refers to: one subject on one calendar day.
///
/// Encoded into the notification payload as `"<subjectId>|yyyy-MM-dd"`.
/// A bare `"<subjectId>"` (the format older builds scheduled) is still
/// understood and simply has no [day]. The literal `"test"` marks the
/// notification sent by the Settings "Send test reminder" button.
class ReminderPayload {
  const ReminderPayload({required this.subjectId, this.day})
      : isTest = false;

  /// Payload of the Settings test notification. Pressing its buttons
  /// never touches real attendance data.
  const ReminderPayload.test()
      : subjectId = -1,
        day = null,
        isTest = true;

  final int subjectId;

  /// Local calendar day of the class occurrence (time of day is
  /// always midnight). Null for legacy / test payloads.
  final DateTime? day;

  final bool isTest;

  String encode() {
    if (isTest) return 'test';
    final d = day;
    return d == null ? '$subjectId' : '$subjectId|${formatDay(d)}';
  }

  static ReminderPayload? tryParse(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    if (raw == 'test') return const ReminderPayload.test();

    final parts = raw.split('|');
    final subjectId = int.tryParse(parts.first);
    if (subjectId == null) return null;
    if (parts.length < 2) return ReminderPayload(subjectId: subjectId);

    final day = _parseDay(parts[1]);
    return ReminderPayload(subjectId: subjectId, day: day);
  }

  static DateTime? _parseDay(String text) {
    final m = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$').firstMatch(text);
    if (m == null) return null;
    return DateTime(
      int.parse(m.group(1)!),
      int.parse(m.group(2)!),
      int.parse(m.group(3)!),
    );
  }
}

/// `yyyy-MM-dd` for the local calendar day of [day].
String formatDay(DateTime day) {
  final y = day.year.toString().padLeft(4, '0');
  final m = day.month.toString().padLeft(2, '0');
  final d = day.day.toString().padLeft(2, '0');
  return '$y-$m-$d';
}

/// Key identifying "this subject on this day" — the granularity at
/// which attendance is stored.
String occurrenceKey(int subjectId, DateTime day) =>
    '$subjectId|${formatDay(day)}';

/// Deterministic notification id for one (lecture slot, day, type).
///
/// The same inputs give the same id in both isolates, which is what
/// lets either one cancel a specific pending reminder.
///
/// The day number is computed in UTC so a daylight-saving change can
/// never make two different days collapse to the same number, and the
/// slot id is reduced modulo 2000 because slot ids keep growing as
/// schedules are edited and would otherwise eventually overflow the
/// 32-bit id range Android uses.
int reminderNotificationId({
  required int slotId,
  required DateTime day,
  required ReminderType type,
}) {
  final epochDay = DateTime.utc(day.year, day.month, day.day)
      .difference(DateTime.utc(2024, 1, 1))
      .inDays;
  return (slotId % 2000) * 1000000 + (epochDay % 100000) * 10 + type.index;
}
