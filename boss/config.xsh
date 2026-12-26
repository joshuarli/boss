##! One owner's settings, read from a TOML file. There are no built-in owners, hosts or projects.

use env
use toml

## How to run a model turn. The prompt arrives on standard input and the reply is standard output.
export type Model = {command: List[Str], timeout_seconds: Int}

## A read-only command whose output goes into every prompt.
export type Fact = {name: Str, command: List[Str]}

type Stored = {origin: Str, listen: Str, state: Str, orders: Str, model: Model, facts: List[Fact]?}

## Checked settings. `host` is the name and port that a browser sends for `origin`.
export type Config = {
  origin: Str, host: Str, address: Str, port: Int, state: Path, orders: Path, model: Model, facts: List[Fact],
}

## The settings file cannot be used; the message says why.
export error ConfigError = Invalid

pure invalid(why: Str) -> Error { ConfigError.Invalid(why) }

proc located(word: Str, beside: Path) -> Result[Path, Error] {
  return Ok(fp"{e"HOME"?}" / word[2..]) when word.starts_with("~/")
  return Ok(fp"{word}") when word.starts_with("/")
  Ok(beside / word)
}

## Read and check FILE. Relative paths in it start at its own directory.
export proc read(file: Path) -> Result[Config, Error] {
  let stored = toml.read(file)?.require_exact(Stored) ?? {
    return Err(invalid(f"{file}: {.message}"))
  }
  let origin = rx"^(https://[a-z0-9.-]+|http://localhost)(:[0-9]+)?$".captures(stored.origin)
  return Err(invalid(f"{file}: origin must look like https://boss.example.net, or http://localhost:PORT to try it on the host")) when origin.is_empty()
  let listen = rx"^(127\.0\.0\.1):([0-9]{1,5})$".captures(stored.listen)
  return Err(invalid(f"{file}: listen must be 127.0.0.1:PORT; put an HTTPS proxy in front")) when listen.is_empty() or listen[2] as Int > 65535
  return Err(invalid(f"{file}: model.command is empty")) when stored.model.command.is_empty()
  return Err(invalid(f"{file}: model.timeout_seconds must be positive")) when stored.model.timeout_seconds < 1
  let facts = stored.facts ?? []
  for fact in facts { return Err(invalid(f"{file}: fact {fact.name} has no command")) when fact.command.is_empty() }
  let beside = file.resolve()?.parent()
  let orders = located(stored.orders, beside)?
  return Err(invalid(f"{file}: orders file {orders} does not exist")) unless orders.exists()
  Ok(Config(
    origin: stored.origin,
    host: stored.origin.split("://")[1],
    address: listen[1],
    port: listen[2] as Int,
    state: located(stored.state, beside)?,
    orders:,
    model: stored.model,
    facts:,
  ))
}
