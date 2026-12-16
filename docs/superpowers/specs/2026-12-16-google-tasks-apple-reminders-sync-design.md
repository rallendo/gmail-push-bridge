# Design: Google Tasks → Apple Reminders Sync

**Date:** 2026-12-16
**Status:** Draft — awaiting user approval
**Scope:** Project (integrated module inside Gmail Push Bridge)

---

## 1. Intent & Why

Users sometimes work away from their personal Mac or iPhone (for example, in a browser on another computer) and capture tasks in **Google Tasks**. They want those tasks pulled into **Apple Reminders** on their Mac—which then syncs automatically to iPhone and Apple Watch via iCloud—so they can track and work through them throughout the day.

Real-time push from Google is not needed; occasional background polling is sufficient. When a synced task is checked off (or unchecked) in Apple Reminders, that completion state should sync back to Google Tasks so Google Tasks stays clean—without pushing unrelated personal Apple Reminders back into Google.

---

## 2. Goals, Non-Goals, and Anti-Goals

### Goals
- Pull open tasks from **all Google Task lists** into a **single chosen Apple Reminders list** (defaulting to the user's Default Reminders List).
- Sync **completion and uncompletion** bidirectionally for tracked tasks: completing or uncompleting a synced reminder in Apple Reminders updates Google Tasks; completing or reopening a task in Google Tasks updates Apple Reminders.
- Sync **content updates** (title, notes, due date) from Google Tasks → Apple Reminders while preserving Apple-only enrichments (due *times*, alarms, priority, flags) whenever Google's task hasn't changed—and preserving local due *time* and alarms even when other fields change.
- Run reliably in the background inside **Gmail Push Bridge** via periodic polling (default 5 minutes, configurable), wake/network restore, debounced `EKEventStoreChanged` completion push, and manual **Sync Tasks Now**—even when Apple Mail and Apple Reminders apps are closed.
- Keep the sync state schema and module abstractions clean so **full two-way sync** (creating and editing tasks from Apple Reminders back to Google Tasks) can be added on the future path without rewriting the engine.

### Non-Goals
- Full two-way sync of new reminders created in Apple Reminders back to Google Tasks (deferred to future path).
- Syncing edits to title, notes, or due date made in Apple Reminders back to Google Tasks.
- Per-list 1:1 mapping or auto-creating multiple Apple Reminders lists.
- Native Apple Reminders subtask hierarchy (Apple's public `EventKit` framework does not expose Reminders subtasks).
- Google App Password support for Google Tasks (Google's Tasks REST API requires OAuth 2.0).

### Anti-Goals (What Would Make This a Failure)
- **Polluting Apple Reminders** with historical, already-completed Google Tasks on first sync.
- **Clobbering Apple-only fields** (due times, alarms, flags, priority) on every poll cycle.
- **Resurrecting individually deleted reminders:** if the user deletes a synced reminder in Apple Reminders, it must not keep reappearing on the next poll—nor silently delete the task in Google Tasks.
- **Accidental deletion on API errors:** a transient network or Google API error must never delete existing Apple Reminders.
- **Breaking mail-only users:** users who do not enable Tasks Sync must not be forced to re-authenticate, enable the Google Tasks API, or grant macOS Reminders permissions.
- **Echo loops:** our own EventKit writes must not trigger recursive sync loops via `EKEventStoreChanged`.

---

## 3. Constraints

- **Platform & stack:** macOS 13.0+ (`Package.swift`), Swift 5.10, zero third-party dependencies, packaged via `scripts/build-app.sh` and verified via `./scripts/run-tests.sh` (`swift test`).
- **Google Tasks REST API v1 (`https://tasks.googleapis.com/tasks/v1`):**
  - Requires OAuth 2.0 scope `https://www.googleapis.com/auth/tasks` and the **Google Tasks API** enabled in the user's BYOC Google Cloud project.
  - No push/IDLE endpoint; changes on Google's side must be polled.
  - Due dates are **date-only**, encoded as RFC 3339 UTC midnight (`YYYY-MM-DDT00:00:00.000Z`); time-of-day is ignored by Google Tasks API v1. Naive conversion into the local timezone causes an off-by-one-day bug west of UTC—the engine must extract UTC `(year, month, day)` and build local all-day `DateComponents`.
  - Reopening a completed task via `PATCH` requires explicit JSON `"completed": null` alongside `"status": "needsAction"` (Swift `Encodable` omits `nil` optionals by default unless encoded explicitly with `encodeNil(forKey:)`).
- **Apple EventKit (`EKEventStore`):**
  - macOS 14+ requires `requestFullAccessToReminders()` and `NSRemindersFullAccessUsageDescription` in `Info.plist`; macOS 13 uses `requestAccess(to: .reminder)` and `NSRemindersUsageDescription`. Both keys must be present in `Info.plist`.
  - No public subtask API on `EKReminder`.
  - `EKReminder.calendarItemExternalIdentifier` is stable across iCloud sync/resets; `calendarItemIdentifier` provides fast local lookup.

---

## 4. Approaches Considered

1. **Approach 1: Integrated Module in Gmail Push Bridge with Shared Google OAuth *(Picked)***
   - Add an opt-in Tasks Sync module inside `GmailPushBridge` using native `EventKit`, `URLSession` REST calls to Google Tasks API v1, and a local JSON state file in `~/Library/Application Support/GmailPushBridge/`.
   - Extend `GoogleOAuthManager` to optionally request `https://www.googleapis.com/auth/tasks` when Tasks Sync is enabled, tracking `grantedScopes` on `OAuthTokenSet` for clean upgrade of existing tokens.
   - *Tradeoffs:* One menu bar app, shared Keychain vault, OAuth loopback server, wake/network/Low Power Mode monitor, LaunchAgent, and updater; zero external dependencies. Requires Google OAuth 2.0 (not App Passwords) and enabling the Google Tasks API in the user's Google Cloud project.
2. **Approach 2: Integrated Module with Separate Google Tasks Sign-In**
   - Same EventKit + REST + JSON architecture inside `GmailPushBridge`, but a completely separate Google OAuth token in Keychain for Tasks.
   - *Tradeoffs:* Supports App Password mail users or a different Google account for Tasks, at the cost of managing two OAuth sign-ins/tokens inside one app.
3. **Approach 3: Separate Standalone Companion App / LaunchAgent**
   - Keep `GmailPushBridge` strictly mail-only and ship a second `.app` bundle or `launchd` utility for Tasks Sync.
   - *Tradeoffs:* Complete separation for mail-only users, but duplicates OAuth, Keychain, Settings, LaunchAgent, and updater plumbing and requires running/maintaining two apps.

**Why Approach 1 was picked:** The user already runs Gmail Push Bridge on their Mac with their own Google Cloud Desktop OAuth credentials, so reusing the existing app, OAuth flow, Keychain vault, and system lifecycle keeps setup and maintenance minimal while remaining opt-in for mail-only users.

---

## 5. Detailed Design

### 5.1 OAuth Scope & Auth Integration (`GoogleOAuthManager`, `KeychainStore`)
- Add optional `var grantedScopes: [String]?` to `OAuthTokenSet` (decodes as `nil` for legacy Keychain vaults, preserving backward compatibility).
- Parse the space-delimited `scope` string from Google's `TokenResponse` and persist it in `OAuthTokenSet.grantedScopes`.
- Add `includeTasksScope: Bool = false` to `GoogleOAuthManager.signInWithBrowser(...)`:
  - Base scopes: `https://mail.google.com/ email`.
  - When `includeTasksScope == true`: `https://mail.google.com/ https://www.googleapis.com/auth/tasks email` with `include_granted_scopes=true`.
  - Regular Gmail sign-in passes `includeTasksScope: settings.tasksSyncEnabled`.
  - A dedicated **Authorize Google Tasks** action in Settings passes `includeTasksScope: true` with `loginHintEmail: settings.gmailAddress`.
- Add `var hasTasksScope: Bool` on `OAuthTokenSet`, checking whether `grantedScopes` contains `https://www.googleapis.com/auth/tasks`.
- If `settings.authMethod == .appPassword`, the Tasks Sync section clearly explains that Google Tasks Sync requires switching Gmail authentication to Google OAuth 2.0 and keeps Tasks Sync inactive.
- If `GoogleTasksClient` receives HTTP 403 with `SERVICE_DISABLED` / `accessNotConfigured`, surface an actionable status message with a direct link to enable the Google Tasks API (`https://console.cloud.google.com/apis/library/tasks.googleapis.com`).
- If `GoogleTasksClient` receives HTTP 401/403 indicating insufficient OAuth scope, mark Tasks Sync as needing re-authorization without disrupting Gmail IMAP IDLE.

### 5.2 Sync Rules & Edge Cases (`TasksSyncEngine`, `TasksSyncStore`)

**State Persistence (`TasksSyncStore`):**
- Persisted atomically to `~/Library/Application Support/GmailPushBridge/tasks-sync-state.json` with `0600` file permissions (with injectable path for unit tests).
- Scoped per normalized Gmail address (`accounts: [String: AccountTasksSyncState]`) so switching or signing out of accounts never collides.
- Each `TasksSyncRecord` stores:
  - `googleTaskListId: String`
  - `googleTaskId: String`
  - `appleReminderIdentifier: String?`
  - `appleReminderExternalIdentifier: String?`
  - `appleCalendarIdentifier: String?` *(Our call: distinguishes a deleted Reminders list from an individually deleted reminder)*
  - `origin: TasksSyncOrigin` (`.googleTasks`; `.appleReminders` reserved for future two-way sync)
  - `lastSyncedGoogleUpdated: String?`
  - `lastSyncedGoogleCompleted: Bool`
  - `lastSyncedTitle: String`
  - `lastSyncedNotes: String?`
  - `lastSyncedDueDateYMD: String?` (UTC `"YYYY-MM-DD"`)
  - `isDeletedInReminders: Bool`
  - `lastSyncedAt: Date`

**Pre-Pass Validation & Pull:**
- Resolve the target Apple Reminders list:
  - If configured as Default Reminders List → use `eventStore.defaultCalendarForNewReminders()`.
  - If configured as a specific custom list (`targetRemindersListIdentifier`) and that list no longer exists in `EKEventStore` → **pause the entire sync pass** (no creations, updates, or tombstoning), surface a clear warning in Tasks Sync status, and wait for the user to select a valid list or Default Reminders List. *(Our call: prevents accidental mass-tombstoning when a custom list is deleted.)*
- Fetch all Google Task lists (`GET /users/@me/lists`, paginated).
- For each list, fetch all tasks with `showCompleted=true&showHidden=true&showDeleted=true` (`maxResults=100`, paginated).
- **Failure isolation:** If fetching a specific Google Task list fails, skip deletion detection for that list on that pass so transient errors never delete Apple Reminders.

**Reconciliation Rules (per Google Task):**
1. **Untracked Google task** (no existing record):
   - If `deleted == true`, `hidden == true`, or `status == "completed"` → **skip** (do not import historical completed/deleted tasks).
   - If `status == "needsAction"` → **create** a new `EKReminder` in the target list and save a new `TasksSyncRecord` (recording `appleCalendarIdentifier`).
2. **Tombstoned record** (`record.isDeletedInReminders == true`):
   - Do not recreate in Apple Reminders.
   - If the Google task is deleted or absent from a complete fetch of its list, prune the tombstone from the store.
3. **Deleted in Google Tasks** (`task.deleted == true` or absent from a complete fetch of its list):
   - If the linked Apple Reminder still exists → remove it from `EKEventStore`.
   - Remove the `TasksSyncRecord` from the store.
4. **Tracked active/completed task:**
   - Look up the Apple Reminder by `appleReminderIdentifier`, falling back to `appleReminderExternalIdentifier`.
   - **If the Apple Reminder is missing:**
     - If `record.appleCalendarIdentifier` still exists in `EKEventStore` (or was `nil`) → the user deleted this individual reminder → set `record.isDeletedInReminders = true` and save. Do **not** delete from Google Tasks.
     - If `record.appleCalendarIdentifier` no longer exists in `EKEventStore` (the entire custom list was deleted, and the user has now picked a valid replacement target list) → *(Our call)* if the Google task is still `needsAction`, re-create it in the newly chosen target list and update the record; if already `completed`, remove the stale record.
   - **If the Apple Reminder exists:**
     - **Completion reconciliation** (compared against `record.lastSyncedGoogleCompleted`):
       - Apple changed, Google unchanged → `PATCH` Google Task (`status: "completed"` or `status: "needsAction"` with explicit `"completed": null`). Update `lastSyncedGoogleCompleted` and `lastSyncedGoogleUpdated` from Google's response.
       - Google changed, Apple unchanged → update `reminder.isCompleted` (and `completionDate` when completing, `nil` when uncompleting) in `EKEventStore`. Update `lastSyncedGoogleCompleted`.
       - Both changed to the same state → update `lastSyncedGoogleCompleted`.
     - **Content reconciliation (Google → Apple):**
       - Only run when `task.updated != record.lastSyncedGoogleUpdated`.
       - Update `reminder.title` if Google's title changed vs `lastSyncedTitle`.
       - Update `reminder.notes` if computed notes changed vs `lastSyncedNotes`.
       - **Due date handling:** Extract UTC `(year, month, day)` from Google's `due` into `dueYMD` (`"YYYY-MM-DD"`):
         - If `dueYMD == record.lastSyncedDueDateYMD` → leave `reminder.dueDateComponents` untouched (preserves user-added due times & alarms).
         - If `dueYMD == nil` → clear `reminder.dueDateComponents`.
         - If `dueYMD != nil` and changed → set `dueDateComponents` to the new local `(year, month, day)`, preserving any existing `hour`/`minute`/`second` the user set on the reminder (or leaving time components `nil` for all-day).
       - Update `lastSynced*` fields and `lastSyncedAt` on the record.

**Additional Behavior Calls (Our Calls):**
- **Subtasks:** Google Tasks with a `parent` ID sync as flat Apple Reminders with `Subtask of: <parentTitle>` prepended to the reminder's notes (separated by a blank line if Google notes are also present). If the parent cannot be resolved, omit the prefix.
- **Switching target Apple Reminders list:** Existing tracked reminders stay in their current Apple Reminders list and continue syncing; newly pulled Google Tasks are created in the newly selected target list.
- **Reset Sync State escape hatch:** Provide a **Reset Sync State…** button (with confirmation) in Settings that clears local mappings/tombstones for the current account without deleting any tasks or reminders, in case the user ever wants a clean re-sync of open Google Tasks.

### 5.3 Scheduling, Lifecycle & EventKit Observer (`BridgeCoordinator`, `AppleRemindersBridge`)
- **Independent of Apple Mail running:** `autoDisconnectWhenMailClosed` does **not** pause Tasks Sync.
- **Polling timer:** Default **5 minutes** (`AppSettings.tasksSyncIntervalMinutes`, selectable across `1, 2, 5, 10, 15, 30, 60` minutes). *(Our call.)*
- **Reactive completion sync-back:** Observe `.EKEventStoreChanged` on the app's `EKEventStore`. Suppress notifications during an active sync pass + a 3-second post-write cooldown. Outside cooldown, debounce by 3 seconds and run a sync pass so checking off a reminder on Mac or synced via iCloud from iPhone/Watch updates Google Tasks promptly.
- **Sleep / Wake / Network:** Pause the poll timer on Mac sleep; trigger a sync pass 3 seconds after Mac wake or network path restoration.
- **Low Power Mode:** Reuse `settings.lowPowerModeBehavior`:
  - `.keepNormal` → keep configured poll interval.
  - `.reduceActivity` → widen poll interval to `max(tasksSyncIntervalMinutes, 15)` minutes.
  - `.pauseIdle` → pause background polling & EventKit reactive triggers (manual **Sync Tasks Now** remains available).
- **Global Pause:** `BridgeCoordinator.pauseMonitoring()` pauses both Mail IDLE and background Tasks Sync; resuming restarts both (when Tasks Sync is enabled). Manual **Sync Tasks Now** always works when authorized.
- **Concurrency:** `TasksSyncEngine` serializes sync passes, coalescing overlapping triggers so at most one pass runs at a time with at most one queued follow-up pass.

### 5.4 UI, Permissions & Documentation
- **`SettingsView.swift`:** Add a **Google Tasks → Apple Reminders** `GroupBox` section with:
  - Enable toggle (`Enable Google Tasks → Apple Reminders Sync`).
  - Actionable setup/permission rows: App Password notice if applicable; Google Tasks OAuth status + **Authorize Google Tasks** button + link to enable Google Tasks API; Apple Reminders access status + **Grant Reminders Access** button (or **Open System Settings** when denied).
  - Target Apple Reminders list picker ("Default Reminders List" + writable Reminder lists from `EKEventStore`, with Refresh button).
  - Poll interval picker (`1, 2, 5, 10, 15, 30, 60 min`, default `5 min`).
  - **Sync Tasks Now** button, **Reset Sync State…** button, and last sync summary (timestamp, status, tracked task count).
- **`GmailPushBridgeApp.swift` (`MenuBarContentView`):** When Tasks Sync is enabled, show a concise status line (e.g., `Tasks: Synced 4:32 PM (12 tracked)` or auth/error state) and a **Sync Tasks Now** button.
- **`scripts/build-app.sh`:** Add both `NSRemindersUsageDescription` and `NSRemindersFullAccessUsageDescription` to the generated `Info.plist`.
- **`OAUTH_SETUP.md` & `OAuthSetupGuideSheet`:** Add an optional note explaining how to enable the **Google Tasks API** in Google Cloud Console when using Tasks Sync.

### 5.5 What's Left to the Builder
- Exact Swift concurrency design (actor vs `@MainActor` boundaries), `URLSession` timeout/retry details, pagination loop implementation, and exact SwiftUI layout spacing/icons consistent with `SettingsView`.
- Protocol abstractions (`GoogleTasksAPI`, `AppleRemindersProviding`) and comprehensive XCTest suites covering all reconciliation rules, timezone/due-date handling, explicit `completed: null` encoding, deleted-list recovery vs individual tombstoning, and OAuth scope backward compatibility.
