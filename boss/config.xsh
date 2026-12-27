##! One owner's settings, read from a TOML file. There are no built-in owners, hosts or projects.

use env
use toml

## How to run a model turn with an optional command. The prompt arrives on standard input and the reply is standard output.
export type Model = {command: List[Str], timeout_seconds: Int}

## Run one model turn through XFX's ACP server. `protocol` is the wire protocol of the provider connection, and
## `key_file` is an optional private credential file that XFX reads for a route that takes one; Boss never reads it.
export type Xfx = {
  binary: Str, provider: Str, model: Str, effort: Str, endpoint: Str, protocol: Str, key_file: Path?,
}

## A read-only command whose output goes into every prompt.
export type Fact = {name: Str, command: List[Str]}

## The worker bridge. `command` runs it, `repositories` are checkouts or directories of checkouts, `most` is how
## many work items may be open at once, `look_seconds` is how often Boss looks at a running worker, and `env` names
## further environment variables the bridge gets besides the default ones. `sandbox` is a command prefix that wraps
## every call to the bridge, such as `sbx -- ... --` or `sudo -n -u boss-worker --`.
export type Workers = {command: List[Str], repositories: List[Path], most: Int, look_seconds: Int, env: List[Str], sandbox: List[Str]}

## How Boss inspects and merges pull requests. `view` prints one JSON object with `state` (open, closed or merged) and
## `head`; `merge` merges at the given head commit. Each word may contain `{repository}`, `{pull}` and `{head}`.
export type Merge = {view: List[Str], merge: List[Str]}

type StoredModel = {command: List[Str]?, timeout_seconds: Int}
type StoredWorkers = {command: List[Str], repositories: List[Str], most: Int, look_seconds: Int, env: List[Str]?, sandbox: List[Str]?}
type StoredXfx = {
  binary: Str, provider: Str, model: Str, effort: Str, endpoint: Str, protocol: Str?, key_file: Str?,
}
type Stored = {
  origin: Str, listen: Str, state: Str, orders: Str, model: StoredModel, xfx: StoredXfx?, workers: StoredWorkers,
  facts: List[Fact]?, merge: Merge?,
}

## Checked settings. `host` is the name and port that a browser sends for `origin`, and `file` is where the settings are.
## `merge` is null when merging is off.
export type Config = {
  file: Path, origin: Str, host: Str, address: Str, port: Int, state: Path, orders: Path, model: Model, xfx: Xfx?,
  workers: Workers, facts: List[Fact], merge: Merge?,
}

## The settings file cannot be used; the message says why.
export error ConfigError = Invalid

pure invalid(why: Str) -> Error { ConfigError.Invalid(why) }

proc located(word: Str, beside: Path) -> Result[Path, Error] {
  return Ok(fp"{e"HOME"?}" / word[2..]) when word.starts_with("~/")
  return Ok(fp"{word}") when word.starts_with("/")
  Ok(beside / word)
}

proc checked_xfx(file: Path, xfx: StoredXfx) -> Result[Xfx, Error] {
  return Err(invalid(f"{file}: xfx.binary is empty")) when xfx.binary.trim() == ""
  return Err(invalid(f"{file}: xfx.provider is empty")) when xfx.provider.trim() == ""
  return Err(invalid(f"{file}: xfx.model is empty")) when xfx.model.trim() == ""
  return Err(invalid(f"{file}: xfx.effort is empty")) when xfx.effort.trim() == ""
  return Err(invalid(f"{file}: xfx.endpoint is empty")) when xfx.endpoint.trim() == ""
  return Err(invalid(f"{file}: xfx.effort must be low, medium, high, xhigh or max")) unless xfx.effort in [
    "low", "medium", "high", "xhigh", "max",
  ]
  let protocol = xfx.protocol ?? "openai-chat-completions"
  return Err(invalid(f"{file}: xfx.protocol must be openai-chat-completions or vercel-ai-gateway")) unless protocol in [
    "openai-chat-completions", "vercel-ai-gateway",
  ]
  let loopback = rx"^http://127\.0\.0\.1:[1-9][0-9]{0,4}/v1$".matches(xfx.endpoint)
  let remote = rx"^https://[a-z0-9.-]+(:[0-9]+)?(/[a-z0-9._-]+)*/v1$".matches(xfx.endpoint)
  return Err(invalid(f"{file}: xfx.endpoint must be http://127.0.0.1:PORT/v1 or an https://.../v1 address")) unless loopback or remote
  let beside = file.resolve()?.parent()
  var key_file: Path? = null
  if let word = xfx.key_file {
    if word != "" {
      let path = located(word, beside)?
      return Err(invalid(f"{file}: xfx.key_file {path} does not exist")) unless path.exists()
      key_file = path
    }
  }
  Ok(Xfx(
    binary: xfx.binary, provider: xfx.provider, model: xfx.model, effort: xfx.effort, endpoint: xfx.endpoint,
    protocol:, key_file:,
  ))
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
  let command = stored.model.command ?? []
  return Err(invalid(f"{file}: model.command is empty")) when command.is_empty() and stored.xfx == null
  return Err(invalid(f"{file}: set either model.command or xfx, not both")) when !command.is_empty() and stored.xfx != null
  return Err(invalid(f"{file}: model.timeout_seconds must be positive")) when stored.model.timeout_seconds < 1
  var xfx: Xfx? = null
  if let chosen = stored.xfx { xfx = checked_xfx(file, chosen)? }
  let workers = stored.workers
  return Err(invalid(f"{file}: workers.command is empty")) when workers.command.is_empty()
  return Err(invalid(f"{file}: workers.most and workers.look_seconds must be positive")) when workers.most < 1 or workers.look_seconds < 1
  let bridge_env = workers.env ?? []
  for name in bridge_env {
    return Err(invalid(f"{file}: workers.env {name} is not an environment variable name")) unless rx"^[A-Za-z_][A-Za-z0-9_]*$".matches(name)
  }
  let sandbox = workers.sandbox ?? []
  for word in sandbox {
    return Err(invalid(f"{file}: workers.sandbox has an empty word")) when word.trim() == ""
  }
  let beside = file.resolve()?.parent()
  let repositories = [located(place, beside)? for place in workers.repositories]
  for place in repositories { return Err(invalid(f"{file}: {place} does not exist")) unless place.exists() }
  let facts = stored.facts ?? []
  for fact in facts { return Err(invalid(f"{file}: fact {fact.name} has no command")) when fact.command.is_empty() }
  let orders = located(stored.orders, beside)?
  return Err(invalid(f"{file}: orders file {orders} does not exist")) unless orders.exists()
  let merge = stored.merge
  if merge != null {
    return Err(invalid(f"{file}: merge.view and merge.merge both need a command")) when merge.view.is_empty() or merge.merge.is_empty()
  }
  Ok(Config(
    file: file.resolve()?,
    origin: stored.origin,
    host: stored.origin.split("://")[1],
    address: listen[1],
    port: listen[2] as Int,
    state: located(stored.state, beside)?,
    orders:,
    model: Model(command:, timeout_seconds: stored.model.timeout_seconds),
    xfx:,
    workers: Workers(
      command: workers.command,
      repositories:,
      most: workers.most,
      look_seconds: workers.look_seconds,
      env: bridge_env,
      sandbox:,
    ),
    facts:,
    merge:,
  ))
}
