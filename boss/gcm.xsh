##! AES-128-GCM, HKDF-SHA256 and RFC 8188 aes128gcm records, in pure XSH.

use bytes
use crypto

## The two keys that encrypt one run of aes128gcm records.
export type ContentKeys = {cek: Bytes, nonce: Bytes}

## A decrypted aes128gcm body, with its header fields.
export type Opened = {plaintext: Bytes, salt: Bytes, keyid: Bytes}

const SBOX_HEX = "637c777bf26b6fc53001672bfed7ab76ca82c97dfa5947f0add4a2af9ca472c0b7fd9326363ff7cc34a5e5f171d8311504c723c31896059a071280e2eb27b27509832c1a1b6e5aa0523bd6b329e32f8453d100ed20fcb15b6acbbe394a4c58cfd0efaafb434d338545f9027f503c9fa851a3408f929d38f5bcb6da2110fff3d2cd0c13ec5f974417c4a77e3d645d197360814fdc222a908846eeb814de5e0bdbe0323a0a4906245cc2d3ac629195e479e7c8376d8dd54ea96c56f4ea657aae08ba78252e1ca6b4c6e8dd741f4bbd8b8a703eb5664803f60e613557b986c11d9ee1f8981169d98e949b1e87e9ce5528df8ca1890dbfe6426841992d0fb054bb16"

pure bx(a: Int, b: Int) -> Int { a.word_xor(b) }

pure hex_digit(c: Int) -> Int {
  if c >= 48 and c <= 57 { c - 48 } else { c - 87 }
}

pure hex_list(s: Str) -> List[Int] {
  var i = 0
  let out = collect {
    while i < s.byte_len() {
      yield hex_digit(s.byte_at(i) ?? 48) * 16 + hex_digit(s.byte_at(i + 1) ?? 48)
      i += 2
    }
  }
  out
}

pure to_ints(b: Bytes) -> List[Int] {
  [b.byte_at(i) ?? 0 for i in range(b.len())]
}

pure to_bytes_list(l: List[Int]) -> Bytes {
  bytes.from_ints(l)?
}

let SBOX = hex_list(SBOX_HEX)

pure sbox_byte(b: Int) -> Int { SBOX[b] }

pure xtime(b: Int) -> Int {
  if b >= 128 { bx(b * 2 - 256, 27) } else { b * 2 }
}

pure aes_expand(key: List[Int]) -> List[Int] {
  var w: List[Int] = key
  var rcon = 1
  var i = 4
  while i < 44 {
    let base = (i - 1) * 4
    var t: List[Int] = [w[base], w[base + 1], w[base + 2], w[base + 3]]
    if i % 4 == 0 {
      t = [bx(sbox_byte(t[1]), rcon), sbox_byte(t[2]), sbox_byte(t[3]), sbox_byte(t[0])]
      rcon = xtime(rcon)
    }
    let from = (i - 4) * 4
    for j in range(4) { w += [bx(w[from + j], t[j])] }
    i += 1
  }
  w
}

pure aes_rounds(key: List[Int], block: List[Int]) -> List[Int] {
  let rk = aes_expand(key)
  var s: List[Int] = [bx(block[i], rk[i]) for i in range(16)]
  var round = 1
  while round <= 10 {
    let skewed = [sbox_byte(s[i]) for i in range(16)]
    var shifted: List[Int] = [0 for i in range(16)]
    for c in range(4) {
      for r in range(4) {
        shifted[4 * c + r] = skewed[4 * ((c + r) % 4) + r]
      }
    }
    s = shifted
    if round < 10 {
      var mixed: List[Int] = [0 for i in range(16)]
      for c in range(4) {
        let i = 4 * c
        let a0 = s[i]
        let a1 = s[i + 1]
        let a2 = s[i + 2]
        let a3 = s[i + 3]
        let t = bx(bx(a0, a1), bx(a2, a3))
        mixed[i] = bx(bx(a0, t), xtime(bx(a0, a1)))
        mixed[i + 1] = bx(bx(a1, t), xtime(bx(a1, a2)))
        mixed[i + 2] = bx(bx(a2, t), xtime(bx(a2, a3)))
        mixed[i + 3] = bx(bx(a3, t), xtime(bx(a3, a0)))
      }
      s = mixed
    }
    let k = 16 * round
    s = [bx(s[i], rk[k + i]) for i in range(16)]
    round += 1
  }
  s
}

pure bx16(a: List[Int], b: List[Int]) -> List[Int] {
  [bx(a[i], b[i]) for i in range(16)]
}

pure ghash_mul(x: List[Int], y: List[Int]) -> List[Int] {
  var z: List[Int] = [0 for i in range(16)]
  var v = y
  var i = 0
  while i < 128 {
    let byte = x[i / 8]
    let bit_value = byte / 1.word_shl(7 - i % 8) % 2
    if bit_value == 1 { z = bx16(z, v) }
    let lsb = v[15] % 2
    var carry = 0
    for j in range(16) {
      let next = v[j] % 2
      v[j] = carry * 128 + v[j] / 2
      carry = next
    }
    if lsb == 1 { v[0] = bx(v[0], 225) }
    i += 1
  }
  z
}

pure inc32(counter: List[Int]) -> List[Int] {
  var out = counter
  var i = 15
  var done = false
  while i >= 12 and !done {
    if out[i] == 255 {
      out[i] = 0
      i -= 1
    } else {
      out[i] = out[i] + 1
      done = true
    }
  }
  out
}

pure seal_blocks(key: List[Int], nonce: List[Int], plaintext: List[Int]) -> List[Int] {
  let h = aes_rounds(key, [0 for i in range(16)])
  let j0 = [nonce[0], nonce[1], nonce[2], nonce[3], nonce[4], nonce[5], nonce[6], nonce[7], nonce[8], nonce[9], nonce[10], nonce[11], 0, 0, 0, 1]
  var counter = inc32(j0)
  var pos = 0
  let cipher = collect {
    while pos < plaintext.len() {
      let ks = aes_rounds(key, counter)
      let take = if plaintext.len() - pos < 16 { plaintext.len() - pos } else { 16 }
      for i in range(take) { yield bx(plaintext[pos + i], ks[i]) }
      pos += take
      counter = inc32(counter)
    }
  }
  var y: List[Int] = [0 for i in range(16)]
  var at = 0
  while at < cipher.len() {
    var block: List[Int] = [0 for i in range(16)]
    let take = if cipher.len() - at < 16 { cipher.len() - at } else { 16 }
    for i in range(take) { block[i] = cipher[at + i] }
    y = ghash_mul(bx16(y, block), h)
    at += 16
  }
  var lengths: List[Int] = [0 for i in range(16)]
  let bits = bytes.pack_be(cipher.len() * 8, 8)?
  for i in range(8) { lengths[8 + i] = bits.byte_at(i) ?? 0 }
  y = ghash_mul(bx16(y, lengths), h)
  let tag = bx16(y, aes_rounds(key, j0))
  let sealed = collect {
    for value in cipher { yield value }
    for value in tag { yield value }
  }
  sealed
}

pure open_blocks(key: List[Int], nonce: List[Int], sealed: List[Int]) -> List[Int]? {
  guard sealed.len() >= 16 else { return null }
  let cipher = sealed[..sealed.len() - 16]
  let tag = sealed[sealed.len() - 16..]
  let h = aes_rounds(key, [0 for i in range(16)])
  let j0 = [nonce[0], nonce[1], nonce[2], nonce[3], nonce[4], nonce[5], nonce[6], nonce[7], nonce[8], nonce[9], nonce[10], nonce[11], 0, 0, 0, 1]
  var y: List[Int] = [0 for i in range(16)]
  var at = 0
  while at < cipher.len() {
    var block: List[Int] = [0 for i in range(16)]
    let take = if cipher.len() - at < 16 { cipher.len() - at } else { 16 }
    for i in range(take) { block[i] = cipher[at + i] }
    y = ghash_mul(bx16(y, block), h)
    at += 16
  }
  var lengths: List[Int] = [0 for i in range(16)]
  let bits = bytes.pack_be(cipher.len() * 8, 8)?
  for i in range(8) { lengths[8 + i] = bits.byte_at(i) ?? 0 }
  y = ghash_mul(bx16(y, lengths), h)
  let expected = bx16(y, aes_rounds(key, j0))
  var same = true
  for i in range(16) {
    if expected[i] != tag[i] { same = false }
  }
  return null unless same
  var counter = inc32(j0)
  var pos = 0
  let plain = collect {
    while pos < cipher.len() {
      let ks = aes_rounds(key, counter)
      let take = if cipher.len() - pos < 16 { cipher.len() - pos } else { 16 }
      for i in range(take) { yield bx(cipher[pos + i], ks[i]) }
      pos += take
      counter = inc32(counter)
    }
  }
  plain
}

## HMAC-SHA-256 as bytes.
export pure hmac(key: Bytes, data: Bytes) -> Bytes {
  crypto.hmac_sha256(key, data)?.base64().base64_decode()?
}

## HKDF-SHA-256 extract.
export pure hkdf_extract(salt: Bytes, ikm: Bytes) -> Bytes { hmac(salt, ikm) }

## HKDF-SHA-256 expand.
export pure hkdf_expand(prk: Bytes, info: Bytes, length: Int) -> Result[Bytes, Error] {
  if length < 0 or length > 255 * 32 { return Err(error.failure("HKDF-SHA-256 expands at most 8160 bytes")) }
  var out: Bytes = b""
  var block: Bytes = b""
  var counter = 1
  while out.len() < length {
    block = hmac(prk, bytes.concat([block, info, bytes.from_ints([counter])?]))
    out = bytes.concat([out, block])
    counter += 1
  }
  Ok(out.slice(0, length))
}

## One AES-128 block.
export pure aes_block(key: Bytes, block: Bytes) -> Result[Bytes, Error] {
  guard key.len() == 16 else { return Err(error.failure("aes128gcm uses a 16-byte content key")) }
  return Err(error.failure("an AES block is 16 bytes")) when block.len() != 16
  Ok(to_bytes_list(aes_rounds(to_ints(key), to_ints(block))))
}

## RFC 8188 content encryption key and nonce base for one IKM and salt.
export pure content_keys(ikm: Bytes, salt: Bytes) -> ContentKeys {
  let prk = hkdf_extract(salt, ikm)
  let cek = hmac(prk, bytes.concat([bytes.from_text("Content-Encoding: aes128gcm"), bytes.from_ints([0, 1])?]))[..16]
  let nonce = hmac(prk, bytes.concat([bytes.from_text("Content-Encoding: nonce"), bytes.from_ints([0, 1])?]))[..12]
  ContentKeys(cek:, nonce:)
}

## Encrypt the final aes128gcm record, whose padding delimiter is 0x02, into ciphertext || tag.
export pure encrypt_record(ikm: Bytes, salt: Bytes, plaintext: Bytes) -> Result[Bytes, Error] {
  let keys = content_keys(ikm, salt)
  let padded = bytes.concat([plaintext, bytes.from_ints([2])?])
  Ok(to_bytes_list(seal_blocks(to_ints(keys.cek), to_ints(keys.nonce), to_ints(padded))))
}

## Decrypt one aes128gcm record and remove its 0x02 delimiter; null when the tag or delimiter is wrong.
export pure decrypt_record(ikm: Bytes, salt: Bytes, sealed: Bytes) -> Result[Bytes, Error] {
  let keys = content_keys(ikm, salt)
  let opened = open_blocks(to_ints(keys.cek), to_ints(keys.nonce), to_ints(sealed))
  return Err(error.failure("the aes128gcm tag does not match")) when opened == null
  let padded = opened?
  var end = padded.len()
  while end > 0 and padded[end - 1] == 0 { end -= 1 }
  if end == 0 or padded[end - 1] != 2 { return Err(error.failure("the aes128gcm record has no final delimiter")) }
  Ok(to_bytes_list(padded[..end - 1]))
}

## Encrypt PLAINTEXT as the single aes128gcm record of a push body with KEYID.
export pure seal_body(ikm: Bytes, salt: Bytes, plaintext: Bytes, record_size: Int, keyid: Bytes) -> Result[Bytes, Error] {
  guard record_size >= 18 and record_size > plaintext.len() + 17 else {
    return Err(error.failure("the aes128gcm record size must exceed the plaintext, delimiter and tag"))
  }
  return Err(error.failure("the aes128gcm keyid is at most 255 bytes")) when keyid.len() > 255
  let header = bytes.concat([
    salt, bytes.pack_be(record_size, 4)?, bytes.from_ints([keyid.len()])?, keyid,
  ])
  let record = encrypt_record(ikm, salt, plaintext)?
  Ok(bytes.concat([header, record]))
}

## Decrypt a single-record aes128gcm body with IKM; returns the plaintext, the salt and the keyid.
export pure open_body(body: Bytes, ikm: Bytes) -> Result[Opened, Error] {
  guard body.len() >= 21 else { return Err(error.failure("an aes128gcm body is at least 21 bytes")) }
  let salt = body[..16]
  let idlen = body.byte_at(20) ?? 0
  return Err(error.failure("the aes128gcm body is too short for its header and tag")) when body.len() < 21 + idlen + 16
  let keyid = body[21..21 + idlen]
  let sealed = body[21 + idlen..]
  let plaintext = decrypt_record(ikm, salt, sealed)?
  Ok(Opened(plaintext:, salt:, keyid:))
}
