##! Web Push: RFC vectors for the crypto, VAPID, subscriptions and notifications.

use boss.gcm
use boss.p256
use boss.push
use boss.store
use bytes
use crypto
use fixtures.drive
use fs
use json
use process
use random
use time

type Claims = {aud: Str, exp: Int, sub: Str}
type Header = {alg: Str, typ: Str}
type KeyReply = {key: Str}
type Captured = {
  method: Str, path: Str, authorization: Str, ttl: Str, encoding: Str, media: Str, body: Str,
}
type SubKeys = {p256dh: Str, auth: Str}
type SubBody = {endpoint: Str, expirationTime: Int?, keys: SubKeys}
type PushFixture = {process: ProcessHandle, desk: Path, port: Int}
type Scene = {
  root: Path, boss: drive.Running, cookie: Str, fixture: ProcessHandle, desk: Path, port: Int,
  private: Bytes, public: Str, auth: Str,
}

test aes_and_hkdf_match_published_vectors { |_|
  let zero_key = bytes.zero(16)?
  let zero_nonce = bytes.zero(12)?
  assert crypto.aes128_gcm_seal(zero_key, zero_nonce, b"", b"")?.hex() == "58e2fccefa7e3061367f1d57a4e7455a"
  assert (crypto.aes128_gcm_open(zero_key, zero_nonce, b"", crypto.aes128_gcm_seal(zero_key, zero_nonce, b"", b"")?)? ?? b"x") == b""
  let ikm = p256.b64url_decode("yqdlZ-tYemfogSmv7Ws5PQ")?
  let salt = p256.b64url_decode("I1BsxtFttlv3u_Oo94xnmw")?
  let record = gcm.encrypt_record(ikm, salt, bytes.from_text("I am the walrus"))?
  let body = bytes.concat([salt, bytes.pack_be(4096, 4)?, bytes.from_ints([0])?, record])
  assert p256.b64url(body) == "I1BsxtFttlv3u_Oo94xnmwAAEAAA-NAVub2qFgBEuQKRapoZu-IxkIva3MEB1PD-ly8Thjg"
  assert gcm.decrypt_record(ikm, salt, record)? == bytes.from_text("I am the walrus")
  let last = record.byte_at(record.len() - 1) ?? 0
  let flipped = if last % 2 == 0 { last + 1 } else { last - 1 }
  let tampered = bytes.concat([record[..record.len() - 1], bytes.from_ints([flipped])?])
  assert gcm.decrypt_record(ikm, salt, tampered) is Err(_)
  let info = bytes.concat([bytes.from_text("Content-Encoding: nonce"), bytes.from_ints([0])?])
  let expanded = gcm.hkdf_expand(gcm.hkdf_extract(salt, ikm)?, info, 12)?
  assert expanded == (gcm.content_keys(ikm, salt)?).nonce
}

test p256_matches_rfc_6979_rfc_5903_and_verifies_es256 { |_|
  let d = p256.from_hex("c9afa9d845ba75166b5c215767b1d6934e50c3db36e89b127b8a622b120f6721")?
  let public = p256.public_of(d)?
  assert public.hex() ==
    "0460fed4ba255a9d31c961eb74c6356d68c049b8923b61fa6ce669622e60f29fb67903fe1008b8bc99a41ae9e95628bc64f2f1b20c2d7e9f5177a3c294d4462299"
  # RFC 6979 A.2.5's signature of "sample": the published r || s verifies, and so does a fresh signature.
  let known = p256.from_hex(
    "efd48b2aacb6a8fd1140dd9cd45e81d69d2c877b56aaf991c34d0ea84eaf3716f7cb1c942d657c41d436c7a1b6e29f65f3e900dbb9aff4064dc4ab2f843acda8",
  )?
  assert p256.verify(public, bytes.from_text("sample"), known)?
  assert !p256.verify(public, bytes.from_text("other"), known)?
  let sample = p256.sign(d, bytes.from_text("sample"))?
  assert sample.len() == 64 and p256.verify(public, bytes.from_text("sample"), sample)?
  assert !p256.verify(public, bytes.from_text("other"), sample)?
  let low = p256.sign_low(d, bytes.from_text("test"))?
  assert p256.verify(public, bytes.from_text("test"), low)?
  assert low[32..].hex() <= "7fffffff800000007fffffffffffffffde737d56d38bcf4279dce5617e3192a8"
  let last = sample.byte_at(63) ?? 0
  let flipped = if last == 255 { 0 } else { last + 1 }
  let tampered = bytes.concat([sample[..63], bytes.from_ints([flipped])?])
  assert !p256.verify(public, bytes.from_text("sample"), tampered)?

  let gi = p256.from_hex("c88f01f510d9ac3f70a292daa2316de544e9aab8afe84049c62a9c57862d1433")?
  let gr = p256.from_hex("c6ef9c5d78ae012a011164acb397ce2088685d8f06bf9be0b283ab46476bee53")?
  let gi_public = p256.public_of(gi)?
  let gr_public = p256.public_of(gr)?
  assert gi_public.hex() ==
    "04dad0b65394221cf9b051e1feca5787d098dfe637fc90b9ef945d0c37725811805271a0461cdb8252d61f1c456fa3e59ab1f45b33accf5f58389e0577b8990bb3"
  assert gr_public.hex() ==
    "04d12dfb5289c8d4f81208b70270398c342296970a0bccb74c736fc7554494bf6356fbf3ca366cc23e8157854c13c58d6aac23f046ada30f8353e74f33039872ab"
  assert p256.shared(gi, gr_public)?.hex() == "d6840f6b42f6edafd13116e0e12565202fef8e9ece7dce03812464d04b9442de"
}

test a128gcm_push_bodies_match_rfc_8291 { |_|
  let ua_private = p256.b64url_decode("q1dXpw3UpT5VOmu_cf_v6ih07Aems3njxI-JWgLcM94")?
  let ua_public = p256.b64url_decode("BCVxsr7N_eNgVRqvHtD0zTZsEc6-VV-JvLexhqUzORcxaOzi6-AYWXvTBHm4bjyPjs7Vd8pZGH6SRpkNtoIAiw4")?
  let sender_private = p256.b64url_decode("yfWPiYE-n46HLnH0KqZOF1fJJU3MYrct3AELtAQ-oRw")?
  let salt = p256.b64url_decode("DGv6ra1nlYgDCS1FRnbzlw")?
  let auth = p256.b64url_decode("BTBZMqHH6r4Tts7J_aSIgg")?
  let text = "When I grow up, I want to be a watermelon"
  let body = push.seal(ua_public, auth, bytes.from_text(text), salt, sender_private)?
  assert p256.b64url(body) ==
    "DGv6ra1nlYgDCS1FRnbzlwAAEABBBP4z9KsN6nGRTbVYI_c7VJSPQTBtkgcy27mlmlMoZIIgDll6e3vCYLocInmYWAmS6TlzAC8wEqKK6PBru3jl7A_yl95bQpu6cVPTpK4Mqgkf1CXztLVBSt2Ks3oZwbuwXPXLWyouBWLVWGNWQexSgSxsj_Qulcy4a-fN"
  assert push.open(body, ua_private, auth)? == bytes.from_text(text)
  assert push.open(body[..10], ua_private, auth) is Err(_)
}

test vapid_tokens_verify_with_the_key_they_carry { |_|
  let keys = p256.generate()?
  let aud = "https://push.example.net"
  let subject = "https://boss.example.net"
  let token = push.vapid_token(keys.private, aud, 2000000000, subject)?
  let parts = token.split(".")
  assert parts.len() == 3
  let header = json.decode(p256.b64url_decode(parts[0])?.utf8()?)?.require(Header)?
  assert header.alg == "ES256" and header.typ == "JWT"
  let claims = json.decode(p256.b64url_decode(parts[1])?.utf8()?)?.require(Claims)?
  assert claims.aud == aud and claims.exp == 2000000000 and claims.sub == subject
  let signature = p256.b64url_decode(parts[2])?
  assert signature.len() == 64
  assert p256.verify(keys.public, bytes.from_text(f"{parts[0]}.{parts[1]}"), signature)?
  let forged_claims = p256.b64url(bytes.from_text(json.encode(Claims(aud: "https://evil.example", exp: 2000000000, sub: subject))?))
  let wrong = p256.verify(keys.public, bytes.from_text(f"{parts[0]}.{forged_claims}"), signature)?
  assert !wrong
  let authorization = push.vapid_authorization(keys.private, keys.public, aud, 2000000000, subject)?
  let parts_header = authorization.split(", ")
  assert parts_header.len() == 2 and parts_header[0].starts_with("vapid t=") and parts_header[1] == f"k={p256.b64url(keys.public)}"
  let carried = parts_header[0][8..].split(".")
  assert carried.len() == 3 and p256.verify(keys.public, bytes.from_text(f"{carried[0]}.{carried[1]}"), p256.b64url_decode(carried[2])?)?
}

proc start_fixture(xsh: Path, root: Path) -> Result[PushFixture, Error] {
  let desk = root / "push"
  desk.mkdir()
  let out = root / "push.out"
  out.write("")
  let err = root / "push.err"
  err.write("")
  let script = p"fixtures/push.xsh".resolve()?
  let running = spawn run $xsh $script -- $desk > $out 2>> $err ?
  drive.until_exists(desk / "port")
  Ok(PushFixture(process: running, desk:, port: (desk / "port").read_text()?.trim() as Int))
}

proc open_scene(ctx: TestContext) -> Result[Scene, Error] {
  let root = ctx.temp_root
  let _ = drive.settings(ctx.xsh_bin, root)?
  let fixture = start_fixture(ctx.xsh_bin, root)?
  let boss = drive.start(ctx.xsh_bin, root)?
  let cookie = drive.join(ctx.xsh_bin, root, boss)?
  let browser = p256.generate()?
  let auth = p256.b64url(random.secure_bytes(16)?)
  Ok(Scene(
    root:, boss:, cookie:, fixture: fixture.process, desk: fixture.desk, port: fixture.port,
    private: browser.private, public: p256.b64url(browser.public), auth:,
  ))
}

proc stop(handle: ProcessHandle) {
  if process.kill(handle.pid, "0") is Ok(_) {
    let _ = process.kill(handle.pid, "KILL")
    let _ = wait handle
  }
}

proc close_scene(scene: Scene) {
  stop(scene.fixture)
  stop(scene.boss.process)
}

pure endpoint(scene: Scene, path: Str) -> Str { f"http://127.0.0.1:{scene.port}{path}" }

proc subscription_body(scene: Scene, path: Str) -> Result[Str, Error] {
  json.encode(SubBody(
    endpoint: endpoint(scene, path), expirationTime: null, keys: SubKeys(p256dh: scene.public, auth: scene.auth),
  ))?
}

proc subscribe(scene: Scene, path: Str) -> Result[drive.Reply, Error] {
  drive.ask(scene.boss, "POST", "/push/subscription", cookie: scene.cookie, body: subscription_body(scene, path)?)
}

proc captures(desk: Path) -> Result[List[Captured], Error] {
  let names = [child.name for child in fs.children(desk)? if child.name.starts_with("request-")] |> sort()
  let out = collect {
    for name in names { yield json.read(desk / name)?.require(Captured)? }
  }
  Ok(out)
}

proc subscription_count(root: Path) -> Result[Int, Error] {
  let db = store.open(root / "state")?
  let count = store.subscriptions(db)?.len()
  let _ = db.close()
  Ok(count)
}

proc notified_mark(root: Path) -> Result[Int, Error] {
  let db = store.open(root / "state")?
  let mark = store.notified(db)?
  let _ = db.close()
  Ok(mark)
}

proc wait_captures(desk: Path, count: Int) -> Result[List[Captured], Error] {
  wait until captures(desk)?.len() >= count within 50s every 20ms
  captures(desk)
}

proc wait_subscriptions(root: Path, count: Int) {
  wait until subscription_count(root)? == count within 30s every 20ms
}

proc wait_notified(root: Path, seq: Int) {
  wait until notified_mark(root)? >= seq within 30s every 20ms
}

proc check_push(capture: Captured, scene: Scene, path: Str) {
  assert capture.method == "POST"
  assert capture.path == path
  assert capture.ttl == "86400"
  assert capture.encoding == "aes128gcm"
  assert capture.authorization.starts_with("vapid t=")
  let pair = capture.authorization[8..].split(", k=", maxsplit: 1)
  assert pair.len() == 2
  let pieces = pair[0].split(".")
  assert pieces.len() == 3
  let signed = f"{pieces[0]}.{pieces[1]}"
  let public = p256.b64url_decode(pair[1])?
  let signature = p256.b64url_decode(pieces[2])?
  assert p256.verify(public, bytes.from_text(signed), signature)?
  let served = json.decode(drive.ask(scene.boss, "GET", "/push/key")?.text)?.require(KeyReply)?.key
  assert pair[1] == served, "the VAPID header key must be the key Boss serves"
  let claims = json.decode(p256.b64url_decode(pieces[1])?.utf8()?)?.require(Claims)?
  assert claims.aud == f"http://127.0.0.1:{scene.port}"
  assert claims.sub == drive.ORIGIN
  assert claims.exp > time.now() / 1000
  let body = capture.body.base64_decode()?
  let opened = push.open(body, scene.private, p256.b64url_decode(scene.auth)?)?
  assert opened == b"", "the push body must carry no content"
  Ok(())
}

test a_subscription_needs_a_paired_device_and_valid_keys { |ctx|
  let scene = open_scene(ctx)?
  defer { close_scene(scene) }
  let good = subscription_body(scene, "/push")?
  assert drive.ask(scene.boss, "POST", "/push/subscription", body: good)?.status == 401
  assert drive.ask(scene.boss, "POST", "/push/subscription", cookie: scene.cookie, body: good, origin: "https://evil.example")?.status == 403
  assert drive.ask(scene.boss, "GET", "/push/key", host: "evil.example")?.status == 403
  assert drive.ask(scene.boss, "GET", "/sw.js")?.status == 200
  let key_reply = drive.ask(scene.boss, "GET", "/push/key")?
  assert key_reply.status == 200
  let key = json.decode(key_reply.text)?.require(KeyReply)?.key
  assert p256.valid_public(p256.b64url_decode(key)?)
  let vapid = scene.root / "state/vapid.key"
  let info = fs.stat(vapid)?
  assert info.mode % 0o10000 == 0o600, "the VAPID key file must be readable by its owner alone"
  assert vapid.read_text()?.trim().split("\n")[1] == key, "the served key must be the stored public key"
  assert json.decode(drive.ask(scene.boss, "GET", "/push/key")?.text)?.require(KeyReply)?.key == key, "the key is made once"

  for bad_endpoint in ["http://push.example.net/x", "ftp://127.0.0.1/x", "not a url", "https://", "http://127.0.0.1:0/x"] {
    let body = json.encode(SubBody(endpoint: bad_endpoint, expirationTime: null, keys: SubKeys(p256dh: scene.public, auth: scene.auth)))?
    assert drive.ask(scene.boss, "POST", "/push/subscription", cookie: scene.cookie, body:)?.status == 400, bad_endpoint
  }
  let off_curve = bytes.from_ints([if i == 0 { 4 } else { 0 } for i in range(65)])?
  let bad_keys = [
    SubKeys(p256dh: "%%%", auth: scene.auth),
    SubKeys(p256dh: p256.b64url(off_curve), auth: scene.auth),
    SubKeys(p256dh: scene.public, auth: p256.b64url(bytes.from_ints([1, 2, 3])?)),
  ]
  for keys in bad_keys {
    let body = json.encode(SubBody(endpoint: endpoint(scene, "/push"), expirationTime: null, keys:))?
    assert drive.ask(scene.boss, "POST", "/push/subscription", cookie: scene.cookie, body:)?.status == 400
  }
  assert subscribe(scene, "/push")?.status == 200
  assert subscribe(scene, "/push")?.status == 200
  let db = store.open(scene.root / "state")?
  let stored = store.subscriptions(db)?
  let _ = db.close()
  assert stored.len() == 1 and stored[0].endpoint == endpoint(scene, "/push")
  assert drive.ask(scene.boss, "GET", "/push/subscription", cookie: scene.cookie)?.status == 405
}

test a_new_boss_or_failure_entry_pushes_once_and_others_do_not { |ctx|
  let scene = open_scene(ctx)?
  defer { close_scene(scene) }
  assert subscribe(scene, "/push")?.status == 200
  (scene.root / "desk/hold").write("")
  let first = json.decode(drive.say(scene.boss, scene.cookie, 1, "Hello")?.text)?.require(drive.Kept)?
  drive.until_exists(scene.root / "desk/running")
  time.sleep(1200ms)
  assert captures(scene.desk)?.is_empty(), "an owner message must not push"
  let db = store.open(scene.root / "state")?
  store.record(db, "event-1", .Event, "Something happened.")
  let event_seq = store.latest(db)?[-1].seq
  store.reply(db, event_seq, .Quiet, "")
  store.record(db, "action-1", .Action, "Did something.")
  let _ = db.close()
  time.sleep(1200ms)
  assert captures(scene.desk)?.is_empty(), "quiet and action must not push"
  (scene.root / "desk/hold").remove()
  let _ = drive.until_answered(scene.boss, scene.cookie, first.seq)?
  let first_pushes = wait_captures(scene.desk, 1)?
  check_push(first_pushes[0], scene, "/push")
  time.sleep(800ms)
  assert captures(scene.desk)?.len() == 1, "one entry pushes once"
  (scene.root / "desk/fail").write("")
  let second = json.decode(drive.say(scene.boss, scene.cookie, 2, "Again?")?.text)?.require(drive.Kept)?
  let _ = drive.until_answered(scene.boss, scene.cookie, second.seq)?
  let both = wait_captures(scene.desk, 2)?
  assert both.len() == 2
  assert drive.log(scene.boss, scene.cookie)?[-1].kind == .Failure
  assert push.open(both[1].body.base64_decode()?, scene.private, p256.b64url_decode(scene.auth)?)? == b""
  time.sleep(800ms)
  assert captures(scene.desk)?.len() == 2
}

test a_restart_does_not_resend_and_unpair_stops_pushes { |ctx|
  let scene = open_scene(ctx)?
  defer { close_scene(scene) }
  assert subscribe(scene, "/push")?.status == 200
  let first = json.decode(drive.say(scene.boss, scene.cookie, 1, "One")?.text)?.require(drive.Kept)?
  let _ = drive.until_answered(scene.boss, scene.cookie, first.seq)?
  let got = wait_captures(scene.desk, 1)?
  assert got.len() == 1
  process.kill(scene.boss.process.pid, "KILL")
  let _ = wait scene.boss.process
  let again = drive.start(ctx.xsh_bin, scene.root)?
  defer { stop(again.process) }
  time.sleep(1500ms)
  assert captures(scene.desk)?.len() == 1, "a restart must not resend"
  run $ctx.xsh_bin main.xsh -- unpair (scene.root / "boss.toml") > /dev/null
  wait_subscriptions(scene.root, 0)
  let cookie = drive.join(ctx.xsh_bin, scene.root, again)?
  let second = json.decode(drive.say(again, cookie, 2, "Two")?.text)?.require(drive.Kept)?
  let _ = drive.until_answered(again, cookie, second.seq)?
  time.sleep(1500ms)
  assert captures(scene.desk)?.len() == 1, "an unpaired device gets no pushes"
}

test no_subscription_sends_nothing_and_old_entries_stay_quiet { |ctx|
  let scene = open_scene(ctx)?
  defer { close_scene(scene) }
  let first = json.decode(drive.say(scene.boss, scene.cookie, 1, "Before")?.text)?.require(drive.Kept)?
  let _ = drive.until_answered(scene.boss, scene.cookie, first.seq)?
  wait_notified(scene.root, first.seq + 1)
  assert captures(scene.desk)?.is_empty(), "no subscription means no network"
  assert subscribe(scene, "/push")?.status == 200
  time.sleep(1200ms)
  assert captures(scene.desk)?.is_empty(), "a new subscription must not replay old entries"
  let second = json.decode(drive.say(scene.boss, scene.cookie, 2, "After")?.text)?.require(drive.Kept)?
  let _ = drive.until_answered(scene.boss, scene.cookie, second.seq)?
  let got = wait_captures(scene.desk, 1)?
  assert got.len() == 1
}

test a_gone_subscription_is_dropped_and_a_failing_one_is_kept { |ctx|
  let scene = open_scene(ctx)?
  defer { close_scene(scene) }
  assert subscribe(scene, "/gone")?.status == 200
  let first = json.decode(drive.say(scene.boss, scene.cookie, 1, "Gone")?.text)?.require(drive.Kept)?
  let _ = drive.until_answered(scene.boss, scene.cookie, first.seq)?
  let gone = wait_captures(scene.desk, 1)?
  assert gone[0].path == "/gone"
  wait_subscriptions(scene.root, 0)
  assert subscribe(scene, "/fail")?.status == 200
  assert subscribe(scene, "/push")?.status == 200
  let second = json.decode(drive.say(scene.boss, scene.cookie, 2, "Kept")?.text)?.require(drive.Kept)?
  let _ = drive.until_answered(scene.boss, scene.cookie, second.seq)?
  let both = wait_captures(scene.desk, 3)?
  assert both.len() == 3
  let paths = [capture.path for capture in both]
  assert paths[0] == "/gone" and "/fail" in paths and "/push" in paths
  wait_subscriptions(scene.root, 2)
  let db = store.open(scene.root / "state")?
  let left = [sub.endpoint for sub in store.subscriptions(db)?]
  let _ = db.close()
  assert left.len() == 2 and endpoint(scene, "/gone") not in left
  drive.until_text(scene.root / "err", "answered 500")
}

test ask_and_notice_entries_push_too { |ctx|
  let scene = open_scene(ctx)?
  defer { close_scene(scene) }
  assert subscribe(scene, "/push")?.status == 200
  let db = store.open(scene.root / "state")?
  store.record(db, "ask-1", .Ask, "Approve pull request 1?")
  let first = wait_captures(scene.desk, 1)?
  assert first.len() == 1
  store.record(db, "notice-1", .Notice, "Boss keeps failing.")
  let both = wait_captures(scene.desk, 2)?
  assert both.len() == 2
  let _ = db.close()
  assert push.open(both[1].body.base64_decode()?, scene.private, p256.b64url_decode(scene.auth)?)? == b""
}
