#!/usr/bin/env xsh
##! A scripted pull request forge for tests. BENCH/pr.json holds {"state": "open"|"closed"|"merged", "head": "..."}.
##! `view` prints it. `merge` appends one line to BENCH/merges, refuses unless the pull request is open at the given head,
##! marks it merged, and waits while BENCH/hold-merge exists.

use env
use fs
use json
use time

enum State: Str { Open = "open", Closed = "closed", Landed = "merged" }
type Pr = {state: State, head: Str}

proc append(file: Path, line: Str) { with lock = fs.lock(fp"{file}.lock")? { file.write((file.read_text() ?? "") + line + "\n")? }? }

proc held(bench: Path, name: Str) {
  while (bench / name).exists() {
    (bench / f"{name}.reached").write("")
    time.sleep(10ms)
  }
}

let bench = fp"{args[0]}"
let file = bench / "pr.json"
match args[1..] {
  ["view", _, _] => {
    let pr = json.decode(file.read_text()?)?.require(Pr)?
    print (json.encode(pr)?)
  }
  ["merge", repository, pull, head] => {
    let seen = {[item.name.decode_lossy()]: item.value.decode_lossy() for item in env.entries()?}
    (bench / "forge-env.json").write_atomic(json.encode(seen)?)
    append(bench / "merges", f"merge {repository} {pull} {head}")
    let pr = json.decode(file.read_text()?)?.require(Pr)?
    if pr.state != .Open {
      eprint f"the pull request is {pr.state}"
      exit 1
    }
    if pr.head != head {
      eprint f"the head is {pr.head}, not {head}"
      exit 1
    }
    file.write_atomic(json.encode(Pr(state: .Landed, head: pr.head))?)
    held(bench, "hold-merge")
    print "merged"
  }
  else => {
    eprint "unknown command"
    exit 1
  }
}
