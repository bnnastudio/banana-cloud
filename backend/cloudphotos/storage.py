"""One combined quota for photo originals and Files, including in-flight uploads."""
import shutil
import time
from fastapi import HTTPException
from .config import settings
from .db import connection

DEFAULT_QUOTA = 200_000_000_000  # Decimal GB, matching the iOS storage display.


def used_bytes(db, user_id):
    return db.execute("SELECT COALESCE((SELECT SUM(size) FROM media WHERE user_id=?),0)+"
                      "COALESCE((SELECT SUM(size) FROM file_entries WHERE user_id=?),0)", (user_id, user_id)).fetchone()[0]


def validate_session(db, user, admin=False):
    row = db.execute("SELECT u.* FROM users u JOIN sessions s ON s.user_id=u.id WHERE u.id=? "
                     "AND u.disabled=0 AND s.token_hash=? AND s.expires_at>?",
                     (user['id'], user['token_hash'], int(time.time()))).fetchone()
    if row is None:
        raise HTTPException(401, "Your account or session is no longer active.")
    if admin and not row['is_admin']:
        raise HTTPException(403, "Family administrator access required.")
    return row


def reserved_bytes(db, user_id):
    return db.execute("SELECT COALESCE(SUM(bytes),0) FROM upload_reservations WHERE user_id=? AND library='personal'", (user_id,)).fetchone()[0]


def shared_library_storage(db):
    quota = db.execute('SELECT quota_bytes FROM family_library_settings WHERE id=1').fetchone()[0]
    used = db.execute('SELECT COALESCE(SUM(size),0) FROM family_media').fetchone()[0]
    reserved = db.execute("SELECT COALESCE(SUM(bytes),0) FROM upload_reservations WHERE library='family'").fetchone()[0]
    trash = db.execute('SELECT COUNT(*),COALESCE(SUM(size),0) FROM family_media WHERE deleted_at IS NOT NULL').fetchone()
    return {'quota_bytes': quota, 'used_bytes': used, 'reserved_bytes': reserved,
            'remaining_bytes': max(0, quota-used-reserved), 'trash_count': trash[0], 'trash_bytes': trash[1]}


def check_upload_quota(db, user, length, library):
    account = validate_session(db, user)
    if library == 'family':
        storage = shared_library_storage(db)
        if storage['used_bytes'] + storage['reserved_bytes'] + length > storage['quota_bytes']:
            raise HTTPException(413, 'The Family library allowance is full or has not been allocated. Ask an administrator to allocate Family storage.')
    elif used_bytes(db, user['id']) + reserved_bytes(db, user['id']) + length > account['quota_bytes']:
        raise HTTPException(413, "Your storage allowance is full. Ask your family administrator for more space.")


def storage_json(db, user_id):
    row = db.execute("SELECT quota_bytes,is_admin FROM users WHERE id=?", (user_id,)).fetchone()
    used, reserved = used_bytes(db, user_id), reserved_bytes(db, user_id)
    files = db.execute("SELECT COUNT(*) count,COALESCE(SUM(size),0) bytes FROM file_entries WHERE user_id=? AND is_folder=0", (user_id,)).fetchone()
    return {"quota_bytes": row['quota_bytes'], "used_bytes": used, "reserved_bytes": reserved,
            "remaining_bytes": max(0, row['quota_bytes'] - used - reserved), "is_admin": bool(row['is_admin']),
            "file_count": files['count'], "file_bytes": files['bytes']}


def expected_length(request):
    try:
        length = int(request.headers['content-length'])
    except (ValueError, KeyError):
        raise HTTPException(411, "A fixed Content-Length is required for uploads.")
    if length < 0 or length > settings.max_upload_bytes:
        raise HTTPException(413, "File exceeds the per-file upload limit.")
    return length


def reserve_upload(user, upload_id, length, library='personal'):
    if settings.require_volume_marker and not (settings.data / '.cloudphotos-volume').is_file():
        raise HTTPException(503, "Library drive unavailable.")
    with connection() as db:
        db.execute('BEGIN IMMEDIATE')
        check_upload_quota(db, user, length, library)
        outstanding = db.execute('SELECT COALESCE(SUM(MAX(0,bytes-written)),0) FROM upload_reservations').fetchone()[0]
        if shutil.disk_usage(settings.data).free - outstanding - length < settings.reserve_bytes:
            raise HTTPException(507, "The library drive has insufficient free space.")
        db.execute('INSERT INTO upload_reservations(id,user_id,bytes,library) VALUES (?,?,?,?)', (upload_id, user['id'], length, library))


def record_written(upload_id, total):
    with connection() as db:
        db.execute('UPDATE upload_reservations SET written=? WHERE id=?', (total, upload_id))


def validate_commit(db, user, upload_id, size):
    validate_session(db, user)
    reservation = db.execute('SELECT bytes,library FROM upload_reservations WHERE id=? AND user_id=?', (upload_id, user['id'])).fetchone()
    if reservation is None or size != reservation['bytes']:
        raise HTTPException(400, "Upload size differs from the declared file size.")
    check_upload_quota(db, user, 0, reservation['library'])


def release_upload(upload_id):
    with connection() as db:
        db.execute('DELETE FROM upload_reservations WHERE id=?', (upload_id,))


def family_pool(db):
    rows = db.execute('SELECT id,quota_bytes,disabled FROM users').fetchall()
    used = sum(used_bytes(db, row['id']) for row in rows)
    allocated = sum(used_bytes(db, row['id']) if row['disabled'] else max(used_bytes(db, row['id']), row['quota_bytes']) for row in rows)
    shared = shared_library_storage(db)
    used += shared['used_bytes']
    allocated += max(shared['used_bytes'], shared['quota_bytes'])
    disk = shutil.disk_usage(settings.data)
    incoming = db.execute('SELECT COALESCE(SUM(written),0) FROM upload_reservations').fetchone()[0]
    return {"capacity_bytes": max(0, disk.free + used + incoming - settings.reserve_bytes), "allocated_bytes": allocated,
            "used_bytes": used, "disk_free_bytes": disk.free, "disk_total_bytes": disk.total,
            "default_quota_bytes": DEFAULT_QUOTA, "shared_library": shared}


def check_allocation(db, new_quota, existing=None, disabled=False):
    pool = family_pool(db)
    used = used_bytes(db, existing['id']) if existing else 0
    before = (used if existing['disabled'] else max(used, existing['quota_bytes'])) if existing else 0
    after = used if disabled else max(used, new_quota)
    if after > before and pool['allocated_bytes'] - before + after > pool['capacity_bytes']:
        raise HTTPException(409, "This allocation exceeds available family storage. Reduce another allocation or choose a smaller allowance.")

# One process owns both upload types and startup cleanup.
import asyncio
import errno
import hashlib
import os
from contextlib import asynccontextmanager, suppress
import anyio

UPLOAD_SLOTS = asyncio.Semaphore(2)


def sync_directory(path):
    descriptor = os.open(path, os.O_RDONLY | getattr(os, 'O_DIRECTORY', 0))
    try:
        os.fsync(descriptor)
    finally:
        os.close(descriptor)


def discard_uncommitted(path, table, identifier):
    # A commit can succeed immediately before a cancellation/error is delivered.
    # If the database cannot be read, preserve the bytes for recovery.
    if table not in ('media', 'file_entries', 'family_media'):
        return
    with suppress(Exception):
        with connection() as db:
            exists = db.execute(f'SELECT 1 FROM {table} WHERE id=?', (identifier,)).fetchone()
        if exists is None:
            path.unlink(missing_ok=True)


@asynccontextmanager
async def receive_upload(request, user, identifier, sha256, library='personal'):
    length = expected_length(request)
    temp = settings.data / 'incoming' / (identifier + '.part')
    async with UPLOAD_SLOTS:
        reserved = False
        try:
            reserve_upload(user, identifier, length, library)
            reserved = True
            total = recorded = 0
            digest = hashlib.sha256()
            async with await anyio.open_file(temp, 'xb') as output:
                async for chunk in request.stream():
                    total += len(chunk)
                    if total > length:
                        raise HTTPException(400, 'Upload exceeds its declared size.')
                    if shutil.disk_usage(settings.data).free - len(chunk) < settings.reserve_bytes:
                        raise HTTPException(507, 'The library drive is full.')
                    digest.update(chunk)
                    await output.write(chunk)
                    if total - recorded >= 8 * 1024**2:
                        record_written(identifier, total)
                        recorded = total
                await output.flush()
                await anyio.to_thread.run_sync(os.fsync, output.wrapped.fileno())
            record_written(identifier, total)
            if total != length or digest.hexdigest() != sha256:
                raise HTTPException(422, 'File size or checksum mismatch. Please upload the file again.')
            yield temp, total
        except OSError as error:
            if error.errno == errno.ENOSPC:
                raise HTTPException(507, 'The library drive is full.') from error
            if error.errno in (errno.EROFS, errno.ENODEV, errno.ENOENT, errno.EIO):
                raise HTTPException(503, 'Storage unavailable. Check the drive connection and permissions.') from error
            raise
        finally:
            with suppress(OSError):
                temp.unlink(missing_ok=True)
            if reserved:
                release_upload(identifier)
