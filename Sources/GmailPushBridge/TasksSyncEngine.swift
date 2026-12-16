import Foundation

struct TasksSyncPassResult: Equatable, Sendable {
    let createdCount: Int
    let updatedCount: Int
    let completedInGoogleCount: Int
    let completedInAppleCount: Int
    let deletedInAppleCount: Int
    let tombstonedCount: Int
    let trackedCount: Int
    let listErrors: [String]
    let timestamp: Date

    init(
        createdCount: Int = 0,
        updatedCount: Int = 0,
        completedInGoogleCount: Int = 0,
        completedInAppleCount: Int = 0,
        deletedInAppleCount: Int = 0,
        tombstonedCount: Int = 0,
        trackedCount: Int = 0,
        listErrors: [String] = [],
        timestamp: Date = Date()
    ) {
        self.createdCount = createdCount
        self.updatedCount = updatedCount
        self.completedInGoogleCount = completedInGoogleCount
        self.completedInAppleCount = completedInAppleCount
        self.deletedInAppleCount = deletedInAppleCount
        self.tombstonedCount = tombstonedCount
        self.trackedCount = trackedCount
        self.listErrors = listErrors
        self.timestamp = timestamp
    }
}

struct TasksSyncConfiguration: Equatable, Sendable {
    let accountEmail: String
    let targetRemindersListIdentifier: String
    let targetRemindersListName: String

    init(
        accountEmail: String,
        targetRemindersListIdentifier: String = "",
        targetRemindersListName: String = ""
    ) {
        self.accountEmail = accountEmail
        self.targetRemindersListIdentifier = targetRemindersListIdentifier
        self.targetRemindersListName = targetRemindersListName
    }
}

/// Serializes and reconciles Google Tasks into Apple Reminders with bidirectional
/// completion sync, tombstone tracking, and per-list failure isolation.
actor TasksSyncEngine {
    private struct PendingSyncWaiter {
        let continuation: CheckedContinuation<TasksSyncPassResult, Error>
        let shouldCommit: (@Sendable () -> Bool)?
    }

    private struct PendingSyncBatch {
        var config: TasksSyncConfiguration
        var shouldCommit: (@Sendable () -> Bool)?
        var waiters: [PendingSyncWaiter]
    }

    private struct PassContext {
        let targetCalendarId: String
        let passTimestamp: Date
        var state: AccountTasksSyncState
        var stateModified: Bool = false
        var createdCount: Int = 0
        var updatedCount: Int = 0
        var completedInGoogleCount: Int = 0
        var completedInAppleCount: Int = 0
        var deletedInAppleCount: Int = 0
        var tombstonedCount: Int = 0
        var listErrors: [String] = []
    }

    private let googleClient: any GoogleTasksAPI
    private let remindersBridge: any AppleRemindersProviding
    private let store: TasksSyncStore

    private var isSyncRunning: Bool = false
    private var pendingBatch: PendingSyncBatch?

    var queuedFollowUpCount: Int {
        pendingBatch?.waiters.count ?? 0
    }

    init(
        googleClient: any GoogleTasksAPI,
        remindersBridge: any AppleRemindersProviding,
        store: TasksSyncStore
    ) {
        self.googleClient = googleClient
        self.remindersBridge = remindersBridge
        self.store = store
    }

    /// Formats Apple Reminder notes for a Google Task, prepending `Subtask of: <parentTitle>`
    /// when a parent task title is available.
    static func formatReminderNotes(googleNotes: String?, parentTitle: String?) -> String? {
        let trimmedParent = parentTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix: String? = if let trimmedParent, !trimmedParent.isEmpty {
            "Subtask of: \(trimmedParent)"
        } else {
            nil
        }

        let hasNotes = googleNotes.map {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        } ?? false
        let resolvedNotes = hasNotes ? googleNotes : nil

        switch (prefix, resolvedNotes) {
        case let (prefix?, notes?):
            return "\(prefix)\n\n\(notes)"
        case let (prefix?, nil):
            return prefix
        case let (nil, notes?):
            return notes
        case (nil, nil):
            return nil
        }
    }

    /// Runs a serialized sync pass. Overlapping calls while a pass is in flight
    /// coalesce into at most one queued follow-up pass executed sequentially.
    func runSync(
        config: TasksSyncConfiguration,
        shouldCommit: (@Sendable () -> Bool)? = nil
    ) async throws -> TasksSyncPassResult {
        try Self.ensureCanCommit(shouldCommit)

        if isSyncRunning {
            return try await withCheckedThrowingContinuation { continuation in
                enqueuePendingSync(config: config, shouldCommit: shouldCommit, continuation: continuation)
            }
        }

        isSyncRunning = true

        let outcome: Result<TasksSyncPassResult, Error>
        do {
            let result = try await executeSyncPass(config: config, shouldCommit: shouldCommit)
            outcome = .success(result)
        } catch {
            outcome = .failure(error)
        }

        if let nextBatch = pendingBatch {
            pendingBatch = nil
            Task {
                await self.runCoalescedBatches(startingWith: nextBatch)
            }
        } else {
            isSyncRunning = false
        }

        return try outcome.get()
    }

    private func enqueuePendingSync(
        config: TasksSyncConfiguration,
        shouldCommit: (@Sendable () -> Bool)?,
        continuation: CheckedContinuation<TasksSyncPassResult, Error>
    ) {
        let waiter = PendingSyncWaiter(continuation: continuation, shouldCommit: shouldCommit)
        if var existing = pendingBatch {
            existing.config = config
            existing.shouldCommit = shouldCommit
            existing.waiters.append(waiter)
            pendingBatch = existing
        } else {
            pendingBatch = PendingSyncBatch(config: config, shouldCommit: shouldCommit, waiters: [waiter])
        }
    }

    private func runCoalescedBatches(startingWith initialBatch: PendingSyncBatch) async {
        var currentBatch: PendingSyncBatch? = initialBatch
        while let batch = currentBatch {
            let outcome: Result<TasksSyncPassResult, Error>
            if let shouldCommit = batch.shouldCommit, !shouldCommit() {
                outcome = .failure(CancellationError())
            } else {
                do {
                    let result = try await executeSyncPass(config: batch.config, shouldCommit: batch.shouldCommit)
                    outcome = .success(result)
                } catch {
                    outcome = .failure(error)
                }
            }

            for waiter in batch.waiters {
                if let waiterShouldCommit = waiter.shouldCommit, !waiterShouldCommit() {
                    waiter.continuation.resume(throwing: CancellationError())
                } else {
                    waiter.continuation.resume(with: outcome)
                }
            }

            currentBatch = pendingBatch
            pendingBatch = nil
        }
        isSyncRunning = false
    }

    private func executeSyncPass(
        config: TasksSyncConfiguration,
        shouldCommit: (@Sendable () -> Bool)? = nil
    ) async throws -> TasksSyncPassResult {
        try Self.ensureCanCommit(shouldCommit)

        let passEpoch = await store.currentResetEpoch(for: config.accountEmail)

        // Pre-pass target calendar validation before reading or mutating any records.
        let targetCalendarId = try remindersBridge.resolveTargetCalendarIdentifier(
            configuredIdentifier: config.targetRemindersListIdentifier,
            configuredName: config.targetRemindersListName
        )

        let lists = try await googleClient.fetchTaskLists()
        try Self.ensureCanCommit(shouldCommit)

        let initialState = await store.loadAccountState(for: config.accountEmail)

        var context = PassContext(
            targetCalendarId: targetCalendarId,
            passTimestamp: Date(),
            state: initialState
        )

        do {
            var fetchedListIDs = Set<String>()
            var failedListIDs = Set<String>()

            for list in lists {
                try Self.ensureCanCommit(shouldCommit)
                fetchedListIDs.insert(list.id)

                let rawTasks: [GoogleTask]
                do {
                    rawTasks = try await googleClient.fetchTasks(inList: list.id)
                } catch is CancellationError {
                    throw CancellationError()
                } catch let error as GoogleTasksError where error.isAuthOrConfigurationError {
                    throw error
                } catch let error as GoogleOAuthError {
                    throw error
                } catch {
                    failedListIDs.insert(list.id)
                    context.listErrors.append(Self.formatListError(list: list, error: error))
                    continue
                }

                try Self.ensureCanCommit(shouldCommit)

                try await reconcileList(
                    list: list,
                    rawTasks: rawTasks,
                    context: &context,
                    shouldCommit: shouldCommit
                )
            }

            // Prune records belonging to Google Task lists that no longer exist.
            let deletedListKeys = context.state.records.compactMap { key, record in
                !fetchedListIDs.contains(record.googleTaskListId) && !failedListIDs.contains(record.googleTaskListId)
                    ? key
                    : nil
            }
            for key in deletedListKeys {
                try Self.ensureCanCommit(shouldCommit)
                if let record = context.state.records[key] {
                    try await removeTrackedReminderAndPruneRecord(
                        key: key,
                        record: record,
                        listTitle: nil,
                        context: &context
                    )
                }
            }
        } catch {
            if context.stateModified && (shouldCommit?() ?? true) {
                try? await store.saveAccountState(
                    context.state,
                    for: config.accountEmail,
                    expectedResetEpoch: passEpoch
                )
            }
            throw error
        }

        try Self.ensureCanCommit(shouldCommit)

        if context.listErrors.isEmpty {
            context.state.lastSuccessfulSyncAt = context.passTimestamp
        }

        if context.stateModified || context.listErrors.isEmpty {
            try await store.saveAccountState(
                context.state,
                for: config.accountEmail,
                expectedResetEpoch: passEpoch
            )
        }

        let trackedCount = context.state.records.values.filter { !$0.isDeletedInReminders }.count
        return TasksSyncPassResult(
            createdCount: context.createdCount,
            updatedCount: context.updatedCount,
            completedInGoogleCount: context.completedInGoogleCount,
            completedInAppleCount: context.completedInAppleCount,
            deletedInAppleCount: context.deletedInAppleCount,
            tombstonedCount: context.tombstonedCount,
            trackedCount: trackedCount,
            listErrors: context.listErrors,
            timestamp: context.passTimestamp
        )
    }

    private func reconcileList(
        list: GoogleTaskList,
        rawTasks: [GoogleTask],
        context: inout PassContext,
        shouldCommit: (@Sendable () -> Bool)?
    ) async throws {
        var uniqueTasks: [GoogleTask] = []
        var fetchedTaskById: [String: GoogleTask] = [:]
        uniqueTasks.reserveCapacity(rawTasks.count)

        for task in rawTasks {
            if fetchedTaskById[task.id] == nil {
                uniqueTasks.append(task)
            }
            fetchedTaskById[task.id] = task
        }

        var parentTitleById: [String: String] = [:]
        for task in uniqueTasks where task.deleted != true {
            parentTitleById[task.id] = task.title
        }

        for task in uniqueTasks {
            try Self.ensureCanCommit(shouldCommit)
            let key = "\(list.id)::\(task.id)"
            let existingRecord = context.state.records[key]

            // 1. Deleted in Google Tasks.
            if task.deleted == true {
                if let existingRecord {
                    try await removeTrackedReminderAndPruneRecord(
                        key: key,
                        record: existingRecord,
                        listTitle: list.title,
                        context: &context
                    )
                }
                continue
            }

            let resolvedParentTitle: String? = if let parentId = task.parent,
                                                   !parentId.isEmpty,
                                                   parentId != task.id {
                parentTitleById[parentId]
            } else {
                nil
            }

            // 2. Untracked Google task.
            guard let existingRecord else {
                guard task.hidden != true, task.status == "needsAction" else {
                    continue
                }
                try createReminderAndStoreRecord(
                    list: list,
                    task: task,
                    parentTitle: resolvedParentTitle,
                    context: &context
                )
                continue
            }

            // 3. Tombstoned record (individually deleted in Reminders; Google task still alive).
            if existingRecord.isDeletedInReminders {
                continue
            }

            // 4. Tracked active or completed task.
            try await reconcileTrackedTask(
                list: list,
                task: task,
                parentTitle: resolvedParentTitle,
                record: existingRecord,
                context: &context
            )
        }

        // Prune records for tasks absent from a complete fetch of this list.
        let absentKeys = context.state.records.compactMap { key, record in
            record.googleTaskListId == list.id && fetchedTaskById[record.googleTaskId] == nil
                ? key
                : nil
        }
        for key in absentKeys {
            try Self.ensureCanCommit(shouldCommit)
            if let record = context.state.records[key] {
                try await removeTrackedReminderAndPruneRecord(
                    key: key,
                    record: record,
                    listTitle: list.title,
                    context: &context
                )
            }
        }
    }

    private func reconcileTrackedTask(
        list: GoogleTaskList,
        task: GoogleTask,
        parentTitle: String?,
        record: TasksSyncRecord,
        context: inout PassContext
    ) async throws {
        let existingSnapshot = await remindersBridge.fetchReminder(
            identifier: record.appleReminderIdentifier,
            externalIdentifier: record.appleReminderExternalIdentifier
        )

        guard let snapshot = existingSnapshot else {
            try reconcileMissingReminder(
                list: list,
                task: task,
                parentTitle: parentTitle,
                record: record,
                context: &context
            )
            return
        }

        try await reconcilePresentReminder(
            list: list,
            task: task,
            parentTitle: parentTitle,
            snapshot: snapshot,
            record: record,
            context: &context
        )
    }

    private func reconcileMissingReminder(
        list: GoogleTaskList,
        task: GoogleTask,
        parentTitle: String?,
        record: TasksSyncRecord,
        context: inout PassContext
    ) throws {
        let calendarStillExists: Bool
        if let calendarId = record.appleCalendarIdentifier, !calendarId.isEmpty {
            calendarStillExists = remindersBridge.calendarExists(identifier: calendarId)
        } else {
            calendarStillExists = true
        }

        if calendarStillExists {
            var tombstoned = record
            tombstoned.isDeletedInReminders = true
            tombstoned.lastSyncedAt = context.passTimestamp
            context.state.records[record.recordKey] = tombstoned
            context.tombstonedCount += 1
            context.stateModified = true
            return
        }

        // Recorded custom list was deleted and user has switched to a valid replacement target list.
        if task.status == "needsAction" {
            try createReminderAndStoreRecord(
                list: list,
                task: task,
                parentTitle: parentTitle,
                context: &context
            )
        } else {
            context.state.records.removeValue(forKey: record.recordKey)
            context.stateModified = true
        }
    }

    private func reconcilePresentReminder(
        list: GoogleTaskList,
        task: GoogleTask,
        parentTitle: String?,
        snapshot: AppleReminderSnapshot,
        record: TasksSyncRecord,
        context: inout PassContext
    ) async throws {
        var updatedRecord = record
        var recordChanged = false

        let resolvedExternalId = snapshot.externalIdentifier.isEmpty
            ? updatedRecord.appleReminderExternalIdentifier
            : snapshot.externalIdentifier
        let resolvedCalendarId = snapshot.calendarIdentifier.isEmpty
            ? updatedRecord.appleCalendarIdentifier
            : snapshot.calendarIdentifier

        if updatedRecord.appleReminderIdentifier != snapshot.identifier
            || updatedRecord.appleReminderExternalIdentifier != resolvedExternalId
            || updatedRecord.appleCalendarIdentifier != resolvedCalendarId
        {
            updatedRecord.appleReminderIdentifier = snapshot.identifier
            updatedRecord.appleReminderExternalIdentifier = resolvedExternalId
            updatedRecord.appleCalendarIdentifier = resolvedCalendarId
            recordChanged = true
        }

        let previousGoogleUpdated = updatedRecord.lastSyncedGoogleUpdated
        let lastCompleted = updatedRecord.lastSyncedGoogleCompleted
        let appleCompleted = snapshot.isCompleted
        let googleCompleted = (task.status == "completed")
        let appleChanged = (appleCompleted != lastCompleted)
        let googleChanged = (googleCompleted != lastCompleted)

        var patch = AppleReminderPatch()
        var needsAppleCompletionUpdate = false
        var patchedGoogleUpdated: String?

        if appleChanged && !googleChanged {
            let completedAt = appleCompleted ? (snapshot.completionDate ?? context.passTimestamp) : nil
            do {
                let patchedTask = try await googleClient.patchTaskCompletion(
                    listId: list.id,
                    taskId: task.id,
                    isCompleted: appleCompleted,
                    completedAt: completedAt
                )
                updatedRecord.lastSyncedGoogleCompleted = appleCompleted
                patchedGoogleUpdated = patchedTask.updated
                recordChanged = true
                if appleCompleted {
                    context.completedInGoogleCount += 1
                } else {
                    context.updatedCount += 1
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as GoogleTasksError where error.isAuthOrConfigurationError {
                throw error
            } catch let error as GoogleOAuthError {
                throw error
            } catch {
                context.listErrors.append(Self.formatListError(list: list, error: error))
            }
        } else if googleChanged && !appleChanged {
            patch.isCompleted = googleCompleted
            if googleCompleted {
                let completedDate = Self.parseRFC3339Timestamp(task.completed) ?? context.passTimestamp
                patch.completionDate = .some(completedDate)
            } else {
                patch.completionDate = .some(nil)
            }
            needsAppleCompletionUpdate = true
            updatedRecord.lastSyncedGoogleCompleted = googleCompleted
            recordChanged = true
        } else if appleChanged && googleChanged {
            updatedRecord.lastSyncedGoogleCompleted = googleCompleted
            recordChanged = true
        }

        let googleTimestampChanged = (task.updated != previousGoogleUpdated)
        let computedNotes = Self.formatReminderNotes(googleNotes: task.notes, parentTitle: parentTitle)
        let dueYMD = GoogleTasksClient.parseDueDateYMD(task.due)
        var hasContentChange = false

        if googleTimestampChanged {
            if task.title != updatedRecord.lastSyncedTitle {
                patch.title = task.title
                hasContentChange = true
            }
            if computedNotes != updatedRecord.lastSyncedNotes {
                patch.notes = .some(computedNotes)
                hasContentChange = true
            }
            if dueYMD != updatedRecord.lastSyncedDueDateYMD {
                patch.dueDateYMDUpdate = dueYMD.map { .setYMD($0) } ?? .clear
                hasContentChange = true
            }
        }

        var appleWriteSucceeded = true
        if needsAppleCompletionUpdate || hasContentChange {
            do {
                let updatedSnapshot = try remindersBridge.updateReminder(
                    identifier: snapshot.identifier,
                    patch: patch
                )
                updatedRecord.appleReminderIdentifier = updatedSnapshot.identifier
                if !updatedSnapshot.externalIdentifier.isEmpty {
                    updatedRecord.appleReminderExternalIdentifier = updatedSnapshot.externalIdentifier
                }
                if !updatedSnapshot.calendarIdentifier.isEmpty {
                    updatedRecord.appleCalendarIdentifier = updatedSnapshot.calendarIdentifier
                }
                if needsAppleCompletionUpdate {
                    if googleCompleted {
                        context.completedInAppleCount += 1
                    } else {
                        context.updatedCount += 1
                    }
                }
                if hasContentChange && !(needsAppleCompletionUpdate && !googleCompleted) {
                    context.updatedCount += 1
                }
                recordChanged = true
            } catch AppleRemindersError.notAuthorized {
                throw AppleRemindersError.notAuthorized
            } catch {
                appleWriteSucceeded = false
                if needsAppleCompletionUpdate {
                    updatedRecord.lastSyncedGoogleCompleted = lastCompleted
                }
                context.listErrors.append(Self.formatListError(list: list, error: error))
            }
        }

        if appleWriteSucceeded {
            if googleTimestampChanged {
                updatedRecord.lastSyncedTitle = task.title
                updatedRecord.lastSyncedNotes = computedNotes
                updatedRecord.lastSyncedDueDateYMD = dueYMD
                updatedRecord.lastSyncedGoogleUpdated = patchedGoogleUpdated ?? task.updated
                recordChanged = true
            } else if let patchedGoogleUpdated, patchedGoogleUpdated != updatedRecord.lastSyncedGoogleUpdated {
                updatedRecord.lastSyncedGoogleUpdated = patchedGoogleUpdated
                recordChanged = true
            }
        } else if !hasContentChange, let patchedGoogleUpdated, patchedGoogleUpdated != updatedRecord.lastSyncedGoogleUpdated {
            updatedRecord.lastSyncedGoogleUpdated = patchedGoogleUpdated
            recordChanged = true
        }

        if recordChanged {
            updatedRecord.lastSyncedAt = context.passTimestamp
            context.state.records[record.recordKey] = updatedRecord
            context.stateModified = true
        }
    }

    private func createReminderAndStoreRecord(
        list: GoogleTaskList,
        task: GoogleTask,
        parentTitle: String?,
        context: inout PassContext
    ) throws {
        let computedNotes = Self.formatReminderNotes(googleNotes: task.notes, parentTitle: parentTitle)
        let dueDateYMD = GoogleTasksClient.parseDueDateYMD(task.due)

        let snapshot: AppleReminderSnapshot
        do {
            snapshot = try remindersBridge.createReminder(
                inCalendarIdentifier: context.targetCalendarId,
                title: task.title,
                notes: computedNotes,
                dueDateYMD: dueDateYMD
            )
        } catch AppleRemindersError.notAuthorized {
            throw AppleRemindersError.notAuthorized
        } catch let error as AppleRemindersError {
            if case .targetListNotFound = error {
                throw error
            }
            context.listErrors.append(Self.formatListError(list: list, error: error))
            return
        } catch {
            context.listErrors.append(Self.formatListError(list: list, error: error))
            return
        }

        let record = TasksSyncRecord(
            googleTaskListId: list.id,
            googleTaskId: task.id,
            appleReminderIdentifier: snapshot.identifier,
            appleReminderExternalIdentifier: snapshot.externalIdentifier.isEmpty ? nil : snapshot.externalIdentifier,
            appleCalendarIdentifier: snapshot.calendarIdentifier.isEmpty ? context.targetCalendarId : snapshot.calendarIdentifier,
            origin: .googleTasks,
            lastSyncedGoogleUpdated: task.updated,
            lastSyncedGoogleCompleted: false,
            lastSyncedTitle: task.title,
            lastSyncedNotes: computedNotes,
            lastSyncedDueDateYMD: dueDateYMD,
            isDeletedInReminders: false,
            lastSyncedAt: context.passTimestamp
        )

        context.state.records[record.recordKey] = record
        context.createdCount += 1
        context.stateModified = true
    }

    private func removeTrackedReminderAndPruneRecord(
        key: String,
        record: TasksSyncRecord,
        listTitle: String?,
        context: inout PassContext
    ) async throws {
        if !record.isDeletedInReminders,
           let snapshot = await remindersBridge.fetchReminder(
               identifier: record.appleReminderIdentifier,
               externalIdentifier: record.appleReminderExternalIdentifier
           )
        {
            do {
                try remindersBridge.deleteReminder(identifier: snapshot.identifier)
                context.deletedInAppleCount += 1
            } catch AppleRemindersError.notAuthorized {
                throw AppleRemindersError.notAuthorized
            } catch AppleRemindersError.reminderNotFound {
                // Already deleted concurrently; safe to prune record.
            } catch {
                let prefix = listTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
                let label = (prefix?.isEmpty == false) ? prefix! : record.googleTaskListId
                context.listErrors.append("\(label): \(error.localizedDescription)")
                return
            }
        }

        context.state.records.removeValue(forKey: key)
        context.stateModified = true
    }

    private static func ensureCanCommit(_ shouldCommit: (@Sendable () -> Bool)?) throws {
        if let shouldCommit, !shouldCommit() {
            throw CancellationError()
        }
    }

    private static func formatListError(list: GoogleTaskList, error: Error) -> String {
        let trimmed = list.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = trimmed.isEmpty ? list.id : trimmed
        return "\(label): \(error.localizedDescription)"
    }

    private static func parseRFC3339Timestamp(_ raw: String?) -> Date? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: trimmed) {
            return date
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: trimmed)
    }
}

private extension GoogleTasksError {
    var isAuthOrConfigurationError: Bool {
        switch self {
        case .unauthorized, .insufficientScope, .apiNotEnabled:
            return true
        case .rateLimited, .httpError, .invalidURL, .decodingFailed, .networkError:
            return false
        }
    }
}
