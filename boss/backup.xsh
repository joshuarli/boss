##! Backup and restore the state directory of one Boss.
##!
##! A backup takes the lock Boss holds while it serves, snapshots both SQLite stores with SQLite's own copy, and copies
##! the work files beside them. Restore writes only into an empty directory and keeps everything readable by its owner
##! alone.

use boss.config
use fs
use sqlite
use xd.runtime

const SNAPSHOT = ["boss.sqlite", "work.xd"]
const LIVE = [
  "boss.sqlite-wal", "boss.sqlite-shm", "work.xd-wal", "work.xd-shm", "work.xd.owner", "work.xd.gate",
  "work.xd.wake", "lock", "desk",
]

pure blocked(why: Str) -> Error { error.failure(why) }

proc holding(state: Path) -> Result[FsLock, Error] {
  match fs.lock(state / "lock", nonblocking: true, mode: 0o600) {
    Ok(lock) => Ok(lock)
    Err(problem) => if problem is WouldBlock {
      Err(blocked(f"another boss uses {state}; stop it before you copy or restore its state"))
    } else {
      Err(problem)
    }
  }
}

proc empty_dir(dir: Path, what: Str) {
  if dir.exists() {
    return Err(blocked(f"{what} {dir} is not a directory")) unless dir.is_dir()
    return Err(blocked(f"{what} {dir} is not empty")) unless (fs.children(dir)? |> count()) == 0
  } else {
    dir.mkdir()
  }
  dir.chmod(0o700)
}

proc copy_file_secure(source: Path, dest: Path) {
  source.copy(to: dest)
  dest.chmod(0o600)
  fs.fsync(dest)
}

proc copy_tree_secure(source: Path, dest: Path) {
  dest.mkdir()
  dest.chmod(0o700)
  for child in fs.children(source)? {
    if child.kind == "dir" {
      copy_tree_secure(child.path, dest / child.name)
    } else if child.kind == "file" {
      copy_file_secure(child.path, dest / child.name)
    }
  }
  Ok(())
}

proc snapshot(db_path: Path, dest: Path) {
  let db = sqlite.open(db_path, mode: .ReadWrite)?
  let done = try {
    defer { let _ = db.close() }
    let _ = db.execute("VACUUM INTO ?", [dest.display()])?
    Ok(())
  }
  done?
  dest.chmod(0o600)
  fs.fsync(dest)
}

proc snapshot_work(state: Path, dest: Path) {
  let db = runtime.connect(state / "work.xd")?
  let done = try {
    defer { let _ = db.close() }
    runtime.backup(db, dest)
    Ok(())
  }
  done?
  dest.chmod(0o600)
  fs.fsync(dest)
}

proc copy_entries(source: Path, dest: Path, skip_snapshots: Bool) {
  for child in fs.children(source)? {
    continue when child.name in LIVE or child.name.ends_with(".partial")
    continue when skip_snapshots and child.name in SNAPSHOT
    if child.kind == "dir" {
      copy_tree_secure(child.path, dest / child.name)
    } else if child.kind == "file" {
      copy_file_secure(child.path, dest / child.name)
    }
  }
  Ok(())
}

## Copy the state directory of SETTINGS into DEST, which must be missing or empty. Fails while Boss serves that state.
export proc save(settings: config.Config, dest: Path) -> Result[Unit, Error] {
  let state = settings.state
  return Err(blocked(f"there is no state at {state}")) unless state.exists()
  return Err(blocked(f"there is no database at {state / "boss.sqlite"}")) unless (state / "boss.sqlite").exists()
  let held = holding(state)?
  defer { let _ = fs.unlock(held) }
  empty_dir(dest, "the backup destination")
  copy_entries(state, dest, true)
  snapshot(state / "boss.sqlite", dest / "boss.sqlite")
  if (state / "work.xd").exists() { snapshot_work(state, dest / "work.xd") }
  fs.fsync(dest)
  Ok(())
}

## Restore SOURCE into the state directory of SETTINGS, which must be missing or empty.
export proc restore(settings: config.Config, source: Path) -> Result[Unit, Error] {
  let state = settings.state
  return Err(blocked(f"there is no backup at {source}")) unless source.exists()
  return Err(blocked(f"the backup {source} is not a directory")) unless source.is_dir()
  return Err(blocked(f"the backup {source} has no boss.sqlite")) unless (source / "boss.sqlite").exists()
  empty_dir(state, "the state directory")
  let held = holding(state)?
  defer { let _ = fs.unlock(held) }
  copy_entries(source, state, false)
  fs.fsync(state)
  Ok(())
}
