##! The OS boundary around workers: Boss runs the bridge through the configured sandbox command, and under a real
##! sandbox (sbx on macOS) a worker cannot read the owner's credential files.

use boss.store
use env
use fixtures.drive
use fs
use json
use process
use random

type Probe = {home_canary: Str, state_canary: Str, worker_home: Str}

test the_bridge_command_runs_through_the_configured_sandbox { |ctx|
  let root = ctx.temp_root
  let log = root / "sandbox-log"
  let wrapper = root / "wrap.sh"
  wrapper.write(f"#!/bin/sh\nprintf '%s\\n' \"$*\" >> '{log}'\nexec \"$@\"\n", mode: 0o700)
  let _ = drive.settings(ctx.xsh_bin, root, workers_sandbox: [f"{wrapper}"])?
  let _ = drive.repository(root)?
  let boss = drive.start(ctx.xsh_bin, root)?
  let cookie = drive.join(ctx.xsh_bin, root, boss)?
  drive.act(root, [drive.opening("lid")])
  let _ = drive.say(boss, cookie, 1, "Close the lid.")?
  let _ = drive.until_said(boss, cookie, .Action, "Started a worker for lid")?
  let seen = (log.read_text() ?? "").lines()
  assert seen.len() >= 2, "the bridge was not called through the sandbox command"
  let joined = seen.join("\n")
  assert "campaign list" in joined and "start " in joined, joined
}

test a_bad_sandbox_word_is_refused { |ctx|
  let root = ctx.temp_root
  let file = drive.settings(ctx.xsh_bin, root, workers_sandbox: ["", "sh"])?
  let refused = run.capture --text --timeout=20s $ctx.xsh_bin main.xsh -- pair $file
  assert !refused.status.ok and "workers.sandbox" in refused.stderr, refused.stderr
}

test a_real_sandbox_hides_the_owners_credential_files_from_a_worker { |ctx|
  guard let sbx = process.which("sbx") else {
    # sbx is the macOS confinement wrapper; Linux hosts use a distinct service user (docs/sandbox-boundary.md).
    return Ok(())
  }
  let root = ctx.temp_root
  let work = root / "work"
  work.mkdir()
  let state = root / "state"
  state.mkdir()
  let state_canary = state / "vapid.key"
  state_canary.write("state-private-key-0123456789\n", mode: 0o600)
  let home = fp"{e"HOME"?}"
  let home_canary = home / f".boss-boundary-canary-{random.secure_bytes(4)?.hex()}"
  home_canary.write("owner-private-credential\n", mode: 0o600)
  defer { let _ = home_canary.remove() }
  let probe = p"fixtures/probe.xsh".resolve()?
  let xsh = ctx.xsh_bin
  let granted = xsh.resolve()?.parent()
  let fixtures = probe.parent()
  let confined = process.command_argv(
    f"{sbx}",
    [f"{sbx}", "--ro", f"{granted}", "--ro", f"{fixtures}", "--", f"{xsh}", f"{probe}", f"{home_canary}", f"{state_canary}"],
    cwd: work,
    timeout: 60s,
  )
  let ran = process.capture(confined, max_output: 65536)?
  assert ran.status.ok, f"the sandboxed probe failed: {(ran.stderr.utf8() ?? "").trim()}"
  let under: Probe = json.decode((work / "result.json").read_text()?)?.require()?
  assert under.home_canary.starts_with("denied:"), f"a confined worker read the owner's home file: {under.home_canary}"
  assert under.state_canary.starts_with("denied:"), f"a confined worker read Boss's state: {under.state_canary}"
  assert !under.worker_home.starts_with(f"{home}"), "a confined worker kept the owner's HOME"
  # Control: the same probe without the sandbox reads both files, so the test can fail.
  (work / "result.json").remove()
  let direct = process.command_argv(
    f"{xsh}", [f"{xsh}", f"{probe}", f"{home_canary}", f"{state_canary}"], cwd: work, timeout: 60s,
  )
  let plain = process.capture(direct, max_output: 65536)?
  assert plain.status.ok, f"the unsandboxed probe failed: {(plain.stderr.utf8() ?? "").trim()}"
  let open: Probe = json.decode((work / "result.json").read_text()?)?.require()?
  assert open.home_canary.starts_with("read:"), open.home_canary
  assert open.state_canary.starts_with("read:"), open.state_canary
  assert open.worker_home.starts_with(f"{home}"), open.worker_home
}
