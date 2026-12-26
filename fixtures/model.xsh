##! A scripted model. It saves its prompt in DESK and takes DESK/acts, a list of tool calls, starts the server that
##! tools.json names, waits while DESK/hold exists, makes the calls and saves what they said. While DESK/late exists, it
##! starts the server only after the wait. It fails while DESK/fail exists, says QUIET while DESK/quiet does, says
##! DESK/say when present, and otherwise replies with the last line of the prompt.

use io
use json
use mcp.client
use process
use time

type Act = {tool: Str, args: Map[Any]}
type Server = {command: Str, args: List[Str]}
type Servers = {boss: Server}
type Tools = {mcpServers: Servers}

proc connect() -> Result[client.Connection, Error] {
  let server = json.decode(p"tools.json".read_text()?)?.require(Tools)?.mcpServers.boss
  client.start([server.command, @server.args], client.options("model", "1"))
}

cli main(desk: Path) {
  let prompt = io.stdin_text()?
  let pid = process.current_pid()?
  let calls = json.decode((desk / "acts").read_text() ?? "[]")?.require(List[Act])?
  (desk / "acts").remove()
  var reply = null
  if (desk / "say").exists() {
    reply = (desk / "say").read_text()?
    (desk / "say").remove()
  }
  let early = if calls.is_empty() or (desk / "late").exists() { null } else { connect()? }
  (desk / f"prompt-{pid}").write_atomic(prompt)
  (desk / "running").write_atomic(f"{pid}")
  (desk / f"turn-{pid}").write("")
  while (desk / "hold").exists() { time.sleep(10ms) }
  if (desk / "fail").exists() {
    eprint "out of quota"
    exit 1
  }
  if !calls.is_empty() {
    let connection = if early == null { connect()? } else { early }
    let said = [json.encode(client.call(connection, act.tool, act.args)?)? for act in calls]
    client.close(connection)
    (desk / f"did-{pid}").write_atomic(said.join("\n"))
  }
  if (desk / "quiet").exists() {
    print "QUIET"
  } else if reply != null {
    print $reply
  } else {
    print f"heard: {prompt.trim().split("\n")[-1]}"
  }
}
