# boss

A permanent Chief of Staff in one text chat. Boss runs on one always-on host, and you talk to it from a phone over a
private network. The conversation outlives the browser, the process and the host's reboots.

It answers questions about what your status commands report, and it runs work: it starts coding agents through a worker
bridge, hears when one asks something or ends, checks what it changed, and keeps notes and timers. When a pull request
is ready it asks you in chat; you approve or deny from a paired device, and Boss merges the approved pull request itself
at the approved commit. It can notify the paired device with a Web Push message when Boss needs the owner. While nothing
happens it uses no model. The [roadmap](docs/roadmap.md) tracks what remains.

## Run it

```sh
export PATH="$(dev/acquire):$PATH"
cp boss.example.toml ~/.config/boss/boss.toml    # then change every value, and write orders.md beside it
xsh main.xsh -- serve ~/.config/boss/boss.toml
xsh main.xsh -- pair ~/.config/boss/boss.toml    # prints the page address and a code for the page
```

`dev/acquire` downloads the XSH release and the two libraries that [sources.lock.json](sources.lock.json) pins, and checks
their digests. Boss listens on loopback only. Put an HTTPS proxy in front of it that keeps the `Host` header, on a network
only you can reach. The page needs HTTPS, because browsers store the pairing cookie only then. To try it on the host
itself, `origin = "http://localhost:PORT"` works too.

To install a commit on a host, `dev/tree DIRECTORY` collects its files with the pinned `xsh` for that platform. Run
`DIRECTORY/xsh DIRECTORY/main.xsh -- serve SETTINGS` under the host's service manager.

| Command | Does |
| --- | --- |
| `serve SETTINGS` | Serves the chat and answers messages until it is stopped |
| `pair SETTINGS` | Prints the page address and a code that pairs one device, once, within ten minutes |
| `unpair SETTINGS` | Forgets every device, for example after losing a phone |
| `backup SETTINGS DEST` | Copies a consistent backup of the state directory into the missing or empty `DEST`; refuses while Boss serves |
| `restore SETTINGS SOURCE` | Restores the backup `SOURCE` into the missing or empty state directory that `SETTINGS` names |

## Model

Boss answers each turn in a fresh XFX session with only Boss's tools. [boss/xfx.xsh](boss/xfx.xsh) reads `tools.json` in
the turn's desk, writes a private per-turn `FX_HOME` under the state directory, starts `xfx acp` and prints the final
assistant text. Configure `[xfx]` in `boss.toml` (`binary`, `provider`, `model`, `effort`, `endpoint`, and optionally
`protocol` and `key_file` for a route that takes a dedicated credential file; XFX reads that file, Boss never does);
`[model] command` remains as the generic prompt-on-stdin, reply-on-stdout runner.

Live XFX model calls require decision:BOSS-2/live-xfx. The tests drive the real service and real `xfx acp`
through a scripted loopback Chat Completions provider, and need `xfx` on `PATH`.

## Workers

Boss needs a bridge: a command that starts, watches and steers coding agents. It is written for `subagent-bridge` from
[usr](https://github.com/joshuarli/usr), and [boss/bridge.xsh](boss/bridge.xsh) holds everything it expects of one. Each
piece of work gets the branch `boss/NAME` and the worktree `.work/wt/boss-NAME` in your checkout. Your own branches and
files stay as they are.

The model acts only through the tools in [tools.xsh](tools.xsh). They write down what to do, and the service does it, so a
kill or a reboot loses nothing and starts no worker twice. [xd](https://github.com/laputa-systems/xd) keeps those steps.

The bridge and the workers it starts never get Boss's environment: each bridge call runs with only `PATH`, `HOME`,
`USER`, `LOGNAME`, `SHELL`, `TERM`, `TMPDIR`, `LANG`, `TZ`, `XDG_CACHE_HOME`, `XDG_CONFIG_HOME`, `XDG_DATA_HOME`,
`XDG_STATE_HOME`, `XDG_RUNTIME_DIR`, `LC_*` and `USR_*`, plus the names you list in `[workers] env`. A token exported for Boss, such as `GH_TOKEN` for the facts or the merge command,
stays in Boss's process. Git commands Boss runs itself keep the owner's environment so a fetch can use it.

That is not enough against a worker running as your Unix user, which can read your credential files. `[workers]
sandbox` is a command prefix Boss puts before every call to the bridge, so the bridge and the workers it starts run
under an OS boundary: `sbx` on macOS (Seatbelt; the worker gets a private home and `Operation not permitted` on your
files) or a separate low-privileged user on Linux (`sudo -n -u boss-worker --`).
[docs/sandbox-boundary.md](docs/sandbox-boundary.md) has the threat model, the grants a worker needs (worktree root,
bridge state, a separate scoped credential) and what is and is not isolated. Without it, workers can read anything your
user can.

## Approvals

A turn asks to merge one pull request at an exact head commit with `request_approval` (repository, pull request number
or address, and head commit SHA). Boss records the request, shows an `ask` entry in the chat with an approval ID, and
the merge waits for you.

From a paired device, send exactly `approve ID` or `deny ID`, for example `approve 1a2b3c4d`. Boss records the decision
with the action and target digest. Before merging, Boss checks the pull request through the `view` command in the
`[merge]` settings. If its head moved from the approved commit or it is closed, the approval is void, nothing is merged,
and Boss reports why. Otherwise Boss merges it itself with a durable `Once` effect, so a repeat approval, a duplicate
message or a restart after a crash merges once; a merge whose outcome is unknown is checked with `view` first. Denials
and void approvals are reported in the chat.

[boss.example.toml](boss.example.toml) describes `[merge]`. Each word of `view` and `merge` has `{repository}`, `{pull}`
and `{head}` replaced. `view` prints one JSON object with `state` (`open`, `closed` or `merged`) and `head`; `merge`
merges at `{head}` and exits 0. Without `[merge]`, Boss cannot ask for or perform merges. Only an owner message from a
paired device can approve: Boss reads decisions from `owner` entries only, so the model's tools and replies, worker
reports and unpaired devices cannot. The merge runs in Boss's own process with the owner's environment, the same one the
facts use, and never in the bridge or a worker.

The physical iPhone check, including delivery with the browser closed, is [decision:BOSS-1/phone](work/decisions/boss-1-phone.json).

## Notifications

Once a device is paired, the page offers **Enable notifications**. The browser asks for permission and subscribes with
the server's VAPID public key, which the page reads from `GET /push/key`; the page then posts the subscription to Boss.
On an iPhone or iPad, Safari offers Web Push only to a page added to the Home Screen as a web app and opened from there.

Boss sends a push when a new `boss`, `failure`, `ask` or `notice` entry appears in the chat log, whichever of those kinds
the schema has. Owner messages, worker events, actions and quiet turns do not push. Each push is a single `aes128gcm`
record of an empty plaintext, encrypted per RFC 8291 and authorized with VAPID per RFC 8292, so it says only that Boss
needs the owner and carries no chat content. The service worker `sw.js` shows a fixed notification and opens the page
when it is tapped. The push service still sees when a device is notified and how long the message is.

Boss keeps the newest pushed entry in the state database, so a restart does not resend old entries. A subscription that
answers 404 or 410 is forgotten; other failures go to the log and the service keeps running. `boss unpair` forgets every
paired device and its subscriptions. The VAPID key pair is generated on first start and kept in `vapid.key` inside the
state directory, readable by its owner alone; copy it with the rest of the state in a backup, and keep its `origin` an
`https` address because the VAPID token uses it as the contact claim. Boss needs no extra setting for notifications.

The tests use a loopback push endpoint fixture and check the protocol against its RFC vectors, including RFC 8291's
example body. A check on a real iPhone remains the owner's.

## Know before you use it

- **Privacy.** The model provider sees your standing orders, the recent chat, Boss's notes, the output of every fact
  command, and the changes and reports of workers.
- **The approval boundary.** Boss enforces it for what Boss starts: the model and the workers have no tool or path to
  approve or merge, decisions come only from your paired-device messages, each approval is bound to one pull request at
  one commit, and the worker bridge runs without Boss's environment, so credentials exported in Boss's environment are
  not handed to workers. For the files themselves, configure `[workers] sandbox` (see "Workers" and
  [docs/sandbox-boundary.md](docs/sandbox-boundary.md)): on macOS `sbx` confines workers so they cannot read your home,
  `~/.ssh`, `gh` stores or the state directory; on Linux run the bridge as a separate low-privileged user. Without a
  sandbox, workers run as your user and can read what your user can read. A limit in your standing orders is an
  instruction, not a lock.
- **Your settings file is not a place for secrets.** It is made to live in public dotfiles. The chat and the paired
  devices are in the state directory, readable by your user alone.
- **Backup.** Stop Boss, then run `boss backup SETTINGS DEST`. It takes Boss's lock, snapshots both databases with
  SQLite's own copy, copies the work files, and keeps everything readable by its owner alone. `boss restore SETTINGS
  SOURCE` restores it into a clean directory. Copying the files by hand while Boss runs does not fit together.
- **A program that runs as your user can read the chat and pair itself.** Pairing keeps out the rest of the network.

## Develop

```sh
xsh dev/check-runtime.xsh
xsht check .
xsht lint .
xsht test
```

The tests start the real service on XFX with a scripted loopback provider, a scripted bridge and a scripted forge, and
kill it at awkward moments.

Licensed under [Apache-2.0](LICENSE).
