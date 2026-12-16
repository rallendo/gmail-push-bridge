# Google Tasks → Apple Reminders Sync Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add opt-in background sync inside Gmail Push Bridge that pulls open tasks from all Google Task lists into one chosen Apple Reminders list and syncs completion/uncompletion back to Google Tasks.

**Architecture:** Extend `GoogleOAuthManager` and `KeychainStore` for opt-in `https://www.googleapis.com/auth/tasks` scope tracking, then add four focused, protocol-tested Swift modules—`GoogleTasksClient` (REST v1 over `URLSession`), `TasksSyncStore` (atomic `0600` per-account JSON state), `AppleRemindersBridge` (native `EventKit` + `EKEventStoreChanged` echo suppression), and `TasksSyncEngine` (serialized reconciliation)—wired into `BridgeCoordinator`, `SettingsView`, `GmailPushBridgeApp`, and `scripts/build-app.sh`.

**Tech Stack:** Swift 5.10, macOS 13.0+, SwiftUI, AppKit, Foundation (`URLSession`), EventKit, Security/Keychain, XCTest (zero third-party dependencies).

**Spec:** [docs/superpowers/specs/2026-12-16-google-tasks-apple-reminders-sync-design.md](../specs/2026-12-16-google-tasks-apple-reminders-sync-design.md)

## Global Constraints

- Minimum platform macOS 13.0 (`Package.swift`), Swift 5.10, zero third-party packages.
- All unit tests and release build must pass via `./scripts/run-tests.sh` (`swift test` + `swift build -c release`).
- App bundle build via `./scripts/build-app.sh` must include both `NSRemindersUsageDescription` and `NSRemindersFullAccessUsageDescription` in `Info.plist`.
- Mail-only users must not be forced to re-authenticate, enable the Google Tasks API, or grant macOS Reminders permissions.
- Tasks Sync must continue operating when `autoDisconnectWhenMailClosed` is enabled and Apple Mail is closed.
- Google Tasks API v1 scope is `https://www.googleapis.com/auth/tasks`; base URL is `https://tasks.googleapis.com/tasks/v1`.
- Sync state lives at `~/Library/Application Support/GmailPushBridge/tasks-sync-state.json` with `0600` permissions, scoped per normalized Gmail address.

## Review Focus

- **Legacy Keychain upgrade compatibility:** Existing Keychain `OAuthTokenSet` and `VaultManifest` JSON payloads lack `grantedScopes` / `oauthTasksScopeHashes`; decoding must succeed with `hasTasksScope == false` without data loss or Keychain prompts (pinned in Task 1).
- **UTC midnight due-date timezone shift & local time preservation:** Google `due` strings (`"2026-12-20T00:00:00.000Z"`) must map to local `2026-12-20` all-day `DateComponents` even west of UTC, and subsequent Google title/notes edits with unchanged `due` must keep user-added Apple due times/alarms (pinned in Tasks 2, 4, 5).
- **Explicit JSON `"completed": null` on reopen:** Reopening a completed task via `PATCH` must serialize `"completed":null` alongside `"status":"needsAction"` instead of omitting `completed` (pinned in Tasks 2, 5).
- **Google 403 classification & partial-list failure isolation:** `SERVICE_DISABLED` / `accessNotConfigured` maps to `.apiNotEnabled`, insufficient scope maps to `.insufficientScope` without disrupting Gmail IMAP IDLE, and an error fetching one Google task list must not delete tracked reminders from that list (pinned in Tasks 2, 5).
- **Deleted custom list vs. individual reminder deletion & concurrent/echo safety:** A missing custom target list pauses the entire pass without tombstoning; once a new target list is chosen, open tasks from the deleted list re-create while individually deleted reminders in an existing list remain tombstoned; overlapping triggers serialize/coalesce and our own EventKit writes suppress `EKEventStoreChanged` echo loops (pinned in Tasks 4, 5, 6).

---

## File Structure

- **Modify:** `Sources/GmailPushBridge/GoogleOAuthManager.swift` — optional `grantedScopes`, `hasTasksScope`, `includeTasksScope` opt-in OAuth URL builder, `TokenResponse.scope` parsing.
- **Modify:** `Sources/GmailPushBridge/KeychainStore.swift` — backward-compatible `VaultManifest.oauthTasksScopeHashes` + prompt-free `KeychainStore.hasOAuthTasksScope(for:)`.
- **Modify:** `Sources/GmailPushBridge/AppSettings.swift` — Tasks Sync settings (`tasksSyncEnabled`, `tasksSyncIntervalMinutes`, `targetRemindersListIdentifier`, `targetRemindersListName`, Low Power interval helper, `hasGoogleTasksScope`).
- **Create:** `Sources/GmailPushBridge/GoogleTasksClient.swift` — Google Tasks REST API v1 DTOs, error classification, `GoogleTasksAPI` protocol, `URLSession` client with pagination & explicit `completed: null` encoding.
- **Create:** `Sources/GmailPushBridge/TasksSyncStore.swift` — `TasksSyncRecord`, `AccountTasksSyncState`, atomic `0600` JSON store scoped per Gmail address.
- **Create:** `Sources/GmailPushBridge/AppleRemindersBridge.swift` — EventKit protocol & implementation (macOS 13/14+ permissions, list enumeration, CRUD, UTC YMD→`DateComponents`, `.EKEventStoreChanged` with write-echo suppression).
- **Create:** `Sources/GmailPushBridge/TasksSyncEngine.swift` — serialized/coalesced sync reconciliation actor implementing all spec rules.
- **Modify:** `Sources/GmailPushBridge/BridgeCoordinator.swift` — poll timer, EventKit debounced trigger, wake/network/Low Power/Pause lifecycle, UI-facing state & actions.
- **Modify:** `Sources/GmailPushBridge/SettingsView.swift` & `Sources/GmailPushBridge/GmailPushBridgeApp.swift` — Settings Tasks Sync `GroupBox`, OAuth setup guide update, menu bar status + **Sync Tasks Now**.
- **Modify:** `scripts/build-app.sh` & `OAUTH_SETUP.md` — `Info.plist` Reminders usage descriptions + optional Google Tasks API setup docs.
- **Create/Modify Tests:** `GoogleOAuthTests.swift`, `KeychainStoreTests.swift`, `AppSettingsTests.swift`, `GoogleTasksClientTests.swift`, `TasksSyncStoreTests.swift`, `AppleRemindersBridgeTests.swift`, `TasksSyncEngineTests.swift`, `SystemAndBridgeTests.swift`.

---

### Task 1: OAuth Tasks Scope, Keychain Manifest & AppSettings

**Files:**
- Modify: `Sources/GmailPushBridge/GoogleOAuthManager.swift:7-205`
- Modify: `Sources/GmailPushBridge/KeychainStore.swift:29-105, 420-490, 950-1150`
- Modify: `Sources/GmailPushBridge/AppSettings.swift:38-384`
- Test: `Tests/GmailPushBridgeTests/GoogleOAuthTests.swift`
- Test: `Tests/GmailPushBridgeTests/KeychainStoreTests.swift`
- Test: `Tests/GmailPushBridgeTests/AppSettingsTests.swift`

**Interfaces:**
- Consumes: Existing `OAuthTokenSet`, `GoogleOAuthManager`, `KeychainStore`, `AppSettings`.
- Produces:
  - `GoogleOAuthManager.mailScopes = ["https://mail.google.com/", "email"]`
  - `GoogleOAuthManager.tasksScope = "https://www.googleapis.com/auth/tasks"`
  - `OAuthTokenSet.grantedScopes: [String]?` and `var hasTasksScope: Bool`
  - `GoogleOAuthManager.parseScopeString(_ scope: String?) -> [String]?`
  - `GoogleOAuthManager.buildAuthorizationURL(clientId: String, redirectURI: String, codeChallenge: String, state: String, loginHintEmail: String?, includeTasksScope: Bool) -> URL?`
  - `GoogleOAuthManager.signInWithBrowser(clientId: String, clientSecret: String?, loginHintEmail: String?, includeTasksScope: Bool = false) async throws -> OAuthSignInResult`
  - `KeychainStore.hasOAuthTasksScope(for account: String) -> Bool`
  - `AppSettings`: `tasksSyncEnabled: Bool` (default `false`), `tasksSyncIntervalMinutes: Int` (default `5`), `targetRemindersListIdentifier: String` (default `""`), `targetRemindersListName: String` (default `""`), `allowedTasksSyncIntervals = [1, 2, 5, 10, 15, 30, 60]`, `defaultTasksSyncIntervalMinutes = 5`, `lowPowerTasksSyncIntervalMinutes = 15`, `effectiveTasksSyncIntervalMinutes(isLowPowerMode: Bool) -> Int`, `hasGoogleTasksScope: Bool`.

- [ ] **Step 1: Write failing tests for OAuth scopes, legacy decoding, Keychain manifest, and AppSettings**

In `Tests/GmailPushBridgeTests/GoogleOAuthTests.swift`, add:
- `testLegacyOAuthTokenSetDecodesWithoutGrantedScopes`: decode JSON without `"grantedScopes"` → `decoded.grantedScopes == nil`, `decoded.hasTasksScope == false`; decode with `grantedScopes: ["https://mail.google.com/", "https://www.googleapis.com/auth/tasks"]` → `decoded.hasTasksScope == true`.
- `testBuildAuthorizationURLScopeSelection`: `includeTasksScope: false` sets `scope` to `"https://mail.google.com/ email"` and omits `include_granted_scopes`; `includeTasksScope: true` includes `"https://www.googleapis.com/auth/tasks"` and `include_granted_scopes=true`.
- `testParseScopeString`: splits whitespace-separated scopes, trims empties, returns `nil` for blank/`nil`.

In `Tests/GmailPushBridgeTests/KeychainStoreTests.swift`, add:
- `testHasOAuthTasksScopePromptFreeAndLegacyManifestCompatibility`: saving tokens without `grantedScopes` → `KeychainStore.hasOAuthTasksScope(for:)` is `false`; saving tokens with `tasksScope` → `true` without reading Keychain data (verified via mock backend read-data count after cache clear); decoding a legacy `VaultManifest` JSON without `oauthTasksScopeHashes` succeeds with `matchesOAuthTasksScope(...) == false`.

In `Tests/GmailPushBridgeTests/AppSettingsTests.swift`, add:
- `testTasksSyncDefaultsPersistenceAndLowPowerInterval`: defaults (`tasksSyncEnabled == false`, `tasksSyncIntervalMinutes == 5`, `targetRemindersListIdentifier == ""`, `targetRemindersListName == ""`); persistence across reload; invalid `tasksSyncIntervalMinutes` (e.g., `0`, `-5`, `999`) sanitizes to `5`; `effectiveTasksSyncIntervalMinutes(isLowPowerMode: true)` returns `15` for `.reduceActivity` when configured is `5`, `30` when configured is `30`, and `5` for `.keepNormal`.

- [ ] **Step 2: Run targeted tests to verify they fail**

Run: `swift test --disable-sandbox --filter "GoogleOAuthTests|KeychainStoreTests|AppSettingsTests"`
Expected: FAIL to compile due to missing symbols (`grantedScopes`, `buildAuthorizationURL`, `hasOAuthTasksScope`, `tasksSyncEnabled`).

- [ ] **Step 3: Implement Task 1 changes**

- `GoogleOAuthManager.swift`:
  - Add `var grantedScopes: [String]? = nil` to `OAuthTokenSet` (keeping default parameter so existing initializers compile) and `var hasTasksScope: Bool { grantedScopes?.contains(GoogleOAuthManager.tasksScope) == true }`.
  - Add `let scope: String?` to `TokenResponse`. Preserve existing `grantedScopes` during `refreshAccessToken` if Google omits `scope` in a refresh response, or merge/update when returned.
  - Extract `buildAuthorizationURL(...)` and add `includeTasksScope: Bool = false` to `signInWithBrowser(...)`; fallback `grantedScopes` to requested scopes if `TokenResponse.scope` is absent.
- `KeychainStore.swift`:
  - Add `var oauthTasksScopeHashes: Set<String>? = nil` to `VaultManifest` and `matchesOAuthTasksScope(normalizedEmail:) -> Bool`; populate in `VaultManifest.from(vault:salt:)` when `token.hasTasksScope`.
  - Expose `KeychainStore.hasOAuthTasksScope(for account: String) -> Bool` using prompt-free `inspectVaultState()` (mirroring `hasOAuthTokens`).
- `AppSettings.swift`:
  - Add `tasksSyncEnabled`, `tasksSyncIntervalMinutes`, `targetRemindersListIdentifier`, `targetRemindersListName`, `effectiveTasksSyncIntervalMinutes(isLowPowerMode:)`, and `hasGoogleTasksScope`. Sanitize persisted `tasksSyncIntervalMinutes` to `allowedTasksSyncIntervals` (fallback `defaultTasksSyncIntervalMinutes = 5`).

- [ ] **Step 4: Run tests to verify they pass**

Run: `swift test --disable-sandbox --filter "GoogleOAuthTests|KeychainStoreTests|AppSettingsTests"`
Expected: PASS (0 failures).

- [ ] **Step 5: Commit**

```zsh
git add Sources/GmailPushBridge/GoogleOAuthManager.swift Sources/GmailPushBridge/KeychainStore.swift Sources/GmailPushBridge/AppSettings.swift Tests/GmailPushBridgeTests/GoogleOAuthTests.swift Tests/GmailPushBridgeTests/KeychainStoreTests.swift Tests/GmailPushBridgeTests/AppSettingsTests.swift
git commit -m "feat: add opt-in Google Tasks OAuth scope, Keychain manifest check, and settings"
```

---

### Task 2: Google Tasks REST Client

**Files:**
- Create: `Sources/GmailPushBridge/GoogleTasksClient.swift`
- Test: `Tests/GmailPushBridgeTests/GoogleTasksClientTests.swift`

**Interfaces:**
- Consumes: `GoogleOAuthManager` access token closure `() async throws -> String`.
- Produces:
  - `struct GoogleTaskList: Codable, Equatable, Sendable { let id: String; let title: String; let updated: String? }`
  - `struct GoogleTask: Codable, Equatable, Sendable { let id: String; let title: String; let notes: String?; let status: String; let due: String?; let completed: String?; let updated: String?; let parent: String?; let deleted: Bool?; let hidden: Bool? }`
  - `enum GoogleTasksError: LocalizedError, Equatable, Sendable { case unauthorized(String); case insufficientScope(String); case apiNotEnabled(String); case rateLimited(String); case httpError(Int, String); case invalidURL; case decodingFailed(String); case networkError(String) }`
  - `protocol GoogleTasksAPI: Sendable { func fetchTaskLists() async throws -> [GoogleTaskList]; func fetchTasks(inList listId: String) async throws -> [GoogleTask]; func patchTaskCompletion(listId: String, taskId: String, isCompleted: Bool, completedAt: Date?) async throws -> GoogleTask }`
  - `final class GoogleTasksClient: GoogleTasksAPI, @unchecked Sendable` (injectable `URLSession` + `accessTokenProvider: @Sendable () async throws -> String`)
  - Static helpers:
    - `GoogleTasksClient.parseDueDateYMD(_ rfc3339: String?) -> String?` (extracts UTC `"YYYY-MM-DD"` without local timezone shift)
    - `GoogleTasksClient.encodeCompletionPatchBody(isCompleted: Bool, completedAt: Date?) throws -> Data`
    - `GoogleTasksClient.tasksListURL(pageToken: String?) -> URL?`
    - `GoogleTasksClient.tasksURL(listId: String, pageToken: String?) -> URL?` (always includes `showCompleted=true`, `showHidden=true`, `showDeleted=true`, `maxResults=100`, path-encodes `listId`)
    - `GoogleTasksClient.taskItemURL(listId: String, taskId: String) -> URL?`
    - `GoogleTasksClient.classifyHTTPError(statusCode: Int, data: Data) -> GoogleTasksError`

- [ ] **Step 1: Write failing tests in `Tests/GmailPushBridgeTests/GoogleTasksClientTests.swift`**

Write tests covering:
- `testURLBuildersIncludeRequiredQueryParamsAndEncodePathSegments`: verifies `showCompleted=true`, `showHidden=true`, `showDeleted=true`, `maxResults=100`, `pageToken`, and `/` or spaces in `listId`/`taskId` are percent-encoded.
- `testParseDueDateYMDExtractsUTCDateWithoutLocalShift`: `"2026-12-20T00:00:00.000Z"` → `"2026-12-20"`, `"2026-01-01T00:00:00Z"` → `"2026-01-01"`, invalid/`nil` → `nil`.
- `testEncodeCompletionPatchBodyIncludesExplicitNullOnReopen`:
  - `isCompleted: true` encodes `{"status":"completed","completed":"..."}` (or omits `completed` if `completedAt == nil`).
  - `isCompleted: false` produces JSON data containing literal `"completed":null` AND `"status":"needsAction"` (verify via `JSONSerialization` that key `"completed"` exists with value `NSNull()`).
- `testClassifyHTTPErrorDistinguishesServiceDisabledInsufficientScopeUnauthorizedAndRateLimit`:
  - HTTP 403 with `SERVICE_DISABLED` or `accessNotConfigured` → `.apiNotEnabled`.
  - HTTP 403 with `ACCESS_TOKEN_SCOPE_INSUFFICIENT` or `insufficientPermissions` → `.insufficientScope`.
  - HTTP 401 → `.unauthorized`.
  - HTTP 429 → `.rateLimited`.
- `testFetchTaskListsAndTasksFollowsPaginationWithMockURLProtocol`: mock `URLProtocol` returning 2 pages (`nextPageToken`) for lists and 2 pages for tasks, asserting merged items and `Authorization: Bearer <token>` header.

- [ ] **Step 2: Run test to verify it fails**

Run: `swift test --disable-sandbox --filter GoogleTasksClientTests`
Expected: FAIL to compile (`GoogleTasksClient` not defined).

- [ ] **Step 3: Implement `Sources/GmailPushBridge/GoogleTasksClient.swift`**

Implement all types and methods in `Produces`. Use a dedicated `struct CompletionPatchPayload: Encodable` with a custom `encode(to:)` that calls `container.encodeNil(forKey: .completed)` when `isCompleted == false`. Use `URLSessionConfiguration.ephemeral` (no cookies/cache) by default, matching `GoogleOAuthManager`, with an initializer accepting a custom `URLSession` for tests.

- [ ] **Step 4: Run tests to verify they pass**

Run: `swift test --disable-sandbox --filter GoogleTasksClientTests`
Expected: PASS (0 failures).

- [ ] **Step 5: Commit**

```zsh
git add Sources/GmailPushBridge/GoogleTasksClient.swift Tests/GmailPushBridgeTests/GoogleTasksClientTests.swift
git commit -m "feat: add Google Tasks REST API v1 client"
```

---

### Task 3: Persistent Sync State Store

**Files:**
- Create: `Sources/GmailPushBridge/TasksSyncStore.swift`
- Test: `Tests/GmailPushBridgeTests/TasksSyncStoreTests.swift`

**Interfaces:**
- Consumes: Foundation only.
- Produces:
  - `enum TasksSyncOrigin: String, Codable, Equatable, Sendable { case googleTasks; case appleReminders }`
  - `struct TasksSyncRecord: Codable, Equatable, Sendable` with fields:
    - `googleTaskListId: String`
    - `googleTaskId: String`
    - `appleReminderIdentifier: String?`
    - `appleReminderExternalIdentifier: String?`
    - `appleCalendarIdentifier: String?`
    - `origin: TasksSyncOrigin`
    - `lastSyncedGoogleUpdated: String?`
    - `lastSyncedGoogleCompleted: Bool`
    - `lastSyncedTitle: String`
    - `lastSyncedNotes: String?`
    - `lastSyncedDueDateYMD: String?`
    - `isDeletedInReminders: Bool`
    - `lastSyncedAt: Date`
    - Computed `var recordKey: String { "\(googleTaskListId)::\(googleTaskId)" }`
  - `struct AccountTasksSyncState: Codable, Equatable, Sendable { var records: [String: TasksSyncRecord] = [:]; var lastSuccessfulSyncAt: Date? = nil }`
  - `struct TasksSyncStateFile: Codable, Equatable, Sendable { var version: Int = 1; var accounts: [String: AccountTasksSyncState] = [:] }`
  - `actor TasksSyncStore`:
    - `static func defaultFileURL() -> URL` (`~/Library/Application Support/GmailPushBridge/tasks-sync-state.json`)
    - `init(fileURL: URL = TasksSyncStore.defaultFileURL())`
    - `func loadAccountState(for email: String) -> AccountTasksSyncState`
    - `func saveAccountState(_ state: AccountTasksSyncState, for email: String) throws`
    - `func resetAccountState(for email: String) throws`

- [ ] **Step 1: Write failing tests in `Tests/GmailPushBridgeTests/TasksSyncStoreTests.swift`**

Write tests covering:
- `testSaveReloadAndAtomicFilePermissions`: saves records for `"Alice@Gmail.com"`, reloads with `"  alice@gmail.com  "` (case/whitespace normalized), verifies all fields including `appleCalendarIdentifier` and `origin`, and asserts file POSIX permissions are `0o600`.
- `testMultiAccountIsolationAndReset`: saving state for two emails keeps them independent; `resetAccountState(for: "alice@gmail.com")` clears only Alice while leaving Bob intact.
- `testCorruptFileFallsBackToEmptyState`: writing invalid JSON to the store path makes `loadAccountState` return empty state instead of crashing, and subsequent `saveAccountState` overwrites cleanly.

- [ ] **Step 2: Run test to verify it fails**

Run: `swift test --disable-sandbox --filter TasksSyncStoreTests`
Expected: FAIL to compile (`TasksSyncStore` not defined).

- [ ] **Step 3: Implement `Sources/GmailPushBridge/TasksSyncStore.swift`**

Implement the actor and models. Ensure parent directories are created automatically, writes use `.atomic`, and `FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath:)` is applied after write.

- [ ] **Step 4: Run tests to verify they pass**

Run: `swift test --disable-sandbox --filter TasksSyncStoreTests`
Expected: PASS (0 failures).

- [ ] **Step 5: Commit**

```zsh
git add Sources/GmailPushBridge/TasksSyncStore.swift Tests/GmailPushBridgeTests/TasksSyncStoreTests.swift
git commit -m "feat: add per-account persistent TasksSyncStore"
```

---

### Task 4: Apple Reminders EventKit Bridge

**Files:**
- Create: `Sources/GmailPushBridge/AppleRemindersBridge.swift`
- Test: `Tests/GmailPushBridgeTests/AppleRemindersBridgeTests.swift`

**Interfaces:**
- Consumes: `EventKit`, `Foundation`.
- Produces:
  - `enum RemindersAuthorizationState: Equatable, Sendable { case notDetermined; case authorized; case denied; case restricted }`
  - `struct AppleRemindersListInfo: Identifiable, Equatable, Sendable { let id: String; let title: String; let sourceTitle: String; let isDefault: Bool }`
  - `struct AppleReminderSnapshot: Equatable, Sendable { let identifier: String; let externalIdentifier: String; let calendarIdentifier: String; let title: String; let notes: String?; let isCompleted: Bool; let completionDate: Date?; let dueDateComponents: DateComponents? }`
  - `struct AppleReminderPatch: Equatable, Sendable { var title: String?; var notes: String??; var isCompleted: Bool?; var completionDate: Date??; var dueDateYMDUpdate: DueDateUpdate? }` where `enum DueDateUpdate: Equatable, Sendable { case unchanged; case clear; case setYMD(String) }`
  - `enum AppleRemindersError: LocalizedError, Equatable, Sendable { case notAuthorized; case defaultListUnavailable; case targetListNotFound(identifier: String, name: String); case reminderNotFound(String); case saveFailed(String) }`
  - `protocol AppleRemindersProviding: Sendable`:
    - `func authorizationState() -> RemindersAuthorizationState`
    - `func requestAccess() async throws -> RemindersAuthorizationState`
    - `func listWritableReminderLists() -> [AppleRemindersListInfo]`
    - `func calendarExists(identifier: String) -> Bool`
    - `func resolveTargetCalendarIdentifier(configuredIdentifier: String, configuredName: String) throws -> String`
    - `func fetchReminder(identifier: String?, externalIdentifier: String?) async -> AppleReminderSnapshot?`
    - `func createReminder(inCalendarIdentifier: String, title: String, notes: String?, dueDateYMD: String?) throws -> AppleReminderSnapshot`
    - `func updateReminder(identifier: String, patch: AppleReminderPatch) throws -> AppleReminderSnapshot`
    - `func deleteReminder(identifier: String) throws`
  - `final class AppleRemindersBridge: AppleRemindersProviding, @unchecked Sendable`:
    - Pure static helper `buildDueDateComponents(ymd: String, preservingTimeFrom existing: DateComponents?, calendar: Calendar = .current, timeZone: TimeZone = .current) -> DateComponents?`
    - Echo-suppression helper `final class WriteEchoSuppressor` (or methods `beginSyncWrite()`, `endSyncWrite(now:)`, `shouldIgnoreStoreChange(now:) -> Bool` with 3.0s cooldown)
    - `func startObservingStoreChanges(handler: @escaping @Sendable () -> Void)` / `func stopObservingStoreChanges()`

- [ ] **Step 1: Write failing tests in `Tests/GmailPushBridgeTests/AppleRemindersBridgeTests.swift`**

Write tests covering:
- `testBuildDueDateComponentsAllDayInWesternTimezone`: `"2026-12-20"` with `TimeZone(identifier: "America/New_York")!` and `existing: nil` produces `year == 2026`, `month == 12`, `day == 20`, `hour == nil`, `minute == nil`, `second == nil`.
- `testBuildDueDateComponentsPreservesUserAddedTime`: `"2026-12-22"` with `existing` having `hour: 14, minute: 30` produces `year == 2026, month == 12, day == 22, hour == 14, minute == 30`.
- `testBuildDueDateComponentsRejectsMalformedYMD`: `"bad"`, `"2026-13-40"`, `""` → `nil`.
- `testWriteEchoSuppressorSuppressesDuringWriteAndCooldown`: returns `true` while active, `true` at `t + 2.9s` after `endSyncWrite`, and `false` at `t + 3.1s`.

- [ ] **Step 2: Run test to verify it fails**

Run: `swift test --disable-sandbox --filter AppleRemindersBridgeTests`
Expected: FAIL to compile (`AppleRemindersBridge` not defined).

- [ ] **Step 3: Implement `Sources/GmailPushBridge/AppleRemindersBridge.swift`**

Implement the EventKit bridge using `#available(macOS 14.0, *)` for `.fullAccess` + `requestFullAccessToReminders()` and fallback `.authorized` + `requestAccess(to: .reminder)` on macOS 13. Use `calendarItem(withIdentifier:)` for direct lookup and fallback to `fetchReminders(matching:)` matching `calendarItemExternalIdentifier` when needed. Wrap all EventKit write methods (`createReminder`, `updateReminder`, `deleteReminder`) in `WriteEchoSuppressor` begin/end calls.

- [ ] **Step 4: Run tests to verify they pass**

Run: `swift test --disable-sandbox --filter AppleRemindersBridgeTests`
Expected: PASS (0 failures).

- [ ] **Step 5: Commit**

```zsh
git add Sources/GmailPushBridge/AppleRemindersBridge.swift Tests/GmailPushBridgeTests/AppleRemindersBridgeTests.swift
git commit -m "feat: add EventKit AppleRemindersBridge with timezone-safe dates and echo suppression"
```

---

### Task 5: Tasks Sync Reconciliation Engine

**Files:**
- Create: `Sources/GmailPushBridge/TasksSyncEngine.swift`
- Test: `Tests/GmailPushBridgeTests/TasksSyncEngineTests.swift`

**Interfaces:**
- Consumes: `GoogleTasksAPI`, `AppleRemindersProviding`, `TasksSyncStore`, `GoogleTaskList`, `GoogleTask`, `AppleReminderSnapshot`, `AppleReminderPatch`.
- Produces:
  - `struct TasksSyncPassResult: Equatable, Sendable { let createdCount: Int; let updatedCount: Int; let completedInGoogleCount: Int; let completedInAppleCount: Int; let deletedInAppleCount: Int; let tombstonedCount: Int; let trackedCount: Int; let listErrors: [String]; let timestamp: Date }`
  - `struct TasksSyncConfiguration: Equatable, Sendable { let accountEmail: String; let targetRemindersListIdentifier: String; let targetRemindersListName: String }`
  - `actor TasksSyncEngine`:
    - `init(googleClient: any GoogleTasksAPI, remindersBridge: any AppleRemindersProviding, store: TasksSyncStore)`
    - `func runSync(config: TasksSyncConfiguration) async throws -> TasksSyncPassResult` (serialized; concurrent callers coalesce so at most one pass runs at a time and at most one follow-up pass executes if requested mid-flight)
    - `static func formatReminderNotes(googleNotes: String?, parentTitle: String?) -> String?` (`Subtask of: <parentTitle>` prepended, separated by `\n\n` if `googleNotes` non-empty)

- [ ] **Step 1: Write failing tests in `Tests/GmailPushBridgeTests/TasksSyncEngineTests.swift`**

Build deterministic `MockGoogleTasksAPI` and `MockAppleRemindersBridge` inside the test file and write tests covering every reconciliation rule & Review Focus case:
1. `testInitialSyncImportsOpenTasksAndSkipsCompletedDeletedAndHidden`: verifies only `needsAction` tasks create Apple Reminders; `completed`, `deleted`, and `hidden` untracked tasks are skipped.
2. `testSubtasksPrependParentTitleToNotes`: subtask with `parent` matching another task in the same list gets `"Subtask of: <parentTitle>"` (and `"\n\n<notes>"` when notes exist); orphan `parent` omits prefix.
3. `testCompletionInAppleRemindersPatchesGoogleAndUncompletionReopensWithNil`: toggling `isCompleted` true → `PATCH` with `isCompleted: true`; toggling back to false → `PATCH` with `isCompleted: false`.
4. `testCompletionAndReopenInGoogleUpdatesAppleReminder`: Google changes to `completed` → Apple reminder marked completed; Google reopens to `needsAction` → Apple reminder marked incomplete.
5. `testContentUpdateFromGooglePreservesLocalDueTimeWhenDueDateUnchanged`: when `task.updated` changes title/notes while `due` remains `"2026-12-20T00:00:00.000Z"`, `patch.dueDateYMDUpdate == .unchanged`; when `due` changes to `"2026-12-25T00:00:00.000Z"`, `patch.dueDateYMDUpdate == .setYMD("2026-12-25")`; when `due` cleared, `.clear`.
6. `testGoogleDeletionDeletesAppleReminderAndPrunesRecord`: `deleted: true` or omission from a complete list fetch deletes the Apple Reminder and removes the record.
7. `testIndividualReminderDeletionInExistingListTombstonesWithoutDeletingGoogle`: deleting a reminder while its `appleCalendarIdentifier` still exists marks `isDeletedInReminders = true`, does NOT patch/delete Google, does NOT recreate on next poll, and prunes tombstone once Google deletes the task.
8. `testDeletedCustomTargetListPausesWithoutTombstoningThenRecoversOnNewList`: when configured custom target list is missing, `runSync` throws `AppleRemindersError.targetListNotFound` without setting `isDeletedInReminders`; once user switches to a valid new target list, open tasks whose recorded `appleCalendarIdentifier` no longer exists are re-created in the new list (while completed ones prune cleanly).
9. `testTransientListFetchFailureDoesNotDeleteTrackedRemindersInFailedList`: list A succeeds and list B throws a network error → list A syncs, list B's tracked reminders are untouched, and `result.listErrors` records the failure.
10. `testConcurrentSyncCallsSerializeAndCoalesce`: launching 3 concurrent `runSync` calls runs passes sequentially without creating duplicate reminders.

- [ ] **Step 2: Run test to verify it fails**

Run: `swift test --disable-sandbox --filter TasksSyncEngineTests`
Expected: FAIL to compile (`TasksSyncEngine` not defined).

- [ ] **Step 3: Implement `Sources/GmailPushBridge/TasksSyncEngine.swift`**

Implement `TasksSyncEngine` strictly following Section 5.2 of the design spec:
- Pre-pass target calendar check (`resolveTargetCalendarIdentifier`) before touching any records.
- Fetch lists, then fetch tasks per list independently so one list error never triggers deletion for that list.
- Reconcile in order: tracked deletion check → untracked open import → tracked missing reminder (existing calendar → tombstone; deleted calendar → re-create open / prune completed) → bidirectional completion check → Google→Apple content/due-date update (gated on `task.updated != record.lastSyncedGoogleUpdated`).
- Persist updated `AccountTasksSyncState` after each pass.

- [ ] **Step 4: Run tests to verify they pass**

Run: `swift test --disable-sandbox --filter TasksSyncEngineTests`
Expected: PASS (all 10 tests pass).

- [ ] **Step 5: Commit**

```zsh
git add Sources/GmailPushBridge/TasksSyncEngine.swift Tests/GmailPushBridgeTests/TasksSyncEngineTests.swift
git commit -m "feat: implement TasksSyncEngine reconciliation and tests"
```

---

### Task 6: Coordinator Scheduling, Lifecycle & EventKit Wiring

**Files:**
- Modify: `Sources/GmailPushBridge/BridgeCoordinator.swift`
- Test: `Tests/GmailPushBridgeTests/SystemAndBridgeTests.swift`

**Interfaces:**
- Consumes: `GoogleOAuthManager`, `AppSettings`, `GoogleTasksClient`, `AppleRemindersBridge`, `TasksSyncStore`, `TasksSyncEngine`.
- Produces on `BridgeCoordinator`:
  - `enum TasksSyncState: Equatable, Sendable { case disabled; case requiresOAuth; case needsGoogleTasksAuth; case needsRemindersPermission; case missingTargetList(String); case apiNotEnabled; case syncing; case idle; case paused; case error(String) }`
  - `@Published private(set) var tasksSyncState: TasksSyncState`
  - `@Published private(set) var lastTasksSyncDate: Date?`
  - `@Published private(set) var lastTasksSyncSummary: String`
  - `@Published private(set) var trackedTasksCount: Int`
  - `@Published private(set) var remindersAuthState: RemindersAuthorizationState`
  - `@Published private(set) var availableRemindersLists: [AppleRemindersListInfo]`
  - Methods:
    - `func handleTasksSyncSettingsChanged()`
    - `func authorizeGoogleTasks(clientSecret: String?) async throws`
    - `func requestRemindersAccess() async`
    - `func refreshRemindersLists()`
    - `func syncTasksNow()`
    - `func resetTasksSyncState()`

- [ ] **Step 1: Write failing tests in `Tests/GmailPushBridgeTests/SystemAndBridgeTests.swift`**

Add tests on `BridgeCoordinator` (with `enableBackgroundMonitors: false` and injectable/mockable or state-transition checks):
- `testTasksSyncStateRequiresOAuthWhenAppPasswordSelected`: enabling `tasksSyncEnabled` with `authMethod == .appPassword` sets `tasksSyncState == .requiresOAuth`.
- `testTasksSyncRemainsActiveWhenAppleMailCloses`: enabling `autoDisconnectWhenMailClosed` enters mail standby (`isWaitingForMail == true`) without pausing Tasks Sync state.
- `testTasksSyncRespectsPauseSleepAndLowPowerMode`: `pauseMonitoring()` sets Tasks Sync to `.paused` (when enabled); `handleLowPowerModeChanged(true)` with `.pauseIdle` pauses background polling without clearing `tasksSyncEnabled`.

- [ ] **Step 2: Run test to verify it fails**

Run: `swift test --disable-sandbox --filter SystemAndBridgeTests`
Expected: FAIL to compile (`tasksSyncState`, `handleTasksSyncSettingsChanged` not defined).

- [ ] **Step 3: Implement Tasks Sync orchestration in `Sources/GmailPushBridge/BridgeCoordinator.swift`**

- Add `AppleRemindersBridge`, `TasksSyncStore`, poll timer `Task<Void, Never>?`, and 3-second debounced `EKEventStoreChanged` task.
- Update `signInWithGoogle` to pass `includeTasksScope: settings.tasksSyncEnabled`.
- Add `authorizeGoogleTasks(clientSecret:)` calling `signInWithBrowser(..., includeTasksScope: true)` and immediately starting/running Tasks Sync.
- Start/stop polling + `EKEventStoreChanged` observer based on `settings.tasksSyncEnabled`, `isPaused`, `isSleeping`, and `isPausedForLowPowerMode` (and NEVER pause Tasks Sync because `isWaitingForMail == true`).
- On `handleSystemWake()` and `onNetworkRestored`: schedule a 3-second delayed Tasks Sync pass when Tasks Sync is active.
- On `handleLowPowerModeChanged` / `handleLowPowerModeBehaviorChanged`: reschedule poll timer with `settings.effectiveTasksSyncIntervalMinutes(isLowPowerMode:)`, pausing background polling & reactive observer only for `.pauseIdle`.
- Map `GoogleTasksError.apiNotEnabled` → `.apiNotEnabled`, `.insufficientScope` → `.needsGoogleTasksAuth`, `AppleRemindersError.targetListNotFound` → `.missingTargetList(...)`, logging concise summaries to `activityLog`.
- Ensure `enableBackgroundMonitors == false` avoids starting timers or touching live `EKEventStore` during unit tests.

- [ ] **Step 4: Run tests to verify they pass**

Run: `swift test --disable-sandbox --filter SystemAndBridgeTests`
Expected: PASS (0 failures).

- [ ] **Step 5: Commit**

```zsh
git add Sources/GmailPushBridge/BridgeCoordinator.swift Tests/GmailPushBridgeTests/SystemAndBridgeTests.swift
git commit -m "feat: integrate Tasks Sync lifecycle and scheduling into BridgeCoordinator"
```

---

### Task 7: Settings UI, Menu Bar, Info.plist Permissions & Docs

**Files:**
- Modify: `Sources/GmailPushBridge/SettingsView.swift`
- Modify: `Sources/GmailPushBridge/GmailPushBridgeApp.swift`
- Modify: `scripts/build-app.sh:122-132`
- Modify: `OAUTH_SETUP.md`

**Interfaces:**
- Consumes: `BridgeCoordinator` Tasks Sync published properties and actions from Task 6; `AppSettings` Tasks Sync properties from Task 1.
- Produces: Complete user-facing UI, macOS TCC Reminders permissions in `.app` bundle `Info.plist`, and updated OAuth setup docs.

- [ ] **Step 1: Add Tasks Sync UI to `Sources/GmailPushBridge/SettingsView.swift`**

Insert a new `tasksSyncSection` `GroupBox` (icon: `"checklist"`, title: `"Google Tasks → Apple Reminders"`) in `SettingsView.body` after `appleMailSection`:
- Toggle: `Enable Google Tasks → Apple Reminders Sync` bound to `$settings.tasksSyncEnabled` calling `coordinator.handleTasksSyncSettingsChanged()`.
- When enabled, show:
  - Auth/permission guidance banners:
    - If `settings.authMethod == .appPassword`: inline warning noting Google Tasks Sync requires Google OAuth 2.0.
    - Else if `!settings.hasGoogleTasksScope` or `coordinator.tasksSyncState == .needsGoogleTasksAuth`: status row + **Authorize Google Tasks** button + Link `Enable Google Tasks API ↗` (`https://console.cloud.google.com/apis/library/tasks.googleapis.com`).
    - If `coordinator.tasksSyncState == .apiNotEnabled`: orange warning + Link `Enable Google Tasks API ↗`.
    - If `coordinator.remindersAuthState != .authorized`: status row + **Grant Reminders Access** button (or **Open System Settings…** opening `x-apple.systempreferences:com.apple.preference.security?Privacy_Reminders` when `.denied`).
    - If `.missingTargetList(let name)`: orange warning prompting the user to pick a valid list.
  - Target Apple Reminders list `Picker` (`"Default Reminders List"` tag `""` + `coordinator.availableRemindersLists`) with a **Refresh** button calling `coordinator.refreshRemindersLists()`. Updating selection saves both `targetRemindersListIdentifier` and `targetRemindersListName` and triggers `coordinator.handleTasksSyncSettingsChanged()`.
  - Poll interval `Picker` over `AppSettings.allowedTasksSyncIntervals` (`1, 2, 5, 10, 15, 30, 60 min`) calling `coordinator.handleTasksSyncSettingsChanged()`.
  - Action row: **Sync Tasks Now** button (disabled while syncing or unauthorized), **Reset Sync State…** button (with `NSAlert` confirmation calling `coordinator.resetTasksSyncState()`), and caption displaying `coordinator.lastTasksSyncSummary`.
- In `OAuthSetupGuideSheet`, add a note in Step 2 (or an optional Step 2b) with a link to `https://console.cloud.google.com/apis/library/tasks.googleapis.com` for users who also want Google Tasks → Apple Reminders sync.

- [ ] **Step 2: Add Tasks Sync status & action to `Sources/GmailPushBridge/GmailPushBridgeApp.swift`**

In `MenuBarContentView.body`:
- When `coordinator.settings.tasksSyncEnabled` is `true`, show `Text("Tasks: \(coordinator.lastTasksSyncSummary)")` under `Last Push` and add a `Button("Sync Google Tasks Now") { coordinator.syncTasksNow() }` right below `Trigger Apple Mail Fetch Now`.

- [ ] **Step 3: Add EventKit Reminders usage descriptions to `scripts/build-app.sh` and update `OAUTH_SETUP.md`**

In `scripts/build-app.sh` `Info.plist`, add:
```xml
    <key>NSRemindersUsageDescription</key>
    <string>Gmail Push Bridge syncs your Google Tasks into your chosen Apple Reminders list and syncs completed reminders back to Google Tasks.</string>
    <key>NSRemindersFullAccessUsageDescription</key>
    <string>Gmail Push Bridge syncs your Google Tasks into your chosen Apple Reminders list and syncs completed reminders back to Google Tasks.</string>
```
In `OAUTH_SETUP.md`, add an optional note under Step 2 mentioning enabling the **Google Tasks API** (`https://console.cloud.google.com/apis/library/tasks.googleapis.com`) if using Google Tasks → Apple Reminders sync.

- [ ] **Step 4: Run full test suite and app bundle build verification**

Run:
```zsh
./scripts/run-tests.sh
./scripts/build-app.sh
```
Verify:
- All XCTests pass with 0 failures and release build succeeds.
- `plutil -lint dist/GmailPushBridge.app/Contents/Info.plist` exits 0 and contains both `NSRemindersUsageDescription` and `NSRemindersFullAccessUsageDescription`.

- [ ] **Step 5: Commit**

```zsh
git add Sources/GmailPushBridge/SettingsView.swift Sources/GmailPushBridge/GmailPushBridgeApp.swift scripts/build-app.sh OAUTH_SETUP.md
git commit -m "feat: add Google Tasks sync UI, menu bar action, and Reminders permissions"
```
