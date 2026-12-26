##! The chat page and its requests, for the owner's paired devices only.

use boss.config
use boss.push
use boss.store
use boss.turn
use boss.work
use bytes
use json
use net
use time

const HEAD_TIME = 5s
const BODY_TIME = 30s
const SEND_TIME = 30s
const HOLD = 25000
const LOOK = 250ms
const JOBS = 25
const BODY_LIMIT = 262144

## The longest message, in bytes.
export const MESSAGE_LIMIT = 65536

const COOKIE = "__Host-boss"
const REASONS: Map[Str] = {
  "200": "OK", "400": "Bad Request", "401": "Unauthorized", "403": "Forbidden", "404": "Not Found",
  "405": "Method Not Allowed", "408": "Request Timeout", "409": "Conflict", "413": "Content Too Large",
  "415": "Unsupported Media Type", "431": "Request Header Fields Too Large", "500": "Internal Server Error",
}
const FIXED = """Connection: close\r
Cache-Control: no-store\r
X-Content-Type-Options: nosniff\r
Referrer-Policy: no-referrer\r
Content-Security-Policy: default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'\r
"""

type Asset = {media: Str, body: Str}
type Site = {settings: config.Config, assets: Map[Asset]}
enum Method { Get, Post }
type Exchange = {method: Method, path: Str, query: Str, headers: Map[Str], body: Bytes}
type Answer = {code: Int, media: Str, body: Str, extra: Map[Str]}
type Pairing = {code: Str}
type Message = {id: Str, body: Str}
type Credentials = {p256dh: Str, auth: Str}
type Offer = {endpoint: Str, keys: Credentials}

error Reject = Status(code: Int, reason: Str) | Gone

pure reject(code: Int, why: Str) -> Error { Reject.Status(code:, reason: why) }

pure told(value: Any) -> Result[Answer, Error] {
  Ok(Answer(code: 200, media: "application/json", body: json.encode(value)?, extra: {}))
}

proc more(connection: TcpConnection, limit: Duration, started: Int) -> Result[Bytes, Error] {
  let waited = time.millis((time.monotonic()? - started) / 1000000)
  return Err(reject(408, "the request took too long")) when waited >= limit
  let chunk = connection.recv(65536, timeout: limit - waited) ?? { |problem|
    return Err(if problem is Timeout { reject(408, "the request took too long") } else { problem })
  }
  return Err(Reject.Gone()) when chunk.is_empty()
  Ok(chunk)
}

proc receive(connection: TcpConnection) -> Result[Exchange, Error] {
  let started = time.monotonic()?
  var buffer = more(connection, HEAD_TIME, started)?
  var parsed = net.parse_request_head(buffer)
  while parsed is Ok(null) {
    buffer = bytes.concat([buffer, more(connection, HEAD_TIME, started)?])
    parsed = net.parse_request_head(buffer)
  }
  let head = parsed ?? { |problem| return Err(reject(if problem is .HeadTooLarge { 431 } else { 400 }, problem.message)) }
  return Err(reject(400, "no request arrived")) when head == null
  return Err(reject(405, "use GET or POST")) unless head.method in ["GET", "POST"]
  let method: Method = if head.method == "GET" { .Get } else { .Post }
  var headers: Map[Str] = {}
  for header in head.headers {
    let name = header.name.lower()
    return Err(reject(400, f"repeated header {name}")) when name in headers and name in ["host", "origin", "content-length", "cookie"]
    headers[name] = header.value
  }
  return Err(reject(400, "send Content-Length")) when "transfer-encoding" in headers
  let declared = headers.get("content-length") ?? "0"
  return Err(reject(400, "invalid Content-Length")) unless rx"^[0-9]{1,9}$".matches(declared)
  let length = declared as Int
  return Err(reject(413, "the request is too large")) when length > BODY_LIMIT
  var body = buffer.slice(head.consumed, buffer.len() - head.consumed)
  while body.len() < length { body = bytes.concat([body, more(connection, BODY_TIME, started)?]) }
  let parts = head.target.split("?", maxsplit: 1)
  Ok(Exchange(
    method:,
    path: parts[0],
    query: if parts.len() > 1 { parts[1] } else { "" },
    headers:,
    body: body.slice(0, length),
  ))
}

proc send(connection: TcpConnection, answer: Answer) {
  var head = f"HTTP/1.1 {answer.code} {REASONS.get(f"{answer.code}") ?? "Error"}\r\n{FIXED}"
  head += f"Content-Type: {answer.media}\r\nContent-Length: {answer.body.byte_len()}\r\n"
  for {key, value} in answer.extra { head += f"{key}: {value}\r\n" }
  connection.send(bytes.from_text(f"{head}\r\n{answer.body}"), timeout: SEND_TIME)
}

pure token(headers: Map[Str]) -> Str {
  for part in (headers.get("cookie") ?? "").split(";") {
    let word = part.trim()
    return word[COOKIE.byte_len() + 1..] when word.starts_with(f"{COOKIE}=")
  }
  ""
}

proc pair(db: SqliteDb, exchange: Exchange) -> Result[Answer, Error] {
  let sent = try { json.decode(exchange.body as Str)?.require(Pairing)? } ?? { |_| return Err(reject(400, "expected a code")) }
  let made = store.pair(db, sent.code.trim().lower())?
  return Err(reject(403, "that code does not work; make a new one with: boss pair")) when made == null
  let answer = told({paired: true})?
  let cookie = f"{COOKIE}={made}; Path=/; Secure; HttpOnly; SameSite=Strict; Max-Age=34560000"
  Ok({...answer, extra: {"Set-Cookie": cookie}})
}

proc post(site: Site, db: SqliteDb, exchange: Exchange) -> Result[Answer, Error] {
  let sent = try { json.decode(exchange.body as Str)?.require(Message)? } ?? { |_| return Err(reject(400, "expected id and body")) }
  return Err(reject(400, "the id must be a lowercase UUID")) unless rx"^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$".matches(sent.id)
  return Err(reject(400, "the message is empty")) when sent.body.trim() == ""
  return Err(reject(413, "the message is too long")) when sent.body.byte_len() > MESSAGE_LIMIT
  match store.post(db, sent.id, sent.body)? {
    store.Kept(seq) => {
      if let Err(problem) = work.poke(site.settings.state) {
        eprint --flush f"boss: the work loop could not be woken: {problem.message}"
      }
      told({seq: seq})
    }
    store.Differs => Err(reject(409, "that id belongs to another message"))
  }
}

# Without a position, the newest entries. With after, whatever follows it, waiting a while for the first. With before,
# the page just before it.
proc entries(db: SqliteDb, query: Str) -> Result[Answer, Error] {
  return told({entries: store.latest(db)?}) when query == ""
  let earlier = rx"^before=([0-9]{1,15})$".captures(query)
  return told({entries: store.before(db, earlier[1] as Int)?}) when !earlier.is_empty()
  let asked = rx"^after=([0-9]{1,15})$".captures(query)
  return Err(reject(400, "expected after=NUMBER or before=NUMBER")) when asked.is_empty()
  let seq = asked[1] as Int
  let started = time.monotonic()?
  var found = store.after(db, seq)?
  while found.is_empty() and (time.monotonic()? - started) / 1000000 < HOLD {
    time.sleep(LOOK)
    found = store.after(db, seq)?
  }
  told({entries: found})
}

proc subscribe(db: SqliteDb, exchange: Exchange, device: Str) -> Result[Answer, Error] {
  let sent = try { json.decode(exchange.body as Str)?.require(Offer)? } ?? {
    |_| return Err(reject(400, "expected endpoint and keys"))
  }
  return Err(reject(400, "the push endpoint must be https://, or http://127.0.0.1 for tests")) when push.endpoint_origin(sent.endpoint) == null
  let keys = try { push.check_keys(sent.keys.p256dh, sent.keys.auth)? } ?? {
    |_| return Err(reject(400, "p256dh must be a P-256 point and auth 16 bytes, both base64url"))
  }
  store.subscribe(db, device, sent.endpoint, keys.p256dh, keys.auth)
  told({subscribed: true})
}

proc route(site: Site, exchange: Exchange) -> Result[Answer, Error] {
  let headers = exchange.headers
  return Err(reject(403, "wrong host")) when (headers.get("host") ?? "") != site.settings.host
  if exchange.method == .Get and exchange.path in site.assets {
    let asset = site.assets.get(exchange.path)?
    return Ok(Answer(...asset, code: 200, extra: {}))
  }
  if exchange.method == .Get and exchange.path == "/push/key" {
    return told({key: push.public_key(site.settings.state)?})
  }
  return Err(reject(404, "nothing here")) unless exchange.path in ["/pair", "/entries", "/push/subscription"]
  if exchange.method == .Post {
    return Err(reject(403, "wrong origin")) when (headers.get("origin") ?? "") != site.settings.origin
    return Err(reject(415, "send JSON")) when (headers.get("content-type") ?? "").split(";")[0].trim() != "application/json"
  }
  let db = store.open(site.settings.state)?
  defer { let _ = db.close() }
  if exchange.path == "/pair" {
    return Err(reject(405, "use POST")) unless exchange.method == .Post
    return pair(db, exchange)
  }
  return Err(reject(401, "this device is not paired")) unless store.paired(db, token(headers))
  if exchange.path == "/push/subscription" {
    return Err(reject(405, "use POST")) unless exchange.method == .Post
    return subscribe(db, exchange, token(headers))
  }
  match exchange.method {
    Get => entries(db, exchange.query)
    Post => post(site, db, exchange)
  }
}

proc converse(site: Site, connection: TcpConnection) -> Result[Unit, Error] {
  let answer = try { route(site, receive(connection)?)? }
  match answer {
    Ok(good) => send(connection, good)
    Err(Reject.Status {code: code, reason: why}) => {
      send(connection, Answer(code:, media: "application/json", body: json.encode({error: why})?, extra: {}))
    }
    Err(Reject.Gone) => Ok(())
    Err(problem) => {
      let _ = try { send(connection, Answer(code: 500, media: "application/json", body: "{\"error\":\"Boss failed; see its log\"}", extra: {}))? }
      Err(problem)
    }
  }
}

proc attend(site: Site, listener: TcpListener) {
  loop {
    let ended = try {
      let connection = listener.accept()?
      defer { let _ = connection.close() }
      converse(site, connection)?
    }
    if let Err(problem) = ended {
      eprint --flush f"boss: {problem.message}"
      time.sleep(50ms)
    }
  }
}

## Serve the page from PAGES and answer messages until the process is stopped.
export proc serve(settings: config.Config, pages: Path) -> Result[Unit, Error] {
  let assets: Map[Asset] = {
    "/": Asset(media: "text/html; charset=utf-8", body: (pages / "index.html").read_text()?),
    "/style.css": Asset(media: "text/css; charset=utf-8", body: (pages / "style.css").read_text()?),
    "/chat.js": Asset(media: "text/javascript; charset=utf-8", body: (pages / "chat.js").read_text()?),
    "/sw.js": Asset(media: "text/javascript; charset=utf-8", body: (pages / "sw.js").read_text()?),
  }
  push.prepare(settings.state)
  let site = Site(settings:, assets:)
  let listener = net.listen(settings.address, settings.port)?
  print --flush f"boss: listening on {listener.host}:{listener.port}"
  let _ = [worker for worker in range(JOBS)] |> par-map(jobs: JOBS) { |worker|
    match worker {
      0 => turn.work(settings)
      1 => work.carry(settings)
      2 => push.carry(settings)
      else => attend(site, listener)
    }
    worker
  }
  Ok(())
}
