##! Stage 5: prompt order, XFX usage rows and cache reuse with a scripted provider.

use boss.store
use boss.turn
use bytes
use fixtures.drive
use fs
use json
use process

type LogRow = {prefix_bytes: Int, cached_tokens: Int, prompt_tokens: Int}
type UsageRow = {input_tokens: Int?, prompt_tokens: Int?, cache_read_tokens: Int?, prefix_hash: Str?, cache_epoch: Str?}

pure entry(seq: Int, kind: store.Kind, body: Str) -> store.Entry {
  store.Entry(seq:, id: f"entry-{seq}", kind:, body:, at: 1700000000000 + seq * 1000, answers: null)
}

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

proc usage_rows(xfx: Path, home: Path) -> Result[List[UsageRow], Error] {
  let plan = process.command_argv(xfx, [f"{xfx}", "observe", "--json", "--store", f"{home}"])
  let out = process.capture(plan)?
  assert out.status.ok, f"xfx observe failed: {(out.stderr as Str).trim()}"
  let doc = json.decode(out.stdout as Str)?.require(Map[Any])?
  let rows = (doc.get("usage") ?? null).require(List[Any])?
  Ok([row.require(UsageRow)? for row in rows])
}

test prompt_puts_the_stable_prefix_first_and_the_mutable_tail_last {
  let sight = turn.Sight(
    orders: "Guard the teapot.",
    repositories: ["acme/teapot"],
    facts: [turn.Told(name: "Kettle", text: "boiling")],
    notes: [store.Note(name: "teapot", body: "It must not drip.", at: 1700000000000)],
    items: [],
    timers: [],
    history: [entry(1, .Owner, "one")],
    fresh: [entry(2, .Owner, "two")],
  )
  let prompt = turn.prompt(sight)?
  let order = [
    "# Standing orders", "# Rules for this chat", "# Repositories that workers can use", "# Conversation", "# Your notes",
    "# Open work items", "# Running timers", "# Facts",
  ]
  var last = -1
  for title in order {
    let at = prompt.find(title) ?? -1
    assert at > last, f"{title} is out of order"
    last = at
  }
  let conversation = prompt.split("# Conversation")[1].split("# Your notes")[0]
  let one = conversation.find("Owner: one") ?? -1
  let two = conversation.find("Owner: two") ?? -1
  assert one >= 0 and two > one
  let kettle = prompt.find("## Kettle") ?? -1
  let facts = prompt.find("# Facts") ?? -1
  assert kettle > facts
}

test a_later_turn_reads_the_unchanged_prefix_from_the_provider_cache { |ctx|
  let root = ctx.temp_root
  let _ = drive.settings(ctx.xsh_bin, root)?
  let boss = drive.start(ctx.xsh_bin, root)?
  let cookie = drive.join(ctx.xsh_bin, root, boss)?
  let _ = drive.say(boss, cookie, 1, "first")?
  let _ = drive.until_answered(boss, cookie, 1)?
  let first_id = (root / "desk/running").read_text()?
  let first = (root / f"desk/prompt-{first_id}").read_text()?
  let said = drive.say(boss, cookie, 2, "second")?
  let second_seq = json.decode(said.text)?.require(drive.Kept)?.seq
  let _ = drive.until_answered(boss, cookie, second_seq)?
  let second_id = (root / "desk/running").read_text()?
  let second = (root / f"desk/prompt-{second_id}").read_text()?
  assert first_id != second_id
  let log = (root / "desk/provider-log").read_text()?.trim().split("\n")
  assert log.len() == 2
  let first_use = json.decode(log[0])?.require(LogRow)?
  let second_use = json.decode(log[1])?.require(LogRow)?
  let common = common_prefix(first, second)
  let expected = common / 4
  assert expected > 0
  assert first_use.prefix_bytes == 0 and first_use.cached_tokens == 0
  assert second_use.prefix_bytes == common and second_use.cached_tokens == expected
  let prefix = second.byte_slice(0, common)
  assert prefix == first.byte_slice(0, common)
  assert "# Standing orders" in prefix and "Guard the teapot." in prefix
  assert "# Rules for this chat" in prefix and "# Repositories that workers can use" in prefix
  assert "# Conversation" in prefix and "Owner: first" in prefix
  assert "# Your notes" not in prefix and "# Facts" not in prefix
  let xfx = drive.xfx_binary()?
  let fx = root / "state/fx"
  let homes = [child.name for child in fs.children(fx, ordered: true)?]
  assert homes == ["1", "2"]
  let first_rows = usage_rows(xfx, fx / "1")?
  let second_rows = usage_rows(xfx, fx / "2")?
  assert first_rows.len() == 1 and second_rows.len() == 1
  let first_row = first_rows[0]
  let second_row = second_rows[0]
  assert first_row.cache_read_tokens == 0
  assert second_row.cache_read_tokens == expected
  assert second_row.prompt_tokens == second_use.prompt_tokens
  assert second_row.input_tokens == second_use.prompt_tokens - expected
  assert first_row.prefix_hash == second_row.prefix_hash and first_row.prefix_hash != null
  assert second_row.cache_epoch != null and second_row.cache_epoch.starts_with("e1-")
}

test a_route_key_file_reaches_xfx_through_boss { |ctx|
  let root = ctx.temp_root
  let key = root / "route.key"
  key.write("route-key-0123456789\n", mode: 0o600)
  let _ = drive.settings(
    ctx.xsh_bin, root, xfx_provider: "openrouter", xfx_model: "deepseek/deepseek-v4.1-flash-1214",
    xfx_extra: f"key_file = \"{key}\"",
  )?
  let boss = drive.start(ctx.xsh_bin, root)?
  let cookie = drive.join(ctx.xsh_bin, root, boss)?
  let _ = drive.say(boss, cookie, 1, "first")?
  let answered = drive.until_answered(boss, cookie, 1)?
  assert answered.len() == 2 and answered[-1].kind == .Boss and answered[-1].answers == answered[0].seq, "the turn through the key-file route did not answer"
}

test a_missing_route_key_file_is_refused { |ctx|
  let root = ctx.temp_root
  let file = drive.settings(ctx.xsh_bin, root, xfx_extra: "key_file = \"/no/such/key\"")?
  let refused = run.capture --text --timeout=20s $ctx.xsh_bin main.xsh -- pair $file
  assert !refused.status.ok and "xfx.key_file" in refused.stderr, refused.stderr
}
