import AppKit
import Foundation

struct LogEntry: Identifiable, Sendable {
    let id = UUID()
    let timestamp: Date
    let message: String
}

enum TasksSyncState: Equatable, Sendable {
    case disabled
    case requiresOAuth
    case needsGoogleTasksAuth
    case needsRemindersPermission
    case missingTargetList(String)
    case apiNotEnabled
    case syncing
    case idle
    case paused
    case error(String)
}

@MainActor
final class BridgeCoordinator: ObservableObject {
    let settings: AppSettings
    let updateManager = UpdateManager.shared

    @Published private(set) var connectionState: IMAPConnectionState = .disconnected
    @Published private(set) var isPaused: Bool = false
    @Published private(set) var isSleeping: Bool = false
    @Published private(set) var isWaitingForMail: Bool = false
    @Published private(set) var isLowPowerModeEnabled: Bool = false
    @Published private(set) var isPausedForLowPowerMode: Bool = false
    @Published private(set) var isSigningInWithGoogle: Bool = false
    @Published private(set) var lastTriggerDate: Date?
    @Published private(set) var lastTriggerSummary: String = "No push triggered yet"
    @Published private(set) var totalPushesTriggered: Int = 0
    @Published private(set) var totalPushesFilteredOut: Int = 0
    @Published private(set) var detectedMailAccounts: [String] = []
    @Published private(set) var activityLog: [LogEntry] = []

    @Published private(set) var tasksSyncState: TasksSyncState = .disabled
    @Published private(set) var lastTasksSyncDate: Date?
    @Published private(set) var lastTasksSyncSummary: String = "Tasks Sync disabled"
    @Published private(set) var trackedTasksCount: Int = 0
    @Published private(set) var remindersAuthState: RemindersAuthorizationState = .notDetermined
    @Published private(set) var availableRemindersLists: [AppleRemindersListInfo] = []

    private(set) var isTasksPollingActive: Bool = false
    private(set) var activeTasksSyncPollIntervalMinutes: Int?
    var hasActiveTasksSyncPass: Bool { !activeSyncPassesByGeneration.isEmpty }
    var queuedTasksSyncFollowUpCount: Int {
        get async { await tasksSyncEngine.queuedFollowUpCount }
    }

    private static let minReadArchiveDebounceSeconds: Double = 5.0
    private static let syncEchoCooldownSeconds: TimeInterval = 15.0
    private static let remindersChangeDebounceNanoseconds: UInt64 = 3_000_000_000
    private static let tasksShortTimeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateStyle = .none
        df.timeStyle = .short
        return df
    }()

    private enum StickyTasksFailure: Equatable {
        case needsGoogleTasksAuth
        case apiNotEnabled
        case missingTargetList(String)
        case error(String)

        var isBlockingConfigOrAuth: Bool {
            switch self {
            case .needsGoogleTasksAuth, .apiNotEnabled, .missingTargetList:
                return true
            case .error:
                return false
            }
        }
    }

    private final class TasksSyncGenerationBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Int = 0

        var current: Int {
            lock.withLock { value }
        }

        @discardableResult
        func increment() -> Int {
            lock.withLock {
                value += 1
                return value
            }
        }
    }

    private let enableBackgroundMonitors: Bool
    private let usesInjectedRemindersBridge: Bool
    private let isMailRunningProvider: @Sendable () -> Bool
    private let mailBridge = AppleMailBridge()
    private let googleTasksClient: any GoogleTasksAPI
    private let remindersBridge: any AppleRemindersProviding
    private let tasksSyncStore: TasksSyncStore
    private let tasksSyncEngine: TasksSyncEngine

    private var imapClient: IMAPIdleClient?
    private var systemMonitor: SystemMonitor?
    private var debounceTask: Task<Void, Never>?
    private var pendingDebounceIsNewMail: Bool = false
    private var pendingDebounceForceSynchronize: Bool = false
    private var isExecutingMailFetch: Bool = false
    private var lastMailFetchCompletedAt: Date?

    private var tasksPollTask: Task<Void, Never>?
    private var remindersChangeDebounceTask: Task<Void, Never>?
    private var tasksDelayedSyncTask: Task<Void, Never>?
    private var manualTasksSyncTask: Task<Void, Never>?
    private var manualTasksSyncToken: UUID?
    private var pendingTasksResetTask: Task<Void, Never>?
    private var pendingTasksResetToken: UUID?
    private var tasksSyncGeneration: Int = 0
    private let tasksSyncGenerationBox = TasksSyncGenerationBox()
    private var activeSyncPassesByGeneration: [Int: Int] = [:]
    private var isObservingRemindersChanges: Bool = false
    private var activeTasksAccountEmail: String
    private var stickyTasksFailure: StickyTasksFailure?
    private var wasTasksSyncEnabled: Bool

    private var hasActiveCurrentGenerationSyncPass: Bool {
        (activeSyncPassesByGeneration[tasksSyncGeneration] ?? 0) > 0
    }

    private static func normalizedEmail(_ email: String) -> String {
        email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func makeGoogleTasksClient(
        settings: AppSettings,
        urlSession: URLSession = GoogleTasksClient.makeDefaultURLSession()
    ) -> GoogleTasksClient {
        GoogleTasksClient(urlSession: urlSession) {
            let email = await MainActor.run {
                settings.gmailAddress.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard !email.isEmpty else {
                throw GoogleOAuthError.noStoredTokens
            }
            return try await GoogleOAuthManager.shared.validAccessToken(for: email)
        }
    }

    init(
        settings: AppSettings? = nil,
        enableBackgroundMonitors: Bool = true,
        googleTasksClient: (any GoogleTasksAPI)? = nil,
        remindersBridge: (any AppleRemindersProviding)? = nil,
        tasksSyncStore: TasksSyncStore? = nil,
        isMailRunningProvider: @escaping @Sendable () -> Bool = { AppleMailBridge.isMailRunning() }
    ) {
        let resolvedSettings = settings ?? AppSettings()
        let resolvedGoogleClient = googleTasksClient ?? Self.makeGoogleTasksClient(settings: resolvedSettings)
        let resolvedRemindersBridge = remindersBridge ?? AppleRemindersBridge()
        let resolvedStore = tasksSyncStore ?? TasksSyncStore()

        self.settings = resolvedSettings
        self.enableBackgroundMonitors = enableBackgroundMonitors
        self.usesInjectedRemindersBridge = (remindersBridge != nil)
        self.isMailRunningProvider = isMailRunningProvider
        self.googleTasksClient = resolvedGoogleClient
        self.remindersBridge = resolvedRemindersBridge
        self.tasksSyncStore = resolvedStore
        self.tasksSyncEngine = TasksSyncEngine(
            googleClient: resolvedGoogleClient,
            remindersBridge: resolvedRemindersBridge,
            store: resolvedStore
        )
        self.wasTasksSyncEnabled = resolvedSettings.tasksSyncEnabled
        self.activeTasksAccountEmail = Self.normalizedEmail(resolvedSettings.gmailAddress)

        guard enableBackgroundMonitors else { return }

        self.isLowPowerModeEnabled = ProcessInfo.processInfo.isLowPowerModeEnabled
        setupClients()
        updateManager.startPeriodicChecks(settings: self.settings)
        if self.settings.tasksSyncEnabled {
            syncRemindersAuthAndListsFromBridgeIfSafe()
        }

        if self.settings.isConfigured {
            startMonitoring()
        } else {
            appendLog("Welcome! Sign in with Google (OAuth 2.0 / Passkey) or add an App Password above.")
            refreshTasksSyncLifecycle()
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 350_000_000)
                guard let self else { return }
                SettingsWindowController.shared.show(coordinator: self)
            }
        }

        if self.settings.tasksSyncEnabled {
            loadInitialTasksSyncMetadataIfNeeded()
            if canRunBackgroundTasksSync {
                syncTasksNow()
            }
        }
    }

    private func setupClients() {
        imapClient = IMAPIdleClient { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handleIMAPEvent(event)
            }
        }

        systemMonitor = SystemMonitor(
            onSystemSleep: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.handleSystemSleep()
                }
            },
            onSystemWake: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.handleSystemWake()
                }
            },
            onNetworkRestored: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.handleNetworkRestored()
                }
            },
            onMailLaunched: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.handleMailLaunched()
                }
            },
            onMailTerminated: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.handleMailTerminated()
                }
            },
            onLowPowerModeChanged: { [weak self] isLowPower in
                Task { @MainActor [weak self] in
                    self?.handleLowPowerModeChanged(isLowPower)
                }
            }
        )
        systemMonitor?.start()
    }

    func signInWithGoogle(clientSecret: String?) async throws {
        let wasTasksActive = isTasksPollingActive
        let previousEmail = settings.gmailAddress.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let result = try await performGoogleSignIn(
            clientSecret: clientSecret,
            includeTasksScope: settings.tasksSyncEnabled,
            openingLog: "Opening browser for Google OAuth 2.0 sign-in (Passkey / Touch ID supported)…"
        )
        let switchedAccount = previousEmail != result.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        appendLog("Signed in with Google as \(result.email). OAuth tokens stored in Keychain.")
        resetDisplayedTasksStatsBeforeAccountLoad()
        startMonitoring()
        if settings.tasksSyncEnabled {
            loadInitialTasksSyncMetadataIfNeeded()
            if (!wasTasksActive || switchedAccount) && canRunBackgroundTasksSync && enableBackgroundMonitors {
                syncTasksNow()
            }
        }
    }

    func authorizeGoogleTasks(clientSecret: String?) async throws {
        let result = try await performGoogleSignIn(
            clientSecret: clientSecret,
            includeTasksScope: true,
            openingLog: "Opening browser to authorize Google Tasks access…"
        )
        settings.tasksSyncEnabled = true
        wasTasksSyncEnabled = true
        settings.objectWillChange.send()
        syncRemindersAuthAndListsFromBridgeIfSafe()
        resetDisplayedTasksStatsBeforeAccountLoad()

        if result.tokens.hasTasksScope {
            appendLog("Authorized Google Tasks for \(result.email). OAuth tokens stored in Keychain.")
            startMonitoring()
            if (enableBackgroundMonitors || usesInjectedRemindersBridge),
               canAttemptManualTasksSync {
                syncTasksNow()
            }
        } else {
            stickyTasksFailure = .needsGoogleTasksAuth
            appendLog("Signed in as \(result.email), but Google Tasks permission scope was not granted.")
            startMonitoring()
        }
    }

    private func performGoogleSignIn(
        clientSecret: String?,
        includeTasksScope: Bool,
        openingLog: String
    ) async throws -> OAuthSignInResult {
        isSigningInWithGoogle = true
        defer { isSigningInWithGoogle = false }

        appendLog(openingLog)
        let result = try await GoogleOAuthManager.shared.signInWithBrowser(
            clientId: settings.oauthClientId,
            clientSecret: clientSecret,
            loginHintEmail: settings.gmailAddress,
            includeTasksScope: includeTasksScope
        )
        invalidateTasksSyncGenerationAndCancelManualSync()
        stopTasksBackgroundSync()
        activeTasksAccountEmail = Self.normalizedEmail(result.email)
        settings.gmailAddress = result.email
        settings.authMethod = .oauth2
        stickyTasksFailure = nil
        return result
    }

    func signOutOAuth() {
        let email = settings.gmailAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let existingTokens = email.isEmpty ? nil : KeychainStore.loadOAuthTokens(for: email)

        if let existingTokens,
           let existingSecret = existingTokens.clientSecret?.trimmingCharacters(in: .whitespacesAndNewlines),
           !existingSecret.isEmpty {
            let clientId = existingTokens.clientId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? settings.oauthClientId
                : existingTokens.clientId
            try? KeychainStore.saveOAuthClientSecret(existingSecret, forClientId: clientId)
        }

        isWaitingForMail = false
        isPausedForLowPowerMode = false
        imapClient?.stop()
        connectionState = .disconnected
        if !email.isEmpty {
            KeychainStore.deleteOAuthTokens(for: email)
        }
        invalidateTasksSyncGenerationAndCancelManualSync()
        stickyTasksFailure = nil
        lastTasksSyncDate = nil
        trackedTasksCount = 0
        stopTasksBackgroundSync()
        refreshTasksSyncLifecycle()
        settings.objectWillChange.send()
        appendLog("Removed stored OAuth tokens from Keychain (kept Client ID & Secret).")

        if let tokens = existingTokens {
            let tokenToRevoke = tokens.refreshToken.isEmpty ? tokens.accessToken : tokens.refreshToken
            Task {
                await GoogleOAuthManager.shared.revokeToken(tokenToRevoke)
            }
        }
    }

    func removeOAuthClientSecret() {
        let clientId = settings.oauthClientId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clientId.isEmpty else { return }
        KeychainStore.deleteOAuthClientSecret(forClientId: clientId)
        settings.objectWillChange.send()
        appendLog("Removed stored OAuth Client Secret from Keychain.")
    }

    func removeAppPassword() {
        let email = settings.gmailAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        isWaitingForMail = false
        isPausedForLowPowerMode = false
        imapClient?.stop()
        connectionState = .disconnected
        if !email.isEmpty {
            KeychainStore.deleteAppPassword(for: email)
        }
        refreshTasksSyncLifecycle()
        settings.objectWillChange.send()
        appendLog("Removed stored App Password from Keychain.")
    }

    func startMonitoring() {
        handleTasksAccountChangeIfNeeded()
        let wasPaused = isPaused
        let email = settings.gmailAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !email.isEmpty else {
            connectionState = .disconnected
            refreshTasksSyncLifecycle()
            appendLog("Cannot start: Gmail address missing.")
            return
        }

        switch settings.authMethod {
        case .oauth2:
            guard settings.hasOAuthTokens else {
                connectionState = .disconnected
                refreshTasksSyncLifecycle()
                appendLog("Click 'Sign in with Google' to authorize IMAP access.")
                return
            }

        case .appPassword:
            guard settings.hasAppPassword else {
                connectionState = .disconnected
                refreshTasksSyncLifecycle()
                appendLog("Cannot start: 16-character App Password missing.")
                return
            }
        }

        isPaused = false
        isSleeping = false
        if systemMonitor != nil {
            isLowPowerModeEnabled = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
        if settings.lowPowerModeBehavior == .pauseIdle && isLowPowerModeEnabled {
            enterLowPowerStandby(logMessage: "macOS Low Power Mode is active — pausing IMAP IDLE to conserve battery.")
            return
        }
        if settings.autoDisconnectWhenMailClosed && !isMailRunningProvider() {
            enterMailClosedStandby(logMessage: "Waiting for Apple Mail to launch (auto-disconnect when Mail is closed is enabled).")
            if wasPaused && enableBackgroundMonitors && canRunBackgroundTasksSync {
                syncTasksNow()
            }
            return
        }

        let credentialMode: IMAPCredentialMode
        switch settings.authMethod {
        case .oauth2:
            credentialMode = .xoauth2 {
                try await GoogleOAuthManager.shared.validAccessToken(for: email)
            }

        case .appPassword:
            guard let appPassword = settings.sanitizedAppPassword() else {
                connectionState = .disconnected
                refreshTasksSyncLifecycle()
                appendLog("Cannot start: 16-character App Password missing or Keychain access denied.")
                return
            }
            credentialMode = .appPassword(appPassword)
        }

        isWaitingForMail = false
        isPausedForLowPowerMode = false
        let config = IMAPConfiguration(
            host: settings.imapHost,
            port: settings.imapPort,
            email: email,
            credentialMode: credentialMode,
            mailbox: settings.watchedMailbox,
            idleRenewalMinutes: settings.effectiveIdleRenewalMinutes(isLowPowerMode: isLowPowerModeEnabled),
            filterQuery: settings.compiledGmailFilterQuery()
        )
        imapClient?.start(with: config)
        refreshTasksSyncLifecycle()
        if wasPaused && enableBackgroundMonitors && canRunBackgroundTasksSync {
            syncTasksNow()
        }
    }

    func pauseMonitoring() {
        isPaused = true
        isSleeping = false
        isWaitingForMail = false
        isPausedForLowPowerMode = false
        cancelPendingDebounce()
        imapClient?.stop()
        refreshTasksSyncLifecycle()
        appendLog("Monitoring paused by user.")
    }

    func handleAutoDisconnectSettingChanged(_ enabled: Bool) {
        guard settings.isConfigured, !isPaused, !isPausedForLowPowerMode else {
            if !enabled {
                isWaitingForMail = false
            }
            return
        }

        if enabled && !isMailRunningProvider() {
            if !isWaitingForMail {
                enterMailClosedStandby(logMessage: "Auto-disconnect enabled while Apple Mail is closed — pausing IMAP IDLE.")
            }
        } else if !enabled && isWaitingForMail {
            isWaitingForMail = false
            appendLog("Auto-disconnect disabled — connecting IMAP IDLE now.")
            startMonitoring()
        }
    }

    func handleLowPowerModeBehaviorChanged(_ behavior: LowPowerModeBehavior) {
        if systemMonitor != nil {
            isLowPowerModeEnabled = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
        let effectiveIdle = settings.effectiveIdleRenewalMinutes(isLowPowerMode: isLowPowerModeEnabled)
        imapClient?.updateIdleRenewalMinutes(effectiveIdle)

        guard (settings.isConfigured || settings.tasksSyncEnabled || !enableBackgroundMonitors), !isPaused else {
            if behavior != .pauseIdle || !isLowPowerModeEnabled {
                isPausedForLowPowerMode = false
            }
            refreshTasksSyncLifecycle()
            return
        }

        if isLowPowerModeEnabled {
            switch behavior {
            case .pauseIdle:
                if !isPausedForLowPowerMode {
                    enterLowPowerStandby(logMessage: "Low Power Mode behavior set to pause — pausing IMAP IDLE.")
                } else {
                    refreshTasksSyncLifecycle()
                }
            case .reduceActivity:
                let effectiveDebounce = settings.effectiveDebounceSeconds(isLowPowerMode: true)
                if isPausedForLowPowerMode {
                    resumeFromLowPowerStandby(
                        reason: "Low Power Mode setting changed",
                        reconnectLogMessage: "Low Power Mode behavior set to conserve battery (debounce \(String(format: "%.1fs", effectiveDebounce)), IDLE \(effectiveIdle) min) — reconnecting.",
                        mailClosedLogMessage: "Apple Mail is closed — staying in standby."
                    )
                } else {
                    refreshTasksSyncLifecycle()
                    appendLog("Low Power Mode active — widening debounce to \(String(format: "%.1fs", effectiveDebounce)) and IDLE refresh to \(effectiveIdle) min.")
                }
            case .keepNormal:
                if isPausedForLowPowerMode {
                    resumeFromLowPowerStandby(
                        reason: "Low Power Mode setting changed",
                        reconnectLogMessage: "Low Power Mode behavior set to keep normal timing — reconnecting.",
                        mailClosedLogMessage: "Apple Mail is closed — staying in standby."
                    )
                } else {
                    refreshTasksSyncLifecycle()
                    appendLog("Low Power Mode active — keeping normal push timing (\(String(format: "%.1fs", settings.debounceSeconds)), \(settings.idleRenewalMinutes) min).")
                }
            }
        } else if isPausedForLowPowerMode {
            isPausedForLowPowerMode = false
            if enableBackgroundMonitors {
                startMonitoring()
            } else {
                refreshTasksSyncLifecycle()
            }
        } else {
            refreshTasksSyncLifecycle()
        }
    }

    func handleIdleRenewalMinutesChanged() {
        let effectiveIdle = settings.effectiveIdleRenewalMinutes(isLowPowerMode: isLowPowerModeEnabled)
        imapClient?.updateIdleRenewalMinutes(effectiveIdle)
    }

    func handlePushFilterSettingsChanged() {
        if settings.filterByGmailCategories &&
            !settings.pushCategoryPrimary &&
            !settings.pushCategoryUpdates &&
            !settings.pushCategorySocial &&
            !settings.pushCategoryPromotions &&
            !settings.pushCategoryForums &&
            !settings.pushImportantOnly {
            settings.pushCategoryPrimary = true
        }

        let query = settings.compiledGmailFilterQuery()
        imapClient?.updateFilterQuery(query)
        if settings.filterByGmailCategories {
            appendLog("Gmail category filter active: \(settings.activeFilterSummary) [X-GM-RAW: \(query ?? "")]")
        } else {
            appendLog("Gmail category filter disabled — pushing all INBOX mail.")
        }
    }

    private func enterMailClosedStandby(logMessage: String) {
        cancelPendingDebounce()
        isWaitingForMail = true
        isPausedForLowPowerMode = false
        imapClient?.stop()
        connectionState = .disconnected
        refreshTasksSyncLifecycle()
        appendLog(logMessage)
    }

    private func enterLowPowerStandby(logMessage: String) {
        cancelPendingDebounce()
        isPausedForLowPowerMode = true
        isWaitingForMail = false
        imapClient?.stop()
        connectionState = .disconnected
        refreshTasksSyncLifecycle()
        appendLog(logMessage)
    }

    private func resumeFromLowPowerStandby(
        reason: String,
        reconnectLogMessage: String,
        mailClosedLogMessage: String,
        testModeLogMessage: String? = nil
    ) {
        isPausedForLowPowerMode = false
        guard enableBackgroundMonitors else {
            refreshTasksSyncLifecycle()
            if let testModeLogMessage {
                appendLog(testModeLogMessage)
            }
            return
        }
        if settings.autoDisconnectWhenMailClosed && !isMailRunningProvider() {
            enterMailClosedStandby(logMessage: mailClosedLogMessage)
            if canRunBackgroundTasksSync {
                scheduleDelayedTasksSync(reason: reason, delaySeconds: 2.0)
            }
        } else {
            appendLog(reconnectLogMessage)
            startMonitoring()
            scheduleDebouncedFetch(reason: reason, delayOverride: 2.0)
            if canRunBackgroundTasksSync {
                scheduleDelayedTasksSync(reason: reason, delaySeconds: 2.0)
            }
        }
    }

    func handleLowPowerModeChanged(_ isEnabled: Bool) {
        let wasEnabled = isLowPowerModeEnabled
        isLowPowerModeEnabled = isEnabled
        guard wasEnabled != isEnabled || (isEnabled && settings.lowPowerModeBehavior == .pauseIdle && !isPausedForLowPowerMode) else {
            return
        }

        let effectiveIdle = settings.effectiveIdleRenewalMinutes(isLowPowerMode: isEnabled)
        imapClient?.updateIdleRenewalMinutes(effectiveIdle)

        guard (settings.isConfigured || settings.tasksSyncEnabled || !enableBackgroundMonitors), !isPaused else {
            if !isEnabled {
                isPausedForLowPowerMode = false
            }
            refreshTasksSyncLifecycle()
            return
        }

        if isEnabled {
            switch settings.lowPowerModeBehavior {
            case .reduceActivity:
                refreshTasksSyncLifecycle()
                let effectiveDebounce = settings.effectiveDebounceSeconds(isLowPowerMode: true)
                appendLog("macOS Low Power Mode enabled — widening debounce to \(String(format: "%.1fs", effectiveDebounce)) and IDLE refresh to \(effectiveIdle) min.")
            case .pauseIdle:
                if !isPausedForLowPowerMode {
                    enterLowPowerStandby(logMessage: "macOS Low Power Mode enabled — pausing IMAP IDLE to conserve battery.")
                }
            case .keepNormal:
                refreshTasksSyncLifecycle()
                appendLog("macOS Low Power Mode enabled — keeping normal push timing.")
            }
        } else {
            switch settings.lowPowerModeBehavior {
            case .reduceActivity:
                refreshTasksSyncLifecycle()
                appendLog("macOS Low Power Mode disabled — restoring debounce to \(String(format: "%.1fs", settings.debounceSeconds)) and IDLE refresh to \(settings.idleRenewalMinutes) min.")
            case .pauseIdle:
                if isPausedForLowPowerMode {
                    resumeFromLowPowerStandby(
                        reason: "Low Power Mode disabled",
                        reconnectLogMessage: "macOS Low Power Mode disabled — reconnecting IMAP IDLE & checking mail.",
                        mailClosedLogMessage: "macOS Low Power Mode disabled, but Apple Mail is closed — staying in standby.",
                        testModeLogMessage: "macOS Low Power Mode disabled — ready to resume IMAP IDLE."
                    )
                }
            case .keepNormal:
                if isPausedForLowPowerMode {
                    isPausedForLowPowerMode = false
                    if enableBackgroundMonitors {
                        startMonitoring()
                    } else {
                        refreshTasksSyncLifecycle()
                    }
                } else {
                    refreshTasksSyncLifecycle()
                }
            }
        }
    }

    private func cancelPendingDebounce() {
        debounceTask?.cancel()
        debounceTask = nil
        pendingDebounceIsNewMail = false
        pendingDebounceForceSynchronize = false
    }

    func handleSystemSleep() {
        guard !isSleeping else { return }
        isSleeping = true
        cancelPendingDebounce()
        if !isPaused && !isWaitingForMail && !isPausedForLowPowerMode && (settings.isConfigured || !enableBackgroundMonitors) {
            imapClient?.stop()
            connectionState = .disconnected
            appendLog("Mac going to sleep — pausing IMAP IDLE until wake.")
        }
        refreshTasksSyncLifecycle()
    }

    func handleSystemWake() {
        isSleeping = false
        if systemMonitor != nil {
            isLowPowerModeEnabled = ProcessInfo.processInfo.isLowPowerModeEnabled
        }

        if settings.lowPowerModeBehavior == .pauseIdle && isLowPowerModeEnabled {
            if !isPaused && (settings.isConfigured || settings.tasksSyncEnabled || !enableBackgroundMonitors) {
                enterLowPowerStandby(logMessage: "Low Power Mode is active after wake — staying in standby.")
            } else {
                refreshTasksSyncLifecycle()
            }
            return
        }

        if systemMonitor != nil && !isLowPowerModeEnabled {
            isPausedForLowPowerMode = false
        }

        refreshTasksSyncLifecycle()
        if !isPaused && !isPausedForLowPowerMode && canRunBackgroundTasksSync && enableBackgroundMonitors {
            scheduleDelayedTasksSync(reason: "Wake from sleep", delaySeconds: 3.0)
        }

        guard !isPaused, !isWaitingForMail, !isPausedForLowPowerMode, settings.isConfigured else { return }
        if settings.autoDisconnectWhenMailClosed && !isMailRunningProvider() {
            enterMailClosedStandby(logMessage: "Apple Mail is closed after wake — staying in standby.")
            return
        }
        appendLog("Mac woke from sleep — reconnecting IMAP IDLE & checking mail.")
        startMonitoring()
        scheduleDebouncedFetch(reason: "Wake from sleep", delayOverride: 3.0)
    }

    func handleNetworkRestored() {
        if !isPaused && !isSleeping && !isPausedForLowPowerMode && canRunBackgroundTasksSync && enableBackgroundMonitors {
            scheduleDelayedTasksSync(reason: "Network restored", delaySeconds: 3.0)
        }

        guard !isPaused, !isSleeping, !isWaitingForMail, !isPausedForLowPowerMode, settings.isConfigured else { return }
        if settings.autoDisconnectWhenMailClosed && !isMailRunningProvider() {
            return
        }
        appendLog("Network path changed/restored — refreshing IMAP IDLE session.")
        imapClient?.forceReconnect(reason: "Network path updated")
    }

    private func handleMailTerminated() {
        guard settings.autoDisconnectWhenMailClosed, !isPaused, !isPausedForLowPowerMode, settings.isConfigured else { return }
        enterMailClosedStandby(logMessage: "Apple Mail quit — pausing IMAP IDLE until Mail launches.")
    }

    private func handleMailLaunched() {
        guard !isPaused, !isSleeping, !isPausedForLowPowerMode, settings.isConfigured else { return }
        if settings.lowPowerModeBehavior == .pauseIdle && isLowPowerModeEnabled {
            return
        }
        if isWaitingForMail || connectionState == .disconnected {
            isWaitingForMail = false
            appendLog("Apple Mail launched — reconnecting IMAP IDLE & checking mail.")
            startMonitoring()
            scheduleDebouncedFetch(reason: "Apple Mail launched", delayOverride: 2.5)
        }
    }

    func togglePause() {
        if isPaused {
            startMonitoring()
        } else {
            pauseMonitoring()
        }
    }

    func reconnectNow() {
        guard settings.isConfigured else {
            appendLog("Configure your Gmail credentials in Settings first.")
            return
        }
        isPaused = false
        startMonitoring()
    }

    func triggerManualFetch() {
        appendLog("Manual Apple Mail fetch requested.")
        Task {
            await executeMailFetch(reason: "Manual trigger")
        }
    }

    func refreshMailAccounts() {
        Task {
            do {
                let accounts = try await mailBridge.fetchAccountNames()
                self.detectedMailAccounts = accounts
                if !accounts.isEmpty {
                    appendLog("Detected Apple Mail accounts: \(accounts.joined(separator: ", "))")
                    if !accounts.contains(settings.appleMailAccountName),
                       let likelyGmail = accounts.first(where: {
                           $0.localizedCaseInsensitiveContains("google") ||
                           $0.localizedCaseInsensitiveContains("gmail") ||
                           $0.localizedCaseInsensitiveContains(settings.gmailAddress)
                       }) {
                        settings.appleMailAccountName = likelyGmail
                    }
                }
            } catch {
                appendLog("Could not list Apple Mail accounts: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Tasks Sync Actions & Scheduling

    func handleTasksSyncSettingsChanged() {
        handleTasksAccountChangeIfNeeded()

        let wasEnabled = wasTasksSyncEnabled
        wasTasksSyncEnabled = settings.tasksSyncEnabled

        guard settings.tasksSyncEnabled else {
            invalidateTasksSyncGenerationAndCancelManualSync()
            stickyTasksFailure = nil
            stopTasksBackgroundSync()
            refreshTasksSyncLifecycle()
            if wasEnabled {
                appendLog("Google Tasks → Apple Reminders sync disabled.")
            }
            return
        }

        if settings.authMethod != .oauth2 {
            invalidateTasksSyncGenerationAndCancelManualSync()
            stopTasksBackgroundSync()
        }

        if !wasEnabled {
            stickyTasksFailure = nil
        } else if case .missingTargetList = stickyTasksFailure {
            stickyTasksFailure = nil
        }

        syncRemindersAuthAndListsFromBridgeIfSafe()

        let hadMissingList = validateConfiguredTargetListIfPossible()
        let wasPolling = isTasksPollingActive
        refreshTasksSyncLifecycle()

        if !hadMissingList && (!wasEnabled || !wasPolling) && canRunBackgroundTasksSync && enableBackgroundMonitors {
            syncTasksNow()
        }
    }

    func requestRemindersAccess() async {
        guard enableBackgroundMonitors || usesInjectedRemindersBridge else {
            return
        }

        appendLog("Requesting Apple Reminders access…")
        do {
            let newState = try await remindersBridge.requestAccess()
            remindersAuthState = newState
            if newState == .authorized {
                availableRemindersLists = remindersBridge.listWritableReminderLists()
                if case .missingTargetList = stickyTasksFailure {
                    _ = validateConfiguredTargetListIfPossible()
                }
                appendLog("Apple Reminders access granted.")
            } else {
                availableRemindersLists = []
                appendLog("Apple Reminders access status: \(newState).")
            }
        } catch {
            remindersAuthState = remindersBridge.authorizationState()
            availableRemindersLists = []
            appendLog("Apple Reminders access request failed: \(error.localizedDescription)")
        }

        refreshTasksSyncLifecycle()
        if remindersAuthState == .authorized && canRunBackgroundTasksSync && enableBackgroundMonitors {
            syncTasksNow()
        }
    }

    func refreshRemindersLists() {
        guard enableBackgroundMonitors || usesInjectedRemindersBridge else {
            return
        }
        syncRemindersAuthAndListsFromBridgeIfSafe()
        _ = validateConfiguredTargetListIfPossible()
        refreshTasksSyncLifecycle()
    }

    func syncTasksNow() {
        guard prepareManualTasksSync(logIfBlocked: true) else { return }
        manualTasksSyncTask?.cancel()
        let token = UUID()
        manualTasksSyncToken = token
        manualTasksSyncTask = Task { @MainActor [weak self] in
            defer {
                if self?.manualTasksSyncToken == token {
                    self?.manualTasksSyncTask = nil
                    self?.manualTasksSyncToken = nil
                }
            }
            await self?.executeTasksSyncPass(reason: "Manual sync")
        }
    }

    func performTasksSyncNow(reason: String = "Manual sync") async {
        guard prepareManualTasksSync(logIfBlocked: false) else { return }
        await executeTasksSyncPass(reason: reason)
    }

    private func prepareManualTasksSync(logIfBlocked: Bool) -> Bool {
        handleTasksAccountChangeIfNeeded()

        guard settings.tasksSyncEnabled else {
            refreshTasksSyncLifecycle()
            if logIfBlocked {
                appendLog("Enable Google Tasks Sync in Settings first.")
            }
            return false
        }
        guard settings.authMethod == .oauth2 else {
            refreshTasksSyncLifecycle()
            if logIfBlocked {
                appendLog("Google Tasks Sync requires Google OAuth 2.0.")
            }
            return false
        }
        guard hasValidGoogleTasksCredentials else {
            stickyTasksFailure = .needsGoogleTasksAuth
            refreshTasksSyncLifecycle()
            if logIfBlocked {
                appendLog("Authorize Google Tasks in Settings first.")
            }
            return false
        }

        syncRemindersAuthAndListsFromBridgeIfSafe()
        guard remindersAuthState == .authorized else {
            refreshTasksSyncLifecycle()
            if logIfBlocked {
                appendLog("Grant Apple Reminders access in Settings first.")
            }
            return false
        }

        guard enableBackgroundMonitors || usesInjectedRemindersBridge else {
            return false
        }

        stickyTasksFailure = nil
        return true
    }

    func resetTasksSyncState() {
        _ = startResetTasksSyncStateTask()
    }

    func performResetTasksSyncState() async {
        if let resetTask = startResetTasksSyncStateTask() {
            await resetTask.value
        }
    }

    private func startResetTasksSyncStateTask() -> Task<Void, Never>? {
        let email = resetLocalTasksStateAndLog()
        guard !email.isEmpty else { return nil }
        let previousReset = pendingTasksResetTask
        let token = UUID()
        let resetTask = Task { @MainActor [weak self, tasksSyncStore, email] in
            _ = await previousReset?.value
            try? await tasksSyncStore.resetAccountState(for: email)
            if self?.pendingTasksResetToken == token {
                self?.pendingTasksResetTask = nil
                self?.pendingTasksResetToken = nil
            }
        }
        pendingTasksResetToken = token
        pendingTasksResetTask = resetTask
        return resetTask
    }

    private func resetLocalTasksStateAndLog() -> String {
        handleTasksAccountChangeIfNeeded()
        invalidateTasksSyncGenerationAndCancelManualSync()
        stopTasksBackgroundSync()
        let email = settings.gmailAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        clearLocalTasksMetadata(summary: settings.tasksSyncEnabled ? "Sync state reset — not synced yet" : "Tasks Sync disabled")
        refreshTasksSyncLifecycle()
        appendLog("Reset local Google Tasks sync state\(email.isEmpty ? "" : " for \(email)").")
        return email
    }

    func handleRemindersStoreChanged() {
        guard canRunBackgroundTasksSync else { return }
        guard enableBackgroundMonitors else { return }
        scheduleDebouncedRemindersChangeSync()
    }

    private var hasValidGoogleTasksCredentials: Bool {
        let email = settings.gmailAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        return !email.isEmpty && settings.hasOAuthTokens && settings.hasGoogleTasksScope
    }

    private var canAttemptManualTasksSync: Bool {
        settings.tasksSyncEnabled
            && settings.authMethod == .oauth2
            && hasValidGoogleTasksCredentials
            && remindersAuthState == .authorized
    }

    var canSyncTasksNow: Bool {
        canAttemptManualTasksSync
            && tasksSyncState != .syncing
            && tasksSyncState != .needsGoogleTasksAuth
            && !isSigningInWithGoogle
    }

    private var canRunBackgroundTasksSync: Bool {
        guard settings.tasksSyncEnabled,
              settings.authMethod == .oauth2,
              !isPaused,
              !isSleeping,
              !isPausedForLowPowerMode,
              hasValidGoogleTasksCredentials,
              remindersAuthState == .authorized else {
            return false
        }
        if let failure = stickyTasksFailure, failure.isBlockingConfigOrAuth {
            return false
        }
        return true
    }

    private func syncRemindersAuthAndListsFromBridgeIfSafe() {
        guard enableBackgroundMonitors || usesInjectedRemindersBridge else {
            return
        }
        let state = remindersBridge.authorizationState()
        remindersAuthState = state
        if state == .authorized {
            let lists = remindersBridge.listWritableReminderLists()
            availableRemindersLists = lists
            let targetId = settings.targetRemindersListIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
            if !targetId.isEmpty,
               let matched = lists.first(where: { $0.id == targetId }),
               settings.targetRemindersListName != matched.title {
                settings.targetRemindersListName = matched.title
            }
        } else {
            availableRemindersLists = []
        }
    }

    @discardableResult
    private func validateConfiguredTargetListIfPossible() -> Bool {
        guard enableBackgroundMonitors || usesInjectedRemindersBridge,
              remindersAuthState == .authorized else {
            return false
        }
        let targetId = settings.targetRemindersListIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetId.isEmpty else {
            if case .missingTargetList = stickyTasksFailure {
                stickyTasksFailure = nil
            }
            return false
        }
        if remindersBridge.calendarExists(identifier: targetId) {
            if case .missingTargetList = stickyTasksFailure {
                stickyTasksFailure = nil
            }
            return false
        } else {
            let trimmedName = settings.targetRemindersListName.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayName = trimmedName.isEmpty ? targetId : trimmedName
            stickyTasksFailure = .missingTargetList(displayName)
            return true
        }
    }

    private func refreshTasksSyncLifecycle() {
        handleTasksAccountChangeIfNeeded()
        if settings.authMethod != .oauth2 {
            invalidateTasksSyncGenerationAndCancelManualSync()
        }

        if canRunBackgroundTasksSync {
            let interval = settings.effectiveTasksSyncIntervalMinutes(isLowPowerMode: isLowPowerModeEnabled)
            startOrRescheduleTasksPollTimer(intervalMinutes: interval)
            startObservingRemindersIfNeeded()
        } else {
            stopTasksBackgroundSync()
        }

        let newState = computeTasksSyncState()
        tasksSyncState = newState
        lastTasksSyncSummary = summaryText(for: newState)
    }

    private func computeTasksSyncState() -> TasksSyncState {
        guard settings.tasksSyncEnabled else {
            return .disabled
        }
        guard settings.authMethod == .oauth2 else {
            return .requiresOAuth
        }
        if hasActiveCurrentGenerationSyncPass {
            return .syncing
        }
        if isPaused || isSleeping || isPausedForLowPowerMode {
            return .paused
        }
        if !hasValidGoogleTasksCredentials {
            return .needsGoogleTasksAuth
        }
        if case .needsGoogleTasksAuth = stickyTasksFailure {
            return .needsGoogleTasksAuth
        }
        if remindersAuthState != .authorized {
            return .needsRemindersPermission
        }
        if let stickyTasksFailure {
            switch stickyTasksFailure {
            case .needsGoogleTasksAuth:
                return .needsGoogleTasksAuth
            case .apiNotEnabled:
                return .apiNotEnabled
            case .missingTargetList(let name):
                return .missingTargetList(name)
            case .error(let message):
                return .error(message)
            }
        }
        return .idle
    }

    private func summaryText(for state: TasksSyncState) -> String {
        switch state {
        case .disabled:
            return "Tasks Sync disabled"
        case .requiresOAuth:
            return "Requires Google OAuth 2.0"
        case .needsGoogleTasksAuth:
            return "Google Tasks authorization required"
        case .needsRemindersPermission:
            return "Apple Reminders permission required"
        case .missingTargetList(let name):
            return "Reminders list \"\(name)\" not found"
        case .apiNotEnabled:
            return "Google Tasks API is not enabled"
        case .syncing:
            return "Syncing…"
        case .idle:
            if let lastDate = lastTasksSyncDate {
                return "Synced \(Self.tasksShortTimeFormatter.string(from: lastDate)) (\(trackedTasksCount) tracked)"
            }
            return "Ready — not synced yet"
        case .paused:
            if let lastDate = lastTasksSyncDate {
                return "Paused (last synced \(Self.tasksShortTimeFormatter.string(from: lastDate)), \(trackedTasksCount) tracked)"
            }
            return "Paused"
        case .error(let message):
            if message.hasPrefix("Synced with warnings") {
                return message
            }
            return "Error: \(message)"
        }
    }

    private func startOrRescheduleTasksPollTimer(intervalMinutes: Int) {
        let needsRestart = !isTasksPollingActive
            || activeTasksSyncPollIntervalMinutes != intervalMinutes
            || (enableBackgroundMonitors && tasksPollTask == nil)
        guard needsRestart else { return }

        isTasksPollingActive = true
        activeTasksSyncPollIntervalMinutes = intervalMinutes
        guard enableBackgroundMonitors else { return }

        tasksPollTask?.cancel()
        let nanoseconds = UInt64(max(1, intervalMinutes)) * 60 * 1_000_000_000
        tasksPollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: nanoseconds)
                guard !Task.isCancelled, let self else { break }
                guard self.canRunBackgroundTasksSync else { continue }
                await self.executeTasksSyncPass(reason: "Scheduled poll (\(intervalMinutes)m)")
            }
        }
    }

    private func stopTasksBackgroundSync() {
        isTasksPollingActive = false
        activeTasksSyncPollIntervalMinutes = nil
        tasksPollTask?.cancel()
        tasksPollTask = nil
        remindersChangeDebounceTask?.cancel()
        remindersChangeDebounceTask = nil
        tasksDelayedSyncTask?.cancel()
        tasksDelayedSyncTask = nil
        stopObservingRemindersIfNeeded()
    }

    private func startObservingRemindersIfNeeded() {
        guard !isObservingRemindersChanges,
              enableBackgroundMonitors,
              let eventKitBridge = remindersBridge as? AppleRemindersBridge else {
            return
        }
        isObservingRemindersChanges = true
        eventKitBridge.startObservingStoreChanges { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleRemindersStoreChanged()
            }
        }
    }

    private func stopObservingRemindersIfNeeded() {
        guard isObservingRemindersChanges else { return }
        isObservingRemindersChanges = false
        guard enableBackgroundMonitors, let eventKitBridge = remindersBridge as? AppleRemindersBridge else {
            return
        }
        eventKitBridge.stopObservingStoreChanges()
    }

    private func scheduleDelayedTasksSync(reason: String, delaySeconds: Double) {
        guard enableBackgroundMonitors else { return }
        tasksDelayedSyncTask?.cancel()
        let nanoseconds = UInt64(max(0.1, delaySeconds) * 1_000_000_000)
        tasksDelayedSyncTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard !Task.isCancelled, let self else { return }
            self.tasksDelayedSyncTask = nil
            guard self.canRunBackgroundTasksSync else { return }
            await self.executeTasksSyncPass(reason: reason)
        }
    }

    private func scheduleDebouncedRemindersChangeSync() {
        guard enableBackgroundMonitors else { return }
        remindersChangeDebounceTask?.cancel()
        remindersChangeDebounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.remindersChangeDebounceNanoseconds)
            guard !Task.isCancelled, let self else { return }
            self.remindersChangeDebounceTask = nil
            guard self.canRunBackgroundTasksSync else { return }
            await self.executeTasksSyncPass(reason: "Apple Reminders changed")
        }
    }

    private func executeTasksSyncPass(reason: String) async {
        handleTasksAccountChangeIfNeeded()

        let passGeneration = tasksSyncGeneration
        let passEmail = Self.normalizedEmail(settings.gmailAddress)
        let pendingReset = pendingTasksResetTask

        activeSyncPassesByGeneration[passGeneration, default: 0] += 1
        tasksSyncState = .syncing
        lastTasksSyncSummary = summaryText(for: .syncing)
        defer {
            decrementActiveSyncPass(for: passGeneration)
            if passGeneration == tasksSyncGeneration {
                refreshTasksSyncLifecycle()
            }
        }

        if let pendingReset {
            await pendingReset.value
        }

        guard isTasksSyncPassStillValid(passGeneration: passGeneration, passEmail: passEmail) else {
            return
        }

        let config = TasksSyncConfiguration(
            accountEmail: settings.gmailAddress.trimmingCharacters(in: .whitespacesAndNewlines),
            targetRemindersListIdentifier: settings.targetRemindersListIdentifier,
            targetRemindersListName: settings.targetRemindersListName
        )

        do {
            let generationBox = tasksSyncGenerationBox
            let result = try await tasksSyncEngine.runSync(config: config) {
                generationBox.current == passGeneration
            }
            guard isTasksSyncPassStillValid(passGeneration: passGeneration, passEmail: passEmail) else {
                return
            }
            applyTasksSyncResult(result, reason: reason)
        } catch is CancellationError {
            return
        } catch {
            guard isTasksSyncPassStillValid(passGeneration: passGeneration, passEmail: passEmail) else {
                return
            }
            applyTasksSyncError(error)
        }
    }

    private func invalidateTasksSyncGenerationAndCancelManualSync() {
        tasksSyncGeneration += 1
        _ = tasksSyncGenerationBox.increment()
        manualTasksSyncTask?.cancel()
        manualTasksSyncTask = nil
        manualTasksSyncToken = nil
    }

    private func handleTasksAccountChangeIfNeeded() {
        let currentEmail = Self.normalizedEmail(settings.gmailAddress)
        guard currentEmail != activeTasksAccountEmail else { return }
        activeTasksAccountEmail = currentEmail
        invalidateTasksSyncGenerationAndCancelManualSync()
        stickyTasksFailure = nil
        resetDisplayedTasksStatsBeforeAccountLoad()
        stopTasksBackgroundSync()
    }

    private func isTasksSyncPassStillValid(passGeneration: Int, passEmail: String) -> Bool {
        !Task.isCancelled
            && passGeneration == tasksSyncGeneration
            && settings.tasksSyncEnabled
            && settings.authMethod == .oauth2
            && Self.normalizedEmail(settings.gmailAddress) == passEmail
    }

    private func decrementActiveSyncPass(for generation: Int) {
        guard let count = activeSyncPassesByGeneration[generation] else { return }
        if count <= 1 {
            activeSyncPassesByGeneration.removeValue(forKey: generation)
        } else {
            activeSyncPassesByGeneration[generation] = count - 1
        }
    }

    private func applyTasksSyncResult(_ result: TasksSyncPassResult, reason: String) {
        lastTasksSyncDate = result.timestamp
        trackedTasksCount = result.trackedCount

        if result.listErrors.isEmpty {
            stickyTasksFailure = nil
            var parts: [String] = []
            if result.createdCount > 0 { parts.append("+\(result.createdCount) created") }
            if result.updatedCount > 0 { parts.append("\(result.updatedCount) updated") }
            if result.completedInGoogleCount > 0 { parts.append("\(result.completedInGoogleCount) completed in Google") }
            if result.completedInAppleCount > 0 { parts.append("\(result.completedInAppleCount) completed in Reminders") }
            if result.deletedInAppleCount > 0 { parts.append("\(result.deletedInAppleCount) deleted") }
            if result.tombstonedCount > 0 { parts.append("\(result.tombstonedCount) removed in Reminders") }

            if !parts.isEmpty || reason == "Manual sync" || reason == "Google Tasks authorized" {
                let detail = parts.isEmpty ? "0 changes" : parts.joined(separator: ", ")
                appendLog("Tasks Sync [\(reason)]: \(detail) (\(result.trackedCount) tracked).")
            }
        } else {
            let firstError = result.listErrors[0]
            let warningMessage = result.listErrors.count == 1
                ? "Synced with warnings (\(result.trackedCount) tracked): \(firstError)"
                : "Synced with warnings (\(result.trackedCount) tracked, \(result.listErrors.count) list errors): \(firstError)"
            stickyTasksFailure = .error(warningMessage)
            appendLog("Tasks Sync [\(reason)] completed with \(result.listErrors.count) list error(s): \(result.listErrors.joined(separator: "; "))")
        }
    }

    private func applyTasksSyncError(_ error: Error) {
        if let googleError = error as? GoogleTasksError {
            switch googleError {
            case .apiNotEnabled(let message):
                stickyTasksFailure = .apiNotEnabled
                appendLog("Tasks Sync paused: Google Tasks API is not enabled (\(message)).")
            case .insufficientScope(let message):
                stickyTasksFailure = .needsGoogleTasksAuth
                appendLog("Tasks Sync requires Google Tasks authorization (\(message)).")
            case .unauthorized(let message):
                stickyTasksFailure = .needsGoogleTasksAuth
                appendLog("Tasks Sync authorization expired or revoked (\(message)).")
            case .rateLimited, .httpError, .invalidURL, .decodingFailed, .networkError:
                stickyTasksFailure = .error(googleError.localizedDescription)
                appendLog("Tasks Sync error: \(googleError.localizedDescription)")
            }
            return
        }

        if let oauthError = error as? GoogleOAuthError {
            switch oauthError {
            case .noStoredTokens, .missingClientId, .missingClientSecret:
                stickyTasksFailure = .needsGoogleTasksAuth
            case .tokenExchangeFailed(let msg):
                if msg.localizedCaseInsensitiveContains("invalid_grant")
                    || msg.localizedCaseInsensitiveContains("invalid_client") {
                    stickyTasksFailure = .needsGoogleTasksAuth
                } else {
                    stickyTasksFailure = .error(oauthError.localizedDescription)
                }
            default:
                stickyTasksFailure = .error(oauthError.localizedDescription)
            }
            appendLog("Tasks Sync auth error: \(oauthError.localizedDescription)")
            return
        }

        if let remindersError = error as? AppleRemindersError {
            switch remindersError {
            case .notAuthorized:
                syncRemindersAuthAndListsFromBridgeIfSafe()
                if remindersAuthState == .authorized {
                    remindersAuthState = .denied
                    availableRemindersLists = []
                }
                appendLog("Tasks Sync paused: Apple Reminders access not authorized.")
            case .targetListNotFound(let identifier, let name):
                let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                let displayName = trimmedName.isEmpty ? identifier : trimmedName
                stickyTasksFailure = .missingTargetList(displayName)
                appendLog("Tasks Sync paused: target Apple Reminders list \"\(displayName)\" not found.")
            case .defaultListUnavailable:
                stickyTasksFailure = .missingTargetList("Default Reminders List")
                appendLog("Tasks Sync paused: Apple Reminders default list is unavailable.")
            case .reminderNotFound, .saveFailed:
                stickyTasksFailure = .error(remindersError.localizedDescription)
                appendLog("Tasks Sync error: \(remindersError.localizedDescription)")
            }
            return
        }

        stickyTasksFailure = .error(error.localizedDescription)
        appendLog("Tasks Sync error: \(error.localizedDescription)")
    }

    private func resetDisplayedTasksStatsBeforeAccountLoad() {
        lastTasksSyncDate = nil
        trackedTasksCount = 0
    }

    private func clearLocalTasksMetadata(summary: String) {
        lastTasksSyncDate = nil
        trackedTasksCount = 0
        stickyTasksFailure = nil
        lastTasksSyncSummary = summary
    }

    private func loadInitialTasksSyncMetadataIfNeeded() {
        let email = settings.gmailAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !email.isEmpty else { return }
        let capturedGeneration = tasksSyncGeneration
        let pendingReset = pendingTasksResetTask
        Task { @MainActor [weak self, tasksSyncStore, email] in
            if let pendingReset {
                await pendingReset.value
            }
            let state = await tasksSyncStore.loadAccountState(for: email)
            guard let self,
                  self.tasksSyncGeneration == capturedGeneration,
                  self.settings.tasksSyncEnabled,
                  self.settings.authMethod == .oauth2,
                  self.settings.gmailAddress.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(email) == .orderedSame,
                  self.lastTasksSyncDate == nil,
                  !self.hasActiveCurrentGenerationSyncPass else {
                return
            }
            self.lastTasksSyncDate = state.lastSuccessfulSyncAt
            self.trackedTasksCount = state.records.values.filter { !$0.isDeletedInReminders }.count
            self.refreshTasksSyncLifecycle()
        }
    }

    // MARK: - Event Handling & Debouncing

    func handleIMAPEvent(_ event: IMAPClientEvent) {
        switch event {
        case .stateChanged(let state):
            self.connectionState = state
        case .inboxCountUpdated:
            break
        case .newMailDetected(let count):
            scheduleDebouncedFetch(
                reason: "Gmail IDLE (* \(count) EXISTS)",
                delayOverride: nil,
                isNewMail: true,
                forceSynchronize: false
            )
        case .filteredMailSkipped(let count, _):
            totalPushesFilteredOut += 1
            lastTriggerSummary = "Filtered out (* \(count) EXISTS — non-matching category)"
        case .mailboxSyncDetected(let reason):
            guard settings.syncReadAndArchiveChanges else { return }
            if isExecutingMailFetch {
                return
            }
            if let lastCompleted = lastMailFetchCompletedAt,
               Date().timeIntervalSince(lastCompleted) < Self.syncEchoCooldownSeconds {
                return
            }
            let defaultDebounce = settings.effectiveDebounceSeconds(isLowPowerMode: isLowPowerModeEnabled)
            let minDelay = max(Self.minReadArchiveDebounceSeconds, defaultDebounce)
            scheduleDebouncedFetch(
                reason: reason,
                delayOverride: minDelay,
                isNewMail: false,
                forceSynchronize: true
            )
        case .log(let message):
            appendLog(message)
        }
    }

    private func scheduleDebouncedFetch(
        reason: String,
        delayOverride: Double?,
        isNewMail: Bool = false,
        forceSynchronize: Bool = false
    ) {
        let effectiveIsNewMail = isNewMail || (debounceTask != nil && pendingDebounceIsNewMail)
        let effectiveForceSync = forceSynchronize || (debounceTask != nil && pendingDebounceForceSynchronize)
        debounceTask?.cancel()

        pendingDebounceIsNewMail = effectiveIsNewMail
        pendingDebounceForceSynchronize = effectiveForceSync

        let defaultDebounce = settings.effectiveDebounceSeconds(isLowPowerMode: isLowPowerModeEnabled)
        let resolvedDelay: Double
        if effectiveIsNewMail && !isNewMail {
            resolvedDelay = max(0.5, defaultDebounce)
        } else {
            resolvedDelay = max(0.5, delayOverride ?? defaultDebounce)
        }

        debounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(resolvedDelay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            let shouldForceSync = self.pendingDebounceForceSynchronize
            self.pendingDebounceIsNewMail = false
            self.pendingDebounceForceSynchronize = false
            self.debounceTask = nil
            await self.executeMailFetch(reason: reason, forceSynchronize: shouldForceSync)
        }
    }

    private func executeMailFetch(reason: String, forceSynchronize: Bool = false) async {
        isExecutingMailFetch = true
        defer {
            isExecutingMailFetch = false
            lastMailFetchCompletedAt = Date()
        }

        let result = await mailBridge.triggerFetch(
            accountName: settings.appleMailAccountName,
            fallbackToAllAccounts: settings.checkAllAccountsFallback,
            includeSynchronize: forceSynchronize || settings.runSynchronizeInAdditionToCheck
        )

        lastTriggerDate = result.timestamp
        switch result.outcome {
        case .triggeredAccount(let account):
            totalPushesTriggered += 1
            lastTriggerSummary = "Fetched '\(account)' (\(reason))"
            appendLog("Triggered Apple Mail fetch for account '\(account)' [\(reason)].")
        case .triggeredAllAccounts:
            totalPushesTriggered += 1
            lastTriggerSummary = "Fetched all accounts (\(reason))"
            appendLog("Triggered Apple Mail fetch for all accounts [\(reason)].")
        case .skippedMailNotRunning:
            lastTriggerSummary = "Skipped (Apple Mail not running)"
            appendLog("Skipped push trigger because Apple Mail is not currently running.")
        case .failed(let errorMessage):
            lastTriggerSummary = "Failed: \(errorMessage)"
            appendLog("Apple Mail trigger error: \(errorMessage)")
        }
    }

    func appendLog(_ message: String) {
        let entry = LogEntry(timestamp: Date(), message: message)
        activityLog.insert(entry, at: 0)
        if activityLog.count > 60 {
            activityLog.removeLast(activityLog.count - 60)
        }
    }

    var statusSummaryText: String {
        if isPaused {
            return "Paused"
        }
        if isPausedForLowPowerMode {
            return "Standby (Low Power Mode)"
        }
        if isWaitingForMail {
            return "Standby (Apple Mail closed)"
        }
        if isLowPowerModeEnabled && settings.lowPowerModeBehavior == .reduceActivity && connectionState.isIdling {
            return "\(connectionState.summaryText) • Low Power"
        }
        return connectionState.summaryText
    }

    var menuBarIconName: String {
        if isPaused {
            return "envelope.badge.fill"
        }
        if isPausedForLowPowerMode {
            return "bolt.slash.circle"
        }
        if isWaitingForMail {
            return "envelope.badge"
        }
        switch connectionState {
        case .idling:
            return "bolt.horizontal.circle.fill"
        case .connecting, .authenticating, .selectingMailbox, .reconnecting:
            return "arrow.triangle.2.circlepath.circle"
        case .authFailed, .error:
            return "exclamationmark.triangle.fill"
        case .disconnected:
            return "envelope"
        }
    }
}
