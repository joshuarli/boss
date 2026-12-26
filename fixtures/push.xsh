#!/usr/bin/env xsh
##! A loopback push endpoint for tests. It listens on an ephemeral port, writes the port to DESK/port and records each
##! request as DESK/request-NNNNNN.json. Endpoints below /gone answer 410, below /fail answer 500, others 201.

use bytes
use json
use net
use time

type Captured = {
  method: Str, path: Str, authorization: Str, ttl: Str, encoding: Str, media: Str, body: Str,
}

cli main(desk: Path) {
  if !desk.exists() { desk.mkdir() }
  let listener = net.listen("127.0.0.1", 0)?
  (desk / "port").write_atomic(f"{listener.port}")
  var sequence = 0
  loop {
    let outcome = try { accept(listener, desk, sequence)? }
    match outcome {
      Ok(recorded) => if recorded { sequence += 1 } else { time.sleep(20ms) }
      Err(problem) => {
        eprint --flush f"push fixture: {problem.message}"
        time.sleep(50ms)
      }
    }
  }
}

proc accept(listener: TcpListener, desk: Path, sequence: Int) -> Result[Bool, Error] {
  let connection = listener.accept()?
  defer { let _ = connection.close() }
  let request = receive(connection)?
  guard let got = request else { return Ok(false) }
  let digits = f"{sequence}"
  let padded = "000000"[..6 - digits.byte_len()] + digits
  (desk / f"request-{padded}.json").write_atomic(json.encode(Captured(
    method: got.method, path: got.path, authorization: got.headers.get("authorization") ?? "",
    ttl: got.headers.get("ttl") ?? "", encoding: got.headers.get("content-encoding") ?? "",
    media: got.headers.get("content-type") ?? "", body: got.body.base64(),
  ))?)
  let status = if got.path.starts_with("/gone") { 410 } else if got.path.starts_with("/fail") { 500 } else { 201 }
  let reason = if status == 410 { "Gone" } else if status == 500 { "Internal Server Error" } else { "Created" }
  connection.send(bytes.from_text(f"HTTP/1.1 {status} {reason}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"), timeout: 5s)
  Ok(true)
}

type Incoming = {method: Str, path: Str, headers: Map[Str], body: Bytes}

proc receive(connection: TcpConnection) -> Result[Incoming?, Error] {
  var buffer: Bytes = b""
  var parsed = net.parse_request_head(buffer)
  while parsed is Ok(null) {
    let chunk = connection.recv(65536, timeout: 5s) ?? {
      |_| return Ok(null)
    }
    return Ok(null) when chunk.is_empty()
    buffer = bytes.concat([buffer, chunk])
    parsed = net.parse_request_head(buffer)
  }
  let head = parsed?
  return Ok(null) when head == null
  let headers = {[header.name.lower()]: header.value for header in head.headers}
  let declared = headers.get("content-length") ?? "0"
  let length = declared.parse_int() ?? 0
  var body = buffer.slice(head.consumed, buffer.len() - head.consumed)
  while body.len() < length {
    let chunk = connection.recv(65536, timeout: 5s) ?? { |_| return Ok(null) }
    return Ok(null) when chunk.is_empty()
    body = bytes.concat([body, chunk])
  }
  let path = head.target.split("?", maxsplit: 1)[0]
  Ok(Incoming(method: head.method, path:, headers:, body: body.slice(0, length)))
}
