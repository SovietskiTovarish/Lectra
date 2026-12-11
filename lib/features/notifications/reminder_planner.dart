import 'package:lectra/features/notifications/notification_constants.dart';
import 'package:lectra/features/timetable/model.dart';

/// One reminder that should be scheduled, fully resolved: when it
/// fires, what it says, and which subject/day it belongs to.
class PlannedReminder {
  const PlannedReminder({
    required this.id,
    required this.type,
    required this.fireAt,
    required this.title,
    required this.body,
    required this.payload,
  });

  final int id;
  final ReminderType type;

  /// Local wall-clock time the notification should fire.
  final DateTime fireAt;

  final String title;
  final String body;

  /// Encoded [ReminderPayload].
  final String payload;
}

/// Android limits an app to roughly 500 pending alarms; stay well
/// below that and keep the *soonest* reminders if there are more.
const int maxPlannedReminders = 400;

/// How many days ahead reminders are queued. The queue is rebuilt
/// every time the app starts or the timetable changes, so this is just
/// the buffer that keeps reminders flowing if the app isn't opened.
const int reminderLookaheadDays = 14;

/// Computes every reminder to schedule for [entries], starting at
/// [now]. Pure and side-effect free so it can be unit-tested.
///
/// For each upcoming class occurrence this yields:
///  * a [ReminderType.before] reminder [reminderLeadMinutes] before it
///    starts, and
///  * a [ReminderType.afterEnd] attendance prompt
///    [reminderAfterEndMinutes] after it ends — unless attendance for
///    that subject on that day is already in [markedKeys] (see
///    [occurrenceKey]), in which case there is nothing left to ask.
///
/// Reminders whose time has already passed are dropped.
List<PlannedReminder> planReminders({
  required List<TimetableEntryItem> entries,
  required Map<int, String> subjectNames,
  required Set<String> markedKeys,
  required DateTime now,
  int lookaheadDays = reminderLookaheadDays,
}) {
  final planned = <PlannedReminder>[];

  for (var offset = 0; offset < lookaheadDays; offset++) {
    // Built from calendar fields rather than `today.add(Duration)` so a
    // daylight-saving change can never shift the date.
    final day = DateTime(now.year, now.month, now.day + offset);

    for (final entry in entries) {
      if (entry.dayOfWeek != day.weekday) continue;

      final name = subjectNames[entry.subjectId] ?? entry.subjectName;
      final start = _atMinutes(day, entry.startMinutes);
      final end = _atMinutes(day, entry.endMinutes);
      final timeRange = '${entry.startLabel} – ${entry.endLabel}';
      final payload =
          ReminderPayload(subjectId: entry.subjectId, day: day).encode();

      final beforeAt = start.subtract(
        const Duration(minutes: reminderLeadMinutes),
      );
      if (beforeAt.isAfter(now)) {
        planned.add(
          PlannedReminder(
            id: reminderNotificationId(
              slotId: entry.id,
              day: day,
              type: ReminderType.before,
            ),
            type: ReminderType.before,
            fireAt: beforeAt,
            title: '$name starts in $reminderLeadMinutes minutes',
            body: entry.room.isEmpty
                ? timeRange
                : '$timeRange • ${entry.room}',
            payload: payload,
          ),
        );
      }

      final afterAt = end.add(
        const Duration(minutes: reminderAfterEndMinutes),
      );
      final alreadyMarked =
          markedKeys.contains(occurrenceKey(entry.subjectId, day));
      if (!alreadyMarked && afterAt.isAfter(now)) {
        planned.add(
          PlannedReminder(
            id: reminderNotificationId(
              slotId: entry.id,
              day: day,
              type: ReminderType.afterEnd,
            ),
            type: ReminderType.afterEnd,
            fireAt: afterAt,
            title: 'Did you attend $name?',
            body: 'Mark your attendance for the $timeRange class.',
            payload: payload,
          ),
        );
      }
    }
  }

  planned.sort((a, b) => a.fireAt.compareTo(b.fireAt));
  if (planned.length > maxPlannedReminders) {
    return planned.sublist(0, maxPlannedReminders);
  }
  return planned;
}

DateTime _atMinutes(DateTime day, int minutes) {
  return DateTime(day.year, day.month, day.day, minutes ~/ 60, minutes % 60);
}
