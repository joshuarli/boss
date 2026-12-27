##! Drive the real service over HTTP with a scripted model and a scripted worker bridge.

use boss.approvals
use boss.store
use bytes
use fs
use json
use net
use process
use time

## A started service.
export type Running = {process: ProcessHandle, address: Str}
## An answer to one request.
export type Reply = {status: Int, text: Str, cookie: Str}
## What a read of the log returns.
export type Seen = {entries: List[store.Entry]}
## What a kept message returns.
export type Kept = {seq: Int}

type Stored = {worktree: Str}

## The name the page is served under.
export const HOST = "boss.test"
## The address of the page.
export const ORIGIN = "https://boss.test"

## Wait until PATH exists.
export proc until_exists(path: Path) {
  for _ in range(1500) {
    return Ok(()) when path.exists()
    time.sleep(20ms)
  }
  fail f"{path} did not appear"
}

## Wait until the file at PATH contains WANTED.
export proc until_text(path: Path, wanted: Str) {
  for _ in range(1500) {
    return Ok(()) when wanted in (path.read_text() ?? "")
    time.sleep(20ms)
  }
  fail f"{path} never said {wanted}"
}

## Wait until the process PID has ended.
export proc until_gone(pid: Int) {
  for _ in range(1500) {
    return Ok(()) when process.kill(pid, "0") is Err(_)
    time.sleep(20ms)
  }
  fail f"process {pid} still runs"
}

## The XFX binary on PATH.
export proc xfx_binary() -> Result[Path, Error] {
  process.which("xfx") ?? { |_| fail "the tests need xfx on PATH" }
}

## Write a settings file and everything it names below ROOT, and start the scripted provider.
export proc settings(
  xsh: Path, root: Path, extra = "", merge = true, workers_env: List[Str] = [], workers_sandbox: List[Str] = [], xfx_provider = "omlx",
  xfx_model = "local-model", xfx_extra = "",
) -> Result[Path, Error] {
  for place in ["desk", "bench", "checkouts"] { (root / place).mkdir() }
  (root / "orders.md").write("Guard the teapot.\n")
  let merging = if merge {
    let forge = p"fixtures/forge.xsh".resolve()?
    f"""
[merge]
view = ["{xsh}", "{forge}", "{root / "bench"}", "view", "{{repository}}", "{{pull}}"]
merge = ["{xsh}", "{forge}", "{root / "bench"}", "merge", "{{repository}}", "{{pull}}", "{{head}}"]
"""
  } else { "" }
  let xfx = xfx_binary()?
  let desk = root / "desk"
  let provider = p"fixtures/provider.xsh".resolve()?
  (root / "provider.out").write("")
  (root / "provider.err").write("")
  let plan = process.command_argv(
    xsh, [xsh, provider, "--", desk], stdout: root / "provider.out", stderr: root / "provider.err",
  )
  let _ = process.spawn(plan)?
  for _ in range(1500) {
    break when (desk / "port").exists()
    time.sleep(20ms)
  }
  let port = (desk / "port").read_text()?.trim() as Int
  let wrapper = root / "xfx-runner"
  wrapper.write(f"""#!/bin/sh
printf '%s\n' "$$" > '{desk}/starting'
pwd >> '{desk}/starting'
exec '{xfx}' "$@"
""", mode: 0o700)
  let names_text = [f"\"{name}\"" for name in workers_env].join(", ")
  let workers_env_line = if names_text == "" { "" } else { f"env = [{names_text}]" }
  let sandbox_text = [f"\"{word}\"" for word in workers_sandbox].join(", ")
  let workers_sandbox_line = if sandbox_text == "" { "" } else { f"sandbox = [{sandbox_text}]" }
  let file = root / "boss.toml"
  file.write(f"""origin = "{ORIGIN}"
listen = "127.0.0.1:0"
state = "state"
orders = "orders.md"
{extra}
[model]
timeout_seconds = 60

[xfx]
binary = "{wrapper}"
provider = "{xfx_provider}"
model = "{xfx_model}"
effort = "low"
endpoint = "http://127.0.0.1:{port}/v1"
{xfx_extra}

[workers]
command = ["{xsh}", "{p"fixtures/bridge.xsh".resolve()?}", "--", "{root / "bench"}"]
repositories = ["{root / "checkouts"}"]
most = 2
look_seconds = 1
{workers_env_line}
{workers_sandbox_line}
{merging}
[[facts]]
name = "Kettle"
command = ["printf", "boiling"]

[[facts]]
name = "Missing"
command = ["/no/such/program"]
""")
  Ok(file)
}

## Start the service and wait until it listens. ENV adds to the environment the service starts with.
export proc start(xsh: Path, root: Path, env_map: Map[Str, Str] = {}) -> Result[Running, Error] {
  let out = root / "out"
  out.write("")
  let file = root / "boss.toml"
  let err = root / "err"
  let service = if env_map.is_empty() {
    spawn run $xsh main.xsh -- serve $file > $out 2>> $err ?
  } else {
    let extra = {[key]: bytes.from_text(value) for {key, value} in env_map}
    let plan = process.command_argv(
      f"{xsh}", [f"{xsh}", "main.xsh", "--", "serve", f"{file}"], stdout: out, stderr: err, stderr_append: true, env: extra,
    )
    spawn plan?
  }
  for _ in range(1500) {
    break when "\n" in out.read_text()?
    time.sleep(20ms)
  }
  Ok(Running(process: service, address: f"http://{out.read_text()?.trim().split(" ")[-1]}"))
}

## Send one request.
export proc ask(running: Running, method: Str, path: Str, cookie = "", body = "", host = HOST, origin = ORIGIN) -> Result[Reply, Error] {
  let headers = [
    {name: "Host", value: host}, {name: "Origin", value: origin}, {name: "Cookie", value: cookie},
    {name: "Content-Type", value: "application/json"},
  ]
  let got = net.request({method, url: f"{running.address}{path}", headers, body: bytes.from_text(body), timeout: 40s})?
  var set = ""
  for header in got.headers { set = header.value.split(";")[0] when header.name.lower() == "set-cookie" }
  Ok(Reply(status: got.status, text: got.body as Str, cookie: set))
}

## The lines that `pair` prints: the address of the page and a code.
export proc pair(xsh: Path, root: Path) -> Result[List[Str], Error] {
  let file = root / "boss.toml"
  Ok(run.text $xsh main.xsh -- pair $file ?.trim().split("\n"))
}

## Ask for a pairing code.
export proc code(xsh: Path, root: Path) -> Result[Str, Error] { Ok(pair(xsh, root)?[1]) }

## Pair a device and return its cookie.
export proc join(xsh: Path, root: Path, running: Running) -> Result[Str, Error] {
  let answer = ask(running, "POST", "/pair", body: json.encode({code: code(xsh, root)?})?)?
  assert answer.status == 200
  Ok(answer.cookie)
}

## The ID of a test's message.
export pure id(number: Int) -> Str { f"00000000-0000-4000-8000-{100000000000 + number}" }

## Post one message.
export proc say(running: Running, cookie: Str, number: Int, text: Str) -> Result[Reply, Error] {
  ask(running, "POST", "/entries", cookie:, body: json.encode({id: id(number), body: text})?)
}

## Read the log.
export proc log(running: Running, cookie: Str, query = "") -> Result[List[store.Entry], Error] {
  let got = ask(running, "GET", f"/entries{query}", cookie:)?
  assert got.status == 200, got.text
  Ok(json.decode(got.text)?.require(Seen)?.entries)
}

## Wait until the newest entry answers SEQ.
export proc until_answered(running: Running, cookie: Str, seq: Int) -> Result[List[store.Entry], Error] {
  for _ in range(1500) {
    let seen = log(running, cookie)?
    return Ok(seen) when !seen.is_empty() and seen[-1].answers == seq
    time.sleep(20ms)
  }
  fail f"no reply to {seq}"
}

## A tool call that the scripted model makes in its next turn.
export type Act = {tool: Str, args: Map[Any]}

## Make the repository acme/teapot with one commit, and a checkout of it that workers can use.
export proc repository(root: Path) -> Result[Path, Error] {
  let origin = root / "acme/teapot.git"
  let checkout = root / "checkouts/teapot"
  let config = ["-c", "user.name=t", "-c", "user.email=t@example.net", "-c", "init.defaultBranch=main"]
  run git @config init --quiet --bare $origin
  run git @config clone --quiet $origin $checkout 2> /dev/null
  (checkout / "lid").write("open\n")
  run git -C $checkout add lid
  run git @config -C $checkout commit --quiet -m "chore: begin"
  run git -C $checkout push --quiet origin HEAD:main
  run git -C $checkout remote set-head origin main
  Ok(checkout)
}

## Give the scripted model tool calls for its next turn.
export proc act(root: Path, acts: List[Act]) { (root / "desk/acts").write_atomic(json.encode(acts)?) }

## The call that opens the work item NAME.
export pure opening(name: Str) -> Act {
  Act(tool: "start_worker", args: {
    name, repository: "acme/teapot", tier: "worker", title: "Close the lid", brief: "Close it.", paths: ["lid"],
    proof: "cat lid prints closed", stop_on: ["the lid is missing"],
  })
}

## The call that asks the owner to approve merging a pull request at a commit.
export pure approval_request(repository: Str, pull: Str, head: Str) -> Act {
  Act(tool: "request_approval", args: {repository, pull, head})
}

## Set the scripted pull request that fixtures/forge.xsh reports.
export proc forge_pr(root: Path, state: approvals.PullState, head: Str) {
  (root / "bench/pr.json").write_atomic(json.encode({state, head})?)
}

## The merge calls that fixtures/forge.xsh recorded.
export proc merges(root: Path) -> Result[List[Str], Error] {
  Ok([line for line in ((root / "bench/merges").read_text() ?? "").split("\n") if line != ""])
}

## Wait until an entry of KIND says WANTED, and return it.
export proc until_said(running: Running, cookie: Str, kind: store.Kind, wanted: Str) -> Result[store.Entry, Error] {
  for _ in range(1500) {
    for entry in log(running, cookie)? { return Ok(entry) when entry.kind == kind and wanted in entry.body }
    time.sleep(20ms)
  }
  fail f"no {kind} said {wanted}: {json.encode(log(running, cookie)?)?}"
}

## The sessions that the scripted bridge has started.
export proc launched(root: Path) -> Result[List[Str], Error] {
  Ok([name for name in ((root / "bench/launched").read_text() ?? "").split("\n") if name != ""])
}

## Say what a session does now, by default the first one that started.
export proc report(root: Path, status: Map[Any], number = 0) {
  (root / f"bench/{launched(root)?[number]}.status").write_atomic(json.encode(status)?)
}

## The session ID that the scripted bridge started for the worker NAME.
export proc session_of(root: Path, name: Str) -> Result[Str, Error] {
  for child in fs.children(root / "bench")? {
    continue unless child.name.ends_with(".session")
    let info = json.decode(child.path.read_text()?)?.require(Stored)?
    continue unless info.worktree.ends_with(f"boss-{name}")
    return Ok(rx"\.session$".replace(child.name, with: ""))
  }
  fail f"no worker for {name} started"
}

## Say what the worker NAME does now.
export proc report_worker(root: Path, name: Str, status: Map[Any]) {
  let session = session_of(root, name)?
  (root / f"bench/{session}.status").write_atomic(json.encode(status)?)
}

## Say what the scripted model replies in its next turn.
export proc respond(root: Path, text: Str) { (root / "desk/say").write_atomic(text) }

## How often the model ran.
export proc turns(root: Path) -> Result[Int, Error] {
  Ok(fs.children(root / "desk")? |> where .name.starts_with("turn-") |> count())
}

## Wait until the model has run COUNT times.
export proc until_turns(root: Path, count: Int) {
  for _ in range(1500) {
    return Ok(()) when turns(root)? == count
    time.sleep(20ms)
  }
  fail f"the model ran {turns(root)?} times, not {count}"
}
