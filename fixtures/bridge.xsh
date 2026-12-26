##! A scripted worker bridge that keeps its sessions in BENCH. BENCH/ID.status is what a session reports, and a test
##! writes it. BENCH/launched gets a line for each worker, and BENCH/calls one for each instruction. `start` waits while
##! BENCH/hold-before exists, before it takes the worktree, and while BENCH/hold-after exists, once the worker runs.
##! `resume` waits while BENCH/hold-resume exists, once the worker goes on. `campaign list` fails while BENCH/blind exists.

use env
use fs
use json
use random
use time

type Scope = {base_revision: Str, writable_paths: List[Str], acceptance_proof: Str, attempt_limit: Int, stop_on: List[Str]}

const RUNNING = """{"state":"running","attention":"active","pending_questions":[]}"""

proc append(file: Path, line: Str) { with lock = fs.lock(fp"{file}.lock")? { file.write((file.read_text() ?? "") + line + "\n")? }? }

# Keep the environment the bridge was started with, so a test can check what Boss passes on.
proc record_env(bench: Path) {
  let seen = {[item.name.decode_lossy()]: item.value.decode_lossy() for item in env.entries()?}
  (bench / "bridge-env.json").write_atomic(json.encode(seen)?)
}

proc held(bench: Path, name: Str) {
  while (bench / name).exists() {
    (bench / f"{name}.reached").write("")
    time.sleep(10ms)
  }
}

proc admit(bench: Path, tree: Str, title: Str, tier: Str, scope: Str, brief: Str) {
  record_env(bench)
  let wanted = json.decode(fp"{scope}".read_text()?)?.require_exact(Scope)?
  let clean = run.text git -C $tree status --porcelain
  fail "Worker worktree must start clean" when clean != ""
  let head = run.text git -C $tree rev-parse HEAD
  fail "base_revision differs from HEAD" when wanted.base_revision != head.trim()
  held(bench, "hold-before")
  let lease = bench / f"lease-{fp"{tree}".name()}"
  let mine = random.secure_bytes(8)?.hex()
  with lock = fs.lock(bench / "leases")? {
    fail "the worktree is taken" when lease.exists()
    lease.write(mine)
  }?
  let id = f"usrw_{mine}"
  (bench / f"{id}.status").write_atomic(RUNNING)
  (bench / f"{id}.session").write_atomic(json.encode({
    id, admitting_parent: e"USR_BRIDGE_PARENT_ID"?, worktree: tree, base_revision: head.trim(), title, tier, brief: fp"{brief}".read_text()?,
  })?)
  append(bench / "launched", id)
  held(bench, "hold-after")
  print (json.encode({session_id: id, status: "admitted"})?)
}

let bench = fp"{args[0]}"
match args[1..] {
  ["campaign", "list", "--json", _] => {
    if (bench / "blind").exists() {
      eprint "the list cannot be read"
      exit 1
    }
    let files = fs.children(bench)? |> where .name.ends_with(".session")
    print f"[{[file.path.read_text()? for file in files].join(",")}]"
  }
  ["campaign", "ack", id] => append(bench / "calls", f"ack {id}")
  ["start", tree, title, tier, scope, brief] => admit(bench, tree, title, tier, scope, brief)
  ["status", _, id] => print ((bench / f"{id}.status").read_text()?)
  ["reply", _, id, question, text] => {
    append(bench / "calls", f"reply {question} {fp"{text}".read_text()?}")
    (bench / f"{id}.status").write_atomic(RUNNING)
  }
  [verb, _, id, text] => {
    append(bench / "calls", f"{verb} {fp"{text}".read_text()?}")
    (bench / f"{id}.status").write_atomic(RUNNING)
    held(bench, "hold-resume")
  }
  ["cancel", _, id] => {
    append(bench / "calls", "cancel")
    (bench / f"{id}.status").write_atomic("""{"state":"cancelled","attention":"finished","pending_questions":[]}""")
    print "{\"released\":true,\"note\":\"\"}"
  }
  else => {
    eprint "unknown command"
    exit 1
  }
}
