##! Stage 4: the goal scenario with a reboot, and backup and restore.

use boss.store
use boss.work
use fixtures.drive
use fs
use json
use process
use time
use xd.gate

type Expect = {body: Str, kind: store.Kind}

proc owner_only(path: Path) {
  let mode = fs.stat(path)?.mode
  assert mode % 64 == 0, f"{path} is accessible by others: {mode}"
  if path.is_dir() { for child in fs.children(path)? { owner_only(child.path) } }
}

proc until_items(place: Path, wanted: List[Str]) {
  let target = wanted.join(", ")
  for _ in range(1500) {
    let visit = gate.enter(place)?
    let names = [item.name for item in work.items(visit.db)?]
    gate.leave(visit)
    return Ok(()) when names == wanted
    time.sleep(20ms)
  }
  fail f"the open work items never became {target}"
}

pure ended() -> Map[Any] { {
  state: "succeeded", attention: "finished", pending_questions: [], acceptance_claim: "met", commits_since_base: 1,
  changed_paths: ["lid"], last_assistant_text: "The work is done.",
} }

test a_backup_restores_the_state_on_a_clean_directory { |ctx|
  let root = ctx.temp_root
  let file = drive.settings(ctx.xsh_bin, root)?
  let _ = drive.repository(root)?
  drive.act(root, [
    drive.opening("lid"),
    drive.Act(tool: "write_note", args: {name: "teapot", text: "It must not drip."}),
    drive.Act(tool: "set_timer", args: {minutes: 60, text: "Check the lid."}),
  ])
  drive.respond(root, "On it.")
  let boss = drive.start(ctx.xsh_bin, root)?
  let cookie = drive.join(ctx.xsh_bin, root, boss)?
  let posted = drive.say(boss, cookie, 1, "Repair the teapot.")?
  assert posted.status == 200
  let on_it = drive.until_said(boss, cookie, .Boss, "On it.")?
  assert on_it.answers == 1
  let _ = drive.until_said(boss, cookie, .Action, "Started a worker for lid")?
  let state = root / "state"
  let xsh = ctx.xsh_bin
  let refused = root / "backup-refused"
  let busy = run.capture --text --timeout=20s $xsh main.xsh -- backup $file $refused
  assert busy.status.exited_with(1) and "another boss uses" in busy.stderr, busy.stderr
  assert !refused.exists()?
  let before = drive.log(boss, cookie)?
  let db = store.open(state)?
  let note_names = [note.body for note in store.notes(db)?]
  let _ = db.close()
  assert note_names == ["It must not drip."]
  process.kill(boss.process.pid, "TERM")
  let _ = wait boss.process
  let visit = gate.enter(state / "work.xd")?
  work.set_timer(visit.db, "timer.due", work.Alarm(at: time.now() - 1000, text: "Water the plants."))
  let items_before = work.items(visit.db)?
  let timers_before = work.timers(visit.db)?
  gate.leave(visit)
  assert items_before.len() == 1 and items_before[0].name == "lid" and items_before[0].state?.lane != null
  assert "timer.due" in [timer.name for timer in timers_before]
  let backup = root / "backup"
  let saved = run.capture --text --timeout=20s $xsh main.xsh -- backup $file $backup
  assert saved.status.ok, saved.stderr
  assert (backup / "boss.sqlite").exists()? and (backup / "work.xd").exists()?
  assert (backup / "work/lid/ready").exists()? and !(backup / "lock").exists()?
  owner_only(backup)
  let clean = root / "clean"
  clean.mkdir()
  let orders = root / "orders.md"
  let clean_file = clean / "boss.toml"
  clean_file.write(file.read_text()?.replace("orders = \"orders.md\"", with: f"orders = \"{orders}\""))
  let loaded = run.capture --text --timeout=20s $xsh main.xsh -- restore $clean_file $backup
  assert loaded.status.ok, loaded.stderr
  owner_only(clean / "state")
  let twice = run.capture --text --timeout=20s $xsh main.xsh -- restore $clean_file $backup
  assert twice.status.exited_with(1) and "not empty" in twice.stderr, twice.stderr
  let restored_db = store.open(clean / "state")?
  let kept = store.latest(restored_db)?
  assert kept.len() == before.len()
  for index in range(before.len()) {
    assert kept[index].seq == before[index].seq and kept[index].id == before[index].id and kept[index].body == before[index].body
  }
  assert [note.body for note in store.notes(restored_db)?] == ["It must not drip."]
  let _ = restored_db.close()
  let check = gate.enter(clean / "state/work.xd")?
  let items_restored = work.items(check.db)?
  let timers_restored = work.timers(check.db)?
  gate.leave(check)
  assert items_restored.len() == 1 and items_restored[0].name == "lid"
  assert items_restored[0].state?.lane != null and items_restored[0].state?.stage == .Waiting
  assert "timer.due" in [timer.name for timer in timers_restored]
  assert "Check the lid." in [timer.text for timer in timers_restored]
  let restored = drive.start(ctx.xsh_bin, clean)?
  let rung = drive.until_said(restored, cookie, .Event, "Timer: Water the plants.")?
  let rung_reply = drive.until_said(restored, cookie, .Boss, "Timer: Water the plants.")?
  assert rung_reply.answers == rung.seq
  let timer_prompt = (root / f"desk/prompt-{(root / "desk/running").read_text()?}").read_text()?
  assert "It must not drip." in timer_prompt and "Check the lid." in timer_prompt
  drive.act(root, [
    drive.Act(tool: "look", args: {name: "lid"}),
    drive.Act(tool: "close_work", args: {name: "lid", text: "The lid is closed."}),
  ])
  drive.respond(root, "Finished: the lid is closed.")
  drive.report(root, ended())
  let ended_event = drive.until_said(restored, cookie, .Event, "The worker for lid ended: succeeded.")?
  let done = drive.until_said(restored, cookie, .Boss, "Finished: the lid is closed.")?
  assert done.answers == ended_event.seq
  let closed = drive.until_said(restored, cookie, .Action, "Closed lid: The lid is closed.")?
  assert "Its worktree is removed" in closed.body and !(root / "checkouts/teapot/.work/wt/boss-lid").exists()?
  time.sleep(1500ms)
  assert drive.turns(root)? == 3
  assert drive.launched(root)?.len() == 1
  let final = drive.log(restored, cookie)?
  for index in range(before.len()) {
    assert final[index].seq == before[index].seq and final[index].id == before[index].id
  }
  let started = [entry for entry in final if entry.kind == .Action and "Started a worker for lid" in entry.body]
  let closes = [entry for entry in final if entry.kind == .Action and "Closed lid: The lid is closed." in entry.body]
  let endings = [entry for entry in final if entry.kind == .Event and "The worker for lid ended: succeeded." in entry.body]
  let owners = [entry for entry in final if entry.kind == .Owner]
  assert started.len() == 1 and closes.len() == 1 and endings.len() == 1 and owners.len() == 1
  assert [entry.answers ?? 0 for entry in final if entry.answers != null] == [1, rung.seq, ended_event.seq]
  until_items(clean / "state/work.xd", [])
  let last = gate.enter(clean / "state/work.xd")?
  assert work.items(last.db)?.is_empty()
  assert "Check the lid." in [timer.text for timer in work.timers(last.db)?]
  gate.leave(last)
}

test the_goal_scenario_survives_a_reboot { |ctx|
  let root = ctx.temp_root
  let _ = drive.settings(ctx.xsh_bin, root)?
  let _ = drive.repository(root)?
  drive.act(root, [drive.opening("lid"), drive.opening("spout")])
  drive.respond(root, "Started workers for the lid and the spout.")
  var boss = drive.start(ctx.xsh_bin, root)?
  let cookie = drive.join(ctx.xsh_bin, root, boss)?
  let posted = drive.say(boss, cookie, 1, "Get the teapot finished. Only interrupt me for decisions that need my approval.")?
  assert posted.status == 200
  let first = drive.until_said(boss, cookie, .Boss, "Started workers for the lid and the spout.")?
  assert first.answers == 1
  let _ = drive.until_said(boss, cookie, .Action, "Started a worker for lid")?
  let _ = drive.until_said(boss, cookie, .Action, "Started a worker for spout")?
  let before_reboot = drive.log(boss, cookie)?
  assert drive.launched(root)?.len() == 2
  process.kill(boss.process.pid, "KILL")
  let _ = wait boss.process
  boss = drive.start(ctx.xsh_bin, root)?
  time.sleep(1500ms)
  assert drive.turns(root)? == 1
  assert drive.launched(root)?.len() == 2
  let after_reboot = drive.log(boss, cookie)?
  assert after_reboot.len() == before_reboot.len()
  for index in range(before_reboot.len()) {
    assert after_reboot[index].seq == before_reboot[index].seq and after_reboot[index].id == before_reboot[index].id
  }
  drive.act(root, [drive.Act(tool: "look", args: {name: "lid"})])
  drive.respond(root, "The worker asks whether it may cut the spout. Reply yes or no.")
  drive.report_worker(root, "lid", {
    state: "running", attention: "needs_attention", pending_questions: [{id: "q1", body: "May I cut the spout?"}],
  })
  let question = drive.until_said(boss, cookie, .Event, "It asks q1: May I cut the spout?")?
  let asking = drive.until_said(boss, cookie, .Boss, "Reply yes or no.")?
  assert asking.answers == question.seq
  drive.act(root, [
    drive.Act(tool: "look", args: {name: "spout"}),
    drive.Act(tool: "close_work", args: {name: "spout", text: "The spout is tight."}),
  ])
  drive.respond(root, "The spout is done and closed. I still need your decision about the lid.")
  drive.report_worker(root, "spout", ended())
  let spout_end = drive.until_said(boss, cookie, .Event, "The worker for spout ended: succeeded.")?
  let spout_reply = drive.until_said(boss, cookie, .Boss, "I still need your decision about the lid.")?
  assert spout_reply.answers == spout_end.seq
  let _ = drive.until_said(boss, cookie, .Action, "Closed spout: The spout is tight.")?
  let page = drive.log(boss, cookie)?
  let shown = [entry.body for entry in page].join("\n")
  assert "Started a worker for lid" in shown and "Started a worker for spout" in shown
  assert "It asks q1: May I cut the spout?" in shown and "Reply yes or no." in shown
  assert "Closed spout: The spout is tight." in shown
  until_items(root / "state/work.xd", ["lid"])
  let open = gate.enter(root / "state/work.xd")?
  assert [item.name for item in work.items(open.db)?] == ["lid"]
  assert work.items(open.db)?[0].state?.stage == .Waiting
  gate.leave(open)
  drive.act(root, [drive.Act(tool: "tell_worker", args: {name: "lid", text: "Yes, cut the spout.", question: "q1"})])
  drive.respond(root, "I passed your approval to the worker.")
  let approved = drive.say(boss, cookie, 2, "Yes, approve cutting the spout.")?
  assert approved.status == 200
  let approval_seq = json.decode(approved.text)?.require(drive.Kept)?.seq
  let passed = drive.until_said(boss, cookie, .Boss, "I passed your approval to the worker.")?
  assert passed.answers == approval_seq
  let _ = drive.until_said(boss, cookie, .Action, "Boss answered the worker for lid:\nYes, cut the spout.")?
  drive.act(root, [
    drive.Act(tool: "look", args: {name: "lid"}),
    drive.Act(tool: "close_work", args: {name: "lid", text: "The teapot is finished."}),
  ])
  drive.respond(root, "Finished: the teapot is fixed; the branch is ready for you.")
  drive.report_worker(root, "lid", ended())
  let lid_end = drive.until_said(boss, cookie, .Event, "The worker for lid ended: succeeded.")?
  let finished = drive.until_said(boss, cookie, .Boss, "Finished: the teapot is fixed")?
  assert finished.answers == lid_end.seq
  let _ = drive.until_said(boss, cookie, .Action, "Closed lid: The teapot is finished.")?
  assert !(root / "checkouts/teapot/.work/wt/boss-lid").exists()?
  assert !(root / "checkouts/teapot/.work/wt/boss-spout").exists()?
  time.sleep(1500ms)
  assert drive.turns(root)? == 5
  assert drive.launched(root)?.len() == 2
  let calls = [line for line in (root / "bench/calls").read_text()?.split("\n") if line != ""]
  assert [line for line in calls if line.starts_with("reply ")] == ["reply q1 Yes, cut the spout."]
  assert [line for line in calls if line.starts_with("steer ") or line.starts_with("resume ")].is_empty()
  assert [line for line in calls if line.starts_with("ack ")].len() == 2
  let final = drive.log(boss, cookie)?
  let owners = [entry for entry in final if entry.kind == .Owner]
  assert owners.len() == 2
  for owner in owners {
    assert [entry for entry in final if entry.answers == owner.seq].len() == 1
  }
  let wanted = [
    Expect(body: "Started a worker for lid", kind: store.Action),
    Expect(body: "Started a worker for spout", kind: store.Action),
    Expect(body: "The worker for lid ended: succeeded.", kind: store.Event),
    Expect(body: "The worker for spout ended: succeeded.", kind: store.Event),
    Expect(body: "Boss answered the worker for lid:", kind: store.Action),
    Expect(body: "Closed lid: The teapot is finished.", kind: store.Action),
    Expect(body: "Closed spout: The spout is tight.", kind: store.Action),
  ]
  for want in wanted {
    assert [entry for entry in final if entry.kind == want.kind and want.body in entry.body].len() == 1
  }
  assert [entry for entry in final if entry.kind == .Boss].len() == 5
  assert [entry for entry in final if entry.kind == .Failure].is_empty()
  let kinds: List[store.Kind] = [
    store.Owner, store.Boss, store.Event, store.Boss, store.Event, store.Boss, store.Owner, store.Boss, store.Event,
    store.Boss,
  ]
  assert [entry.kind for entry in final if entry.kind != .Action] == kinds
  until_items(root / "state/work.xd", [])
  let last = gate.enter(root / "state/work.xd")?
  assert work.items(last.db)?.is_empty()
  gate.leave(last)
}
