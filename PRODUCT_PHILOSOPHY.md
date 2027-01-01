# Today

**Give people control of the next hour without losing sight of the promises they made for the month.**

Imagine someone with four lists, two agents working in parallel, a fixed call in an hour and a proposal due tonight. An agent finishes early. Reviewing its work takes thirty minutes. The proposal needs forty-five. The most useful thing Today can say is what taking the review now would displace.

A full calendar can be a bad plan. An empty hour can be a good decision.

## The hour belongs to the person

At 9:10 I have until 10. At 9:12 a call comes in. It is a small interruption only if I can still keep my promises. I want the names of the things that would slip, while I still have a choice. At 9:42 I want to return to the work without rebuilding the plan. At 10:00 I want the meeting to start on time, even if I never touched Today.

**Every hour deserves a fresh decision.** The calendar tells me when I am expected. My lists tell me what I owe. Only I know whether I have the energy, attention or desire to work. That is why “my calendar has a gap” and “I have thirty minutes” are different starting points. The first should show the next hard boundary. The second should take my word for it and help me choose from every list.

**Make changing my mind cheaper than defending a bad plan.** Let me spend thirty minutes twice in separate experiments and once in a real plan. Show the difference by name. A task that was already impossible must never be blamed on the interruption. When I return, preserve the thread of my work without inferring that a timer finishing means I finished.

**Tomorrow can need time today.** A one-hour review due at 8:30 tomorrow cannot wait for an 8:00 start. Surface that conflict while I can act. When I try a break, hold its end still as the clock moves. Show me which promise the break would displace and let me get the original plan back in one tap.

**Show the choice that is still open.** At six, a chapter that needs two hours cannot fit before dinner. Starting the address check by 6:15 still leaves an hour to review tomorrow’s handoff. Put the last useful start in view. Keep the chapter visible for a different decision. If the two tasks genuinely compete, name the conflict and let me choose.

**Silence is a successful outcome.** If the hour is mine, I can leave it empty. A decision to rest needs no task, no explanation and no follow-up notification.

## Whom we build for

People who have more possible work than time. They already know how to use a calendar. They switch between commitments to other people, their own flexible work and work they have handed off. Their expensive mistake is having to reconstruct the whole day whenever one thing changes.

The original roadmap still works. **Aggregate** gives a single reliable view. **Optimize** removes the effort of capturing, finding and changing something. **Surpass** means answering a question the separate tools leave to the person. *Can I still do what I promised if I take this on?*

The [product constraints](CLAUDE.md) govern what Today can do. The following priorities are a design interpretation of the [history](docs/design/decisions-from-history.md). Use them to settle disagreements about the next feature.

## What wins when good ideas compete

1. **Keep the promise accurate.** A meeting occupies time. A deadline tells you when something is due. An estimate says how much work it might take. An alarm demands attention. A suggestion is disposable. Each should remain true if you erase all the others.
2. **Show the trade-off.** If two tasks fit separately but compete for the same hour, spend that hour once. Name the work left out. Let me try the opposite order. Say what is unknown. Protect the option to leave an opening empty.
3. **Keep the next action close.** Let a person who knows what they want do it directly. Let someone who is still thinking explore without consequences. Both paths deserve to be fast.
4. **Preserve the person's place.** Keep the selected date, list, scroll position, unsaved words and the identity of the item being discussed. An interruption should cost at most a glance to recover from.
5. **Earn the interruption.** A second row, sound, vibration or confirmation needs a distinct purpose. Removing a shortcut that people use costs more than removing the pixels it occupies saves.

Truth outranks convenience. A single extra word like *Due* is worth more than a perfectly aligned column if it prevents a mistaken commitment.

## Three questions for the same day

**Looking ahead — what still fits?** Week and Month reveal pressure before it reaches today. Start with fixed events and real deadlines. Look for continuous time. Show the deadline next to a suggested start. A rough intention such as “tonight” survives as a window until precision is warranted. A calendar opening says nothing about travel, business hours, energy, or whether somebody has replied.

**Right now — what needs me?** One flat timeline. Bring unfinished work forward in attention while leaving its date intact. Keep overdue items visible. A stopped alarm is a stopped alarm. A timer can help someone get started. Only a completion action means done. Settle clears an item from today's attention across surfaces. A settled meeting still occupies time.

**Looking back — what happened?** Show recorded actions on the day they occurred. Keep the original identity, time and actor through later edits, reopenings and Undo. A past appointment supplies no evidence that I attended. An empty record says only that there are no recorded actions.

Changing lenses changes the question. The underlying facts stay the same.

## The assistant works beside the person

Use the phone to inspect the calendar, compare options, enforce authority and verify the result. Use language to understand intent, handle several changes together and explain the consequence in a sentence. A person should be able to use the core planner with no model connection.

- A question buys an answer. A specific reversible personal instruction buys a verified change with Undo, subject to Preview First. Preserve a recoverable draft on failure. Never report success from a model response alone.
- An invitation update, cancellation affecting others or whole-series action names its consequence and waits for explicit approval. A meeting stays put unless the person asks to move it.
- Keep a person's words distinct from the words of a colleague, an agent or an imported document. “The agent says the report is ready” is information. “Remind me to review it by five” is a request.
- The work of an outside agent and the time a person needs to review it are different. Only the latter competes for the person's time. This is a rule for future handoffs. Today does not monitor outside agents or manufacture tasks from their messages.

Apple Calendar and Reminders remain authoritative when connected. AlarmKit owns actual rings. Activity stays local and respects recording and retention choices. Health is a read-only glance. Hosted Ask receives a submitted message and bounded context. Travel estimates may use Apple Maps. Never send an exploratory plan simply because someone opened it.

## How the surface should feel

**Dense in information, quiet in motion.** Keep a single page, shared date and familiar native editors. At standard sizes aim for a 44 pt row rhythm and at most two lines in the agenda. Respect Dynamic Type, VoiceOver and Reduce Motion. Make the time ribbon opt-in and skip its rendering when off. Avoid a second home page, a morning briefing to dismiss or a score for how busy someone is.

**The finger owns the movement.** A scrolling list must not jump to Now, resize for Undo, or rebuild the day on each offset. Keep a single gesture and feedback owner. Browsing is silent. Scrubbing has deliberate detents where useful. Confirm success after a real commit. See the [interaction specification](docs/design/interaction-motion-haptics.md).

**Spend computation where it changes a decision.** Open the current day quickly. Load a longer range when the person asks. Keep estimates and trial choices out of the calendar, widgets, alerts and past-day history. Avoid expanding a local question into a network request.

## The test for a new idea

Before adding a surface, write one busy person's situation and answer these questions.

- Which decision becomes easier, and which step disappears?
- What promise could this accidentally change? How can the person tell before acting?
- With an unknown duration, denied access, a stale source or a failed commit, what can we still say truthfully?
- Does the same choice survive an interruption, a different lens, midnight and Undo?
- If we remove this feature tomorrow, are the person's commitments and records intact?

When evaluating planning suggestions, try two 45-minute openings and a 90-minute reminder. Then try one 60-minute opening and two reminders of 45 and 30 minutes. The first case needs a longer opening. The second needs a choice. If the product gives the same answer to both, we have more work to do.
