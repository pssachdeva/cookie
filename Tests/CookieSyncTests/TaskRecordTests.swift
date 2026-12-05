import Testing
import CloudKit
import CookieCore
@testable import CookieSync

private let sep24 = CalendarDay(year: 2026, month: 9, day: 24)
private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

struct TaskRecordTests {
    @Test func taskSurvivesTheRoundTrip() throws {
        let task = TaskItem(
            text: "Pay the electricity bill",
            day: sep24,
            order: 2.5,
            completedAt: t0 + 60,
            createdAt: t0,
            fieldTimes: FieldTimes(text: t0, placement: t0 + 1, completion: t0 + 60, deletion: t0)
        )
        let record = TaskRecord.record(for: task)
        #expect(record.recordID.recordName == task.id.uuidString)
        #expect(record.recordID.zoneID == TaskRecord.zoneID)
        #expect(try #require(TaskRecord.item(from: record)) == task)
    }

    @Test func fieldTimesSurviveMillisecondStorage() throws {
        let edited = Date(milliseconds: t0.milliseconds + 578)
        let task = TaskItem(text: "t", day: sep24, order: 0, createdAt: t0, fieldTimes: FieldTimes(all: edited))
        let sent = try #require(TaskRecord.record(for: task)[TaskRecord.Key.textModified] as? Date)
        // Whether the server keeps the millisecond by truncating or by
        // rounding, the time read back is the one sent.
        let sentMs = sent.timeIntervalSinceReferenceDate * 1000
        for stored in [sentMs.rounded(.down), sentMs.rounded()] {
            let back = TaskRecord.localTime(Date(timeIntervalSinceReferenceDate: stored / 1000))
            #expect(back.milliseconds == edited.milliseconds)
        }
        // A time an older version sent a hair under its millisecond.
        let legacy = Date(timeIntervalSinceReferenceDate: edited.timeIntervalSinceReferenceDate - 1e-7)
        #expect(TaskRecord.localTime(legacy).milliseconds == edited.milliseconds)
    }

    @Test func clearingAFieldClearsItOnTheRecord() throws {
        var task = TaskItem(text: "Walk Cookie", day: sep24, order: 0, completedAt: t0, createdAt: t0)
        let record = TaskRecord.record(for: task)
        task.completedAt = nil
        TaskRecord.fill(record, from: task)
        #expect(try #require(TaskRecord.item(from: record)).completedAt == nil)
    }

    @Test func textIsStoredEncrypted() {
        let record = TaskRecord.record(for: TaskItem(text: "private", day: sep24, order: 0))
        #expect(record["text"] == nil)
        #expect(record.encryptedValues["text"] as String? == "private")
    }

    @Test func unreadableRecordsAreSkipped() {
        let record = CKRecord(recordType: TaskRecord.recordType,
                              recordID: CKRecord.ID(recordName: "not-a-uuid", zoneID: TaskRecord.zoneID))
        #expect(TaskRecord.item(from: record) == nil)
    }

    @Test func dayStringsRoundTrip() {
        #expect(sep24.isoString == "2026-09-24")
        #expect(CalendarDay(isoString: "2026-09-24") == sep24)
        #expect(CalendarDay(isoString: "garbage") == nil)
    }

    @Test func malformedDayStringsAreRejected() {
        #expect(CalendarDay(isoString: "2028-02-29") == CalendarDay(year: 2028, month: 2, day: 29))
        for bad in ["2026-extra-11-16", "2026-13-01", "2026-02-30", "2026-09", "2026--09-24", "2026-09-+4", "-2026-09-24"] {
            #expect(CalendarDay(isoString: bad) == nil, "\(bad)")
        }
    }

    @Test func systemFieldsRoundTrip() throws {
        let record = TaskRecord.record(for: TaskItem(text: "x", day: sep24, order: 0))
        let restored = try #require(CKRecord.fromSystemFields(record.encodedSystemFields))
        #expect(restored.recordID == record.recordID)
        #expect(restored.recordType == record.recordType)
    }
}
