import XCTest
@testable import GmailPushBridge

final class SystemAndBridgeTests: XCTestCase {
    func testAppleMailBridgeSanitizeAccountName() {
        XCTAssertEqual(AppleMailBridge.sanitizeAccountName("  Google  "), "Google")
        XCTAssertEqual(AppleMailBridge.sanitizeAccountName("Work\r\n\0\u{7F} Mail"), "Work Mail")
        XCTAssertEqual(AppleMailBridge.sanitizeAccountName("Personal (Gmail)"), "Personal (Gmail)")
        XCTAssertEqual(AppleMailBridge.sanitizeAccountName("   \t\n  "), "")
    }

    func testBuildOsascriptArgumentsInsertsEndOfOptionsSeparator() {
        let args = AppleMailBridge.buildOsascriptArguments(
            script: "on run argv\nend run",
            arguments: ["-e do shell script \"id\"", "-lJavaScript", "false"]
        )
        XCTAssertEqual(
            args,
            ["-e", "on run argv\nend run", "--", "-e do shell script \"id\"", "-lJavaScript", "false"]
        )
        XCTAssertEqual(AppleMailBridge.buildOsascriptArguments(script: "tell app \"Mail\" to name"), ["-e", "tell app \"Mail\" to name", "--"])
    }

    func testLaunchAgentResolvedExecutablePathValidation() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("LaunchAgentExecTests-\(UUID().uuidString)")
        let bundleURL = tempRoot.appendingPathComponent("GmailPushBridge.app")
        let macOSDir = bundleURL.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: macOSDir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: tempRoot)
        }

        let validExec = macOSDir.appendingPathComponent("GmailPushBridge")
        try Data("#!/bin/sh\n".utf8).write(to: validExec)
        XCTAssertEqual(
            LaunchAgentManager.resolvedExecutablePath(bundleURL: bundleURL, executableURL: validExec),
            validExec.resolvingSymlinksInPath().standardizedFileURL.path
        )

        // Reject symlink executable
        let outsideTarget = tempRoot.appendingPathComponent("outside-bin")
        try Data("#!/bin/sh\n".utf8).write(to: outsideTarget)
        let symlinkExec = macOSDir.appendingPathComponent("SymlinkExec")
        try FileManager.default.createSymbolicLink(at: symlinkExec, withDestinationURL: outsideTarget)
        XCTAssertNil(LaunchAgentManager.resolvedExecutablePath(bundleURL: bundleURL, executableURL: symlinkExec))

        // Reject executable outside Contents/MacOS inside the bundle
        XCTAssertNil(LaunchAgentManager.resolvedExecutablePath(bundleURL: bundleURL, executableURL: outsideTarget))
    }

    func testLaunchAgentApprovedPaths() throws {
        XCTAssertTrue(LaunchAgentManager.isApprovedApplicationPath("/Applications/GmailPushBridge.app"))

        let userAppsBundle = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications")
            .appendingPathComponent("GmailPushBridge.app")
            .path
        XCTAssertTrue(LaunchAgentManager.isApprovedApplicationPath(userAppsBundle))

        XCTAssertFalse(LaunchAgentManager.isApprovedApplicationPath("/tmp/GmailPushBridge.app"))
        XCTAssertFalse(LaunchAgentManager.isApprovedApplicationPath("/Applications/../tmp/GmailPushBridge.app"))

        let downloadsBundle = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Downloads")
            .appendingPathComponent("GmailPushBridge.app")
            .path
        XCTAssertFalse(LaunchAgentManager.isApprovedApplicationPath(downloadsBundle))

        let tempAppURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("TestApp-\(UUID().uuidString).app")
        try FileManager.default.createDirectory(at: tempAppURL, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: tempAppURL)
        }
        XCTAssertFalse(LaunchAgentManager.isApprovedApplicationLocation(bundleURL: tempAppURL))
        XCTAssertFalse(LaunchAgentManager.isApprovedApplicationLocation(bundleURL: URL(fileURLWithPath: "/Applications/NotAnApp.txt")))
    }

    @MainActor
    func testBridgeCoordinatorStatusIconsLoggingAndEvents() {
        let suiteName = "com.gmailpushbridge.coordinator.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
        }

        let settings = AppSettings(defaults: defaults, startUpdateChecks: false)
        let coordinator = BridgeCoordinator(settings: settings, enableBackgroundMonitors: false)

        // Initial state
        XCTAssertEqual(coordinator.connectionState, .disconnected)
        XCTAssertEqual(coordinator.statusSummaryText, "Disconnected")
        XCTAssertEqual(coordinator.menuBarIconName, "envelope")

        // State updates via handleIMAPEvent
        coordinator.handleIMAPEvent(.stateChanged(.connecting))
        XCTAssertEqual(coordinator.statusSummaryText, "Connecting to Gmail IMAP…")
        XCTAssertEqual(coordinator.menuBarIconName, "arrow.triangle.2.circlepath.circle")

        coordinator.handleIMAPEvent(.stateChanged(.authenticating))
        XCTAssertEqual(coordinator.statusSummaryText, "Authenticating…")
        XCTAssertEqual(coordinator.menuBarIconName, "arrow.triangle.2.circlepath.circle")

        coordinator.handleIMAPEvent(.stateChanged(.selectingMailbox("INBOX")))
        XCTAssertEqual(coordinator.statusSummaryText, "Selecting INBOX…")
        XCTAssertEqual(coordinator.menuBarIconName, "arrow.triangle.2.circlepath.circle")

        coordinator.handleIMAPEvent(.stateChanged(.reconnecting(attempt: 1, delaySeconds: 2)))
        XCTAssertEqual(coordinator.statusSummaryText, "Reconnecting (#1 in 2s)…")
        XCTAssertEqual(coordinator.menuBarIconName, "arrow.triangle.2.circlepath.circle")

        coordinator.handleIMAPEvent(.stateChanged(.idling(mailbox: "INBOX", existsCount: 3)))
        XCTAssertEqual(coordinator.statusSummaryText, "Connected • IDLE on INBOX (3 msgs)")
        XCTAssertEqual(coordinator.menuBarIconName, "bolt.horizontal.circle.fill")

        coordinator.handleIMAPEvent(.stateChanged(.authFailed("bad")))
        XCTAssertEqual(coordinator.statusSummaryText, "Auth Failed: bad")
        XCTAssertEqual(coordinator.menuBarIconName, "exclamationmark.triangle.fill")

        coordinator.handleIMAPEvent(.stateChanged(.error("network dropped")))
        XCTAssertEqual(coordinator.statusSummaryText, "Error: network dropped")
        XCTAssertEqual(coordinator.menuBarIconName, "exclamationmark.triangle.fill")

        // Pause overrides state summary & icon
        coordinator.pauseMonitoring()
        XCTAssertTrue(coordinator.isPaused)
        XCTAssertEqual(coordinator.statusSummaryText, "Paused")
        XCTAssertEqual(coordinator.menuBarIconName, "envelope.badge.fill")

        // Log event handling and 60-entry buffer cap
        coordinator.handleIMAPEvent(.log("Test IMAP log"))
        XCTAssertEqual(coordinator.activityLog.first?.message, "Test IMAP log")

        for idx in 1...70 {
            coordinator.appendLog("Entry \(idx)")
        }
        XCTAssertEqual(coordinator.activityLog.count, 60)
        XCTAssertEqual(coordinator.activityLog.first?.message, "Entry 70")
        XCTAssertEqual(coordinator.activityLog.last?.message, "Entry 11")
    }

    @MainActor
    func testBridgeCoordinatorLowPowerModeTransitions() {
        let suiteName = "com.gmailpushbridge.lowpower.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
        }

        let settings = AppSettings(defaults: defaults, startUpdateChecks: false)
        let coordinator = BridgeCoordinator(settings: settings, enableBackgroundMonitors: false)

        XCTAssertFalse(coordinator.isLowPowerModeEnabled)
        XCTAssertFalse(coordinator.isPausedForLowPowerMode)

        coordinator.handleIMAPEvent(.stateChanged(.idling(mailbox: "INBOX", existsCount: 3)))
        XCTAssertEqual(coordinator.statusSummaryText, "Connected • IDLE on INBOX (3 msgs)")

        // .reduceActivity appends "• Low Power" while idling
        coordinator.handleLowPowerModeChanged(true)
        XCTAssertTrue(coordinator.isLowPowerModeEnabled)
        XCTAssertFalse(coordinator.isPausedForLowPowerMode)
        XCTAssertEqual(coordinator.statusSummaryText, "Connected • IDLE on INBOX (3 msgs) • Low Power")
        XCTAssertEqual(coordinator.menuBarIconName, "bolt.horizontal.circle.fill")

        // .keepNormal removes "• Low Power" suffix
        settings.lowPowerModeBehavior = .keepNormal
        coordinator.handleLowPowerModeBehaviorChanged(.keepNormal)
        XCTAssertEqual(coordinator.statusSummaryText, "Connected • IDLE on INBOX (3 msgs)")

        // Switching to .pauseIdle while Low Power Mode is active enters standby
        settings.lowPowerModeBehavior = .pauseIdle
        coordinator.handleLowPowerModeBehaviorChanged(.pauseIdle)
        XCTAssertTrue(coordinator.isPausedForLowPowerMode)
        XCTAssertEqual(coordinator.connectionState, .disconnected)
        XCTAssertEqual(coordinator.statusSummaryText, "Standby (Low Power Mode)")
        XCTAssertEqual(coordinator.menuBarIconName, "bolt.slash.circle")

        // Disabling Low Power Mode clears Low Power standby
        coordinator.handleLowPowerModeChanged(false)
        XCTAssertFalse(coordinator.isLowPowerModeEnabled)
        XCTAssertFalse(coordinator.isPausedForLowPowerMode)
        XCTAssertEqual(coordinator.statusSummaryText, "Disconnected")
        XCTAssertEqual(coordinator.menuBarIconName, "envelope")

        // Enabling Low Power Mode directly when .pauseIdle is configured enters standby
        coordinator.handleLowPowerModeChanged(true)
        XCTAssertTrue(coordinator.isPausedForLowPowerMode)
        XCTAssertEqual(coordinator.statusSummaryText, "Standby (Low Power Mode)")
        XCTAssertEqual(coordinator.menuBarIconName, "bolt.slash.circle")

        coordinator.handleLowPowerModeChanged(false)
        XCTAssertFalse(coordinator.isPausedForLowPowerMode)
    }

    @MainActor
    func testBridgeCoordinatorSleepAndWakeTransitions() {
        let suiteName = "com.gmailpushbridge.sleepwake.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
        }

        let settings = AppSettings(defaults: defaults, startUpdateChecks: false)
        let coordinator = BridgeCoordinator(settings: settings, enableBackgroundMonitors: false)

        XCTAssertFalse(coordinator.isSleeping)
        coordinator.handleIMAPEvent(.stateChanged(.idling(mailbox: "INBOX", existsCount: 3)))
        XCTAssertEqual(coordinator.connectionState, .idling(mailbox: "INBOX", existsCount: 3))

        coordinator.handleSystemSleep()
        XCTAssertTrue(coordinator.isSleeping)
        XCTAssertEqual(coordinator.connectionState, .disconnected)

        coordinator.handleSystemWake()
        XCTAssertFalse(coordinator.isSleeping)
    }

    @MainActor
    func testBridgeCoordinatorPushFilterEventsAndFallback() {
        let suiteName = "com.gmailpushbridge.filter.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
        }

        let settings = AppSettings(defaults: defaults, startUpdateChecks: false)
        let coordinator = BridgeCoordinator(settings: settings, enableBackgroundMonitors: false)

        XCTAssertEqual(coordinator.totalPushesFilteredOut, 0)

        coordinator.handleIMAPEvent(.filteredMailSkipped(existsCount: 42, query: "category:primary"))
        XCTAssertEqual(coordinator.totalPushesFilteredOut, 1)
        XCTAssertEqual(coordinator.totalPushesTriggered, 0)
        XCTAssertEqual(coordinator.lastTriggerSummary, "Filtered out (* 42 EXISTS — non-matching category)")

        // Enabling filter with all categories & Important unchecked auto-restores Primary
        settings.filterByGmailCategories = true
        settings.pushCategoryPrimary = false
        settings.pushCategoryUpdates = false
        settings.pushCategorySocial = false
        settings.pushCategoryPromotions = false
        settings.pushCategoryForums = false
        settings.pushImportantOnly = false

        coordinator.handlePushFilterSettingsChanged()
        XCTAssertTrue(settings.pushCategoryPrimary)
        XCTAssertEqual(settings.compiledGmailFilterQuery(), "category:primary")
        XCTAssertTrue(coordinator.activityLog.first?.message.contains("category:primary") == true)

        // Disabling filter logs disabled state
        settings.filterByGmailCategories = false
        coordinator.handlePushFilterSettingsChanged()
        XCTAssertNil(settings.compiledGmailFilterQuery())
        XCTAssertTrue(coordinator.activityLog.first?.message.contains("disabled") == true)
    }

    // MARK: - Tasks Sync Coordinator Tests

    @MainActor
    private func makeIsolatedSettings() -> AppSettings {
        let suiteName = "com.gmailpushbridge.taskssync.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
        }
        return AppSettings(defaults: defaults, startUpdateChecks: false)
    }

    private func makeTempTasksStore() -> TasksSyncStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoordinatorTasksStore-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return TasksSyncStore(fileURL: dir.appendingPathComponent("tasks-sync-state.json", isDirectory: false))
    }

    private func configureMockKeychainWithTasksToken(
        email: String = "alice@gmail.com",
        accessToken: String = "ya29.alice-tasks",
        includeTasksScope: Bool = true
    ) throws -> CoordinatorMockKeychainBackend {
        let backend = CoordinatorMockKeychainBackend()
        KeychainStore.configureBackendForTesting(backend)
        addTeardownBlock {
            KeychainStore.resetForTesting()
        }
        let scopes = includeTasksScope
            ? GoogleOAuthManager.mailScopes + [GoogleOAuthManager.tasksScope]
            : GoogleOAuthManager.mailScopes
        let tokenSet = OAuthTokenSet(
            accessToken: accessToken,
            refreshToken: "1//refresh-\(email)",
            expiresAt: Date().addingTimeInterval(3600),
            clientId: "123456.apps.googleusercontent.com",
            clientSecret: "client-secret",
            grantedScopes: scopes
        )
        try KeychainStore.saveOAuthTokens(tokenSet, for: email)
        return backend
    }

    @MainActor
    func testTasksSyncStateRequiresOAuthWhenAppPasswordSelected() {
        let settings = makeIsolatedSettings()
        let mockReminders = CoordinatorMockRemindersBridge(authState: .authorized)
        let coordinator = BridgeCoordinator(
            settings: settings,
            enableBackgroundMonitors: false,
            googleTasksClient: CoordinatorMockGoogleTasksAPI(),
            remindersBridge: mockReminders,
            tasksSyncStore: makeTempTasksStore()
        )

        XCTAssertEqual(coordinator.tasksSyncState, .disabled)
        XCTAssertFalse(coordinator.isTasksPollingActive)

        settings.authMethod = .appPassword
        settings.tasksSyncEnabled = true
        coordinator.handleTasksSyncSettingsChanged()

        XCTAssertEqual(coordinator.tasksSyncState, .requiresOAuth)
        XCTAssertFalse(coordinator.isTasksPollingActive)

        settings.tasksSyncEnabled = false
        coordinator.handleTasksSyncSettingsChanged()

        XCTAssertEqual(coordinator.tasksSyncState, .disabled)
        XCTAssertFalse(coordinator.isTasksPollingActive)
    }

    @MainActor
    func testTasksSyncRemainsActiveWhenAppleMailCloses() throws {
        _ = try configureMockKeychainWithTasksToken(email: "alice@gmail.com", includeTasksScope: true)

        let settings = makeIsolatedSettings()
        settings.authMethod = .oauth2
        settings.gmailAddress = "alice@gmail.com"
        settings.autoDisconnectWhenMailClosed = true
        settings.tasksSyncEnabled = true

        let mockReminders = CoordinatorMockRemindersBridge(authState: .authorized)
        let coordinator = BridgeCoordinator(
            settings: settings,
            enableBackgroundMonitors: false,
            googleTasksClient: CoordinatorMockGoogleTasksAPI(),
            remindersBridge: mockReminders,
            tasksSyncStore: makeTempTasksStore(),
            isMailRunningProvider: { false }
        )

        coordinator.handleTasksSyncSettingsChanged()
        XCTAssertEqual(coordinator.tasksSyncState, .idle)
        XCTAssertTrue(coordinator.isTasksPollingActive)
        XCTAssertEqual(coordinator.activeTasksSyncPollIntervalMinutes, 5)

        // Enter Apple Mail closed standby
        coordinator.startMonitoring()
        XCTAssertTrue(coordinator.isWaitingForMail)
        XCTAssertEqual(coordinator.connectionState, .disconnected)

        // Tasks Sync must NOT pause when Apple Mail closes
        XCTAssertEqual(coordinator.tasksSyncState, .idle)
        XCTAssertTrue(coordinator.isTasksPollingActive)
        XCTAssertEqual(coordinator.activeTasksSyncPollIntervalMinutes, 5)

        // Toggling auto-disconnect back off & on again also leaves Tasks Sync active
        settings.autoDisconnectWhenMailClosed = false
        coordinator.handleAutoDisconnectSettingChanged(false)
        XCTAssertFalse(coordinator.isWaitingForMail)
        XCTAssertEqual(coordinator.tasksSyncState, .idle)
        XCTAssertTrue(coordinator.isTasksPollingActive)

        settings.autoDisconnectWhenMailClosed = true
        coordinator.handleAutoDisconnectSettingChanged(true)
        XCTAssertTrue(coordinator.isWaitingForMail)
        XCTAssertEqual(coordinator.tasksSyncState, .idle)
        XCTAssertTrue(coordinator.isTasksPollingActive)

        // Sleep pauses Tasks Sync even while Mail is in standby; wake resumes Tasks Sync while Mail remains in standby
        coordinator.handleSystemSleep()
        XCTAssertEqual(coordinator.tasksSyncState, .paused)
        XCTAssertFalse(coordinator.isTasksPollingActive)

        coordinator.handleSystemWake()
        XCTAssertTrue(coordinator.isWaitingForMail)
        XCTAssertEqual(coordinator.tasksSyncState, .idle)
        XCTAssertTrue(coordinator.isTasksPollingActive)
    }

    @MainActor
    func testTasksSyncRespectsPauseSleepAndLowPowerMode() throws {
        _ = try configureMockKeychainWithTasksToken(email: "alice@gmail.com", includeTasksScope: true)

        let settings = makeIsolatedSettings()
        settings.authMethod = .oauth2
        settings.gmailAddress = "alice@gmail.com"
        settings.tasksSyncEnabled = true
        settings.tasksSyncIntervalMinutes = 5
        settings.lowPowerModeBehavior = .reduceActivity

        let mockReminders = CoordinatorMockRemindersBridge(authState: .authorized)
        let coordinator = BridgeCoordinator(
            settings: settings,
            enableBackgroundMonitors: false,
            googleTasksClient: CoordinatorMockGoogleTasksAPI(),
            remindersBridge: mockReminders,
            tasksSyncStore: makeTempTasksStore(),
            isMailRunningProvider: { true }
        )

        coordinator.handleTasksSyncSettingsChanged()
        XCTAssertEqual(coordinator.tasksSyncState, .idle)
        XCTAssertTrue(coordinator.isTasksPollingActive)
        XCTAssertEqual(coordinator.activeTasksSyncPollIntervalMinutes, 5)

        // Global pause pauses Tasks Sync without clearing tasksSyncEnabled
        coordinator.pauseMonitoring()
        XCTAssertTrue(coordinator.isPaused)
        XCTAssertTrue(settings.tasksSyncEnabled)
        XCTAssertEqual(coordinator.tasksSyncState, .paused)
        XCTAssertFalse(coordinator.isTasksPollingActive)

        // Resuming restores Tasks Sync
        coordinator.startMonitoring()
        XCTAssertFalse(coordinator.isPaused)
        XCTAssertEqual(coordinator.tasksSyncState, .idle)
        XCTAssertTrue(coordinator.isTasksPollingActive)

        // Sleep pauses Tasks Sync; wake restores it
        coordinator.handleSystemSleep()
        XCTAssertTrue(coordinator.isSleeping)
        XCTAssertEqual(coordinator.tasksSyncState, .paused)
        XCTAssertFalse(coordinator.isTasksPollingActive)

        coordinator.handleSystemWake()
        XCTAssertFalse(coordinator.isSleeping)
        XCTAssertEqual(coordinator.tasksSyncState, .idle)
        XCTAssertTrue(coordinator.isTasksPollingActive)

        // Low Power Mode with .reduceActivity widens poll interval to 15m
        coordinator.handleLowPowerModeChanged(true)
        XCTAssertTrue(coordinator.isLowPowerModeEnabled)
        XCTAssertFalse(coordinator.isPausedForLowPowerMode)
        XCTAssertEqual(coordinator.tasksSyncState, .idle)
        XCTAssertTrue(coordinator.isTasksPollingActive)
        XCTAssertEqual(coordinator.activeTasksSyncPollIntervalMinutes, 15)

        // Switching to .pauseIdle pauses background polling without clearing tasksSyncEnabled
        settings.lowPowerModeBehavior = .pauseIdle
        coordinator.handleLowPowerModeBehaviorChanged(.pauseIdle)
        XCTAssertTrue(coordinator.isPausedForLowPowerMode)
        XCTAssertTrue(settings.tasksSyncEnabled)
        XCTAssertEqual(coordinator.tasksSyncState, .paused)
        XCTAssertFalse(coordinator.isTasksPollingActive)
        XCTAssertNil(coordinator.activeTasksSyncPollIntervalMinutes)

        // Disabling Low Power Mode resumes polling at configured 5m interval
        coordinator.handleLowPowerModeChanged(false)
        XCTAssertFalse(coordinator.isPausedForLowPowerMode)
        XCTAssertEqual(coordinator.tasksSyncState, .idle)
        XCTAssertTrue(coordinator.isTasksPollingActive)
        XCTAssertEqual(coordinator.activeTasksSyncPollIntervalMinutes, 5)

        // Enabling Low Power Mode directly when .pauseIdle is active pauses polling cleanly
        coordinator.handleLowPowerModeChanged(true)
        XCTAssertTrue(coordinator.isPausedForLowPowerMode)
        XCTAssertTrue(settings.tasksSyncEnabled)
        XCTAssertEqual(coordinator.tasksSyncState, .paused)
        XCTAssertFalse(coordinator.isTasksPollingActive)

        // Switching back to .keepNormal resumes polling at configured interval
        settings.lowPowerModeBehavior = .keepNormal
        coordinator.handleLowPowerModeBehaviorChanged(.keepNormal)
        XCTAssertFalse(coordinator.isPausedForLowPowerMode)
        XCTAssertEqual(coordinator.tasksSyncState, .idle)
        XCTAssertTrue(coordinator.isTasksPollingActive)
        XCTAssertEqual(coordinator.activeTasksSyncPollIntervalMinutes, 5)
    }

    @MainActor
    func testTasksSyncErrorMappingsAndRecovery() async throws {
        _ = try configureMockKeychainWithTasksToken(email: "alice@gmail.com", includeTasksScope: true)

        let settings = makeIsolatedSettings()
        settings.authMethod = .oauth2
        settings.gmailAddress = "alice@gmail.com"
        settings.tasksSyncEnabled = true

        let mockGoogle = CoordinatorMockGoogleTasksAPI()
        let mockReminders = CoordinatorMockRemindersBridge(authState: .authorized)
        let coordinator = BridgeCoordinator(
            settings: settings,
            enableBackgroundMonitors: false,
            googleTasksClient: mockGoogle,
            remindersBridge: mockReminders,
            tasksSyncStore: makeTempTasksStore()
        )
        coordinator.handleTasksSyncSettingsChanged()
        XCTAssertEqual(coordinator.tasksSyncState, .idle)

        // 1. GoogleTasksError.apiNotEnabled -> .apiNotEnabled
        mockGoogle.fetchListsError = GoogleTasksError.apiNotEnabled("Tasks API disabled")
        await coordinator.performTasksSyncNow(reason: "Test API disabled")
        XCTAssertEqual(coordinator.tasksSyncState, .apiNotEnabled)
        XCTAssertFalse(coordinator.isTasksPollingActive)

        // 2. GoogleTasksError.insufficientScope -> .needsGoogleTasksAuth
        mockGoogle.fetchListsError = GoogleTasksError.insufficientScope("Missing scope")
        await coordinator.performTasksSyncNow(reason: "Test insufficient scope")
        XCTAssertEqual(coordinator.tasksSyncState, .needsGoogleTasksAuth)
        XCTAssertFalse(coordinator.isTasksPollingActive)

        // 3. GoogleTasksError.unauthorized -> .needsGoogleTasksAuth
        mockGoogle.fetchListsError = GoogleTasksError.unauthorized("Revoked token")
        await coordinator.performTasksSyncNow(reason: "Test unauthorized")
        XCTAssertEqual(coordinator.tasksSyncState, .needsGoogleTasksAuth)
        XCTAssertFalse(coordinator.isTasksPollingActive)
        XCTAssertFalse(coordinator.canSyncTasksNow)

        // 3b. Mid-pass GoogleOAuthError from fetchTasks -> .needsGoogleTasksAuth or .error
        mockGoogle.fetchListsError = nil
        mockGoogle.lists = [GoogleTaskList(id: "list-1", title: "My Tasks")]
        mockGoogle.fetchTasksError = GoogleOAuthError.noStoredTokens
        await coordinator.performTasksSyncNow(reason: "Test mid-pass noStoredTokens")
        XCTAssertEqual(coordinator.tasksSyncState, .needsGoogleTasksAuth)
        XCTAssertFalse(coordinator.isTasksPollingActive)
        XCTAssertFalse(coordinator.canSyncTasksNow)

        mockGoogle.fetchTasksError = GoogleOAuthError.tokenExchangeFailed("invalid_grant")
        await coordinator.performTasksSyncNow(reason: "Test mid-pass invalid_grant")
        XCTAssertEqual(coordinator.tasksSyncState, .needsGoogleTasksAuth)
        XCTAssertFalse(coordinator.isTasksPollingActive)
        XCTAssertFalse(coordinator.canSyncTasksNow)

        mockGoogle.fetchTasksError = GoogleOAuthError.tokenExchangeFailed("HTTP 503")
        await coordinator.performTasksSyncNow(reason: "Test mid-pass transient token error")
        XCTAssertEqual(
            coordinator.tasksSyncState,
            .error(GoogleOAuthError.tokenExchangeFailed("HTTP 503").localizedDescription)
        )
        XCTAssertTrue(coordinator.isTasksPollingActive)
        XCTAssertTrue(coordinator.canSyncTasksNow)
        mockGoogle.fetchTasksError = nil

        // 4. AppleRemindersError.targetListNotFound -> .missingTargetList(...)
        mockGoogle.fetchListsError = nil
        settings.targetRemindersListIdentifier = "missing-list-id"
        settings.targetRemindersListName = "Work"
        coordinator.handleTasksSyncSettingsChanged()
        XCTAssertEqual(coordinator.tasksSyncState, .missingTargetList("Work"))
        XCTAssertFalse(coordinator.isTasksPollingActive)

        // Also test runSync throwing targetListNotFound directly
        await coordinator.performTasksSyncNow(reason: "Test missing target list")
        XCTAssertEqual(coordinator.tasksSyncState, .missingTargetList("Work"))
        XCTAssertFalse(coordinator.isTasksPollingActive)

        // 5. Transient network error keeps polling active & recovers on next pass
        settings.targetRemindersListIdentifier = ""
        settings.targetRemindersListName = ""
        coordinator.handleTasksSyncSettingsChanged()
        XCTAssertTrue(coordinator.isTasksPollingActive)

        mockGoogle.fetchListsError = GoogleTasksError.networkError("offline")
        await coordinator.performTasksSyncNow(reason: "Test offline")
        XCTAssertEqual(coordinator.tasksSyncState, .error(GoogleTasksError.networkError("offline").localizedDescription))
        XCTAssertTrue(coordinator.isTasksPollingActive)

        // 6. Successful sync restores .idle, updates date/count/summary, logs activity
        mockGoogle.fetchListsError = nil
        mockGoogle.lists = [GoogleTaskList(id: "list-1", title: "My Tasks")]
        mockGoogle.tasksByList = [
            "list-1": [GoogleTask(id: "t1", title: "Pay rent", status: "needsAction")]
        ]
        await coordinator.performTasksSyncNow(reason: "Manual sync")
        XCTAssertEqual(coordinator.tasksSyncState, .idle)
        XCTAssertNotNil(coordinator.lastTasksSyncDate)
        XCTAssertEqual(coordinator.trackedTasksCount, 1)
        XCTAssertTrue(coordinator.lastTasksSyncSummary.contains("1 tracked"))
        XCTAssertTrue(coordinator.activityLog.contains { $0.message.contains("Tasks Sync") })
    }

    @MainActor
    func testTasksSyncPermissionsResetAndSignOutLifecycle() async throws {
        _ = try configureMockKeychainWithTasksToken(email: "alice@gmail.com", includeTasksScope: true)

        let settings = makeIsolatedSettings()
        settings.authMethod = .oauth2
        settings.gmailAddress = "alice@gmail.com"
        settings.tasksSyncEnabled = true

        let mockGoogle = CoordinatorMockGoogleTasksAPI()
        mockGoogle.lists = [GoogleTaskList(id: "list-1", title: "Personal")]
        mockGoogle.tasksByList = [
            "list-1": [GoogleTask(id: "t1", title: "Call dentist", status: "needsAction")]
        ]
        let mockReminders = CoordinatorMockRemindersBridge(authState: .notDetermined)
        mockReminders.requestAccessResult = .authorized

        let coordinator = BridgeCoordinator(
            settings: settings,
            enableBackgroundMonitors: false,
            googleTasksClient: mockGoogle,
            remindersBridge: mockReminders,
            tasksSyncStore: makeTempTasksStore()
        )

        coordinator.handleTasksSyncSettingsChanged()
        XCTAssertEqual(coordinator.remindersAuthState, .notDetermined)
        XCTAssertEqual(coordinator.tasksSyncState, .needsRemindersPermission)
        XCTAssertFalse(coordinator.isTasksPollingActive)

        await coordinator.requestRemindersAccess()
        XCTAssertEqual(coordinator.remindersAuthState, .authorized)
        XCTAssertFalse(coordinator.availableRemindersLists.isEmpty)
        XCTAssertEqual(coordinator.tasksSyncState, .idle)
        XCTAssertTrue(coordinator.isTasksPollingActive)

        await coordinator.performTasksSyncNow(reason: "Manual sync")
        XCTAssertEqual(coordinator.trackedTasksCount, 1)
        XCTAssertNotNil(coordinator.lastTasksSyncDate)

        await coordinator.performResetTasksSyncState()
        XCTAssertEqual(coordinator.trackedTasksCount, 0)
        XCTAssertNil(coordinator.lastTasksSyncDate)

        coordinator.signOutOAuth()
        XCTAssertEqual(coordinator.tasksSyncState, .needsGoogleTasksAuth)
        XCTAssertFalse(coordinator.isTasksPollingActive)
    }

    @MainActor
    func testGoogleTasksClientResolvesGmailAddressDynamically() async throws {
        _ = try configureMockKeychainWithTasksToken(
            email: "alice@gmail.com",
            accessToken: "token-alice",
            includeTasksScope: true
        )
        let bobTokens = OAuthTokenSet(
            accessToken: "token-bob",
            refreshToken: "1//refresh-bob",
            expiresAt: Date().addingTimeInterval(3600),
            clientId: "123456.apps.googleusercontent.com",
            clientSecret: "client-secret",
            grantedScopes: GoogleOAuthManager.mailScopes + [GoogleOAuthManager.tasksScope]
        )
        try KeychainStore.saveOAuthTokens(bobTokens, for: "bob@gmail.com")

        let settings = makeIsolatedSettings()
        settings.gmailAddress = "alice@gmail.com"

        var seenAuthHeaders: [String] = []
        CoordinatorMockURLProtocol.setHandler { request in
            seenAuthHeaders.append(request.value(forHTTPHeaderField: "Authorization") ?? "")
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(#"{"items":[]}"#.utf8))
        }
        addTeardownBlock {
            CoordinatorMockURLProtocol.reset()
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CoordinatorMockURLProtocol.self]
        let mockSession = URLSession(configuration: config)

        let client = BridgeCoordinator.makeGoogleTasksClient(settings: settings, urlSession: mockSession)

        _ = try await client.fetchTaskLists()
        settings.gmailAddress = "bob@gmail.com"
        _ = try await client.fetchTaskLists()

        XCTAssertEqual(seenAuthHeaders, ["Bearer token-alice", "Bearer token-bob"])
    }

    @MainActor
    private func makeReadyTasksSyncCoordinator(
        email: String = "alice@gmail.com",
        googleAPI: CoordinatorMockGoogleTasksAPI,
        remindersBridge: CoordinatorMockRemindersBridge = CoordinatorMockRemindersBridge(authState: .authorized),
        store: TasksSyncStore
    ) throws -> (settings: AppSettings, coordinator: BridgeCoordinator) {
        _ = try configureMockKeychainWithTasksToken(email: email, includeTasksScope: true)
        let settings = makeIsolatedSettings()
        settings.authMethod = .oauth2
        settings.gmailAddress = email
        settings.tasksSyncEnabled = true

        let coordinator = BridgeCoordinator(
            settings: settings,
            enableBackgroundMonitors: false,
            googleTasksClient: googleAPI,
            remindersBridge: remindersBridge,
            tasksSyncStore: store
        )
        coordinator.handleTasksSyncSettingsChanged()
        return (settings, coordinator)
    }

    @MainActor
    private func waitUntilTasksSyncIdle(_ coordinator: BridgeCoordinator, timeoutSeconds: TimeInterval = 2.0) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while coordinator.hasActiveTasksSyncPass {
            if Date() >= deadline {
                XCTFail("Timed out waiting for active Tasks Sync passes to finish")
                break
            }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    @MainActor
    func testInFlightManualSyncCancelledAndIgnoredWhenDisabled() async throws {
        let store = makeTempTasksStore()
        let gate = CoordinatorAsyncGate()
        let mockGoogle = CoordinatorMockGoogleTasksAPI()
        mockGoogle.lists = [GoogleTaskList(id: "list-1", title: "My Tasks")]
        mockGoogle.tasksByList = [
            "list-1": [GoogleTask(id: "t1", title: "Stale task", status: "needsAction")]
        ]
        mockGoogle.onFetchTaskLists = { _ in
            await gate.enterAndWaitForRelease()
        }
        let mockReminders = CoordinatorMockRemindersBridge(authState: .authorized)

        let (settings, coordinator) = try makeReadyTasksSyncCoordinator(
            googleAPI: mockGoogle,
            remindersBridge: mockReminders,
            store: store
        )

        coordinator.syncTasksNow()
        await gate.waitUntilEntered()
        XCTAssertEqual(coordinator.tasksSyncState, .syncing)

        settings.tasksSyncEnabled = false
        coordinator.handleTasksSyncSettingsChanged()
        XCTAssertEqual(coordinator.tasksSyncState, .disabled)
        XCTAssertFalse(coordinator.isTasksPollingActive)

        await gate.release()
        try await waitUntilTasksSyncIdle(coordinator)

        XCTAssertEqual(mockGoogle.observedCancellationAfterFetchLists, [true])
        XCTAssertEqual(coordinator.tasksSyncState, .disabled)
        XCTAssertNil(coordinator.lastTasksSyncDate)
        XCTAssertEqual(coordinator.trackedTasksCount, 0)
        XCTAssertTrue(mockReminders.reminders.isEmpty)

        let diskState = await store.loadAccountState(for: "alice@gmail.com")
        XCTAssertTrue(diskState.records.isEmpty)
        XCTAssertNil(diskState.lastSuccessfulSyncAt)
    }

    @MainActor
    func testInFlightManualSyncCancelledAndErrorIgnoredOnSignOut() async throws {
        let store = makeTempTasksStore()
        let gate = CoordinatorAsyncGate()
        let mockGoogle = CoordinatorMockGoogleTasksAPI()
        mockGoogle.fetchListsError = GoogleTasksError.networkError("dropped")
        mockGoogle.onFetchTaskLists = { _ in
            await gate.enterAndWaitForRelease()
        }

        let (_, coordinator) = try makeReadyTasksSyncCoordinator(
            googleAPI: mockGoogle,
            store: store
        )

        coordinator.syncTasksNow()
        await gate.waitUntilEntered()
        XCTAssertEqual(coordinator.tasksSyncState, .syncing)

        coordinator.signOutOAuth()
        XCTAssertEqual(coordinator.tasksSyncState, .needsGoogleTasksAuth)
        XCTAssertNil(coordinator.lastTasksSyncDate)
        XCTAssertEqual(coordinator.trackedTasksCount, 0)
        XCTAssertFalse(coordinator.isTasksPollingActive)

        await gate.release()
        try await waitUntilTasksSyncIdle(coordinator)

        XCTAssertEqual(mockGoogle.observedCancellationAfterFetchLists, [true])
        XCTAssertEqual(coordinator.tasksSyncState, .needsGoogleTasksAuth)
        XCTAssertNil(coordinator.lastTasksSyncDate)
        XCTAssertEqual(coordinator.trackedTasksCount, 0)

        let diskState = await store.loadAccountState(for: "alice@gmail.com")
        XCTAssertTrue(diskState.records.isEmpty)
        XCTAssertNil(diskState.lastSuccessfulSyncAt)
    }

    @MainActor
    func testInFlightAndQueuedSyncDoNotOverwriteResetState() async throws {
        let store = makeTempTasksStore()
        let mockGoogle = CoordinatorMockGoogleTasksAPI()
        mockGoogle.lists = [GoogleTaskList(id: "list-1", title: "My Tasks")]
        mockGoogle.tasksByList = [
            "list-1": [GoogleTask(id: "t1", title: "Initial task", status: "needsAction")]
        ]

        let (_, coordinator) = try makeReadyTasksSyncCoordinator(
            googleAPI: mockGoogle,
            store: store
        )

        // Baseline sync persists 1 tracked record on disk.
        await coordinator.performTasksSyncNow(reason: "Baseline")
        XCTAssertEqual(coordinator.trackedTasksCount, 1)
        XCTAssertNotNil(coordinator.lastTasksSyncDate)

        // Next sync + queued follow-up pass block in flight.
        let gate1 = CoordinatorAsyncGate()
        mockGoogle.tasksByList = [
            "list-1": [
                GoogleTask(id: "t1", title: "Initial task", status: "needsAction"),
                GoogleTask(id: "t2", title: "Second task", status: "needsAction")
            ]
        ]
        mockGoogle.onFetchTaskLists = { callNumber in
            if callNumber == 2 {
                await gate1.enterAndWaitForRelease()
            }
        }

        coordinator.syncTasksNow()
        await gate1.waitUntilEntered()
        let queuedTask = Task {
            await coordinator.performTasksSyncNow(reason: "Queued follow-up")
        }
        let queueDeadline = Date().addingTimeInterval(2.0)
        while await coordinator.queuedTasksSyncFollowUpCount < 1, Date() < queueDeadline {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        let queuedCount = await coordinator.queuedTasksSyncFollowUpCount
        XCTAssertEqual(queuedCount, 1)

        // Reset via async performResetTasksSyncState() while Pass 1 & queued Pass 2 are in flight.
        await coordinator.performResetTasksSyncState()
        XCTAssertNil(coordinator.lastTasksSyncDate)
        XCTAssertEqual(coordinator.trackedTasksCount, 0)
        XCTAssertEqual(coordinator.tasksSyncState, .idle)

        await gate1.release()
        await queuedTask.value
        try await waitUntilTasksSyncIdle(coordinator)

        XCTAssertEqual(mockGoogle.fetchTaskListsCallCount, 2)
        XCTAssertNil(coordinator.lastTasksSyncDate)
        XCTAssertEqual(coordinator.trackedTasksCount, 0)
        XCTAssertEqual(coordinator.tasksSyncState, .idle)

        let diskStateAfterAsyncReset = await store.loadAccountState(for: "alice@gmail.com")
        XCTAssertTrue(diskStateAfterAsyncReset.records.isEmpty)
        XCTAssertNil(diskStateAfterAsyncReset.lastSuccessfulSyncAt)

        // Also test synchronous resetTasksSyncState() while a sync pass is in flight.
        let gate2 = CoordinatorAsyncGate()
        mockGoogle.onFetchTaskLists = { callNumber in
            if callNumber == 3 {
                await gate2.enterAndWaitForRelease()
            }
        }

        coordinator.syncTasksNow()
        await gate2.waitUntilEntered()
        coordinator.resetTasksSyncState()
        await gate2.release()
        try await waitUntilTasksSyncIdle(coordinator)

        let deadline = Date().addingTimeInterval(2.0)
        var diskStateAfterSyncReset = await store.loadAccountState(for: "alice@gmail.com")
        while (!diskStateAfterSyncReset.records.isEmpty || diskStateAfterSyncReset.lastSuccessfulSyncAt != nil),
              Date() < deadline {
            try await Task.sleep(nanoseconds: 1_000_000)
            diskStateAfterSyncReset = await store.loadAccountState(for: "alice@gmail.com")
        }

        XCTAssertNil(coordinator.lastTasksSyncDate)
        XCTAssertEqual(coordinator.trackedTasksCount, 0)
        XCTAssertEqual(coordinator.tasksSyncState, .idle)
        XCTAssertTrue(diskStateAfterSyncReset.records.isEmpty)
        XCTAssertNil(diskStateAfterSyncReset.lastSuccessfulSyncAt)
    }

    @MainActor
    func testInFlightManualSyncCancelledAndIgnoredOnAccountSwitch() async throws {
        let store = makeTempTasksStore()
        let gate = CoordinatorAsyncGate()
        let mockGoogle = CoordinatorMockGoogleTasksAPI()
        mockGoogle.lists = [GoogleTaskList(id: "list-1", title: "My Tasks")]
        mockGoogle.tasksByList = [
            "list-1": [GoogleTask(id: "t1", title: "Alice task", status: "needsAction")]
        ]
        mockGoogle.onFetchTaskLists = { _ in
            await gate.enterAndWaitForRelease()
        }

        let (settings, coordinator) = try makeReadyTasksSyncCoordinator(
            email: "alice@gmail.com",
            googleAPI: mockGoogle,
            store: store
        )

        let bobTokens = OAuthTokenSet(
            accessToken: "ya29.bob-tasks",
            refreshToken: "1//refresh-bob",
            expiresAt: Date().addingTimeInterval(3600),
            clientId: "123456.apps.googleusercontent.com",
            clientSecret: "client-secret",
            grantedScopes: GoogleOAuthManager.mailScopes + [GoogleOAuthManager.tasksScope]
        )
        try KeychainStore.saveOAuthTokens(bobTokens, for: "bob@gmail.com")

        coordinator.syncTasksNow()
        await gate.waitUntilEntered()
        XCTAssertEqual(coordinator.tasksSyncState, .syncing)

        settings.gmailAddress = "bob@gmail.com"
        coordinator.handleTasksSyncSettingsChanged()

        await gate.release()
        try await waitUntilTasksSyncIdle(coordinator)

        XCTAssertEqual(mockGoogle.observedCancellationAfterFetchLists, [true])
        XCTAssertNil(coordinator.lastTasksSyncDate)
        XCTAssertEqual(coordinator.trackedTasksCount, 0)
        XCTAssertEqual(coordinator.tasksSyncState, .idle)

        let aliceDiskState = await store.loadAccountState(for: "alice@gmail.com")
        let bobDiskState = await store.loadAccountState(for: "bob@gmail.com")
        XCTAssertTrue(aliceDiskState.records.isEmpty)
        XCTAssertTrue(bobDiskState.records.isEmpty)
    }

    @MainActor
    func testPauseMonitoringDoesNotCancelInFlightManualSync() async throws {
        let store = makeTempTasksStore()
        let gate = CoordinatorAsyncGate()
        let mockGoogle = CoordinatorMockGoogleTasksAPI()
        mockGoogle.lists = [GoogleTaskList(id: "list-1", title: "My Tasks")]
        mockGoogle.tasksByList = [
            "list-1": [GoogleTask(id: "t1", title: "Keep running", status: "needsAction")]
        ]
        mockGoogle.onFetchTaskLists = { _ in
            await gate.enterAndWaitForRelease()
        }

        let (_, coordinator) = try makeReadyTasksSyncCoordinator(
            googleAPI: mockGoogle,
            store: store
        )

        coordinator.syncTasksNow()
        await gate.waitUntilEntered()
        XCTAssertEqual(coordinator.tasksSyncState, .syncing)

        coordinator.pauseMonitoring()
        XCTAssertTrue(coordinator.isPaused)
        XCTAssertFalse(coordinator.isTasksPollingActive)
        XCTAssertEqual(coordinator.tasksSyncState, .syncing)

        await gate.release()
        try await waitUntilTasksSyncIdle(coordinator)

        XCTAssertEqual(mockGoogle.observedCancellationAfterFetchLists, [false])
        XCTAssertEqual(coordinator.trackedTasksCount, 1)
        XCTAssertNotNil(coordinator.lastTasksSyncDate)
        XCTAssertEqual(coordinator.tasksSyncState, .paused)
    }

    @MainActor
    func testCanSyncTasksNowReflectsEligibilityAndSyncingState() async throws {
        let store = makeTempTasksStore()
        let gate = CoordinatorAsyncGate()
        let mockGoogle = CoordinatorMockGoogleTasksAPI()
        mockGoogle.lists = [GoogleTaskList(id: "list-1", title: "My Tasks")]
        mockGoogle.tasksByList = [
            "list-1": [GoogleTask(id: "t1", title: "Task 1", status: "needsAction")]
        ]
        mockGoogle.onFetchTaskLists = { callNumber in
            if callNumber == 1 {
                await gate.enterAndWaitForRelease()
            }
        }
        let mockReminders = CoordinatorMockRemindersBridge(authState: .authorized)

        let (settings, coordinator) = try makeReadyTasksSyncCoordinator(
            googleAPI: mockGoogle,
            remindersBridge: mockReminders,
            store: store
        )

        // Ready (.idle) -> enabled
        XCTAssertEqual(coordinator.tasksSyncState, .idle)
        XCTAssertTrue(coordinator.canSyncTasksNow)

        // .syncing -> disabled while in flight
        coordinator.syncTasksNow()
        await gate.waitUntilEntered()
        XCTAssertEqual(coordinator.tasksSyncState, .syncing)
        XCTAssertFalse(coordinator.canSyncTasksNow)

        await gate.release()
        try await waitUntilTasksSyncIdle(coordinator)
        XCTAssertEqual(coordinator.tasksSyncState, .idle)
        XCTAssertTrue(coordinator.canSyncTasksNow)

        // .paused -> manual sync still allowed
        coordinator.pauseMonitoring()
        XCTAssertEqual(coordinator.tasksSyncState, .paused)
        XCTAssertTrue(coordinator.canSyncTasksNow)
        coordinator.startMonitoring()

        // .apiNotEnabled & .missingTargetList -> manual retry allowed
        mockGoogle.fetchListsError = GoogleTasksError.apiNotEnabled("Disabled")
        await coordinator.performTasksSyncNow(reason: "API disabled")
        XCTAssertEqual(coordinator.tasksSyncState, .apiNotEnabled)
        XCTAssertTrue(coordinator.canSyncTasksNow)
        mockGoogle.fetchListsError = nil

        settings.targetRemindersListIdentifier = "missing-list"
        settings.targetRemindersListName = "Missing"
        coordinator.handleTasksSyncSettingsChanged()
        XCTAssertEqual(coordinator.tasksSyncState, .missingTargetList("Missing"))
        XCTAssertTrue(coordinator.canSyncTasksNow)
        settings.targetRemindersListIdentifier = ""
        settings.targetRemindersListName = ""
        coordinator.handleTasksSyncSettingsChanged()

        // .needsRemindersPermission -> disabled
        mockReminders.authState = .denied
        coordinator.refreshRemindersLists()
        XCTAssertEqual(coordinator.tasksSyncState, .needsRemindersPermission)
        XCTAssertFalse(coordinator.canSyncTasksNow)
        mockReminders.authState = .authorized
        coordinator.refreshRemindersLists()
        XCTAssertTrue(coordinator.canSyncTasksNow)

        // .requiresOAuth -> disabled
        settings.authMethod = .appPassword
        coordinator.handleTasksSyncSettingsChanged()
        XCTAssertEqual(coordinator.tasksSyncState, .requiresOAuth)
        XCTAssertFalse(coordinator.canSyncTasksNow)
        settings.authMethod = .oauth2
        coordinator.handleTasksSyncSettingsChanged()
        XCTAssertTrue(coordinator.canSyncTasksNow)

        // .disabled -> disabled
        settings.tasksSyncEnabled = false
        coordinator.handleTasksSyncSettingsChanged()
        XCTAssertEqual(coordinator.tasksSyncState, .disabled)
        XCTAssertFalse(coordinator.canSyncTasksNow)
    }
}

private final class CoordinatorMockKeychainBackend: KeychainBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: (data: Data, genericData: Data?)] = [:]

    func readData(service: String, account: String) -> KeychainDataReadResult {
        lock.lock()
        defer { lock.unlock() }
        guard let item = storage["\(service)::\(account)"] else { return .notFound }
        return .data(item.data)
    }

    func readAttributes(service: String, account: String) -> KeychainAttributesReadResult {
        lock.lock()
        defer { lock.unlock() }
        guard let item = storage["\(service)::\(account)"] else { return .notFound }
        return .found(genericData: item.genericData)
    }

    func saveData(_ data: Data, genericData: Data?, service: String, account: String) -> OSStatus {
        lock.lock()
        defer { lock.unlock() }
        let key = "\(service)::\(account)"
        let preserved = genericData ?? storage[key]?.genericData
        storage[key] = (data, preserved)
        return errSecSuccess
    }

    func deleteItem(service: String, account: String) -> OSStatus {
        lock.lock()
        defer { lock.unlock() }
        let removed = storage.removeValue(forKey: "\(service)::\(account)")
        return removed == nil ? errSecItemNotFound : errSecSuccess
    }
}

private actor CoordinatorAsyncGate {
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

private final class CoordinatorMockGoogleTasksAPI: GoogleTasksAPI, @unchecked Sendable {
    private let lock = NSLock()
    var lists: [GoogleTaskList] = []
    var tasksByList: [String: [GoogleTask]] = [:]
    var fetchListsError: Error?
    var fetchTasksError: Error?
    var onFetchTaskLists: (@Sendable (Int) async -> Void)?
    private var _fetchTaskListsCallCount = 0
    private var _observedCancellationAfterFetchLists: [Bool] = []

    var fetchTaskListsCallCount: Int {
        lock.withLock { _fetchTaskListsCallCount }
    }

    var observedCancellationAfterFetchLists: [Bool] {
        lock.withLock { _observedCancellationAfterFetchLists }
    }

    func fetchTaskLists() async throws -> [GoogleTaskList] {
        let (callNumber, hook) = lock.withLock {
            _fetchTaskListsCallCount += 1
            return (_fetchTaskListsCallCount, onFetchTaskLists)
        }
        if let hook {
            await hook(callNumber)
            lock.withLock {
                _observedCancellationAfterFetchLists.append(Task.isCancelled)
            }
        }
        let (error, snapshot) = lock.withLock { (fetchListsError, lists) }
        if let error { throw error }
        return snapshot
    }

    func fetchTasks(inList listId: String) async throws -> [GoogleTask] {
        try lock.withLock {
            if let fetchTasksError {
                throw fetchTasksError
            }
            return tasksByList[listId] ?? []
        }
    }

    func patchTaskCompletion(listId: String, taskId: String, isCompleted: Bool, completedAt: Date?) async throws -> GoogleTask {
        GoogleTask(id: taskId, title: "Patched", status: isCompleted ? "completed" : "needsAction")
    }
}

private final class CoordinatorMockRemindersBridge: AppleRemindersProviding, @unchecked Sendable {
    private let lock = NSLock()
    var authState: RemindersAuthorizationState
    var requestAccessResult: RemindersAuthorizationState = .authorized
    var lists: [AppleRemindersListInfo] = [
        AppleRemindersListInfo(id: "cal-default", title: "Reminders", sourceTitle: "iCloud", isDefault: true)
    ]
    var reminders: [String: AppleReminderSnapshot] = [:]
    private var nextIndex = 1

    init(authState: RemindersAuthorizationState) {
        self.authState = authState
    }

    func authorizationState() -> RemindersAuthorizationState {
        lock.withLock { authState }
    }

    func requestAccess() async throws -> RemindersAuthorizationState {
        lock.withLock {
            authState = requestAccessResult
            return authState
        }
    }

    func listWritableReminderLists() -> [AppleRemindersListInfo] {
        lock.withLock {
            guard authState == .authorized else { return [] }
            return lists
        }
    }

    func calendarExists(identifier: String) -> Bool {
        lock.withLock {
            lists.contains { $0.id == identifier }
        }
    }

    func resolveTargetCalendarIdentifier(configuredIdentifier: String, configuredName: String) throws -> String {
        try lock.withLock {
            guard authState == .authorized else {
                throw AppleRemindersError.notAuthorized
            }
            if configuredIdentifier.isEmpty {
                return lists.first(where: \.isDefault)?.id ?? "cal-default"
            }
            guard let found = lists.first(where: { $0.id == configuredIdentifier }) else {
                throw AppleRemindersError.targetListNotFound(identifier: configuredIdentifier, name: configuredName)
            }
            return found.id
        }
    }

    func fetchReminder(identifier: String?, externalIdentifier: String?) async -> AppleReminderSnapshot? {
        lock.withLock {
            if let identifier, let found = reminders[identifier] {
                return found
            }
            if let externalIdentifier {
                return reminders.values.first { $0.externalIdentifier == externalIdentifier }
            }
            return nil
        }
    }

    func createReminder(inCalendarIdentifier: String, title: String, notes: String?, dueDateYMD: String?) throws -> AppleReminderSnapshot {
        lock.withLock {
            let id = "rem-\(nextIndex)"
            nextIndex += 1
            let snapshot = AppleReminderSnapshot(
                identifier: id,
                externalIdentifier: "ext-\(id)",
                calendarIdentifier: inCalendarIdentifier,
                title: title,
                notes: notes,
                isCompleted: false,
                completionDate: nil,
                dueDateComponents: dueDateYMD.flatMap { AppleRemindersBridge.buildDueDateComponents(ymd: $0, preservingTimeFrom: nil) }
            )
            reminders[id] = snapshot
            return snapshot
        }
    }

    func updateReminder(identifier: String, patch: AppleReminderPatch) throws -> AppleReminderSnapshot {
        try lock.withLock {
            guard let existing = reminders[identifier] else {
                throw AppleRemindersError.reminderNotFound(identifier)
            }
            var resolvedNotes = existing.notes
            if let notesUpdate = patch.notes {
                resolvedNotes = notesUpdate
            }
            var resolvedCompletionDate = existing.completionDate
            if let completionDateUpdate = patch.completionDate {
                resolvedCompletionDate = completionDateUpdate
            }
            let updated = AppleReminderSnapshot(
                identifier: existing.identifier,
                externalIdentifier: existing.externalIdentifier,
                calendarIdentifier: existing.calendarIdentifier,
                title: patch.title ?? existing.title,
                notes: resolvedNotes,
                isCompleted: patch.isCompleted ?? existing.isCompleted,
                completionDate: resolvedCompletionDate,
                dueDateComponents: existing.dueDateComponents
            )
            reminders[identifier] = updated
            return updated
        }
    }

    func deleteReminder(identifier: String) throws {
        lock.withLock {
            _ = reminders.removeValue(forKey: identifier)
        }
    }
}

private final class CoordinatorMockURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    static func setHandler(_ newHandler: @escaping (URLRequest) throws -> (HTTPURLResponse, Data)) {
        lock.lock()
        handler = newHandler
        lock.unlock()
    }

    static func reset() {
        lock.lock()
        handler = nil
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let current = Self.handler
        Self.lock.unlock()
        guard let current else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try current(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
