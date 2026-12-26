##! Drive the real service over HTTP with a scripted model.

use boss.store
use bytes
use fs
use json
use net
use process
use time

type Running = {process: ProcessHandle, address: Str}
type Reply = {status: Int, text: Str, cookie: Str}
type Seen = {entries: List[store.Entry]}
type Kept = {seq: Int}

const HOST = "boss.test"
const ORIGIN = "https://boss.test"

proc until_exists(path: Path) {
  for _ in range(1500) {
    return Ok(()) when path.exists()
    time.sleep(20ms)
  }
  fail f"{path} did not appear"
}

proc until_text(path: Path, wanted: Str) {
  for _ in range(1500) {
    return Ok(()) when wanted in path.read_text()?
    time.sleep(20ms)
  }
  fail f"{path} never said {wanted}"
}

proc until_gone(pid: Int) {
  for _ in range(1500) {
    return Ok(()) when process.kill(pid, "0") is Err(_)
    time.sleep(20ms)
  }
  fail f"process {pid} still runs"
}

proc settings(xsh: Path, root: Path, extra: Str = "") -> Result[Path, Error] {
  (root / "desk").mkdir()
  (root / "orders.md").write("Guard the teapot.\n")
  let model = p"fixtures/model.xsh".resolve()?
  let file = root / "boss.toml"
  file.write(f"""origin = "{ORIGIN}"
listen = "127.0.0.1:0"
state = "state"
orders = "orders.md"
{extra}
[model]
command = ["{xsh}", "{model}", "--", "{root / "desk"}"]
timeout_seconds = 60

[[facts]]
name = "Kettle"
command = ["printf", "boiling"]

[[facts]]
name = "Missing"
command = ["/no/such/program"]
""")
  Ok(file)
}

proc start(xsh: Path, root: Path) -> Result[Running, Error] {
  let out = root / "out"
  out.write("")
  let file = root / "boss.toml"
  let err = root / "err"
  let service = spawn run $xsh main.xsh -- serve $file > $out 2>> $err ?
  for _ in range(1500) {
    break when "\n" in out.read_text()?
    time.sleep(20ms)
  }
  Ok(Running(process: service, address: f"http://{out.read_text()?.trim().split(" ")[-1]}"))
}

proc ask(running: Running, method: Str, path: Str, cookie: Str = "", body: Str = "", host = HOST, origin = ORIGIN) -> Result[Reply, Error] {
  let headers = [
    {name: "Host", value: host}, {name: "Origin", value: origin}, {name: "Cookie", value: cookie},
    {name: "Content-Type", value: "application/json"},
  ]
  let got = net.request({method, url: f"{running.address}{path}", headers, body: bytes.from_text(body), timeout: 40s})?
  var set = ""
  for header in got.headers { set = header.value.split(";")[0] when header.name.lower() == "set-cookie" }
  Ok(Reply(status: got.status, text: got.body as Str, cookie: set))
}

proc pair_output(xsh: Path, root: Path) -> Result[List[Str], Error] {
  let file = root / "boss.toml"
  Ok(run.text $xsh main.xsh -- pair $file ?.trim().split("\n"))
}

proc code(xsh: Path, root: Path) -> Result[Str, Error] {
  Ok(pair_output(xsh, root)?[1])
}

proc join(xsh: Path, root: Path, running: Running) -> Result[Str, Error] {
  let answer = ask(running, "POST", "/pair", body: json.encode({code: code(xsh, root)?})?)?
  assert answer.status == 200
  Ok(answer.cookie)
}

pure id(number: Int) -> Str { f"00000000-0000-4000-8000-{100000000000 + number}" }

proc say(running: Running, cookie: Str, number: Int, text: Str) -> Result[Reply, Error] {
  ask(running, "POST", "/entries", cookie:, body: json.encode({id: id(number), body: text})?)
}

proc log(running: Running, cookie: Str, query = "") -> Result[List[store.Entry], Error] {
  let got = ask(running, "GET", f"/entries{query}", cookie:)?
  assert got.status == 200, got.text
  Ok(json.decode(got.text)?.require(Seen)?.entries)
}

proc until_answered(running: Running, cookie: Str, seq: Int) -> Result[List[store.Entry], Error] {
  for _ in range(1500) {
    let seen = log(running, cookie)?
    return Ok(seen) when !seen.is_empty() and seen[-1].answers == seq
    time.sleep(20ms)
  }
  fail f"no reply to {seq}"
}

test pair_prints_the_page_address_before_the_code { |ctx|
  let root = ctx.temp_root
  let _ = settings(ctx.xsh_bin, root)?
  let lines = pair_output(ctx.xsh_bin, root)?
  assert lines.len() == 2, "expected the page address and the code on separate lines"
  assert lines[0] == ORIGIN, f"first line was {lines[0]}"
  assert rx"^[0-9a-f]{8}$".matches(lines[1]), f"second line was {lines[1]}"
}

test a_stranger_gets_the_page_and_nothing_else { |ctx|
  let root = ctx.temp_root
  let _ = settings(ctx.xsh_bin, root)?
  let boss = start(ctx.xsh_bin, root)?
  for path in ["/", "/chat.js", "/style.css"] { assert ask(boss, "GET", path)?.status == 200 }
  assert ask(boss, "GET", "/entries")?.status == 401
  assert ask(boss, "GET", "/entries", cookie: "__Host-boss=0000")?.status == 401
  assert say(boss, "", 1, "hello")?.status == 401
  assert ask(boss, "GET", "/", host: "evil.example")?.status == 403
  assert ask(boss, "GET", "/../main.xsh")?.status == 404
  assert ask(boss, "GET", "/pair")?.status == 405
  assert ask(boss, "PUT", "/entries")?.status == 405
  let good = code(ctx.xsh_bin, root)?
  assert ask(boss, "POST", "/pair", body: json.encode({code: good})?, origin: "https://evil.example")?.status == 403
  for _ in range(5) { assert ask(boss, "POST", "/pair", body: "{\"code\":\"wrong\"}")?.status == 403 }
  assert ask(boss, "POST", "/pair", body: json.encode({code: good})?)?.status == 403, "five guesses must void the code"
}

test a_device_pairs_once_and_can_be_forgotten { |ctx|
  let root = ctx.temp_root
  let file = settings(ctx.xsh_bin, root)?
  let boss = start(ctx.xsh_bin, root)?
  let good = json.encode({code: code(ctx.xsh_bin, root)?})?
  let first = ask(boss, "POST", "/pair", body: good)?
  assert first.status == 200
  assert ask(boss, "POST", "/pair", body: good)?.status == 403
  assert log(boss, first.cookie)? == []
  let token = first.cookie.split("=")[1]
  let db = store.open(root / "state")?
  assert db.query("SELECT 1 FROM device WHERE digest = ?", [token])?.rows.is_empty(), "the token itself is stored"
  let xsh = ctx.xsh_bin
  run $xsh main.xsh -- unpair $file > /dev/null
  assert ask(boss, "GET", "/entries", cookie: first.cookie)?.status == 401
}

test a_message_is_kept_once_and_answered_once { |ctx|
  let root = ctx.temp_root
  let _ = settings(ctx.xsh_bin, root)?
  let boss = start(ctx.xsh_bin, root)?
  let cookie = join(ctx.xsh_bin, root, boss)?
  let first = say(boss, cookie, 1, "How is the tea?")?
  assert first.status == 200
  assert say(boss, cookie, 1, "How is the tea?")?.text == first.text
  assert say(boss, cookie, 1, "Something else")?.status == 409
  assert say(boss, cookie, 2, "  ")?.status == 400
  assert ask(boss, "POST", "/entries", cookie:, body: "{")?.status == 400
  assert ask(boss, "GET", "/entries?after=x", cookie:)?.status == 400
  let seen = until_answered(boss, cookie, 1)?
  assert seen.len() == 2
  assert seen[0].body == "How is the tea?" and seen[0].kind == .Owner
  assert seen[1].kind == .Boss and seen[1].answers == seen[0].seq and "How is the tea?" in seen[1].body
  let prompts = fs.children(root / "desk")? |> where .name.starts_with("prompt-")
  assert prompts.len() == 1
  let prompt = prompts[0].path.read_text()?
  for part in ["Guard the teapot.", "## Kettle\n\nboiling", "## Missing\n\nUnavailable:"] { assert part in prompt, part }
}

test a_waiting_page_is_told_at_once_while_others_are_served { |ctx|
  let root = ctx.temp_root
  let _ = settings(ctx.xsh_bin, root)?
  (root / "desk/hold").write("")
  let boss = start(ctx.xsh_bin, root)?
  let cookie = join(ctx.xsh_bin, root, boss)?
  let got = ["wait", "wait", "speak"] |> par-map(jobs: 3) { |role|
    if role == "wait" {
      let started = time.monotonic()?
      let seen = log(boss, cookie, "?after=0")?
      assert (time.monotonic()? - started) / 1000000 < 5000
      seen[0].body
    } else {
      time.sleep(500ms)
      let _ = say(boss, cookie, 1, "news")?
      "news"
    }
  }
  assert got == ["news", "news", "news"]
}

test a_failing_model_is_reported_once_and_the_chat_goes_on { |ctx|
  let root = ctx.temp_root
  let _ = settings(ctx.xsh_bin, root)?
  (root / "desk/fail").write("")
  let boss = start(ctx.xsh_bin, root)?
  let cookie = join(ctx.xsh_bin, root, boss)?
  let _ = say(boss, cookie, 1, "first")?
  let failed = until_answered(boss, cookie, 1)?[1]
  assert failed.kind == .Failure and "out of quota" in failed.body
  (root / "desk/fail").remove()
  let _ = say(boss, cookie, 2, "second")?
  let seen = until_answered(boss, cookie, 3)?
  assert seen.len() == 4 and seen[3].kind == .Boss
}

test a_killed_turn_runs_again_and_replies_once { |ctx|
  let root = ctx.temp_root
  let _ = settings(ctx.xsh_bin, root)?
  (root / "desk/hold").write("")
  let boss = start(ctx.xsh_bin, root)?
  let cookie = join(ctx.xsh_bin, root, boss)?
  let _ = say(boss, cookie, 1, "still there?")?
  until_exists(root / "desk/running")
  process.kill(boss.process.pid, "KILL")
  let _ = wait boss.process
  (root / "desk/hold").remove()
  let again = start(ctx.xsh_bin, root)?
  let _ = until_answered(again, cookie, 1)?
  time.sleep(1s)
  assert log(again, cookie)?.len() == 2
}

test a_message_sent_during_a_turn_gets_its_own_reply { |ctx|
  let root = ctx.temp_root
  let _ = settings(ctx.xsh_bin, root)?
  (root / "desk/hold").write("")
  let boss = start(ctx.xsh_bin, root)?
  let cookie = join(ctx.xsh_bin, root, boss)?
  let _ = say(boss, cookie, 1, "one")?
  until_exists(root / "desk/running")
  let first = (root / "desk/running").read_text()?
  let _ = say(boss, cookie, 2, "two")?
  (root / "desk/hold").remove()
  let seen = until_answered(boss, cookie, 2)?
  assert [entry.answers ?? 0 for entry in seen] == [0, 0, 1, 2]
  let second = (root / "desk/running").read_text()?
  assert second != first
  let parts = (root / f"desk/prompt-{second}").read_text()?.split("# New messages to answer")
  assert "Owner: one" in parts[0] and "You: heard:" in parts[0], "the earlier exchange is missing from the conversation"
  assert "Owner: two" in parts[1] and "Owner: one" not in parts[1], "an answered message is presented as new"
}

test stopping_boss_stops_its_model { |ctx|
  let root = ctx.temp_root
  let _ = settings(ctx.xsh_bin, root)?
  (root / "desk/hold").write("")
  let boss = start(ctx.xsh_bin, root)?
  let cookie = join(ctx.xsh_bin, root, boss)?
  let _ = say(boss, cookie, 1, "wait")?
  until_exists(root / "desk/running")
  let model = (root / "desk/running").read_text()? as Int
  process.kill(boss.process.pid, "TERM")
  let _ = wait boss.process
  until_gone(model)
}

# Sends every message until it is confirmed, as the page does, while the service is killed again and again.
test nothing_is_lost_or_doubled_when_boss_keeps_dying { |ctx|
  let root = ctx.temp_root
  let _ = settings(ctx.xsh_bin, root)?
  var boss = start(ctx.xsh_bin, root)?
  let cookie = join(ctx.xsh_bin, root, boss)?
  var luck = 7
  let confirmed = collect {
    for number in range(24) {
      var kept = false
      while !kept {
        if luck / 65536 % 2 == 0 {
          let victim = boss.process.pid
          let delay = time.millis(luck / 1024 % 25)
          let sent = ["kill", "send"] |> par-map(jobs: 2, settle: true) { |role|
            if role == "kill" {
              time.sleep(delay)
              process.kill(victim, "KILL")
              0
            } else {
              let got = say(boss, cookie, number, f"message {number}")?
              assert got.status == 200
              json.decode(got.text)?.require(Kept)?.seq
            }
          }
          let _ = wait boss.process
          if let Ok(seq) = sent[1] {
            yield seq
            kept = true
          }
          boss = start(ctx.xsh_bin, root)?
        } else {
          yield json.decode(say(boss, cookie, number, f"message {number}")?.text)?.require(Kept)?.seq
          kept = true
        }
        luck = (luck * 1103515245 + 12345) % 2147483648
      }
    }
  }
  let seen = until_answered(boss, cookie, confirmed[-1])?
  let mine = [entry for entry in seen if entry.kind == .Owner]
  assert [entry.body for entry in mine] == [f"message {number}" for number in range(24)]
  assert [entry.seq for entry in mine] == confirmed
  assert [entry for entry in seen if entry.kind == .Failure] == []
}

test a_reply_that_cannot_be_saved_is_tried_again { |ctx|
  let root = ctx.temp_root
  let _ = settings(ctx.xsh_bin, root)?
  (root / "desk/hold").write("")
  let boss = start(ctx.xsh_bin, root)?
  let cookie = join(ctx.xsh_bin, root, boss)?
  let _ = say(boss, cookie, 1, "patience")?
  until_exists(root / "desk/running")
  let db = store.open(root / "state")?
  db.begin(mode: .Immediate)
  (root / "desk/hold").remove()
  until_text(root / "err", "a turn could not finish")
  db.rollback()
  assert until_answered(boss, cookie, 1)?.len() == 2
}

test a_second_boss_is_refused { |ctx|
  let root = ctx.temp_root
  let file = settings(ctx.xsh_bin, root)?
  let _ = start(ctx.xsh_bin, root)?
  let xsh = ctx.xsh_bin
  let second = run.capture --text --timeout=20s $xsh main.xsh -- serve $file
  assert second.status.exited_with(1) and "another boss" in second.stderr
}

test bad_settings_are_named { |ctx|
  let root = ctx.temp_root
  let file = settings(ctx.xsh_bin, root)?
  let good = file.read_text()?
  let xsh = ctx.xsh_bin
  let bad: Map[Str] = {
    "127.0.0.1:0": "0.0.0.0:80",
    "orders.md": "none.md",
    "https://boss.test": "boss.test",
    "listen =": "listens =",
    "origin = \"https": "origin = \"http",
    ":0\"": ":70000\"",
  }
  for {key, value} in bad {
    file.write(good.replace(key, with: value))
    let refused = run.capture --text --timeout=20s $xsh main.xsh -- serve $file
    assert !refused.status.ok and "boss.toml" in refused.stderr, f"{value}: {refused.stderr}"
  }
}
