##! Older entries than the newest page.

use boss.store
use fixtures.drive

test the_page_can_load_older_entries { |ctx|
  let root = ctx.temp_root
  let _ = drive.settings(ctx.xsh_bin, root)?
  let boss = drive.start(ctx.xsh_bin, root)?
  let cookie = drive.join(ctx.xsh_bin, root, boss)?
  let db = store.open(root / "state")?
  for number in range(205) { store.record(db, f"old-{number}", .Action, f"old message {number}") }
  let _ = db.close()
  let newest = drive.log(boss, cookie)?
  assert newest.len() == store.PAGE
  assert newest[0].seq == 6 and newest[-1].seq == 205
  assert newest[0].body == "old message 5"
  let older = drive.log(boss, cookie, "?before=6")?
  assert [entry.seq for entry in older] == [1, 2, 3, 4, 5]
  assert older[0].body == "old message 0"
  assert drive.log(boss, cookie, "?before=1")? == []
  assert drive.ask(boss, "GET", "/entries?before=x", cookie:)?.status == 400
}
