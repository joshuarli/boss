##! A probe that shows what a process can read: tries two paths from its arguments and writes result.json in the
##! current directory with what it read or why it could not.

use env
use fs

proc escape(text: Str) -> Str { text.replace("\"", with: "'").replace("\n", with: " ") }

proc read_one(label: Str, path: Str) -> Str {
  let got = match fp"{path}".read_text() {
    Ok(text) => "read:" + text.trim()
    Err(problem) => "denied:" + problem.message
  }
  "  \"" + label + "\": \"" + escape(got) + "\""
}

proc main() {
  let home_canary = args.get(0)?
  let state_canary = args.get(1)?
  let home_value = env.get_or("HOME", "") ?? ""
  var entries: List[Str] = [read_one("home_canary", home_canary), read_one("state_canary", state_canary)]
  entries += ["  \"worker_home\": \"" + escape(home_value) + "\""]
  p"result.json".write("{\n" + entries.join(",\n") + "\n}\n")
}

main()
