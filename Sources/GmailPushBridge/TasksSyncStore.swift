import Foundation

enum TasksSyncOrigin: String, Codable, Equatable, Sendable {
    case googleTasks
    case appleReminders
}

struct TasksSyncRecord: Codable, Equatable, Sendable {
    var googleTaskListId: String
    var googleTaskId: String
    var appleReminderIdentifier: String?
    var appleReminderExternalIdentifier: String?
    var appleCalendarIdentifier: String?
    var origin: TasksSyncOrigin
    var lastSyncedGoogleUpdated: String?
    var lastSyncedGoogleCompleted: Bool
    var lastSyncedTitle: String
    var lastSyncedNotes: String?
    var lastSyncedDueDateYMD: String?
    var isDeletedInReminders: Bool
    var lastSyncedAt: Date

    var recordKey: String {
        "\(googleTaskListId)::\(googleTaskId)"
    }
}

struct AccountTasksSyncState: Codable, Equatable, Sendable {
    var records: [String: TasksSyncRecord] = [:]
    var lastSuccessfulSyncAt: Date? = nil
}

struct TasksSyncStateFile: Codable, Equatable, Sendable {
    var version: Int = 1
    var accounts: [String: AccountTasksSyncState] = [:]
}

actor TasksSyncStore {
    private let fileURL: URL
    private var accountResetEpochs: [String: UInt64] = [:]

    static func defaultFileURL() -> URL {
        let appSupportURL = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)

        return appSupportURL
            .appendingPathComponent("GmailPushBridge", isDirectory: true)
            .appendingPathComponent("tasks-sync-state.json", isDirectory: false)
    }

    init(fileURL: URL = TasksSyncStore.defaultFileURL()) {
        self.fileURL = fileURL
    }

    func currentResetEpoch(for email: String) -> UInt64 {
        let normalizedEmail = Self.normalizeEmail(email)
        guard !normalizedEmail.isEmpty else {
            return 0
        }
        return accountResetEpochs[normalizedEmail, default: 0]
    }

    func loadAccountState(for email: String) -> AccountTasksSyncState {
        let normalizedEmail = Self.normalizeEmail(email)
        guard !normalizedEmail.isEmpty else {
            return AccountTasksSyncState()
        }
        let stateFile = loadStateFile()
        return stateFile.accounts[normalizedEmail] ?? AccountTasksSyncState()
    }

    func saveAccountState(
        _ state: AccountTasksSyncState,
        for email: String,
        expectedResetEpoch: UInt64? = nil
    ) throws {
        let normalizedEmail = Self.normalizeEmail(email)
        guard !normalizedEmail.isEmpty else {
            return
        }
        if let expectedResetEpoch, accountResetEpochs[normalizedEmail, default: 0] != expectedResetEpoch {
            return
        }
        var stateFile = loadStateFile()
        stateFile.accounts[normalizedEmail] = state
        try writeStateFile(stateFile)
    }

    func resetAccountState(for email: String) throws {
        let normalizedEmail = Self.normalizeEmail(email)
        guard !normalizedEmail.isEmpty else {
            return
        }
        accountResetEpochs[normalizedEmail, default: 0] &+= 1
        var stateFile = loadStateFile()
        let removed = stateFile.accounts.removeValue(forKey: normalizedEmail)
        if removed != nil || FileManager.default.fileExists(atPath: fileURL.path) {
            try writeStateFile(stateFile)
        }
    }

    private static func normalizeEmail(_ email: String) -> String {
        email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private func loadStateFile() -> TasksSyncStateFile {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return TasksSyncStateFile()
        }
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode(TasksSyncStateFile.self, from: data) else {
            return TasksSyncStateFile()
        }
        return decoded
    }

    private func writeStateFile(_ stateFile: TasksSyncStateFile) throws {
        let fileManager = FileManager.default
        let directoryURL = fileURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(stateFile)

        try data.write(to: fileURL, options: .atomic)
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }
}
