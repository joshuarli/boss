##! Web Push: VAPID, RFC 8291 encryption and the watcher that tells the owner's phone when Boss needs them.
##!
##! The push body is one aes128gcm record of an empty plaintext, so it carries no content. The service worker shows a
##! fixed notification, and the page holds everything else.

use boss.config
use boss.gcm
use boss.p256
use boss.store
use bytes
use json
use net
use random
use time

const LOOK = 250ms
const AGAIN = 5s
const REQUEST_TIME = 15s
const TTL_SECONDS = 86400
const PUSH_LIFE = 43200
const RECORD_SIZE = 4096
const KEY_FILE = "vapid.key"

## A VAPID signing key pair, as 32-byte and 65-byte uncompressed forms.
export type Keys = {private: Bytes, public: Bytes}

type Claims = {aud: Str, exp: Int, sub: Str}

## The subscription keys that Boss stores, in canonical base64url.
export type SubKeys = {p256dh: Str, auth: Str}

pure key_path(state: Path) -> Path { state / KEY_FILE }

## Read the VAPID key pair, making one on first use and keeping it readable by its owner alone.
export proc keys(state: Path) -> Result[Keys, Error] {
  let path = key_path(state)
  if !path.exists() {
    let made = p256.generate()?
    path.write(f"{p256.b64url(made.private)}\n{p256.b64url(made.public)}\n", mode: 0o600)
    return Ok(made)
  }
  let lines = path.read_text()?.trim().split("\n")
  let private = p256.b64url_decode(lines[0].trim())?
  if !p256.valid_private(private) { return Err(error.failure(f"{path} does not hold a P-256 private key")) }
  var public: Bytes = b""
  if lines.len() > 1 {
    let stored = try { p256.b64url_decode(lines[1].trim())? } ?? { |_| b"" }
    if p256.valid_public(stored) { public = stored }
  }
  if public.is_empty() { public = p256.public_of(private)? }
  Ok(Keys(private:, public:))
}

## Make sure the VAPID key pair exists.
export proc prepare(state: Path) -> Result[Unit, Error] {
  let _ = keys(state)?
}

## The base64url text of the VAPID public key that the page gives PushManager.
export proc public_key(state: Path) -> Result[Str, Error] {
  let held = keys(state)?
  Ok(p256.b64url(held.public))
}

## The origin of a push endpoint, or null when Boss will not send to it. Only HTTPS, plus loopback HTTP for tests.
export pure endpoint_origin(endpoint: Str) -> Str? {
  return null when endpoint.byte_len() < 10 or endpoint.byte_len() > 2048
  var i = 0
  while i < endpoint.byte_len() {
    let c = endpoint.byte_at(i) ?? 0
    return null when c <= 32 or c >= 127
    i += 1
  }
  let parts = endpoint.split("://", maxsplit: 1)
  return null when parts.len() != 2
  let scheme = parts[0].lower()
  return null when scheme != "https" and scheme != "http"
  let rest = parts[1]
  let authority = rest.split("/", maxsplit: 1)[0]
  return null when authority.is_empty()
  let colon = authority.split(":", maxsplit: 1)
  let host = colon[0].lower()
  return null unless rx"^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$".matches(host)
  var port = ""
  if colon.len() > 1 {
    port = colon[1]
    return null unless rx"^[0-9]{1,5}$".matches(port)
    let number = port as Int
    return null when number < 1 or number > 65535
  }
  return null when scheme == "http" and host != "127.0.0.1"
  if port == "" { f"{scheme}://{host}" } else { f"{scheme}://{host}:{port}" }
}

## A VAPID JWT per RFC 8292, signed with ES256.
export pure vapid_token(private: Bytes, aud: Str, exp: Int, sub: Str) -> Result[Str, Error] {
  let header = p256.b64url(bytes.from_text("{\"alg\":\"ES256\",\"typ\":\"JWT\"}"))
  let body = p256.b64url(bytes.from_text(json.encode(Claims(aud:, exp:, sub:))?))
  let signed = f"{header}.{body}"
  let signature = p256.sign_low(private, bytes.from_text(signed))?
  Ok(f"{signed}.{p256.b64url(signature)}")
}

## The Authorization header value that carries a VAPID JWT and its public key.
export pure vapid_authorization(private: Bytes, public: Bytes, aud: Str, exp: Int, sub: Str) -> Result[Str, Error] {
  Ok(f"vapid t={vapid_token(private, aud, exp, sub)?}, k={p256.b64url(public)}")
}

## Check a subscription's p256dh and auth values and return them in canonical base64url.
export pure check_keys(p256dh: Str, auth: Str) -> Result[SubKeys, Error] {
  let public = p256.b64url_decode(p256dh)?
  if !p256.valid_public(public) { return Err(error.failure("p256dh is not an uncompressed point on P-256")) }
  let secret = p256.b64url_decode(auth)?
  return Err(error.failure("auth is not 16 bytes")) when secret.len() != 16
  Ok(SubKeys(p256dh: p256.b64url(public), auth: p256.b64url(secret)))
}

## Encrypt a push body for a subscription with a fixed salt and sender key, for tests and vectors.
export pure seal(ua_public: Bytes, auth: Bytes, plaintext: Bytes, salt: Bytes, sender_private: Bytes) -> Result[Bytes, Error] {
  guard p256.valid_public(ua_public) else { return Err(error.failure("the subscription p256dh is not a point on P-256")) }
  return Err(error.failure("the subscription auth secret is 16 bytes")) when auth.len() != 16
  return Err(error.failure("the push salt is 16 bytes")) when salt.len() != 16
  let sender_public = p256.public_of(sender_private)?
  let secret = p256.shared(sender_private, ua_public)?
  let prk_key = gcm.hkdf_extract(auth, secret)?
  let key_info = bytes.concat([bytes.from_text("WebPush: info"), bytes.from_ints([0])?, ua_public, sender_public])
  let ikm = gcm.hkdf_expand(prk_key, key_info, 32)?
  gcm.seal_body(ikm, salt, plaintext, RECORD_SIZE, sender_public)
}

## Make the body Boss sends: a fresh salt and sender key around an empty plaintext.
export proc encrypt(ua_public: Bytes, auth: Bytes) -> Result[Bytes, Error] {
  let salt = random.secure_bytes(16)?
  var sender: Bytes = b""
  var ready = false
  while !ready {
    let candidate = random.secure_bytes(32)?
    if p256.valid_private(candidate) {
      sender = candidate
      ready = true
    }
  }
  seal(ua_public, auth, b"", salt, sender)
}

## Decrypt a push body with the user agent's private key and auth secret.
export pure open(body: Bytes, ua_private: Bytes, auth: Bytes) -> Result[Bytes, Error] {
  guard auth.len() == 16 else { return Err(error.failure("the subscription auth secret is 16 bytes")) }
  return Err(error.failure("an aes128gcm body is too short")) when body.len() < 37
  let idlen = body.byte_at(20) ?? 0
  return Err(error.failure("an aes128gcm body is too short")) when body.len() < 21 + idlen + 16
  let sender_public = body[21..21 + idlen]
  guard p256.valid_public(sender_public) else { return Err(error.failure("the push sender key is not a point on P-256")) }
  let ua_public = p256.public_of(ua_private)?
  let secret = p256.shared(ua_private, sender_public)?
  let prk_key = gcm.hkdf_extract(auth, secret)?
  let key_info = bytes.concat([bytes.from_text("WebPush: info"), bytes.from_ints([0])?, ua_public, sender_public])
  let ikm = gcm.hkdf_expand(prk_key, key_info, 32)?
  let opened = gcm.open_body(body, ikm)?
  Ok(opened.plaintext)
}

proc post(sub: store.Subscription, header: Str) -> Result[Int, Error] {
  let ua_public = p256.b64url_decode(sub.p256dh)?
  let auth = p256.b64url_decode(sub.auth)?
  let body = encrypt(ua_public, auth)?
  let answer = net.request({
    method: "POST",
    url: sub.endpoint,
    headers: [
      {name: "Authorization", value: header},
      {name: "TTL", value: f"{TTL_SECONDS}"},
      {name: "Content-Encoding", value: "aes128gcm"},
      {name: "Content-Type", value: "application/octet-stream"},
    ],
    body: body,
    timeout: REQUEST_TIME,
  })?
  Ok(answer.status)
}

## Push once when an entry that needs the owner is newer than the saved watermark, then remember it. Never throws.
export proc notify(settings: config.Config, db: SqliteDb) -> Result[Bool, Error] {
  let alerting = store.alerting(db)?
  let mark = store.notified(db)?
  return Ok(false) when alerting <= mark
  store.mark_notified(db, alerting)
  let subs = store.subscriptions(db)?
  return Ok(false) when subs.is_empty()
  let held = keys(settings.state)?
  let exp = time.now() / 1000 + PUSH_LIFE
  var headers: Map[Str] = {}
  for sub in subs {
    let found = endpoint_origin(sub.endpoint)
    if found == null {
      eprint --flush "boss: dropped a push subscription with an unusable endpoint"
      store.forget_subscription(db, sub.endpoint)
      continue
    }
    let origin = found
    let existing = headers.get(origin) ?? ""
    var header = existing
    if header == "" {
      match try { vapid_authorization(held.private, held.public, origin, exp, settings.origin)? } {
        Ok(text) => {
          header = text
          headers[origin] = text
        }
        Err(problem) => {
          eprint --flush f"boss: a push to {origin} failed: {problem.message}"
          continue
        }
      }
    }
    match try { post(sub, header)? } {
      Ok(status) => {
        if status == 404 or status == 410 {
          store.forget_subscription(db, sub.endpoint)
        } else if status < 200 or status >= 300 {
          eprint --flush f"boss: a push to {origin} answered {status}"
        }
      }
      Err(problem) => eprint --flush f"boss: a push to {origin} failed: {problem.message}"
    }
  }
  Ok(true)
}

proc attend(settings: config.Config) {
  let db = store.open(settings.state)?
  defer { let _ = db.close() }
  loop {
    match try { notify(settings, db)? } {
      Ok(_) => time.sleep(LOOK)
      Err(problem) => {
        eprint --flush f"boss: the push loop failed: {problem.message}"
        time.sleep(AGAIN)
      }
    }
  }
}

## Watch the chat log for entries that need the owner and push to every subscription until the process stops.
export proc carry(settings: config.Config) -> Result[Unit, Error] {
  loop {
    if let Err(problem) = try { attend(settings)? } { eprint --flush f"boss: the push loop failed: {problem.message}" }
    time.sleep(AGAIN)
  }
}
