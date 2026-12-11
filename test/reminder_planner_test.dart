import 'package:flutter_test/flutter_test.dart';
import 'package:lectra/features/notifications/notification_constants.dart';
import 'package:lectra/features/notifications/reminder_planner.dart';
import 'package:lectra/features/timetable/model.dart';

TimetableEntryItem _slot({
  int id = 1,
  int subjectId = 10,
  int dayOfWeek = DateTime.monday,
  int startMinutes = 9 * 60,
  int endMinutes = 10 * 60,
  String room = '',
}) {
  return TimetableEntryItem(
    id: id,
    subjectId: subjectId,
    subjectName: 'Maths',
    dayOfWeek: dayOfWeek,
    startMinutes: startMinutes,
    endMinutes: endMinutes,
    room: room,
  );
}

void main() {
  // Monday 2026-12-07, 08:00 local.
  final monday8am = DateTime(2026, 12, 7, 8);

  group('planReminders', () {
    test('sends one reminder 5 min before start and one 5 min after end', () {
      final plan = planReminders(
        entries: [_slot()],
        subjectNames: const {10: 'Maths'},
        markedKeys: const {},
        now: monday8am,
        lookaheadDays: 1,
      );

      expect(plan, hasLength(2));
      expect(plan[0].type, equals(ReminderType.before));
      expect(plan[0].fireAt, equals(DateTime(2026, 12, 7, 8, 55)));
      expect(plan[1].type, equals(ReminderType.afterEnd));
      expect(plan[1].fireAt, equals(DateTime(2026, 12, 7, 10, 5)));
    });

    test('drops reminders whose time has already passed', () {
      // 09:30: the "before" reminder (08:55) is gone, "after" remains.
      final plan = planReminders(
        entries: [_slot()],
        subjectNames: const {10: 'Maths'},
        markedKeys: const {},
        now: DateTime(2026, 12, 7, 9, 30),
        lookaheadDays: 1,
      );

      expect(plan, hasLength(1));
      expect(plan.single.type, equals(ReminderType.afterEnd));
    });

    test('skips the attendance prompt when that day is already marked', () {
      final plan = planReminders(
        entries: [_slot()],
        subjectNames: const {10: 'Maths'},
        markedKeys: {occurrenceKey(10, DateTime(2026, 12, 7))},
        now: monday8am,
        lookaheadDays: 1,
      );

      expect(plan, hasLength(1));
      expect(plan.single.type, equals(ReminderType.before));
    });

    test('only the marked day is skipped, not later weeks', () {
      final plan = planReminders(
        entries: [_slot()],
        subjectNames: const {10: 'Maths'},
        markedKeys: {occurrenceKey(10, DateTime(2026, 12, 7))},
        now: monday8am,
        lookaheadDays: 14,
      );

      final prompts =
          plan.where((r) => r.type == ReminderType.afterEnd).toList();
      expect(prompts, hasLength(1));
      expect(prompts.single.fireAt, equals(DateTime(2026, 12, 14, 10, 5)));
    });

    test('class on another weekday is not scheduled today', () {
      final plan = planReminders(
        entries: [_slot(dayOfWeek: DateTime.tuesday)],
        subjectNames: const {10: 'Maths'},
        markedKeys: const {},
        now: monday8am,
        lookaheadDays: 1,
      );

      expect(plan, isEmpty);
    });

    test('payload carries subject id and the occurrence date', () {
      final plan = planReminders(
        entries: [_slot()],
        subjectNames: const {10: 'Maths'},
        markedKeys: const {},
        now: monday8am,
        lookaheadDays: 1,
      );

      expect(plan.first.payload, equals('10|2026-12-07'));
    });

    test('ids are unique across slots, days and types', () {
      final plan = planReminders(
        entries: [
          _slot(id: 1),
          _slot(id: 2, startMinutes: 11 * 60, endMinutes: 12 * 60),
        ],
        subjectNames: const {10: 'Maths'},
        markedKeys: const {},
        now: monday8am,
        lookaheadDays: 14,
      );

      final ids = plan.map((r) => r.id).toSet();
      expect(ids.length, equals(plan.length));
    });
  });

  group('ReminderPayload', () {
    test('round-trips subject and day', () {
      final parsed = ReminderPayload.tryParse(
        ReminderPayload(subjectId: 7, day: DateTime(2026, 1, 5)).encode(),
      );

      expect(parsed?.subjectId, equals(7));
      expect(parsed?.day, equals(DateTime(2026, 1, 5)));
    });

    test('still understands the legacy bare subject id', () {
      final parsed = ReminderPayload.tryParse('42');

      expect(parsed?.subjectId, equals(42));
      expect(parsed?.day, isNull);
    });

    test('recognises the test payload and rejects garbage', () {
      expect(ReminderPayload.tryParse('test')?.isTest, isTrue);
      expect(ReminderPayload.tryParse('abc'), isNull);
      expect(ReminderPayload.tryParse(null), isNull);
    });
  });
}
