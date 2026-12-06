"""Owner-scoped Recently Deleted. No original is removed by a move-to-trash action."""
import asyncio
import logging
import uuid
from datetime import datetime, timedelta, timezone
from typing import Annotated
from fastapi.responses import FileResponse
from fastapi import APIRouter, Depends, HTTPException, Query
from pydantic import BaseModel, Field
from .config import settings
from .db import connection, original_path, preview_path
from .security import current_user
from .storage import validate_session

User = Annotated[dict, Depends(current_user)]
router = APIRouter(prefix='/api')


def timestamp(date=None):
    return (date or datetime.now(timezone.utc)).replace(microsecond=0).isoformat().replace('+00:00', 'Z')


class MediaSelection(BaseModel):
    media_ids: list[str] = Field(min_length=1, max_length=500)


def owned(db, identifiers, user_id, family=False, admin=False):
    table = "family_media" if family else "media"
    result = []
    for identifier in dict.fromkeys(identifiers):
        row = db.execute(f'SELECT * FROM {table} WHERE id=?' + ('' if family and admin else ' AND user_id=?'), (identifier,) if family and admin else (identifier, user_id)).fetchone()
        if row is None:
            raise HTTPException(404, 'Photo or video not found in your library.')
        result.append(dict(row))
    return result


@router.post('/media/trash')
def move_to_trash(body: MediaSelection, user: User, family: bool = False):
    table = "family_media" if family else "media"
    with connection() as db:
        db.execute('BEGIN IMMEDIATE'); account = validate_session(db, user)
        rows = owned(db, body.media_ids, user['id'], family, account['is_admin'])
        for row in rows:
            if row['purging']:
                raise HTTPException(409, 'This item is being permanently deleted.')
            db.execute(f'UPDATE {table} SET deleted_at=COALESCE(deleted_at,?) WHERE id=?', (timestamp(), row['id']))
            if not family: db.execute("UPDATE video_stream_jobs SET state='paused' WHERE media_id=?", (row['id'],))
    return {'media_ids': [r['id'] for r in rows]}


@router.get('/trash')
def listing(user: User, offset: int = Query(0, ge=0), limit: int = Query(200, ge=1, le=500), family: bool = False):
    table = "family_media" if family else "media"
    with connection() as db:
        condition = '1=1' if family and user['is_admin'] else 'user_id=?'
        values = () if family and user['is_admin'] else (user['id'],)
        rows = db.execute(f'SELECT * FROM {table} WHERE {condition} AND deleted_at IS NOT NULL AND purging=0 ORDER BY deleted_at DESC,id LIMIT ? OFFSET ?', (*values, limit + 1, offset)).fetchall()
    items = []
    for row in rows[:limit]:
        media = dict(row); media.pop('user_id', None)
        if family:
            from .family_library import family_json
            media = family_json(row, user['id'])
        media['favorite'] = bool(media['favorite'])
        if not family: media['is_owner'] = True
        expires = datetime.fromisoformat(row['deleted_at'].replace('Z', '+00:00')) + timedelta(days=30)
        items.append({'media': media, 'deleted_at': row['deleted_at'], 'expires_at': timestamp(expires)})
    return {'items': items, 'next_offset': offset + limit if len(rows) > limit else None}


@router.get('/trash/{identifier}/thumbnail')
def thumbnail(identifier: str, user: User, family: bool = False):
    with connection() as db:
        row = owned(db, [identifier], user['id'], family, user['is_admin'])[0]
    if not row['deleted_at'] or row['purging']:
        raise HTTPException(404, 'Item not found in Recently Deleted.')
    path = preview_path(row['user_id'], row['id'])
    if not path.is_file():
        raise HTTPException(404, 'Preview unavailable.')
    return FileResponse(path, media_type='image/jpeg')


@router.post('/trash/restore')
def restore(body: MediaSelection, user: User, family: bool = False):
    table = "family_media" if family else "media"
    with connection() as db:
        db.execute('BEGIN IMMEDIATE'); account = validate_session(db, user)
        rows = owned(db, body.media_ids, user['id'], family, account['is_admin'])
        for row in rows:
            if row['purging']:
                raise HTTPException(409, 'This item is being permanently deleted.')
            if not original_path(row['user_id'], row['id']).is_file():
                raise HTTPException(503, 'Original unavailable. Check the library drive.')
            db.execute(f'UPDATE {table} SET deleted_at=NULL WHERE id=?', (row['id'],))
            if not family: db.execute("UPDATE video_stream_jobs SET state='pending' WHERE media_id=? AND state='paused'", (row['id'],))
    return {'media_ids': [r['id'] for r in rows]}


def finish_purge(row, family=False):
    table = "family_media" if family else "media"
    # Only UUID-derived app paths may be touched; user filenames are never paths.
    uuid.UUID(row['id']); uuid.UUID(row['user_id'])
    if settings.require_volume_marker and not (settings.data / '.cloudphotos-volume').is_file():
        raise OSError('Library drive unavailable.')
    original_path(row['user_id'], row['id']).unlink(missing_ok=True)
    for kind in ('thumb', 'screen', 'display'):
        preview_path(row['user_id'], row['id'], kind).unlink(missing_ok=True)
    for suffix in ('.mp4', '.partial.mp4'):
        (settings.data / 'streams' / row['user_id'] / (row['id'] + suffix)).unlink(missing_ok=True)
    with connection() as db:
        db.execute(f'DELETE FROM {table} WHERE id=? AND user_id=? AND purging=1', (row['id'], row['user_id']))


@router.post('/trash/purge')
def purge(body: MediaSelection, user: User, family: bool = False):
    table = "family_media" if family else "media"
    with connection() as db:
        db.execute('BEGIN IMMEDIATE'); account = validate_session(db, user)
        rows = owned(db, body.media_ids, user['id'], family, account['is_admin'])
        if any(not row['deleted_at'] for row in rows):
            raise HTTPException(409, 'Move an item to Recently Deleted before deleting it permanently.')
        for row in rows:
            db.execute(f'UPDATE {table} SET purging=1 WHERE id=?', (row['id'],))
    for row in rows:
        try:
            finish_purge(row, family)
        except OSError:
            raise HTTPException(503, 'Deletion is pending. Reconnect the library drive to finish it.')
    return {'media_ids': [r['id'] for r in rows]}


def expire_one():
    cutoff = timestamp(datetime.now(timezone.utc) - timedelta(days=30))
    with connection() as db:
        db.execute('BEGIN IMMEDIATE')
        candidates = [(db.execute(f'SELECT * FROM {table} WHERE purging=1 OR deleted_at<=? ORDER BY deleted_at LIMIT 1', (cutoff,)).fetchone(), table) for table in ('media', 'family_media')]
        choices = [(row, table) for row, table in candidates if row is not None]
        if not choices:
            return False
        row, table = min(choices, key=lambda pair: pair[0]['deleted_at'] or '')
        db.execute(f'UPDATE {table} SET purging=1 WHERE id=?', (row['id'],))
    try:
        finish_purge(dict(row), table == 'family_media')
    except OSError:
        return False
    return True


async def expiration_loop():
    while True:
        try:
            removed = await asyncio.to_thread(expire_one)
        except Exception:
            logging.getLogger(__name__).exception('Recently Deleted cleanup will retry.')
            removed = False
        await asyncio.sleep(1 if removed else 60)
