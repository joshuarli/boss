##! Work items and timers as durable tasks. xd keeps every step, so a killed service goes on where it was.
##!
##! A work item is one task from the start of its worker until Boss closes it. It waits for one word at a time: news that
##! the look at the bridge brought, or an instruction from a turn. Both use the same key, numbered by round, so an
##! instruction that a change of the worker overtook is refused instead of lost.

use boss.approvals
use boss.bridge
use boss.config
use boss.store
use bytes
use hash
use json
use process
use time
use xd.gate
use xd.model
use xd.runtime

const WORK = "work"
const TIMER = "timer"
const KINDS = [
  runtime.Kind(name: WORK, oldest: 1, current: 1), runtime.Kind(name: TIMER, oldest: 1, current: 1),
  runtime.Kind(name: approvals.KIND, oldest: 1, current: 1),
]
const AGAIN = 5s
# In characters. xd refuses a word above 65,536 bytes.
const REPORT_SIZE = 9000
const MESSAGE_SIZE = 5000
const FACT_SIZE = 500
const STARTS = 3
const START_DELAY = 2000

## Where a work item stands. `Noting` writes to the chat log, `Parting` does so for the last time, and only `Waiting`
## takes a word.
export enum Stage: Str {
  Starting = "starting", Noting = "noting", Waiting = "waiting", Telling = "telling", Leaving = "leaving",
  Parting = "parting"
}

## The checkpoint of a work item. `told` is the state of the worker that Boss heard about last.
export type State = {stage: Stage, round: Int, lane: bridge.Lane?, told: Str?}

## What a word asks for. `News` comes from the bridge, the others from a turn.
export enum Act: Str { News = "news", Tell = "tell", Stop = "stop", Close = "close" }

## The one word that ends a wait. `mark` is the state of the worker that news is about, and `question` the ID of the
## question that a `Tell` answers.
export type Word = {act: Act, mark: Str?, question: Str?, text: Str}

## A timer's input: when it ends, and what to say then.
export type Alarm = {at: Int, text: Str}

## A work item as a turn sees it. `state` is null until its first step.
export type Item = {name: Str, job: bridge.Job, state: State?, since: Int}

## A running timer.
export type Timer = {name: Str, at: Int, text: Str}

type Seen = {running: Bool, news: Bool}
type Entry = {wakes: Bool, text: Str}
type Told = {lane: bridge.Lane, question: Str?, text: Str}

## The turn that asked is over, or the work item cannot take the request now.
export error WorkError = Over | Refused

pure refused(why: Str) -> Error { WorkError.Refused(why) }

pure place(state: Path) -> Path { state / "work.xd" }

pure key(round: Int) -> Str { f"word.{round}" }

pure clipped(text: Str, limit: Int) -> Str {
  if text.count_chars() <= limit { text } else { f"{text[..limit]}\n[cut]" }
}

# --- What a task does next ----------------------------------------------------------------------------------

pure at(state: State, stage: Stage) -> State { {...state, stage: stage} }

pure note(state: Any, wakes: Bool, text: Str) -> model.Move {
  .Perform(state, model.Request(operation: "note", payload: Entry(wakes:, text:), policy: .Keyed, attempts: 100, delay: 1000))
}

pure done(verdict: model.Verdict, value: Any) -> model.Move { .Finish(model.Outcome(verdict:, value:)) }

pure heard(state: State, word: Word) -> Result[model.Move, Error] {
  let next = {...state, round: state.round + 1}
  let lane = state.lane
  return Err(refused("a work item without a worker heard a word")) when lane == null
  Ok(match word.act {
    News => note(at({...next, told: word.mark}, .Noting), true, word.text)
    Tell => .Perform(at(next, .Telling), model.Request(operation: "tell", payload: Told(lane:, question: word.question, text: word.text), policy: .Once, attempts: 1, delay: 0))
    Stop => .Perform(at(next, .Telling), model.Request(operation: "stop", payload: Told(lane:, question: null, text: word.text), policy: .Repeatable, attempts: 3, delay: 5000))
    Close => .Perform(at(next, .Leaving), model.Request(operation: "leave", payload: Told(lane:, question: null, text: word.text), policy: .Repeatable, attempts: 3, delay: 5000))
  })
}

pure settled(state: State, name: Str, finding: model.Finding) -> Result[model.Move, Error] {
  if let .Applied(value) = finding {
    return Ok(match state.stage {
      Starting => {
        let lane = value.require(bridge.Lane)?
        note(at({...state, lane: lane}, .Noting), false, f"Started a worker for {name}, on branch {lane.branch}.")
      }
      Telling => note(at({...state, told: null}, .Noting), false, value.require()?)
      Leaving => note(at(state, .Parting), false, value.require()?)
      Parting => done(.Completed, null)
      else => .Await(at(state, .Waiting), [key(state.round)], null)
    })
  }
  let why = if let .Rejected(reason) = finding { reason } else { "its outcome is not known" }
  Ok(match state.stage {
    Starting => note(at(state, .Parting), true, f"No worker started for {name}, and the work item is closed: {why}")
    Parting => done(.Failed, why)
    # The worker may have acted on it and ended in the state that Boss knows already, so whatever it does now is news.
    Telling => note(at({...state, told: null}, .Noting), true, f"{name} did not take the last instruction: {why}")
    else => note(at(state, .Noting), true, f"{name} did not take the last instruction: {why}")
  })
}

## The next move of a work item.
export pure decide(view: runtime.View) -> Result[model.Move, Error] {
  if view.wake is .Started {
    let start = model.Request(operation: "start", payload: view.input, policy: .Once, attempts: STARTS, delay: START_DELAY)
    return Ok(.Perform(State(stage: .Starting, round: 0, lane: null, told: null), start))
  }
  let state = view.checkpoint.require(State)?
  match view.wake {
    model.Settled(finding) => settled(state, view.id, finding)
    model.Signalled(_, word) => heard(state, word.require()?)
    else => Ok(done(.Failed, "this wake was not expected"))
  }
}

pure ring(view: runtime.View) -> Result[model.Move, Error] {
  let alarm = view.input.require(Alarm)?
  Ok(match view.wake {
    model.Started => .SleepUntil("set", alarm.at)
    model.Elapsed => note("rung", true, f"Timer: {alarm.text}")
    else => done(.Completed, null)
  })
}

# --- Effects ------------------------------------------------------------------------------------------------

proc desk(settings: config.Config, name: Str) -> Path { settings.state / "work" / name }

# The ID that the bridge keeps with the worker of a work item. The job is part of it, because a restored store can give an
# old name to other work.
pure parent(owner: runtime.Owner, name: Str, job: bridge.Job) -> Result[Str, Error] {
  Ok(f"{owner.identity}/{name}.{hash.sha256(bytes.from_text(json.encode(job)?)).hex()[..12]}")
}

proc perform(settings: config.Config, db: SqliteDb, owner: runtime.Owner, effect: runtime.Effect) -> Result[Any, Error] {
  if effect.operation == "note" {
    let entry = effect.payload.require(Entry)?
    store.record(db, effect.key, if entry.wakes { .Event } else { .Action }, entry.text)
    return Ok(null)
  }
  if effect.operation == "start" {
    let job = effect.payload.require(bridge.Job)?
    return Ok(bridge.start(settings.workers, desk(settings, effect.task), parent(owner, effect.task, job)?, effect.task, job)?)
  }
  if effect.operation == "report" {
    let outcome: approvals.Report = effect.payload.require()?
    approvals.report(db, outcome)
    return Ok(null)
  }
  let told = effect.payload.require(Told)?
  match effect.operation {
    "tell" => {
      let how = bridge.tell(settings.workers, desk(settings, effect.task), told.lane, told.question, told.text)?
      Ok(f"Boss {how} the worker for {effect.task}:\n{told.text}")
    }
    "stop" => {
      bridge.stop(settings.workers, told.lane)
      Ok(f"Asked the worker for {effect.task} to stop: {told.text}")
    }
    "leave" => {
      let kept = bridge.leave(settings.workers, told.lane)?
      desk(settings, effect.task).remove()
      let rest = if kept == null { "Its worktree is removed" } else { f"Its worktree {told.lane.worktree} stays, because {kept}" }
      Ok(f"Closed {effect.task}: {told.text}\n{rest}. Branch: {told.lane.branch}.")
    }
    else => Err(refused(f"unknown operation {effect.operation}"))
  }
}

proc attempt(settings: config.Config, db: SqliteDb, owner: runtime.Owner, effect: runtime.Effect) -> model.Finding {
  return approvals.attempt(settings, effect) when effect.operation == "merge"
  match perform(settings, db, owner, effect) {
    Ok(value) => .Applied(value)
    # An instruction may have arrived before the bridge failed, and only a start can be looked up.
    Err(problem) => if effect.operation == "tell" { .Rejected(clipped(problem.message, 2000)) } else { .NotApplied(clipped(problem.message, 2000)) }
  }
}

# What became of an effect whose attempt was cut off.
proc trace(settings: config.Config, owner: runtime.Owner, operation: Str, name: Str, payload: Any) -> model.Finding {
  return approvals.trace(settings, payload) when operation == "merge"
  guard operation == "start" else {
    return .Rejected("Boss was stopped while it passed this on, so it may have arrived. Look at the worker before you repeat it.")
  }
  let found = try {
    let job = payload.require(bridge.Job)?
    bridge.find(settings.workers, parent(owner, name, job)?, name, job)?
  }
  match found {
    Ok(lane) => if lane == null { .NotApplied("no worker had started") } else { .Applied(lane) }
    Err(problem) => .Doubt(clipped(problem.message, 2000))
  }
}

# xd asks once what became of an effect and then waits for a decision, so ask again until there is an answer.
proc decide_doubts(settings: config.Config, db: SqliteDb, owner: runtime.Owner) -> Result[Seen, Error] {
  var running = false
  var news = false
  for effect in runtime.unresolved(owner.db)? {
    let finding = trace(settings, owner, effect.operation, effect.task, json.decode(effect.payload)?)
    if let .Doubt(why) = finding {
      running = true
      let doubt = if effect.operation == "merge" {
        f"Boss was stopped while it merged {effect.task}, and cannot see whether the merge happened. It keeps looking: {why}"
      } else {
        f"Boss was stopped while it started {effect.task}, and cannot see whether the worker runs. It keeps looking: {why}"
      }
      store.record(db, f"doubt-{owner.identity}-{effect.task}", .Event, doubt)
    } else {
      runtime.resolve(owner.db, effect.task, effect.number, finding, time.now())
      news = true
    }
  }
  Ok(Seen(running:, news:))
}

# --- The owner of the store ---------------------------------------------------------------------------------

proc commit(owner: runtime.Owner, db: SqliteDb, view: runtime.View, move: model.Move, now: Int) -> Result[Unit, Error] {
  match runtime.commit(owner, view, model.Step(children: [], move:), now) {
    Ok(.Broke(_, why)) => store.record(db, f"broke-{owner.identity}-{view.id}", .Notice, broke(view.kind, view.id, why))
    Ok(_) => Ok(())
    Err(model.XdError.Stale {..}) => Ok(())
    Err(failure) => Err(failure)
  }
}

pure report(name: Str, status: bridge.Report) -> Str {
  let about: Map[Any] = {
    acceptance: status.acceptance_claim, stopped_on: status.stopped_on, incomplete: status.incomplete_reason,
    reason: status.reason, error: status.error, commits: status.commits_since_base, changed: status.changed_paths,
    out_of_scope: status.out_of_scope_paths,
  }
  let facts = [f"{topic}: {clipped(value, FACT_SIZE)}" for {key: topic, value} in {[k]: said(v) for {key: k, value: v} in about} if value != ""]
  let asked = [f"It asks {question.id}: {question.body ?? "(no text)"}" for question in status.pending_questions]
  let words = clipped((status.last_assistant_text ?? "").trim(), MESSAGE_SIZE)
  let head = if !asked.is_empty() { "has a question" } else if bridge.ended(status) { f"ended: {status.state}" } else { f"is stuck: {status.state}" }
  let lines = [@[f"The worker for {name} {head}."], @asked, @facts, @if words == "" { [] } else { ["Its last message:", words] }]
  clipped(lines.join("\n"), REPORT_SIZE)
}

pure said(value: Any) -> Str {
  return "" when value == null or value == []
  if let Ok(words) = value.require(List[Str]) { return words.join(", ") }
  if let Ok(word) = value.require(Str) { return if word == "unknown" { "" } else { word } }
  if let Ok(count) = value.require(Int) { return f"{count}" }
  ""
}

pure mark(status: bridge.Report) -> Str {
  [status.state, @[question.id for question in status.pending_questions]].join(" ")
}

pure broke(kind: Str, id: Str, why: Str) -> Str {
  let what = if kind == WORK { "work item" } else if kind == TIMER { "timer" } else { kind }
  f"The {what} {id} broke and is closed: {clipped(why, 500)}"
}

enum Fault: Str { Refused = "refused", RestartLimit = "restart-limit" }

type FaultRecord = {reason: Fault, detail: Str?}

pure fault_reason(value: Str?) -> Str {
  if let stored = value {
    if let Ok(decoded) = json.decode(stored) {
      if let Ok(record) = decoded.require(FaultRecord) {
        let detail = said(record.detail)
        match record.reason {
          RestartLimit => return "Boss stopped uncleanly too many times at the same step"
          Refused => return if detail == "" { "refused" } else { f"refused: {detail}" }
        }
      }
    }
    return stored
  }
  "its outcome is not known"
}

# Derive the fault notices that xd remembers even when Boss died before writing one.
proc sweep(owner: runtime.Owner, db: SqliteDb) {
  var after = ""
  loop {
    let page = runtime.list(owner.db, after:, finished: true)?
    return Ok(()) when page.is_empty()
    for row in page {
      if row.owner == null and row.verdict == .Faulted {
        let _ = store.record(db, f"broke-{owner.identity}-{row.id}", .Notice, broke(row.kind, row.id, fault_reason(row.value)))?
      }
    }
    after = page[-1].id
  }
}

proc loop_failed(settings: config.Config, why: Str) {
  let db = store.open(settings.state)?
  defer { let _ = db.close() }
  let digest = hash.sha256(bytes.from_text(why)).hex()[..16]
  store.record(db, f"loop/{digest}", .Notice, clipped(f"The work loop keeps failing: {why}", 500))
}

# Look at the worker of ITEM, and pass on what is new.
proc look_at(settings: config.Config, owner: runtime.Owner, item: Item) -> Result[Seen, Error] {
  let state = item.state
  return Ok(Seen(running: false, news: false)) when state == null or state.stage != .Waiting
  let lane = state.lane
  return Ok(Seen(running: false, news: false)) when lane == null
  var running = true
  let word = match bridge.status(settings.workers, lane) {
    Ok(status) => {
      return Ok(Seen(running:, news: false)) when bridge.busy(status)
      running = !bridge.ended(status)
      Word(act: .News, mark: mark(status), question: null, text: report(item.name, status))
    }
    Err(problem) => {
      let text = f"The worker for {item.name} cannot be looked at: {clipped(problem.message, 2000)}"
      Word(act: .News, mark: "unreadable", question: null, text:)
    }
  }
  return Ok(Seen(running:, news: false)) when word.mark == state.told
  let _ = runtime.signal(owner.db, item.name, key(state.round), word, time.now())?
  Ok(Seen(running:, news: true))
}

# Look at everything that can change without Boss. Trouble with one work item does not keep the others from being seen.
proc look(settings: config.Config, db: SqliteDb, owner: runtime.Owner) -> Result[Seen, Error] {
  let doubts = decide_doubts(settings, db, owner)?
  var running = doubts.running
  var news = doubts.news
  for item in items(owner.db)? {
    match look_at(settings, owner, item) {
      Ok(seen) => {
        running = running or seen.running
        news = news or seen.news
      }
      Err(problem) => {
        running = true
        eprint --flush f"boss: {item.name} could not be looked at: {problem.message}"
      }
    }
  }
  Ok(Seen(running:, news:))
}

proc attend(settings: config.Config) {
  let db = store.open(settings.state)?
  defer { let _ = db.close() }
  let owner = runtime.open(place(settings.state), KINDS)?
  defer { let _ = runtime.close(owner) }
  let door = gate.listen(place(settings.state))?
  defer { let _ = gate.shut(door) }
  let pause = settings.workers.look_seconds * 1000
  var due = 0
  var clear = true
  let _ = sweep(owner, db)?
  loop {
    let now = time.now()
    match runtime.next(owner, now)? {
      runtime.Advance(view) => {
        let move = if view.kind == WORK { decide(view)? } else if view.kind == approvals.KIND { approvals.decide(view)? } else {
          ring(view)?
        }
        commit(owner, db, view, move, now)
      }
      runtime.Cancel(view) => commit(owner, db, view, done(.Cancelled, view.cancel_reason), now)
      runtime.Perform(effect) => { let _ = runtime.settle(owner, effect, attempt(settings, db, owner, effect), time.now())? }
      runtime.Reconcile(effect) => {
        let _ = runtime.settle(owner, effect, trace(settings, owner, effect.operation, effect.task, effect.payload), time.now())?
      }
      runtime.Idle(next) => {
        # When no worker can move this sleeps until a timer ends or a visitor comes.
        if !approvals.sync(db, owner) {
          if now >= due {
            let _ = sweep(owner, db)?
            let seen = look(settings, db, owner)?
            due = now + pause
            if !seen.news { gate.park(door, sooner(next, if seen.running { due } else { null }), now) }
          } else {
            gate.park(door, sooner(next, due), now)
          }
        }
      }
    }
    if clear {
      store.forget(db, "loop/")
      clear = false
    }
  }
}

pure sooner(one: Int?, other: Int?) -> Int? {
  return other when one == null
  return one when other == null
  if one < other { one } else { other }
}

## Make the store, so that a turn can visit it before its owner is there. Call it before `carry`.
export proc prepare(state: Path) -> Result[Unit, Error] {
  let db = runtime.connect(place(state), create: true)?
  db.close()
  Ok(())
}

## Wake the work loop after the chat log changed, so that it reads an owner decision without waiting for a timer.
export proc poke(state: Path) -> Result[Unit, Error] {
  let visit = gate.enter(place(state))?
  gate.leave(visit)
}

## Carry out work items and timers for as long as the process lives. Exactly one of these may run on a store.
export proc carry(settings: config.Config) -> Result[Unit, Error] {
  loop {
    if let Err(problem) = try { attend(settings)? } {
      eprint --flush f"boss: the work loop failed: {problem.message}"
      let _ = try { loop_failed(settings, problem.message)? }
    }
    time.sleep(AGAIN)
  }
}

# --- Turns --------------------------------------------------------------------------------------------------

proc rows(db: SqliteDb, kind: Str) -> Result[List[runtime.Row], Error] {
  var found: List[runtime.Row] = []
  var after = ""
  loop {
    let page = runtime.list(db, after:)?
    return Ok(found |> where .kind == kind) when page.is_empty()
    found += page
    after = page[-1].id
  }
}

## The open work items.
export proc items(db: SqliteDb) -> Result[List[Item], Error] {
  Ok([
    Item(
      name: row.id,
      job: json.decode(row.input)?.require()?,
      state: json.decode(row.checkpoint ?? "null")?.require()?,
      since: row.admitted_at,
    )
    for row in rows(db, WORK)?
  ])
}

## The running timers.
export proc timers(db: SqliteDb) -> Result[List[Timer], Error] {
  Ok([
    {
      let alarm = json.decode(row.input)?.require(Alarm)?
      Timer(name: row.id, ...alarm)
    }
    for row in rows(db, TIMER)?
  ])
}

## Enter the store for the turn NUMBER, which has to be the newest. Until `gate.leave`, no other turn can enter, so a
## turn that begins later sees everything that this one did.
export proc enter(state: Path, number: Int) -> Result[gate.Visit, Error] {
  let visit = gate.enter(place(state))?
  let newest = try {
    let db = store.open(state)?
    defer { let _ = db.close() }
    store.current(db)?
  }
  return Ok(visit) when newest is Ok(_) and newest? == number
  gate.leave(visit)
  let _ = newest?
  Err(WorkError.Over("this turn is over"))
}

## Open a work item. The same one again changes nothing while it is open.
export proc open(db: SqliteDb, name: Str, job: bridge.Job, most: Int) -> Result[Unit, Error] {
  let known = [item.name for item in items(db)?]
  return Err(refused(f"{known.len()} work items are open and {most} are allowed. Close one first.")) when name not in known and known.len() >= most
  match runtime.submit(db, model.Child(name:, kind: WORK, version: 1, input: job), time.now())? {
    runtime.Admitted => Ok(())
    runtime.Duplicate => if name in known { Ok(()) } else { Err(refused(f"the work item {name} is closed already; choose another name")) }
    runtime.Conflict => Err(refused(f"the name {name} was used before for something else; choose another"))
    runtime.Full => Err(refused("the store is full"))
  }
}

## Give a work item one word. It fails when the item is busy or something else reached it first.
export proc instruct(db: SqliteDb, name: Str, act: Act, question: Str?, text: Str) -> Result[Unit, Error] {
  let found = [item for item in items(db)? if item.name == name]
  return Err(refused(f"there is no open work item {name}")) when found.is_empty()
  let state = found[0].state
  if state == null or state.stage != .Waiting {
    return Err(refused(f"{name} is busy with {if state == null { "its start" } else { f"{state.stage}" }}. Its next event will wake you."))
  }
  match runtime.signal(db, name, key(state.round), Word(act:, mark: null, question:, text:), time.now())? {
    runtime.Delivered => Ok(())
    else => Err(refused(f"{name} has just changed. Its next event will wake you."))
  }
}

## Start a timer.
export proc set_timer(db: SqliteDb, name: Str, alarm: Alarm) -> Result[Unit, Error] {
  let answer = runtime.submit(db, model.Child(name:, kind: TIMER, version: 1, input: alarm), time.now())?
  if answer == .Admitted { Ok(()) } else { Err(refused(f"the timer was not accepted: {answer}")) }
}

## Stop a timer before it ends.
export proc drop_timer(db: SqliteDb, name: Str) -> Result[Unit, Error] {
  return Err(refused(f"there is no timer {name}")) unless name in [timer.name for timer in timers(db)?]
  let _ = runtime.cancel(db, name, "dropped")?
  Ok(())
}
