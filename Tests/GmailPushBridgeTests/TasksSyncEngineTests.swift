import Foundation
import XCTest
@testable import GmailPushBridge

final class TasksSyncEngineTests: XCTestCase {
    private func makeTempStore() -> TasksSyncStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TasksSyncEngineTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return TasksSyncStore(
            fileURL: dir.appendingPathComponent("tasks-sync-state.json", isDirectory: false)
        )
    }

    // MARK: - 1. Initial Sync Import & Filtering

    func testInitialSyncImportsOpenTasksAndSkipsCompletedDeletedAndHidden() async throws {
        let google = MockGoogleTasksAPI()
        google.setLists([
            GoogleTaskList(id: "list-1", title: "My Tasks")
        ])
        google.setTasks([
            GoogleTask(
                id: "t-open",
                title: "Buy milk",
                notes: "2% organic",
                status: "needsAction",
                due: "2026-12-20T00:00:00.000Z",
                updated: "2026-12-16T10:00:00.000Z"
            ),
            GoogleTask(
                id: "t-completed",
                title: "Already done",
                status: "completed",
                completed: "2026-12-15T12:00:00.000Z",
                updated: "2026-12-15T12:00:00.000Z"
            ),
            GoogleTask(
                id: "t-deleted",
                title: "Trashed task",
                status: "needsAction",
                updated: "2026-12-15T13:00:00.000Z",
                deleted: true
            ),
            GoogleTask(
                id: "t-hidden",
                title: "Hidden task",
                status: "needsAction",
                updated: "2026-12-15T14:00:00.000Z",
                hidden: true
            )
        ], forList: "list-1")

        let reminders = MockAppleRemindersBridge()
        let store = makeTempStore()
        let engine = TasksSyncEngine(googleClient: google, remindersBridge: reminders, store: store)
        let config = TasksSyncConfiguration(
            accountEmail: "Alice@Gmail.com",
            targetRemindersListIdentifier: "",
            targetRemindersListName: ""
        )

        let result = try await engine.runSync(config: config)

        XCTAssertEqual(result.createdCount, 1)
        XCTAssertEqual(result.updatedCount, 0)
        XCTAssertEqual(result.completedInGoogleCount, 0)
        XCTAssertEqual(result.completedInAppleCount, 0)
        XCTAssertEqual(result.deletedInAppleCount, 0)
        XCTAssertEqual(result.tombstonedCount, 0)
        XCTAssertEqual(result.trackedCount, 1)
        XCTAssertTrue(result.listErrors.isEmpty)

        XCTAssertEqual(reminders.createCalls.count, 1)
        XCTAssertEqual(reminders.createCalls.first?.title, "Buy milk")
        XCTAssertEqual(reminders.createCalls.first?.notes, "2% organic")
        XCTAssertEqual(reminders.createCalls.first?.dueDateYMD, "2026-12-20")
        XCTAssertEqual(reminders.createCalls.first?.calendarId, "cal-default")

        let allReminders = reminders.allReminders()
        XCTAssertEqual(allReminders.count, 1)
        XCTAssertEqual(allReminders.first?.dueDateComponents?.year, 2026)
        XCTAssertEqual(allReminders.first?.dueDateComponents?.month, 12)
        XCTAssertEqual(allReminders.first?.dueDateComponents?.day, 20)
        XCTAssertNil(allReminders.first?.dueDateComponents?.hour)

        let savedState = await store.loadAccountState(for: "alice@gmail.com")
        XCTAssertEqual(savedState.records.count, 1)
        let record = try XCTUnwrap(savedState.records["list-1::t-open"])
        XCTAssertEqual(record.appleCalendarIdentifier, "cal-default")
        XCTAssertEqual(record.origin, .googleTasks)
        XCTAssertEqual(record.lastSyncedTitle, "Buy milk")
        XCTAssertEqual(record.lastSyncedNotes, "2% organic")
        XCTAssertEqual(record.lastSyncedDueDateYMD, "2026-12-20")
        XCTAssertFalse(record.lastSyncedGoogleCompleted)
        XCTAssertFalse(record.isDeletedInReminders)

        // Second sync without changes is a no-op
        let second = try await engine.runSync(config: config)
        XCTAssertEqual(second.createdCount, 0)
        XCTAssertEqual(second.updatedCount, 0)
        XCTAssertEqual(second.trackedCount, 1)
        XCTAssertEqual(reminders.allReminders().count, 1)
    }

    // MARK: - 2. Subtasks & Notes Formatting

    func testSubtasksPrependParentTitleToNotes() async throws {
        XCTAssertEqual(
            TasksSyncEngine.formatReminderNotes(googleNotes: "Include changelog", parentTitle: "Launch app"),
            "Subtask of: Launch app\n\nInclude changelog"
        )
        XCTAssertEqual(
            TasksSyncEngine.formatReminderNotes(googleNotes: nil, parentTitle: "Launch app"),
            "Subtask of: Launch app"
        )
        XCTAssertEqual(
            TasksSyncEngine.formatReminderNotes(googleNotes: "", parentTitle: "Launch app"),
            "Subtask of: Launch app"
        )
        XCTAssertEqual(
            TasksSyncEngine.formatReminderNotes(googleNotes: "Solo note", parentTitle: nil),
            "Solo note"
        )
        XCTAssertNil(TasksSyncEngine.formatReminderNotes(googleNotes: "", parentTitle: nil))

        let google = MockGoogleTasksAPI()
        google.setLists([GoogleTaskList(id: "list-1", title: "Work")])
        google.setTasks([
            GoogleTask(id: "parent-1", title: "Launch app", status: "needsAction"),
            GoogleTask(
                id: "sub-with-notes",
                title: "Write release notes",
                notes: "Include changelog",
                status: "needsAction",
                parent: "parent-1"
            ),
            GoogleTask(
                id: "sub-no-notes",
                title: "Tag commit",
                notes: nil,
                status: "needsAction",
                parent: "parent-1"
            ),
            GoogleTask(
                id: "sub-orphan-with-notes",
                title: "Orphan subtask",
                notes: "Original note",
                status: "needsAction",
                parent: "missing-parent"
            ),
            GoogleTask(
                id: "sub-orphan-no-notes",
                title: "Orphan plain",
                notes: nil,
                status: "needsAction",
                parent: "missing-parent"
            )
        ], forList: "list-1")

        let reminders = MockAppleRemindersBridge()
        let store = makeTempStore()
        let engine = TasksSyncEngine(googleClient: google, remindersBridge: reminders, store: store)
        let config = TasksSyncConfiguration(
            accountEmail: "user@gmail.com",
            targetRemindersListIdentifier: "",
            targetRemindersListName: ""
        )

        let result = try await engine.runSync(config: config)
        XCTAssertEqual(result.createdCount, 5)

        let byTitle = Dictionary(uniqueKeysWithValues: reminders.allReminders().map { ($0.title, $0) })
        XCTAssertEqual(byTitle["Write release notes"]?.notes, "Subtask of: Launch app\n\nInclude changelog")
        XCTAssertEqual(byTitle["Tag commit"]?.notes, "Subtask of: Launch app")
        XCTAssertEqual(byTitle["Orphan subtask"]?.notes, "Original note")
        XCTAssertNil(byTitle["Orphan plain"]?.notes)
    }

    // MARK: - 3. Bidirectional Completion: Apple -> Google

    func testCompletionInAppleRemindersPatchesGoogleAndUncompletionReopensWithNil() async throws {
        let google = MockGoogleTasksAPI()
        google.setLists([GoogleTaskList(id: "list-1", title: "Personal")])
        google.setTasks([
            GoogleTask(
                id: "t1",
                title: "Pay rent",
                status: "needsAction",
                updated: "2026-12-16T10:00:00.000Z"
            )
        ], forList: "list-1")

        let reminders = MockAppleRemindersBridge()
        let store = makeTempStore()
        let engine = TasksSyncEngine(googleClient: google, remindersBridge: reminders, store: store)
        let config = TasksSyncConfiguration(
            accountEmail: "user@gmail.com",
            targetRemindersListIdentifier: "",
            targetRemindersListName: ""
        )

        _ = try await engine.runSync(config: config)
        let reminderId = try XCTUnwrap(reminders.allReminders().first?.identifier)

        // Complete in Apple Reminders
        let completedDate = Date(timeIntervalSince1970: 1_797_450_000)
        _ = try reminders.updateReminder(
            identifier: reminderId,
            patch: AppleReminderPatch(isCompleted: true, completionDate: .some(completedDate))
        )

        let completePass = try await engine.runSync(config: config)
        XCTAssertEqual(completePass.completedInGoogleCount, 1)
        XCTAssertEqual(google.patchCalls.count, 1)
        XCTAssertEqual(google.patchCalls[0].listId, "list-1")
        XCTAssertEqual(google.patchCalls[0].taskId, "t1")
        XCTAssertTrue(google.patchCalls[0].isCompleted)
        XCTAssertEqual(google.patchCalls[0].completedAt, completedDate)

        // Verify next poll does not re-patch or trigger content update
        let steadyPass = try await engine.runSync(config: config)
        XCTAssertEqual(steadyPass.completedInGoogleCount, 0)
        XCTAssertEqual(steadyPass.updatedCount, 0)
        XCTAssertEqual(google.patchCalls.count, 1)

        // Uncomplete in Apple Reminders
        _ = try reminders.updateReminder(
            identifier: reminderId,
            patch: AppleReminderPatch(isCompleted: false, completionDate: .some(nil))
        )

        _ = try await engine.runSync(config: config)
        XCTAssertEqual(google.patchCalls.count, 2)
        XCTAssertEqual(google.patchCalls[1].listId, "list-1")
        XCTAssertEqual(google.patchCalls[1].taskId, "t1")
        XCTAssertFalse(google.patchCalls[1].isCompleted)
        XCTAssertNil(google.patchCalls[1].completedAt)

        let state = await store.loadAccountState(for: "user@gmail.com")
        let record = try XCTUnwrap(state.records["list-1::t1"])
        XCTAssertFalse(record.lastSyncedGoogleCompleted)
    }

    // MARK: - 4. Bidirectional Completion: Google -> Apple

    func testCompletionAndReopenInGoogleUpdatesAppleReminder() async throws {
        let google = MockGoogleTasksAPI()
        google.setLists([GoogleTaskList(id: "list-1", title: "Personal")])
        google.setTasks([
            GoogleTask(
                id: "t1",
                title: "Call dentist",
                status: "needsAction",
                updated: "2026-12-16T10:00:00.000Z"
            )
        ], forList: "list-1")

        let reminders = MockAppleRemindersBridge()
        let store = makeTempStore()
        let engine = TasksSyncEngine(googleClient: google, remindersBridge: reminders, store: store)
        let config = TasksSyncConfiguration(
            accountEmail: "user@gmail.com",
            targetRemindersListIdentifier: "",
            targetRemindersListName: ""
        )

        _ = try await engine.runSync(config: config)
        reminders.clearCallLogs()

        // Completed in Google Tasks
        google.setTasks([
            GoogleTask(
                id: "t1",
                title: "Call dentist",
                status: "completed",
                completed: "2026-12-16T11:30:00.000Z",
                updated: "2026-12-16T11:30:00.000Z"
            )
        ], forList: "list-1")

        let completedResult = try await engine.runSync(config: config)
        XCTAssertEqual(completedResult.completedInAppleCount, 1)
        XCTAssertEqual(completedResult.updatedCount, 0)
        XCTAssertTrue(google.patchCalls.isEmpty)

        let completedReminder = try XCTUnwrap(reminders.allReminders().first)
        XCTAssertTrue(completedReminder.isCompleted)
        XCTAssertNotNil(completedReminder.completionDate)

        // Reopened in Google Tasks
        google.setTasks([
            GoogleTask(
                id: "t1",
                title: "Call dentist",
                status: "needsAction",
                completed: nil,
                updated: "2026-12-16T12:00:00.000Z"
            )
        ], forList: "list-1")

        _ = try await engine.runSync(config: config)
        XCTAssertTrue(google.patchCalls.isEmpty)

        let reopenedReminder = try XCTUnwrap(reminders.allReminders().first)
        XCTAssertFalse(reopenedReminder.isCompleted)
        XCTAssertNil(reopenedReminder.completionDate)

        let state = await store.loadAccountState(for: "user@gmail.com")
        let record = try XCTUnwrap(state.records["list-1::t1"])
        XCTAssertFalse(record.lastSyncedGoogleCompleted)
        XCTAssertEqual(record.lastSyncedGoogleUpdated, "2026-12-16T12:00:00.000Z")
    }

    // MARK: - 5. Content & Due Date Reconciliation

    func testContentUpdateFromGooglePreservesLocalDueTimeWhenDueDateUnchanged() async throws {
        let google = MockGoogleTasksAPI()
        google.setLists([GoogleTaskList(id: "list-1", title: "Personal")])
        google.setTasks([
            GoogleTask(
                id: "t1",
                title: "Submit report",
                notes: "Draft v1",
                status: "needsAction",
                due: "2026-12-20T00:00:00.000Z",
                updated: "2026-12-16T09:00:00.000Z"
            )
        ], forList: "list-1")

        let reminders = MockAppleRemindersBridge()
        let store = makeTempStore()
        let engine = TasksSyncEngine(googleClient: google, remindersBridge: reminders, store: store)
        let config = TasksSyncConfiguration(
            accountEmail: "user@gmail.com",
            targetRemindersListIdentifier: "",
            targetRemindersListName: ""
        )

        _ = try await engine.runSync(config: config)
        let reminderId = try XCTUnwrap(reminders.allReminders().first?.identifier)

        // User enriches Apple Reminder with a local due time 14:45
        try reminders.setReminderDueTime(identifier: reminderId, hour: 14, minute: 45)
        reminders.clearCallLogs()

        // Title & notes change in Google while due remains 2026-12-20
        google.setTasks([
            GoogleTask(
                id: "t1",
                title: "Submit final report",
                notes: "Draft v2",
                status: "needsAction",
                due: "2026-12-20T00:00:00.000Z",
                updated: "2026-12-16T10:00:00.000Z"
            )
        ], forList: "list-1")

        let titleNoteResult = try await engine.runSync(config: config)
        XCTAssertEqual(titleNoteResult.updatedCount, 1)
        XCTAssertEqual(reminders.updateCalls.count, 1)
        let patch1 = try XCTUnwrap(reminders.updateCalls.first?.patch)
        XCTAssertEqual(patch1.title, "Submit final report")
        XCTAssertEqual(patch1.notes, .some("Draft v2"))
        XCTAssertEqual(patch1.dueDateYMDUpdate, .unchanged)

        let afterContentEdit = try XCTUnwrap(reminders.allReminders().first)
        XCTAssertEqual(afterContentEdit.dueDateComponents?.year, 2026)
        XCTAssertEqual(afterContentEdit.dueDateComponents?.month, 12)
        XCTAssertEqual(afterContentEdit.dueDateComponents?.day, 20)
        XCTAssertEqual(afterContentEdit.dueDateComponents?.hour, 14)
        XCTAssertEqual(afterContentEdit.dueDateComponents?.minute, 45)

        // Due date changes to 2026-12-25 -> .setYMD("2026-12-25") and local time still preserved
        reminders.clearCallLogs()
        google.setTasks([
            GoogleTask(
                id: "t1",
                title: "Submit final report",
                notes: "Draft v2",
                status: "needsAction",
                due: "2026-12-25T00:00:00.000Z",
                updated: "2026-12-16T11:00:00.000Z"
            )
        ], forList: "list-1")

        let dueChangeResult = try await engine.runSync(config: config)
        XCTAssertEqual(dueChangeResult.updatedCount, 1)
        XCTAssertEqual(reminders.updateCalls.count, 1)
        XCTAssertEqual(reminders.updateCalls.first?.patch.dueDateYMDUpdate, .setYMD("2026-12-25"))

        let afterDateChange = try XCTUnwrap(reminders.allReminders().first)
        XCTAssertEqual(afterDateChange.dueDateComponents?.year, 2026)
        XCTAssertEqual(afterDateChange.dueDateComponents?.month, 12)
        XCTAssertEqual(afterDateChange.dueDateComponents?.day, 25)
        XCTAssertEqual(afterDateChange.dueDateComponents?.hour, 14)
        XCTAssertEqual(afterDateChange.dueDateComponents?.minute, 45)

        // Due date cleared in Google -> .clear
        reminders.clearCallLogs()
        google.setTasks([
            GoogleTask(
                id: "t1",
                title: "Submit final report",
                notes: "Draft v2",
                status: "needsAction",
                due: nil,
                updated: "2026-12-16T12:00:00.000Z"
            )
        ], forList: "list-1")

        let dueClearResult = try await engine.runSync(config: config)
        XCTAssertEqual(dueClearResult.updatedCount, 1)
        XCTAssertEqual(reminders.updateCalls.count, 1)
        XCTAssertEqual(reminders.updateCalls.first?.patch.dueDateYMDUpdate, .clear)
        XCTAssertNil(reminders.allReminders().first?.dueDateComponents)
    }

    // MARK: - 6. Google Deletion Removes Apple Reminder & Prunes Record

    func testGoogleDeletionDeletesAppleReminderAndPrunesRecord() async throws {
        let google = MockGoogleTasksAPI()
        google.setLists([GoogleTaskList(id: "list-1", title: "Personal")])
        google.setTasks([
            GoogleTask(id: "t1", title: "Deleted flag", status: "needsAction"),
            GoogleTask(id: "t2", title: "Omitted from list", status: "needsAction")
        ], forList: "list-1")

        let reminders = MockAppleRemindersBridge()
        let store = makeTempStore()
        let engine = TasksSyncEngine(googleClient: google, remindersBridge: reminders, store: store)
        let config = TasksSyncConfiguration(
            accountEmail: "user@gmail.com",
            targetRemindersListIdentifier: "",
            targetRemindersListName: ""
        )

        let initial = try await engine.runSync(config: config)
        XCTAssertEqual(initial.createdCount, 2)
        XCTAssertEqual(reminders.allReminders().count, 2)

        // t1 marked deleted: true, t2 omitted completely
        google.setTasks([
            GoogleTask(id: "t1", title: "Deleted flag", status: "needsAction", deleted: true)
        ], forList: "list-1")

        let deletePass = try await engine.runSync(config: config)
        XCTAssertEqual(deletePass.deletedInAppleCount, 2)
        XCTAssertEqual(deletePass.trackedCount, 0)
        XCTAssertTrue(reminders.allReminders().isEmpty)

        let savedState = await store.loadAccountState(for: "user@gmail.com")
        XCTAssertTrue(savedState.records.isEmpty)
    }

    // MARK: - 7. Individual Reminder Deletion Tombstones Without Deleting Google

    func testIndividualReminderDeletionInExistingListTombstonesWithoutDeletingGoogle() async throws {
        let google = MockGoogleTasksAPI()
        google.setLists([GoogleTaskList(id: "list-1", title: "Personal")])
        google.setTasks([
            GoogleTask(id: "t1", title: "Keep in Google", status: "needsAction")
        ], forList: "list-1")

        let reminders = MockAppleRemindersBridge()
        let store = makeTempStore()
        let engine = TasksSyncEngine(googleClient: google, remindersBridge: reminders, store: store)
        let config = TasksSyncConfiguration(
            accountEmail: "user@gmail.com",
            targetRemindersListIdentifier: "",
            targetRemindersListName: ""
        )

        _ = try await engine.runSync(config: config)
        let reminderId = try XCTUnwrap(reminders.allReminders().first?.identifier)

        // User deletes individual reminder in Apple Reminders while list still exists
        try reminders.deleteReminder(identifier: reminderId)

        let tombstonePass = try await engine.runSync(config: config)
        XCTAssertEqual(tombstonePass.tombstonedCount, 1)
        XCTAssertEqual(tombstonePass.createdCount, 0)
        XCTAssertEqual(tombstonePass.trackedCount, 0)
        XCTAssertTrue(google.patchCalls.isEmpty)
        XCTAssertTrue(reminders.allReminders().isEmpty)

        let tombstonedState = await store.loadAccountState(for: "user@gmail.com")
        let tombstonedRecord = try XCTUnwrap(tombstonedState.records["list-1::t1"])
        XCTAssertTrue(tombstonedRecord.isDeletedInReminders)

        // Subsequent poll still sees open Google task -> must NOT recreate
        let nextPass = try await engine.runSync(config: config)
        XCTAssertEqual(nextPass.createdCount, 0)
        XCTAssertEqual(nextPass.tombstonedCount, 0)
        XCTAssertTrue(reminders.allReminders().isEmpty)
        XCTAssertTrue(google.patchCalls.isEmpty)

        // Once Google deletes the task, tombstone is pruned
        google.setTasks([
            GoogleTask(id: "t1", title: "Keep in Google", status: "needsAction", deleted: true)
        ], forList: "list-1")

        let prunePass = try await engine.runSync(config: config)
        XCTAssertEqual(prunePass.deletedInAppleCount, 0)
        let prunedState = await store.loadAccountState(for: "user@gmail.com")
        XCTAssertTrue(prunedState.records.isEmpty)
    }

    // MARK: - 8. Deleted Custom Target List Pauses Without Tombstoning & Recovers

    func testDeletedCustomTargetListPausesWithoutTombstoningThenRecoversOnNewList() async throws {
        let google = MockGoogleTasksAPI()
        google.setLists([GoogleTaskList(id: "list-1", title: "Personal")])
        google.setTasks([
            GoogleTask(id: "t-open", title: "Open task", status: "needsAction", updated: "T1"),
            GoogleTask(id: "t-done", title: "Completed task", status: "needsAction", updated: "T1")
        ], forList: "list-1")

        let reminders = MockAppleRemindersBridge()
        reminders.addCalendar(id: "cal-custom", title: "Custom List", writable: true)

        let store = makeTempStore()
        let engine = TasksSyncEngine(googleClient: google, remindersBridge: reminders, store: store)
        let customConfig = TasksSyncConfiguration(
            accountEmail: "user@gmail.com",
            targetRemindersListIdentifier: "cal-custom",
            targetRemindersListName: "Custom List"
        )

        let initial = try await engine.runSync(config: customConfig)
        XCTAssertEqual(initial.createdCount, 2)

        // Mark t-done completed in Google and sync so both are tracked in cal-custom
        google.setTasks([
            GoogleTask(id: "t-open", title: "Open task", status: "needsAction", updated: "T1"),
            GoogleTask(id: "t-done", title: "Completed task", status: "completed", completed: "2026-12-16T11:00:00.000Z", updated: "T2")
        ], forList: "list-1")
        _ = try await engine.runSync(config: customConfig)

        // Delete the entire custom list in Apple Reminders
        reminders.removeCalendarAndReminders(id: "cal-custom")

        // Pass pauses with targetListNotFound without tombstoning
        do {
            _ = try await engine.runSync(config: customConfig)
            XCTFail("Expected targetListNotFound error")
        } catch let error as AppleRemindersError {
            XCTAssertEqual(
                error,
                .targetListNotFound(identifier: "cal-custom", name: "Custom List")
            )
        }

        let pausedState = await store.loadAccountState(for: "user@gmail.com")
        XCTAssertEqual(pausedState.records["list-1::t-open"]?.isDeletedInReminders, false)
        XCTAssertEqual(pausedState.records["list-1::t-done"]?.isDeletedInReminders, false)

        // User switches to a valid replacement list
        reminders.addCalendar(id: "cal-new", title: "Replacement List", writable: true)
        let recoveryConfig = TasksSyncConfiguration(
            accountEmail: "user@gmail.com",
            targetRemindersListIdentifier: "cal-new",
            targetRemindersListName: "Replacement List"
        )

        let recovery = try await engine.runSync(config: recoveryConfig)
        XCTAssertEqual(recovery.createdCount, 1)
        XCTAssertEqual(recovery.tombstonedCount, 0)
        XCTAssertEqual(recovery.trackedCount, 1)

        let recoveredReminders = reminders.allReminders()
        XCTAssertEqual(recoveredReminders.count, 1)
        XCTAssertEqual(recoveredReminders.first?.title, "Open task")
        XCTAssertEqual(recoveredReminders.first?.calendarIdentifier, "cal-new")

        let recoveredState = await store.loadAccountState(for: "user@gmail.com")
        XCTAssertEqual(recoveredState.records.count, 1)
        let openRecord = try XCTUnwrap(recoveredState.records["list-1::t-open"])
        XCTAssertEqual(openRecord.appleCalendarIdentifier, "cal-new")
        XCTAssertFalse(openRecord.isDeletedInReminders)
        XCTAssertNil(recoveredState.records["list-1::t-done"])
    }

    // MARK: - 9. Transient List Fetch Failure Isolation

    func testTransientListFetchFailureDoesNotDeleteTrackedRemindersInFailedList() async throws {
        let google = MockGoogleTasksAPI()
        google.setLists([
            GoogleTaskList(id: "list-a", title: "List A"),
            GoogleTaskList(id: "list-b", title: "List B")
        ])
        google.setTasks([
            GoogleTask(id: "t-a1", title: "Task A1", status: "needsAction")
        ], forList: "list-a")
        google.setTasks([
            GoogleTask(id: "t-b1", title: "Task B1", status: "needsAction")
        ], forList: "list-b")

        let reminders = MockAppleRemindersBridge()
        let store = makeTempStore()
        let engine = TasksSyncEngine(googleClient: google, remindersBridge: reminders, store: store)
        let config = TasksSyncConfiguration(
            accountEmail: "user@gmail.com",
            targetRemindersListIdentifier: "",
            targetRemindersListName: ""
        )

        let initial = try await engine.runSync(config: config)
        XCTAssertEqual(initial.createdCount, 2)
        XCTAssertEqual(reminders.allReminders().count, 2)

        // List A deletes t-a1 and adds t-a2; List B fails with network error
        google.setTasks([
            GoogleTask(id: "t-a2", title: "Task A2", status: "needsAction")
        ], forList: "list-a")
        google.setFetchError(GoogleTasksError.networkError("Timed out"), forList: "list-b")

        let partial = try await engine.runSync(config: config)
        XCTAssertEqual(partial.createdCount, 1)
        XCTAssertEqual(partial.deletedInAppleCount, 1)
        XCTAssertEqual(partial.trackedCount, 2)
        XCTAssertEqual(partial.listErrors.count, 1)
        XCTAssertTrue(partial.listErrors[0].contains("List B"))

        let titles = Set(reminders.allReminders().map(\.title))
        XCTAssertEqual(titles, ["Task A2", "Task B1"])

        let state = await store.loadAccountState(for: "user@gmail.com")
        XCTAssertNotNil(state.records["list-a::t-a2"])
        XCTAssertNotNil(state.records["list-b::t-b1"])
        XCTAssertNil(state.records["list-a::t-a1"])
    }

    // MARK: - 10. Concurrent Sync Calls Serialize & Coalesce

    func testConcurrentSyncCallsSerializeAndCoalesce() async throws {
        let gate = SyncConcurrencyGate()
        let google = MockGoogleTasksAPI()
        google.setLists([GoogleTaskList(id: "list-1", title: "Personal")])
        google.setTasks([
            GoogleTask(id: "t1", title: "Single task", status: "needsAction")
        ], forList: "list-1")
        google.onFetchTaskLists = { callNumber in
            if callNumber == 1 {
                await gate.enterAndWaitForRelease()
            }
        }

        let reminders = MockAppleRemindersBridge()
        let store = makeTempStore()
        let engine = TasksSyncEngine(googleClient: google, remindersBridge: reminders, store: store)
        let config = TasksSyncConfiguration(
            accountEmail: "user@gmail.com",
            targetRemindersListIdentifier: "",
            targetRemindersListName: ""
        )

        let task1 = Task { try await engine.runSync(config: config) }
        await gate.waitUntilEntered()

        let task2 = Task { try await engine.runSync(config: config) }
        let task3 = Task { try await engine.runSync(config: config) }

        // Ensure task2 and task3 have both queued while Pass 1 is in flight
        let deadline = Date().addingTimeInterval(2.0)
        while await engine.queuedFollowUpCount < 2, Date() < deadline {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        let queuedCount = await engine.queuedFollowUpCount
        XCTAssertEqual(queuedCount, 2)

        await gate.release()

        let r1 = try await task1.value
        let r2 = try await task2.value
        let r3 = try await task3.value

        XCTAssertEqual(google.maxConcurrentFetchListsCount, 1)
        XCTAssertEqual(google.fetchTaskListsCallCount, 2)
        XCTAssertEqual(reminders.allReminders().count, 1)

        XCTAssertEqual(r1.createdCount, 1)
        XCTAssertEqual(r1.trackedCount, 1)
        XCTAssertEqual(r2.createdCount, 0)
        XCTAssertEqual(r2.trackedCount, 1)
        XCTAssertEqual(r3.createdCount, 0)
        XCTAssertEqual(r3.trackedCount, 1)
    }

    // MARK: - 11. Edge Cases: External ID Fallback, Simultaneous Completion & Deleted Google List

    func testExternalIdentifierFallbackAndBothCompletedSimultaneously() async throws {
        let google = MockGoogleTasksAPI()
        google.setLists([GoogleTaskList(id: "list-1", title: "Personal")])
        google.setTasks([
            GoogleTask(id: "t1", title: "Sync me", notes: "Initial", status: "needsAction", updated: "T1")
        ], forList: "list-1")

        let reminders = MockAppleRemindersBridge()
        let store = makeTempStore()
        let engine = TasksSyncEngine(googleClient: google, remindersBridge: reminders, store: store)
        let config = TasksSyncConfiguration(
            accountEmail: "user@gmail.com",
            targetRemindersListIdentifier: "",
            targetRemindersListName: ""
        )

        _ = try await engine.runSync(config: config)
        let oldId = try XCTUnwrap(reminders.allReminders().first?.identifier)
        try reminders.reassignLocalIdentifier(from: oldId, to: "rem-reindexed")

        // Both Apple and Google complete simultaneously, and Google clears notes
        _ = try reminders.updateReminder(
            identifier: "rem-reindexed",
            patch: AppleReminderPatch(isCompleted: true, completionDate: .some(Date()))
        )
        google.setTasks([
            GoogleTask(id: "t1", title: "Sync me", notes: nil, status: "completed", completed: "2026-12-16T15:00:00.000Z", updated: "T2")
        ], forList: "list-1")
        reminders.clearCallLogs()

        let result = try await engine.runSync(config: config)
        XCTAssertTrue(google.patchCalls.isEmpty)
        XCTAssertEqual(result.completedInGoogleCount, 0)
        XCTAssertEqual(result.completedInAppleCount, 0)
        XCTAssertEqual(result.updatedCount, 1)

        let updatedReminder = try XCTUnwrap(reminders.allReminders().first)
        XCTAssertEqual(updatedReminder.identifier, "rem-reindexed")
        XCTAssertNil(updatedReminder.notes)
        XCTAssertTrue(updatedReminder.isCompleted)

        let state = await store.loadAccountState(for: "user@gmail.com")
        let record = try XCTUnwrap(state.records["list-1::t1"])
        XCTAssertEqual(record.appleReminderIdentifier, "rem-reindexed")
        XCTAssertTrue(record.lastSyncedGoogleCompleted)
        XCTAssertNil(record.lastSyncedNotes)
    }

    func testDeletedGoogleTaskListDeletesAppleRemindersAndPrunesRecords() async throws {
        let google = MockGoogleTasksAPI()
        google.setLists([
            GoogleTaskList(id: "list-1", title: "Keep"),
            GoogleTaskList(id: "list-2", title: "Drop")
        ])
        google.setTasks([GoogleTask(id: "t1", title: "Keep task", status: "needsAction")], forList: "list-1")
        google.setTasks([GoogleTask(id: "t2", title: "Drop task", status: "needsAction")], forList: "list-2")

        let reminders = MockAppleRemindersBridge()
        let store = makeTempStore()
        let engine = TasksSyncEngine(googleClient: google, remindersBridge: reminders, store: store)
        let config = TasksSyncConfiguration(
            accountEmail: "user@gmail.com",
            targetRemindersListIdentifier: "",
            targetRemindersListName: ""
        )

        let initial = try await engine.runSync(config: config)
        XCTAssertEqual(initial.createdCount, 2)

        // Delete entire list-2 in Google Tasks
        google.setLists([GoogleTaskList(id: "list-1", title: "Keep")])
        google.setTasks([], forList: "list-2")

        let pass2 = try await engine.runSync(config: config)
        XCTAssertEqual(pass2.deletedInAppleCount, 1)
        XCTAssertEqual(pass2.trackedCount, 1)
        XCTAssertEqual(reminders.allReminders().map(\.title), ["Keep task"])

        let state = await store.loadAccountState(for: "user@gmail.com")
        XCTAssertNotNil(state.records["list-1::t1"])
        XCTAssertNil(state.records["list-2::t2"])
    }

    // MARK: - 12. Auth & Configuration Error Propagation

    func testAuthAndConfigErrorsFromFetchTaskListsPropagateWithoutDeletingTrackedReminders() async throws {
        let google = MockGoogleTasksAPI()
        google.setLists([GoogleTaskList(id: "list-1", title: "Personal")])
        google.setTasks([GoogleTask(id: "t1", title: "Keep safe", status: "needsAction")], forList: "list-1")

        let reminders = MockAppleRemindersBridge()
        let store = makeTempStore()
        let engine = TasksSyncEngine(googleClient: google, remindersBridge: reminders, store: store)
        let config = TasksSyncConfiguration(
            accountEmail: "user@gmail.com",
            targetRemindersListIdentifier: "",
            targetRemindersListName: ""
        )

        _ = try await engine.runSync(config: config)
        XCTAssertEqual(reminders.allReminders().count, 1)

        let authErrors: [GoogleTasksError] = [
            .unauthorized("Token expired"),
            .insufficientScope("Missing tasks scope"),
            .apiNotEnabled("Tasks API disabled")
        ]

        for expectedError in authErrors {
            google.setFetchListsError(expectedError)
            do {
                _ = try await engine.runSync(config: config)
                XCTFail("Expected \(expectedError) to propagate from fetchTaskLists")
            } catch let error as GoogleTasksError {
                XCTAssertEqual(error, expectedError)
            }

            XCTAssertEqual(reminders.allReminders().map(\.title), ["Keep safe"])
            let state = await store.loadAccountState(for: "user@gmail.com")
            XCTAssertNotNil(state.records["list-1::t1"])
        }
    }

    func testAuthAndConfigErrorsMidPassFromFetchTasksPropagateAndPreserveEarlierListProgress() async throws {
        let authErrors: [GoogleTasksError] = [
            .unauthorized("Token expired mid-pass"),
            .insufficientScope("Missing tasks scope mid-pass"),
            .apiNotEnabled("Tasks API disabled mid-pass")
        ]

        for (index, expectedError) in authErrors.enumerated() {
            let google = MockGoogleTasksAPI()
            google.setLists([
                GoogleTaskList(id: "list-a", title: "List A"),
                GoogleTaskList(id: "list-b", title: "List B")
            ])
            google.setTasks([
                GoogleTask(id: "t-a1", title: "Task A1", status: "needsAction")
            ], forList: "list-a")
            google.setTasks([
                GoogleTask(id: "t-b1", title: "Task B1", status: "needsAction")
            ], forList: "list-b")

            let reminders = MockAppleRemindersBridge()
            let store = makeTempStore()
            let engine = TasksSyncEngine(googleClient: google, remindersBridge: reminders, store: store)
            let config = TasksSyncConfiguration(
                accountEmail: "user-\(index)@gmail.com",
                targetRemindersListIdentifier: "",
                targetRemindersListName: ""
            )

            let initial = try await engine.runSync(config: config)
            XCTAssertEqual(initial.createdCount, 2)

            // List A adds a new task while List B fails with an auth/configuration error
            google.setTasks([
                GoogleTask(id: "t-a1", title: "Task A1", status: "needsAction"),
                GoogleTask(id: "t-a2", title: "Task A2", status: "needsAction")
            ], forList: "list-a")
            google.setFetchError(expectedError, forList: "list-b")

            do {
                _ = try await engine.runSync(config: config)
                XCTFail("Expected \(expectedError) to propagate from fetchTasks(inList:)")
            } catch let error as GoogleTasksError {
                XCTAssertEqual(error, expectedError)
            }

            // Tracked reminders remain intact and List A's newly created reminder & record are persisted
            XCTAssertEqual(Set(reminders.allReminders().map(\.title)), ["Task A1", "Task A2", "Task B1"])
            let partialState = await store.loadAccountState(for: config.accountEmail)
            XCTAssertNotNil(partialState.records["list-a::t-a1"])
            XCTAssertNotNil(partialState.records["list-a::t-a2"])
            XCTAssertNotNil(partialState.records["list-b::t-b1"])

            // Recovery pass must not duplicate Task A2
            google.setFetchError(nil, forList: "list-b")
            let recovery = try await engine.runSync(config: config)
            XCTAssertEqual(recovery.createdCount, 0)
            XCTAssertEqual(recovery.trackedCount, 3)
            XCTAssertEqual(reminders.allReminders().count, 3)
        }
    }

    func testAppleRemindersNotAuthorizedPropagatesWithoutDeletingTrackedReminders() async throws {
        let google = MockGoogleTasksAPI()
        google.setLists([GoogleTaskList(id: "list-1", title: "Personal")])
        google.setTasks([GoogleTask(id: "t1", title: "Protected task", status: "needsAction")], forList: "list-1")

        let reminders = MockAppleRemindersBridge()
        let store = makeTempStore()
        let engine = TasksSyncEngine(googleClient: google, remindersBridge: reminders, store: store)
        let config = TasksSyncConfiguration(
            accountEmail: "user@gmail.com",
            targetRemindersListIdentifier: "",
            targetRemindersListName: ""
        )

        _ = try await engine.runSync(config: config)
        XCTAssertEqual(reminders.allReminders().count, 1)

        reminders.setAuthorizationState(.denied)
        do {
            _ = try await engine.runSync(config: config)
            XCTFail("Expected AppleRemindersError.notAuthorized")
        } catch let error as AppleRemindersError {
            XCTAssertEqual(error, .notAuthorized)
        }

        reminders.setAuthorizationState(.authorized)
        XCTAssertEqual(reminders.allReminders().map(\.title), ["Protected task"])
        let state = await store.loadAccountState(for: "user@gmail.com")
        XCTAssertNotNil(state.records["list-1::t1"])
    }

    func testGoogleOAuthErrorsMidPassFromFetchTasksAndPatchCompletionPropagate() async throws {
        let oauthErrors: [GoogleOAuthError] = [
            .noStoredTokens,
            .tokenExchangeFailed("invalid_grant: Token has been expired or revoked.")
        ]

        // 1. Mid-pass failure in fetchTasks(inList:)
        for (index, expectedError) in oauthErrors.enumerated() {
            let google = MockGoogleTasksAPI()
            google.setLists([
                GoogleTaskList(id: "list-a", title: "List A"),
                GoogleTaskList(id: "list-b", title: "List B")
            ])
            google.setTasks([
                GoogleTask(id: "t-a1", title: "Task A1", status: "needsAction")
            ], forList: "list-a")
            google.setTasks([
                GoogleTask(id: "t-b1", title: "Task B1", status: "needsAction")
            ], forList: "list-b")

            let reminders = MockAppleRemindersBridge()
            let store = makeTempStore()
            let engine = TasksSyncEngine(googleClient: google, remindersBridge: reminders, store: store)
            let config = TasksSyncConfiguration(accountEmail: "oauth-fetch-\(index)@gmail.com")

            _ = try await engine.runSync(config: config)

            google.setTasks([
                GoogleTask(id: "t-a1", title: "Task A1", status: "needsAction"),
                GoogleTask(id: "t-a2", title: "Task A2", status: "needsAction")
            ], forList: "list-a")
            google.setFetchError(expectedError, forList: "list-b")

            do {
                _ = try await engine.runSync(config: config)
                XCTFail("Expected \(expectedError) to propagate from fetchTasks(inList:)")
            } catch let error as GoogleOAuthError {
                XCTAssertEqual(error.localizedDescription, expectedError.localizedDescription)
            }

            XCTAssertEqual(Set(reminders.allReminders().map(\.title)), ["Task A1", "Task A2", "Task B1"])
            let savedState = await store.loadAccountState(for: config.accountEmail)
            XCTAssertNotNil(savedState.records["list-a::t-a2"])
            XCTAssertNotNil(savedState.records["list-b::t-b1"])
        }

        // 2. Mid-pass failure in patchTaskCompletion(listId:taskId:isCompleted:completedAt:)
        for (index, expectedError) in oauthErrors.enumerated() {
            let google = MockGoogleTasksAPI()
            google.setLists([GoogleTaskList(id: "list-1", title: "Personal")])
            google.setTasks([
                GoogleTask(id: "t1", title: "Complete me", status: "needsAction")
            ], forList: "list-1")

            let reminders = MockAppleRemindersBridge()
            let store = makeTempStore()
            let engine = TasksSyncEngine(googleClient: google, remindersBridge: reminders, store: store)
            let config = TasksSyncConfiguration(accountEmail: "oauth-patch-\(index)@gmail.com")

            _ = try await engine.runSync(config: config)
            let reminderId = try XCTUnwrap(reminders.allReminders().first?.identifier)
            _ = try reminders.updateReminder(
                identifier: reminderId,
                patch: AppleReminderPatch(isCompleted: true, completionDate: .some(Date()))
            )
            google.setPatchError(expectedError)

            do {
                _ = try await engine.runSync(config: config)
                XCTFail("Expected \(expectedError) to propagate from patchTaskCompletion")
            } catch let error as GoogleOAuthError {
                XCTAssertEqual(error.localizedDescription, expectedError.localizedDescription)
            }

            let savedState = await store.loadAccountState(for: config.accountEmail)
            let record = try XCTUnwrap(savedState.records["list-1::t1"])
            XCTAssertFalse(record.lastSyncedGoogleCompleted)
        }
    }
}

// MARK: - Test Doubles

private actor SyncConcurrencyGate {
    private var hasEntered = false
    private var enteredWaiter: CheckedContinuation<Void, Never>?
    private var isReleased = false
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func enterAndWaitForRelease() async {
        hasEntered = true
        enteredWaiter?.resume()
        enteredWaiter = nil
        if isReleased {
            return
        }
        await withCheckedContinuation { continuation in
            releaseWaiter = continuation
        }
    }

    func waitUntilEntered() async {
        if hasEntered {
            return
        }
        await withCheckedContinuation { continuation in
            enteredWaiter = continuation
        }
    }

    func release() {
        isReleased = true
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}

private final class MockGoogleTasksAPI: GoogleTasksAPI, @unchecked Sendable {
    private let lock = NSLock()
    private var lists: [GoogleTaskList] = []
    private var tasksByListId: [String: [GoogleTask]] = [:]
    private var fetchErrorsByListId: [String: Error] = [:]
    private var fetchListsError: Error?
    private var patchError: Error?
    private var _patchCalls: [(listId: String, taskId: String, isCompleted: Bool, completedAt: Date?)] = []
    private var _fetchTaskListsCallCount = 0
    private var _activeFetchListsCount = 0
    private var _maxConcurrentFetchListsCount = 0
    private var patchSeq = 0

    var onFetchTaskLists: (@Sendable (Int) async -> Void)?

    var patchCalls: [(listId: String, taskId: String, isCompleted: Bool, completedAt: Date?)] {
        lock.lock()
        defer { lock.unlock() }
        return _patchCalls
    }

    var fetchTaskListsCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _fetchTaskListsCallCount
    }

    var maxConcurrentFetchListsCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _maxConcurrentFetchListsCount
    }

    func setLists(_ lists: [GoogleTaskList]) {
        lock.lock()
        defer { lock.unlock() }
        self.lists = lists
    }

    func setTasks(_ tasks: [GoogleTask], forList listId: String) {
        lock.lock()
        defer { lock.unlock() }
        tasksByListId[listId] = tasks
    }

    func setFetchError(_ error: Error?, forList listId: String) {
        lock.lock()
        defer { lock.unlock() }
        fetchErrorsByListId[listId] = error
    }

    func setFetchListsError(_ error: Error?) {
        lock.lock()
        defer { lock.unlock() }
        fetchListsError = error
    }

    func setPatchError(_ error: Error?) {
        lock.lock()
        defer { lock.unlock() }
        patchError = error
    }

    func fetchTaskLists() async throws -> [GoogleTaskList] {
        let (callNumber, hook): (Int, (@Sendable (Int) async -> Void)?) = lock.withLock {
            _fetchTaskListsCallCount += 1
            _activeFetchListsCount += 1
            if _activeFetchListsCount > _maxConcurrentFetchListsCount {
                _maxConcurrentFetchListsCount = _activeFetchListsCount
            }
            return (_fetchTaskListsCallCount, onFetchTaskLists)
        }

        if let hook {
            await hook(callNumber)
        }

        return try lock.withLock {
            defer { _activeFetchListsCount -= 1 }
            if let fetchListsError {
                throw fetchListsError
            }
            return lists
        }
    }

    func fetchTasks(inList listId: String) async throws -> [GoogleTask] {
        try lock.withLock {
            if let error = fetchErrorsByListId[listId] {
                throw error
            }
            return tasksByListId[listId] ?? []
        }
    }

    func patchTaskCompletion(
        listId: String,
        taskId: String,
        isCompleted: Bool,
        completedAt: Date?
    ) async throws -> GoogleTask {
        try lock.withLock {
            _patchCalls.append((listId: listId, taskId: taskId, isCompleted: isCompleted, completedAt: completedAt))
            if let patchError {
                throw patchError
            }
            patchSeq += 1
            let newUpdated = "2026-12-16T20:00:0\(patchSeq).000Z"
            let newStatus = isCompleted ? "completed" : "needsAction"
            let completedString: String?
            if isCompleted {
                let formatter = ISO8601DateFormatter()
                formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                formatter.timeZone = TimeZone(secondsFromGMT: 0)
                completedString = formatter.string(from: completedAt ?? Date())
            } else {
                completedString = nil
            }

            var tasks = tasksByListId[listId] ?? []
            if let idx = tasks.firstIndex(where: { $0.id == taskId }) {
                let existing = tasks[idx]
                let updatedTask = GoogleTask(
                    id: existing.id,
                    title: existing.title,
                    notes: existing.notes,
                    status: newStatus,
                    due: existing.due,
                    completed: completedString,
                    updated: newUpdated,
                    parent: existing.parent,
                    deleted: existing.deleted,
                    hidden: existing.hidden
                )
                tasks[idx] = updatedTask
                tasksByListId[listId] = tasks
                return updatedTask
            }

            return GoogleTask(
                id: taskId,
                title: "",
                status: newStatus,
                completed: completedString,
                updated: newUpdated
            )
        }
    }
}

private final class MockAppleRemindersBridge: AppleRemindersProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var authState: RemindersAuthorizationState = .authorized
    private var calendars: [String: (title: String, writable: Bool)] = [
        "cal-default": (title: "Reminders", writable: true)
    ]
    private var defaultCalendarId: String? = "cal-default"
    private var reminders: [String: AppleReminderSnapshot] = [:]
    private var nextSeq = 0

    private var _createCalls: [(calendarId: String, title: String, notes: String?, dueDateYMD: String?)] = []
    private var _updateCalls: [(identifier: String, patch: AppleReminderPatch)] = []
    private var _deleteCalls: [String] = []

    var createCalls: [(calendarId: String, title: String, notes: String?, dueDateYMD: String?)] {
        lock.withLock { _createCalls }
    }

    var updateCalls: [(identifier: String, patch: AppleReminderPatch)] {
        lock.withLock { _updateCalls }
    }

    var deleteCalls: [String] {
        lock.withLock { _deleteCalls }
    }

    func allReminders() -> [AppleReminderSnapshot] {
        lock.withLock {
            reminders.values.sorted { $0.identifier < $1.identifier }
        }
    }

    func clearCallLogs() {
        lock.withLock {
            _createCalls.removeAll()
            _updateCalls.removeAll()
            _deleteCalls.removeAll()
        }
    }

    func addCalendar(id: String, title: String, writable: Bool) {
        lock.withLock {
            calendars[id] = (title: title, writable: writable)
        }
    }

    func removeCalendarAndReminders(id: String) {
        lock.withLock {
            calendars.removeValue(forKey: id)
            if defaultCalendarId == id {
                defaultCalendarId = nil
            }
            reminders = reminders.filter { $0.value.calendarIdentifier != id }
        }
    }

    func setReminderDueTime(identifier: String, hour: Int, minute: Int) throws {
        try lock.withLock {
            guard let existing = reminders[identifier] else {
                throw AppleRemindersError.reminderNotFound(identifier)
            }
            var comps = existing.dueDateComponents ?? DateComponents()
            comps.hour = hour
            comps.minute = minute
            reminders[identifier] = AppleReminderSnapshot(
                identifier: existing.identifier,
                externalIdentifier: existing.externalIdentifier,
                calendarIdentifier: existing.calendarIdentifier,
                title: existing.title,
                notes: existing.notes,
                isCompleted: existing.isCompleted,
                completionDate: existing.completionDate,
                dueDateComponents: comps
            )
        }
    }

    func reassignLocalIdentifier(from oldIdentifier: String, to newIdentifier: String) throws {
        try lock.withLock {
            guard let existing = reminders.removeValue(forKey: oldIdentifier) else {
                throw AppleRemindersError.reminderNotFound(oldIdentifier)
            }
            reminders[newIdentifier] = AppleReminderSnapshot(
                identifier: newIdentifier,
                externalIdentifier: existing.externalIdentifier,
                calendarIdentifier: existing.calendarIdentifier,
                title: existing.title,
                notes: existing.notes,
                isCompleted: existing.isCompleted,
                completionDate: existing.completionDate,
                dueDateComponents: existing.dueDateComponents
            )
        }
    }

    func setAuthorizationState(_ state: RemindersAuthorizationState) {
        lock.withLock {
            authState = state
        }
    }

    func authorizationState() -> RemindersAuthorizationState {
        lock.withLock { authState }
    }

    func requestAccess() async throws -> RemindersAuthorizationState {
        lock.withLock { authState }
    }

    func listWritableReminderLists() -> [AppleRemindersListInfo] {
        lock.withLock {
            guard authState == .authorized else { return [] }
            return calendars.compactMap { id, info in
                guard info.writable else { return nil }
                return AppleRemindersListInfo(
                    id: id,
                    title: info.title,
                    sourceTitle: "iCloud",
                    isDefault: id == defaultCalendarId
                )
            }
        }
    }

    func calendarExists(identifier: String) -> Bool {
        lock.withLock {
            guard authState == .authorized else { return false }
            let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
            return !trimmed.isEmpty && calendars[trimmed] != nil
        }
    }

    func resolveTargetCalendarIdentifier(configuredIdentifier: String, configuredName: String) throws -> String {
        try lock.withLock {
            guard authState == .authorized else {
                throw AppleRemindersError.notAuthorized
            }
            let trimmed = configuredIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                guard let defaultCalendarId, let info = calendars[defaultCalendarId], info.writable else {
                    throw AppleRemindersError.defaultListUnavailable
                }
                return defaultCalendarId
            }
            guard let info = calendars[trimmed], info.writable else {
                throw AppleRemindersError.targetListNotFound(identifier: trimmed, name: configuredName)
            }
            return trimmed
        }
    }

    func fetchReminder(identifier: String?, externalIdentifier: String?) async -> AppleReminderSnapshot? {
        lock.withLock {
            guard authState == .authorized else { return nil }
            if let identifier = identifier?.trimmingCharacters(in: .whitespacesAndNewlines),
               !identifier.isEmpty,
               let match = reminders[identifier] {
                return match
            }
            if let externalIdentifier = externalIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
               !externalIdentifier.isEmpty,
               let match = reminders.values.first(where: { $0.externalIdentifier == externalIdentifier }) {
                return match
            }
            return nil
        }
    }

    func createReminder(
        inCalendarIdentifier: String,
        title: String,
        notes: String?,
        dueDateYMD: String?
    ) throws -> AppleReminderSnapshot {
        try lock.withLock {
            guard authState == .authorized else {
                throw AppleRemindersError.notAuthorized
            }
            guard let info = calendars[inCalendarIdentifier], info.writable else {
                throw AppleRemindersError.targetListNotFound(identifier: inCalendarIdentifier, name: "")
            }

            _createCalls.append((
                calendarId: inCalendarIdentifier,
                title: title,
                notes: notes,
                dueDateYMD: dueDateYMD
            ))

            nextSeq += 1
            let identifier = "rem-\(nextSeq)"
            let externalId = "ext-\(nextSeq)"
            let dueComponents = dueDateYMD.flatMap {
                AppleRemindersBridge.buildDueDateComponents(ymd: $0, preservingTimeFrom: nil)
            }
            let snapshot = AppleReminderSnapshot(
                identifier: identifier,
                externalIdentifier: externalId,
                calendarIdentifier: inCalendarIdentifier,
                title: title,
                notes: notes,
                isCompleted: false,
                completionDate: nil,
                dueDateComponents: dueComponents
            )
            reminders[identifier] = snapshot
            return snapshot
        }
    }

    func updateReminder(identifier: String, patch: AppleReminderPatch) throws -> AppleReminderSnapshot {
        try lock.withLock {
            guard authState == .authorized else {
                throw AppleRemindersError.notAuthorized
            }
            guard let existing = reminders[identifier] else {
                throw AppleRemindersError.reminderNotFound(identifier)
            }

            _updateCalls.append((identifier: identifier, patch: patch))

            let newTitle = patch.title ?? existing.title
            let newNotes: String?
            if let notesUpdate = patch.notes {
                newNotes = notesUpdate
            } else {
                newNotes = existing.notes
            }
            let newCompleted = patch.isCompleted ?? existing.isCompleted
            let newCompletionDate: Date?
            if let completionDateUpdate = patch.completionDate {
                newCompletionDate = completionDateUpdate
            } else {
                newCompletionDate = existing.completionDate
            }

            let newDueComponents: DateComponents?
            switch patch.dueDateYMDUpdate {
            case .unchanged:
                newDueComponents = existing.dueDateComponents
            case .clear:
                newDueComponents = nil
            case .setYMD(let ymd):
                newDueComponents = AppleRemindersBridge.buildDueDateComponents(
                    ymd: ymd,
                    preservingTimeFrom: existing.dueDateComponents
                ) ?? existing.dueDateComponents
            }

            let updated = AppleReminderSnapshot(
                identifier: existing.identifier,
                externalIdentifier: existing.externalIdentifier,
                calendarIdentifier: existing.calendarIdentifier,
                title: newTitle,
                notes: newNotes,
                isCompleted: newCompleted,
                completionDate: newCompletionDate,
                dueDateComponents: newDueComponents
            )
            reminders[identifier] = updated
            return updated
        }
    }

    func deleteReminder(identifier: String) throws {
        try lock.withLock {
            guard authState == .authorized else {
                throw AppleRemindersError.notAuthorized
            }
            guard reminders.removeValue(forKey: identifier) != nil else {
                throw AppleRemindersError.reminderNotFound(identifier)
            }
            _deleteCalls.append(identifier)
        }
    }
}
