"""One shared household library with an administrator-allocated storage budget."""
import asyncio
import shutil
import uuid
from contextlib import nullcontext
from typing import Annotated
from fastapi import APIRouter, Depends, HTTPException, Query
from pydantic import BaseModel, Field
from .config import settings
from .db import connection, original_path
from .processing import iso_now
from .security import current_user
from .storage import (shared_library_storage, family_pool, validate_session, reserve_upload,
                      validate_commit, release_upload, discard_uncommitted, sync_directory, UPLOAD_SLOTS)

User = Annotated[dict, Depends(current_user)]
router = APIRouter(prefix='/api/family/library')


def family_json(row, viewer, database=None):
    with (nullcontext(database) if database is not None else connection()) as db:
        item = dict(row)
        account = db.execute('SELECT is_admin FROM users WHERE id=?', (viewer,)).fetchone()
        item['favorite'] = db.execute('SELECT 1 FROM family_favorites WHERE user_id=? AND media_id=?', (viewer, item['id'])).fetchone() is not None
        item['is_owner'] = item['user_id'] == viewer
        item['can_remove'] = item['is_owner'] or bool(account and account[0])
        item['family_item'] = True
        item.pop('user_id', None)
        return item


@router.get('')
def listing(user: User, limit: int = Query(200, ge=1, le=500), offset: int = Query(0, ge=0)):
    with connection() as db:
        rows = db.execute('SELECT * FROM family_media WHERE deleted_at IS NULL AND purging=0 ORDER BY captured_at DESC,id DESC LIMIT ? OFFSET ?', (limit + 1, offset)).fetchall()
        return {'items': [family_json(row, user['id'], db) for row in rows[:limit]],
                'next_offset': offset + limit if len(rows) > limit else None,
                'storage': shared_library_storage(db)}


@router.get('/storage')
def storage(user: User):
    with connection() as db:
        return shared_library_storage(db)


class Allocation(BaseModel):
    quota_bytes: int = Field(ge=0, le=1_000_000_000_000_000)


@router.patch('/storage')
def allocate(body: Allocation, user: User):
    with connection() as db:
        db.execute('BEGIN IMMEDIATE'); validate_session(db, user, admin=True)
        old = shared_library_storage(db); pool = family_pool(db)
        before = max(old['used_bytes'], old['quota_bytes'])
        after = max(old['used_bytes'] + old['reserved_bytes'], body.quota_bytes)
        if after > before and pool['allocated_bytes'] - before + after > pool['capacity_bytes']:
            raise HTTPException(409, 'This Family allowance exceeds unallocated drive capacity. Reduce another allocation or choose a smaller allowance.')
        db.execute('UPDATE family_library_settings SET quota_bytes=? WHERE id=1', (body.quota_bytes,))
        return shared_library_storage(db)


class Favorite(BaseModel):
    favorite: bool


@router.patch('/media/{identifier}')
def favorite(identifier: str, body: Favorite, user: User):
    with connection() as db:
        db.execute('BEGIN IMMEDIATE'); validate_session(db, user)
        row = db.execute('SELECT * FROM family_media WHERE id=? AND deleted_at IS NULL AND purging=0', (identifier,)).fetchone()
        if row is None:
            raise HTTPException(404, 'Family photo or video not found.')
        if body.favorite:
            db.execute('INSERT OR IGNORE INTO family_favorites VALUES (?,?)', (user['id'], identifier))
        else:
            db.execute('DELETE FROM family_favorites WHERE user_id=? AND media_id=?', (user['id'], identifier))
        return family_json(row, user['id'], db)


class CopyOriginal(BaseModel):
    source_id: str


@router.post('/copy')
async def copy_original(body: CopyOriginal, user: User):
    # Copy only the caller's own original; a shared-album grant cannot re-share it.
    with connection() as db:
        validate_session(db, user)
        source = db.execute('SELECT * FROM media WHERE id=? AND user_id=? AND deleted_at IS NULL AND purging=0', (body.source_id, user['id'])).fetchone()
        if source is None:
            raise HTTPException(404, 'Choose a photo or video from your personal library.')
        source = dict(source)
        existing = db.execute('SELECT * FROM family_media WHERE sha256=?', (source['sha256'],)).fetchone()
        if existing:
            if existing['deleted_at'] or existing['purging']:
                raise HTTPException(409, 'This item is in Family Recently Deleted. Restore it before adding it again.')
            return {'duplicate': True, 'media': family_json(existing, user['id'], db)}
    identifier = str(uuid.uuid4())
    destination = original_path(user['id'], identifier)
    temporary = settings.data / 'incoming' / (identifier + '.part')
    reserved = committed = False
    async with UPLOAD_SLOTS:
        try:
            reserve_upload(user, identifier, source['size'], 'family'); reserved = True
            task = asyncio.create_task(asyncio.to_thread(shutil.copyfile, original_path(user['id'], source['id']), temporary))
            try:
                await asyncio.shield(task)
            except asyncio.CancelledError:
                await task
                raise
            if temporary.stat().st_size != source['size']:
                raise HTTPException(503, 'The original could not be copied completely.')
            with temporary.open('rb') as handle:
                import os
                os.fsync(handle.fileno())
            with connection() as db:
                db.execute('BEGIN IMMEDIATE'); validate_session(db, user)
                if not db.execute('SELECT 1 FROM media WHERE id=? AND user_id=? AND deleted_at IS NULL AND purging=0', (source['id'], user['id'])).fetchone():
                    raise HTTPException(409, 'The personal original changed while it was being copied.')
                existing = db.execute('SELECT * FROM family_media WHERE sha256=?', (source['sha256'],)).fetchone()
                if existing:
                    if existing['deleted_at'] or existing['purging']:
                        raise HTTPException(409, 'This item is in Family Recently Deleted.')
                    return {'duplicate': True, 'media': family_json(existing, user['id'], db)}
                validate_commit(db, user, identifier, source['size'])
                destination.parent.mkdir(parents=True, exist_ok=True)
                temporary.replace(destination); sync_directory(destination.parent)
                db.execute('INSERT INTO family_media(id,user_id,sha256,filename,media_type,size,created_at,captured_at) VALUES (?,?,?,?,?,?,?,?)',
                           (identifier, user['id'], source['sha256'], source['filename'], source['media_type'], source['size'], iso_now(), source['captured_at']))
                db.execute('DELETE FROM upload_reservations WHERE id=?', (identifier,))
                row = db.execute('SELECT * FROM family_media WHERE id=?', (identifier,)).fetchone()
                result = family_json(row, user['id'], db)
            committed = True
            return {'duplicate': False, 'media': result}
        except OSError as error:
            raise HTTPException(503, 'The original could not be copied. Check the drive connection and free space.') from error
        finally:
            temporary.unlink(missing_ok=True)
            if reserved: release_upload(identifier)
            if not committed: discard_uncommitted(destination, 'family_media', identifier)
