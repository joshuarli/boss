#!/usr/bin/env xsh
##! Boss: a permanent Chief of Staff in one text chat.

use boss.config
use boss.store
use boss.web
use boss.work
use fs
use process

cli main() with {name: "boss", help: "A permanent Chief of Staff in one text chat."} {
  eprint "Run boss --help."
  exit 2
}

cli main serve(settings: Path) with {help: "Serve the chat that the SETTINGS file describes."} {
  let chosen = config.read(settings)?
  store.prepare(chosen.state)
  let held = fs.lock(chosen.state / "lock", nonblocking: true, mode: 0o600) ?? {
    eprint f"boss: another boss uses {chosen.state}: {.message}"
    exit 1
  }
  defer { fs.unlock(held) }
  let _ = store.open(chosen.state)?.close()
  work.prepare(chosen.state)
  web.serve(chosen, process.script_path()?.resolve()?.parent() / "web")
}

cli main pair(settings: Path) with {help: "Print the page address and a code that pairs one device. It works once, for ten minutes."} {
  let chosen = config.read(settings)?
  let db = store.open(chosen.state)?
  print $chosen.origin
  print (store.offer(db)?)
}

cli main unpair(settings: Path) with {help: "Forget every paired device."} {
  let db = store.open(config.read(settings)?.state)?
  print f"{store.unpair(db)?} devices forgotten"
}
