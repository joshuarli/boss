#!/usr/bin/env xsh
##! The tools of one turn, as an MCP server on standard input and output. Usage: tools.xsh SETTINGS TURN
##!
##! A tool only writes down what Boss should do. The service carries it out. A turn that has been replaced can change
##! nothing any more, even if its model still runs.

use boss.approvals
use boss.bridge
use boss.config
use boss.store
use boss.work
use json
use mcp
use mcp.stdio
use random
use time
use xd.gate

const DIFF_SIZE = 60000
# In bytes. xd keeps a text with its work item, and refuses more than 65,536 bytes of JSON.
const TEXT_SIZE = 20000
const NOTE_SIZE = 4000
const NOTES = 50

type StartWorker = {name: Str, repository: Str, tier: bridge.Tier, title: Str, brief: Str, paths: List[Str], proof: Str, stop_on: List[Str]}
type Named = {name: Str}
type Instruction = {name: Str, text: Str}
type Answer = {name: Str, text: Str, question: Str?}
type SetTimer = {minutes: Int, text: Str}
type ApprovalRequest = {repository: Str, pull: Str, head: Str}

let settings = config.read(fp"{args.get(0)?}")?
let turn = args.get(1)? as Int

pure unfit(why: Str) -> Error { error.failure(why) }

pure clipped(text: Str, limit: Int) -> Str {
  if text.count_chars() <= limit { text } else { f"{text[..limit]}\n[cut]" }
}

pure fitting(text: Str, limit: Int) -> Result[Str, Error] {
  return Err(unfit(f"the text is longer than {limit} bytes")) when text.byte_len() > limit
  Ok(text)
}

proc start_worker(call: mcp.Call) -> Result[Map[Any], Error] {
  let asked = call.args.require(StartWorker)?
  return Err(unfit("a name has 1 to 40 lowercase letters, digits and hyphens, and starts with a letter")) unless rx"^[a-z][a-z0-9-]{0,39}$".matches(asked.name)
  return Err(unfit("a scout changes nothing, so its paths are empty; every other worker needs the paths it may change")) when asked.tier == .Scout != asked.paths.is_empty()
  return Err(unfit(f"there is no repository {asked.repository}")) unless asked.repository in bridge.repositories(settings.workers)?
  let visit = work.enter(settings.state, turn)?
  defer { let _ = gate.leave(visit) }
  work.open(visit.db, asked.name, bridge.Job(
    repository: asked.repository, tier: asked.tier, title: asked.title, brief: fitting(asked.brief, TEXT_SIZE)?, paths: asked.paths,
    proof: asked.proof, stop_on: asked.stop_on,
  ), settings.workers.most)
  Ok(mcp.text(f"{asked.name} is on its way. An event wakes you if it cannot start, asks something or ends."))
}

proc look(call: mcp.Call) -> Result[Map[Any], Error] {
  let name = call.args.require(Named)?.name
  let visit = work.enter(settings.state, turn)?
  let found = try { [item for item in work.items(visit.db)? if item.name == name] }
  gate.leave(visit)
  let items = found?
  return Err(unfit(f"there is no open work item {name}")) when items.is_empty()
  let lane = items[0].state?.lane
  return Ok(mcp.text(f"{name} is starting. It has no worker yet.")) when lane == null
  let status = json.encode(bridge.status(settings.workers, lane)?)?
  Ok(mcp.text(f"Status: {status}\n\nChanges since {lane.base}:\n\n{clipped(bridge.changes(lane)?, DIFF_SIZE)}"))
}

proc instruct(act: work.Act, asked: Answer) -> Result[Map[Any], Error] {
  let visit = work.enter(settings.state, turn)?
  defer { let _ = gate.leave(visit) }
  work.instruct(visit.db, asked.name, act, asked.question, fitting(asked.text, TEXT_SIZE)?)
  Ok(mcp.text("Accepted. The log will show the outcome, and an event wakes you if it fails."))
}

proc tell_worker(call: mcp.Call) -> Result[Map[Any], Error] { instruct(.Tell, call.args.require()?) }

proc stop_worker(call: mcp.Call) -> Result[Map[Any], Error] {
  let asked = call.args.require(Instruction)?
  instruct(.Stop, Answer(question: null, ...asked))
}

proc close_work(call: mcp.Call) -> Result[Map[Any], Error] {
  let asked = call.args.require(Instruction)?
  instruct(.Close, Answer(question: null, ...asked))
}

proc write_note(call: mcp.Call) -> Result[Map[Any], Error] {
  let asked = call.args.require(Instruction)?
  let visit = work.enter(settings.state, turn)?
  defer { let _ = gate.leave(visit) }
  let db = store.open(settings.state)?
  defer { let _ = db.close() }
  let known = [note.name for note in store.notes(db)?]
  return Err(unfit(f"there are {NOTES} notes already; merge or empty one first")) when asked.name not in known and known.len() >= NOTES
  store.write_note(db, fitting(asked.name.trim(), 60)?, fitting(asked.text.trim(), NOTE_SIZE)?)
  Ok(mcp.text(if asked.text.trim() == "" { "Forgotten." } else { "Kept." }))
}

proc set_timer(call: mcp.Call) -> Result[Map[Any], Error] {
  let asked = call.args.require(SetTimer)?
  return Err(unfit("a timer runs for 1 minute to 60 days")) when asked.minutes < 1 or asked.minutes > 86400
  let visit = work.enter(settings.state, turn)?
  defer { let _ = gate.leave(visit) }
  let name = f"timer.{random.secure_bytes(4)?.hex()}"
  work.set_timer(visit.db, name, work.Alarm(at: time.now() + asked.minutes * 60000, text: fitting(asked.text, NOTE_SIZE)?))
  Ok(mcp.text(f"{name} is set."))
}

proc drop_timer(call: mcp.Call) -> Result[Map[Any], Error] {
  let name = call.args.require(Named)?.name
  let visit = work.enter(settings.state, turn)?
  defer { let _ = gate.leave(visit) }
  work.drop_timer(visit.db, name)
  Ok(mcp.text("Dropped."))
}

proc request_approval(call: mcp.Call) -> Result[Map[Any], Error] {
  let asked = call.args.require(ApprovalRequest)?
  return Err(unfit("merging is not configured")) when settings.merge == null
  return Err(unfit(f"there is no repository {asked.repository}")) unless asked.repository in bridge.repositories(settings.workers)?
  let pull = asked.pull.trim()
  return Err(unfit("give the pull request number or address without spaces")) unless rx"^[^\s]{1,200}$".matches(pull)
  return Err(unfit("head must be a lowercase commit SHA of 40 or 64 hex digits")) unless rx"^[0-9a-f]{40}([0-9a-f]{24})?$".matches(asked.head)
  let visit = work.enter(settings.state, turn)?
  defer { let _ = gate.leave(visit) }
  let db = store.open(settings.state)?
  defer { let _ = db.close() }
  let approval = approvals.ask(db, asked.repository, pull, asked.head)?
  Ok(mcp.text(f"Asked the owner to approve merging {approval.repository} pull request {approval.pull} at commit {approval.head} (approval {approval.id}). The chat will show the decision; Boss merges only if the owner approves at that exact commit."))
}

stdio.serve(mcp.server("boss", "2", tools: [
  mcp.tool("start_worker", """Open a work item and start one coding agent for it, in its own worktree and branch, from the
repository's default branch. The agent sees only this call, so the brief says the outcome, the facts it needs, what it must
not do, and to commit and push its branch. paths: the exact files or directories it may change, at most 20, empty for a
scout. proof: one command and its expected result that shows the work is done. stop_on: when it must stop and report. tier:
scout reads files only and runs no commands, so its proof is what its report must contain; mechanic makes small prescribed changes, worker does ordinary coding, expert does hard design or review.""",
    start_worker, input: json.schema(StartWorker)),
  mcp.tool("look", "Read the full status of a work item's worker and every change it made. Do this before you judge its work.",
    look, input: json.schema(Named)),
  mcp.tool("tell_worker", """Send text to the worker of a work item. It corrects the worker while it runs, or continues it after
it ended. To answer a question, give its ID as question; a worker that asks takes nothing else. A worker can be corrected twice and continued a few times.""",
    tell_worker, input: json.schema(Answer)),
  mcp.tool("stop_worker", "End the running worker of a work item. text: why. Its changes stay.", stop_worker, input: json.schema(Instruction)),
  mcp.tool("close_work", """Close a work item whose worker has ended. text: the result in one or two sentences. The branch
stays, and the worktree goes when everything in it is pushed. Nothing is merged.""",
    close_work, input: json.schema(Instruction)),
  mcp.tool("write_note", """Remember something for later turns, under a short name such as a project's. It replaces the note of
that name; an empty text forgets it. Keep goals, decisions and open points here, because old chat leaves your view.""",
    write_note, input: json.schema(Instruction)),
  mcp.tool("set_timer", "Wake yourself after some minutes. text: what to do then.", set_timer, input: json.schema(SetTimer)),
  mcp.tool("drop_timer", "Drop a running timer by its name.", drop_timer, input: json.schema(Named)),
  mcp.tool("request_approval", """Ask the owner in the chat to approve merging one pull request at an exact commit. repository:
owner/name as workers see it. pull: the pull request number or address. head: the exact head commit SHA to merge. Boss
records the request and only the owner can approve or deny it, from a paired device; Boss then performs the merge at that
commit or refuses it if the pull request changed. Never ask again for the same pull request while a request is waiting.""",
    request_approval, input: json.schema(ApprovalRequest)),
]))
