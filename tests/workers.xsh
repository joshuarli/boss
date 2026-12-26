##! Work items, events, timers and notes, with a real Git repository and a scripted worker bridge.

use boss.store
use boss.work
use fixtures.drive
use fs
use json
use process
use time
use xd.gate

pure ended() -> Map[Any] { {
  state: "succeeded", attention: "finished", pending_questions: [], acceptance_claim: "met", commits_since_base: 1,
  changed_paths: ["lid"], last_assistant_text: "The lid is closed.",
} }

type Scene = {boss: drive.Running, cookie: Str}

proc open(ctx: TestContext) -> Result[Scene, Error] {
  let root = ctx.temp_root
  let _ = drive.settings(ctx.xsh_bin, root)?
  let _ = drive.repository(root)?
  let boss = drive.start(ctx.xsh_bin, root)?
  Ok(Scene(boss:, cookie: drive.join(ctx.xsh_bin, root, boss)?))
}

proc prompt(root: Path) -> Result[Str, Error] {
  let turn = (root / "desk/running").read_text()?
  (root / f"desk/prompt-{turn}").read_text()
}

test a_worker_runs_until_boss_closes_its_work { |ctx|
  let root = ctx.temp_root
  let scene = open(ctx)?
  drive.act(root, [drive.opening("lid")])
  let _ = drive.say(scene.boss, scene.cookie, 1, "Close the lid.")?
  let _ = drive.until_said(scene.boss, scene.cookie, .Action, "Started a worker for lid, on branch boss/lid.")?
  let tree = root / "checkouts/teapot/.work/wt/boss-lid"
  assert (tree / "lid").read_text()? == "open\n"
  (tree / "lid").write("closed\n")
  run git -C $tree -c user.name=t -c "user.email=t@example.net" commit --quiet -am "fix: close the lid"
  run git -C $tree push --quiet origin HEAD 2> /dev/null
  drive.act(root, [
    drive.Act(tool: "look", args: {name: "lid"}), drive.Act(tool: "close_work", args: {name: "lid", text: "The lid is closed."}),
  ])
  (root / "desk/quiet").write("")
  drive.report(root, ended())
  let news = drive.until_said(scene.boss, scene.cookie, .Event, "The worker for lid ended: succeeded.")?
  assert "acceptance: met" in news.body and "The lid is closed." in news.body
  let closed = drive.until_said(scene.boss, scene.cookie, .Action, "Closed lid: The lid is closed.")?
  assert "Its worktree is removed" in closed.body and !tree.exists()?
  let seen = drive.log(scene.boss, scene.cookie)?
  assert [entry.kind for entry in seen if entry.kind != .Action] == [store.Owner, store.Boss, store.Event, store.Quiet]
  let last = prompt(root)?
  assert "lid: Close the lid. acme/teapot, worker" in last and "waits for you (succeeded)" in last
  assert "The worker for lid ended" in last.split("# New messages and events")[1]
  let looked = (root / f"desk/did-{(root / "desk/running").read_text()?}").read_text()?
  assert "+closed" in looked and "fix: close the lid" in looked
  time.sleep(1500ms)
  assert drive.turns(root)? == 2 and drive.launched(root)?.len() == 1
}

proc interrupted(ctx: TestContext, hold: Str, release_first: Bool) {
  let root = ctx.temp_root
  let scene = open(ctx)?
  drive.act(root, [drive.opening("lid")])
  (root / "bench" / hold).write("")
  let _ = drive.say(scene.boss, scene.cookie, 1, "Close the lid.")?
  drive.until_exists(root / f"bench/{hold}.reached")
  process.kill(scene.boss.process.pid, "KILL")
  let _ = wait scene.boss.process
  if release_first { (root / "bench" / hold).remove() }
  let again = drive.start(ctx.xsh_bin, root)?
  if !release_first {
    time.sleep(1500ms)
    (root / "bench" / hold).remove()
  }
  let _ = drive.until_said(again, scene.cookie, .Action, "Started a worker for lid")?
  time.sleep(2500ms)
  assert drive.launched(root)?.len() == 1
  let started = [entry for entry in drive.log(again, scene.cookie)? if "Started a worker" in entry.body]
  assert started.len() == 1
  drive.report(root, ended())
  let _ = drive.until_said(again, scene.cookie, .Event, "The worker for lid ended: succeeded.")?
}

test a_kill_before_the_worker_starts_leaves_one_worker { |ctx| interrupted(ctx, "hold-before", true)? }

test a_kill_while_two_starts_race_leaves_one_worker { |ctx| interrupted(ctx, "hold-before", false)? }

test a_kill_after_the_worker_started_leaves_one_worker { |ctx| interrupted(ctx, "hold-after", true)? }

test a_question_wakes_boss_and_gets_its_answer { |ctx|
  let root = ctx.temp_root
  let scene = open(ctx)?
  drive.act(root, [drive.opening("lid")])
  let _ = drive.say(scene.boss, scene.cookie, 1, "Close the lid.")?
  let _ = drive.until_said(scene.boss, scene.cookie, .Action, "Started a worker for lid")?
  drive.act(root, [drive.Act(tool: "tell_worker", args: {name: "lid", text: "Clockwise."})])
  drive.report(root, {state: "running", attention: "needs_attention", pending_questions: [{id: "q1", body: "Which way?"}]})
  let _ = drive.until_said(scene.boss, scene.cookie, .Event, "It asks: Which way?")?
  let _ = drive.until_said(scene.boss, scene.cookie, .Action, "Boss answered the worker for lid:\nClockwise.")?
  assert "reply q1 Clockwise." in (root / "bench/calls").read_text()?
  drive.act(root, [drive.Act(tool: "tell_worker", args: {name: "lid", text: "Tighter."})])
  drive.report(root, ended())
  let _ = drive.until_said(scene.boss, scene.cookie, .Action, "Boss continued the worker for lid:\nTighter.")?
  drive.report(root, ended())
  for _ in range(500) {
    break when drive.turns(root)? == 4
    time.sleep(20ms)
  }
  assert drive.turns(root)? == 4, "the same end after another round is news again"
}

test nothing_new_means_no_model_run { |ctx|
  let root = ctx.temp_root
  let scene = open(ctx)?
  drive.act(root, [drive.opening("lid"), drive.Act(tool: "set_timer", args: {minutes: 60, text: "Look again."})])
  let _ = drive.say(scene.boss, scene.cookie, 1, "Close the lid.")?
  let _ = drive.until_said(scene.boss, scene.cookie, .Action, "Started a worker for lid")?
  time.sleep(4s)
  assert drive.turns(root)? == 1, "a running worker is no news"
  (root / "desk/quiet").write("")
  drive.report(root, ended())
  let _ = drive.until_said(scene.boss, scene.cookie, .Quiet, "")?
  time.sleep(4s)
  assert drive.turns(root)? == 2, "an ended worker is news once"
}

test a_timer_wakes_boss_once { |ctx|
  let root = ctx.temp_root
  let scene = open(ctx)?
  let visit = gate.enter(root / "state/work.xd")?
  work.set_timer(visit.db, "timer.1", work.Alarm(at: time.now() + 1500, text: "Water the plants."))
  work.set_timer(visit.db, "timer.2", work.Alarm(at: time.now() + 1500, text: "Never."))
  work.drop_timer(visit.db, "timer.2")
  gate.leave(visit)
  process.kill(scene.boss.process.pid, "KILL")
  let _ = wait scene.boss.process
  let again = drive.start(ctx.xsh_bin, root)?
  let rung = drive.until_said(again, scene.cookie, .Event, "Timer: Water the plants.")?
  let _ = drive.until_answered(again, scene.cookie, rung.seq)?
  time.sleep(1s)
  assert drive.log(again, scene.cookie)?.len() == 2 and drive.turns(root)? == 1
}

test a_replaced_turn_cannot_act { |ctx|
  let root = ctx.temp_root
  let scene = open(ctx)?
  drive.act(root, [drive.opening("lid"), drive.Act(tool: "write_note", args: {name: "lid", text: "It squeaks."})])
  (root / "desk/hold").write("")
  let _ = drive.say(scene.boss, scene.cookie, 1, "Close the lid.")?
  drive.until_exists(root / "desk/running")
  let first = (root / "desk/running").read_text()?
  process.kill(scene.boss.process.pid, "KILL")
  let _ = wait scene.boss.process
  let again = drive.start(ctx.xsh_bin, root)?
  for _ in range(1500) {
    break when (root / "desk/running").read_text()? != first
    time.sleep(20ms)
  }
  (root / "desk/hold").remove()
  drive.until_text(root / f"desk/did-{first}", "this turn is over")
  let _ = drive.until_answered(again, scene.cookie, 1)?
  time.sleep(1s)
  assert drive.launched(root)?.is_empty()
  assert store.notes(store.open(root / "state")?)?.is_empty()
}

test notes_and_open_work_reach_the_next_turn { |ctx|
  let root = ctx.temp_root
  let scene = open(ctx)?
  drive.act(root, [
    drive.opening("lid"), drive.opening("lid"), drive.opening("spout"), drive.opening("handle"),
    drive.Act(tool: "write_note", args: {name: "teapot", text: "It must not drip."}),
    drive.Act(tool: "start_worker", args: {...drive.opening("other").args, repository: "acme/kettle"}),
  ])
  let _ = drive.say(scene.boss, scene.cookie, 1, "Repair the teapot.")?
  let _ = drive.until_answered(scene.boss, scene.cookie, 1)?
  let said = (root / f"desk/did-{(root / "desk/running").read_text()?}").read_text()?.split("\n")
  assert [line for line in said if "\"isError\":true" in line].len() == 2
  assert "2 work items are open" in said[3] and "no repository acme/kettle" in said[5]
  let _ = drive.say(scene.boss, scene.cookie, 2, "How is it?")?
  for _ in range(500) {
    break when drive.turns(root)? == 2
    time.sleep(20ms)
  }
  let last = prompt(root)?
  assert "It must not drip." in last and "- lid: Close the lid." in last and "- spout: Close the lid." in last
  assert "# Repositories that workers can use\n\nacme/teapot" in last
}

test a_worker_that_cannot_start_is_news { |ctx|
  let root = ctx.temp_root
  let scene = open(ctx)?
  let checkout = root / "checkouts/teapot"
  run git -C $checkout branch boss/lid
  drive.act(root, [drive.opening("lid")])
  let _ = drive.say(scene.boss, scene.cookie, 1, "Close the lid.")?
  let news = drive.until_said(scene.boss, scene.cookie, .Event, "No worker started for lid")?
  assert "exists already" in news.body and drive.launched(root)?.is_empty()
}

test an_event_outlives_a_failed_turn { |ctx|
  let root = ctx.temp_root
  let scene = open(ctx)?
  drive.act(root, [drive.opening("lid")])
  let _ = drive.say(scene.boss, scene.cookie, 1, "Close the lid.")?
  let _ = drive.until_said(scene.boss, scene.cookie, .Action, "Started a worker for lid")?
  (root / "desk/fail").write("")
  drive.report(root, ended())
  drive.until_text(root / "err", "a turn failed")
  let asked = drive.say(scene.boss, scene.cookie, 2, "Well?")?
  let seq = json.decode(asked.text)?.require(drive.Kept)?.seq
  let failure = drive.until_answered(scene.boss, scene.cookie, seq)?[-1]
  assert failure.kind == .Failure
  (root / "desk/fail").remove()
  let _ = drive.say(scene.boss, scene.cookie, 3, "Again?")?
  for _ in range(500) {
    break when [entry for entry in drive.log(scene.boss, scene.cookie)? if entry.kind == .Boss].len() == 2
    time.sleep(20ms)
  }
  let fresh = prompt(root)?.split("# New messages and events")[1]
  assert "The worker for lid ended" in fresh and "Again?" in fresh and "Well?" not in fresh
}
