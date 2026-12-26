# Boss roadmap

This is the only plan for this repository and the place to resume work.

## Status

Planned 2026-12-25. No code yet. Next: stage 1, once the open decisions below are settled.

## Goal

Boss is a permanent Chief of Staff: one coordinator on one always-on host, reached through a plain text chat page on a phone over a private network. It runs projects through workers, interrupts its owner only for decisions, and uses no model while nothing needs thought.

It is done when it replaces the River Pilot Chief of Staff thread in daily use, and this works:

1. The owner sends "Get XD finished. Only interrupt me for decisions that need my approval." and closes the browser.
2. Boss runs workers, handles their results and asks for approval when it must.
3. The host reboots in the middle.
4. Hours later the page shows the progress, the open decisions and the finished work. Nothing was lost or done twice.

## Boundaries

| Repository | Owns |
| --- | --- |
| boss | The conversation, work items, notes, approvals and the web page |
| [usr](https://github.com/joshuarli/usr) | Worker admission, model routes, worktrees and what agents may do |
| [xd](https://github.com/laputa-systems/xd) | Durable tasks and effects |
| [xfx](https://github.com/laputa-systems/xfx) | The agent harness that runs a model turn, from stage 5 |
| iac | The service definition, HTTPS edge, backup and restore |

Boss calls usr through its command line and imports none of its modules. Nothing in usr, xd or xfx depends on boss.

Out of scope: native apps, dashboards, plugins, several users, several hosts, token streaming, and any policy that usr already owns.

## Design

One XSH service, supervised by the host's init system, listening on loopback behind the existing HTTPS edge.

- **Chat log.** An append-only SQLite table holds every message, worker event, approval request and decision, in order. A message is committed before it is acknowledged, and its ID comes from the browser, so a retry cannot post it twice.
- **Page.** Static HTML, CSS and a little JavaScript. It asks for everything after the last entry it has, and the server holds the request until there is something. The page keeps no state that matters.
- **Turns.** Each wake starts a fresh model session. Its prompt is built from the standing orders, open work items, the project's notes, recent chat and the new events. The conversation is not the memory. Turns run one at a time, with owner messages first.
- **Wakes.** An owner message, a timer, or `subagent-bridge campaign wait`, which waits for a worker without using a model.
- **Work items.** Each is one xd task, from the worker's start through review and approval to merge. A project is its work items and notes, not a standing agent.
- **Tools.** The model gets no shell. Boss serves it a small MCP server: start, steer, answer or stop a worker, read status, save a note, set a timer, ask for approval. Boss carries out each effect and records it.
- **Crashes.** xd tracks the effects that could be repeated by mistake: starting a worker and merging. An interrupted turn runs again and sees what the first attempt recorded.

### Trust

- Network identity does not prove that the owner is speaking, because agents on the same network share it. The owner pairs a phone once with a code shown on the host. Boss stores only a hash of the phone's token and accepts messages and approvals from paired devices only.
- An approval names one action on one target, such as a pull request at an exact commit. If the target changes, the approval is void.
- Boss performs an approved merge itself. Workers still hold credentials that could merge, so for them approval is a rule they follow, not a lock.

## Stages

Each stage ends with something usable.

| Stage | The owner can | Acceptance |
| --- | --- | --- |
| 1. Chat | Talk to Boss from the phone and ask about the fleet | Killing the service at each step of sending loses and duplicates nothing. The page catches up after hours offline. An unpaired device is refused. |
| 2. Workers | Have Boss run work | Killing the service while it starts a worker leaves exactly one worker. A finished or blocked worker wakes Boss. An idle hour makes no model call. |
| 3. Approvals | Approve merges and get notified with the browser closed | A changed pull request voids its approval. A repeated approval merges once. |
| 4. Takeover | Hand over a real campaign | The scenario under Goal passes, including the reboot. A backup restores on a clean directory. The River Pilot Chief of Staff thread is retired. |
| 5. XFX | Run Boss on XFX | The tests of stages 1 to 4 pass with XFX, and the first model runner is removed. Needs owner approval for live XFX model calls. |

Tests drive the real service with a scripted model and fixture workers.

## Check before the stage that needs it

- Stage 1: one XSH listener can hold waiting requests while it serves others.
- Stage 2: the bridge's listings expose the parent ID that boss sets when it starts a worker. Without it, boss cannot find a worker whose start was interrupted.
- Stage 3: XSH can send a web push that an iPhone shows. The push says only that Boss needs the owner and carries no content.

## Open decisions

1. **First model runner.** Proposed: Claude Code limited to Boss's own tools, then XFX at stage 5. The alternative is to wait for XFX, which holds stage 1 until its live model calls are approved.
2. **Rules in usr that this contradicts.** The XFX and XD campaign says "no new daemon, coordinator", and the decision of 2026-12-23 rules out a session daemon. Both need an exception that names boss.
3. **Standing orders.** The commission in usr assumes River Pilot's warps and cards. It needs a version for boss with the same limits: merges, default branches, production, infrastructure, spending and messages to other people all need approval.
