# Shift checklist on the Time Clock iPad: spec

Written 2026-12-07 for Fez. Status: clock-out card built and compiling, uncommitted in this checkout; everything in "To build" is not started.

## Why

The studio's coordinators now have a shift checklist on the web. A lead assigns tasks per day in the admin dashboard, coordinators open `https://latinasweatproject.com/checklist/` on their phone, tap their name, tick tasks and sign off before clocking out. The web side is live (website repo commits `0c9d462`, `13c52f7`, `f4572ee`).

Fez's ask for this app: "I want people to see the to-do list in the iPad and a QR code to open their checklist on their phone." Today the iPad shows nothing about the checklist until a coordinator clocks out, and that card is not installed on the device yet.

## The contract with the server

The exact contract is in the website repo: `/Users/fezqazi/Documents/Latina Sweat Project Website/latinasweatproject/src/lib/opsManual/README.md`, section "Time Clock link". Read it; do not edit that repo. Summary:

- The kiosk already signs in to the same Supabase project as an `authenticated` user holding `time_clock`. Slug: `studio` (`SupabaseConfig.studioOpsSlug`). `studio-dev` is a throwaway test slug.
- `studio_ops_kiosk_plan(p_slug)` answers `{ ok, today: "YYYY-MM-DD" (Chicago), assigned: [item], day: [{ key, name, at }], runs: [{ punch_id, parts, ticked, submitted_at }] }`.
  - `assigned` item: `key` (assignment id, the tick key), `text`, `note`, `time` ("HH:MM" or null), `when` ("opening", "closing", or null for every shift), `part`, `group_title`, `employee_id` (null for anyone; set when the task is for one coordinator only).
  - `day`: who already did what today, by key, with a short name such as "Ana R.".
  - `runs`: what each punch-linked checklist (for example one opened on a phone) has ticked, and whether it is signed off.
- `studio_ops_kiosk_signoff(p_slug, p_punch_id, p_opened, p_closing, p_done, p_skip_note, p_at)`: idempotent, keyed on the punch, merges into a phone checklist if one exists. Reasons that never get better on retry: `bad-punch`, `bad-done`.
- The web page takes `?punch=<punch uuid>`: it opens straight to that coordinator's checklist ("Ana R., which shift is this?"). An unknown or not yet synced punch id falls back to the page's normal name list, so the link is always safe to show.

## What is already in this checkout (uncommitted, on `main`)

Moved here on 2026-12-07 from the worktree `.claude/worktrees/shift-tasks` (branch `shift-tasks-signoff`, which still holds an identical copy and can be removed once this lands).

- `LSP Time Clock/Services/ShiftTasks.swift` (new): `ShiftTask`, `ShiftTaskDone`, `ShiftTaskRun`, `ShiftPlan`; pure rules in `enum ShiftTasks` (`isUsable`, `applicable(_:opened:closing:employeeID:)`, `defaultParts`, `doneBy`, `decodePlan`, `detailLine`); `ShiftTasksBoard` and `ShiftTasksForm` for the clock-out card.
- `LSP Time Clock/Services/SyncEngine+ShiftTasks.swift` (new): `syncEngine.shiftPlan` (cached to disk for offline use, trusted only on the Chicago day the server stamped), `refreshShiftPlan(timeout:)`, the queued sign-off.
- `LSP Time Clock/Views/ShiftTasksCard.swift` (new) and changes in `Views/VerificationView.swift`: at a COORDINATOR clock-out, a card lists the tasks that apply, pre-ticks what was done on a phone or by someone else, asks for a note when something is open, and never blocks clock-out.
- Supporting changes: `Models/SyncModels.swift` (new SwiftData model `ShiftSignoff`), `Services/SyncWireTypes.swift`, `SupabaseAPI.swift` (`rpc` helper), `SupabaseConfig.swift`, `SyncEngine.swift`, `AppCoordinator.swift`, `ContentView.swift`, `LSP_Time_ClockApp.swift`, `SyncSelfTest.swift`.
- `Views/IdleView.swift` carries Fez's own uncommitted change (`AdminEntryGesture` and its uses). Keep every line of it.

Verified so far: `xcodebuild ... -sdk iphonesimulator build CODE_SIGNING_ALLOWED=NO` ends in `** BUILD SUCCEEDED **`. Not verified: anything on a simulator or device, the self-test (`-runSyncSelfTest`), keyboard avoidance on the card's note field.

## To build

### 1. Idle screen: today's tasks and a QR code, always there

- A calm panel on the idle screen, clearly for coordinators (instructors badge in here too and must not be confused), that never crowds the "scan your badge" action.
  - Title: "Coordinator checklist".
  - With a usable plan: a progress line ("4 of 12 done today"), the next few open tasks (text, plus its time when it has one).
  - A QR code that opens `https://latinasweatproject.com/checklist/`, with "Scan to open your checklist on your phone".
  - Without a usable plan (offline since yesterday, not signed in, no tasks today): title, "Tick your tasks on your phone", and the QR code. Never an error, never a blocker.
- Tapping the panel opens today's full list, read only:
  - Every task that is for anyone (leave out tasks with an `employeeID`; those are personal), in plan order, grouped Opening, Every shift, Closing (from `when`).
  - Each row: text, time and note when present; when done, who and when ("Ana R., 9:12 AM").
  - A large QR code beside or under the list.
  - Closes with a clear Close button and on its own after about 45 seconds without a touch.
- **A badge scan must never be lost.** The idle screen keeps a hidden RFID text field focused (`HiddenRFIDField`, `forceRefocus`). A badge scanned while the full list is open must work exactly as from the idle screen. Prefer an in-place overlay inside `IdleView` over a system sheet if a sheet would take focus. Prove this on the simulator.
- Keep the plan fresh while idle: a light refresh about every 3 minutes, short timeout, only when online, never overlapping, so ticks made on phones show on the iPad.
- All three layouts (`LayoutMode`: landscape, portrait, compact) and both themes (Mural Park, Classic). In compact the panel may collapse to one row with a small QR. Nothing overlaps or is cut off.
- Touch `IdleView.swift` as little as possible: new views in a new file (for example `Views/ShiftTasksIdlePanel.swift`), hooked in with a few lines.

### 2. Coordinator clock-in: their tasks and their own QR code

- When a COORDINATOR punch is created, the screen they land on (`.punchSuccess`) shows "Your tasks today":
  - Tasks for anyone plus tasks with their `employeeID`.
  - Opening tasks when the app's own rule (`ShiftTasks.defaultParts`) says they are the first coordinator today; closing tasks under a quiet "If you are closing" heading.
  - What is already done is marked.
  - A QR code for THEIR checklist: `https://latinasweatproject.com/checklist/?punch=<punch UUID, lowercased>`, with "Scan to tick these on your phone".
- Give them time to scan: stay until they tap Done or about 60 seconds pass. Follow the existing pattern that holds the success screen for announcements (the acknowledgement checkbox) and never weaken that gate.
- A short best-effort plan refresh before showing it, as the clock-out path does.
- Instructor clock-ins are unchanged. A coordinator with no tasks and no usable plan still gets the QR code and one line.

### 3. Clock-out card: the same personal QR code

- In a corner of the existing card, "Or finish on your phone" with the personal QR code, if it fits without crowding. Skip it in compact.

### 4. A shift is opening or closing, never both (Fez, 2026-12-07)

- Nobody opens and closes in one shift. Everywhere the app asks or assumes, it is one choice: opening, closing, or mid-day (neither).
- Clock-out card: one three-way choice instead of two toggles. `ShiftTasks.defaultParts` never returns both; when the local rule would say both, prefer closing at clock-out.
- Send at most one of `p_opened` / `p_closing` as true. A phone run that carries both parts is read as closing.
- The web checklist already works this way (website commit `0a0690e`).

### Shared details

- QR codes: CoreImage `CIFilter.qrCodeGenerator`, correction level M, scaled nearest-neighbour so it is crisp, always dark on white with a quiet zone whatever the theme. At least 150 pt on the idle panel (landscape and portrait), larger in the full list and at clock-in. Cache the image per URL. Base URL in `SupabaseConfig` next to `studioOpsSlug`.
- Look and copy: the app's own tokens, fonts and components (`KioskTheme`, `KioskComponents`, `Theme`). Sentence case, plain words, English, no em-dashes in copy or comments. It should read as part of this app.
- Accessibility labels on QR codes ("QR code: open the shift checklist").
- Privacy: nothing new shows a full last name, badge, PIN or email. "Who did it" names come from the plan already shortened.
- Pure logic (what the idle panel lists, counts, grouping, URL builder) stays free of SwiftUI in `ShiftTasks.swift` or a sibling, with cases added to `Services/SyncSelfTest.swift`.
- DEBUG-only demo: a launch argument (for example `-shiftTasksDemo`) that loads an invented plan for today (about ten tasks: opening, every shift and closing, two with times, three done by invented short names, one personal task) with no network call, makes sure a demo coordinator exists (`Services/DemoRosterSeeder.swift`), and offers a DEBUG-only way to simulate a badge scan if the app has none. This is how the screens get checked without the studio's sign-in.

## Done means

1. Build ends in `** BUILD SUCCEEDED **` with no new warnings in the new files:
   `xcodebuild -project "LSP Time Clock.xcodeproj" -scheme "LSP Time Clock" -sdk iphonesimulator -configuration Debug -jobs 2 build CODE_SIGNING_ALLOWED=NO`
2. The self-test passes (`-runSyncSelfTest`), including the new cases.
3. On an iPad simulator with the demo argument, screenshots of: idle with the panel (landscape and portrait, both themes), the full list, a badge scan while the list is open, coordinator clock-in with the personal QR code, the clock-out card. Each checked for overlap, cut-off text and legibility. The QR codes decode to the right addresses.
4. A short note for Fez: what changed, how to try it in the simulator, and how to install it on the studio iPad.

## Rules

- Work in this checkout on `main`, uncommitted, so Fez sees it in Xcode. No commit, push, branch switch or stash without Fez's word.
- Installing on the studio iPad is Fez's step, from Xcode. A SwiftData model (`ShiftSignoff`) is added: back up the iPad's data first.
- Never call the production database to test. No changes to the Supabase project or the website repo.
- The 16 GB Mac has crashed under load: one subagent at a time, one build at a time, close the simulator when done.
- Roles: Fable plans, orchestrates and does the QA; Opus subagents implement; Sonnet subagents review.

## Out of scope

- Editing or assigning tasks on the iPad (that lives in the dashboard at `latinasweatproject.com/shifttasks`).
- Ticking tasks on the idle screen. Ticks happen on the phone, or on the iPad at clock-out.
- Any change to how instructors clock in or out.
