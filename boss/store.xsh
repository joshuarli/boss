##! The chat log, the paired devices and the push subscriptions, in one SQLite file.
##!
##! A reply names in `answers` the newest entry it covers. An owner message waits until any reply covers it, and an
##! event until one that is not a failure does. What still needs a turn is therefore read from the log, and a turn that
##! was killed leaves nothing to clean up.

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
  [
    """CREATE TABLE entry_2 (
      seq INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT NOT NULL UNIQUE,
      kind TEXT NOT NULL CHECK (kind IN ('owner', 'boss', 'failure', 'quiet', 'event', 'action')),
      body TEXT NOT NULL, at INTEGER NOT NULL, answers INTEGER UNIQUE,
      CHECK ((kind IN ('owner', 'event', 'action')) = (answers IS NULL))
    ) STRICT""",
    "INSERT INTO entry_2 SELECT seq, id, kind, body, at, answers FROM entry ORDER BY seq",
    "DROP TABLE entry",
    "ALTER TABLE entry_2 RENAME TO entry",
    "CREATE TABLE note (name TEXT PRIMARY KEY, body TEXT NOT NULL, at INTEGER NOT NULL) STRICT, WITHOUT ROWID",
    "CREATE TABLE turn (only INTEGER PRIMARY KEY CHECK (only = 1), number INTEGER NOT NULL) STRICT",
    "INSERT INTO turn VALUES (1, 0)",
  ],
  [
    """CREATE TABLE entry_3 (
      seq INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT NOT NULL UNIQUE,
      kind TEXT NOT NULL CHECK (kind IN ('owner', 'boss', 'failure', 'quiet', 'event', 'action', 'ask')),
      body TEXT NOT NULL, at INTEGER NOT NULL, answers INTEGER UNIQUE,
      CHECK ((kind IN ('owner', 'event', 'action', 'ask')) = (answers IS NULL))
    ) STRICT""",
    "INSERT INTO entry_3 SELECT seq, id, kind, body, at, answers FROM entry ORDER BY seq",
    "DROP TABLE entry",
    "ALTER TABLE entry_3 RENAME TO entry",
    """CREATE TABLE approval (
      id TEXT PRIMARY KEY, repository TEXT NOT NULL, pull TEXT NOT NULL, head TEXT NOT NULL,
      state TEXT NOT NULL CHECK (state IN ('asked', 'approved', 'denied', 'merged', 'void')),
      asked_at INTEGER NOT NULL, decided_at INTEGER, decided_seq INTEGER, digest TEXT,
      CHECK ((state = 'asked') = (decided_at IS NULL)),
      CHECK (state NOT IN ('approved', 'merged', 'void') OR digest IS NOT NULL)
    ) STRICT, WITHOUT ROWID""",
    "CREATE TABLE approval_cursor (only INTEGER PRIMARY KEY CHECK (only = 1), after INTEGER NOT NULL) STRICT",
    "INSERT INTO approval_cursor SELECT 1, coalesce(max(seq), 0) FROM entry",
  ],
  [
    """CREATE TABLE entry_4 (
      seq INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT NOT NULL UNIQUE,
      kind TEXT NOT NULL CHECK (kind IN ('owner', 'boss', 'failure', 'quiet', 'event', 'action', 'ask', 'notice')),
      body TEXT NOT NULL, at INTEGER NOT NULL, answers INTEGER UNIQUE,
      CHECK ((kind IN ('owner', 'event', 'action', 'ask', 'notice')) = (answers IS NULL))
    ) STRICT""",
    "INSERT INTO entry_4 SELECT seq, id, kind, body, at, answers FROM entry ORDER BY seq",
    "DROP TABLE entry",
    "ALTER TABLE entry_4 RENAME TO entry",
  ],
  [
    """CREATE TABLE subscription (
      endpoint TEXT PRIMARY KEY, device TEXT NOT NULL, p256dh TEXT NOT NULL, auth TEXT NOT NULL,
      since INTEGER NOT NULL
    ) STRICT, WITHOUT ROWID""",
    "CREATE TABLE notified (only INTEGER PRIMARY KEY CHECK (only = 1), seq INTEGER NOT NULL) STRICT",
    "INSERT INTO notified VALUES (1, 0)",
  ],
]

const CODE_LIFE = 600000
const CODE_TRIES = 5

## Entries that one read returns at most.
export const PAGE = 200

## What an entry is. `Owner` and `Event` need a turn; `Action` and `Notice` only tell what Boss did or that it keeps
## failing, and `Ask` asks the owner for a decision. A turn ends with a reply: `Boss`, `Quiet` when the owner needs to
## hear nothing, or `Failure` when it did not work.
export enum Kind: Str {
  Owner = "owner", Event = "event", Action = "action", Ask = "ask", Notice = "notice", Boss = "boss", Quiet = "quiet",
  Failure = "failure"
}

## One line of the chat. `answers` is the newest entry that a reply covers, with every one before it.
export type Entry = {seq: Int, id: Str, kind: Kind, body: Str, at: Int, answers: Int?}

## Something Boss should remember, under a name.
export type Note = {name: Str, body: Str, at: Int}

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

## Keep something that happened to a worker or a timer. The same ID again changes nothing.
export proc record(db: SqliteDb, id: Str, kind: Kind, body: Str) -> Result[Unit, Error] {
  let _ = db.execute(
    "INSERT INTO entry (id, kind, body, at) VALUES (?, ?, ?, ?) ON CONFLICT (id) DO NOTHING",
    [id, f"{kind}", body, time.now()],
  )?
  Ok(())
}

## Remove the notices whose ID begins with PREFIX.
export proc forget(db: SqliteDb, prefix: Str) -> Result[Unit, Error] {
  let _ = db.execute("DELETE FROM entry WHERE kind = 'notice' AND substr(id, 1, length(?)) = ?", [prefix, prefix])?
  Ok(())
}

## The entries that still need a turn, oldest first.
export proc waiting(db: SqliteDb) -> Result[List[Entry], Error] {
  Ok(sqlite.rows(db, """SELECT * FROM entry
    WHERE kind = 'owner' AND seq > (SELECT coalesce(max(answers), 0) FROM entry)
    OR kind = 'event' AND seq > (SELECT coalesce(max(answers), 0) FROM entry WHERE kind <> 'failure')
    ORDER BY seq""")?.require()?)
}

## Begin a turn and end every earlier one. Returns the number that this turn's tools must show.
export proc begin(db: SqliteDb) -> Result[Int, Error] {
  Ok(db.query("UPDATE turn SET number = number + 1 RETURNING number")?.rows[0][0].require()?)
}

## The number of the newest turn.
export proc current(db: SqliteDb) -> Result[Int, Error] {
  Ok(db.query("SELECT number FROM turn")?.rows[0][0].require()?)
}

## Everything Boss remembers, by name.
export proc notes(db: SqliteDb) -> Result[List[Note], Error] {
  Ok(sqlite.rows(db, "SELECT * FROM note ORDER BY name")?.require()?)
}

## Replace the note NAME, or forget it when BODY is empty.
export proc write_note(db: SqliteDb, name: Str, body: Str) -> Result[Unit, Error] {
  let _ = if body == "" { db.execute("DELETE FROM note WHERE name = ?", [name])? } else {
    db.execute("INSERT OR REPLACE INTO note VALUES (?, ?, ?)", [name, body, time.now()])?
  }
  Ok(())
}

## Reply to every waiting entry up to THROUGH. A second reply to the same entry is refused by the schema.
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

## The newest entries before SEQ, oldest first.
export proc before(db: SqliteDb, seq: Int) -> Result[List[Entry], Error] {
  Ok(sqlite.rows(
    db, "SELECT * FROM (SELECT * FROM entry WHERE seq < ? ORDER BY seq DESC LIMIT ?) ORDER BY seq", [seq, PAGE],
  )?.require()?)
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

## Forget every device, its push subscriptions and the pairing code. Returns how many devices there were.
export proc unpair(db: SqliteDb) -> Result[Int, Error] {
  db.begin(mode: .Immediate)
  defer { if db.in_transaction() { db.rollback() } }
  let _ = db.execute("DELETE FROM code")?
  let forgotten = db.execute("DELETE FROM device")?
  let _ = db.execute("DELETE FROM subscription")?
  db.commit()
  Ok(forgotten)
}

## A Web Push subscription of a paired device.
export type Subscription = {endpoint: Str, p256dh: Str, auth: Str}

## Keep or replace the subscription ENDPOINT for the device that TOKEN belongs to.
export proc subscribe(db: SqliteDb, token: Str, endpoint: Str, p256dh: Str, auth: Str) -> Result[Unit, Error] {
  let _ = db.execute(
    "INSERT OR REPLACE INTO subscription VALUES (?, ?, ?, ?, ?)",
    [endpoint, digest(token), p256dh, auth, time.now()],
  )?
  Ok(())
}

## Every push subscription, oldest first.
export proc subscriptions(db: SqliteDb) -> Result[List[Subscription], Error] {
  Ok(sqlite.rows(db, "SELECT endpoint, p256dh, auth FROM subscription ORDER BY since, endpoint")?.require()?)
}

## Forget the push subscription ENDPOINT.
export proc forget_subscription(db: SqliteDb, endpoint: Str) -> Result[Unit, Error] {
  let _ = db.execute("DELETE FROM subscription WHERE endpoint = ?", [endpoint])?
  Ok(())
}

## The newest entry sequence that Boss has pushed, or 0.
export proc notified(db: SqliteDb) -> Result[Int, Error] {
  Ok(db.query("SELECT seq FROM notified WHERE only = 1")?.rows[0][0].require()?)
}

## Remember the newest entry sequence that Boss has pushed.
export proc mark_notified(db: SqliteDb, seq: Int) -> Result[Unit, Error] {
  let _ = db.execute("UPDATE notified SET seq = ? WHERE only = 1", [seq])?
  Ok(())
}

## The newest entry that needs the owner: `boss`, `failure`, `ask` or `notice`, whichever the schema allows.
export proc alerting(db: SqliteDb) -> Result[Int, Error] {
  Ok(db.query("SELECT coalesce(max(seq), 0) FROM entry WHERE kind IN ('boss', 'failure', 'ask', 'notice')")?.rows[0][0].require()?)
}
