# Shift Tasks in the Time Clock admin area: spec

Written 2026-12-07 for Fez. Status: design only on the iPad side, no Swift written yet. The server side is live on production since 2026-12-07 (website commit `cbdea02`, migrations `20261208140000` and `20261208150000`). Sister spec for the staff-facing screens: `docs/shift-checklist-kiosk-spec.md`.

## Why

A lead assigns the day's shift tasks in the website's admin portal (Shift Tasks, `latinasweatproject.com/shifttasks`). Fez's ask for this app: a place in the iPad's PIN-protected admin area "to view and update the days checklist", with "all the controls from the website version", that "should all stay in sync with the website", with "a warning saying to confirm changes and noting that the changes will show in the admin portal too", and "maybe ask if its a permanent change that needs to be applied to all days or just to the current day they are looking at".

The answer is one list, in one place. The iPad and the portal read and write the same rows in Supabase through the same server functions. Nothing is copied or merged between them, so they cannot drift apart: each shows the other's change the next time it reads.

## What the website version lets a lead do (the inventory)

From `src/components/admin/studioOps/{ShiftTasksView,WeekStrip,AssignmentEditor,TaskLibrary,RepeatingTasks}.svelte` and `src/lib/dashboard/shiftTasks.js` in the website repo. Every assigned task is one row of `studio_ops_assignments`.

| Control | What it does | How it is stored |
|---|---|---|
| Tabs "By day" and "Repeating tasks (n)" | Two ways to look at the same rows | Nothing |
| Week strip: previous week, next week, seven day buttons with a task count, "Back to this week" | Picks the day being looked at; previous and next keep the weekday | Nothing |
| Day list "Assigned for Sunday, Dec 7" | Count ("4 tasks assigned"), progress ("2 of 4 done so far today"), one row per task with its facts (time, shift, person, repeat in words, note, who ticked it and when), Edit | Read only; past days cannot be changed |
| "Add your own task" | A task in the lead's own words, 1 to 200 characters | New row with `text` |
| "Pick from the manual": tick a task | Assigns a manual task for that day | New row with `task_id`, `repeat: once`, `on_date` |
| Untick a task | Takes it off that day | A one-day row is deleted; a repeating row gets the day added to `skip_dates` |
| "All" and "None" on a group | The same for every task of the group | As above, one row at a time |
| "Options" on a ticked task | Opens the editor | |
| "Skipped for this day only: Undo, Remove every day" | Brings a skipped repeating task back for that day, or removes it everywhere | Day removed from `skip_dates`; or row deleted |
| Editor: Task | The words (own tasks only; a manual task's words are fixed) | `text` |
| Editor: Repeats | "Just this day", "Every week on" with seven weekday boxes, "Every day" | `repeat` (`once`, `weekly`, `daily`), `on_date`, `weekdays` (1 = Monday) |
| Editor: From and Until | Optional first and last day of a repeating task | `starts_on`, `ends_on` |
| Editor: Time, with Clear | Optional time of day | `at_time` ("HH:MM") |
| Editor: For | "Every shift", "Opening shift only", "Closing shift only". Hidden for a manual opening or closing task, whose part decides | `shift` (null, `opening`, `closing`) |
| Editor: Who | "Any coordinator" or one coordinator from the Time Clock | `employee_id` |
| Editor: Note | Optional, up to 80 characters | `note` |
| Editor: Remove | A one-day task is removed. A repeating task opened from a day asks "Only Sunday, Dec 7" or "Every day it repeats" | Row deleted, or the day added to `skip_dates` |
| Repeating tab | Repeating tasks grouped "Every day", "Every Monday and Friday" and so on; Edit; "Skipped on: Bring back Mon, Dec 7"; Remove for a task no longer in the manual | As above |
| Status | "Saving", "Saved", an error with Retry, a warning when editing the test list | Nothing |

There is no reorder control on the website. The order of a day is worked out by the server: opening tasks, then every-shift tasks, then closing tasks; inside each by time (no time last), then manual order, then when the task was added. The iPad shows the server's order and has no reorder control either.

## The contract with the server

The website session owns this. Read `src/lib/opsManual/README.md` in the website repo, sections "Assignments", "Dashboard RPCs" and "Kiosk admin", and the migration `supabase/migrations/20261208140000_studio_ops_kiosk_assign.sql`. Do not edit that repo. Summary:

- Today the iPad's account (`time_clock` module only) is refused by every assignment function (`forbidden`) and cannot read `studio_ops_assignments` directly. It can only read today's resolved plan (`studio_ops_kiosk_plan`).
- After the migration, these answer for a caller holding `studio_ops` or `time_clock`, with the same checks for both:
  - `studio_ops_assign_list(p_slug, p_from, p_to)`: `{ ok, today, assignments: [row], days: { "YYYY-MM-DD": [item with done] }, coordinators: [{ id, name }] }`. At most 62 days; the iPad asks for one week.
  - `studio_ops_assign_library(p_slug)`: `{ ok, groups: [{ id, title, part, tasks: [{ id, text }] }] }`, the manual tasks that can be assigned.
  - `studio_ops_assign_save(p_slug, p_assignment)`: creates (no `id`) or replaces the whole row (with `id`). `p_assignment.if_updated_at` is the row's `updated_at` exactly as it was read; if the row has changed since, nothing is saved and the answer is `{ ok: false, reason: "changed", assignment }`.
  - `studio_ops_assign_delete(p_slug, p_id)`: fine when the row is already gone. Takes no stamp.
  - `studio_ops_assign_skip(p_slug, p_id, p_date, p_skip)`: leaves a repeating task out on one day, or brings it back.
  - `studio_ops_assign_override(p_slug, p_id, p_date, p_assignment)`: "change this repeating task on this day only". In one step it skips the day on the repeating row and creates a one-day row from `p_assignment` (`task_id` or `text`, `shift`, `at_time`, `note`, `employee_id`, optional `if_updated_at`).
- Send only the documented fields. An unknown key in `p_assignment` is refused (`bad-assignment`); the read-only keys of a row read back (`created_at`, `updated_at`, `updated_by_name`, `employee_name` and so on) are ignored. Send `if_updated_at` as the `updated_at` string exactly as received, never passed through a `Date`.
- `assign_override` is refused (`bad-assignment`) for a one-day row, a missing date, or a day the row does not apply on, which includes a day it already skips. To undo an override: `assign_delete` the one-day row, then `assign_skip(id, date, false)`.
- Status: LIVE on production since 2026-12-07. The website session checked it there as the kiosk account on the throwaway slug `studio-dev`, inside a transaction that was rolled back. An iPad that is offline, or an older build of the database, can still answer 404 or `forbidden`; the screen reads those as in the table below.
- Reasons to handle: `forbidden`, `badge-required`, `not-editor`, `no-manual`, `bad-range`, `bad-assignment`, `bad-task`, `bad-employee`, `not-found`, `changed`, `too-many`. HTTP 404 means the migration is not applied yet.
- Slug: `SupabaseConfig.studioOpsSlug` (`studio`). `studio-dev` is the throwaway test list.
- Checked 2026-12-07 in an in-memory Postgres with the kiosk account: list, save, stamp check, override, skip, delete and library all answer as documented. The library's groups arrive in the portal's "Pick from the manual" order (part, then the block's `order`, then position), so the iPad shows them exactly as returned, with no sorting of its own. Consecutive groups of the same part sit under one part heading, as on the website.

### Badge to save (Fez, 2026-12-07)

Fez asked that a change on the iPad need a badge scan to save, validated against a short list of named people, "with an option to give more people access over time".

The website session wrote the server side: migration `supabase/migrations/20261208160000_studio_ops_midshift_log_editors.sql`, README "Kiosk admin" parts "Badge to save", "iPad editors" and "Change log". Status: LIVE on production since 2026-12-07 (Fez approved). The website session checked it there as the kiosk account in a simulation that was rolled back. When the editor is built and checked, send the website session one line saying so: Fez asked it to tell him when things are ready to install on the iPad.

- The four writes take a last argument `p_badge` (text): `assign_save(p_slug, p_assignment, p_badge)`, `assign_delete(p_slug, p_id, p_badge)`, `assign_skip(p_slug, p_id, p_date, p_skip, p_badge)`, `assign_override(p_slug, p_id, p_date, p_assignment, p_badge)`. The iPad always sends the scanned badge's tag, the same string the clock-in uses (`RFIDTag.normalize`). The server trims it and compares it exactly.
- The iPad's account holds only `time_clock`, so without a good badge nothing is written: no badge or a blank one answers `badge-required`; a badge that is not on the editors list (or whose holder is inactive, deleted, or shares the tag with someone else) answers `not-editor`. The order is `forbidden`, then the badge, then everything as before.
- With a badge, the row's `updated_by_name` becomes the badge holder's full name, and the change log records them.
- `studio_ops_editor_check(p_slug, p_badge)`: `{ ok: true, id, name }` or `{ ok: false, reason: "forbidden" | "not-editor" }`. Writes nothing. Called the moment a badge is scanned. The write checks the badge again, so `not-editor` is still handled on save (someone can be taken off the list in between).
- `studio_ops_assign_history(p_slug, p_limit, p_before)`: `{ ok, entries: [{ id, at, by, via: "web" | "kiosk" | "system", action: "added" | "removed" | "changed" | "skipped" | "unskipped", title, dates, before, after }] }`, newest first, at most 200, page back with `p_before` set to the last `id`. "This day only" on a repeating task arrives as two entries (the one-day task added, the repeating one skipped).
- The editors list starts with two people and is managed in the admin portal (Shift Tasks), never on the iPad. The iPad keeps no copy of it and does not decide who may save.
- No fallback to the old calls. Against a database without this migration, `editor_check` answers HTTP 404 with PostgREST code `PGRST202` (function not found) and the screen is read only with the "not switched on yet" line. This way there is never a build that saves without a validated badge.
- Reads (`assign_list`, `assign_library`, `assign_history`) take no badge. Looking needs only the admin PIN, as now.

### "Just this day" or "every day", in stored terms

D is the day being looked at.

| The lead does this from day D | "Just D" | "Every day" |
|---|---|---|
| Adds a task (own words or from the manual) | `assign_save`: `repeat: once`, `on_date: D` | `assign_save`: `repeat: daily`. A third option, "Every Sunday" (the weekday of D), saves `repeat: weekly`, `weekdays: [that weekday]` |
| Changes a one-day task | `assign_save` with its `id` and `if_updated_at` | The same save with `repeat: daily` (or `weekly` for "Every Sunday") |
| Changes time, shift, person, note or words of a repeating task | `assign_override(id, D, fields)` | `assign_save` with its `id` and `if_updated_at` (every day it repeats, as on the website) |
| Removes a one-day task | `assign_delete` | Not offered |
| Removes a repeating task | `assign_skip(id, D, true)` | `assign_delete` |
| Brings a skipped task back | `assign_skip(id, D, false)` | Not offered |
| "All" on a manual group | One `once` save per task not yet on D | One `daily` save per task |
| "None" on a manual group | One-day rows deleted, repeating rows skipped on D | Every row deleted |

This is the website session's mapping, and a repeating task made here is stored exactly as the portal stores its own ("Every day" has no start date), so both sides describe it in the same words. One addition: when D is after today, a new repeating task gets `starts_on: D`, so it does not start showing before the day the lead was looking at.

A change to when a task repeats (Repeats, weekdays, From, Until) always applies to every day it repeats, so no question is asked. In the Repeating tab there is no day, so every change there applies to every day it repeats, and "Bring back" applies to the one date shown.

### How a change reaches the other side

- iPad to portal: the save goes straight to Supabase. The portal reads the list again every 15 seconds while it is in front and when its window comes back into view (website session's change), so the change shows there within seconds. The checklist on coordinators' phones reads the same rows.
- iPad to the rest of this app: after every successful save call `syncEngine.refreshShiftPlan(timeout: 5)`, so the idle panel, the clock-in list and the clock-out card show it at once instead of at the next 3 minute refresh.
- Portal to iPad admin screen:
  - On open: load the library and the week holding today, with a loading state.
  - While the screen is open with no sheet up and nothing saving: read the list again every 15 seconds, when the app comes back to the foreground, and when the lead taps Refresh. A small line says "Updated 2:41 PM".
  - While an editor or confirmation is up: no background reload replaces what the lead is looking at. The stamp catches a clash at save time.
  - After every save, successful or refused: read the list again.
- A clashing edit made in the portal meanwhile:
  - Save or override answers `changed`: nothing was saved. Read the list again and put the editor back on the task with the values from the answer's `assignment` (the row as it is now), under "This task was changed in the admin portal while you had it open. These are the latest values. Make your change again if it is still needed." The lead then reviews and confirms again. Never save over it and never offer to. For a one-tap action there is no editor to reopen: close the confirmation and show the same message with "The list shows the latest."
  - Every edit of an existing row sends `if_updated_at`, without exception.
  - `not-found`: "This task was removed in the admin portal in the meantime." and the list reloads.
  - Remove has no stamp on the server. Before a remove, read the list again and compare the row's `updated_at` with the one the lead saw; if it differs, treat it as `changed`.

### Offline and other "cannot edit" states

Editing needs a connection. Edits are never queued: a queued edit would land later on top of whatever the portal did in between, the server decides what is valid, and the confirmation promises the lead that the change shows in the portal.

| State | What the lead sees |
|---|---|
| Cloud Sync not set up | "Shift tasks need Cloud Sync." with a button to the Cloud Sync section |
| No connection, a list was loaded earlier | The last list, read only, under "No connection. This is the list as of 2:41 PM. Changes need the internet." It retries on its own when the connection returns |
| No connection, nothing loaded | For today, the kiosk's cached plan (`syncEngine.shiftPlan`) read only; otherwise "No connection" with Try again |
| The connection drops during a save | "The connection dropped while saving, so this iPad cannot tell if the change went through. Check the list when it is back, and make the change again if it is missing." No automatic retry |
| Several calls in one confirmation, one fails | Stop, read the list again, and say how far it got: "3 of 6 tasks were assigned. The list shows what was saved." |
| HTTP 404 with code `PGRST202` on the functions (key on the code, not on any 404) | "Shift task editing is not switched on yet. The website's database needs an update first." Read only as above |
| `forbidden` | "This iPad's account is not allowed to change shift tasks." |
| `not-editor` at the scan or at the save | "This badge cannot change the shift tasks. Nothing was saved. The list of people who can is kept in the admin portal, under Shift Tasks." The scan step stays up so another badge can be scanned |
| `badge-required` (should not happen, the iPad always sends one) | The same line as `not-editor`, and the scan step starts again |
| `no-manual` | "There is no operations manual in the database yet, so there is nothing to assign." |
| `too-many` | "There are 300 assigned tasks already. Remove some you no longer need first." |

## To build

### 1. A "Shift Tasks" section in the admin area

- `AdminSection` gains `shiftTasks` (title "Shift Tasks", icon `checklist`), listed after Timesheets. `AdminDashboardView.detail` gains one line: `AdminShiftTasksView()`. Those are the only changes to `AdminDashboardView.swift`.
- Admin look: `Theme` colours, `DashboardCard`, rounded system fonts, `Theme.goldInk` for text accents, `Theme.backgroundGradient` behind, content at most 1100 pt wide with 24 pt padding, like the other sections. Not the kiosk theme.
- Top of the screen: one line, "Assign what coordinators should focus on, for one day or on repeat. Changes here also show in the admin portal on the website.", a segmented control "By day" and "Repeating tasks (n)", and in the toolbar Refresh with the "Updated 2:41 PM" line.
- A banner when the slug is not `studio`: "You are editing test assignments (studio-dev), not the real ones."

### 2. By day

- Week strip card: previous week, "Dec 7 to 13", next week; seven day buttons (short weekday or "Today", the day number, the task count); "Back to this week" when another week is shown. Previous and next keep the weekday. Picking a day in another week loads that week.
- Day card: "Assigned for Sunday, Dec 7", the count ("4 tasks assigned", "Nothing assigned yet"), progress ("2 of 4 done so far today", "2 of 4 were done"), and on a past day "This day has passed, so its tasks can no longer be changed." with no editing controls.
  - Rows in the server's order under three small headings, shown only when they have rows: "Opening shift", "Every shift", "Closing shift".
  - Each row: the task, plus " · room" for a maintenance task; a second line of facts joined with " · " (time, "For Ana Rivera", the repeat in words, the note, "Done, Ana R. 9:12 AM" or "Not done yet"); an Edit button.
  - "Add your own task" button.
- "Pick from the manual" card (not on past days): the parts "Opening shift", "During the shift", "Maintenance", "This week", "Closing shift", each with the website's one-line hint; under each, its groups with "2 of 5", "All" and "None"; a checkbox per task; "assigned 2 times" when it is; the done line; "Options" on a ticked task; and for a repeating task skipped that day, "Skipped for this day only." with "Undo" and "Remove every day".
  - Ticks are collected, not saved one by one, because every save needs a badge scan. A tick, an untick, All or None only marks the task as "will be added" or "will be removed" on the screen. A bar then stays at the bottom of the card: "3 changes not saved yet", "Review changes" and "Discard". "Review changes" opens one confirmation that lists them ("Add 2 tasks, remove 1"), asks "Apply to" once for the whole set ("Just Sunday, Dec 7" or "Every day", as in the All and None rows of the table above), and takes one badge scan. Leaving the day, the week or the section with changes waiting asks "Discard 3 changes that are not saved?". Background refreshes keep the waiting marks; a waiting change whose task changed in the portal meanwhile is dropped with a line saying so. "Options", "Undo" and "Remove every day" still open their own confirmation.

### 3. Repeating tasks

- Groups "Every day", then each weekly pattern in weekday order ("Every Monday and Friday"). Each row: the task and room, the facts line (time, shift, person, repeat with "from Dec 8" and "until Dec 20", note), Edit, and "Skipped on" with one "Bring back Mon, Dec 7" button per skipped day from today on.
- A task whose manual task is gone reads "A task no longer in the manual" with "It is no longer in the manual, so coordinators do not see it." and Remove.
- Empty: "Nothing repeats yet. On the By day tab, tick a task or add your own, open its options, and pick Every week on or Every day."

### 4. The editor (a sheet)

One sheet for Add, Edit and Options, with every field of the website's editor:

- Task: a text field for the lead's own words (200 characters, "Like Refill the water station"); read only for a manual task.
- Repeats: "Just this day" ("Just one day" in the Repeating tab), "Every week on" with seven weekday buttons (starts with the weekday of D), "Every day". Under "Just this day": "Only on Sunday, Dec 7."
- From and Until (repeating only), each optional with Clear.
- Time, optional, with Clear.
- For: "Every shift", "Opening shift only", "Closing shift only". For a manual opening or closing task it is replaced by "Only the coordinator who opens sees it, because it is an opening task." (or closes, closing).
- Who: "Any coordinator", then the server's `coordinators` by name. A person no longer listed stays selectable under the row's `employee_name`, else "Someone no longer on the Time Clock".
- Note, optional, 80 characters ("Like use the blue cloths").
- Problems are shown next to the field and stop the save: "Write the task.", "Keep the task under 200 characters. It has 214.", "Keep the note to 80 characters. It has 91.", "Tick at least one day of the week.", "Until must be on or after From."
- Buttons: "Review change" (off until something changed and nothing is wrong), "Remove" (existing tasks), "Cancel".
- Unlike the website, nothing saves while the lead is still in the form. The whole change is saved once, after the confirmation.

### 5. The confirmation, before every save

Nothing is written without it. It is the second page of the editor sheet for edits, and a small sheet of its own for the collected ticks of "Pick from the manual" and for one-tap actions (Remove, Undo, Bring back, Remove every day).

- Title: "Save this change?"
- What will change, in plain words: "Add Refill the water station at 2:30 PM", "Remove Wipe the mirror", "Assign 6 tasks from Red room".
- The warning, always shown, with an icon: "This also changes the admin portal on the website. Coordinators will see it on their phones and on this iPad."
- "Apply to", when there is a real choice (see the table above): large options, for example "Just Sunday, Dec 7", "Every Sunday" and "Every day" for a new task, or "Just Sunday, Dec 7" and "Every day it repeats (every Monday and Friday)" for a repeating one. None is chosen in advance, and "Save change" stays off until the lead picks one. When the lead already set Repeats in the editor to a weekly pattern or every day, there is no question, only a sentence: "Repeats every Monday and Friday."
- When there is no choice, one sentence instead: "This applies to Sunday, Dec 7 only.", "This applies to every day it repeats.", or "This brings it back for Sunday, Dec 7 only."
- When a repeating task that is already ticked that day is changed for "Just" that day: "It is already ticked for this day. The changed copy will show as not done."
- Buttons: "Save change" and "Go back". "Save change" does not save yet. It opens the badge step below.

#### The badge step, the last step of every save

- Shown in the same sheet after "Save change": a badge icon, "Scan your badge to save", "Only people on the editors list can change the shift tasks.", the reader's state ("Reader ready" or "Tap to reconnect reader"), and "Go back". Nothing else on the page takes typing.
- The scan uses the existing `HiddenRFIDField` and `RFIDTag.normalize`, exactly as the clock-in does. An empty read is ignored.
- On a scan: call `editor_check`. While it runs: "Checking badge". Refused: the `not-editor` line from the table above, and the step waits for another badge. Accepted: "Saving as Paloma Reyes" (the name the server returns), then the write or writes go out with that badge.
- One scan covers every call of that one confirmation (the two halves of "just this day" are one call anyway; All and None on a manual group are several). The tag is held in memory only until the sheet closes, whether it saved, failed or was cancelled. It is never stored, logged, shown on screen, or reused for the next change.
- While saving, the buttons are off and a spinner shows. On success the sheet closes and a short line confirms: "Saved as Paloma Reyes. The admin portal shows it too."
- `changed`, `not-found` and a dropped connection behave as described above. After any of them the next attempt needs a new scan.
- Each call checks the badge again. If `not-editor` comes back partway through several calls, the earlier ones stay saved: stop, read the list again, and say so as a partial save ("3 of 6 tasks were assigned before this badge was taken off the list. The list shows what was saved."), never "nothing was saved".
- No connection at the scan: "No connection, so the badge cannot be checked. Changes need the internet." Nothing is decided on the iPad alone.

### 6. Recent changes (built last; the first thing to drop if time is short)

- A third choice in the segmented control: "Recent changes". Read only.
- The newest 50 entries of `assign_history`, with "Show older" paging back by `p_before`.
- One row per entry: who, what, and when, in plain words: "Paloma Reyes added Refill the water station", "Iris Montoya took Wipe the mirror off Sunday, Dec 7", "Paloma Reyes changed Count the till"; under it the time ("Today 2:41 PM", "Dec 6, 9:05 AM") and "on the time clock iPad" (`kiosk`, which means a badge confirmed it), "in the admin portal" (`web`) or "by the system" (`system`). No before and after detail in the first build.
- `by` is the badge holder's full name when a badge confirmed the change, else the account's name, which can be an email address: show "An admin account" for an email. `by` missing (a script, `via` is `system`): "An automatic update".
- It reads when the tab is opened, on Refresh, and after a save.

### 7. Demo mode (DEBUG only, no network)

- Launch argument `-shiftTasksAdminDemo <mode>`, read with `UserDefaults.standard.string(forKey: "shiftTasksAdminDemo")`, compiled only under `#if DEBUG`. Modes: `basic`, `conflict` (the next save answers `changed`), `offline` (calls fail after the first load), `notready` (calls answer 404).
- In this mode the Shift Tasks section talks to an in-memory stand-in instead of Supabase, the admin area opens straight on Shift Tasks, and a banner says "Demo data. Nothing here is saved." Use it with the existing `-seedDemoRoster -openAdminPIN` (and the sister spec's `-shiftTasksDemo` so the rest of the app is offline too).
- Invented content only: about twelve manual tasks in four parts (one maintenance group with a room name), and about nine assignments covering one-day, daily and weekly, one with a time, one with a note, one for a demo coordinator, one closing, one skipped today, one whose manual task is gone, three already done by invented short names such as "Ana R.".
- The stand-in follows the server's rules closely enough to click through every flow: validation, the day's order, skip, override, the 300 cap, the stamp check, the badge check and the change log.
- Badges in demo mode: two invented editors and one invented person who is not an editor. Because the simulator has no reader, the badge step shows two DEBUG-only buttons in demo mode, "Demo: scan an editor's badge" and "Demo: scan another badge". They exist only under `#if DEBUG` and only in demo mode.

### Shared details

- New files only, so the sister session's files are not disturbed:
  - `Services/ShiftTaskAdmin.swift`: the models (`ShiftAssignment` keeping `updated_at` as the raw string it arrived as, the day item, library group, coordinator choice) and every rule as pure functions with no SwiftUI: lenient decoding, week and day helpers, `appliesOn`, `skippedOn`, `tickedOn`, the wording (`describeRepeat`, facts line, done line, progress, counts, week label), the library's part labels and hints, the form (`formFrom`, `switchRepeat`, `toggleWeekday`, `formProblems`, `formToAssignment`), the Repeating tab's groups, and the change planner: from "what the lead did" and "just this day or every day" to the confirmation's wording, whether to ask, and the list of server calls.
  - `Services/ShiftTaskAdminBackend.swift`: a small protocol (list, library, history, editor check, and save, delete, skip, override, each write taking the badge), the live version on `SupabaseAPI.rpc` with a 12 second limit per call, and the DEBUG stand-in. The function names live here, not in `SyncWireTypes.swift`.
  - `Services/ShiftTaskAdminModel.swift`: the screen's state (`@Observable`, main actor): loading, the week, the selected day, the open editor, the pending confirmation, saving, banners, the refresh timer. No views in it, so the self-test can drive it against the stand-in.
  - `Views/Admin/AdminShiftTasksView.swift` plus one file each for the week strip, the day card, the library card, the repeating list, the editor sheet and the confirmation.
- Small hooks into existing files: `AdminDashboardView.swift` (the section), `Services/SyncSelfTest.swift` (new cases), and wherever `-openAdminPIN` is handled (the demo argument). Keep every line of the sister session's and Fez's uncommitted changes.
- Names and privacy: the Who list and "For Ana Rivera" use the names the admin Roster already shows. "Done by" names arrive already shortened ("Ana R."). No badge tag, PIN or email anywhere on screen or in logs. The only names shown for a change are the one `editor_check` returns and the `by` of the change log; a `by` that looks like an email address is shown as "An admin account".
- Text from the manual and from leads is shown as plain text.
- Copy: sentence case, plain English, no em-dashes in copy or comments. Use the website's words wherever a control is the same.
- Touch targets at least 44 pt. Both iPad orientations: with the sidebar pinned in landscape the content is about 880 pt wide, in portrait 820 pt. The keyboard must not cover the field being typed in.
- Self-test cases to add (`-runSyncSelfTest`): decoding a list, a library, the editor check, the change log and each refusal; that every write carries the badge and none goes out without one; `not-editor` at the scan and at the save writes nothing and keeps the step open; the badge is gone once the sheet closes; `appliesOn` for once, daily, weekly, bounds and skips; week helpers across a month and a year end; `describeRepeat` and the facts line; `formProblems` and `formToAssignment` for each repeat; the planner for every row of the "just this day or every day" table, including All and None on a mixed group; whether the question is asked; the model against the stand-in: add, edit, override, remove, bring back, `changed` reloads and reopens the editor on the latest values, a dropped connection saves nothing and says so, a partial "All" reports how far it got, past days offer no edits.

## Done means

1. The screens are checked in demo mode in the simulator, with dummy data only.
2. Build ends in `** BUILD SUCCEEDED **` with no new warnings in the new files:
   `xcodebuild -project "LSP Time Clock.xcodeproj" -scheme "LSP Time Clock" -sdk iphonesimulator -configuration Debug -jobs 2 build CODE_SIGNING_ALLOWED=NO`
3. The self-test passes (`-runSyncSelfTest`), including the new cases.
4. On the "LSP Kiosk iPad" simulator with `-shiftTasksAdminDemo`, screenshots of: By day (landscape and portrait), a past day, Pick from the manual with a skipped task, the editor for an own task and for a manual opening task, the confirmation with the question and without it, the Repeating tab, the `changed` notice, the offline state, the "not switched on yet" state. Each checked for overlap, cut-off text and legibility. The simulator is closed afterwards. The screenshots, demo data only, are kept in `docs/guide-screenshots/` (numbered from 21, after the kiosk session's 01 to 15) for the guides Fez wants (at least: the list for a day, the editor, the confirmation with the website warning, the "just this day or every day" question), and the website session is told the path.
5. A short note for Fez: what changed, how to try it, and what waits on him.

## Rules

- Phase 2 (the Swift work) starts only when the sister session says the checkout and the build slot are free. Until then: no `.swift` file under `LSP Time Clock/`, no `xcodebuild`, no simulator, no subagent.
- Work in this checkout on `main`, uncommitted. No commit, push, branch switch or stash without Fez's word. Do not touch `.claude/worktrees/`.
- One `xcodebuild` at a time (`-jobs 2`), one simulator, one subagent at a time, across all sessions. Fable plans, orchestrates and does the QA; Opus subagents implement; Sonnet subagents review.
- Testing (Fez, 2026-12-07): only in the simulator with dummy data, which means the demo mode and the self-test. No live run, no sign-in on the simulator, no call to the production project from a test, and nothing for Fez to do on the iPad.
- Never launch the user's real Chrome app for automation.
- The website repo is read only for this work. It and the Supabase project belong to the website session (`local_06c827cd-fc4c-40bc-a7a7-d7f823ce2489`) and to Fez; ask that session directly for a field, shape or reason code. No SwiftData copy of the assignments: the database is the copy of record, and the last list is kept in memory for display only. Applying the migration, deploying the website and installing on the studio iPad (after backing up its data) are Fez's steps.

## Out of scope

- Editing the operations manual itself, and the portal's "Shift Checklists" view (sign-offs, follow-through).
- Ticking tasks for coordinators from the admin area. Ticks happen on phones or at clock-out.
- Reordering tasks. The website has no such control; the order is worked out by the server.
- Queued offline edits, and live push to the iPad. It reads on a timer instead.
- Managing the editors list on the iPad. It is kept in the admin portal.
