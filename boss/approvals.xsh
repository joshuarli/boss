##! Merge approvals. A turn asks the owner to approve merging one pull request at an exact head commit; the owner answers
##! from a paired device in the chat; Boss checks the target again and merges it itself through an xd effect with `Once`,
##! so a changed pull request is refused and a repeated approval merges once.
##!
##! The chat log is the source of truth for owner decisions: the work loop reads new owner entries and advances a cursor,
##! so a kill after an owner's message loses nothing. The approval row records the decision and the digest of the action
##! and target that the owner approved.

use boss.config
use boss.store
use bytes
use hash
use json
use process
use random
use sqlite
use time
use xd.model
use xd.runtime

const VIEW_TIME = 60s
const MERGE_TIME = 180s
const OUTPUT_SIZE = 1048576
const MERGE_ATTEMPTS = 3
const MERGE_DELAY = 5000
const REPORT_ATTEMPTS = 100
const REPORT_DELAY = 1000

## Kind of the xd task that performs one approved merge.
export const KIND = "merge"

## What the owner decided about an approval request, and what became of it.
export enum State: Str {
  Asked = "asked", Approved = "approved", Denied = "denied", Merged = "merged", Void = "void"
}

## The state of the pull request as the forge reports it.
export enum PullState: Str { Open = "open", Closed = "closed", Landed = "merged" }

## One approval request.
export type Approval = {
  id: Str, repository: Str, pull: Str, head: Str, state: State, asked_at: Int, decided_at: Int?,
  decided_seq: Int?, digest: Str?,
}

## What a merge task tells the chat and the approval record when its effect settles.
export type Report = {approval: Str, state: State, text: Str}

type Job = {approval: Str, repository: Str, pull: Str, head: Str}
enum Stage: Str { Merging = "merging", Reporting = "reporting" }
type Mark = {stage: Stage}
type Forge = {state: PullState, head: Str}
enum Choice: Str { Approve = "approve", Deny = "deny" }
type Decision = {choice: Choice, id: Str}
type Outcome = {state: State, text: Str}

pure clipped(text: Str, limit: Int) -> Str {
  if text.count_chars() <= limit { text } else { f"{text[..limit]}\n[cut]" }
}

pure task_name(id: Str) -> Str { f"merge-{id}" }

pure digest(job: Job) -> Str {
  hash.sha256(bytes.from_text(f"merge\n{job.repository}\n{job.pull}\n{job.head}")).hex()
}

pure request_text(approval: Approval) -> Str {
  f"Approve merging {approval.repository} pull request {approval.pull} at commit {approval.head}? Reply \"approve {approval.id}\" or \"deny {approval.id}\"."
}

## One approval request as it is stored, or null.
export proc get(db: SqliteDb, id: Str) -> Result[Approval?, Error] {
  let found = sqlite.rows(db, "SELECT * FROM approval WHERE id = ?", [id])?.require(List[Approval])?
  Ok(if found.is_empty() { null } else { found[0] })
}

## Record a request for the owner and put it in the chat as an `ask` entry.
export proc ask(db: SqliteDb, repository: Str, pull: Str, head: Str) -> Result[Approval, Error] {
  var id = ""
  for _ in range(10) {
    let picked = random.secure_bytes(4)?.hex()
    if get(db, picked)? == null {
      id = picked
      break
    }
  }
  return Err(error.failure("Boss could not pick an approval ID; try again")) when id == ""
  let made = Approval(
    id:, repository:, pull:, head:, state: .Asked, asked_at: time.now(), decided_at: null, decided_seq: null, digest: null,
  )
  db.begin(mode: .Immediate)
  defer { if db.in_transaction() { db.rollback() } }
  let _ = db.execute(
    "INSERT INTO approval (id, repository, pull, head, state, asked_at) VALUES (?, ?, ?, ?, 'asked', ?)",
    [made.id, made.repository, made.pull, made.head, made.asked_at],
  )?
  store.record(db, f"approval-{id}-ask", .Ask, request_text(made))
  db.commit()
  Ok(made)
}

# --- Talking to the forge ------------------------------------------------------------------------------------

proc fill(words: List[Str], job: Job) -> List[Str] {
  [word.replace("{repository}", with: job.repository).replace("{pull}", with: job.pull).replace("{head}", with: job.head) for word in words]
}

proc call(words: List[Str], job: Job, limit: Duration) -> Result[Str, Error] {
  let argv = fill(words, job)
  let plan = process.command_argv(argv[0], argv, stdin: b"", timeout: limit)
  let out = process.capture(plan, max_output: OUTPUT_SIZE)?
  if !out.status.ok {
    let why = (out.stderr.utf8() ?? "").trim()
    return Err(error.failure(if why == "" { "the command failed" } else { why }))
  }
  Ok((out.stdout.utf8() ?? "").trim())
}

proc view(merge: config.Merge, job: Job) -> Result[Forge, Error] {
  Ok(json.decode(call(merge.view, job, VIEW_TIME)?)?.require()?)
}

## Try the merge of one approved target. Applied means merged or already merged; Rejected means the approval is void
## because the target changed; Doubt means the forge could not be read or answered badly.
export proc attempt(settings: config.Config, effect: runtime.Effect) -> model.Finding {
  let job = effect.payload.require(Job) ?? { |problem| return .Rejected(f"the merge request cannot be read: {problem.message}") }
  let merge = settings.merge
  return .Rejected("merging is not configured") when merge == null
  let seen = view(merge, job) ?? { |problem| return .Doubt(clipped(f"the pull request cannot be read: {problem.message}", 2000)) }
  if seen.state == .Landed { return .Applied(f"Already merged {job.repository} pull request {job.pull} at {job.head}.") }
  return .Rejected("the pull request is closed") when seen.state == .Closed
  if seen.head != job.head { return .Rejected(f"the pull request head moved from {job.head} to {seen.head}") }
  match call(merge.merge, job, MERGE_TIME) {
    Ok(_) => .Applied(f"Merged {job.repository} pull request {job.pull} at {job.head}."),
    Err(problem) => .Doubt(clipped(f"the merge command failed: {problem.message}", 2000)),
  }
}

## What became of a merge effect whose attempt was cut off. The forge's view says whether it merged.
export proc trace(settings: config.Config, payload: Any) -> model.Finding {
  let job = payload.require(Job) ?? { |problem| return .Doubt(f"the merge request of this effect cannot be read: {problem.message}") }
  let merge = settings.merge
  return .Doubt("merging is not configured, so Boss cannot see whether the merge happened") when merge == null
  let seen = view(merge, job) ?? { |problem| return .Doubt(clipped(f"the pull request cannot be read: {problem.message}", 2000)) }
  if seen.state == .Landed { return .Applied(f"Already merged {job.repository} pull request {job.pull} at {job.head}.") }
  return .Rejected("the pull request is closed") when seen.state == .Closed
  if seen.head != job.head { return .Rejected(f"the pull request head moved from {job.head} to {seen.head}") }
  .NotApplied("the pull request is still open at the approved commit")
}

# --- The merge task ------------------------------------------------------------------------------------------

pure finished(verdict: model.Verdict, value: Any) -> model.Move { .Finish(model.Outcome(verdict:, value:)) }

## The next move of a merge task.
export pure decide(view: runtime.View) -> Result[model.Move, Error] {
  match view.wake {
    model.Started => {
      let job = view.input.require(Job)?
      let request = model.Request(
        operation: "merge", payload: job, policy: .Once, attempts: MERGE_ATTEMPTS, delay: MERGE_DELAY,
      )
      Ok(.Perform(Mark(stage: .Merging), request))
    }
    model.Settled(finding) => {
      let mark = view.checkpoint.require(Mark)?
      let job = view.input.require(Job)?
      match mark.stage {
        Merging => {
          let outcome = match finding {
            model.Applied(value) => Outcome(state: .Merged, text: value.require()?)
            model.Rejected(why) => Outcome(state: .Void, text: f"Approval {job.approval} is void; nothing was merged: {why}")
            model.NotApplied(why) => Outcome(state: .Void, text: f"Approval {job.approval} is void; nothing was merged: {why}")
            model.Doubt(why) => Outcome(state: .Void, text: f"Approval {job.approval} is void; nothing was merged: {why}")
          }
          let request = model.Request(
            operation: "report", payload: Report(approval: job.approval, ...outcome),
            policy: .Keyed, attempts: REPORT_ATTEMPTS, delay: REPORT_DELAY,
          )
          Ok(.Perform(Mark(stage: .Reporting), request))
        }
        Reporting => match finding {
          model.Applied(_) => Ok(finished(.Completed, null))
          model.Rejected(why) => Ok(finished(.Failed, why))
          model.NotApplied(why) => Ok(finished(.Failed, why))
          model.Doubt(why) => Ok(finished(.Failed, why))
        }
      }
    }
    else => Ok(finished(.Failed, "this merge task woke for something it did not expect"))
  }
}

## Record one merge outcome in the chat and close the approval. The entry ID belongs to the approval, so a repeated
## report changes nothing. A void approval is an event so the next turn tells the owner.
export proc report(db: SqliteDb, report: Report) -> Result[Unit, Error] {
  let _ = db.execute(
    "UPDATE approval SET state = ? WHERE id = ? AND state = 'approved'", [f"{report.state}", report.approval],
  )?
  store.record(db, f"approval-{report.approval}-result", if report.state == .Void { .Event } else { .Action }, report.text)
  Ok(())
}

# --- Owner decisions -----------------------------------------------------------------------------------------

pure parse(body: Str) -> Decision? {
  let found = rx"^(approve|deny) +([0-9a-f]{8})$".captures(body.trim().lower())
  return null when found.is_empty()
  Decision(choice: if found[1] == "approve" { .Approve } else { .Deny }, id: found[2])
}

proc submit(owner: runtime.Owner, job: Job) -> Result[Bool, Error] {
  let child = model.Child(name: task_name(job.approval), kind: KIND, version: 1, input: job)
  match runtime.submit(owner.db, child, time.now())? {
    runtime.Admitted => Ok(true)
    runtime.Duplicate => Ok(false)
    runtime.Conflict => Err(error.failure(f"the name {task_name(job.approval)} was used for another task"))
    runtime.Full => Err(error.failure("the store is full"))
  }
}

proc deny(db: SqliteDb, id: Str, seq: Int, now: Int) {
  db.begin(mode: .Immediate)
  defer { if db.in_transaction() { db.rollback() } }
  let _ = db.execute(
    "UPDATE approval SET state = 'denied', decided_at = ?, decided_seq = ? WHERE id = ? AND state = 'asked'", [now, seq, id],
  )?
  store.record(db, f"approval-{id}-result", .Action, f"Denied approval {id}; nothing is merged.")
  db.commit()
}

proc decided(db: SqliteDb, owner: runtime.Owner, approval: Approval, decision: Decision, seq: Int, now: Int) -> Result[Bool, Error] {
  return Ok(false) when approval.decided_seq == seq
  let job = Job(approval: approval.id, repository: approval.repository, pull: approval.pull, head: approval.head)
  match approval.state {
    Asked => if decision.choice == .Approve {
      let _ = db.execute(
        "UPDATE approval SET state = 'approved', decided_at = ?, decided_seq = ?, digest = ? WHERE id = ? AND state = 'asked'",
        [now, seq, digest(job), approval.id],
      )?
      submit(owner, job)
    } else {
      deny(db, approval.id, seq, now)
      Ok(true)
    }
    Approved => {
      store.record(db, f"approval-{approval.id}-repeat-{seq}", .Action, f"Approval {approval.id} is already approved; it merges once.")
      submit(owner, job)
    }
    Merged => {
      store.record(db, f"approval-{approval.id}-repeat-{seq}", .Action, f"Approval {approval.id} was already merged.")
      Ok(true)
    }
    Void => {
      store.record(db, f"approval-{approval.id}-repeat-{seq}", .Action, f"Approval {approval.id} is void; ask again.")
      Ok(true)
    }
    Denied => {
      store.record(db, f"approval-{approval.id}-repeat-{seq}", .Action, f"Approval {approval.id} was denied; ask again.")
      Ok(true)
    }
  }
}

proc one(db: SqliteDb, owner: runtime.Owner, entry: store.Entry, now: Int) -> Result[Bool, Error] {
  let decision = parse(entry.body)
  return Ok(false) when decision == null
  let found = get(db, decision.id)?
  if found == null {
    store.record(db, f"approval-unknown-{entry.seq}", .Action, f"There is no approval {decision.id} waiting.")
    return Ok(true)
  }
  decided(db, owner, found, decision, entry.seq, now)
}

proc ensure(db: SqliteDb, owner: runtime.Owner) -> Result[Bool, Error] {
  var changed = false
  let rows = sqlite.rows(db, "SELECT * FROM approval WHERE state = 'approved'", [])?.require(List[Approval])?
  for approval in rows {
    if submit(owner, Job(approval: approval.id, repository: approval.repository, pull: approval.pull, head: approval.head)) {
      changed = true
    }
  }
  Ok(changed)
}

## Apply every owner decision that is new in the chat log, and make sure each approved merge has its task. The work loop
## calls this when it is idle, so a kill between an owner's message and its merge loses nothing.
export proc sync(db: SqliteDb, owner: runtime.Owner) -> Result[Bool, Error] {
  var after = db.query("SELECT after FROM approval_cursor WHERE only = 1")?.rows[0][0].require(Int)?
  var changed = false
  loop {
    let page = sqlite.rows(
      db, "SELECT * FROM entry WHERE seq > ? AND kind = 'owner' ORDER BY seq LIMIT ?", [after, store.PAGE],
    )?.require(List[store.Entry])?
    break when page.is_empty()
    let now = time.now()
    for entry in page {
      if one(db, owner, entry, now) { changed = true }
      after = entry.seq
    }
    let _ = db.execute("UPDATE approval_cursor SET after = ? WHERE only = 1", [after])?
  }
  if ensure(db, owner) { changed = true }
  Ok(changed)
}
