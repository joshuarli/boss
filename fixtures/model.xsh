##! A scripted model. It saves its prompt in DESK and takes DESK/acts, a list of tool calls, waits while DESK/hold
##! exists, makes the calls through the server that tools.json names, and saves what they said. It fails while DESK/fail
##! exists, says QUIET while DESK/quiet does, and otherwise replies with the last line of the prompt.

use io
use json
use mcp.client
use process
use time

type Act = {tool: Str, args: Map[Any]}
type Server = {command: Str, args: List[Str]}
type Servers = {boss: Server}
type Tools = {mcpServers: Servers}

cli main(desk: Path) {
  let prompt = io.stdin_text()?
  let pid = process.current_pid()?
  let tools = p"tools.json".read_text()?
  let acts = (desk / "acts").read_text() ?? "[]"
  if (desk / "acts").exists() { (desk / "acts").remove() }
  (desk / f"prompt-{pid}").write_atomic(prompt)
  (desk / "running").write_atomic(f"{pid}")
  (desk / f"turn-{pid}").write("")
  while (desk / "hold").exists() { time.sleep(10ms) }
  if (desk / "fail").exists() {
    eprint "out of quota"
    exit 1
  }
  let calls = json.decode(acts)?.require(List[Act])?
  if !calls.is_empty() {
    let server = json.decode(tools)?.require(Tools)?.mcpServers.boss
    let connection = client.start([server.command, @server.args], client.options("model", "1"))?
    let said = [json.encode(client.call(connection, act.tool, act.args)?)? for act in calls]
    client.close(connection)
    (desk / f"did-{pid}").write_atomic(said.join("\n"))
  }
  if (desk / "quiet").exists() { print "QUIET" } else { print f"heard: {prompt.trim().split("\n")[-1]}" }
}
