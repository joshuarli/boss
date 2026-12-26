#!/usr/bin/env xsh
##! A scripted Chat Completions provider for Boss tests. It serves on loopback, writes its port to CONTROL/port, and
##! scripts each Boss turn from CONTROL/acts (a list of Boss tool calls, taken only by a turn whose desk started
##! after they were written), CONTROL/say (the reply text for one turn), CONTROL/hold, CONTROL/fail and
##! CONTROL/quiet. It records prompts, prefix sizes and tool results in CONTROL.

use bytes
use fs
use json
use net
use time

type Act = {tool: Str, args: Map[Any]}
type Usage = {prefix: Int, cached: Int, prompt_tokens: Int}

const WORKERS = 4

proc common_prefix(a: Str, b: Str) -> Int {
  let ab = bytes.from_text(a)
  let bb = bytes.from_text(b)
  var low = 0
  var high = if ab.len() < bb.len() { ab.len() } else { bb.len() }
  while low < high {
    let mid = (low + high + 1) / 2
    if ab.slice(0, mid) == bb.slice(0, mid) { low = mid } else { high = mid - 1 }
  }
  low
}

pure tokens(text: Str) -> Int {
  let count = text.byte_len()
  if count == 0 { 0 } else { (count + 3) / 4 }
}

proc measure(control: Path, prompt: Str) -> Result[Usage, Error] {
  let held = fs.lock(control / "cache.lock")?
  defer { let _ = fs.unlock(held) }
  let kept = (control / "cache").read_text()
  let prefix = if let Ok(previous) = kept { common_prefix(previous, prompt) } else { 0 }
  (control / "cache").write_atomic(prompt)
  let cached = prefix / 4
  let count = tokens(prompt)
  let line = json.encode({prefix_bytes: prefix, cached_tokens: cached, prompt_tokens: count})?
  let old = (control / "provider-log").read_text() ?? ""
  (control / "provider-log").write_atomic(old + line + "\n")
  Ok(Usage(prefix:, cached:, prompt_tokens: count))
}

proc read_request(peer: TcpConnection) -> Result[Str, Error] {
  var raw = b""
  while net.parse_request_head(raw)? == null {
    let part = peer.recv(8192)?
    assert !part.is_empty()
    raw = bytes.concat([raw, part])
  }
  guard let head = net.parse_request_head(raw)? else { fail "missing request" }
  let sizes = [h.value as Int for h in head.headers if h.name.lower() == "content-length"]
  var body = raw[head.consumed..]
  while body.len() < sizes[0] {
    let part = peer.recv(8192)?
    assert !part.is_empty()
    body = bytes.concat([body, part])
  }
  body.utf8()
}

proc send_sse(peer: TcpConnection, rows: List[Any]) {
  let parts = [f"data: {json.encode(row)?}" for row in rows]
  let response = parts.join("\n\n") + "\n\ndata: [DONE]\n\n"
  let _ = peer.send(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n")
  let _ = peer.send(bytes.from_text(response))
  let _ = peer.close()
  Ok(())
}

proc send_fail(peer: TcpConnection) {
  let _ = peer.send(b"HTTP/1.1 500 Internal Server Error\r\nConnection: close\r\n\r\n")
  let _ = peer.close()
}

pure reply_text(prompt: Str, quiet: Bool, scripted: Str?) -> Str {
  if quiet { "QUIET" } else if let given = scripted { given } else {
    let marker = "# Conversation\n\n"
    let at = prompt.find(marker) ?? -1
    if at < 0 { "heard: ?" } else {
      let rest = prompt.byte_slice(at + marker.byte_len(), prompt.byte_len() - at - marker.byte_len())
      let cut = rest.find("\n\n# Your notes") ?? rest.byte_len()
      let block = rest.byte_slice(0, cut).trim()
      let lines = block.split("\n")
      let last = if lines.is_empty() { "" } else { lines[-1] }
      f"heard: {last}"
    }
  }
}

proc usage_row(usage: Usage) -> Map[Any] {
  {
    prompt_tokens: usage.prompt_tokens,
    completion_tokens: 1,
    total_tokens: usage.prompt_tokens + 1,
    prompt_tokens_details: {cached_tokens: usage.cached},
  }
}

proc call_run(call_id: Str) -> Str {
  let parts = call_id.split("-")
  if parts.len() >= 2 { parts[1] } else { "" }
}

proc desk_path(control: Path, home: Str) -> Result[Path?, Error] {
  if home != "" {
    let fx = fp"{home}"
    let candidate = fx.parent().parent() / "desk" / fx.name()
    return Ok(candidate) when candidate.exists() ?? false
  }
  let desks = control.parent() / "state/desk"
  return Ok(null) unless desks.exists() ?? false
  var best = null
  var best_number = -1
  for entry in fs.children(desks, ordered: true)? {
    if entry.kind == "dir" and rx"^[0-9]+$".matches(entry.name) {
      let number = entry.name as Int
      if number > best_number {
        best = entry.path
        best_number = number
      }
    }
  }
  Ok(best)
}

proc take_acts(control: Path, desk: Path?) -> Result[List[Act], Error] {
  let file = control / "acts"
  return Ok([]) unless file.exists() ?? false
  if desk != null {
    let wrote = (fs.stat(file)?).mtime_ns
    if let Ok(info) = fs.stat(desk) {
      return Ok([]) when wrote > info.mtime_ns
    }
  }
  let script = file.read_text()?
  let _ = file.remove()
  Ok(json.decode(script)?.require()?)
}

proc handle(control: Path, peer: TcpConnection) {
  let body = read_request(peer)?
  let raw = json.decode(body)?.require(Map[Any])?
  let messages = (raw.get("messages") ?? null).require(List[Any])?
  let model_value = raw.get("model") ?? ""
  let model = if model_value is Str { model_value } else { "local-model" }
  var prompt = ""
  var has_assistant = false
  var run_id = ""
  let results: List[Str] = collect {
    for item in messages {
      let fields = item.require(Map[Any])?
      let role = (fields.get("role") ?? null).require(Str)?
      if role == "user" {
        let content = (fields.get("content") ?? null).require(Str)?
        if prompt == "" { prompt = content }
      } else if role == "assistant" {
        has_assistant = true
        let calls_value = fields.get("tool_calls") ?? null
        if calls_value is List[Any] {
          let calls = calls_value.require(List[Any])?
          if !calls.is_empty() {
            let first = calls[0].require(Map[Any])?
            let call_id = (first.get("id") ?? null).require(Str)?
            run_id = call_run(call_id)
          }
        }
      } else if role == "tool" {
        yield (fields.get("content") ?? null).require(Str)?
      }
    }
  }
  var scripted = null
  if !has_assistant {
    let lines = ((control / "starting").read_text() ?? "").trim().split("\n")
    if lines.is_empty() or lines[0] == "" { fail "the scripted provider saw no starting pid" }
    run_id = lines[0]
    let home = if lines.len() > 1 { lines[1] } else { "" }
    let acts = take_acts(control, desk_path(control, home)?)?
    let say_file = control / "say"
    if say_file.exists() ?? false {
      scripted = say_file.read_text() ?? ""
      let _ = say_file.remove()
    }
    (control / f"prompt-{run_id}").write_atomic(prompt)
    (control / "running").write_atomic(run_id)
    (control / f"turn-{run_id}").write("")
    let usage = measure(control, prompt)?
    while (control / "hold").exists() ?? false {
      time.sleep(10ms)
    }
    if (control / "fail").exists() ?? false {
      send_fail(peer)
      return Ok(())
    }
    if !acts.is_empty() {
      if scripted != null { (control / f"say-{run_id}").write_atomic(scripted) }
      let rows: List[Any] = collect {
        for index in range(acts.len()) {
          let act = acts[index]
          let entry: Map[Any] = {
            index: index, id: f"call-{run_id}-{index}", type: "function",
            function: {name: f"mcp_boss_{act.tool}", arguments: json.encode(act.args)?},
          }
          yield {id: "chat-tool", model: model, choices: [{index: 0, delta: {tool_calls: [entry]}, finish_reason: null}]}
        }
        yield {id: "chat-tool", model: model, choices: [{index: 0, delta: {}, finish_reason: "tool_calls"}]}
        yield {id: "chat-tool", model: model, choices: [], usage: usage_row(usage)}
      }
      return send_sse(peer, rows)
    }
    let text = reply_text(prompt, (control / "quiet").exists() ?? false, scripted)
    return send_sse(peer, [
      {id: "chat-local", model: model, choices: [{index: 0, delta: {role: "assistant", content: text}, finish_reason: null}]},
      {id: "chat-local", model: model, choices: [{index: 0, delta: {}, finish_reason: "stop"}]},
      {id: "chat-local", model: model, choices: [], usage: usage_row(usage)},
    ])
  }
  let saved: List[Str] = [json.encode({content: [{type: "text", text: text}]})? for text in results]
  (control / f"did-{run_id}").write_atomic(saved.join("\n"))
  let saved_say = control / f"say-{run_id}"
  if saved_say.exists() ?? false {
    scripted = saved_say.read_text() ?? ""
    let _ = saved_say.remove()
  }
  let usage = measure(control, prompt)?
  if (control / "fail").exists() ?? false {
    send_fail(peer)
    return Ok(())
  }
  let text = reply_text(prompt, (control / "quiet").exists() ?? false, scripted)
  send_sse(peer, [
    {id: "chat-local", model: model, choices: [{index: 0, delta: {role: "assistant", content: text}, finish_reason: null}]},
    {id: "chat-local", model: model, choices: [{index: 0, delta: {}, finish_reason: "stop"}]},
    {id: "chat-local", model: model, choices: [], usage: usage_row(usage)},
  ])
}

proc serve(control: Path, listener: TcpListener) {
  loop {
    let peer = listener.accept()?
    match handle(control, peer) {
      Ok(_) => ()
      Err(problem) => {
        eprint --flush f"provider: {problem.message}"
        let _ = peer.close()
      }
    }
  }
}

proc watch(control: Path) {
  loop {
    time.sleep(150ms)
    if !(control.exists() ?? true) { exit 0 }
  }
}

let control = fp"{args.get(0)?}"
let listener = net.listen("127.0.0.1", 0)?
(control / "port").write_atomic(f"{listener.port}\n")
let jobs = [index for index in range(WORKERS + 1)] |> par-map(jobs: WORKERS + 1, settle: true) { |index|
  if index == WORKERS { watch(control) } else { serve(control, listener) }
}
let _ = jobs
