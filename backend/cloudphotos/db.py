import sqlite3
from contextlib import contextmanager
from .config import settings

SCHEMA = """
CREATE TABLE IF NOT EXISTS users (
 id TEXT PRIMARY KEY, email TEXT NOT NULL UNIQUE COLLATE NOCASE,
 password_hash TEXT NOT NULL, created_at TEXT NOT NULL, disabled INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE IF NOT EXISTS sessions (
 token_hash TEXT PRIMARY KEY, user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
 expires_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS media (
 id TEXT PRIMARY KEY, user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
 sha256 TEXT NOT NULL, filename TEXT NOT NULL, media_type TEXT NOT NULL,
 size INTEGER NOT NULL, created_at TEXT NOT NULL, captured_at TEXT NOT NULL,
 width INTEGER, height INTEGER, duration REAL, latitude REAL, longitude REAL,
 camera TEXT, favorite INTEGER NOT NULL DEFAULT 0,
 status TEXT NOT NULL DEFAULT 'processing', processing_error TEXT,
 UNIQUE(user_id, sha256)
);
CREATE INDEX IF NOT EXISTS media_owner_date ON media(user_id, captured_at DESC, id DESC);
CREATE TABLE IF NOT EXISTS albums (
 id TEXT PRIMARY KEY, user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
 name TEXT NOT NULL, created_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS album_media (
 album_id TEXT NOT NULL REFERENCES albums(id) ON DELETE CASCADE,
 media_id TEXT NOT NULL REFERENCES media(id) ON DELETE CASCADE,
 PRIMARY KEY(album_id, media_id)
);
CREATE TABLE IF NOT EXISTS album_members (
 album_id TEXT NOT NULL REFERENCES albums(id) ON DELETE CASCADE,
 user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
 role TEXT NOT NULL CHECK(role IN ('viewer','contributor')),
 status TEXT NOT NULL DEFAULT 'invited' CHECK(status IN ('invited','active')),
 created_at TEXT NOT NULL,
 PRIMARY KEY(album_id,user_id)
);
CREATE INDEX IF NOT EXISTS album_members_access ON album_members(user_id,status,album_id);
CREATE INDEX IF NOT EXISTS album_media_by_media ON album_media(media_id,album_id);
CREATE TABLE IF NOT EXISTS login_attempts (key TEXT NOT NULL, attempted_at INTEGER NOT NULL);
CREATE INDEX IF NOT EXISTS attempts_key_time ON login_attempts(key, attempted_at);
CREATE TABLE IF NOT EXISTS playback_tickets (
 token_hash TEXT PRIMARY KEY, media_id TEXT NOT NULL REFERENCES media(id) ON DELETE CASCADE,
 session_hash TEXT NOT NULL REFERENCES sessions(token_hash) ON DELETE CASCADE,
 expires_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS file_entries (
 id TEXT PRIMARY KEY, user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
 parent_id TEXT REFERENCES file_entries(id) ON DELETE RESTRICT,
 name TEXT NOT NULL COLLATE NOCASE, is_folder INTEGER NOT NULL DEFAULT 0,
 sha256 TEXT, size INTEGER NOT NULL DEFAULT 0, media_type TEXT NOT NULL DEFAULT 'application/octet-stream',
 created_at TEXT NOT NULL, updated_at TEXT NOT NULL, deleting INTEGER NOT NULL DEFAULT 0
);
CREATE UNIQUE INDEX IF NOT EXISTS files_sibling_name ON file_entries(user_id,COALESCE(parent_id,''),name COLLATE NOCASE);
CREATE INDEX IF NOT EXISTS files_owner_parent ON file_entries(user_id,parent_id);
CREATE TABLE IF NOT EXISTS file_upload_receipts (
 user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE, client_id TEXT NOT NULL,
 file_id TEXT NOT NULL, sha256 TEXT NOT NULL, PRIMARY KEY(user_id,client_id)
);
CREATE TABLE IF NOT EXISTS upload_reservations (
 id TEXT PRIMARY KEY, user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
 bytes INTEGER NOT NULL, written INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE IF NOT EXISTS schema_features (name TEXT PRIMARY KEY, version INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS video_stream_jobs (
 media_id TEXT PRIMARY KEY REFERENCES media(id) ON DELETE CASCADE,
 state TEXT NOT NULL DEFAULT 'pending', attempts INTEGER NOT NULL DEFAULT 0,
 retry_after INTEGER NOT NULL DEFAULT 0, priority_at INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS stream_job_queue ON video_stream_jobs(state,retry_after,priority_at);
CREATE TABLE IF NOT EXISTS family_library_settings (
 id INTEGER PRIMARY KEY CHECK(id=1), quota_bytes INTEGER NOT NULL DEFAULT 0
);
INSERT OR IGNORE INTO family_library_settings(id,quota_bytes) VALUES (1,0);
CREATE TABLE IF NOT EXISTS family_media (
 id TEXT PRIMARY KEY, user_id TEXT NOT NULL REFERENCES users(id),
 sha256 TEXT NOT NULL UNIQUE, filename TEXT NOT NULL, media_type TEXT NOT NULL,
 size INTEGER NOT NULL, created_at TEXT NOT NULL, captured_at TEXT NOT NULL,
 width INTEGER, height INTEGER, duration REAL, latitude REAL, longitude REAL,
 camera TEXT, favorite INTEGER NOT NULL DEFAULT 0,
 status TEXT NOT NULL DEFAULT 'processing', processing_error TEXT,
 deleted_at TEXT, purging INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS family_media_date ON family_media(captured_at DESC,id DESC);
CREATE TABLE IF NOT EXISTS family_favorites (
 user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
 media_id TEXT NOT NULL REFERENCES family_media(id) ON DELETE CASCADE,
 PRIMARY KEY(user_id,media_id)
);
CREATE TABLE IF NOT EXISTS family_playback_tickets (
 token_hash TEXT PRIMARY KEY, media_id TEXT NOT NULL REFERENCES family_media(id) ON DELETE CASCADE,
 session_hash TEXT NOT NULL REFERENCES sessions(token_hash) ON DELETE CASCADE, expires_at INTEGER NOT NULL
);
"""


@contextmanager
def connection():
    db = sqlite3.connect(settings.data / "library.sqlite3", timeout=30)
    db.row_factory = sqlite3.Row
    db.execute("PRAGMA foreign_keys=ON")
    try:
        yield db
        db.commit()
    except BaseException:
        db.rollback()
        raise
    finally:
        db.close()


def initialize():
    settings.prepare()
    with connection() as db:
        version = db.execute("PRAGMA user_version").fetchone()[0]
        if version > 4:
            raise RuntimeError("Database is newer than this backend. Refusing to downgrade it.")
        db.execute("PRAGMA journal_mode=WAL")
        db.execute("PRAGMA synchronous=FULL")
        db.executescript(SCHEMA)
        media_columns = {row[1] for row in db.execute('PRAGMA table_info(media)')}
        if 'deleted_at' not in media_columns:
            db.execute('ALTER TABLE media ADD COLUMN deleted_at TEXT')
        if 'purging' not in media_columns:
            db.execute('ALTER TABLE media ADD COLUMN purging INTEGER NOT NULL DEFAULT 0')
        db.execute('CREATE INDEX IF NOT EXISTS media_trash_owner ON media(user_id,deleted_at)')
        reservation_columns = {row[1] for row in db.execute('PRAGMA table_info(upload_reservations)')}
        if 'library' not in reservation_columns:
            db.execute("ALTER TABLE upload_reservations ADD COLUMN library TEXT NOT NULL DEFAULT 'personal'")
        columns = {row[1] for row in db.execute("PRAGMA table_info(users)")}
        if "quota_bytes" not in columns:
            db.execute("ALTER TABLE users ADD COLUMN quota_bytes INTEGER NOT NULL DEFAULT 200000000000")
        if "is_admin" not in columns:
            db.execute("ALTER TABLE users ADD COLUMN is_admin INTEGER NOT NULL DEFAULT 0")
        file_columns = {row[1] for row in db.execute("PRAGMA table_info(file_entries)")}
        if "color" not in file_columns:
            db.execute("ALTER TABLE file_entries ADD COLUMN color TEXT")
        # Family/Files additions are additive. Recently Deleted requires schema 3;
        # an older backend must never expose deleted media during rollback.
        feature = db.execute("SELECT version FROM schema_features WHERE name='family_files'").fetchone()
        if feature and feature[0] > 1:
            raise RuntimeError("Family/Files schema is newer than this backend.")
        db.execute("INSERT OR IGNORE INTO schema_features VALUES ('family_files',1)")
        db.execute("INSERT OR IGNORE INTO schema_features VALUES ('file_previews',1)")
        db.execute("INSERT OR IGNORE INTO schema_features VALUES ('video_streams',1)")
        db.execute("INSERT OR IGNORE INTO video_stream_jobs(media_id) SELECT id FROM media WHERE media_type LIKE 'video/%' AND status='ready'")
        db.execute("UPDATE video_stream_jobs SET state='pending' WHERE state='working'")
        db.execute("INSERT OR IGNORE INTO schema_features VALUES ('media_trash',1)")
        db.execute("INSERT OR IGNORE INTO schema_features VALUES ('family_library',1)")
        db.execute("PRAGMA user_version=4")


def original_path(user_id, media_id):
    return settings.data / "originals" / user_id / media_id


def preview_path(user_id, media_id, kind="thumb"):
    return settings.data / "previews" / user_id / f"{media_id}-{kind}.jpg"


def file_path(user_id, file_id):
    return settings.data / "files" / user_id / file_id
