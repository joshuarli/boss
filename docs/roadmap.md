# Boss roadmap

This is the only plan for this repository and the place to resume work.

## Status

Planned 2026-12-25. **Stage 1 runs on the owner's host since 2026-12-26, behind the HTTPS edge.** Next: the owner adds the DNS record and pairs the phone, then stage 2 starts.

What stage 1 has: the chat log, pairing, the page, and turns that a fresh Claude Code run answers without tools. The tests pass on macOS arm64 and Linux x86-64. On the host, a killed service came back and the open page went on by itself, and a backup was restored. What it does not have yet: a run on a real iPhone, and access to entries older than the newest 200.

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
| boss | The program: the conversation, work items, notes, approvals and the web page |
| [usr](https://github.com/joshuarli/usr) | Installing boss, its owner's configuration, and worker admission, model routes, worktrees and what agents may do |
| [xd](https://github.com/laputa-systems/xd) | Durable tasks and effects |
| [xfx](https://github.com/laputa-systems/xfx) | The agent harness that runs a model turn, from stage 5 |
| iac | The service definition, HTTPS edge, backup and restore |

Boss calls usr through its command line and imports none of its modules. Nothing in usr, xd or xfx depends on boss.

This repository is public and holds nothing about one owner. Three kinds of data stay apart:

| Data | Lives in |
| --- | --- |
| Code, defaults and an example configuration | This repository |
| One owner's settings: standing orders, fact commands, model command, public address | A configuration file, kept in that owner's dotfiles. Those may be public too, so it holds no secret. |
| Chat, notes, work items, device tokens and credentials | The state directory on the host, never in Git |

Boss refuses to start without a configuration file and names what is missing. It has no built-in host, person or project.

Out of scope: native apps, dashboards, plugins, several users, several hosts, token streaming, and any policy that usr already owns.

## Design

One XSH service, supervised by the host's init system, listening on loopback behind the existing HTTPS edge.

- **Chat log.** An append-only SQLite table holds every message, worker event, approval request and decision, in order. A message is committed before it is acknowledged, and its ID comes from the browser, so a retry cannot post it twice.
- **Page.** Static HTML, CSS and a little JavaScript. It asks for everything after the last entry it has, and the server holds the request until there is something. The page keeps no state that matters.
- **Turns.** Each wake starts a fresh model session. Its prompt is built from the standing orders, open work items, the project's notes, recent chat and the new events. The conversation is not the memory. Turns run one at a time, with owner messages first.
- **Prompt order (stage 5).** What stays the same goes first: orders, rules, then the conversation. Facts and the time go last, because a change ends what the provider can reuse. Claude Code marks no reusable part inside one message, so the order does not matter before. Turns still share no session: a turn that needs nothing from the one before it can be killed and run again.
- **Wakes.** An owner message, a timer, or `subagent-bridge campaign wait`, which waits for a worker without using a model.
- **Work items (from stage 2).** Each is one xd task, from the worker's start through review and approval to merge. A project is its work items and notes, not a standing agent.
- **Facts.** The owner's configuration names read-only commands. Boss runs them before each turn and puts their output in the prompt.
- **Tools (from stage 2).** The model gets no shell. Boss serves it a small MCP server: start, steer, answer or stop a worker, read status, save a note, set a timer, ask for approval. Boss carries out each effect and records it.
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
| 5. XFX | Run Boss on XFX | The tests of stages 1 to 4 pass with XFX, and the first model runner is removed. XFX's usage counts show that a later turn reads the unchanged start of its prompt from the provider's cache. Needs owner approval for live XFX model calls. |

Tests drive the real service with a scripted model and fixture workers.

## Check before the stage that needs it

- Stage 2: the bridge's listings expose the parent ID that boss sets when it starts a worker. Without it, boss cannot find a worker whose start was interrupted.
- Stage 3: XSH can send a web push that an iPhone shows. The push says only that Boss needs the owner and carries no content.

## Decisions

Settled by the owner on 2026-12-25:

1. **Public and generic.** Everything about one owner is configuration.
2. **First model runner.** Claude Code, limited to Boss's own tools, runs stages 1 to 4. XFX replaces it at stage 5, so stage 1 does not wait for live XFX model calls.
3. **Rules in usr.** The XFX and XD campaign's "no new daemon, coordinator" and the decision of 2026-12-23 against a session daemon get an exception that names boss.

Settled on 2026-12-26:

4. **xd in production.** Boss may use xd for work items from stage 2, as xd's roadmap requires the owner to approve. Boss builds no worker lifecycle of its own.

Open:

- **Standing orders (before stage 2).** The commission in usr assumes River Pilot's warps and cards. The owner's configuration needs a version for boss with the same limits: merges, default branches, production, infrastructure, spending and messages to other people all need approval.
