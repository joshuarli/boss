##! A scripted model. It saves its prompt in DESK, waits while DESK/hold exists, fails while DESK/fail exists,
##! and otherwise replies with the last line of the prompt.

use io
use process
use time

cli main(desk: Path) {
  let prompt = io.stdin_text()?
  let pid = process.current_pid()?
  (desk / f"prompt-{pid}").write_atomic(prompt)
  (desk / "running").write_atomic(f"{pid}")
  while (desk / "hold").exists() { time.sleep(10ms) }
  if (desk / "fail").exists() {
    eprint "out of quota"
    exit 1
  }
  print f"heard: {prompt.trim().split("\n")[-1]}"
}
