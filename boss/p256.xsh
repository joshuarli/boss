##! NIST P-256 ECDH and ES256 signatures over the XSH crypto wrappers (Graviola).

use bytes
use crypto
use random

## A P-256 key pair, as a 32-byte scalar and an uncompressed 65-byte point.
export type KeyPair = {private: Bytes, public: Bytes}

type Part = {value: Bytes, next: Int}
type Rs = {r: Bytes, s: Bytes}

# The order of the P-256 group, big-endian.
const ORDER_HEX = "ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551"

pure hex_digit(c: Int) -> Int {
  if c >= 48 and c <= 57 { c - 48 } else if c >= 97 and c <= 102 { c - 87 } else if c >= 65 and c <= 70 { c - 55 } else { -1 }
}

pure hex_bytes(s: Str) -> Result[Bytes, Error] {
  return Err(error.failure("hex text has an odd length")) when s.byte_len() % 2 != 0
  return Err(error.failure("hex text has another character than 0-9 and a-f")) unless rx"^[0-9a-fA-F]*$".matches(s)
  var i = 0
  let out = collect {
    while i < s.byte_len() {
      yield hex_digit(s.byte_at(i) ?? 48) * 16 + hex_digit(s.byte_at(i + 1) ?? 48)
      i += 2
    }
  }
  bytes.from_ints(out)
}

let ORDER = hex_bytes(ORDER_HEX) ?? b""
let ZERO = bytes.zero(32) ?? b""
let UNIT = bytes.concat([bytes.zero(31)?, bytes.from_ints([1])?])

## Decode hex text into bytes.
export pure from_hex(s: Str) -> Result[Bytes, Error] {
  return Err(error.failure("hex text has an odd length")) when s.byte_len() % 2 != 0
  return Err(error.failure("hex text has another character than 0-9 and a-f")) unless rx"^[0-9a-fA-F]*$".matches(s)
  var i = 0
  let out = collect {
    while i < s.byte_len() {
      yield hex_digit(s.byte_at(i) ?? 48) * 16 + hex_digit(s.byte_at(i + 1) ?? 48)
      i += 2
    }
  }
  Ok(bytes.from_ints(out)?)
}

## Encode bytes as unpadded base64url text.
export pure b64url(data: Bytes) -> Str {
  data.base64().replace("+", with: "-").replace("/", with: "_").replace("=", with: "")
}

## Decode unpadded base64url text into bytes.
export pure b64url_decode(text: Str) -> Result[Bytes, Error] {
  if rx"[^A-Za-z0-9_-]".matches(text) { return Err(error.failure("base64url text has another character than A-Z, a-z, 0-9, - and _")) }
  var padded = text.replace("-", with: "+").replace("_", with: "/")
  while padded.byte_len() % 4 != 0 { padded += "=" }
  padded.base64_decode()
}

# Whether equal-length A is smaller than B, big-endian.
pure less(a: Bytes, b: Bytes) -> Bool {
  var i = 0
  while i < a.len() and i < b.len() {
    let x = a.byte_at(i) ?? 0
    let y = b.byte_at(i) ?? 0
    return true when x < y
    return false when x > y
    i += 1
  }
  a.len() < b.len()
}

# A - B on equal-length big-endian numbers.
pure minus(a: Bytes, b: Bytes) -> Bytes {
  var borrow = 0
  # Digits from least significant to most significant.
  let rev = collect {
    var i = a.len()
    while i > 0 {
      i -= 1
      var d = (a.byte_at(i) ?? 0) - (b.byte_at(i) ?? 0) - borrow
      if d < 0 {
        d += 256
        borrow = 1
      } else {
        borrow = 0
      }
      yield d
    }
  }
  let out = collect {
    var j = rev.len()
    while j > 0 {
      j -= 1
      yield rev[j]
    }
  }
  bytes.from_ints(out) ?? b""
}

# floor(A / 2) on a big-endian number.
pure halved(a: Bytes) -> Bytes {
  var carry = 0
  let out = collect {
    for i in range(a.len()) {
      let value = (a.byte_at(i) ?? 0) + carry * 256
      yield value / 2
      carry = value % 2
    }
  }
  bytes.from_ints(out) ?? b""
}

pure der_integer(value: Bytes) -> Bytes {
  var start = 0
  while start < value.len() - 1 and (value.byte_at(start) ?? 0) == 0 { start += 1 }
  let trimmed = value[start..]
  let prefix = if (trimmed.byte_at(0) ?? 0) >= 128 { bytes.from_ints([0]) ?? b"" } else { b"" }
  let body = bytes.concat([prefix, trimmed])
  bytes.concat([bytes.from_ints([2, body.len()]) ?? b"", body])
}

# The DER SEQUENCE of two 32-byte signature integers.
pure der_encode(r: Bytes, s: Bytes) -> Bytes {
  let content = bytes.concat([der_integer(r), der_integer(s)])
  bytes.concat([bytes.from_ints([48, content.len()]) ?? b"", content])
}

pure read_integer(der: Bytes, at: Int) -> Result[Part, Error] {
  guard at + 2 <= der.len() and (der.byte_at(at) ?? 0) == 2 else { return Err(error.failure("the ES256 signature is not a DER sequence")) }
  let length = der.byte_at(at + 1) ?? 0
  guard length > 0 and length < 128 and at + 2 + length <= der.len() else { return Err(error.failure("the ES256 signature has a malformed DER integer")) }
  let raw = der[at + 2..at + 2 + length]
  var start = 0
  while start < raw.len() - 1 and (raw.byte_at(start) ?? 0) == 0 { start += 1 }
  let body = raw[start..]
  return Err(error.failure("the ES256 signature integer is too large")) when body.len() > 32
  let pad = bytes.zero(32 - body.len()) ?? b""
  Ok(Part(value: bytes.concat([pad, body]), next: at + 2 + length))
}

pure der_decode(der: Bytes) -> Result[Rs, Error] {
  guard der.len() >= 8 and (der.byte_at(0) ?? 0) == 48 else { return Err(error.failure("the ES256 signature is not a DER sequence")) }
  let total = der.byte_at(1) ?? 0
  guard total >= 6 and total < 128 and der.len() == 2 + total else { return Err(error.failure("the ES256 signature has a malformed DER length")) }
  let r = read_integer(der, 2)?
  let s = read_integer(der, r.next)?
  return Err(error.failure("the ES256 signature has trailing bytes")) unless s.next == der.len()
  Ok(Rs(r: r.value, s: s.value))
}

## Whether BYTES is a P-256 private scalar.
export pure valid_private(private: Bytes) -> Bool { private.len() == 32 and private != ZERO and less(private, ORDER) }

## Whether BYTES is an uncompressed point on P-256.
export pure valid_public(public: Bytes) -> Bool {
  match crypto.p256_ecdh(UNIT, public) {
    Ok(_) => true
    Err(_) => false
  }
}

## The uncompressed public key of a P-256 private key.
export pure public_of(private: Bytes) -> Result[Bytes, Error] {
  return Err(error.failure("the private key is not a P-256 scalar")) unless valid_private(private)
  crypto.p256_public(private)
}

## The 32-byte ECDH shared secret, the x-coordinate of the shared point.
export pure shared(private: Bytes, peer: Bytes) -> Result[Bytes, Error] {
  return Err(error.failure("the private key is not a P-256 scalar")) unless valid_private(private)
  return Err(error.failure("the public key is not an uncompressed point on P-256")) unless valid_public(peer)
  crypto.p256_ecdh(private, peer)
}

## Sign MESSAGE with ES256. Returns the 64-byte r || s signature.
export pure sign(private: Bytes, message: Bytes) -> Result[Bytes, Error] {
  return Err(error.failure("the private key is not a P-256 scalar")) unless valid_private(private)
  let der = crypto.p256_ecdsa_sign(private, message)?
  let rs = der_decode(der)?
  Ok(bytes.concat([rs.r, rs.s]))
}

## Sign MESSAGE with ES256, normalized to a low s.
export pure sign_low(private: Bytes, message: Bytes) -> Result[Bytes, Error] {
  return Err(error.failure("the private key is not a P-256 scalar")) unless valid_private(private)
  let der = crypto.p256_ecdsa_sign(private, message)?
  let rs = der_decode(der)?
  let half = halved(ORDER)
  let low = if less(half, rs.s) { minus(ORDER, rs.s) } else { rs.s }
  Ok(bytes.concat([rs.r, low]))
}

## Whether SIGNATURE is a valid ES256 signature of MESSAGE by PUBLIC.
export pure verify(public: Bytes, message: Bytes, signature: Bytes) -> Result[Bool, Error] {
  return Err(error.failure("the public key is not an uncompressed point on P-256")) unless valid_public(public)
  return Err(error.failure("an ES256 signature is 64 bytes")) when signature.len() != 64
  crypto.p256_ecdsa_verify(public, message, der_encode(signature[..32], signature[32..]))
}

## Make a new P-256 key pair from the operating system's random source.
export proc generate() -> Result[KeyPair, Error] {
  var secret: Bytes = b""
  var ready = false
  while !ready {
    let candidate = random.secure_bytes(32)?
    if valid_private(candidate) {
      secret = candidate
      ready = true
    }
  }
  Ok(KeyPair(private: secret, public: public_of(secret)?))
}
