##! The chat log and the paired devices, in one SQLite file.
##!
##! An owner entry is answered when a later entry names it, or a newer one, in `answers`. What still needs a
##! reply is therefore read from the log, and a turn that was killed leaves nothing to clean up.

use bytes
use fs
use hash
use random
use sqlite
use time

const STEPS = [
  [
    """CREATE TABLE entry (
      seq INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT NOT NULL UNIQUE,
      kind TEXT NOT NULL CHECK (kind IN ('owner', 'boss', 'failure')),
      body TEXT NOT NULL, at INTEGER NOT NULL, answers INTEGER UNIQUE REFERENCES entry (seq),
      CHECK ((kind = 'owner') = (answers IS NULL))
    ) STRICT""",
    "CREATE TABLE device (digest TEXT PRIMARY KEY, paired_at INTEGER NOT NULL) STRICT, WITHOUT ROWID",
    """CREATE TABLE code (
      only INTEGER PRIMARY KEY CHECK (only = 1), digest TEXT NOT NULL, expires_at INTEGER NOT NULL,
      tries INTEGER NOT NULL DEFAULT 0
    ) STRICT""",
  ],
]

const CODE_LIFE = 600000
const CODE_TRIES = 5

## Entries that one read returns at most.
export const PAGE = 200

## Who wrote an entry. `Failure` is Boss reporting that a turn did not work.
export enum Kind: Str { Owner = "owner", Boss = "boss", Failure = "failure" }

## One line of the chat. `answers` is the owner entry that a reply covers, with every one before it.
export type Entry = {seq: Int, id: Str, kind: Kind, body: Str, at: Int, answers: Int?}

## Answer to `post`. `Differs` means that the ID already belongs to another text.
export enum Posted { Kept(Int), Differs }

## Make the state directory, readable by its owner alone.
export proc prepare(state: Path) -> Result[Unit, Error] {
  state.mkdir()
  state.chmod(0o700)
}

## Open the store in STATE, creating it if needed. Each thread opens its own.
export proc open(state: Path) -> Result[SqliteDb, Error] {
  prepare(state)
  let db = sqlite.open(state / "boss.sqlite", mode: .Create)?
  let _ = db.query("PRAGMA journal_mode = WAL")?
  for pragma in ["synchronous = FULL", "fullfsync = ON", "checkpoint_fullfsync = ON"] {
    let _ = db.execute(f"PRAGMA {pragma}")?
  }
  sqlite.migrate(db, STEPS)
  Ok(db)
}

## Keep an owner message. Sending the same ID and text again changes nothing.
export proc post(db: SqliteDb, id: Str, body: Str) -> Result[Posted, Error] {
  let _ = db.execute("INSERT INTO entry (id, kind, body, at) VALUES (?, 'owner', ?, ?) ON CONFLICT (id) DO NOTHING", [id, body, time.now()])?
  let kept = sqlite.rows(db, "SELECT * FROM entry WHERE id = ?", [id])?.require(List[Entry])?[0]
  Ok(if kept.kind == .Owner and kept.body == body { Kept(kept.seq) } else { Differs })
}

## Whether an owner entry has no reply yet.
export proc pending(db: SqliteDb) -> Result[Bool, Error] {
  Ok(!db.query("""SELECT 1 FROM entry WHERE kind = 'owner'
    AND seq > (SELECT coalesce(max(answers), 0) FROM entry) LIMIT 1""")?.rows.is_empty())
}

## Reply to every owner entry up to THROUGH. A second reply to the same entry is refused by the schema.
export proc reply(db: SqliteDb, through: Int, kind: Kind, body: Str) -> Result[Unit, Error] {
  let _ = db.execute(
    "INSERT INTO entry (id, kind, body, at, answers) VALUES (?, ?, ?, ?, ?)",
    [f"reply-{through}", f"{kind}", body, time.now(), through],
  )?
  Ok(())
}

## The newest entries, oldest first.
export proc latest(db: SqliteDb) -> Result[List[Entry], Error] {
  Ok(sqlite.rows(db, "SELECT * FROM (SELECT * FROM entry ORDER BY seq DESC LIMIT ?) ORDER BY seq", [PAGE])?.require()?)
}

## The entries after SEQ, oldest first.
export proc after(db: SqliteDb, seq: Int) -> Result[List[Entry], Error] {
  Ok(sqlite.rows(db, "SELECT * FROM entry WHERE seq > ? ORDER BY seq LIMIT ?", [seq, PAGE])?.require()?)
}

proc digest(secret: Str) -> Str { hash.sha256(bytes.from_text(secret)).hex() }

## Make the one pairing code, replacing any earlier one. It works once, for ten minutes.
export proc offer(db: SqliteDb) -> Result[Str, Error] {
  let code = random.secure_bytes(4)?.hex()
  let _ = db.execute("INSERT OR REPLACE INTO code (only, digest, expires_at) VALUES (1, ?, ?)", [digest(code), time.now() + CODE_LIFE])?
  Ok(code)
}

## Trade the pairing code for a device token, or null when the code is wrong, used or old. Only a digest of the
## token is kept.
export proc pair(db: SqliteDb, code: Str) -> Result[Str?, Error] {
  db.begin(mode: .Immediate)
  defer { if db.in_transaction() { db.rollback() } }
  let _ = db.execute("UPDATE code SET tries = tries + 1")?
  let _ = db.execute("DELETE FROM code WHERE expires_at < ? OR tries > ?", [time.now(), CODE_TRIES])?
  let used = db.execute("DELETE FROM code WHERE digest = ?", [digest(code)])?
  var token = null
  if used == 1 {
    let made = random.secure_bytes(32)?.hex()
    let _ = db.execute("INSERT INTO device VALUES (?, ?)", [digest(made), time.now()])?
    token = made
  }
  db.commit()
  Ok(token)
}

## Whether TOKEN belongs to a paired device.
export proc paired(db: SqliteDb, token: Str) -> Result[Bool, Error] {
  Ok(!db.query("SELECT 1 FROM device WHERE digest = ?", [digest(token)])?.rows.is_empty())
}

## Forget every device and the pairing code. Returns how many devices there were.
export proc unpair(db: SqliteDb) -> Result[Int, Error] {
  db.begin(mode: .Immediate)
  defer { if db.in_transaction() { db.rollback() } }
  let _ = db.execute("DELETE FROM code")?
  let forgotten = db.execute("DELETE FROM device")?
  db.commit()
  Ok(forgotten)
}
