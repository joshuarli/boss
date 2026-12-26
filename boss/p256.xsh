##! NIST P-256 arithmetic, ECDH and ES256 signatures with RFC 6979 nonces, in pure XSH.

use bytes
use crypto
use hash
use random

const BASE = 1073741824
const LIMBS = 9
const TOP = 255

type Num = List[Int]
type Point = {x: Num, y: Num, z: Num}
type Sig = {r: Num, s: Num}

## A P-256 key pair, as a 32-byte scalar and an uncompressed 65-byte point.
export type KeyPair = {private: Bytes, public: Bytes}

const ONE: Num = [1, 0, 0, 0, 0, 0, 0, 0, 0]
const TWO: Num = [2, 0, 0, 0, 0, 0, 0, 0, 0]
const ZERO: Num = [0, 0, 0, 0, 0, 0, 0, 0, 0]

pure pow2(n: Int) -> Int { 1.word_shl(n) }

pure hex_digit(c: Int) -> Int {
  if c >= 48 and c <= 57 { c - 48 } else if c >= 97 and c <= 102 { c - 87 } else if c >= 65 and c <= 70 { c - 55 } else { -1 }
}

pure parse_hex(s: Str) -> Num {
  var out: Num = [0 for i in range(LIMBS)]
  var i = 0
  while i < s.byte_len() {
    let hi = hex_digit(s.byte_at(i) ?? 48)
    let lo = hex_digit(s.byte_at(i + 1) ?? 48)
    var carry = out[0] * 256 + hi * 16 + lo
    out[0] = carry % BASE
    carry = carry / BASE
    var j = 1
    while j < LIMBS {
      let w = out[j] * 256 + carry
      out[j] = w % BASE
      carry = w / BASE
      j += 1
    }
    i += 2
  }
  out
}

pure from_bytes(b: Bytes) -> Num {
  var out: Num = [0 for i in range(LIMBS)]
  var j = 0
  while j < b.len() {
    var carry = b.byte_at(j) ?? 0
    for i in range(LIMBS) {
      let v = out[i] * 256 + carry
      out[i] = v % BASE
      carry = v / BASE
    }
    j += 1
  }
  out
}

pure to_bytes(n: Num) -> Bytes {
  var work = n
  let list = collect {
    for _ in range(32) {
      var carry = 0
      var i = LIMBS - 1
      var out = [0 for x in range(LIMBS)]
      while i >= 0 {
        let v = carry * BASE + work[i]
        out[i] = v / 256
        carry = v % 256
        i -= 1
      }
      yield carry
      work = out
    }
  }
  var i = 31
  let result = collect {
    while i >= 0 {
      yield list[i]
      i -= 1
    }
  }
  bytes.from_ints(result)?
}

pure cmp(a: Num, b: Num) -> Int {
  var i = LIMBS - 1
  while i >= 0 {
    guard a[i] >= b[i] else { return -1 }
    return 1 when a[i] > b[i]
    i -= 1
  }
  0
}

pure is_zero(a: Num) -> Bool {
  var i = 0
  while i < LIMBS {
    guard a[i] == 0 else { return false }
    i += 1
  }
  true
}

pure sub_raw(a: Num, b: Num) -> Num {
  var out: Num = [0 for i in range(LIMBS)]
  var borrow = 0
  for i in range(LIMBS) {
    let v = a[i] - b[i] - borrow
    if v < 0 { out[i] = v + BASE; borrow = 1 } else { out[i] = v; borrow = 0 }
  }
  out
}

pure add_mod(a: Num, b: Num, m: Num) -> Num {
  var out: Num = [0 for i in range(LIMBS)]
  var carry = 0
  for i in range(LIMBS) {
    let v = a[i] + b[i] + carry
    if v >= BASE { out[i] = v - BASE; carry = 1 } else { out[i] = v; carry = 0 }
  }
  if cmp(out, m) >= 0 { sub_raw(out, m) } else { out }
}

pure sub_mod(a: Num, b: Num, m: Num) -> Num {
  var out: Num = [0 for i in range(LIMBS)]
  var borrow = 0
  for i in range(LIMBS) {
    let v = a[i] - b[i] - borrow
    if v < 0 { out[i] = v + BASE; borrow = 1 } else { out[i] = v; borrow = 0 }
  }
  if borrow == 1 {
    var carry = 0
    for i in range(LIMBS) {
      let v = out[i] + m[i] + carry
      if v >= BASE { out[i] = v - BASE; carry = 1 } else { out[i] = v; carry = 0 }
    }
  }
  out
}

pure mont_mul(a: Num, b: Num, m: Num, inv: Int) -> Num {
  var t: List[Int] = [0 for i in range(20)]
  for i in range(LIMBS) {
    var carry = 0
    let ai = a[i]
    for j in range(LIMBS) {
      let v = t[i + j] + ai * b[j] + carry
      t[i + j] = v % BASE
      carry = v / BASE
    }
    var k = i + LIMBS
    while carry > 0 {
      let v = t[k] + carry
      t[k] = v % BASE
      carry = v / BASE
      k += 1
    }
  }
  for i in range(LIMBS) {
    let u = t[i] * inv % BASE
    var carry = 0
    for j in range(LIMBS) {
      let v = t[i + j] + u * m[j] + carry
      t[i + j] = v % BASE
      carry = v / BASE
    }
    var k = i + LIMBS
    while carry > 0 {
      let v = t[k] + carry
      t[k] = v % BASE
      carry = v / BASE
      k += 1
    }
  }
  var out: Num = [t[LIMBS + i] for i in range(LIMBS)]
  if cmp(out, m) >= 0 { out = sub_raw(out, m) }
  out
}

pure mod_inv_word(m0: Int) -> Int {
  var x = 1
  for _ in range(5) {
    let y = m0 * x % BASE
    let z = if y <= 2 { 2 - y } else { BASE + 2 - y }
    x = x * z % BASE
  }
  (BASE - x) % BASE
}

pure pow2_mod(k: Int, m: Num) -> Num {
  var x: Num = [1, 0, 0, 0, 0, 0, 0, 0, 0]
  for _ in range(k) { x = add_mod(x, x, m) }
  x
}

pure bit(n: Num, i: Int) -> Int {
  n[i / 30] / pow2(i % 30) % 2
}

pure mont_pow(base: Num, exp: Num, m: Num, inv: Int, one: Num) -> Num {
  var res = one
  var i = TOP
  while i >= 0 {
    res = mont_mul(res, res, m, inv)
    if bit(exp, i) == 1 { res = mont_mul(res, base, m, inv) }
    i -= 1
  }
  res
}

pure from_hex_list(s: Str) -> Num { parse_hex(s) }

let P = from_hex_list("ffffffff00000001000000000000000000000000ffffffffffffffffffffffff")
let N = from_hex_list("ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551")
let GX = from_hex_list("6b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296")
let GY = from_hex_list("4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5")
let B = from_hex_list("5ac635d8aa3a93e7b3ebbd55769886bc651d06b0cc53b0f63bce3c3e27d2604b")
let P_INV = mod_inv_word(P[0])
let N_INV = mod_inv_word(N[0])
let P_R2 = pow2_mod(540, P)
let N_R2 = pow2_mod(540, N)
let P_ONE = pow2_mod(270, P)
let N_ONE = pow2_mod(270, N)
let P_MINUS_2 = sub_mod(P, TWO, P)
let N_MINUS_2 = sub_mod(N, TWO, N)

let B_M = mont_mul(B, P_R2, P, P_INV)
let G = Point(x: mont_mul(GX, P_R2, P, P_INV), y: mont_mul(GY, P_R2, P, P_INV), z: P_ONE)

pure fadd(a: Num, b: Num) -> Num { add_mod(a, b, P) }
pure fsub(a: Num, b: Num) -> Num { sub_mod(a, b, P) }
pure fmul(a: Num, b: Num) -> Num { mont_mul(a, b, P, P_INV) }
pure fmul2(a: Num) -> Num { fadd(a, a) }
pure fmul3(a: Num) -> Num { fmul2(a) |> fadd(a, _) }
pure fmul4(a: Num) -> Num { fmul2(a) |> fmul2(_) }
pure fmul8(a: Num) -> Num { fmul4(a) |> fmul2(_) }
pure to_mont_p(x: Num) -> Num { mont_mul(x, P_R2, P, P_INV) }
pure from_mont_p(x: Num) -> Num { mont_mul(x, ONE, P, P_INV) }
pure to_mont_n(x: Num) -> Num { mont_mul(x, N_R2, N, N_INV) }
pure from_mont_n(x: Num) -> Num { mont_mul(x, ONE, N, N_INV) }
pure nmul(a: Num, b: Num) -> Num { mont_mul(a, b, N, N_INV) }
pure nadd(a: Num, b: Num) -> Num { add_mod(a, b, N) }
pure nsub(a: Num, b: Num) -> Num { sub_mod(a, b, N) }
pure ninv(a: Num) -> Num { to_mont_n(a) |> mont_pow(_, N_MINUS_2, N, N_INV, N_ONE) }
pure finv(a: Num) -> Num { mont_pow(a, P_MINUS_2, P, P_INV, P_ONE) }

pure reduce_n(x: Num) -> Num {
  if cmp(x, N) >= 0 { nsub(x, N) } else { x }
}

pure infinity() -> Point { Point(x: ONE, y: ONE, z: ZERO) }
pure is_inf(p: Point) -> Bool { is_zero(p.z) }

pure point_double(p: Point) -> Point {
  return p when is_inf(p)
  let delta = fmul(p.z, p.z)
  let gamma = fmul(p.y, p.y)
  let beta = fmul(p.x, gamma)
  let alpha = fmul(fsub(p.x, delta), fadd(p.x, delta)) |> fmul3(_)
  let x3 = fsub(fmul(alpha, alpha), fmul8(beta))
  let z3 = fsub(fmul(fadd(p.y, p.z), fadd(p.y, p.z)), gamma) |> fsub(_, delta)
  let y3 = fsub(fmul(alpha, fsub(fmul4(beta), x3)), fmul8(fmul(gamma, gamma)))
  Point(x: x3, y: y3, z: z3)
}

pure point_add(p: Point, q: Point) -> Point {
  return q when is_inf(p)
  return p when is_inf(q)
  let z1z1 = fmul(p.z, p.z)
  let z2z2 = fmul(q.z, q.z)
  let u1 = fmul(p.x, z2z2)
  let u2 = fmul(q.x, z1z1)
  let s1 = fmul(p.y, fmul(q.z, z2z2))
  let s2 = fmul(q.y, fmul(p.z, z1z1))
  let h = fsub(u2, u1)
  let r = fsub(s2, s1)
  if is_zero(h) {
    return point_double(p) when is_zero(r)
    return infinity()
  }
  let hh = fmul(h, h)
  let hhh = fmul(h, hh)
  let v = fmul(u1, hh)
  let x3 = fsub(fsub(fmul(r, r), hhh), fmul2(v))
  let y3 = fsub(fmul(r, fsub(v, x3)), fmul(s1, hhh))
  let z3 = fmul(p.z, q.z) |> fmul(h, _)
  Point(x: x3, y: y3, z: z3)
}

pure point_mul(k: Num, p: Point) -> Point {
  var acc = infinity()
  var i = TOP
  while i >= 0 {
    acc = point_double(acc)
    if bit(k, i) == 1 { acc = point_add(acc, p) }
    i -= 1
  }
  acc
}

pure point_affine(p: Point) -> Point {
  let zinv = finv(p.z)
  let z2 = fmul(zinv, zinv)
  let z3 = fmul(z2, zinv)
  Point(x: fmul(p.x, z2), y: fmul(p.y, z3), z: P_ONE)
}

pure point_decode(b: Bytes) -> Point? {
  guard b.len() == 65 else { return null }
  return null when (b.byte_at(0) ?? 0) != 4
  let x = from_bytes(b[1..33])
  let y = from_bytes(b[33..])
  return null when cmp(x, P) >= 0 or cmp(y, P) >= 0
  let xm = to_mont_p(x)
  let ym = to_mont_p(y)
  let lhs = fmul(ym, ym)
  let rhs = fsub(fmul(xm, fmul(xm, xm)), fmul3(xm)) |> fadd(_, B_M)
  return null when cmp(lhs, rhs) != 0
  Point(x: xm, y: ym, z: P_ONE)
}

pure point_encode(p: Point) -> Bytes {
  let a = point_affine(p)
  bytes.concat([bytes.from_ints([4])?, to_bytes(from_mont_p(a.x)), to_bytes(from_mont_p(a.y))])
}

pure scalar_of(b: Bytes) -> Num? {
  guard b.len() == 32 else { return null }
  let n = from_bytes(b)
  return null when is_zero(n) or cmp(n, N) >= 0
  n
}

pure ensure_scalar(b: Bytes) -> Result[Num, Error] {
  let n = scalar_of(b)
  if n == null { Err(error.failure("a P-256 private key is 32 bytes between 1 and the group order")) } else { Ok(n?) }
}

pure sha256_bytes(data: Bytes) -> Bytes {
  hash.sha256(data).base64().base64_decode()?
}

pure hmac(key: Bytes, data: Bytes) -> Bytes {
  crypto.hmac_sha256(key, data)?.base64().base64_decode()?
}

pure sign_core(d: Num, message: Bytes) -> Sig {
  let h1 = sha256_bytes(message)
  let z = from_bytes(h1) |> reduce_n(_)
  let x_octets = to_bytes(d)
  let h_octets = to_bytes(z)
  var v: Bytes = bytes.from_ints([1 for i in range(32)])?
  var k_hmac: Bytes = bytes.from_ints([0 for i in range(32)])?
  k_hmac = hmac(k_hmac, bytes.concat([v, bytes.from_ints([0])?, x_octets, h_octets]))
  v = hmac(k_hmac, v)
  k_hmac = hmac(k_hmac, bytes.concat([v, bytes.from_ints([1])?, x_octets, h_octets]))
  v = hmac(k_hmac, v)
  var found = false
  var r: Num = ONE
  var s: Num = ONE
  while !found {
    v = hmac(k_hmac, v)
    let k = from_bytes(v)
    if !is_zero(k) and cmp(k, N) < 0 {
      let rp = point_affine(point_mul(k, G))
      let rr = from_mont_p(rp.x) |> reduce_n(_)
      if !is_zero(rr) {
        let num = nadd(to_mont_n(z), nmul(to_mont_n(rr), to_mont_n(d)))
        let ss = nmul(ninv(k), num) |> from_mont_n(_)
        if !is_zero(ss) {
          r = rr
          s = ss
          found = true
        }
      }
    }
    if !found {
      k_hmac = hmac(k_hmac, bytes.concat([v, bytes.from_ints([0])?]))
      v = hmac(k_hmac, v)
    }
  }
  Sig(r:, s:)
}

pure verify_core(pub: Point, message: Bytes, r: Num, s: Num) -> Bool {
  return false when is_zero(r) or is_zero(s) or cmp(r, N) >= 0 or cmp(s, N) >= 0
  let z = from_bytes(sha256_bytes(message)) |> reduce_n(_)
  let w = ninv(s)
  let u1 = nmul(w, to_mont_n(z)) |> from_mont_n(_)
  let u2 = nmul(w, to_mont_n(r)) |> from_mont_n(_)
  let pt = point_add(point_mul(u1, G), point_mul(u2, pub))
  return false when is_inf(pt)
  let aff = point_affine(pt)
  cmp(from_mont_p(aff.x) |> reduce_n(_), r) == 0
}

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

## Whether BYTES is a P-256 private scalar.
export pure valid_private(private: Bytes) -> Bool { scalar_of(private) != null }

## Whether BYTES is an uncompressed point on P-256.
export pure valid_public(public: Bytes) -> Bool { point_decode(public) != null }

## The uncompressed public key of a P-256 private key.
export pure public_of(private: Bytes) -> Result[Bytes, Error] {
  let d = ensure_scalar(private)?
  Ok(point_encode(point_mul(d, G)))
}

## The 32-byte ECDH shared secret, the x-coordinate of the shared point.
export pure shared(private: Bytes, peer: Bytes) -> Result[Bytes, Error] {
  let d = ensure_scalar(private)?
  let point = point_decode(peer)
  if point == null { return Err(error.failure("the public key is not an uncompressed point on P-256")) }
  let product = point_mul(d, point?)
  return Err(error.failure("the shared point is at infinity")) when is_inf(product)
  let a = point_affine(product)
  Ok(to_bytes(from_mont_p(a.x)))
}

## Sign MESSAGE with ES256 and a deterministic RFC 6979 nonce. Returns the 64-byte r || s signature.
export pure sign(private: Bytes, message: Bytes) -> Result[Bytes, Error] {
  let d = ensure_scalar(private)?
  let sig = sign_core(d, message)
  Ok(bytes.concat([to_bytes(sig.r), to_bytes(sig.s)]))
}

## Sign MESSAGE with ES256 and a deterministic RFC 6979 nonce, normalized to a low s.
export pure sign_low(private: Bytes, message: Bytes) -> Result[Bytes, Error] {
  let d = ensure_scalar(private)?
  let sig = sign_core(d, message)
  let neg = sub_raw(N, sig.s)
  let low = if cmp(sig.s, neg) > 0 { neg } else { sig.s }
  Ok(bytes.concat([to_bytes(sig.r), to_bytes(low)]))
}

## Whether SIGNATURE is a valid ES256 signature of MESSAGE by PUBLIC.
export pure verify(public: Bytes, message: Bytes, signature: Bytes) -> Result[Bool, Error] {
  let point = point_decode(public)
  if point == null { return Err(error.failure("the public key is not an uncompressed point on P-256")) }
  return Err(error.failure("an ES256 signature is 64 bytes")) when signature.len() != 64
  Ok(verify_core(point?, message, from_bytes(signature[..32]), from_bytes(signature[32..])))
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
