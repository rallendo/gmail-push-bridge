import XCTest
@testable import GmailPushBridge

final class TasksSyncStoreTests: XCTestCase {
    private func makeTempFileURL() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TasksSyncStoreTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
            .appendingPathComponent("nested", isDirectory: true)
            .appendingPathComponent("tasks-sync-state.json", isDirectory: false)
    }

    func testDefaultFileURLPointsToApplicationSupport() {
        let url = TasksSyncStore.defaultFileURL()
        XCTAssertEqual(url.lastPathComponent, "tasks-sync-state.json")
        XCTAssertEqual(url.deletingLastPathComponent().lastPathComponent, "GmailPushBridge")
        XCTAssertEqual(
            url.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent,
            "Application Support"
        )
    }

    func testSaveReloadAndAtomicFilePermissions() async throws {
        let fileURL = makeTempFileURL()
        let store = TasksSyncStore(fileURL: fileURL)

        let syncedAt = Date(timeIntervalSince1970: 1_735_000_123.5)
        let lastSuccess = Date(timeIntervalSince1970: 1_735_000_200.25)

        let record = TasksSyncRecord(
            googleTaskListId: "list-123",
            googleTaskId: "task-456",
            appleReminderIdentifier: "rem-local-1",
            appleReminderExternalIdentifier: "rem-ext-1",
            appleCalendarIdentifier: "cal-999",
            origin: .appleReminders,
            lastSyncedGoogleUpdated: "2026-12-16T10:00:00.000Z",
            lastSyncedGoogleCompleted: true,
            lastSyncedTitle: "Buy milk",
            lastSyncedNotes: "Organic whole milk",
            lastSyncedDueDateYMD: "2026-12-20",
            isDeletedInReminders: false,
            lastSyncedAt: syncedAt
        )
        XCTAssertEqual(record.recordKey, "list-123::task-456")

        let state = AccountTasksSyncState(
            records: [record.recordKey: record],
            lastSuccessfulSyncAt: lastSuccess
        )

        try await store.saveAccountState(state, for: "Alice@Gmail.com")

        let reloaded = await store.loadAccountState(for: "  alice@gmail.com  ")
        XCTAssertEqual(reloaded, state)

        let reloadedRecord = try XCTUnwrap(reloaded.records[record.recordKey])
        XCTAssertEqual(reloadedRecord.googleTaskListId, "list-123")
        XCTAssertEqual(reloadedRecord.googleTaskId, "task-456")
        XCTAssertEqual(reloadedRecord.appleReminderIdentifier, "rem-local-1")
        XCTAssertEqual(reloadedRecord.appleReminderExternalIdentifier, "rem-ext-1")
        XCTAssertEqual(reloadedRecord.appleCalendarIdentifier, "cal-999")
        XCTAssertEqual(reloadedRecord.origin, .appleReminders)
        XCTAssertEqual(reloadedRecord.lastSyncedGoogleUpdated, "2026-12-16T10:00:00.000Z")
        XCTAssertTrue(reloadedRecord.lastSyncedGoogleCompleted)
        XCTAssertEqual(reloadedRecord.lastSyncedTitle, "Buy milk")
        XCTAssertEqual(reloadedRecord.lastSyncedNotes, "Organic whole milk")
        XCTAssertEqual(reloadedRecord.lastSyncedDueDateYMD, "2026-12-20")
        XCTAssertFalse(reloadedRecord.isDeletedInReminders)
        XCTAssertEqual(reloadedRecord.lastSyncedAt, syncedAt)
        XCTAssertEqual(reloaded.lastSuccessfulSyncAt, lastSuccess)

        // Verify disk persistence via a new store instance
        let freshStore = TasksSyncStore(fileURL: fileURL)
        let fromDisk = await freshStore.loadAccountState(for: "alice@gmail.com")
        XCTAssertEqual(fromDisk, state)

        // Verify POSIX permissions are 0o600
        let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let posixPermissions = try XCTUnwrap(attributes[.posixPermissions] as? NSNumber)
        XCTAssertEqual(posixPermissions.intValue & 0o777, 0o600)
    }

    func testMultiAccountIsolationAndReset() async throws {
        let fileURL = makeTempFileURL()
        let store = TasksSyncStore(fileURL: fileURL)

        let aliceRecord = TasksSyncRecord(
            googleTaskListId: "alice-list",
            googleTaskId: "alice-task",
            appleReminderIdentifier: "alice-rem",
            appleReminderExternalIdentifier: nil,
            appleCalendarIdentifier: "alice-cal",
            origin: .googleTasks,
            lastSyncedGoogleUpdated: "2026-12-16T08:00:00.000Z",
            lastSyncedGoogleCompleted: false,
            lastSyncedTitle: "Alice task",
            lastSyncedNotes: nil,
            lastSyncedDueDateYMD: nil,
            isDeletedInReminders: false,
            lastSyncedAt: Date(timeIntervalSince1970: 1_735_000_000)
        )
        let aliceState = AccountTasksSyncState(
            records: [aliceRecord.recordKey: aliceRecord],
            lastSuccessfulSyncAt: Date(timeIntervalSince1970: 1_735_000_010)
        )

        let bobRecord = TasksSyncRecord(
            googleTaskListId: "bob-list",
            googleTaskId: "bob-task",
            appleReminderIdentifier: "bob-rem",
            appleReminderExternalIdentifier: "bob-ext",
            appleCalendarIdentifier: "bob-cal",
            origin: .appleReminders,
            lastSyncedGoogleUpdated: "2026-12-16T09:00:00.000Z",
            lastSyncedGoogleCompleted: true,
            lastSyncedTitle: "Bob task",
            lastSyncedNotes: "Bob notes",
            lastSyncedDueDateYMD: "2026-12-25",
            isDeletedInReminders: true,
            lastSyncedAt: Date(timeIntervalSince1970: 1_735_000_500)
        )
        let bobState = AccountTasksSyncState(
            records: [bobRecord.recordKey: bobRecord],
            lastSuccessfulSyncAt: Date(timeIntervalSince1970: 1_735_000_510)
        )

        try await store.saveAccountState(aliceState, for: "Alice@Gmail.com")
        try await store.saveAccountState(bobState, for: "Bob@Gmail.com")

        let loadedAlice = await store.loadAccountState(for: "alice@gmail.com")
        let loadedBob = await store.loadAccountState(for: "bob@gmail.com")
        XCTAssertEqual(loadedAlice, aliceState)
        XCTAssertEqual(loadedBob, bobState)

        try await store.resetAccountState(for: "alice@gmail.com")

        let afterResetAlice = await store.loadAccountState(for: "alice@gmail.com")
        let afterResetBob = await store.loadAccountState(for: "bob@gmail.com")
        XCTAssertEqual(afterResetAlice, AccountTasksSyncState())
        XCTAssertEqual(afterResetBob, bobState)

        // Verify persisted state via a new store instance
        let freshStore = TasksSyncStore(fileURL: fileURL)
        let diskAlice = await freshStore.loadAccountState(for: "alice@gmail.com")
        let diskBob = await freshStore.loadAccountState(for: "bob@gmail.com")
        XCTAssertEqual(diskAlice, AccountTasksSyncState())
        XCTAssertEqual(diskBob, bobState)
    }

    func testCorruptFileFallsBackToEmptyState() async throws {
        let fileURL = makeTempFileURL()
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("{ invalid json !!!".utf8).write(to: fileURL, options: .atomic)

        let store = TasksSyncStore(fileURL: fileURL)
        let loaded = await store.loadAccountState(for: "alice@gmail.com")
        XCTAssertEqual(loaded, AccountTasksSyncState())

        let record = TasksSyncRecord(
            googleTaskListId: "list-1",
            googleTaskId: "task-1",
            appleReminderIdentifier: "rem-1",
            appleReminderExternalIdentifier: nil,
            appleCalendarIdentifier: "cal-1",
            origin: .googleTasks,
            lastSyncedGoogleUpdated: nil,
            lastSyncedGoogleCompleted: false,
            lastSyncedTitle: "Recovered task",
            lastSyncedNotes: nil,
            lastSyncedDueDateYMD: nil,
            isDeletedInReminders: false,
            lastSyncedAt: Date(timeIntervalSince1970: 1_735_001_000)
        )
        let newState = AccountTasksSyncState(
            records: [record.recordKey: record],
            lastSuccessfulSyncAt: Date(timeIntervalSince1970: 1_735_001_010)
        )

        try await store.saveAccountState(newState, for: "alice@gmail.com")

        let reloaded = await store.loadAccountState(for: "alice@gmail.com")
        XCTAssertEqual(reloaded, newState)

        let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let posixPermissions = try XCTUnwrap(attributes[.posixPermissions] as? NSNumber)
        XCTAssertEqual(posixPermissions.intValue & 0o777, 0o600)
    }
}
