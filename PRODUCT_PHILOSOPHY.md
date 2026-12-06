# Today — Product Design Philosophy

> Distilled from Today's design decisions, user-driven pivots, and 450+ pull requests (Oct–Dec 2026).  
> Hard product constraints live in [CLAUDE.md](CLAUDE.md); interaction tokens live in [interaction-motion-haptics.md](docs/design/interaction-motion-haptics.md). This document defines **why** Today looks, feels, and behaves the way it does — and serves as the decision rubric for every future change.

---

## Core Thesis

**Today is one calm, fast, AI-native instrument for your time on iPhone.**  
It brings calendar, reminders, alarms, timers, world clock, and a quiet health glance into a single native surface — without trapping your data, lecturing you, or fighting iOS.

- **Roadmap: Aggregate → Optimize → Surpass.**  
  First match Apple Calendar, Apple Reminders, and Apple Clock in reliability, gestures, and data fidelity. Then strip away friction with AI and unified flows. Only surpass Apple's screens where parity is already proven and the gain is unmistakable.
- **Data stays yours and local.**  
  Apple Calendar and Apple Reminders are the live source of truth (EventKit, Apple wins on conflict). Real alarms use AlarmKit. Health is read-only and never written to disk. The Activity SQLite ledger stays on-device. Deleting all Today data never touches Apple Calendar or Apple Reminders.
- **Style:** Notion / Linear / ChatGPT mobile meets Apple native craft — calm, dense, monochrome with one accent, adaptive system semantic colors, Liquid Glass chrome, and Dynamic Type.

---

## 1. Radical Subtraction & Earned Pixels

Every screen, section, line of text, mark, animation, confirmation dialog, and Settings toggle must earn its existence. When a concept adds cognitive load or duplicates another path, **delete it completely** (including models, settings, and dead code) rather than hiding it behind a preference.

### Rules
- **One mental model per concept.** A reminder has one date (`due`). Finished items on today disappear at once; overdue items stay visible in red and are never silently moved. `Settle` exists strictly on today as a local focus hide that leaves Apple sources untouched and resets at midnight.
- **No confirmation dialogs for reversible actions.** Deleting a reminder, alarm, or one-off attendee-free event happens immediately with an Undo toast (and 30-day Activity Undo). Only ask for confirmation when Undo cannot recall what leaves the phone (events with attendees, whole repeating series, Apple-synced list deletion).
- **No Edit buttons or Edit modes anywhere.** Manipulation is direct: tap the circle to complete, swipe left for unified trailing actions (`RowActions`), long-press for contextual actions, press-hold-drag to reorder or reschedule.
- **Every visual mark must tell you something you did not already know.** In Year view, tapping a marked day must explain why it is marked. If a mark requires a paragraph to explain or lights up 80% of the year, cut it.
- **Settings earn their keep.** Add a preference only when it visibly changes what the user sees or how the app acts, always defaulting to the proven behavior. Never keep a setting that contradicts a product principle (e.g., hiding overdue items).

### What Today Tried and Deliberately Killed (Do Not Reintroduce)
| Retired Feature / Pattern | Why It Was Cut |
| --- | --- |
| **Habits** (tab, chips, streaks, SwiftData model) | Outside the core planner; streaks add guilt and chrome. |
| **Separate `plannedStart` on reminders** | Two dates per reminder created perpetual confusion; `due` is the single truth. |
| **Due-style nag-until-done alarms** | Cluttered Alarms and violated "stopping an alarm ≠ finishing a task". |
| **Today Snooze & "Returned to Today"** | Overlapped with `Settle` and notification/alarm snooze; four ways to "ignore for now" was three too many. |
| **Morning / Noon / Afternoon / Evening day-part cards** | Tested 4 parts, 3 parts, soft cards, and collapsible disclosures; a single flat time-ordered list is clearer, faster to scan, and keeps ribbon/drag physics seamless. |
| **Unified custom create composer** (tried 9 rounds) | Fought Apple muscle memory; replaced with Apple's native event editor, inline reminder rows, and Ask's keyboard-attached quick panel (`AskQuickPanel`). |
| **Top navigation bar & bottom tab bar** | Replaced by one page with top lens pills (`Day · Week · Month · Year` + `+`), Reminders in the sidebar, Clock as a sheet, and a minimal floating Liquid Glass dock (`Ask or add…` + `Today`). |
| **Tomorrow disclosure, "Back to today" row, duplicate date header, Review Today** | Redundant chrome once the week strip, shared lens day, and dock `Today` circle existed. |
| **Year rainbow heat, weekend tint, birthday/deadline dots** | Saturated 89% of the year into meaningless peach; replaced by 4 high-signal marks (holidays, multi-day bands, personal top-10% busy tint, today circle). |
| **Big Health metric cards, step-goal rings, AI health coaching** | 3 metrics filled two screens and felt judgmental; replaced with one quiet factual list, 3 watch-free defaults (steps, sleep, weight), and 7-day sparklines. |
| **Empty-chat AI suggestion chips** | Felt noisy and prescriptive; replaced by one calm, rule-built head-butler greeting line. |

---

## 2. Apple-First Parity, Targeted Surpassing

Copy Apple's native controls, editors, and system conventions wherever they already feel right — then surpass Apple cleanly in the exact places where Apple fragments the user's day.

### Stay Native
- **Apple's own editors and sheets:** `EKEventEditViewController` for editing/creating Apple Calendar events; Apple Reminders smart-list pills + inline New Reminder; Apple Clock's Timers and Stopwatch; native context menus, sheets, and Liquid Glass (`glassEffect`).
- **System colors & typography:** Adaptive semantic colors (`Color(.label)`, `Color(.systemBackground)`, etc.); white text only on colored fills; single accent color; `monospacedDigit()` for every live clock, count, and timestamp; Dynamic Type throughout (capping only fixed navigation chrome at `.xxxLarge`).
- **Standard gestures:** Tap circle to complete; trailing swipe (red Delete rightmost, full swipe deletes with Undo); shake to undo; pull down sheet to dismiss; system back edge always wins.

### Where Today Intentionally Surpasses Apple
- **One page, shared date lenses:** Day, Week, Month, and Year share one selected day. The Month grid folds smoothly into the exact week strip used on Day (`MonthCalendar` / `MonthFold`).
- **Today Time Ribbon (`DayRibbon`):** A 38 pt whole-day visual overview that doubles as a tactile scrollbar with a live viewport lens, detent ticks, and a `Now` chip.
- **Same-day hold-to-drag rescheduling (`TimelineHoldDrag`):** Hold 0.35 s to lift a row, slide to place it with a live accent time pill while neighbors step aside; preserves event duration, supports repeating-reminder split-occurrence, commits to EventKit/AlarmKit, and provides exact Undo.
- **Gap Fit & Quiet Deadline Awareness:** Tappable `Free` rows and a single quiet deadline line surface unscheduled reminders that actually fit the opening (honoring stated durations, never placing past deadlines).
- **World Clock (Overlap-inspired):** Time-of-day color bands (indigo night, blue dawn/dusk, green working hours 09:00–18:00), minute-precise silent horizontal scrub with inertia, and an overlap wave view.
- **Speed-aware Alarm Wheel (`TimeWheelPicker`):** 5-minute rows by default (00, 05 … 55) for fast daily setting; preserves every-minute rows with speed-compressed spacing only when editing an existing non-5-minute alarm so opening never shifts its time.
- **Contextual Second Time Zone:** Displayed quietly beneath local time *only* when that instant falls in the remote city's 08:00–20:00 working hours.

---

## 3. Spatial Architecture & Information Density

Today favors **high signal density with visual calm** — compact rows, restrained chrome, and generous clarity without wasted vertical air.

- **Chrome stays out of the way.** No top bar, no tab bar. The screen opens directly under the status bar to lens pills (`Day · Week · Month · Year`) with `+` at the trailing edge. The bottom dock holds only two floating Liquid Glass elements: the `Ask or add…` capsule and the `Today` circle (bearing a dot only when viewing another lens or another day).
- **One continuous spatial grammar.** Rightward swipe *anywhere* opens the sidebar (ChatGPT/Claude feel: Search, Reminders, Clock, Activity, grouped AI chats, New chat, Settings). Pulling down from the top of Today or Week opens Ask AI directly with the keyboard up.
- **Compact, scannable rows.**
  - Planner rows fit in a 44 pt rhythm at standard text sizes and cap at **at most two lines** (title + detail share one line when they fit; otherwise one line each; title alone may wrap to two lines).
  - `Now` on Today is a **zero-height thin red line** with a small time capsule — never a tall row.
  - Today's timeline is **one flat time-ordered list** starting at the top (nothing auto-scrolls unexpectedly).
  - Past days are dimmed quietly (no weekend tint); past days rebuild what was actually completed/stopped from the Activity ledger.
- **Visual hierarchy by restraint.** Use typography weight, tabular digits, opacity, and subtle fills before adding borders, icons, or color. Color carries meaning: red for `Now` / overdue / destructive delete / holidays; calendar color for event identity; pink heart for Health; one app accent for focus; green for working hours and completion checks.

---

## 4. Tactile Craft: Gestures, Motion & Haptics

> **"浏览要安静，拨动要有刻度，提交要可信。"**  
> *Browsing is quiet. Scrubbing has crisp detents. Committing is trustworthy.*

Inspired by mechanical horology (Rolex Submariner's clear zero-point bezel, GMT-Master II's independent local jump, Patek Philippe's crisp chronograph actuation, Grand Seiko Spring Drive's silent continuous sweep), Apple Watch's Digital Crown, Fantastical, and Things.

### Core Laws
1. **Follow the finger from pixel 1.** Gestures must respond continuously and be interruptible mid-flight (stopping, reversing, or catching a settling animation immediately hands control back to the finger). Prefer transform-only drag physics (`MonthFold`, `DrawerPan`, week strip paging) over layout thrashing.
2. **Strict gesture ownership — zero fighting.**
   - System navigation edges and system controls win first.
   - Left edge always opens the sidebar; elsewhere, horizontal scrollers that can still move right (week strip, Week grid) and the time ribbon keep their swipe.
   - Vertical scroll beats an un-armed hold; once held (0.35 s), movement enters timeline drag while stillness opens the context menu.
   - Pull-to-ask requires active finger tracking at the top boundary — deceleration bounces never arm it.
3. **One haptic owner per user action.**
   - All custom haptics flow through `InteractionFeedback` (`selection`, `detent`, `settle`, `lift`, `arm`, `welcome`, `commitSucceeded`, `commitFailed`).
   - **Never double-fire.** Plain button presses (`PressScale`) provide immediate visual scale/highlight only — they must not emit an impact haptic that collides with a parent switcher's `selection` tick or a commit confirmation.
   - **Keep browsing silent.** Scrolling, countdown ticking, stopwatch redraws, AI streaming text, World Clock scrubbing, initialization, repeated selections, and cancellations produce zero haptics.
   - **Coalesce rapid detents** (≥45–60 ms minimum interval) so fast gestures never queue a buzz.
   - **Bind success feedback to real commits**, never to optimistic view state alone.
4. **Full accessibility parity.**
   - Every custom gesture has a visible button or VoiceOver equivalent (`Open menu`, bottom Ask field for pull-to-ask, adjustable ribbon hours, Move Up/Down menus for drag reorder).
   - Minimum 44 × 44 pt tap targets everywhere, even when the visible capsule is 34 pt.
   - **Reduce Motion** removes travel, scaling, breathing, and glow sweeps — replacing them with instant state or clean fades while keeping clarity and haptics intact.

---

## 5. Head-Butler AI: Action-First, Always Undoable, Never Overstepping

Today's AI is a **composed, understated head butler** — warm yet restrained, concise, factual, never cute, never lecturing, never presumptuous.

- **Zero-latency invocation.** The next empty Chat is prebuilt hidden ahead of time and the keyboard is warmed at launch. Tapping the dock field or pulling down reveals Chat with the editor focused on the very next frame. A rule-built, read-only butler greeting summarizes the day without waiting for a network call.
- **Structured speed meets natural language.** Selecting Reminder / Event / Alarm in Ask opens `AskQuickPanel` directly above the keyboard (date bar, preset times, ± nudges, duration/repeat) where typing and tapping stay in sync and the last action wins — working offline on-device with zero model latency.
- **Clear request → Apply directly + exact Undo.** When the user clearly asks for a reversible personal action (`ActionPolicy.asksForAction`), Today executes it immediately after the reply, confirms in the past tense only after the real local/EventKit/AlarmKit write succeeds, and provides exact Undo (and Open). Failed writes preserve a recoverable draft. Users who prefer manual approval can switch Settings → AI → AI Changes to *Preview First*.
- **Hard consequence gates never bend.**
  - Any edit/move/delete affecting **events with attendees** or a **whole repeating series** always stops at a preview card (`ChangeCard`) naming the exact real-world consequence and waits for explicit Apply.
  - Questions, casual remarks, reported speech, and requests missing essential details (time for an alarm, day for an event, ambiguous target) **never guess and never write**.
  - **No background autonomy.** Meetings never move on their own. Notes never become tasks unless the user taps *Make a task*.
- **The Activity Ledger is the foundation of trust.** Every mutation — by You, Today AI, Siri, Share, or Apple sync — is appended to the local SQLite ledger with actor, before → after diff, and 30-day undo snapshots.

---

## 6. Obsessive Performance, Scroll Stability & Truthful Engineering

Speed is not an optimization phase; it is part of the product's calm feeling.

- **Protect the scroll loop.** Scroll offset changes must never re-render agenda rows, static ribbon artwork, Month calendar data, or pull-to-ask chrome when outside the overscroll zone.
- **Zero mid-scroll geometry jumps.** Overlays like continuation footers (`N more today`) and Undo toasts must never resize a `List` frame or shift content under the finger. Mutations (Complete, Settle, Delete, Undo) preserve the user's scroll anchor.
- **Offload heavy work; keep `TodayCore` pure.** EventKit queries, Year layout computation, Search formatting, and SQLite reads stay off the main thread. Pure rules, time math, layout geometry, and policies live in Foundation-only `TodayCore` / `TodayShared` so they remain fast, deterministic, and unit-tested.
- **Truth over green checkmarks.** Never weaken assertions to pass a test, never ship speculative performance changes that regress real metrics, never fake data, and keep tests fast and deterministic (zero real-time sleeps).

---

## Self-Evolution Audit Rubric

Before making any improvement to Today, verify it against these five questions:

1. **Does it increase calm or reduce friction?** Fewer taps, less visual noise, clearer hierarchy, or tighter alignment with Apple/Today patterns — never gratuitous features or chrome.
2. **Does it preserve every hard constraint in `CLAUDE.md`?** (Direct-apply + Undo, attendee/series gates, one date per reminder, fixed meetings, overdue visibility, local-first truth.)
3. **Does every gesture feel immediate, interruptible, and singly owned?** Zero fighting between pan/scroll/hold/swipe; zero double-fired haptics; crisp Reduce Motion and VoiceOver parity.
4. **Is the hot path measurably cleaner and jitter-free?** No redundant allocations, formatters, layout passes, view invalidations, or main-thread stalls during scroll, typing, or transitions.
5. **Is the change minimal, native, and covered by deterministic tests?** Pure logic extracted to `TodayCore` with unit tests; clean Swift 6 concurrency; passes `./dev format --check`, `./dev lint`, and CI (`checks` + `today-required`).
