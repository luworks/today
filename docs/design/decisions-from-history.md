# Reading Today's decisions

Baseline `39ef778f5`, December 2026. The repository already contained a [product philosophy](../../PRODUCT_PHILOSOPHY.md) from #453. Its strongest idea was restraint. The revision adds a reason to spend complexity when restraint alone would leave the person doing the planning.

## Evidence and limits

The review followed the Today root `714e17f3f` through main, the 418 pull request heads advertised by the remote and locally retained descendants. This yielded 4,580 distinct Today commits including work in progress and rebases. Main contained 1,193 commits, 417 on the first-parent path. The review scanned messages and changed paths across this set and examined selected patches, tests and decision notes in depth. Unrelated local histories were excluded. These counts describe coverage, not votes. A later explicit correction carries more weight than ten attempts at an earlier design.

| Decisions on main | What survived | What to try to disprove |
| --- | --- | --- |
| The calendar and conversation prototype `714e17f3f`, native capture `bccf864bb`, live data `cffc5ef12`, two-way Reminders `9401422d3` | Users can speak and manipulate the same things directly. | Turn off connectivity. Can I still add a reminder to the list in front of me? |
| Habits shipped in `b63fe36e9` and left in `6145c1193`. Review Today and Returned to Today left in #144 and #148. Health became a quiet list in #371. | Signal belongs next to the decision it informs. Optional facts need no daily ritual. | Can I get through the day without dismissing any generated advice? |
| Early planning `2836a8915`, repair `b38fe1226`, removal `10de5cc0b` (#153), schema retirement #292, free-time suggestions #392 | A task moved to tomorrow once stayed on today through an obsolete second date. Keep one deadline. Let an opening be a question. | Close a trial plan, sync and relaunch. Has a single date, ring or widget moved? |
| #214 and #231–234 iterated on a common editor. #238 restored direct capture. #440 routed it into Ask. #458 restored direct capture again. | Familiar paths matter even where they overlap. | Can Quick Add and Ask coexist without making a known action slower? |
| #272 removed Settle. #295 explicitly corrected that interpretation. #337, #339 and #341 extended today's choice to Lock Screen, widgets and Siri. | Attention is personal and temporary. Occupancy is a calendar fact. | Settle a meeting and an open reminder. The meeting must still consume time. The reminder should stay out of today's suggestions. |
| #260 made action policy explicit. #299 added direct application. #335 preserved a preview preference. #434 preserved rough windows and editable proposals. | A clear instruction and a question deserve different behavior. Precision belongs to the person. | Ask whether a move is possible. Inspect the source. Then give an explicit time and verify the receipt and Undo. |
| #275, #321 and finally #379 changed the meaning of a past day. | An observed plan and an actual action have different evidence. [The recorded-action decision](../../tests/qa/evidence/past-day-actions-20261111.md) supersedes the earlier reconstruction. | Delete a meeting after its start. The deletion can be recorded. Attendance remains unknown. |
| #324, #331, #388, #432 and #436–439 tried multiple subdivisions. #448 and #451 consolidated navigation. #458 made the ribbon optional. | A single chronological list is the stable default. Richer navigation has to earn its rendering cost. | With the ribbon off, scroll, undo and change lenses. No phantom height or loss of position. |
| #376, #421–424, #427–428, #435 and #452–453 repeatedly protected gesture ownership, caches, row geometry and tactile feedback. | Latency and spatial stability determine whether direct manipulation is trustworthy. | Does browsing a month or dragging a row trigger full-range planning work? |

## Product audit at the baseline

- **Day, Calendar and Ask.** Day subtracted a reminder's stored length after its deadline, including the default 25 minutes. Week showed a point and Ask used calendar spans. Day's conclusion considered the first known length even when several reminders competed. EventKit availability was lost on import. Find Time addresses these inconsistencies and makes a trial order inspectable.
- **Capture and lists.** Users could benefit from an estimate without a straightforward way to supply it in the reminder editor. Keep it in details. A trial in Find Time costs no save. A saved estimate stays local.
- **Clock, Activity and external surfaces.** Keep actual timers, alarms, recorded actions and the existing shared Settle identities. No trial should reach a widget, a notification or a calendar. Give a timer its own explicit start and never interpret its end as completion.
- **Health, travel and outside agents.** These can constrain a real decision. The product has no reliable permission to infer availability from sleep or agent status. The current preview uses calendar openings, with no travel, dependency, place or energy model. Leave those judgments visible to the person.

The new idea is a hypothesis. Measure whether people can identify a conflict, change the order and return to work without repairing their calendar. A logic suite can verify the arithmetic. It cannot establish that somebody found this useful.
