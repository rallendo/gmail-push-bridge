import EventKit
import Foundation

enum RemindersAuthorizationState: Equatable, Sendable {
    case notDetermined
    case authorized
    case denied
    case restricted
}

struct AppleRemindersListInfo: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let sourceTitle: String
    let isDefault: Bool
}

struct AppleReminderSnapshot: Equatable, Sendable {
    let identifier: String
    let externalIdentifier: String
    let calendarIdentifier: String
    let title: String
    let notes: String?
    let isCompleted: Bool
    let completionDate: Date?
    let dueDateComponents: DateComponents?
}

enum DueDateUpdate: Equatable, Sendable {
    case unchanged
    case clear
    case setYMD(String)
}

struct AppleReminderPatch: Equatable, Sendable {
    var title: String?
    var notes: String??
    var isCompleted: Bool?
    var completionDate: Date??
    var dueDateYMDUpdate: DueDateUpdate

    init(
        title: String? = nil,
        notes: String?? = nil,
        isCompleted: Bool? = nil,
        completionDate: Date?? = nil,
        dueDateYMDUpdate: DueDateUpdate = .unchanged
    ) {
        self.title = title
        self.notes = notes
        self.isCompleted = isCompleted
        self.completionDate = completionDate
        self.dueDateYMDUpdate = dueDateYMDUpdate
    }
}

enum AppleRemindersError: LocalizedError, Equatable, Sendable {
    case notAuthorized
    case defaultListUnavailable
    case targetListNotFound(identifier: String, name: String)
    case reminderNotFound(String)
    case saveFailed(String)

    var errorDescription: String? {
        switch self {
        case .notAuthorized:
            return "Apple Reminders access is not authorized."
        case .defaultListUnavailable:
            return "Apple Reminders default list is unavailable."
        case .targetListNotFound(let identifier, let name):
            let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedName.isEmpty {
                return "Selected Apple Reminders list (\(identifier)) no longer exists."
            }
            return "Selected Apple Reminders list \"\(trimmedName)\" no longer exists."
        case .reminderNotFound(let identifier):
            return "Apple Reminder (\(identifier)) was not found."
        case .saveFailed(let message):
            return "Failed to save Apple Reminder change: \(message)"
        }
    }
}

protocol AppleRemindersProviding: Sendable {
    func authorizationState() -> RemindersAuthorizationState
    func requestAccess() async throws -> RemindersAuthorizationState
    func listWritableReminderLists() -> [AppleRemindersListInfo]
    func calendarExists(identifier: String) -> Bool
    func resolveTargetCalendarIdentifier(configuredIdentifier: String, configuredName: String) throws -> String
    func fetchReminder(identifier: String?, externalIdentifier: String?) async -> AppleReminderSnapshot?
    func createReminder(inCalendarIdentifier: String, title: String, notes: String?, dueDateYMD: String?) throws -> AppleReminderSnapshot
    func updateReminder(identifier: String, patch: AppleReminderPatch) throws -> AppleReminderSnapshot
    func deleteReminder(identifier: String) throws
}

/// Tracks active EventKit sync writes and a post-write cooldown window so
/// `.EKEventStoreChanged` echoes caused by our own mutations are suppressed.
final class WriteEchoSuppressor: @unchecked Sendable {
    private let lock = NSLock()
    private let cooldownSeconds: TimeInterval
    private var activeWriteCount: Int = 0
    private var lastWriteEndDate: Date?

    init(cooldownSeconds: TimeInterval = 3.0) {
        self.cooldownSeconds = cooldownSeconds
    }

    func beginSyncWrite() {
        lock.lock()
        defer { lock.unlock() }
        activeWriteCount += 1
    }

    func endSyncWrite(now: Date = Date()) {
        lock.lock()
        defer { lock.unlock() }
        if activeWriteCount > 0 {
            activeWriteCount -= 1
        }
        if activeWriteCount == 0 {
            lastWriteEndDate = now
        }
    }

    func shouldIgnoreStoreChange(now: Date = Date()) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if activeWriteCount > 0 {
            return true
        }
        guard let lastWriteEndDate else {
            return false
        }
        return now.timeIntervalSince(lastWriteEndDate) < cooldownSeconds
    }
}

final class AppleRemindersBridge: AppleRemindersProviding, @unchecked Sendable {
    private let storeLock = NSLock()
    private let observerLock = NSLock()
    private var lazyEventStore: EKEventStore?
    private var lastEventStoreAuthState: RemindersAuthorizationState?
    private var storeChangedObserver: NSObjectProtocol?
    let echoSuppressor: WriteEchoSuppressor

    init(echoSuppressor: WriteEchoSuppressor = WriteEchoSuppressor()) {
        self.echoSuppressor = echoSuppressor
    }

    deinit {
        stopObservingStoreChanges()
    }

    private static func currentAuthorizationState() -> RemindersAuthorizationState {
        mapAuthorizationStatus(EKEventStore.authorizationStatus(for: .reminder))
    }

    private func withEventStore<T>(_ body: (EKEventStore) throws -> T) rethrows -> T {
        let currentAuth = Self.currentAuthorizationState()
        storeLock.lock()
        defer { storeLock.unlock() }
        let store: EKEventStore
        if let existing = lazyEventStore {
            store = existing
            if lastEventStoreAuthState != .authorized && currentAuth == .authorized {
                store.reset()
            }
        } else {
            let created = EKEventStore()
            lazyEventStore = created
            store = created
        }
        lastEventStoreAuthState = currentAuth
        return try body(store)
    }

    func authorizationState() -> RemindersAuthorizationState {
        let state = Self.currentAuthorizationState()
        storeLock.lock()
        if state != .authorized, lazyEventStore != nil {
            lastEventStoreAuthState = state
        }
        storeLock.unlock()
        return state
    }

    func requestAccess() async throws -> RemindersAuthorizationState {
        if #available(macOS 14.0, *) {
            let store = withEventStore { $0 }
            _ = try await store.requestFullAccessToReminders()
        } else {
            let store = withEventStore { $0 }
            let _: Bool = try await withCheckedThrowingContinuation { continuation in
                store.requestAccess(to: .reminder) { granted, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume(returning: granted)
                    }
                }
            }
        }

        let newState = authorizationState()
        if newState == .authorized {
            withEventStore { _ in }
        }
        return newState
    }

    func listWritableReminderLists() -> [AppleRemindersListInfo] {
        guard authorizationState() == .authorized else {
            return []
        }

        return withEventStore { store in
            let defaultIdentifier = store.defaultCalendarForNewReminders()?.calendarIdentifier
            return store.calendars(for: .reminder)
                .filter { $0.allowsContentModifications }
                .map { calendar in
                    AppleRemindersListInfo(
                        id: calendar.calendarIdentifier,
                        title: calendar.title,
                        sourceTitle: calendar.source?.title ?? "",
                        isDefault: calendar.calendarIdentifier == defaultIdentifier
                    )
                }
                .sorted { lhs, rhs in
                    if lhs.isDefault != rhs.isDefault {
                        return lhs.isDefault && !rhs.isDefault
                    }
                    let titleOrder = lhs.title.localizedCaseInsensitiveCompare(rhs.title)
                    if titleOrder != .orderedSame {
                        return titleOrder == .orderedAscending
                    }
                    return lhs.sourceTitle.localizedCaseInsensitiveCompare(rhs.sourceTitle) == .orderedAscending
                }
        }
    }

    func calendarExists(identifier: String) -> Bool {
        guard authorizationState() == .authorized else {
            return false
        }
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return false
        }
        return withEventStore { store in
            store.calendars(for: .reminder).contains { $0.calendarIdentifier == trimmed }
        }
    }

    func resolveTargetCalendarIdentifier(configuredIdentifier: String, configuredName: String) throws -> String {
        guard authorizationState() == .authorized else {
            throw AppleRemindersError.notAuthorized
        }

        let trimmedIdentifier = configuredIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        return try withEventStore { store in
            if trimmedIdentifier.isEmpty {
                guard let defaultCalendar = store.defaultCalendarForNewReminders(),
                      defaultCalendar.allowsContentModifications else {
                    throw AppleRemindersError.defaultListUnavailable
                }
                return defaultCalendar.calendarIdentifier
            }

            guard let targetCalendar = store.calendars(for: .reminder).first(where: {
                $0.calendarIdentifier == trimmedIdentifier && $0.allowsContentModifications
            }) else {
                throw AppleRemindersError.targetListNotFound(
                    identifier: trimmedIdentifier,
                    name: configuredName
                )
            }
            return targetCalendar.calendarIdentifier
        }
    }

    func fetchReminder(identifier: String?, externalIdentifier: String?) async -> AppleReminderSnapshot? {
        guard authorizationState() == .authorized else {
            return nil
        }

        let trimmedIdentifier = identifier?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmedIdentifier, !trimmedIdentifier.isEmpty {
            let directMatch: AppleReminderSnapshot? = withEventStore { store in
                guard let reminder = store.calendarItem(withIdentifier: trimmedIdentifier) as? EKReminder else {
                    return nil
                }
                return Self.snapshot(from: reminder)
            }
            if let directMatch {
                return directMatch
            }
        }

        let trimmedExternal = externalIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let trimmedExternal, !trimmedExternal.isEmpty else {
            return nil
        }

        let store = withEventStore { $0 }
        let predicate = store.predicateForReminders(in: nil)
        return await withCheckedContinuation { continuation in
            store.fetchReminders(matching: predicate) { reminders in
                let match = reminders?.first { $0.calendarItemExternalIdentifier == trimmedExternal }
                continuation.resume(returning: match.map(Self.snapshot(from:)))
            }
        }
    }

    func createReminder(
        inCalendarIdentifier: String,
        title: String,
        notes: String?,
        dueDateYMD: String?
    ) throws -> AppleReminderSnapshot {
        guard authorizationState() == .authorized else {
            throw AppleRemindersError.notAuthorized
        }

        return try withEventStore { store in
            guard let calendar = store.calendars(for: .reminder).first(where: {
                $0.calendarIdentifier == inCalendarIdentifier && $0.allowsContentModifications
            }) else {
                throw AppleRemindersError.targetListNotFound(identifier: inCalendarIdentifier, name: "")
            }

            echoSuppressor.beginSyncWrite()
            defer { echoSuppressor.endSyncWrite() }

            let reminder = EKReminder(eventStore: store)
            reminder.calendar = calendar
            reminder.title = title
            reminder.notes = notes
            if let dueDateYMD {
                reminder.dueDateComponents = Self.buildDueDateComponents(
                    ymd: dueDateYMD,
                    preservingTimeFrom: nil,
                    calendar: Calendar(identifier: .gregorian)
                )
            }

            do {
                try store.save(reminder, commit: true)
            } catch {
                throw AppleRemindersError.saveFailed(error.localizedDescription)
            }

            return Self.snapshot(from: reminder)
        }
    }

    func updateReminder(identifier: String, patch: AppleReminderPatch) throws -> AppleReminderSnapshot {
        guard authorizationState() == .authorized else {
            throw AppleRemindersError.notAuthorized
        }

        return try withEventStore { store in
            guard let reminder = store.calendarItem(withIdentifier: identifier) as? EKReminder else {
                throw AppleRemindersError.reminderNotFound(identifier)
            }

            echoSuppressor.beginSyncWrite()
            defer { echoSuppressor.endSyncWrite() }

            if let title = patch.title {
                reminder.title = title
            }
            if let notesUpdate = patch.notes {
                reminder.notes = notesUpdate
            }
            if let isCompleted = patch.isCompleted {
                reminder.isCompleted = isCompleted
            }
            if let completionDateUpdate = patch.completionDate {
                reminder.completionDate = completionDateUpdate
            }

            switch patch.dueDateYMDUpdate {
            case .unchanged:
                break
            case .clear:
                reminder.dueDateComponents = nil
            case .setYMD(let ymd):
                if let updatedComponents = Self.buildDueDateComponents(
                    ymd: ymd,
                    preservingTimeFrom: reminder.dueDateComponents,
                    calendar: Calendar(identifier: .gregorian)
                ) {
                    reminder.dueDateComponents = updatedComponents
                }
            }

            do {
                try store.save(reminder, commit: true)
            } catch {
                throw AppleRemindersError.saveFailed(error.localizedDescription)
            }

            return Self.snapshot(from: reminder)
        }
    }

    func deleteReminder(identifier: String) throws {
        guard authorizationState() == .authorized else {
            throw AppleRemindersError.notAuthorized
        }

        try withEventStore { store in
            guard let reminder = store.calendarItem(withIdentifier: identifier) as? EKReminder else {
                throw AppleRemindersError.reminderNotFound(identifier)
            }

            echoSuppressor.beginSyncWrite()
            defer { echoSuppressor.endSyncWrite() }

            do {
                try store.remove(reminder, commit: true)
            } catch {
                throw AppleRemindersError.saveFailed(error.localizedDescription)
            }
        }
    }

    func startObservingStoreChanges(handler: @escaping @Sendable () -> Void) {
        observerLock.lock()
        defer { observerLock.unlock() }

        if let existingObserver = storeChangedObserver {
            NotificationCenter.default.removeObserver(existingObserver)
            storeChangedObserver = nil
        }

        guard authorizationState() == .authorized else {
            return
        }

        let store = withEventStore { $0 }
        storeChangedObserver = NotificationCenter.default.addObserver(
            forName: .EKEventStoreChanged,
            object: store,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            if self.echoSuppressor.shouldIgnoreStoreChange() {
                return
            }
            handler()
        }
    }

    func stopObservingStoreChanges() {
        observerLock.lock()
        defer { observerLock.unlock() }

        if let existingObserver = storeChangedObserver {
            NotificationCenter.default.removeObserver(existingObserver)
            storeChangedObserver = nil
        }
    }

    /// Parses a strict `"YYYY-MM-DD"` date string into local `DateComponents`,
    /// preserving any user-configured time components from `existing` while
    /// keeping all-day due dates free of time components to avoid timezone shifts.
    static func buildDueDateComponents(
        ymd: String,
        preservingTimeFrom existing: DateComponents?,
        calendar: Calendar = Calendar(identifier: .gregorian),
        timeZone: TimeZone = .current
    ) -> DateComponents? {
        let parts = ymd.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3,
              parts[0].count == 4,
              parts[1].count == 2,
              parts[2].count == 2,
              parts[0].allSatisfy({ $0.isASCII && $0.isNumber }),
              parts[1].allSatisfy({ $0.isASCII && $0.isNumber }),
              parts[2].allSatisfy({ $0.isASCII && $0.isNumber }),
              let year = Int(parts[0]),
              let month = Int(parts[1]),
              let day = Int(parts[2]),
              (1...9999).contains(year),
              (1...12).contains(month),
              (1...31).contains(day) else {
            return nil
        }

        var configuredCalendar = calendar
        configuredCalendar.timeZone = timeZone

        var validationComponents = DateComponents()
        validationComponents.calendar = configuredCalendar
        validationComponents.timeZone = timeZone
        validationComponents.year = year
        validationComponents.month = month
        validationComponents.day = day

        guard validationComponents.isValidDate(in: configuredCalendar) else {
            return nil
        }

        var result = DateComponents()
        result.calendar = configuredCalendar
        result.timeZone = timeZone
        result.year = year
        result.month = month
        result.day = day

        if let existing {
            if let hour = existing.hour {
                result.hour = hour
            }
            if let minute = existing.minute {
                result.minute = minute
            }
            if let second = existing.second {
                result.second = second
            }
        }

        return result
    }

    private static func snapshot(from reminder: EKReminder) -> AppleReminderSnapshot {
        AppleReminderSnapshot(
            identifier: reminder.calendarItemIdentifier,
            externalIdentifier: reminder.calendarItemExternalIdentifier ?? "",
            calendarIdentifier: reminder.calendar?.calendarIdentifier ?? "",
            title: reminder.title ?? "",
            notes: reminder.notes,
            isCompleted: reminder.isCompleted,
            completionDate: reminder.completionDate,
            dueDateComponents: reminder.dueDateComponents
        )
    }

    private static func mapAuthorizationStatus(_ status: EKAuthorizationStatus) -> RemindersAuthorizationState {
        if #available(macOS 14.0, *) {
            switch status {
            case .notDetermined:
                return .notDetermined
            case .fullAccess:
                return .authorized
            case .denied, .writeOnly:
                return .denied
            case .restricted:
                return .restricted
            case .authorized:
                return .authorized
            @unknown default:
                return .denied
            }
        } else {
            switch status {
            case .notDetermined:
                return .notDetermined
            case .authorized:
                return .authorized
            case .denied:
                return .denied
            case .restricted:
                return .restricted
            case .fullAccess, .writeOnly:
                return .authorized
            @unknown default:
                return .denied
            }
        }
    }
}
