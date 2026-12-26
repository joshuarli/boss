##! The chat: pairing, messages and turns.

use boss.store
use fixtures.drive
use fs
use json
use process
use time

test pair_prints_the_page_address_before_the_code { |ctx|
  let root = ctx.temp_root
  let _ = drive.settings(ctx.xsh_bin, root)?
  let lines = drive.pair(ctx.xsh_bin, root)?
  assert lines.len() == 2, "expected the page address and the code on separate lines"
  assert lines[0] == drive.ORIGIN, f"first line was {lines[0]}"
  assert rx"^[0-9a-f]{8}$".matches(lines[1]), f"second line was {lines[1]}"
}

test a_stranger_gets_the_page_and_nothing_else { |ctx|
  let root = ctx.temp_root
  let _ = drive.settings(ctx.xsh_bin, root)?
  let boss = drive.start(ctx.xsh_bin, root)?
  for path in ["/", "/chat.js", "/style.css"] { assert drive.ask(boss, "GET", path)?.status == 200 }
  assert drive.ask(boss, "GET", "/entries")?.status == 401
  assert drive.ask(boss, "GET", "/entries", cookie: "__Host-boss=0000")?.status == 401
  assert drive.say(boss, "", 1, "hello")?.status == 401
  assert drive.ask(boss, "GET", "/", host: "evil.example")?.status == 403
  assert drive.ask(boss, "GET", "/../main.xsh")?.status == 404
  assert drive.ask(boss, "GET", "/pair")?.status == 405
  assert drive.ask(boss, "PUT", "/entries")?.status == 405
  let good = drive.code(ctx.xsh_bin, root)?
  assert drive.ask(boss, "POST", "/pair", body: json.encode({code: good})?, origin: "https://evil.example")?.status == 403
  for _ in range(5) { assert drive.ask(boss, "POST", "/pair", body: "{\"code\":\"wrong\"}")?.status == 403 }
  assert drive.ask(boss, "POST", "/pair", body: json.encode({code: good})?)?.status == 403, "five guesses must void the code"
}

test a_device_pairs_once_and_can_be_forgotten { |ctx|
  let root = ctx.temp_root
  let file = drive.settings(ctx.xsh_bin, root)?
  let boss = drive.start(ctx.xsh_bin, root)?
  let good = json.encode({code: drive.code(ctx.xsh_bin, root)?})?
  let first = drive.ask(boss, "POST", "/pair", body: good)?
  assert first.status == 200
  assert drive.ask(boss, "POST", "/pair", body: good)?.status == 403
  assert drive.log(boss, first.cookie)? == []
  let token = first.cookie.split("=")[1]
  let db = store.open(root / "state")?
  assert db.query("SELECT 1 FROM device WHERE digest = ?", [token])?.rows.is_empty(), "the token itself is stored"
  let xsh = ctx.xsh_bin
  run $xsh main.xsh -- unpair $file > /dev/null
  assert drive.ask(boss, "GET", "/entries", cookie: first.cookie)?.status == 401
}

test a_message_is_kept_once_and_answered_once { |ctx|
  let root = ctx.temp_root
  let _ = drive.settings(ctx.xsh_bin, root)?
  let boss = drive.start(ctx.xsh_bin, root)?
  let cookie = drive.join(ctx.xsh_bin, root, boss)?
  let first = drive.say(boss, cookie, 1, "How is the tea?")?
  assert first.status == 200
  assert drive.say(boss, cookie, 1, "How is the tea?")?.text == first.text
  assert drive.say(boss, cookie, 1, "Something else")?.status == 409
  assert drive.say(boss, cookie, 2, "  ")?.status == 400
  assert drive.ask(boss, "POST", "/entries", cookie:, body: "{")?.status == 400
  assert drive.ask(boss, "GET", "/entries?after=x", cookie:)?.status == 400
  let seen = drive.until_answered(boss, cookie, 1)?
  assert seen.len() == 2
  assert seen[0].body == "How is the tea?" and seen[0].kind == .Owner
  assert seen[1].kind == .Boss and seen[1].answers == seen[0].seq and "How is the tea?" in seen[1].body
  let prompts = fs.children(root / "desk")? |> where .name.starts_with("prompt-")
  assert prompts.len() == 1
  let prompt = prompts[0].path.read_text()?
  for part in ["Guard the teapot.", "## Kettle\n\n  boiling", "## Missing\n\n  Unavailable:"] { assert part in prompt, part }
}

test a_waiting_page_is_told_at_once_while_others_are_served { |ctx|
  let root = ctx.temp_root
  let _ = drive.settings(ctx.xsh_bin, root)?
  (root / "desk/hold").write("")
  let boss = drive.start(ctx.xsh_bin, root)?
  let cookie = drive.join(ctx.xsh_bin, root, boss)?
  let got = ["wait", "wait", "speak"] |> par-map(jobs: 3) { |role|
    if role == "wait" {
      let started = time.monotonic()?
      let seen = drive.log(boss, cookie, "?after=0")?
      assert (time.monotonic()? - started) / 1000000 < 5000
      seen[0].body
    } else {
      time.sleep(500ms)
      let _ = drive.say(boss, cookie, 1, "news")?
      "news"
    }
  }
  assert got == ["news", "news", "news"]
}

test a_failing_model_is_reported_once_and_the_chat_goes_on { |ctx|
  let root = ctx.temp_root
  let _ = drive.settings(ctx.xsh_bin, root)?
  (root / "desk/fail").write("")
  let boss = drive.start(ctx.xsh_bin, root)?
  let cookie = drive.join(ctx.xsh_bin, root, boss)?
  let _ = drive.say(boss, cookie, 1, "first")?
  let failed = drive.until_answered(boss, cookie, 1)?[1]
  assert failed.kind == .Failure and "the model command failed" in failed.body and "refusal" in failed.body
  (root / "desk/fail").remove()
  let _ = drive.say(boss, cookie, 2, "second")?
  let seen = drive.until_answered(boss, cookie, 3)?
  assert seen.len() == 4 and seen[3].kind == .Boss
}

test a_killed_turn_runs_again_and_replies_once { |ctx|
  let root = ctx.temp_root
  let _ = drive.settings(ctx.xsh_bin, root)?
  (root / "desk/hold").write("")
  let boss = drive.start(ctx.xsh_bin, root)?
  let cookie = drive.join(ctx.xsh_bin, root, boss)?
  let _ = drive.say(boss, cookie, 1, "still there?")?
  drive.until_exists(root / "desk/running")
  process.kill(boss.process.pid, "KILL")
  let _ = wait boss.process
  (root / "desk/hold").remove()
  let again = drive.start(ctx.xsh_bin, root)?
  let _ = drive.until_answered(again, cookie, 1)?
  time.sleep(1s)
  assert drive.log(again, cookie)?.len() == 2
}

test a_message_sent_during_a_turn_gets_its_own_reply { |ctx|
  let root = ctx.temp_root
  let _ = drive.settings(ctx.xsh_bin, root)?
  (root / "desk/hold").write("")
  let boss = drive.start(ctx.xsh_bin, root)?
  let cookie = drive.join(ctx.xsh_bin, root, boss)?
  let _ = drive.say(boss, cookie, 1, "one")?
  drive.until_exists(root / "desk/running")
  let first = (root / "desk/running").read_text()?
  let _ = drive.say(boss, cookie, 2, "two")?
  (root / "desk/hold").remove()
  let seen = drive.until_answered(boss, cookie, 2)?
  assert [entry.answers ?? 0 for entry in seen] == [0, 0, 1, 2]
  let second = (root / "desk/running").read_text()?
  assert second != first
  let prompt = (root / f"desk/prompt-{second}").read_text()?
  let conversation = prompt.split("# Conversation")[1].split("# Your notes")[0]
  let one = conversation.find("Owner: one") ?? -1
  let reply = conversation.find("You: heard:") ?? -1
  let two = conversation.find("Owner: two") ?? -1
  assert one >= 0 and reply > one and two > reply, "the earlier exchange is missing from the conversation"
  let once = [line for line in conversation.split("\n") if rx"^\[[^]]+\] Owner: one$".matches(line)]
  assert once.len() == 1, "an answered message is presented again"
}

test stopping_boss_stops_its_model { |ctx|
  let root = ctx.temp_root
  let _ = drive.settings(ctx.xsh_bin, root)?
  (root / "desk/hold").write("")
  let boss = drive.start(ctx.xsh_bin, root)?
  let cookie = drive.join(ctx.xsh_bin, root, boss)?
  let _ = drive.say(boss, cookie, 1, "wait")?
  drive.until_exists(root / "desk/running")
  let model = (root / "desk/running").read_text()? as Int
  process.kill(boss.process.pid, "TERM")
  let _ = wait boss.process
  drive.until_gone(model)
}

# Sends every message until it is confirmed, as the page does, while the service is killed again and again.
test nothing_is_lost_or_doubled_when_boss_keeps_dying { |ctx|
  let root = ctx.temp_root
  let _ = drive.settings(ctx.xsh_bin, root)?
  var boss = drive.start(ctx.xsh_bin, root)?
  let cookie = drive.join(ctx.xsh_bin, root, boss)?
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
              let got = drive.say(boss, cookie, number, f"message {number}")?
              assert got.status == 200
              json.decode(got.text)?.require(drive.Kept)?.seq
            }
          }
          let _ = wait boss.process
          if let Ok(seq) = sent[1] {
            yield seq
            kept = true
          }
          boss = drive.start(ctx.xsh_bin, root)?
        } else {
          yield json.decode(drive.say(boss, cookie, number, f"message {number}")?.text)?.require(drive.Kept)?.seq
          kept = true
        }
        luck = (luck * 1103515245 + 12345) % 2147483648
      }
    }
  }
  let seen = drive.until_answered(boss, cookie, confirmed[-1])?
  let mine = [entry for entry in seen if entry.kind == .Owner]
  assert [entry.body for entry in mine] == [f"message {number}" for number in range(24)]
  assert [entry.seq for entry in mine] == confirmed
  assert [entry for entry in seen if entry.kind == .Failure] == []
}

test a_reply_that_cannot_be_saved_is_tried_again { |ctx|
  let root = ctx.temp_root
  let _ = drive.settings(ctx.xsh_bin, root)?
  (root / "desk/hold").write("")
  let boss = drive.start(ctx.xsh_bin, root)?
  let cookie = drive.join(ctx.xsh_bin, root, boss)?
  let _ = drive.say(boss, cookie, 1, "patience")?
  drive.until_exists(root / "desk/running")
  let db = store.open(root / "state")?
  db.begin(mode: .Immediate)
  (root / "desk/hold").remove()
  drive.until_text(root / "err", "a turn could not finish")
  db.rollback()
  assert drive.until_answered(boss, cookie, 1)?.len() == 2
}

test a_second_boss_is_refused { |ctx|
  let root = ctx.temp_root
  let file = drive.settings(ctx.xsh_bin, root)?
  let _ = drive.start(ctx.xsh_bin, root)?
  let xsh = ctx.xsh_bin
  let second = run.capture --text --timeout=20s $xsh main.xsh -- serve $file
  assert second.status.exited_with(1) and "another boss" in second.stderr
}

test bad_settings_are_named { |ctx|
  let root = ctx.temp_root
  let file = drive.settings(ctx.xsh_bin, root)?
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
