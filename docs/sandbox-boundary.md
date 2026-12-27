# The worker sandbox boundary (OS-level)

Boss's environment scrub and approval path (README "Approvals", `tests/boundary.xsh`) keep the owner's environment
and the merge decision away from workers. They do not stop a worker running as the owner's Unix user from reading the
owner's credential files. This note is the design for the OS boundary that does, what Boss implements, how to set it
up on the host, and what remains outside it.

## Threat model

A worker (and the bridge that starts it) is an ordinary process that runs model-chosen commands. It is not trusted to
follow instructions. It must not be able to:

- read the owner's credential files: `~/.ssh`, git and `gh` credential stores, browser or keychain data, tokens in
  the owner's home;
- read Boss's state directory (`boss.sqlite`, `vapid.key`, `work.xd`, the XFX turn homes, approval rows);
- read the `key_file` of a `[xfx]` route or the owner's environment (already covered by the environment scrub);
- decide an approval or run the `[merge]` command (already covered: decisions are read from owner entries only and
  the merge runs in Boss's process).

It is not required to protect against kernel or hypervisor escapes, a malicious root or administrator, or modifying
files inside the trees it is granted. Network access is not restricted unless the sandbox is told to (`sbx --offline`
or a host firewall); a worker that is granted a push credential can use it to push branches, and nothing more.

## Boss's part: `[workers] sandbox`

`[workers] sandbox` is a command prefix that Boss puts before **every** call to the worker bridge
(`campaign list`, `start`, `status`, `reply`, `steer`/`resume`, `cancel`, `campaign ack`): the bridge runs as
`sandbox... command... args...`, still with the scrubbed environment of `[workers] env`. The bridge and every worker
it starts inherit whatever confinement the prefix sets up. Without `sandbox`, Boss runs the bridge directly (as
before).

```toml
[workers]
command = ["subagent-bridge"]
# macOS: usr's Seatbelt wrapper confines the bridge and its workers to the granted trees.
sandbox = ["sbx", "--rw", "/srv/boss/worktrees", "--rw", "/srv/boss/bridge-state", "--ro", "/srv/usr", "--"]
# Linux: run the bridge and workers as a separate, low-privileged user instead.
# sandbox = ["sudo", "-n", "-u", "boss-worker", "--"]
```

The service's working directory must be inside a granted tree when `sbx` is used (sbx grants CWD read/write and
refuses the owner's home or an ancestor as CWD).

## Deployment A: macOS with `sbx` (same UID, kernel-enforced confinement)

`usr`'s `sbx` wraps a command in a Seatbelt policy: only granted directories, system paths and a private `HOME` are
reachable; everything else in the owner's home — `~/.ssh`, `~/.config/gh`, Boss's state directory, `key_file`s — is
refused by the kernel with `Operation not permitted`. The worker still runs as the owner's UID, so this is
equivalent isolation rather than a second identity.

What to grant:

- `--rw <worktrees root>`: the repositories Boss starts workers in (their `origin` and `.work/wt/boss-*` trees).
- `--rw <bridge state dir>`: where `subagent-bridge` keeps its campaign records (for example
  `~/Library/Application Support/...` or `WORKER_CAMPAIGN_ROOTS`), so leases and status files survive.
- `--ro <usr checkout>` and `--ro <tool directories>`: `subagent-bridge`, `xsh-run`, worker runtimes and the
  worker's agent settings it needs. Keep the owner's credential directories out of these grants.
- optionally `--rw <worker credentials dir>`: a directory holding only the worker's own limited credential (for
  example a push-only deploy key or a repo-scoped token), never the owner's `~/.ssh` or `gh` store. This is the
  "separate credentials" half: the worker can push branches with its own key; merging stays in Boss's process with
  the owner's `[merge]` command.
- `--ro <Boss tree>`: `web/`, `boss/` and `tools.xsh` are read by Boss, not the bridge; the bridge only needs the
  `xsh` runtime and its scripts, which live in the usr checkout and tool directories above. Do not grant the Boss
  state directory.
- `--offline` if the fleet does not need network access beyond what is granted; for GitHub pushes over HTTPS leave
  network on and keep the credential scoped.

Verification on this host (`tests/sandbox.xsh`): a probe run under `sbx` with only the runtime and fixtures granted
gets `Operation not permitted` reading a canary file in the owner's home and a Boss-state canary outside its working
directory, and a private `HOME`; the same probe without `sbx` reads both. The test is skipped where `sbx` is absent.

## Deployment B: Linux with a distinct service identity

On Linux (the Threadripper host) the boundary is a separate Unix identity, with two options:

1. **Boss as a service user, workers as the owner's user.** Run Boss under a dedicated `boss` system user whose home
   and state directory are mode `0700` owned by `boss`. Boss's credentials (`[xfx] key_file`, the `[merge]` command's
   forge token, its `gh` config) live in `boss`'s home or state directory. `[workers] sandbox = ["sudo", "-n", "-u",
   "<owner>", "--"]` (a passwordless sudoers entry limited to `subagent-bridge`, or `runuser -u <owner> --`) runs the
   bridge and workers as the owner's user, who owns the repositories. Workers then cannot read the `boss` user's state
   or credentials, because neither is theirs. They can still read what the owner's user can read — so the owner's own
   `~/.ssh` and `gh` tokens should be replaced for workers by a scoped credential (option 2), or they should live with
   the `boss` user only.
2. **Boss as the owner, workers as a low-privileged user** (the stricter arrangement). Boss stays the owner's user
   (so it can read the credentials it needs: `key_file`, forge token, the `[merge]` command); the bridge and workers
   run as a dedicated `boss-worker` user with `[workers] sandbox = ["sudo", "-n", "-u", "boss-worker", "--"]`. The
   repositories' `boss/NAME` branches are created by the bridge as `boss-worker`, so the checkout trees are owned by
   (or group-writable to) `boss-worker` (for example a `boss-workers` group or ACLs on the worktree root). Give
   `boss-worker` its own limited credential (a push-only deploy key) under its home, mode 0600. The owner's home is
   `0700` and not readable by `boss-worker`, and Boss's state directory is `0700` owned by the owner as well. This is
   the arrangement the review's "distinct privileged service identity" describes.

Either way, the sudoers/doas rule must permit only the bridge command (not a shell), `env_reset` must keep the
scrubbed environment, and `visudo -c`/`doas -C` should be checked on the host. A negative test on the host: as the
worker user, `cat` of the owner's `~/.ssh/*`, the state directory's `vapid.key`, and the `key_file` must fail with
`Permission denied`; `tests/sandbox.xsh` proves the same shape with `sbx` on macOS.

## What is and is not isolated

| Asset | Same-UID, no sandbox | macOS `sbx` | Linux distinct user |
| --- | --- | --- | --- |
| Owner `~/.ssh`, `gh`/git credential stores | readable by workers | denied by the kernel (probe) | denied when owner's home is `0700` and workers are another user |
| Boss state (`boss.sqlite`, `vapid.key`, `work.xd`, `fx/` turn homes) | readable | denied unless granted | denied (state owned by Boss's user, `0700`) |
| `[xfx] key_file`, forge token for `[merge]`, facts' environment | scrubbed from the bridge env | scrubbed plus not on disk in granted trees | scrubbed plus not in the worker's home |
| Approval decision | never from workers or the model | same | same |
| Merge command | runs in Boss's process | same | same |
| Worktree and repository files | writable by workers | writable within the granted trees | writable within the granted trees |
| Network | unrestricted | unrestricted unless `--offline` | unrestricted (host firewall if needed) |
| Kernel, root, administrators | out of scope | out of scope | out of scope |

## Status

Boss implements the `[workers] sandbox` prefix and its tests (`tests/sandbox.xsh`). The macOS deployment is proven by
the `sbx` probe test on this host. The Linux distinct-user setup is a documented host configuration (deploy runbook
section 8); until it is applied on the host, Boss is not ready for unrestricted takeover.
