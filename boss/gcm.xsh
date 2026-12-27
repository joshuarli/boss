##! RFC 8188 aes128gcm records and Web Push body framing over the XSH crypto wrappers (Graviola).

use bytes
use crypto

## The two keys that encrypt one run of aes128gcm records.
export type ContentKeys = {cek: Bytes, nonce: Bytes}

## A decrypted aes128gcm body, with its header fields.
export type Opened = {plaintext: Bytes, salt: Bytes, keyid: Bytes}

## HKDF-SHA-256 extract.
export pure hkdf_extract(salt: Bytes, ikm: Bytes) -> Result[Bytes, Error] {
  crypto.hkdf_sha256_extract(salt, ikm)
}

## HKDF-SHA-256 expand.
export pure hkdf_expand(prk: Bytes, info: Bytes, length: Int) -> Result[Bytes, Error] {
  return Ok(b"") when length == 0
  return Err(error.failure("HKDF-SHA-256 expands at most 8160 bytes")) when length < 0 or length > 255 * 32
  crypto.hkdf_sha256_expand(prk, info, length)
}

## RFC 8188 content encryption key and nonce base for one IKM and salt.
export pure content_keys(ikm: Bytes, salt: Bytes) -> Result[ContentKeys, Error] {
  let prk = crypto.hkdf_sha256_extract(salt, ikm)?
  let cek = crypto.hkdf_sha256_expand(prk, bytes.concat([bytes.from_text("Content-Encoding: aes128gcm"), bytes.from_ints([0])?]), 16)?
  let nonce = crypto.hkdf_sha256_expand(prk, bytes.concat([bytes.from_text("Content-Encoding: nonce"), bytes.from_ints([0])?]), 12)?
  Ok(ContentKeys(cek:, nonce:))
}

## Encrypt the final aes128gcm record, whose padding delimiter is 0x02, into ciphertext || tag.
export pure encrypt_record(ikm: Bytes, salt: Bytes, plaintext: Bytes) -> Result[Bytes, Error] {
  let keys = content_keys(ikm, salt)?
  let padded = bytes.concat([plaintext, bytes.from_ints([2])?])
  crypto.aes128_gcm_seal(keys.cek, keys.nonce, b"", padded)
}

## Decrypt one aes128gcm record and remove its 0x02 delimiter; an error when the tag or delimiter is wrong.
export pure decrypt_record(ikm: Bytes, salt: Bytes, sealed: Bytes) -> Result[Bytes, Error] {
  let keys = content_keys(ikm, salt)?
  let opened = crypto.aes128_gcm_open(keys.cek, keys.nonce, b"", sealed)?
  return Err(error.failure("the aes128gcm tag does not match")) when opened == null
  let padded = opened?
  var end = padded.len()
  while end > 0 and padded.byte_at(end - 1) == 0 { end -= 1 }
  if end == 0 or padded.byte_at(end - 1) != 2 { return Err(error.failure("the aes128gcm record has no final delimiter")) }
  Ok(padded[..end - 1])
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
