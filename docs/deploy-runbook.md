# Deploy, pair and transfer runbook

The owner's checklist to put the latest Boss on the host, pair a phone, qualify one live XFX turn, and hand over one
real campaign from the old Chief of Staff thread. Everything here is generic: substitute your own directory, settings
path, model route and address. Deployment, pairing, live model calls and retiring the old thread are the owner's
actions.

## 0. What you need before starting

- A host that runs Boss under its service manager (init, systemd or launchd) behind an HTTPS edge that keeps the `Host`
  header, reachable only over the private network.
- The settings file (`boss.toml`) with `origin`, `listen = "127.0.0.1:PORT"`, `state`, `orders`, `[xfx]`, `[workers]`,
  optional `[merge]` and `[[facts]]`. The file holds no secret.
- A live model route for `[xfx]`: `binary` (an `xfx` release), `provider`, `model`, `effort`, `endpoint`. Either a
  local loopback proxy (`http://127.0.0.1:PORT/v1`, `auth` none, e.g. omlx) or an approved remote route with
  `key_file` (a private credential file, mode 0600, that only the service user can read; XFX reads it, Boss never
  does; `protocol` selects the wire protocol when the route is not `openai-chat-completions`). Live model calls need
  the owner's approval and this approval covers the route you configure here.
- For approvals: `[merge] view` and `[merge] merge` forge commands (see `boss.example.toml`) and whatever credential
  those commands need reachable by the service user (Boss runs them with its own environment; the worker bridge does
  not get it).
- A phone on the private network with the private network app (Tailscale or similar) connected, and a browser that
  supports Web Push. On iPhone or iPad, Web Push works only from a page added to the Home Screen and opened from its
  icon.
- The commit SHA to deploy, and `xfx` on `PATH` on the build/prep machine for the test suite.

## 1. Verify the candidate commit

```sh
cd REPO                       # a clone of boss at the commit to deploy
export PATH="$(dev/acquire):$PATH"
xsh dev/check-runtime.xsh
xsht check . && xsht lint . && xsht test    # the suite needs xfx on PATH (scripted loopback provider)
```

Record the commit SHA. All tests pass offline; no live model or network call is made by the suite.

## 2. Stop Boss and back up the state

1. Stop Boss with its service manager.
2. Back up the state directory (it holds the chat, notes, devices, work items, timers, the VAPID key and the XFX turn
   homes):

   ```sh
   TREE/xsh TREE/main.xsh -- backup SETTINGS BACKUP_DIR
   ```

   `boss backup SETTINGS DEST` takes Boss's lock, so it refuses while the service runs; stop the service first (or
   copy the state directory only while it is stopped, because the two databases do not fit together while it runs).

## 3. Install the release tree

```sh
dev/tree "$HOME/.local/share/boss/CANDIDATE"      # collects xsh, main.xsh, tools.xsh, boss/, web/ and the pinned modules
ln -sfn "$HOME/.local/share/boss/CANDIDATE" "$HOME/.local/share/boss/current.new"
mv -T "$HOME/.local/share/boss/current.new" "$HOME/.local/share/boss/current"
```

`dev/tree` needs a clean checkout at the candidate commit. The service definition should run:

```
~/.local/share/boss/current/xsh ~/.local/share/boss/current/main.xsh -- serve ~/.config/boss/boss.toml
```

Keep the previous tree for rollback (section 9).

## 4. Update the settings for the new stages

- `[xfx]`: `binary`, `provider`, `model`, `effort`, `endpoint`; add `protocol` and `key_file` for a route with a
  credential file. Remove `[model] command` if present: Boss refuses both.
- `[merge]`: `view` prints `{"state": "open"|"closed"|"merged", "head": "<sha>"}`; `merge` merges at `{head}` and
  exits 0. Without `[merge]` Boss cannot ask for or perform merges.
- `[workers] env`: names of further environment variables the worker bridge gets (see section 8). Default: only
  `PATH`, `HOME`, `USER`, `LOGNAME`, `SHELL`, `TERM`, `TMPDIR`, `LANG`, `TZ`, the XDG directory names, `LC_*` and
  `USR_*`.
- Check the settings parse: `~/.local/share/boss/current/xsh ~/.local/share/boss/current/main.xsh -- pair SETTINGS`
  prints the address and a one-time code, or names the bad field.

## 5. Start and verify the service

- Start Boss with the service manager and confirm it listens on `listen`.
- Open the origin in a browser on the private network: the page shows the pairing form.
- Send one message from the page (paired or pairing first, section 6) and check that Boss answers.

## 6. Pair the phone and turn on notifications

```sh
~/.local/share/boss/current/xsh ~/.local/share/boss/current/main.xsh -- pair SETTINGS
```

It prints the page address and a code that works once, for ten minutes. Open the page on the phone, enter the code.
The phone is now paired (Boss keeps only a digest of its token).

- In the page, tap **Enable notifications** and allow notifications. On iPhone or iPad: Share, Add to Home Screen,
  open the page from the new icon, then Enable notifications.
- Verify: close the browser, send a chat message from another paired browser or trigger a reply; the phone should show
  a notification that Boss needs you (content-free). Open the page and confirm the reply is there.
- `boss unpair SETTINGS` forgets every device and its subscriptions, for example after losing a phone.

## 7. Qualify one live XFX turn

1. **A turn with no tools.** Send: `What is the time? One line, no tools.` The reply comes from the live `[xfx]` route.
2. **A turn with a tool.** Send: `Start a scout to look at REPOSITORY and answer: where is X?` Boss records the
   `start_worker` call as an action, the work item starts, and an event wakes Boss when the scout ends.
3. **A turn with an approval** (if `[merge]` is configured and there is an open pull request): send
   `Ask me to approve merging REPOSITORY pull request N at COMMIT.` Boss shows an `ask` entry and the phone gets a
   push. Reply `deny ID` from the phone first (nothing merges); later turns and campaigns use `approve ID`.
4. Check what ran: the last two turn homes are in `STATE/fx/<turn>`; `xfx observe --json` on them shows the usage
   rows. A second message in the same chat should report `cache_read_tokens` above zero for the unchanged prefix.
5. If the live turn fails, the reply says why and the service log has the detail; check the `[xfx]` route with
   `xfx status --json` using the same `FX_HOME` contents if needed.

## 8. Credentials and the approval boundary

- Boss runs `[[facts]]` and `[merge]` in its own process with its own environment. Put credentials for the model
  route and the forge where the service user can read them: a `key_file` for `[xfx]`, the forge's own credential
  store, files under the service user's home.
- The worker bridge never gets Boss's environment. If your bridge needs a variable that is not in the default list,
  name it in `[workers] env`.
- **Configure `[workers] sandbox` on the host** so workers cannot read your credential files (docs/sandbox-boundary.md).
  - On macOS: `sandbox = ["sbx", "--rw", "<worktree root>", "--rw", "<bridge state dir>", "--ro", "<usr checkout>", "--ro", "<tool dirs>", "--"]` and run Boss with its working directory inside a granted tree. Put the worker's own limited credential (a push-only deploy key or repo-scoped token) in a directory granted `--rw`; never grant your home.
  - On Linux (Threadripper): run Boss as your user with the state directory `0700`, create a `boss-worker` user that owns the worktree root, give it its own push-only credential in its home (mode 0600), and set `sandbox = ["sudo", "-n", "-u", "boss-worker", "--"]` with a passwordless sudoers rule limited to the bridge command (`visudo -c`). Your home stays `0700`, so `boss-worker` cannot read `~/.ssh`, `gh` stores or the state directory.
  - Verify: as the worker user (or under `sbx`), reading `~/.ssh/*`, the state directory's `vapid.key` and the `[xfx]` `key_file` must fail (`Permission denied` / `Operation not permitted`); `git push` from a worktree with the worker credential must still work.
- Workers run as your OS user unless `[workers] sandbox` is set. They can then read files that user can read, including
  the forge's credential files and the state directory; the environment separation and the approval path alone are not
  a filesystem lock.

## 9. Rollback

1. Stop Boss.
2. Point `current` back at the previous tree and restart the service (and the previous service definition if it
   changed).
3. If the new version changed the state schema and you need the old code to read it, restore the backup from section 2
   into a clean directory (`boss restore SETTINGS SOURCE` refuses a non-empty destination; move the state directory
   aside first).

## 10. Hand over one real campaign

1. Pick one real piece of work with a clear result and a pull request. Write the standing orders and the brief so they
   say what "done" means, what may be touched, and "commit, push the branch, open a pull request; do not merge".
2. Send: `Get CAMPAIGN finished. Only interrupt me for decisions that need my approval.` Close the browser.
3. Expect: workers start and end, Boss looks at their changes, corrects or closes them, asks through `ask` entries for
   decisions, and merges only what you approved with `approve ID` from the phone.
4. Reboot the host once while a worker runs (or kill the service). After the restart the page shows progress, open
   decisions and finished work; nothing is lost or done twice.
5. When the campaign is finished, retire the old Chief of Staff thread (an owner action outside Boss).
