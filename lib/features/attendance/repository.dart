import 'package:drift/drift.dart';
import 'package:lectra/core/database/app_database.dart';
import 'package:lectra/features/attendance/model.dart';
import 'package:lectra/features/notifications/notification_constants.dart';

/// Data access layer for attendance records, backed by [AppDatabase].
class AttendanceRepository {
  AttendanceRepository(this._db);

  final AppDatabase _db;

  /// Returns all attendance records for a subject, most recent first.
  Future<List<AttendanceRecordItem>> fetchForSubject(int subjectId) async {
    final rows = await (_db.select(_db.attendanceRecords)
          ..where((t) => t.subjectId.equals(subjectId))
          ..orderBy([
            (t) => OrderingTerm(expression: t.date, mode: OrderingMode.desc)
          ]))
        .get();
    return rows.map(_toItem).toList();
  }

  /// Computes aggregated attendance stats for a subject.
  Future<SubjectAttendanceStats> statsForSubject(int subjectId) async {
    final records = await fetchForSubject(subjectId);
    var present = 0;
    var absent = 0;
    var cancelled = 0;
    for (final record in records) {
      switch (record.status) {
        case AttendanceStatus.present:
          present++;
        case AttendanceStatus.absent:
          absent++;
        case AttendanceStatus.cancelled:
          cancelled++;
      }
    }
    return SubjectAttendanceStats(
      present: present,
      absent: absent,
      cancelled: cancelled,
    );
  }

  /// Sets (or overwrites) the attendance status for a subject on a
  /// given date.
  Future<void> markAttendance({
    required int subjectId,
    required DateTime date,
    required AttendanceStatus status,
  }) async {
    final day = DateTime(date.year, date.month, date.day);
    final existing = await (_db.select(_db.attendanceRecords)
          ..where((t) => t.subjectId.equals(subjectId) & t.date.equals(day)))
        .getSingleOrNull();

    if (existing == null) {
      await _db.into(_db.attendanceRecords).insert(
            AttendanceRecordsCompanion.insert(
              subjectId: subjectId,
              date: day,
              status: Value(status.storageValue),
            ),
          );
    } else {
      await (_db.update(_db.attendanceRecords)
            ..where((t) => t.id.equals(existing.id)))
          .write(AttendanceRecordsCompanion(status: Value(status.storageValue)));
    }
  }

  /// Keys (see [occurrenceKey]) of every subject/day that already has
  /// an attendance record on or after [since]. Used to avoid asking
  /// "did you attend?" about a class that has already been marked.
  Future<Set<String>> markedOccurrenceKeys({required DateTime since}) async {
    final from = DateTime(since.year, since.month, since.day);
    final rows = await (_db.select(_db.attendanceRecords)
          ..where((t) => t.date.isBiggerOrEqualValue(from)))
        .get();
    return {for (final row in rows) occurrenceKey(row.subjectId, row.date)};
  }

  /// The name shown for a subject (nickname if set, else full name),
  /// or null if it no longer exists. Used by notification actions,
  /// which run without the app's providers.
  Future<String?> subjectDisplayName(int subjectId) async {
    final row = await (_db.select(_db.subjects)
          ..where((t) => t.id.equals(subjectId)))
        .getSingleOrNull();
    if (row == null) return null;
    final nickname = row.nickname?.trim();
    if (nickname != null && nickname.isNotEmpty) return nickname;
    return row.name;
  }

  /// Ids of the weekly lecture slots of [subjectId] that fall on
  /// [weekday] (Monday = 1 ... Sunday = 7).
  Future<List<int>> lectureSlotIdsFor({
    required int subjectId,
    required int weekday,
  }) async {
    final rows = await (_db.select(_db.weeklyLectureSlots)
          ..where(
            (t) => t.subjectId.equals(subjectId) & t.dayOfWeek.equals(weekday),
          ))
        .get();
    return [for (final row in rows) row.id];
  }

  AttendanceRecordItem _toItem(AttendanceRecord row) {
    return AttendanceRecordItem(
      id: row.id,
      subjectId: row.subjectId,
      date: row.date,
      status: AttendanceStatusStorage.fromStorage(row.status),
    );
  }
}