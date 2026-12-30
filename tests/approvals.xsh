##! Merge approvals: asking, owner decisions from a paired device, a changed pull request, and one merge.

use boss.approvals
use boss.store
use bytes
use fixtures.drive
use fs
use hash
use json
use mcp.client
use process
use time

const HEAD = "0123456789abcdef0123456789abcdef01234567"
const NEXT = "fedcba9876543210fedcba9876543210fedcba98"

type Scene = {root: Path, boss: drive.Running, cookie: Str}

proc open(ctx: TestContext) -> Result[Scene, Error] {
  let root = ctx.temp_root
  let _ = drive.settings(ctx.xsh_bin, root)?
  let _ = drive.repository(root)?
  drive.forge_pr(root, .Open, HEAD)
  let boss = drive.start(ctx.xsh_bin, root)?
  let cookie = drive.join(ctx.xsh_bin, root, boss)?
  Ok(Scene(root:, boss:, cookie:))
}

proc request_approval(root: Path, boss: drive.Running, cookie: Str) -> Result[Str, Error] {
  drive.act(root, [drive.approval_request("acme/teapot", "7", HEAD)])
  let _ = drive.say(boss, cookie, 1, "Open a pull request.")?
  let entry = drive.until_said(boss, cookie, .Ask, "acme/teapot")?
  assert entry.answers == null, "an ask entry must not answer anything"
  assert "pull request 7" in entry.body and HEAD in entry.body
  let found = rx"approve ([0-9a-f]{8})".captures(entry.body)
  assert !found.is_empty(), entry.body
  Ok(found[1])
}

proc stored(root: Path, id: Str) -> Result[approvals.Approval, Error] {
  let db = store.open(root / "state")?
  defer { let _ = db.close() }
  let approval = approvals.get(db, id)?
  return Ok(approval) when approval != null
  fail f"approval {id} is missing"
}

proc state_of(root: Path, id: Str) -> Result[approvals.State, Error] {
  Ok(stored(root, id)?.state)
}

proc count_actions(boss: drive.Running, cookie: Str, wanted: Str) -> Result[Int, Error] {
  Ok([entry for entry in drive.log(boss, cookie)? if entry.kind == .Action and wanted in entry.body].len())
}

test an_approval_request_shows_on_the_page { |ctx|
  let scene = open(ctx)?
  let id = request_approval(scene.root, scene.boss, scene.cookie)?
  let seen = drive.log(scene.boss, scene.cookie)?
  let asked = [entry for entry in seen if entry.kind == .Ask]
  assert asked.len() == 1 and asked[0].answers == null
  assert f"approve {id}" in asked[0].body and f"deny {id}" in asked[0].body
  assert state_of(scene.root, id)? == .Asked
  assert drive.merges(scene.root)?.is_empty()
}

test an_approved_pull_request_merges_once { |ctx|
  let scene = open(ctx)?
  let id = request_approval(scene.root, scene.boss, scene.cookie)?
  let _ = drive.say(scene.boss, scene.cookie, 2, f"approve {id}")?
  let _ = drive.until_said(scene.boss, scene.cookie, .Action, f"Merged acme/teapot pull request 7 at {HEAD}.")?
  assert drive.merges(scene.root)? == [f"merge acme/teapot 7 {HEAD}"]
  assert state_of(scene.root, id)? == .Merged
  let bound = hash.sha256(bytes.from_text(f"merge\nacme/teapot\n7\n{HEAD}")).hex()
  assert stored(scene.root, id)?.digest == bound
  assert drive.say(scene.boss, scene.cookie, 2, f"approve {id}")?.status == 200
  assert drive.say(scene.boss, scene.cookie, 3, f"approve {id}")?.status == 200
  let _ = drive.until_said(scene.boss, scene.cookie, .Action, f"Approval {id} was already merged.")?
  time.sleep(500ms)
  assert drive.merges(scene.root)?.len() == 1
  assert count_actions(scene.boss, scene.cookie, "Merged acme/teapot pull request 7")? == 1
  assert state_of(scene.root, id)? == .Merged
}

test two_repeated_approvals_merge_once { |ctx|
  let scene = open(ctx)?
  let id = request_approval(scene.root, scene.boss, scene.cookie)?
  (scene.root / "bench/hold-merge").write("")
  let posted = ["one", "two"] |> par-map(jobs: 2) { |word|
    if word == "one" { drive.say(scene.boss, scene.cookie, 2, f"approve {id}")? } else {
      time.sleep(50ms)
      drive.say(scene.boss, scene.cookie, 3, f"approve {id}")?
    }
  }
  assert posted[0].status == 200 and posted[1].status == 200
  drive.until_exists(scene.root / "bench/hold-merge.reached")
  (scene.root / "bench/hold-merge").remove()
  let _ = drive.until_said(scene.boss, scene.cookie, .Action, "Merged acme/teapot pull request 7")?
  time.sleep(500ms)
  assert drive.merges(scene.root)?.len() == 1
  assert state_of(scene.root, id)? == .Merged
}

test a_denial_is_reported_and_merges_nothing { |ctx|
  let scene = open(ctx)?
  let id = request_approval(scene.root, scene.boss, scene.cookie)?
  let _ = drive.say(scene.boss, scene.cookie, 2, f"deny {id}")?
  let denied = drive.until_said(scene.boss, scene.cookie, .Action, f"Denied approval {id}")?
  assert "nothing is merged" in denied.body
  assert state_of(scene.root, id)? == .Denied
  assert drive.merges(scene.root)?.is_empty()
  let _ = drive.say(scene.boss, scene.cookie, 3, f"approve {id}")?
  let _ = drive.until_said(scene.boss, scene.cookie, .Action, f"Approval {id} was denied; ask again.")?
  assert drive.merges(scene.root)?.is_empty()
}

test a_changed_head_voids_its_approval { |ctx|
  let scene = open(ctx)?
  let id = request_approval(scene.root, scene.boss, scene.cookie)?
  drive.forge_pr(scene.root, .Open, NEXT)
  let _ = drive.say(scene.boss, scene.cookie, 2, f"approve {id}")?
  let voided = drive.until_said(scene.boss, scene.cookie, .Event, f"Approval {id} is void")?
  assert "head moved" in voided.body and HEAD in voided.body and NEXT in voided.body
  time.sleep(500ms)
  assert drive.merges(scene.root)?.is_empty()
  assert state_of(scene.root, id)? == .Void
}

test a_closed_pull_request_voids_its_approval { |ctx|
  let scene = open(ctx)?
  let id = request_approval(scene.root, scene.boss, scene.cookie)?
  drive.forge_pr(scene.root, .Closed, HEAD)
  let _ = drive.say(scene.boss, scene.cookie, 2, f"approve {id}")?
  let voided = drive.until_said(scene.boss, scene.cookie, .Event, f"Approval {id} is void")?
  assert "closed" in voided.body
  time.sleep(500ms)
  assert drive.merges(scene.root)?.is_empty()
  assert state_of(scene.root, id)? == .Void
}

test a_different_landed_head_voids_approval_without_a_merge { |ctx|
  let scene = open(ctx)?
  let id = request_approval(scene.root, scene.boss, scene.cookie)?
  drive.forge_pr(scene.root, .Landed, NEXT)
  let _ = drive.say(scene.boss, scene.cookie, 2, f"approve {id}")?
  let event = drive.until_said(scene.boss, scene.cookie, .Event, f"Approval {id} is void")?
  assert HEAD in event.body and NEXT in event.body and "nothing was merged" not in event.body
  assert drive.merges(scene.root)?.is_empty()
  assert count_actions(scene.boss, scene.cookie, "pull request 7")? == 0
  assert state_of(scene.root, id)? == .Void
}

proc interrupt_merge(scene: Scene) -> Result[Str, Error] {
  (scene.root / "bench/hold-merge").write("")
  let id = request_approval(scene.root, scene.boss, scene.cookie)?
  let _ = drive.say(scene.boss, scene.cookie, 2, f"approve {id}")?
  drive.until_exists(scene.root / "bench/hold-merge.reached")
  assert drive.merges(scene.root)?.len() == 1
  process.kill(scene.boss.process.pid, "KILL")
  let _ = wait scene.boss.process
  (scene.root / "bench/hold-merge").remove()
  Ok(id)
}

test recovery_rejects_a_different_landed_head_without_retrying { |ctx|
  let scene = open(ctx)?
  let id = interrupt_merge(scene)?
  drive.forge_pr(scene.root, .Landed, NEXT)
  let boss = drive.start(ctx.xsh_bin, scene.root)?
  let event = drive.until_said(boss, scene.cookie, .Event, f"Approval {id} is void")?
  assert HEAD in event.body and NEXT in event.body and "nothing was merged" not in event.body
  assert drive.merges(scene.root)?.len() == 1
  assert count_actions(boss, scene.cookie, "pull request 7")? == 0
  assert state_of(scene.root, id)? == .Void
}

test a_kill_after_the_merge_call_reports_once_without_merging_again { |ctx|
  let scene = open(ctx)?
  let id = interrupt_merge(scene)?
  let boss = drive.start(ctx.xsh_bin, scene.root)?
  let _ = drive.until_said(boss, scene.cookie, .Action, f"Already merged acme/teapot pull request 7 at {HEAD}.")?
  time.sleep(1s)
  assert drive.merges(scene.root)?.len() == 1
  assert count_actions(boss, scene.cookie, "pull request 7")? == 1
  assert state_of(scene.root, id)? == .Merged
}

test an_unpaired_device_cannot_approve { |ctx|
  let scene = open(ctx)?
  let id = request_approval(scene.root, scene.boss, scene.cookie)?
  let forged = json.encode({id: drive.id(9), body: f"approve {id}"})?
  assert drive.ask(scene.boss, "POST", "/entries", body: forged)?.status == 401
  assert drive.ask(scene.boss, "POST", "/entries", cookie: "__Host-boss=0000", body: forged)?.status == 401
  time.sleep(500ms)
  assert state_of(scene.root, id)? == .Asked
  assert drive.merges(scene.root)?.is_empty()
  let _ = drive.say(scene.boss, scene.cookie, 2, f"approve {id}")?
  let _ = drive.until_said(scene.boss, scene.cookie, .Action, "Merged acme/teapot pull request 7")?
  assert drive.merges(scene.root)?.len() == 1
}

test the_model_gets_no_tool_to_approve_or_merge { |ctx|
  let scene = open(ctx)?
  let id = request_approval(scene.root, scene.boss, scene.cookie)?
  let options = client.options("test", "1")
  let connection = client.start([ctx.xsh_bin.display(), p"tools.xsh".resolve()?.display(), "--", (scene.root / "boss.toml").display(), "0"], options)?
  defer { let _ = client.close(connection) }
  let names = [tool.get("name")?.require(Str)? for tool in client.tools(connection)?]
  assert "approve" not in names and "deny" not in names, "the model has a tool to decide an approval"
  assert "merge" not in names and "post_owner" not in names, "the model has a tool to merge or post as the owner"
  assert "request_approval" in names
  assert client.call(connection, "approve", {id: id}) is Err(_)
  assert client.call(connection, "merge", {repository: "acme/teapot", pull: "7", head: HEAD}) is Err(_)
  assert state_of(scene.root, id)? == .Asked
  assert drive.merges(scene.root)?.is_empty()
}

test asking_without_merge_config_is_refused { |ctx|
  let root = ctx.temp_root
  let _ = drive.settings(ctx.xsh_bin, root, merge: false)?
  let _ = drive.repository(root)?
  let boss = drive.start(ctx.xsh_bin, root)?
  let cookie = drive.join(ctx.xsh_bin, root, boss)?
  drive.act(root, [drive.approval_request("acme/teapot", "7", HEAD)])
  let posted = drive.say(boss, cookie, 1, "Merge it.")?
  let seq = json.decode(posted.text)?.require(drive.Kept)?.seq
  let _ = drive.until_answered(boss, cookie, seq)?
  let said = (root / f"desk/did-{(root / "desk/running").read_text()?}").read_text()?
  assert "merging is not configured" in said
  assert [entry for entry in drive.log(boss, cookie)? if entry.kind == .Ask].is_empty()
  assert drive.merges(root)?.is_empty()
}

test a_replaced_turn_cannot_ask_for_approval { |ctx|
  let scene = open(ctx)?
  drive.act(scene.root, [drive.approval_request("acme/teapot", "7", HEAD)])
  (scene.root / "desk/hold").write("")
  let _ = drive.say(scene.boss, scene.cookie, 1, "Ask the owner.")?
  drive.until_exists(scene.root / "desk/running")
  let first = (scene.root / "desk/running").read_text()?
  process.kill(scene.boss.process.pid, "KILL")
  let _ = wait scene.boss.process
  let boss = drive.start(ctx.xsh_bin, scene.root)?
  for _ in range(1500) {
    break when (scene.root / "desk/running").read_text()? != first
    time.sleep(20ms)
  }
  (scene.root / "desk/hold").remove()
  let _ = drive.until_answered(boss, scene.cookie, 1)?
  drive.until_gone(first as Int)
  time.sleep(1s)
  assert "this turn is over" in (scene.root / f"desk/did-{first}").read_text()?
  assert [entry for entry in drive.log(boss, scene.cookie)? if entry.kind == .Ask].is_empty()
  let db = store.open(scene.root / "state")?
  defer { let _ = db.close() }
  assert db.query("SELECT count(*) FROM approval")?.rows[0][0].require(Int)? == 0
}
