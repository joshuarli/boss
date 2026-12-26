#!/usr/bin/env xsh
##! Boss: a permanent Chief of Staff in one text chat.

use boss.backup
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

cli main backup(settings: Path, dest: Path) with {help: "Copy the state directory that SETTINGS names to the empty DEST. Stop Boss first."} {
  let chosen = config.read(settings)?
  match backup.save(chosen, dest) {
    Ok(_) => print f"Backed up {chosen.state} to {dest}"
    Err(problem) => {
      eprint f"boss: {problem.message}"
      exit 1
    }
  }
}

cli main restore(settings: Path, source: Path) with {help: "Restore the backup SOURCE into the empty state directory that SETTINGS names."} {
  let chosen = config.read(settings)?
  match backup.restore(chosen, source) {
    Ok(_) => print f"Restored {source} to {chosen.state}"
    Err(problem) => {
      eprint f"boss: {problem.message}"
      exit 1
    }
  }
}
