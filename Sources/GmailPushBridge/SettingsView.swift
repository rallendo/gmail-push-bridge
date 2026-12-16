import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @ObservedObject var coordinator: BridgeCoordinator
    @ObservedObject var settings: AppSettings
    @ObservedObject private var updateManager = UpdateManager.shared

    @State private var oauthClientSecretInput: String = ""
    @State private var appPasswordInput: String = ""
    @State private var saveFeedback: String?
    @State private var launchAtLogin: Bool = LaunchAgentManager.isEnabled
    @State private var showOAuthSetupGuide: Bool = false
    @State private var isRequestingRemindersAccess: Bool = false
    @State private var tasksAuthError: String?

    private static let googleTasksAPILibraryURL = URL(string: "https://console.cloud.google.com/apis/library/tasks.googleapis.com")
    private static let remindersPrivacySettingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Reminders")

    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateStyle = .none
        df.timeStyle = .medium
        return df
    }()

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 14) {
                statusBanner
                authGroupBox
                appleMailSection
                tasksSyncSection
                pushFilterSection
                timingSection
                updatesSection
                activityLogSection
                sponsorSection
            }
            .padding(18)
        }
        .frame(minWidth: 540, idealWidth: 640, maxWidth: .infinity,
               minHeight: 520, idealHeight: 740, maxHeight: .infinity)
        .sheet(isPresented: $showOAuthSetupGuide) {
            OAuthSetupGuideSheet()
        }
        .onAppear {
            launchAtLogin = LaunchAgentManager.isEnabled
            if settings.tasksSyncEnabled {
                coordinator.refreshRemindersLists()
            }
        }
    }

    private var statusBanner: some View {
        HStack(spacing: 12) {
            Circle()
                .fill(statusColor)
                .frame(width: 10, height: 10)

            VStack(alignment: .leading, spacing: 2) {
                Text(coordinator.statusSummaryText)
                    .font(.subheadline.weight(.semibold))
                Text(coordinator.lastTriggerSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if coordinator.isPaused {
                Button("Resume") { coordinator.startMonitoring() }
            } else if coordinator.connectionState.isIdling {
                Button("Pause") { coordinator.pauseMonitoring() }
            } else {
                Button("Reconnect") { coordinator.reconnectNow() }
            }
        }
        .padding(12)
        .background(Color.secondary.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.secondary.opacity(0.15), lineWidth: 1)
        )
    }

    private var authGroupBox: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                Picker("Auth Mode", selection: $settings.authMethod) {
                    Text("Google OAuth 2.0").tag(GmailAuthMethod.oauth2)
                    Text("App Password").tag(GmailAuthMethod.appPassword)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .onChange(of: settings.authMethod) { _ in
                    if settings.tasksSyncEnabled {
                        coordinator.handleTasksSyncSettingsChanged()
                    }
                }

                if settings.authMethod == .oauth2 {
                    oauthSectionContent
                } else {
                    appPasswordSectionContent
                }
            }
            .padding(.vertical, 4)
        } label: {
            Label("Gmail Authentication (Stored in Keychain)", systemImage: "key.fill")
                .font(.headline)
        }
    }

    @ViewBuilder
    private var oauthSectionContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Setup Guide helper banner
            HStack(spacing: 10) {
                Image(systemName: "questionmark.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.blue)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Need a Google OAuth Client ID?")
                        .font(.subheadline.weight(.semibold))
                    Text("Takes ~2 minutes to set up your free, private Google Cloud credentials.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button("Setup Guide") {
                    showOAuthSetupGuide = true
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button {
                    if let url = URL(string: "https://rallendo.github.io/gmail-push-bridge/oauth-setup.html") {
                        NSWorkspace.shared.open(url)
                    }
                } label: {
                    Image(systemName: "arrow.up.forward.square")
                }
                .buttonStyle(.borderless)
                .help("Open web guide in browser")
            }
            .padding(10)
            .background(Color.blue.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Color.blue.opacity(0.2), lineWidth: 1)
            )

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Google OAuth Desktop Client ID")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    Button {
                        showOAuthSetupGuide = true
                    } label: {
                        Label("How to get this?", systemImage: "info.circle")
                            .font(.caption)
                    }
                    .buttonStyle(.link)
                }
                HStack(spacing: 8) {
                    TextField("xxx.apps.googleusercontent.com", text: $settings.oauthClientId)
                        .textFieldStyle(.roundedBorder)

                    Button("Import client_secret.json…") {
                        importGoogleClientSecretJSON()
                    }
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 10) {
                    Text("OAuth Client Secret")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    if settings.hasOAuthClientSecret {
                        HStack(spacing: 4) {
                            Image(systemName: "checkmark.circle.fill")
                            Text("Client Secret Saved")
                        }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.green)

                        Button("Remove") {
                            coordinator.removeOAuthClientSecret()
                            oauthClientSecretInput = ""
                            saveFeedback = "OAuth Client Secret removed from Keychain."
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                        .foregroundStyle(.red)
                    }
                    if let url = URL(string: "https://console.cloud.google.com/apis/credentials") {
                        Link("Google Cloud Credentials ↗", destination: url)
                            .font(.caption)
                    }
                }
                SecureField(
                    settings.hasOAuthClientSecret
                        ? "Saved in Keychain (leave blank to reuse)"
                        : "Desktop Client Secret (from Google Cloud Console)",
                    text: $oauthClientSecretInput
                )
                .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Gmail Address")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    if settings.hasOAuthTokens {
                        HStack(spacing: 4) {
                            Image(systemName: "checkmark.circle.fill")
                            Text("OAuth Token Saved")
                        }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.green)
                    }
                }
                TextField("you@gmail.com (auto-filled on sign-in)", text: $settings.gmailAddress)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Button(action: startGoogleOAuthFlow) {
                        HStack(spacing: 6) {
                            if coordinator.isSigningInWithGoogle {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Waiting for Sign-In…")
                            } else {
                                Image(systemName: "safari")
                                Text("Sign in with Google (Browser)")
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(coordinator.isSigningInWithGoogle)

                    if settings.hasOAuthTokens {
                        Button("Connect Now") {
                            coordinator.startMonitoring()
                        }
                        Button("Sign Out") {
                            let currentSecret = oauthClientSecretInput.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !currentSecret.isEmpty {
                                try? KeychainStore.saveOAuthClientSecret(currentSecret, forClientId: settings.oauthClientId)
                            }
                            coordinator.signOutOAuth()
                            oauthClientSecretInput = ""
                            saveFeedback = "Signed out. OAuth Client ID & Secret kept for easy re-sign-in."
                        }
                    }

                    Button("Test Apple Mail Trigger") {
                        coordinator.triggerManualFetch()
                    }
                }

                if let saveFeedback {
                    Text(saveFeedback)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
        }
    }

    @ViewBuilder
    private var appPasswordSectionContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Gmail Address")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    if settings.hasAppPassword {
                        HStack(spacing: 4) {
                            Image(systemName: "checkmark.circle.fill")
                            Text("App Password Saved")
                        }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.green)
                    }
                }
                TextField("you@gmail.com", text: $settings.gmailAddress)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Google App Password")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    if let url = URL(string: "https://myaccount.google.com/apppasswords") {
                        Link("Get App Password ↗", destination: url)
                            .font(.caption)
                    }
                }
                SecureField(
                    settings.hasAppPassword
                        ? "Saved in Keychain (enter new to replace)"
                        : "16-character Google App Password",
                    text: $appPasswordInput
                )
                .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Button("Save & Connect") {
                        saveAppPasswordAndConnect()
                    }
                    .buttonStyle(.borderedProminent)

                    if settings.hasAppPassword {
                        Button("Remove App Password") {
                            coordinator.removeAppPassword()
                            appPasswordInput = ""
                            saveFeedback = "App Password removed."
                        }
                    }

                    Button("Test Apple Mail Trigger") {
                        coordinator.triggerManualFetch()
                    }
                }

                if let saveFeedback {
                    Text(saveFeedback)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var appleMailSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Apple Mail Account Name")
                        .font(.subheadline.weight(.medium))
                    HStack(spacing: 8) {
                        TextField("e.g. Google or Gmail", text: $settings.appleMailAccountName)
                            .textFieldStyle(.roundedBorder)

                        if !coordinator.detectedMailAccounts.isEmpty {
                            Menu("Pick Account") {
                                ForEach(coordinator.detectedMailAccounts, id: \.self) { name in
                                    Button(name) {
                                        settings.appleMailAccountName = name
                                    }
                                }
                            }
                            .fixedSize()
                        }

                        Button("Detect from Mail") {
                            coordinator.refreshMailAccounts()
                        }
                    }
                }

                Toggle("Fallback to checking all accounts if account name isn't found", isOn: $settings.checkAllAccountsFallback)
                Toggle("Also run 'synchronize' on account (syncs flags & folders)", isOn: $settings.runSynchronizeInAdditionToCheck)
                Toggle("Two-way read & archive sync (sync on EXPUNGE & flag changes)", isOn: $settings.syncReadAndArchiveChanges)
                Toggle("Automatically pause IMAP IDLE when Apple Mail is closed", isOn: $settings.autoDisconnectWhenMailClosed)
                    .onChange(of: settings.autoDisconnectWhenMailClosed) { newValue in
                        coordinator.handleAutoDisconnectSettingChanged(newValue)
                    }
            }
            .padding(.vertical, 4)
        } label: {
            Label("Apple Mail Target", systemImage: "envelope.fill")
                .font(.headline)
        }
    }

    private var tasksSyncSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                Toggle("Enable Google Tasks → Apple Reminders Sync", isOn: tasksSyncEnabledBinding)

                if settings.tasksSyncEnabled {
                    if settings.authMethod == .appPassword {
                        tasksWarningBanner(
                            "Google Tasks Sync requires Google OAuth 2.0. Switch Gmail Authentication above from App Password to Google OAuth 2.0."
                        )
                    } else if !settings.hasGoogleTasksScope || coordinator.tasksSyncState == .needsGoogleTasksAuth {
                        tasksGoogleAuthBanner
                    }

                    if coordinator.tasksSyncState == .apiNotEnabled {
                        tasksWarningCard {
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("Google Tasks API is not enabled in your Google Cloud project.")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                    if let url = Self.googleTasksAPILibraryURL {
                                        Link("Enable Google Tasks API ↗", destination: url)
                                            .font(.caption.weight(.medium))
                                    }
                                }
                            }
                        }
                    }

                    if coordinator.remindersAuthState != .authorized {
                        tasksRemindersPermissionBanner
                    }

                    if case .missingTargetList(let name) = coordinator.tasksSyncState {
                        tasksWarningBanner(
                            "Selected Reminders list \"\(name)\" was not found. Pick a valid Apple Reminders list or choose \"Default Reminders List\" below."
                        )
                    }

                    HStack(spacing: 8) {
                        Text("Target Reminders List:")
                            .font(.subheadline.weight(.medium))

                        Picker("Target Reminders List", selection: targetRemindersListBinding) {
                            Text("Default Reminders List").tag("")
                            ForEach(coordinator.availableRemindersLists) { list in
                                Text(remindersListLabel(for: list)).tag(list.id)
                            }
                            if !settings.targetRemindersListIdentifier.isEmpty,
                               !coordinator.availableRemindersLists.contains(where: { $0.id == settings.targetRemindersListIdentifier }) {
                                let fallbackName = settings.targetRemindersListName.isEmpty
                                    ? settings.targetRemindersListIdentifier
                                    : settings.targetRemindersListName
                                Text(coordinator.remindersAuthState == .authorized
                                     ? "\(fallbackName) (Missing)"
                                     : fallbackName)
                                    .tag(settings.targetRemindersListIdentifier)
                            }
                        }
                        .labelsHidden()
                        .disabled(coordinator.remindersAuthState != .authorized)

                        Button("Refresh") {
                            coordinator.refreshRemindersLists()
                        }
                    }

                    HStack(spacing: 8) {
                        Text("Poll Interval:")
                            .font(.subheadline.weight(.medium))

                        Picker("Poll Interval", selection: tasksSyncIntervalBinding) {
                            ForEach(AppSettings.allowedTasksSyncIntervals, id: \.self) { minutes in
                                Text("\(minutes) min").tag(minutes)
                            }
                        }
                        .labelsHidden()
                        .fixedSize()

                        if coordinator.isLowPowerModeEnabled && settings.lowPowerModeBehavior == .reduceActivity {
                            let effective = settings.effectiveTasksSyncIntervalMinutes(isLowPowerMode: true)
                            if effective != settings.tasksSyncIntervalMinutes {
                                Text("Low Power: \(effective) min")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            }
                        }

                        Spacer()
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 10) {
                            Button {
                                coordinator.syncTasksNow()
                            } label: {
                                HStack(spacing: 6) {
                                    if coordinator.tasksSyncState == .syncing {
                                        ProgressView()
                                            .controlSize(.small)
                                        Text("Syncing…")
                                    } else {
                                        Text("Sync Tasks Now")
                                    }
                                }
                            }
                            .disabled(!canSyncTasksNow)

                            Button("Reset Sync State…") {
                                confirmResetTasksSyncState()
                            }
                        }

                        Text(coordinator.lastTasksSyncSummary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.vertical, 4)
        } label: {
            Label("Google Tasks → Apple Reminders", systemImage: "checklist")
                .font(.headline)
        }
    }

    @ViewBuilder
    private var tasksGoogleAuthBanner: some View {
        tasksWarningCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(
                        coordinator.tasksSyncState == .needsGoogleTasksAuth && settings.hasGoogleTasksScope
                            ? "Google Tasks authorization expired or lacks permission. Re-authorize to continue syncing."
                            : "Authorize Google Tasks access so Gmail Push Bridge can sync tasks from your Google account."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 10) {
                    Button(action: startGoogleTasksAuthFlow) {
                        HStack(spacing: 6) {
                            if coordinator.isSigningInWithGoogle {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Waiting for Sign-In…")
                            } else {
                                Text("Authorize Google Tasks")
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(coordinator.isSigningInWithGoogle)

                    if let url = Self.googleTasksAPILibraryURL {
                        Link("Enable Google Tasks API ↗", destination: url)
                            .font(.caption)
                    }
                }

                if let tasksAuthError {
                    Text(tasksAuthError)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    @ViewBuilder
    private var tasksRemindersPermissionBanner: some View {
        tasksWarningCard {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)

                Text(remindersPermissionMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer()

                switch coordinator.remindersAuthState {
                case .denied:
                    Button("Open System Settings…") {
                        if let url = Self.remindersPrivacySettingsURL {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .controlSize(.small)
                case .notDetermined:
                    Button(isRequestingRemindersAccess ? "Requesting…" : "Grant Reminders Access") {
                        requestRemindersAccess()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(isRequestingRemindersAccess)
                case .restricted, .authorized:
                    EmptyView()
                }
            }
        }
    }

    private func tasksWarningBanner(_ message: String) -> some View {
        tasksWarningCard {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func tasksWarningCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.orange.opacity(0.1))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Color.orange.opacity(0.25), lineWidth: 1)
            )
    }

    private var remindersPermissionMessage: String {
        switch coordinator.remindersAuthState {
        case .notDetermined:
            return "Apple Reminders access is required to create and sync reminders."
        case .denied:
            return "Apple Reminders access is denied. Enable Gmail Push Bridge in System Settings → Privacy & Security → Reminders, then click Refresh."
        case .restricted:
            return "Apple Reminders access is restricted by system policy."
        case .authorized:
            return ""
        }
    }

    private var tasksSyncEnabledBinding: Binding<Bool> {
        Binding(
            get: { settings.tasksSyncEnabled },
            set: { newValue in
                guard settings.tasksSyncEnabled != newValue else { return }
                if !newValue {
                    tasksAuthError = nil
                }
                settings.tasksSyncEnabled = newValue
                coordinator.handleTasksSyncSettingsChanged()
            }
        )
    }

    private var targetRemindersListBinding: Binding<String> {
        Binding(
            get: { settings.targetRemindersListIdentifier },
            set: { newIdentifier in
                let resolvedName: String
                if newIdentifier.isEmpty {
                    resolvedName = ""
                } else if let matched = coordinator.availableRemindersLists.first(where: { $0.id == newIdentifier }) {
                    resolvedName = matched.title
                } else {
                    resolvedName = settings.targetRemindersListName
                }
                guard settings.targetRemindersListIdentifier != newIdentifier
                    || settings.targetRemindersListName != resolvedName else {
                    return
                }
                settings.targetRemindersListIdentifier = newIdentifier
                settings.targetRemindersListName = resolvedName
                coordinator.handleTasksSyncSettingsChanged()
            }
        )
    }

    private var tasksSyncIntervalBinding: Binding<Int> {
        Binding(
            get: { settings.tasksSyncIntervalMinutes },
            set: { newValue in
                guard settings.tasksSyncIntervalMinutes != newValue else { return }
                settings.tasksSyncIntervalMinutes = newValue
                coordinator.handleTasksSyncSettingsChanged()
            }
        )
    }

    private var canSyncTasksNow: Bool {
        settings.tasksSyncEnabled
            && settings.authMethod == .oauth2
            && settings.hasOAuthTokens
            && settings.hasGoogleTasksScope
            && coordinator.remindersAuthState == .authorized
            && coordinator.tasksSyncState != .needsGoogleTasksAuth
            && coordinator.tasksSyncState != .syncing
            && !coordinator.isSigningInWithGoogle
    }

    private func remindersListLabel(for list: AppleRemindersListInfo) -> String {
        let trimmedSource = list.sourceTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedSource.isEmpty {
            return list.title
        }
        return "\(list.title) (\(trimmedSource))"
    }

    private var pushFilterSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                Toggle(
                    "Filter incoming pushes by Gmail Category (ignore unselected tabs)",
                    isOn: filterToggleBinding(\.filterByGmailCategories)
                )

                if settings.filterByGmailCategories {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Push to Apple Mail when a new message is categorized by Gmail as:")
                            .font(.subheadline.weight(.medium))

                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 110), alignment: .leading)],
                            alignment: .leading,
                            spacing: 6
                        ) {
                            Toggle("Primary", isOn: filterToggleBinding(\.pushCategoryPrimary))
                            Toggle("Updates", isOn: filterToggleBinding(\.pushCategoryUpdates))
                            Toggle("Social", isOn: filterToggleBinding(\.pushCategorySocial))
                            Toggle("Promotions", isOn: filterToggleBinding(\.pushCategoryPromotions))
                            Toggle("Forums", isOn: filterToggleBinding(\.pushCategoryForums))
                        }

                        Toggle(
                            "Only messages marked Important by Gmail (is:important)",
                            isOn: filterToggleBinding(\.pushImportantOnly)
                        )

                        VStack(alignment: .leading, spacing: 3) {
                            if let query = settings.compiledGmailFilterQuery() {
                                Text("Active X-GM-RAW query: \(query)")
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            Text("Gmail evaluates categories server-side using IMAP X-GM-RAW without downloading message content.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.top, 2)
                    }
                    .padding(.leading, 18)
                }
            }
            .padding(.vertical, 4)
        } label: {
            Label("Gmail Category Push Filter", systemImage: "line.3.horizontal.decrease.circle.fill")
                .font(.headline)
        }
    }

    private func filterToggleBinding(_ keyPath: ReferenceWritableKeyPath<AppSettings, Bool>) -> Binding<Bool> {
        Binding(
            get: { settings[keyPath: keyPath] },
            set: { newValue in
                guard settings[keyPath: keyPath] != newValue else { return }
                settings[keyPath: keyPath] = newValue
                coordinator.handlePushFilterSettingsChanged()
            }
        )
    }

    private var timingSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 24) {
                    Stepper(
                        "Debounce: \(String(format: "%.1fs", settings.debounceSeconds))",
                        value: $settings.debounceSeconds,
                        in: 0.5...10.0,
                        step: 0.5
                    )

                    Stepper(
                        "IDLE Refresh: \(settings.idleRenewalMinutes) min",
                        value: $settings.idleRenewalMinutes,
                        in: 5...25,
                        step: 1
                    )
                    .onChange(of: settings.idleRenewalMinutes) { _ in
                        coordinator.handleIdleRenewalMinutesChanged()
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Low Power Mode:")
                            .font(.subheadline.weight(.medium))

                        Picker("Low Power Mode", selection: $settings.lowPowerModeBehavior) {
                            ForEach(LowPowerModeBehavior.allCases) { behavior in
                                Text(behavior.title).tag(behavior)
                            }
                        }
                        .labelsHidden()
                        .onChange(of: settings.lowPowerModeBehavior) { newValue in
                            coordinator.handleLowPowerModeBehaviorChanged(newValue)
                        }

                        if coordinator.isLowPowerModeEnabled {
                            Label("Low Power Mode Active", systemImage: "battery.25")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.orange)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.orange.opacity(0.12))
                                .clipShape(Capsule())
                        }
                    }
                }

                Toggle("Start automatically at login (LaunchAgent)", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { newValue in
                        guard newValue != LaunchAgentManager.isEnabled else { return }
                        do {
                            try LaunchAgentManager.setEnabled(newValue)
                            coordinator.appendLog(newValue ? "Enabled LaunchAgent at login." : "Disabled LaunchAgent at login.")
                        } catch {
                            launchAtLogin = LaunchAgentManager.isEnabled
                            coordinator.appendLog("Failed to update LaunchAgent: \(error.localizedDescription)")
                            let alert = NSAlert()
                            alert.messageText = "Cannot Enable Start at Login"
                            alert.informativeText = error.localizedDescription
                            alert.alertStyle = .warning
                            alert.addButton(withTitle: "OK")
                            alert.runModal()
                        }
                    }
            }
            .padding(.vertical, 4)
        } label: {
            Label("Timing, Battery & Startup", systemImage: "clock.fill")
                .font(.headline)
        }
    }

    private var updatesSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Gmail Push Bridge v\(updateManager.currentVersion) (Build \(updateManager.currentBuild))")
                            .font(.subheadline.weight(.semibold))

                        if let lastChecked = updateManager.lastCheckedDate {
                            Text("Last checked: \(Self.timeFormatter.string(from: lastChecked))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("Not checked yet")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Spacer()

                    if updateManager.state.isChecking {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Checking…")
                                .font(.caption)
                        }
                    } else {
                        Button("Check for Updates Now") {
                            updateManager.checkForUpdates(isUserInitiated: true)
                        }
                        .disabled(updateManager.state.isDownloading)
                    }
                }

                Toggle("Automatically check for updates daily", isOn: $settings.automaticallyCheckForUpdates)

                if let update = updateManager.availableUpdate {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .firstTextBaseline) {
                            Label("Update Available: \(update.tagName)", systemImage: "sparkles")
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(.blue)

                            Spacer()

                            if update.assetSize > 0 {
                                Text(ByteCountFormatter.string(fromByteCount: Int64(update.assetSize), countStyle: .file))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        if !update.notes.isEmpty {
                            ScrollView(.vertical) {
                                Text(update.notes)
                                    .font(.caption)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .textSelection(.enabled)
                            }
                            .frame(maxHeight: 90)
                            .padding(8)
                            .background(Color(nsColor: .textBackgroundColor))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(Color.secondary.opacity(0.15), lineWidth: 1)
                            )
                        }

                        if case .downloading(let progress) = updateManager.state {
                            VStack(alignment: .leading, spacing: 4) {
                                ProgressView(value: progress, total: 1.0)
                                HStack {
                                    Text(updateManager.statusMessage ?? "Downloading…")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Button("Cancel") {
                                        updateManager.cancelDownload()
                                    }
                                    .buttonStyle(.plain)
                                    .font(.caption2)
                                    .foregroundStyle(.red)
                                }
                            }
                        } else if case .installing = updateManager.state {
                            HStack(spacing: 8) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Installing update and relaunching…")
                                    .font(.caption)
                            }
                        } else if updateManager.supportsVerifiedAutoInstall,
                                  update.downloadURL != nil,
                                  update.expectedSHA256 != nil {
                            HStack(spacing: 10) {
                                Button("Download & Install Update") {
                                    updateManager.downloadAndInstallUpdate(update)
                                }
                                .buttonStyle(.borderedProminent)

                                Button("View on GitHub ↗") {
                                    if UpdateManager.isValidReleasePageURL(update.htmlURL) {
                                        NSWorkspace.shared.open(update.htmlURL)
                                    }
                                }
                            }
                        } else {
                            VStack(alignment: .leading, spacing: 6) {
                                Button("Download on GitHub ↗") {
                                    if UpdateManager.isValidReleasePageURL(update.htmlURL) {
                                        NSWorkspace.shared.open(update.htmlURL)
                                    }
                                }
                                .buttonStyle(.borderedProminent)

                                Text("Manual download (automatic installation activates on Developer ID-signed releases).")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(10)
                    .background(Color.blue.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(Color.blue.opacity(0.25), lineWidth: 1)
                    )
                } else if case .failed(let err) = updateManager.state {
                    HStack {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.vertical, 4)
        } label: {
            Label("Software Updates", systemImage: "arrow.triangle.2.circlepath.circle.fill")
                .font(.headline)
        }
    }

    private var activityLogSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 12) {
                    Spacer()
                    Text("Filtered Out: \(coordinator.totalPushesFilteredOut)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("Total Pushes: \(coordinator.totalPushesTriggered)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(coordinator.activityLog) { entry in
                            HStack(alignment: .top, spacing: 8) {
                                Text(Self.timeFormatter.string(from: entry.timestamp))
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                Text(entry.message)
                                    .font(.system(.caption, design: .monospaced))
                                    .textSelection(.enabled)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                }
                .frame(height: 120)
                .background(Color(nsColor: .textBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
                )
            }
            .padding(.vertical, 4)
        } label: {
            Label("Live Activity Log", systemImage: "terminal.fill")
                .font(.headline)
        }
    }

    private var sponsorSection: some View {
        HStack(spacing: 12) {
            Image(systemName: "heart.fill")
                .foregroundStyle(.pink)
                .font(.subheadline)

            VStack(alignment: .leading, spacing: 2) {
                Text("Enjoying Gmail Push Bridge?")
                    .font(.caption.weight(.medium))
                Text("Support ongoing development or buy the developer a coffee.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button {
                if let url = URL(string: "https://github.com/sponsors/rallendo") {
                    NSWorkspace.shared.open(url)
                }
            } label: {
                HStack(spacing: 4) {
                    Text("☕️ Sponsor on GitHub")
                    Image(systemName: "arrow.up.forward.app")
                        .font(.caption2)
                }
            }
            .buttonStyle(.link)
            .font(.caption.weight(.semibold))
        }
        .padding(10)
        .background(Color.secondary.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private var statusColor: Color {
        if coordinator.isPaused { return .orange }
        if coordinator.isPausedForLowPowerMode { return .yellow }
        if coordinator.isWaitingForMail { return .blue.opacity(0.75) }
        switch coordinator.connectionState {
        case .idling:
            return .green
        case .connecting, .authenticating, .selectingMailbox, .reconnecting:
            return .yellow
        case .authFailed, .error:
            return .red
        case .disconnected:
            return .gray
        }
    }

    private func startGoogleOAuthFlow() {
        saveFeedback = nil
        tasksAuthError = nil
        Task {
            do {
                try await coordinator.signInWithGoogle(clientSecret: oauthClientSecretInput)
                oauthClientSecretInput = ""
                settings.objectWillChange.send()
                saveFeedback = "Signed in as \(settings.gmailAddress) ✓"
            } catch {
                saveFeedback = error.localizedDescription
                coordinator.appendLog("Google OAuth sign-in error: \(error.localizedDescription)")
            }
        }
    }

    private func startGoogleTasksAuthFlow() {
        saveFeedback = nil
        tasksAuthError = nil
        Task {
            do {
                try await coordinator.authorizeGoogleTasks(clientSecret: oauthClientSecretInput)
                oauthClientSecretInput = ""
                settings.objectWillChange.send()
                if settings.hasGoogleTasksScope {
                    saveFeedback = "Authorized Google Tasks for \(settings.gmailAddress) ✓"
                } else {
                    let message = "Google sign-in completed, but Google Tasks permission scope was not granted."
                    tasksAuthError = message
                    saveFeedback = message
                }
            } catch {
                tasksAuthError = error.localizedDescription
                saveFeedback = error.localizedDescription
                coordinator.appendLog("Google Tasks authorization error: \(error.localizedDescription)")
            }
        }
    }

    private func requestRemindersAccess() {
        guard !isRequestingRemindersAccess else { return }
        isRequestingRemindersAccess = true
        Task {
            await coordinator.requestRemindersAccess()
            isRequestingRemindersAccess = false
        }
    }

    private func confirmResetTasksSyncState() {
        let alert = NSAlert()
        alert.messageText = "Reset Google Tasks Sync State?"
        alert.informativeText = "This clears local sync mappings and tombstones for the current Gmail account without deleting any Google Tasks or Apple Reminders. The next sync will re-import open Google Tasks."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Reset Sync State")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            coordinator.resetTasksSyncState()
        }
    }

    private func importGoogleClientSecretJSON() {
        let panel = NSOpenPanel()
        panel.title = "Select Google OAuth Desktop client_secret.json"
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false

        guard panel.runModal() == .OK, let url = panel.url else { return }

        struct GoogleCredentialsFile: Decodable {
            struct ClientInfo: Decodable {
                let client_id: String
                let client_secret: String?
            }
            let installed: ClientInfo?
            let web: ClientInfo?
        }

        do {
            let data = try Data(contentsOf: url)
            let parsed = try JSONDecoder().decode(GoogleCredentialsFile.self, from: data)
            if let info = parsed.installed ?? parsed.web {
                settings.oauthClientId = info.client_id
                if let secret = info.client_secret?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !secret.isEmpty {
                    do {
                        try KeychainStore.saveOAuthClientSecret(secret, forClientId: info.client_id)
                        oauthClientSecretInput = ""
                        settings.objectWillChange.send()
                        saveFeedback = "Imported OAuth Client ID & Secret ✓"
                    } catch {
                        oauthClientSecretInput = secret
                        saveFeedback = "Imported Client ID & Secret (Keychain save warning: \(error.localizedDescription))"
                        coordinator.appendLog("Warning saving OAuth Client Secret to Keychain: \(error.localizedDescription)")
                    }
                } else {
                    oauthClientSecretInput = ""
                    settings.objectWillChange.send()
                    saveFeedback = "Imported OAuth Client ID ✓"
                }
                coordinator.appendLog("Imported Google OAuth Client ID from \(url.lastPathComponent).")
            } else {
                saveFeedback = "Invalid client_secret.json format."
            }
        } catch {
            saveFeedback = "Failed to parse JSON: \(error.localizedDescription)"
        }
    }

    private func saveAppPasswordAndConnect() {
        let email = settings.gmailAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !email.isEmpty else {
            saveFeedback = "Enter your Gmail address first."
            return
        }
        let cleanedPassword = appPasswordInput
            .replacingOccurrences(of: " ", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanedPassword.isEmpty {
            if settings.hasAppPassword {
                saveFeedback = "Using saved App Password ✓"
                coordinator.startMonitoring()
                return
            }
            saveFeedback = "Enter your 16-character App Password."
            return
        }

        do {
            try KeychainStore.saveAppPassword(cleanedPassword, for: email)
            appPasswordInput = ""
            settings.objectWillChange.send()
            saveFeedback = "Saved to Keychain ✓"
            coordinator.startMonitoring()
        } catch {
            saveFeedback = error.localizedDescription
            coordinator.appendLog("Keychain save failed: \(error.localizedDescription)")
        }
    }
}

struct OAuthSetupGuideSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Google OAuth Setup Guide")
                        .font(.headline)
                    Text("Create your free private Desktop Client ID in under 2 minutes")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") {
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding()
            .background(Color.secondary.opacity(0.08))

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    guideStep(
                        number: "1",
                        title: "Create a Google Cloud Project",
                        description: "Name it 'Gmail Push Bridge' (leave Organization as 'No organization').",
                        url: "https://console.cloud.google.com/projectcreate",
                        buttonTitle: "Open New Project Page ↗"
                    )

                    guideStep(
                        number: "2",
                        title: "Enable the Gmail API",
                        description: "Select your project in the top bar, then click Enable.",
                        url: "https://console.cloud.google.com/apis/library/gmail.googleapis.com",
                        buttonTitle: "Open Gmail API Library ↗",
                        optionalNote: "Optional (for Google Tasks → Apple Reminders sync): Also enable the Google Tasks API in the same project.",
                        optionalUrl: "https://console.cloud.google.com/apis/library/tasks.googleapis.com",
                        optionalButtonTitle: "Open Google Tasks API Library ↗"
                    )

                    guideStep(
                        number: "3",
                        title: "Configure OAuth Consent Screen",
                        description: "Choose 'External' → fill in your email → under 'Test users' add your Gmail address → leave status as 'Testing'.",
                        url: "https://console.cloud.google.com/apis/credentials/consent",
                        buttonTitle: "Open Consent Screen ↗"
                    )

                    guideStep(
                        number: "4",
                        title: "Create Desktop OAuth Credentials",
                        description: "Click '+ Create Credentials' → 'OAuth client ID' → choose 'Desktop app' → click 'Create' → Download JSON.",
                        url: "https://console.cloud.google.com/apis/credentials",
                        buttonTitle: "Open Credentials Dashboard ↗"
                    )

                    guideStep(
                        number: "5",
                        title: "Import into Gmail Push Bridge",
                        description: "Click 'Import client_secret.json…' in Settings, then click 'Sign in with Google'. Click 'Advanced → Go to Gmail Push Bridge (unsafe)' to approve your private app.",
                        url: nil,
                        buttonTitle: nil
                    )
                }
                .padding()
            }

            Divider()

            HStack {
                Button("Open Web Guide in Browser ↗") {
                    if let url = URL(string: "https://rallendo.github.io/gmail-push-bridge/oauth-setup.html") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .buttonStyle(.link)
                .font(.caption)

                Spacer()

                Button("Close") {
                    dismiss()
                }
            }
            .padding(12)
            .background(Color.secondary.opacity(0.05))
        }
        .frame(width: 530, height: 570)
    }

    private func guideStep(
        number: String,
        title: String,
        description: String,
        url: String?,
        buttonTitle: String?,
        optionalNote: String? = nil,
        optionalUrl: String? = nil,
        optionalButtonTitle: String? = nil
    ) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(number)
                .font(.system(.subheadline, design: .rounded).weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 24, height: 24)
                .background(Color.blue)
                .clipShape(Circle())

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Text(description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let urlString = url, let buttonTitle = buttonTitle, let targetUrl = URL(string: urlString) {
                    Button(buttonTitle) {
                        NSWorkspace.shared.open(targetUrl)
                    }
                    .buttonStyle(.link)
                    .font(.caption.weight(.medium))
                    .padding(.top, 2)
                }

                if let optionalNote {
                    Text(optionalNote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 4)
                }

                if let optionalUrl,
                   let optionalButtonTitle,
                   let optionalTargetUrl = URL(string: optionalUrl) {
                    Button(optionalButtonTitle) {
                        NSWorkspace.shared.open(optionalTargetUrl)
                    }
                    .buttonStyle(.link)
                    .font(.caption.weight(.medium))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color.secondary.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}
