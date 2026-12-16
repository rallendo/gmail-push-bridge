import XCTest
@testable import GmailPushBridge

final class AppleRemindersBridgeTests: XCTestCase {
    func testBuildDueDateComponentsAllDayInWesternTimezone() throws {
        let nyTimeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = nyTimeZone

        let components = AppleRemindersBridge.buildDueDateComponents(
            ymd: "2026-12-20",
            preservingTimeFrom: nil,
            calendar: calendar,
            timeZone: nyTimeZone
        )

        let unwrapped = try XCTUnwrap(components)
        XCTAssertEqual(unwrapped.year, 2026)
        XCTAssertEqual(unwrapped.month, 12)
        XCTAssertEqual(unwrapped.day, 20)
        XCTAssertNil(unwrapped.hour)
        XCTAssertNil(unwrapped.minute)
        XCTAssertNil(unwrapped.second)
        XCTAssertEqual(unwrapped.timeZone, nyTimeZone)
    }

    func testBuildDueDateComponentsPreservesUserAddedTime() throws {
        let nyTimeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = nyTimeZone

        var existing = DateComponents()
        existing.year = 2026
        existing.month = 12
        existing.day = 20
        existing.hour = 14
        existing.minute = 30

        let components = AppleRemindersBridge.buildDueDateComponents(
            ymd: "2026-12-22",
            preservingTimeFrom: existing,
            calendar: calendar,
            timeZone: nyTimeZone
        )

        let unwrapped = try XCTUnwrap(components)
        XCTAssertEqual(unwrapped.year, 2026)
        XCTAssertEqual(unwrapped.month, 12)
        XCTAssertEqual(unwrapped.day, 22)
        XCTAssertEqual(unwrapped.hour, 14)
        XCTAssertEqual(unwrapped.minute, 30)
        XCTAssertNil(unwrapped.second)
    }

    func testBuildDueDateComponentsRejectsMalformedYMD() {
        XCTAssertNil(AppleRemindersBridge.buildDueDateComponents(ymd: "bad", preservingTimeFrom: nil))
        XCTAssertNil(AppleRemindersBridge.buildDueDateComponents(ymd: "2026-13-40", preservingTimeFrom: nil))
        XCTAssertNil(AppleRemindersBridge.buildDueDateComponents(ymd: "", preservingTimeFrom: nil))
        XCTAssertNil(AppleRemindersBridge.buildDueDateComponents(ymd: "2026-02-30", preservingTimeFrom: nil))
        XCTAssertNil(AppleRemindersBridge.buildDueDateComponents(ymd: "2026-1-5", preservingTimeFrom: nil))
    }

    func testBuildDueDateComponentsDefaultsToGregorianCalendar() throws {
        let components = try XCTUnwrap(
            AppleRemindersBridge.buildDueDateComponents(
                ymd: "2026-12-20",
                preservingTimeFrom: nil
            )
        )
        XCTAssertEqual(components.calendar?.identifier, .gregorian)
        XCTAssertEqual(components.year, 2026)
        XCTAssertEqual(components.month, 12)
        XCTAssertEqual(components.day, 20)
        XCTAssertEqual(components.timeZone, .current)

        // 2024 is a leap year in Gregorian, whereas year 2024 in Buddhist (1481 CE) is not
        XCTAssertNil(
            AppleRemindersBridge.buildDueDateComponents(
                ymd: "2024-02-29",
                preservingTimeFrom: nil,
                calendar: Calendar(identifier: .buddhist)
            )
        )
        let leapDayComponents = try XCTUnwrap(
            AppleRemindersBridge.buildDueDateComponents(
                ymd: "2024-02-29",
                preservingTimeFrom: nil
            )
        )
        XCTAssertEqual(leapDayComponents.calendar?.identifier, .gregorian)
        XCTAssertEqual(leapDayComponents.year, 2024)
        XCTAssertEqual(leapDayComponents.month, 2)
        XCTAssertEqual(leapDayComponents.day, 29)
    }

    func testWriteEchoSuppressorSuppressesDuringWriteAndCooldown() {
        let suppressor = WriteEchoSuppressor(cooldownSeconds: 3.0)
        let start = Date(timeIntervalSince1970: 1_735_000_000)

        XCTAssertFalse(suppressor.shouldIgnoreStoreChange(now: start))

        suppressor.beginSyncWrite()
        XCTAssertTrue(suppressor.shouldIgnoreStoreChange(now: start))
        XCTAssertTrue(suppressor.shouldIgnoreStoreChange(now: start.addingTimeInterval(60.0)))

        let end = start.addingTimeInterval(1.0)
        suppressor.endSyncWrite(now: end)

        XCTAssertTrue(suppressor.shouldIgnoreStoreChange(now: end))
        XCTAssertTrue(suppressor.shouldIgnoreStoreChange(now: end.addingTimeInterval(2.9)))
        XCTAssertFalse(suppressor.shouldIgnoreStoreChange(now: end.addingTimeInterval(3.1)))
    }

    func testWriteEchoSuppressorHandlesNestedWrites() {
        let suppressor = WriteEchoSuppressor(cooldownSeconds: 3.0)
        let t0 = Date(timeIntervalSince1970: 1_735_000_000)

        suppressor.beginSyncWrite()
        suppressor.beginSyncWrite()

        let t1 = t0.addingTimeInterval(1.0)
        suppressor.endSyncWrite(now: t1)
        // Still active because one write remains in flight
        XCTAssertTrue(suppressor.shouldIgnoreStoreChange(now: t1.addingTimeInterval(10.0)))

        let t2 = t1.addingTimeInterval(10.0)
        suppressor.endSyncWrite(now: t2)
        XCTAssertTrue(suppressor.shouldIgnoreStoreChange(now: t2.addingTimeInterval(2.9)))
        XCTAssertFalse(suppressor.shouldIgnoreStoreChange(now: t2.addingTimeInterval(3.1)))
    }

    func testAppleReminderPatchDefaultsAndDoubleOptionals() {
        let defaultPatch = AppleReminderPatch()
        XCTAssertNil(defaultPatch.title)
        XCTAssertEqual(defaultPatch.notes, nil as String??)
        XCTAssertNil(defaultPatch.isCompleted)
        XCTAssertEqual(defaultPatch.completionDate, nil as Date??)
        XCTAssertEqual(defaultPatch.dueDateYMDUpdate, .unchanged)

        let clearingPatch = AppleReminderPatch(
            title: "Updated",
            notes: .some(nil),
            isCompleted: false,
            completionDate: .some(nil),
            dueDateYMDUpdate: .clear
        )
        XCTAssertEqual(clearingPatch.title, "Updated")
        XCTAssertEqual(clearingPatch.notes, .some(nil))
        XCTAssertEqual(clearingPatch.isCompleted, false)
        XCTAssertEqual(clearingPatch.completionDate, .some(nil))
        XCTAssertEqual(clearingPatch.dueDateYMDUpdate, .clear)
    }

    func testAppleRemindersErrorDescriptions() {
        XCTAssertNotNil(AppleRemindersError.notAuthorized.errorDescription)
        XCTAssertNotNil(AppleRemindersError.defaultListUnavailable.errorDescription)
        XCTAssertTrue(
            AppleRemindersError.targetListNotFound(identifier: "cal-1", name: "Work")
                .errorDescription?
                .contains("Work") == true
        )
        XCTAssertTrue(
            AppleRemindersError.targetListNotFound(identifier: "cal-1", name: "")
                .errorDescription?
                .contains("cal-1") == true
        )
        XCTAssertTrue(
            AppleRemindersError.reminderNotFound("rem-1")
                .errorDescription?
                .contains("rem-1") == true
        )
        XCTAssertTrue(
            AppleRemindersError.saveFailed("disk error")
                .errorDescription?
                .contains("disk error") == true
        )
    }
}
