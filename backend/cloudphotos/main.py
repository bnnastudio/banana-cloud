import asyncio
import base64
import hashlib
import logging
import os
import re
import secrets
import shutil
import time
import uuid
from contextlib import asynccontextmanager, suppress
from datetime import datetime
from pathlib import Path
from typing import Annotated, Literal

from fastapi import Depends, FastAPI, HTTPException, Query, Request
from fastapi.responses import FileResponse, HTMLResponse
from pydantic import BaseModel, Field
from .config import settings
from .db import connection, initialize, original_path, preview_path
from .processing import iso_now, normalize_date, processing_loop, make_screen_preview
from .video_streams import stream_path
from .media_trash import router as trash_router, expiration_loop
from .family_library import router as family_library_router, family_json
from . import __version__
from .security import DUMMY_HASH, current_user, passwords, token_hash, verify_password
from .sharing import MEDIA_ACCESS_SQL, accessible_media, album_access, router as sharing_router
from .family import router as family_router
from .files import router as files_router, recover_deletions
from .storage import discard_uncommitted, receive_upload, storage_json, sync_directory, validate_commit, validate_session

log = logging.getLogger(__name__)
User = Annotated[dict, Depends(current_user)]
TYPES = {".jpg": "image/jpeg", ".jpeg": "image/jpeg", ".png": "image/png",
         ".heic": "image/heic", ".heif": "image/heif", ".webp": "image/webp",
         ".gif": "image/gif", ".tif": "image/tiff", ".tiff": "image/tiff",
         ".avif": "image/avif", ".mp4": "video/mp4", ".mov": "video/quicktime",
         ".m4v": "video/x-m4v"}


@asynccontextmanager
async def lifespan(app):
    initialize()
    # These are uncommitted uploads left after a previous single-worker process exited.
    for temp in (settings.data / "incoming").glob("*.part"):
        temp.unlink(missing_ok=True)
    with connection() as db:
        db.execute("DELETE FROM upload_reservations")
    recover_deletions()
    worker = asyncio.create_task(processing_loop())
    trash = asyncio.create_task(expiration_loop())
    yield
    worker.cancel()
    trash.cancel()
    with suppress(asyncio.CancelledError):
        await worker
    with suppress(asyncio.CancelledError):
        await trash


app = FastAPI(title="Banana Cloud", version=__version__, lifespan=lifespan,
              description="Private photo libraries on your own SSD. Family administrators manage accounts and storage allowances.")


@app.middleware("http")
async def security_headers(request, call_next):
    response = await call_next(request)
    response.headers["X-Content-Type-Options"] = "nosniff"
    response.headers["Cache-Control"] = "no-store"
    return response


class Login(BaseModel):
    email: str = Field(min_length=3, max_length=254)
    password: str = Field(min_length=1, max_length=1024)


class HashCheck(BaseModel):
    hashes: list[str] = Field(max_length=500)


class Favorite(BaseModel):
    favorite: bool


def owned_media(media_id, user_id):
    with connection() as db:
        row = db.execute("SELECT * FROM media WHERE id=? AND user_id=? AND deleted_at IS NULL AND purging=0", (media_id, user_id)).fetchone()
    if row is None:
        raise HTTPException(404, "Photo or video not found.")
    return dict(row)


def media_json(row, viewer=None, family=False):
    if family or dict(row).get('family_item'):
        return family_json(row, viewer or row['user_id'])
    item = dict(row)
    is_owner = viewer is None or item["user_id"] == viewer
    item.pop("user_id", None)
    item["favorite"] = bool(item["favorite"]) if is_owner else False
    item["is_owner"] = is_owner
    return item


@app.get("/health")
def health():
    # Does not expose user details or disk paths.
    if settings.require_volume_marker and not (settings.data / ".cloudphotos-volume").is_file():
        raise HTTPException(503, "Storage unavailable.")
    return {"status": "ok"}


@app.get("/", response_class=HTMLResponse, include_in_schema=False)
def welcome():
    page = (Path(__file__).parent / "static" / "welcome.html").read_text()
    style = re.search(r"<style>(.*?)</style>", page, re.S).group(1)
    script = re.search(r"<script>(.*?)</script>", page, re.S).group(1)
    digest = lambda content: base64.b64encode(hashlib.sha256(content.encode()).digest()).decode()
    return HTMLResponse(page, headers={
        "Content-Security-Policy": f"default-src 'none'; style-src 'sha256-{digest(style)}'; script-src 'sha256-{digest(script)}'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
        "Referrer-Policy": "no-referrer",
        "X-Frame-Options": "DENY",
    })


@app.post("/api/auth/login")
def login(body: Login, request: Request):
    now = int(time.time())
    email = body.email.strip().lower()
    # Trust the socket peer only. The supplied Caddy proxy is deliberately not trusted for IP headers.
    peer = request.client.host if request.client else "unknown"
    keys = [hashlib.sha256(value.encode()).hexdigest() for value in ("email:" + email, "peer:" + peer)]
    with connection() as db:
        db.execute("BEGIN IMMEDIATE")
        db.execute("DELETE FROM login_attempts WHERE attempted_at<?", (now - 900,))
        counts = [db.execute("SELECT COUNT(*) FROM login_attempts WHERE key=?", (key,)).fetchone()[0] for key in keys]
        if counts[0] >= 10 or counts[1] >= 100:
            raise HTTPException(429, "Too many sign-in attempts. Try again in 15 minutes.")
        db.executemany("INSERT INTO login_attempts VALUES (?,?)", [(key, now) for key in keys])
        row = db.execute("SELECT * FROM users WHERE email=? COLLATE NOCASE", (email,)).fetchone()
    valid = verify_password(row["password_hash"] if row else DUMMY_HASH, body.password)
    if not valid or row is None or row["disabled"]:
        raise HTTPException(401, "Incorrect email or password.")
    token = secrets.token_urlsafe(48)
    with connection() as db:
        db.execute("BEGIN IMMEDIATE")
        fresh = db.execute("SELECT * FROM users WHERE id=?", (row["id"],)).fetchone()
        if fresh is None or fresh["disabled"] or fresh["password_hash"] != row["password_hash"]:
            raise HTTPException(401, "Sign-in details changed. Please sign in again.")
        row = fresh
        db.execute("DELETE FROM sessions WHERE expires_at<=?", (now,))
        db.execute("INSERT INTO sessions VALUES (?,?,?)",
                   (token_hash(token), row["id"], now + settings.session_days * 86400))
        db.execute("DELETE FROM login_attempts WHERE key=?", (keys[0],))
        if passwords.check_needs_rehash(row["password_hash"]):
            db.execute("UPDATE users SET password_hash=? WHERE id=?", (passwords.hash(body.password), row["id"]))
    return {"token": token, "user": {"id": row["id"], "email": row["email"], "is_admin": bool(row["is_admin"])}}


@app.get("/api/auth/me")
def me(user: User):
    return {"id": user["id"], "email": user["email"], "is_admin": bool(user["is_admin"])}


@app.post("/api/auth/logout", status_code=204)
def logout(user: User):
    with connection() as db:
        db.execute("DELETE FROM sessions WHERE token_hash=?", (user["token_hash"],))


@app.get("/api/stats")
def stats(user: User):
    with connection() as db:
        db.execute("BEGIN")
        row = db.execute("SELECT COUNT(*) count,COALESCE(SUM(size),0) bytes,"
                         "COALESCE(SUM(favorite),0) favorites,"
                         "COALESCE(SUM(media_type LIKE 'video/%'),0) videos FROM media WHERE user_id=? AND deleted_at IS NULL AND purging=0", (user["id"],)).fetchone()
        storage = storage_json(db, user["id"])
        trash = db.execute('SELECT COUNT(*) AS trash_count,COALESCE(SUM(size),0) AS trash_bytes FROM media WHERE user_id=? AND deleted_at IS NOT NULL', (user['id'],)).fetchone()
    disk = shutil.disk_usage(settings.data)
    return {**dict(row), **storage, **dict(trash), "disk_free_bytes": disk.free, "disk_total_bytes": disk.total}


@app.post("/api/media/check")
def check_hashes(body: HashCheck, user: User, family: bool = False):
    if any(not re.fullmatch(r"[a-f0-9]{64}", value) for value in body.hashes):
        raise HTTPException(422, "Expected lowercase SHA-256 hashes.")
    with connection() as db:
        if family:
            existing = [row[0] for value in body.hashes for row in db.execute('SELECT sha256 FROM family_media WHERE sha256=? AND deleted_at IS NULL AND purging=0', (value,))]
            return {'existing': existing}
        existing = [row[0] for value in body.hashes for row in db.execute(
            "SELECT sha256 FROM media WHERE user_id=? AND sha256=? AND deleted_at IS NULL AND purging=0", (user["id"], value))]
    return {"existing": existing}


@app.post("/api/media/upload")
async def upload(request: Request, user: User, filename: str = Query(max_length=255),
                 sha256: str = Query(pattern=r"^[a-f0-9]{64}$"), captured_at: str | None = None, family: bool = False):
    filename = filename.replace("\\", "/").split("/")[-1]
    filename = "".join(c for c in filename if c.isprintable()).strip()
    suffix = os.path.splitext(filename)[1].lower()
    if suffix not in TYPES:
        raise HTTPException(415, "Supported: JPEG, PNG, HEIC, HEIF, AVIF, WebP, GIF, TIFF, MP4, MOV and M4V.")
    if captured_at and not normalize_date(captured_at):
        raise HTTPException(422, "Invalid capture date.")
    table = 'family_media' if family else 'media'
    lookup = 'sha256=?' if family else 'user_id=? AND sha256=?'
    lookup_values = (sha256,) if family else (user['id'], sha256)
    with connection() as db:
        existing = db.execute(f'SELECT * FROM {table} WHERE {lookup}', lookup_values).fetchone()
    if existing:
        if existing['deleted_at'] or existing['purging']:
            raise HTTPException(409, 'This item is in Recently Deleted. Restore it there before adding it again.')
        return {"duplicate": True, "media": media_json(existing, user['id'], family)}
    media_id = str(uuid.uuid4())
    destination = original_path(user["id"], media_id)
    committed = False
    try:
        async with receive_upload(request, user, media_id, sha256, 'family' if family else 'personal') as (temp, total):
            if total == 0:
                raise HTTPException(422, "Empty files are not photos or videos.")
            with connection() as db:
                db.execute("BEGIN IMMEDIATE")
                validate_session(db, user)
                existing = db.execute(f'SELECT * FROM {table} WHERE {lookup}', lookup_values).fetchone()
                if existing:
                    if existing['deleted_at'] or existing['purging']:
                        raise HTTPException(409, 'This item is in Recently Deleted. Restore it there before adding it again.')
                    return {"duplicate": True, "media": media_json(existing, user['id'], family)}
                validate_commit(db, user, media_id, total)
                destination.parent.mkdir(parents=True, exist_ok=True)
                temp.replace(destination)
                sync_directory(destination.parent)
                now = iso_now()
                db.execute(f"INSERT INTO {table} (id,user_id,sha256,filename,media_type,size,created_at,captured_at) VALUES (?,?,?,?,?,?,?,?)",
                           (media_id, user["id"], sha256, filename, TYPES[suffix], total, now, normalize_date(captured_at or "") or now))
                db.execute("DELETE FROM upload_reservations WHERE id=?", (media_id,))
                row = db.execute(f'SELECT * FROM {table} WHERE id=?', (media_id,)).fetchone()
            committed = True
            return {"duplicate": False, "media": media_json(row, user['id'], family)}
    finally:
        if not committed:
            discard_uncommitted(destination, table, media_id)


@app.post('/api/family/library/check')
def check_family_hashes(body: HashCheck, user: User):
    return check_hashes(body, user, family=True)


@app.post('/api/family/library/upload')
async def upload_family(request: Request, user: User, filename: str = Query(max_length=255),
                        sha256: str = Query(pattern=r'^[a-f0-9]{64}$'), captured_at: str | None = None):
    return await upload(request, user, filename, sha256, captured_at, family=True)


@app.get("/api/media")
def list_media(user: User, limit: int = Query(200, ge=1, le=500), offset: int = Query(0, ge=0),
               favorite: bool = False, album_id: str | None = None):
    clauses, values = ["m.deleted_at IS NULL", "m.purging=0"], []
    if album_id:
        album_access(album_id, user["id"])
        clauses.append("EXISTS(SELECT 1 FROM album_media a JOIN albums al ON al.id=a.album_id "
                       "LEFT JOIN album_members mb ON mb.album_id=al.id AND mb.user_id=? AND mb.status='active' "
                       "WHERE a.media_id=m.id AND a.album_id=? AND (al.user_id=? OR mb.user_id IS NOT NULL))")
        values.extend((user["id"], album_id, user["id"]))
    else:
        clauses.append("m.user_id=?")
        values.append(user["id"])
    if favorite:
        clauses.append("m.favorite=1 AND m.user_id=?")
        values.append(user["id"])
    with connection() as db:
        rows = db.execute("SELECT m.* FROM media m WHERE " + " AND ".join(clauses) +
                          " ORDER BY m.captured_at DESC,m.id DESC LIMIT ? OFFSET ?", (*values, limit + 1, offset)).fetchall()
    return {"items": [media_json(row, user["id"]) for row in rows[:limit]],
            "next_offset": offset + limit if len(rows) > limit else None}


@app.get("/api/media/{media_id}")
def get_media(media_id: str, user: User):
    return media_json(accessible_media(media_id, user["id"]), user["id"])


@app.patch("/api/media/{media_id}")
def favorite_media(media_id: str, body: Favorite, user: User):
    owned_media(media_id, user["id"])
    with connection() as db:
        db.execute("UPDATE media SET favorite=? WHERE id=? AND user_id=?", (body.favorite, media_id, user["id"]))
    return media_json(owned_media(media_id, user["id"]))


@app.get("/api/media/{media_id}/thumbnail")
def thumbnail(media_id: str, user: User, kind: str = Query("thumb", pattern="^(thumb|screen|display)$")):
    row = accessible_media(media_id, user["id"])
    path = preview_path(row["user_id"], media_id, kind)
    if kind == 'screen' and not path.is_file():
        path = make_screen_preview(row['user_id'], media_id)
    if not path.is_file():
        raise HTTPException(404, row["processing_error"] or "Preview is processing.")
    return FileResponse(path, media_type="image/jpeg")


@app.get("/api/media/{media_id}/original")
def original(media_id: str, user: User):
    row = accessible_media(media_id, user["id"])
    path = original_path(row["user_id"], media_id)
    if not path.is_file():
        raise HTTPException(503, "Original unavailable. Check the SSD connection.")
    return FileResponse(path, media_type=row["media_type"], filename=row["filename"], content_disposition_type="inline")


@app.post("/api/media/{media_id}/playback")
def playback(media_id: str, user: User):
    media = accessible_media(media_id, user["id"])
    if not media['media_type'].startswith('video/'):
        raise HTTPException(422, 'Choose a video to play.')
    optimized = False  # Native playback keeps the original HDR/color metadata.
    token = secrets.token_urlsafe(48)
    expires = int(time.time()) + 6 * 3600
    with connection() as db:
        tickets = 'family_playback_tickets' if media.get('family_item') else 'playback_tickets'
        db.execute(f'DELETE FROM {tickets} WHERE expires_at<=?', (int(time.time()),))
        db.execute(f'INSERT INTO {tickets} VALUES (?,?,?,?)', (token_hash(token), media_id, user['token_hash'], expires))
    # Scoped ticket for AVPlayer, never the user's long-lived login token in a URL.
    # Bind the rendition in the URL: byte-range requests must never switch files
    # when a streaming copy finishes while the original is already playing.
    return {"path": f"/api/playback/{token}/{'stream' if optimized else 'original'}", "expires_at": expires, "optimized": optimized}


@app.api_route("/api/playback/{ticket}", methods=["GET", "HEAD"])
def play_original(ticket: str):
    return play(ticket, 'original')


@app.api_route("/api/playback/{ticket}/{variant}", methods=["GET", "HEAD"])
def play_variant(ticket: str, variant: Literal['original', 'stream']):
    return play(ticket, variant)


def play(ticket, variant):
    now = int(time.time())
    with connection() as db:
        row = db.execute("SELECT m.* FROM playback_tickets t JOIN media m ON m.id=t.media_id "
                         "JOIN sessions s ON s.token_hash=t.session_hash JOIN users u ON u.id=s.user_id "
                         "WHERE t.token_hash=? AND t.expires_at>? AND s.expires_at>? AND u.disabled=0 AND "
                         + MEDIA_ACCESS_SQL.replace(":viewer", "s.user_id"),
                         (token_hash(ticket), now, now)).fetchone()
        if row is None:
            row = db.execute('SELECT m.* FROM family_playback_tickets t JOIN family_media m ON m.id=t.media_id '
                             'JOIN sessions s ON s.token_hash=t.session_hash JOIN users u ON u.id=s.user_id '
                             'WHERE t.token_hash=? AND t.expires_at>? AND s.expires_at>? AND u.disabled=0 '
                             'AND m.deleted_at IS NULL AND m.purging=0', (token_hash(ticket), now, now)).fetchone()
    if row is None:
        raise HTTPException(401, "Playback link expired. Reopen this video.")
    path = stream_path(row) if variant == 'stream' else original_path(row["user_id"], row["id"])
    if not path.is_file():
        raise HTTPException(503, "Original unavailable. Check the SSD connection.")
    return FileResponse(path, media_type='video/mp4' if variant == 'stream' else row["media_type"])


app.include_router(sharing_router)
app.include_router(family_router)
app.include_router(files_router)
app.include_router(trash_router)
app.include_router(family_library_router)
