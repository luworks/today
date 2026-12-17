# Today Focus (Settle)

## What it is

Settle hides one item from **that day's** timeline without changing it. It never completes a reminder, changes a date,
moves or cancels a meeting, changes an alarm or notification, or writes EventKit. Settled items sit in the
final `Settled (N)` section at the bottom of that day's timeline. It starts collapsed and expands in place, with Unsettle,
Ask AI (#241), Open and Delete. AI has no Settle capability. Settings → Today → "Show Settle"
(`today.setting.showSettle`, default on) hides the action and the section.

Settle applies to the device's current day and future days, scoped to the selected day (`SettleGate.applies(to:now:calendar:)`
in TodayCore). `DayAgenda` uses it for the swipe and long-press action, the Settled section, the store error line and
the hiding of settled rows. A past day offers no Settle, has no Settled section and shows every row exactly as
`DayHistory` rebuilds it. A choice belongs to the local day it was made on, stays on that day when that day arrives,
and ends when that day finishes; the day after, the item is a normal row again, with no "returned" history.

The Lock Screen Up Next card, every Next Up widget and Siri's What's Next Today leave out what is settled on each day
in the snapshot, through the same identities and state as the timeline (`WidgetFeed.itemsAndSettled`,
`NextItems.removingSettled`). A settled item is off that day in the snapshot,
including a "Now" row, takes no slot and is not counted in "+N". The widget reads Apple Calendar itself, so the snapshot
also lists the settled occurrences (`settledEvents`) and `NextItems.merge` drops their live copies. Every change or Undo
recomputes the card and reloads the widgets together (`TodayFocus.onChange`). Turning Show Settle off keeps the rows
hidden, so it does not bring them back on the card, the widgets or in Siri either.

Hidden meetings still count as busy time for free gaps and suggestions. Individual overdue reminders can be settled
on today (the owner's explicit exception to "overdue stays visible"); the "N overdue" count leaves them out.

## Data

`TodayFocus` (module One) owns the decisions; `TodayFocusStore` (TodayData) is a typed, versioned (`1`) JSON overlay
written atomically next to the Activity store: `Application Support/Activity/activity.focus-v1.json` (an isolated UI
disk store uses `<store-name>.activity.focus-v1.json`). It holds only source identities (provider, account, calendar,
item, occurrence), the state, the change time, the agenda day and its time zone, and an optional opaque local anchor;
no title, note or other content. Corrupt or newer files fail without being replaced. Activity pause, category
switches, Clear, retention and export do not touch it. Delete All Data clears it first and keeps all local data if
that fails; it never writes Apple sources.

Identities come from EventKit objects (`focusIdentity`, `cachedFocusIdentity`; `CalendarSync.hydrateFocus` imports
the snapshots needed to show Settled Calendar items without opening EventKit on the main thread), never from titles.
Local items use their encoded persistent ID. Repeating events use the occurrence date; repeating reminders use the
current due occurrence, so the next one stays active. A changed or unavailable source never inherits a choice or
synthesizes content; an orphan choice can only be cleared ("Clear choice").

Every Settle and Unsettle is recorded in Activity (`LedgerAction.settled` / `restored`); Activity offers no Undo for
them (the toast Undo and Unsettle are the way back). An older `snoozed` record no longer hides anything.

## Tests

- `SettleGateTests`, `TodayFocusStoreTests` (with `tests/fixtures/settle-day-boundary.json`): the day gate, disk,
  version and failure handling, DST day boundaries.
- `TodayFocusIntegrationTests`: production adapters, hydration, rendering without native lookups, Delete All Data.
