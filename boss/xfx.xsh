#!/usr/bin/env xsh
##! Run one Boss turn through XFX's ACP server. Usage: xfx.xsh -- BINARY PROVIDER MODEL EFFORT ENDPOINT [PROTOCOL [KEY_FILE]]
##!
##! The prompt arrives on standard input, tools.json in the current directory names Boss's tools server, and the
##! assistant's final text goes to standard output. A private FX_HOME is prepared under the state directory for the
##! turn, and the ACP process runs from it so a later turn can remove the desk without disturbing it.

use bytes
use fs
use io
use json
use process
use time

type Server = {command: Str, args: List[Str]?}
type Servers = {boss: Server}
type Tools = {mcpServers: Servers}
type Message = {jsonrpc: Str?, id: Any?, method: Str?, params: Map[Any]?, result: Map[Any]?, error: Any?}
type Chunk = {type: Str, text: Str?}
type Answer = {result: Map[Any], text: Str}

const LINE_LIMIT = 4194304
const RUN_TIME = 3600s

proc write_text(child: ProcessHandle, text: Str) {
  var rest = bytes.from_text(text)
  while !rest.is_empty() {
    let count = child.write_stdin(rest, timeout: 30s)?
    rest = rest.slice(count)
  }
  Ok(())
}

proc exchange(child: ProcessHandle, id: Int, method: Str, params: Map[Any]) -> Result[Answer, Error] {
  let sent: Map[Any] = {jsonrpc: "2.0", id: id, method: method, params: params}
  write_text(child, json.encode(sent)? + "\n")
  var text = ""
  loop {
    guard let line = child.read_stdout_line(LINE_LIMIT, timeout: RUN_TIME)? else {
      fail "xfx acp closed before replying"
    }
    let message = json.decode(line as Str)?.require(Message)?
    if message.method != null {
      let called = message.method
      if called == "session/update" {
        let fields = message.params ?? {}
        let update_value = fields.get("update") ?? null
        if update_value is Map[Any] {
          let update = update_value.require(Map[Any])?
          if (update.get("sessionUpdate") ?? "") == "agent_message_chunk" {
            let content_value = update.get("content") ?? null
            if content_value is Map[Any] {
              let block = content_value.require(Chunk)?
              if block.type == "text" {
                if let piece = block.text { text += piece }
              }
            }
          }
        }
      } else if called == "session/request_permission" {
        if let asked = message.id {
          let reply: Map[Any] = {
            jsonrpc: "2.0", id: asked, result: {outcome: {outcome: "selected", optionId: "reject_once"}},
          }
          write_text(child, json.encode(reply)? + "\n")
        }
      }
      continue
    }
    if message.error != null {
      fail f"xfx acp error: {json.encode(message.error ?? null)?}"
    }
    if let got = message.id {
      return Ok(Answer(result: message.result ?? {}, text:)) when got is Int and got == id
    }
  }
}

proc prepare_home(cwd: Path) -> Result[Path, Error] {
  let name = cwd.name()
  return Err(error.failure("the XFX runner must run in Boss's numbered desk")) unless rx"^[0-9]+$".matches(name)
  let state = cwd.parent().parent()
  let root = state / "fx"
  root.mkdir()
  root.chmod(0o700)
  let current = name as Int
  for entry in fs.children(root, ordered: true)? {
    if rx"^[0-9]+$".matches(entry.name) and entry.name as Int < current - 1 {
      let _ = entry.path.remove()
    }
  }
  let home = root / name
  home.mkdir()
  home.chmod(0o700)
  Ok(home)
}

proc perform(home: Path, cwd: Path, prompt: Str, binary: Str, provider: Str, model: Str, effort: Str, endpoint: Str, protocol: Str, key_file: Str) -> Result[Str, Error] {
  let tools = json.decode((cwd / "tools.json").read_text()?)?.require(Tools)?
  let server = tools.mcpServers.boss
  let server_args = server.args ?? []
  var auth: Map[Any] = {type: "none"}
  if key_file != "" { auth = {type: "file", path: key_file} }
  let connection: Map[Any] = {protocol: protocol, base_url: endpoint, auth: auth}
  var providers: Map[Any] = {}
  providers[provider] = connection
  var models: Map[Any] = {}
  models[provider] = model
  let permission: Map[Any] = {"*": "allow", read: "deny"}
  let settings: Map[Any] = {provider: provider, providers: providers, models: models, tools: ["read_file"], permission: permission}
  (home / "settings.json").write_atomic(json.encode(settings)?)
  (home / "settings.json").chmod(0o600)
  let mcp: Map[Any] = {mcp: {boss: {command: [server.command, @server_args]}}}
  (home / "mcp.json").write_atomic(json.encode(mcp)?)
  (home / "mcp.json").chmod(0o600)
  let plan = process.command_argv(
    binary,
    [binary, "acp", "--provider", provider, "--model", model, "--effort", effort],
    cwd: home,
    env: {FX_HOME: f"{home}"},
  )
  let child = process.spawn_duplex(plan, RUN_TIME)?
  let outcome = session(child, cwd, prompt, server)
  child.close_stdin()
  let err_bytes = if let Ok(bytes) = child.read_stderr(65536) { bytes ?? b"" } else { b"" }
  let status = wait child?
  let err = err_bytes.utf8() ?? ""
  match outcome {
    Ok(reply) => {
      guard status.ok else { fail f"xfx acp failed: {err.trim()}" }
      Ok(reply)
    }
    Err(problem) => fail f"{problem.message}: {err.trim()}",
  }
}

proc session(child: ProcessHandle, cwd: Path, prompt: Str, server: Server) -> Result[Str, Error] {
  let initial: Map[Any] = {
    protocolVersion: 1,
    clientCapabilities: {fs: {readTextFile: false, writeTextFile: false}, terminal: false},
  }
  let _ = exchange(child, 1, "initialize", initial)?
  let server_args = server.args ?? []
  let acp_server: Map[Any] = {name: "boss", command: server.command, args: server_args}
  let created = exchange(child, 2, "session/new", {cwd: f"{cwd}", mcpServers: [acp_server]})?
  let session_id = (created.result.get("sessionId") ?? null).require(Str)?
  let asked = exchange(child, 3, "session/prompt", {sessionId: session_id, prompt: [{type: "text", text: prompt}]})?
  let stop = (asked.result.get("stopReason") ?? null).require(Str)?
  return Err(error.failure(f"xfx stopped the turn: {stop}")) when stop != "end_turn"
  let reply = asked.text.trim()
  return Err(error.failure("xfx returned no text")) when reply == ""
  Ok(reply)
}

let cwd = fs.cwd()?.resolve()?
let prompt = io.stdin_text()?
let binary = args.get(0)?
let provider = args.get(1)?
let model = args.get(2)?
let effort = args.get(3)?
let endpoint = args.get(4)?
let protocol = args.get(5) ?? "openai-chat-completions"
let key_file = args.get(6) ?? ""
let reply = prepare_home(cwd)? |> perform(_, cwd, prompt, binary, provider, model, effort, endpoint, protocol, key_file)?
print $reply
