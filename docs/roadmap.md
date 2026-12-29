# Boss roadmap

This roadmap holds design and acceptance. Open work and owner dependencies live in `work/tickets/` and `work/decisions/`. To resume, inspect the relevant ticket, its dependencies and canonical decision IDs, and the cited source revision. Reconcile the current host and authorization before acting; records are not permission or owner answers. The reader is query-only; independently verify fulfillment before retiring an edge.

For a read-only readiness view, run the verified [usr work reader](https://github.com/joshuarli/usr/blob/c4a531fe0ca2fe6f5f85f17a26170f332034ea39/tools/work/work.xsh) with Stuff's `fleet/xsh` from this checkout, supplying the current Boss revision:

```sh
/path/to/stuff/fleet/xsh /path/to/verified/work.xsh -- snapshot-v2 --source joshuarli/boss "$(git rev-parse HEAD)" work/tickets --decisions work/decisions
```

Use a clean, reviewed checkout; the reader does not authenticate an owner answer, verify live fulfillment, or authorize execution.

## Status

Planned 2026-12-25. **Stages 1 and 2 are built and run on the owner's host since 2026-12-26, behind the HTTPS edge. Stage 3 approvals are built, and Web Push notifications are built.**

What works: the chat log, pairing, the page, Web Push notifications to paired devices, and turns that a fresh model run answers with Boss's own tools only. Boss starts, answers, steers, stops and closes workers, keeps notes and sets timers. A turn that keeps failing on events leaves one notice on the page until a turn succeeds. A broken work item or a work loop that keeps failing leaves a durable notice that survives a kill or unclean restart. It asks the owner in chat to approve merging a pull request at an exact head commit; the owner approves or denies from a paired device, and Boss merges once at that commit, voids an approval whose pull request moved or closed, and reports the result. Boss sends a content-free Web Push message to paired devices when a new `boss`, `failure`, `ask` or `notice` entry appears. The page can load older entries than the newest 200. A backup restores on a clean directory. The tests run stages 1 to 4 on XFX with a scripted loopback provider; live XFX model calls need owner approval. The tests pass on macOS arm64 and need `xfx` on `PATH`.

Stage 4 is built in this repository: the goal scenario passes with a reboot, and a backup restores on a clean directory. What remains for stage 4 is the owner's: deploy it and retire the River Pilot Chief of Staff thread.

What was tried with the real model and the real bridge on the host: a scout answered a question about a repository, and a worker made a change with a test and opened a pull request, which Boss checked and reported. The service was killed seconds after a start, and one worker went on. A kill during a start is covered only by the tests.

Outstanding work is tracked in `work/tickets/`: BOSS-1 covers the physical phone check,
BOSS-2 live XFX cache proof, BOSS-3 deployment, BOSS-4 retirement of the predecessor
thread, and BOSS-5 host sandbox setup.
The scripted XFX cache test is not live provider proof. The sandbox prefix is built;
host configuration and verification are separate from implementation. The owner has
already authorized xd in production as recorded below; do not reopen that decision.

The physical iPhone check includes running Boss and checking Web Push, including an
approval request with the browser closed. A live XFX run on the host needs owner
approval. The host must configure `[workers] sandbox` using `sbx` grants on macOS or
the separate low-privileged worker user on Linux ([sandbox boundary](sandbox-boundary.md)).
Until then workers run as the owner's user and can read the owner's credential files;
Boss is not ready for unrestricted takeover.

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
- **Prompt order (stage 5).** What stays the same goes first: orders, rules, repositories, then the append-only conversation (history, then this turn's new messages and events). Notes, open work items, timers, facts and the time go last, because a change there ends what the provider can reuse. XFX records cache reads in its usage rows; a test asserts that a later turn's prompt starts with the earlier turn's bytes and that both the scripted provider and XFX's usage record the cached prefix. Turns still share no session: a turn that needs nothing from the one before it can be killed and run again.
- **Wakes.** An owner message, a timer, or a worker that ended or asks something. While a worker runs, Boss looks at it with `subagent-bridge status` at a configured interval, which uses no model and also lets the bridge move on to its next provider.
- **Work items.** Each is one xd task, from the worker's start until Boss closes it. Stage 3 adds approval and merge. The task waits for one signal at a time, either news from the worker or an instruction from Boss; the first one counts, and the other is told so. A project is its work items and notes, not a standing agent.
- **Facts.** The owner's configuration names read-only commands. Boss runs them before each turn and puts their output in the prompt.
- **Tools.** The model gets no shell. Boss serves it a small MCP server: start, steer, answer, stop or close a worker, look at its report and changes, save a note, set a timer. Stage 3 adds asking for approval. Boss carries out each effect and records it. A turn that was replaced can no longer act.
- **Crashes.** xd tracks the effects that could be repeated by mistake: starting a worker, telling it something and, from stage 3, merging. Boss gives each start its own parent ID, which the bridge saves before it launches the worker, so an interrupted start is found again. A message to a worker cannot be found again; Boss reports that it may have arrived. An interrupted turn runs again and sees what the first attempt recorded.

### Trust

- Network identity does not prove that the owner is speaking, because agents on the same network share it. The owner pairs a phone once with a code shown on the host. Boss stores only a hash of the phone's token and accepts messages and approvals from paired devices only.
- An approval names one action on one target, such as a pull request at an exact commit. If the target changes, the approval is void.
- Boss performs an approved merge itself, in its own process with the owner's environment. Decisions are read only from `owner` entries from paired devices; model replies, worker reports and unpaired devices cannot decide an approval.
- **OS sandbox.** `[workers] sandbox` is a command prefix Boss puts before every worker-bridge call, so the bridge and its workers run inside an OS boundary: `sbx` (Seatbelt) on macOS, giving the worker a private home and `Operation not permitted` on the owner's files (proven by `tests/sandbox.xsh`), or a separate low-privileged user on Linux (`sudo -n -u boss-worker --`). The model, grants and what is not isolated are in [sandbox-boundary.md](sandbox-boundary.md).
- **Credential boundary.** The worker bridge and the workers it starts never get Boss's environment: every bridge call runs with only `PATH`, `HOME`, `USER`, `LOGNAME`, `SHELL`, `TERM`, `TMPDIR`, `LANG`, `TZ`, the XDG directory names, `LC_*`, `USR_*` and the names in `[workers] env`. Credentials exported in Boss's environment (for the facts and the `[merge]` command) stay with Boss. What Boss cannot enforce alone: workers run as the owner's OS user and can read what that user can read (git and gh credential files, SSH keys, the state directory); a hard lock needs a separate OS user or usr's admission controls. This is the pre-takeover boundary; see README "Know before you use it" and `tests/boundary.xsh`.

## Stages

Each stage ends with something usable.

| Stage | The owner can | Acceptance |
| --- | --- | --- |
| 1. Chat | Talk to Boss from the phone and ask about the fleet | Killing the service at each step of sending loses and duplicates nothing. The page catches up after hours offline. An unpaired device is refused. |
| 2. Workers | Have Boss run work | Killing the service while it starts a worker leaves exactly one worker. A finished or blocked worker wakes Boss. An idle hour makes no model call. |
| 3. Approvals | Approve merges and get notified with the browser closed | A changed pull request voids its approval. A repeated approval merges once. |
| 4. Takeover | Hand over a real campaign | The scenario under Goal passes, including the reboot. A backup restores on a clean directory. The River Pilot Chief of Staff thread is retired. |
| 5. XFX | Run Boss on XFX | The tests of stages 1 to 4 pass with XFX, and the first model runner is removed. XFX's usage counts show that a later turn reads the unchanged start of its prompt from the provider's cache. Needs owner approval for live XFX model calls. |

Tests drive the real service on XFX with a scripted loopback provider and fixture workers.

## Check before the stage that needs it

- Stage 3: XSH can send a web push that an iPhone shows. The push says only that Boss needs the owner and carries no content.
  Boss sends it in XSH (P-256, ECDSA, ECDH, HKDF, AES-128-GCM via the XSH runtime's Graviola-backed `crypto` module, RFC 8188/8291 framing and VAPID per RFC 8292 in XSH) and tests it
  against the RFC vectors and a loopback push endpoint; the real iPhone check remains the owner's.

## Decisions

Settled by the owner on 2026-12-25:

1. **Public and generic.** Everything about one owner is configuration.
2. **First model runner.** Claude Code, limited to Boss's own tools, ran stages 1 to 4 until XFX replaced it at stage 5, so stage 1 did not wait for live XFX model calls.
3. **Rules in usr.** The XFX and XD campaign's "no new daemon, coordinator" and the decision of 2026-12-23 against a session daemon get an exception that names boss.

Settled on 2026-12-26:

4. **xd in production.** Boss may use xd for work items from stage 2, as xd's roadmap requires the owner to approve. Boss builds no worker lifecycle of its own.
5. **Workers open pull requests, the owner merges.** Until stage 3 has approvals, Boss reports a finished pull request and does not merge. The standing orders in usr also keep default branches, production, infrastructure, releases, spending, deleting work and messages to other people with the owner.
6. **Credential boundary before takeover (2026-12-26, principal review).** Worker credentials and privileged execution stay separate: the worker bridge runs with an allowlisted environment (no owner credentials), and only Boss's own process runs the facts and the merge command, after a paired-device approval bound to one pull request at one commit. Boss parses approvals only from `owner` entries. Workers still run as the owner's OS user; separating filesystem credentials is usr's and the host's business.
7. **OS sandbox before unrestricted takeover (2026-12-26, principal review).** Environment scrubbing and the approval path are not enough while workers run as the owner's Unix user: a worker must not be able to read the owner's credential files (state directory, SSH keys, tokens). Boss wraps every bridge call in the configured `[workers] sandbox` prefix; the host configures `sbx` on macOS or a distinct low-privileged worker user on Linux. Boss is not declared ready for unrestricted takeover until that is in place.
8. **Shared crypto in XSH (2026-12-27, principal review).** Boss keeps no P-256, ECDH, HKDF or AES-GCM code of its own: `boss/p256.xsh` and `boss/gcm.xsh` wrap the XSH runtime's Graviola-backed `crypto` module (P-256 ECDSA/ECDH, HKDF-SHA-256, AES-128-GCM) and keep only DER encoding, low-S normalization and RFC 8291 push framing. The common XSH pin in `sources.lock.json` is `release-7ba9a9736234a99d5fa9aa6fc1cff44a65c119bd`; RFC 6979/5903/8291 and NIST GCM vectors in `tests/push.xsh` stay as the regression suite.
