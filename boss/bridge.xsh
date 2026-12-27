##! Workers, through Git and the command line of a worker bridge. The bridge decides which model runs a worker and what it
##! may touch. Boss gives each worker its own branch and worktree, and the bridge lets one worker into a worktree.

use boss.config
use bytes
use env
use fs
use json
use process
use time

const LOOK_TIME = 60s
const START_TIME = 240s
const GIT_TIME = 180s
const OUTPUT_SIZE = 67108864
const PARENT = "USR_BRIDGE_PARENT_ID"
const TREES = ".work/wt"
# No worker runs in these states, but the bridge keeps the worktree for one until it is told to let go.
const HELD = ["blocked_admission", "blocked_partial_work", "blocked_fallback"]
# What the worker bridge gets from Boss's environment: names that hold no credentials.
const KEPT = [
  "PATH", "HOME", "USER", "LOGNAME", "SHELL", "TERM", "TMPDIR", "LANG", "TZ", "XDG_CACHE_HOME", "XDG_CONFIG_HOME",
  "XDG_DATA_HOME", "XDG_STATE_HOME", "XDG_RUNTIME_DIR",
]

## How hard the work is. A scout only reads.
export enum Tier: Str { Scout = "scout", Mechanic = "mechanic", Worker = "worker", Expert = "expert" }

## What a worker has to do. `paths` are the only files it may change and `proof` is the check that shows it is done.
export type Job = {
  repository: Str, tier: Tier, title: Str, brief: Str, paths: List[Str], proof: Str, stop_on: List[Str],
}

## A started worker: its bridge session, its own worktree and branch, and the commit they began at.
export type Lane = {session: Str, worktree: Str, branch: Str, base: Str}

## A question that a worker waits on.
export type Question = {id: Str, body: Str?}

## What the bridge says about a worker.
export type Report = {
  state: Str, attention: Str, pending_questions: List[Question], last_assistant_text: Str?, acceptance_claim: Str?,
  stopped_on: Str?, incomplete_reason: Str?, reason: Str?, error: Any?, changed_paths: Any?,
  out_of_scope_paths: Any?, commits_since_base: Any?,
}

type Session = {id: Str, admitting_parent: Str, worktree: Str, base_revision: Str}
type Release = {released: Bool, note: Str}

## The bridge or Git refused; the message is what it said.
export error BridgeError = Refused

pure refused(why: Str) -> Error { BridgeError.Refused(why) }

pure bridge_keeps(name: Str, extra: List[Str]) -> Bool {
  return true when name in KEPT or name in extra
  name.starts_with("LC_") or name.starts_with("USR_")
}

## The environment of the worker bridge: the safe names plus those the owner listed in `workers.env`. Every other
## variable, credentials included, stays in the process of Boss, which runs the facts and the merge command.
export proc bridge_env(workers: config.Workers) -> Result[Map[Str, Bytes], Error] {
  var kept: Map[Str, Bytes] = {}
  for item in env.entries()? {
    let name = item.name.decode_lossy()
    if bridge_keeps(name, workers.env) { kept[name] = item.value }
  }
  Ok(kept)
}

proc run_capture(argv: List[Str], limit: Duration, child_env: Map[Str, Bytes]?) -> Result[Str, Error] {
  let plan = if let chosen = child_env {
    process.command_argv(argv[0], argv, stdin: b"", timeout: limit, env: chosen, env_clear: true)
  } else {
    process.command_argv(argv[0], argv, stdin: b"", timeout: limit)
  }
  let out = process.capture(plan, max_output: OUTPUT_SIZE)?
  return Err(refused((out.stderr.utf8() ?? "").trim())) unless out.status.ok
  Ok(out.stdout.utf8()?.trim())
}

# Every call to the bridge runs without the owner's environment, so neither the bridge nor the workers it starts
# inherit a credential.
proc call(workers: config.Workers, argv: List[Str], limit: Duration, extra: Map[Str, Bytes] = {}) -> Result[Str, Error] {
  var child_env = bridge_env(workers)?
  for {key, value} in extra { child_env[key] = value }
  run_capture([@workers.sandbox, @argv], limit, child_env)
}

# Boss's own Git work on the checkout keeps the owner's environment (a fetch may need it).
proc git(place: Path, words: List[Str]) -> Result[Str, Error] {
  run_capture(["git", "-C", place.display(), @words], GIT_TIME, null)
}

## Whether the worker still works, so that nobody has to do anything.
export pure busy(status: Report) -> Bool { status.attention == "active" }

## Whether the worker is gone for good unless somebody continues it.
export pure ended(status: Report) -> Bool { status.pending_questions.is_empty() and status.attention in ["finished", "gone"] }

## The checkouts that workers may use, by the owner and name in the address of their `origin`.
export proc repositories(workers: config.Workers) -> Result[Map[Path], Error] {
  var found: Map[Path] = {}
  for root in workers.repositories {
    let places = if (root / ".git").is_dir() ?? false { [root] } else {
      [child.path for child in fs.children(root)? if (child.path / ".git").is_dir() ?? false]
    }
    for place in places {
      let settings = (place / ".git/config").read_text() ?? ""
      let address = rx"""\[remote "origin"\][^\[]*?url = \S*?([A-Za-z0-9._-]+/[A-Za-z0-9._-]+?)(\.git)?\n""".captures(settings)
      continue when address.is_empty() or address[1] in found
      found[address[1]] = place
    }
  }
  Ok(found)
}

proc place_of(workers: config.Workers, repository: Str) -> Result[Path, Error] {
  if let Ok(place) = repositories(workers)?.get(repository) { Ok(place) } else { Err(refused(f"there is no repository {repository}")) }
}

pure tree_of(place: Path, name: Str) -> Path { place / TREES / f"boss-{name}" }

pure branch_of(name: Str) -> Str { f"boss/{name}" }

# Make the worktree. DESK remembers how far an earlier attempt came, so that a killed one is completed and a worktree
# that somebody else made is never touched.
proc prepare(desk: Path, place: Path, name: Str) -> Result[Str, Error] {
  let tree = tree_of(place, name)
  let branch = branch_of(name)
  let begun = desk / "base"
  let ready = desk / "ready"
  return Ok(begun.read_text()?) when ready.exists()
  let known = git(place, ["for-each-ref", "--format=x", f"refs/heads/{branch}"])? != ""
  if !begun.exists() {
    return Err(refused(f"{tree} or its branch exists already")) when known or tree.exists()
    let _ = git(place, ["fetch", "--quiet", "origin"])?
    let head = git(place, ["rev-parse", "--verify", "refs/remotes/origin/HEAD^{commit}"])?
    desk.mkdir()
    begun.write_atomic(head)
  }
  let base = begun.read_text()?
  if git(place, ["check-ignore", TREES]) is Err(_) {
    let excluded = fp"{git(place, ["rev-parse", "--path-format=absolute", "--git-common-dir"])?}" / "info/exclude"
    excluded.parent().mkdir()
    excluded.write_atomic((excluded.read_text() ?? "") + "\n.work/\n")
  }
  if !(tree / ".git").exists() {
    # A killed attempt can leave Git's record of this worktree without its directory, which `--force` replaces.
    let words = if known { [tree.display(), branch] } else { ["--no-track", "-b", branch, tree.display(), base] }
    let _ = git(place, ["worktree", "add", "--force", "--quiet", "--no-checkout", @words])?
  }
  let _ = git(tree, ["reset", "--quiet", "--hard", base])?
  ready.write_atomic("")
  Ok(base)
}

proc listed(workers: config.Workers, place: Path) -> Result[List[Map[Any]], Error] {
  Ok(json.decode(call(workers, [@workers.command, "campaign", "list", "--json", place.display()], LOOK_TIME)?)?.require()?)
}

## The worker that was started with KEY, or null.
export proc find(workers: config.Workers, key: Str, name: Str, job: Job) -> Result[Lane?, Error] {
  for item in listed(workers, place_of(workers, job.repository)?)? {
    continue unless (item.get("admitting_parent") ?? null) == key
    let session = item.require(Session)?
    return Ok(Lane(session: session.id, worktree: session.worktree, branch: branch_of(name), base: session.base_revision))
  }
  Ok(null)
}

## Start the worker for JOB, unless one was started with KEY before. DESK keeps the files of this work item.
export proc start(workers: config.Workers, desk: Path, key: Str, name: Str, job: Job) -> Result[Lane, Error] {
  let earlier = find(workers, key, name, job)?
  return Ok(earlier) when earlier != null
  let place = place_of(workers, job.repository)?
  let base = prepare(desk, place, name)?
  let scope = desk / "scope.json"
  let brief = desk / "brief.md"
  scope.write_atomic(json.encode({
    base_revision: base, writable_paths: job.paths, acceptance_proof: job.proof, attempt_limit: 2, stop_on: job.stop_on,
  })?)
  brief.write_atomic(job.brief)
  let words = ["start", tree_of(place, name).display(), job.title, f"{job.tier}", scope.display(), brief.display()]
  let answer = call(workers, [@workers.command, @words], START_TIME, extra: {[PARENT]: bytes.from_text(key)})
  # A refusal can still leave a session behind, and a start that Boss lost sight of can have won the worktree.
  let started = find(workers, key, name, job)?
  return Ok(started) when started != null
  let _ = answer?
  Err(refused("the bridge started a worker that it does not list"))
}

## What the worker of LANE does now.
export proc status(workers: config.Workers, lane: Lane) -> Result[Report, Error] {
  Ok(json.decode(call(workers, [@workers.command, "status", lane.worktree, lane.session], LOOK_TIME)?)?.require()?)
}

## Pass TEXT on: as the answer to QUESTION, as a correction of a running worker, or to continue one that ended. Returns
## which of these it was. A worker that asks takes nothing but an answer to a question it still has.
export proc tell(workers: config.Workers, desk: Path, lane: Lane, question: Str?, text: Str) -> Result[Str, Error] {
  let now = status(workers, lane)?
  let open = [asked.id for asked in now.pending_questions]
  return Err(refused(f"it no longer asks {question}")) when question != null and question not in open
  return Err(refused(f"it waits for an answer to {open.join(", ")}")) when question == null and !open.is_empty()
  let message = desk / "message.md"
  message.write_atomic(text)
  let target = [lane.worktree, lane.session]
  if question != null {
    let _ = call(workers, [@workers.command, "reply", @target, question, message.display()], START_TIME)?
    return Ok("answered")
  }
  let verb = if busy(now) { "steer" } else { "resume" }
  let _ = call(workers, [@workers.command, verb, @target, message.display()], START_TIME)?
  Ok(if verb == "steer" { "corrected" } else { "continued" })
}

## End the worker of LANE. Its worktree stays as it is.
export proc stop(workers: config.Workers, lane: Lane) -> Result[Unit, Error] {
  let _ = call(workers, [@workers.command, "cancel", lane.worktree, lane.session], START_TIME)?
  Ok(())
}

## What the worker changed since it began, as Git shows it.
export proc changes(lane: Lane) -> Result[Str, Error] {
  let tree = fp"{lane.worktree}"
  let parts = [
    git(tree, ["log", "--oneline", f"{lane.base}..HEAD"])?, git(tree, ["status", "--short", "--untracked-files=all"])?,
    git(tree, ["diff", "--stat", lane.base])?, git(tree, ["diff", lane.base])?,
  ]
  Ok(parts.join("\n\n"))
}

# Fails unless the worker has ended, and frees a worktree that the bridge only holds for one. Returns whether the bridge
# still knows the session: it forgets one that it never admitted.
proc let_go(workers: config.Workers, place: Path, lane: Lane) -> Result[Bool, Error] {
  let now = match status(workers, lane) {
    Ok(report) => report
    Err(problem) => {
      let known = [item for item in listed(workers, place)? if (item.get("id") ?? null) == lane.session]
      return if known.is_empty() { Ok(false) } else { Err(problem) }
    }
  }
  return Ok(true) when ended(now)
  return Err(refused(f"the worker has not ended ({now.state}); stop it first")) when !now.pending_questions.is_empty() or now.state not in HELD
  let answer = json.decode(call(workers, [@workers.command, "cancel", lane.worktree, lane.session], START_TIME)?)?.require(Release)?
  return Err(refused(answer.note)) unless answer.released
  Ok(true)
}

## Remove the worktree of an ended worker when everything in it is pushed. Returns why it stays, or null once it is gone.
export proc leave(workers: config.Workers, lane: Lane) -> Result[Str?, Error] {
  let tree = fp"{lane.worktree}"
  var known = true
  if tree.exists() {
    let place = fp"{git(tree, ["rev-parse", "--path-format=absolute", "--git-common-dir"])?}".parent()
    known = let_go(workers, place, lane)?
    return Ok("it has uncommitted changes") when git(tree, ["status", "--porcelain", "--untracked-files=all"])? != ""
    return Ok("it has commits that are not pushed") when git(tree, ["for-each-ref", "--contains", "HEAD", "--format=x", "refs/remotes"])? == ""
    let _ = git(place, ["worktree", "remove", lane.worktree])?
  }
  if known { let _ = call(workers, [@workers.command, "campaign", "ack", lane.session], LOOK_TIME)? }
  Ok(null)
}
