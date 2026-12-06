"""Private folder tree. User-controlled names are never used as storage paths."""
import mimetypes
import sqlite3
import unicodedata
import uuid
from contextlib import suppress
from pathlib import PurePath
from typing import Annotated, Literal
from fastapi import APIRouter, Depends, HTTPException, Query, Request
from fastapi.responses import FileResponse
from pydantic import BaseModel, Field
from .db import connection, file_path
from .processing import iso_now
from .security import current_user
from .storage import discard_uncommitted, receive_upload, sync_directory, validate_commit, validate_session
from .file_previews import thumbnail, preview_path

User = Annotated[dict, Depends(current_user)]
router = APIRouter(prefix='/api/files')


def name_value(name):
    name = unicodedata.normalize('NFC', name.strip())
    if not name or name in ('.', '..') or len(name.encode('utf-8')) > 255 or any(c in name for c in '/\\') or any(ord(c) < 32 for c in name):
        raise HTTPException(422, 'Choose a name of at most 255 UTF-8 bytes without slashes or control characters.')
    return name


def entry_json(row):
    return {key: bool(row[key]) if key == 'is_folder' else row[key] for key in
            ('id', 'parent_id', 'name', 'is_folder', 'size', 'media_type', 'created_at', 'updated_at', 'color', 'sha256')} | {
                'child_count': row['child_count'] if 'child_count' in row.keys() else None}


def entry(db, identifier, user_id):
    row = db.execute('SELECT * FROM file_entries WHERE id=? AND user_id=? AND deleting=0', (identifier, user_id)).fetchone()
    if row is None:
        raise HTTPException(404, 'File or folder not found.')
    return row


def parent(db, identifier, user_id):
    if identifier is None:
        return
    if not entry(db, identifier, user_id)['is_folder']:
        raise HTTPException(422, 'Destination must be a folder.')


def receipt(db, user_id, client_id, sha256):
    row = db.execute('SELECT * FROM file_upload_receipts WHERE user_id=? AND client_id=?', (user_id, client_id)).fetchone()
    if row:
        if row['sha256'] != sha256:
            raise HTTPException(409, 'This upload identifier was already used for a different file.')
        file = db.execute('SELECT * FROM file_entries WHERE id=? AND user_id=? AND deleting=0', (row['file_id'], user_id)).fetchone()
        if file is None:
            raise HTTPException(410, 'This upload already finished and its file was later deleted.')
        return file


class FolderInput(BaseModel):
    name: str = Field(min_length=1, max_length=255)
    parent_id: str | None = None


class EntryChange(BaseModel):
    name: str | None = Field(default=None, min_length=1, max_length=255)
    parent_id: str | None = None
    move: bool = False  # Explicitly distinguishes moving to root from an omitted parent.
    color: Literal['red', 'orange', 'yellow', 'green', 'blue', 'purple', 'pink', 'gray'] | None = None
    set_color: bool = False


@router.get('')
def listing(user: User, parent_id: str | None = None, offset: int = Query(0, ge=0), limit: int = Query(200, ge=1, le=500)):
    with connection() as db:
        db.execute('BEGIN')
        parent(db, parent_id, user['id'])
        rows = db.execute('SELECT f.*,(SELECT COUNT(*) FROM file_entries child WHERE child.parent_id=f.id AND child.deleting=0) child_count '
                          'FROM file_entries f WHERE f.user_id=? AND f.parent_id IS ? AND f.deleting=0 '
                          'ORDER BY f.is_folder DESC,f.name COLLATE NOCASE,f.id LIMIT ? OFFSET ?',
                          (user['id'], parent_id, limit + 1, offset)).fetchall()
        return {"items": [entry_json(row) for row in rows[:limit]], "next_offset": offset + limit if len(rows) > limit else None}


@router.post('/folders', status_code=201)
def create_folder(body: FolderInput, user: User):
    name, identifier, now = name_value(body.name), str(uuid.uuid4()), iso_now()
    try:
        with connection() as db:
            db.execute('BEGIN IMMEDIATE')
            validate_session(db, user)
            parent(db, body.parent_id, user['id'])
            db.execute('INSERT INTO file_entries(id,user_id,parent_id,name,is_folder,created_at,updated_at) VALUES (?,?,?,?,1,?,?)',
                       (identifier, user['id'], body.parent_id, name, now, now))
            return entry_json(entry(db, identifier, user['id']))
    except sqlite3.IntegrityError:
        raise HTTPException(409, 'This folder already contains an item with that name.')


@router.post('/upload')
async def upload_file(request: Request, user: User, filename: str = Query(min_length=1, max_length=255),
                      sha256: str = Query(pattern=r'^[a-f0-9]{64}$'), client_id: str = Query(pattern=r'^[A-Fa-f0-9-]{36}$'),
                      parent_id: str | None = None):
    try:
        client_id = str(uuid.UUID(client_id))
    except ValueError:
        raise HTTPException(422, 'Invalid upload identifier.')
    name = name_value(filename)
    with connection() as db:
        db.execute('BEGIN IMMEDIATE')
        validate_session(db, user)
        previous = receipt(db, user['id'], client_id, sha256)
        if previous:
            return {"duplicate": True, "file": entry_json(previous)}
        parent(db, parent_id, user['id'])
        same = db.execute('SELECT * FROM file_entries WHERE user_id=? AND parent_id IS ? AND name=? COLLATE NOCASE '
                          'AND sha256=? AND is_folder=0 AND deleting=0', (user['id'], parent_id, name, sha256)).fetchone()
        if same:
            db.execute('INSERT OR IGNORE INTO file_upload_receipts VALUES (?,?,?,?)', (user['id'], client_id, same['id'], sha256))
            return {"duplicate": True, "file": entry_json(same)}
    identifier = str(uuid.uuid4())
    destination = file_path(user['id'], identifier)
    committed = False
    try:
        async with receive_upload(request, user, identifier, sha256) as (temp, total):
            with connection() as db:
                db.execute('BEGIN IMMEDIATE')
                validate_session(db, user)
                previous = receipt(db, user['id'], client_id, sha256)
                if previous:
                    return {"duplicate": True, "file": entry_json(previous)}
                parent(db, parent_id, user['id'])
                same = db.execute('SELECT * FROM file_entries WHERE user_id=? AND parent_id IS ? AND name=? COLLATE NOCASE '
                                  'AND sha256=? AND is_folder=0 AND deleting=0', (user['id'], parent_id, name, sha256)).fetchone()
                if same:
                    db.execute('INSERT INTO file_upload_receipts VALUES (?,?,?,?)', (user['id'], client_id, same['id'], sha256))
                    return {"duplicate": True, "file": entry_json(same)}
                validate_commit(db, user, identifier, total)
                original_name, counter = name, 1
                while db.execute('SELECT 1 FROM file_entries WHERE user_id=? AND parent_id IS ? AND name=? COLLATE NOCASE', (user['id'], parent_id, name)).fetchone():
                    counter += 1
                    suffix = PurePath(original_name).suffix
                    stem = original_name[:-len(suffix)] if suffix else original_name
                    name = name_value(f'{stem[:100]} ({counter}){suffix[:30]}')
                    if counter > 10000:
                        raise HTTPException(409, 'Too many files with the same name.')
                destination.parent.mkdir(parents=True, exist_ok=True)
                temp.replace(destination)
                sync_directory(destination.parent)
                now = iso_now()
                media_type = mimetypes.guess_type(name)[0] or 'application/octet-stream'
                db.execute('INSERT INTO file_entries(id,user_id,parent_id,name,sha256,size,media_type,created_at,updated_at) VALUES (?,?,?,?,?,?,?,?,?)',
                           (identifier, user['id'], parent_id, name, sha256, total, media_type, now, now))
                db.execute('INSERT INTO file_upload_receipts VALUES (?,?,?,?)', (user['id'], client_id, identifier, sha256))
                db.execute('DELETE FROM upload_reservations WHERE id=?', (identifier,))
                result = entry_json(entry(db, identifier, user['id']))
            committed = True
            return {"duplicate": False, "file": result}
    finally:
        if not committed:
            discard_uncommitted(destination, "file_entries", identifier)


@router.patch('/{identifier}')
def change_entry(identifier: str, body: EntryChange, user: User):
    try:
        with connection() as db:
            db.execute('BEGIN IMMEDIATE')
            validate_session(db, user)
            row = entry(db, identifier, user['id'])
            destination = body.parent_id if body.move else row['parent_id']
            parent(db, destination, user['id'])
            if row['is_folder'] and destination is not None:
                cycle = db.execute('WITH RECURSIVE tree(id) AS (SELECT id FROM file_entries WHERE id=? AND user_id=? '
                                   'UNION SELECT f.id FROM file_entries f JOIN tree t ON f.parent_id=t.id WHERE f.user_id=?) '
                                   'SELECT 1 FROM tree WHERE id=?', (identifier, user['id'], user['id'], destination)).fetchone()
                if cycle:
                    raise HTTPException(422, 'A folder cannot be moved inside itself or one of its subfolders.')
            name = row['name'] if body.name is None else name_value(body.name)
            color = body.color if body.set_color else row['color']
            db.execute('UPDATE file_entries SET name=?,parent_id=?,color=?,updated_at=? WHERE id=? AND user_id=?',
                       (name, destination, color, iso_now(), identifier, user['id']))
            return entry_json(entry(db, identifier, user['id']))
    except sqlite3.IntegrityError:
        raise HTTPException(409, 'The destination already contains an item with that name.')


@router.get('/{identifier}/thumbnail')
def file_thumbnail(identifier: str, user: User):
    with connection() as db:
        row = dict(entry(db, identifier, user['id']))
    if row['is_folder']:
        raise HTTPException(415, 'Folders have no file preview.')
    return FileResponse(thumbnail(row), media_type='image/jpeg')


@router.get('/{identifier}/download')
def download(identifier: str, user: User):
    with connection() as db:
        row = entry(db, identifier, user['id'])
    if row['is_folder']:
        raise HTTPException(422, 'Open the folder to download its files.')
    path = file_path(user['id'], identifier)
    if not path.is_file():
        raise HTTPException(503, 'File unavailable. Check the library drive connection.')
    return FileResponse(path, media_type=row['media_type'], filename=row['name'], content_disposition_type='attachment')


def finish_deletion(row):
    path = file_path(row['user_id'], row['id'])
    path.unlink(missing_ok=True)
    with suppress(OSError):
        preview_path(row).unlink(missing_ok=True)
        preview_path(row).with_suffix('.unavailable').unlink(missing_ok=True)
    if path.parent.is_dir():
        sync_directory(path.parent)
    with connection() as db:
        db.execute('DELETE FROM file_entries WHERE id=? AND user_id=? AND deleting=1', (row['id'], row['user_id']))


def recover_deletions():
    with connection() as db:
        rows = db.execute('SELECT * FROM file_entries WHERE deleting=1').fetchall()
    for row in rows:
        with suppress(OSError):
            finish_deletion(row)


@router.delete('/{identifier}', status_code=204)
def delete_entry(identifier: str, user: User):
    with connection() as db:
        db.execute('BEGIN IMMEDIATE')
        validate_session(db, user)
        row = entry(db, identifier, user['id'])
        if row['is_folder']:
            if db.execute('SELECT 1 FROM file_entries WHERE parent_id=?', (identifier,)).fetchone():
                raise HTTPException(409, 'This folder is not empty. Move or delete its contents first.')
            db.execute('DELETE FROM file_entries WHERE id=? AND user_id=?', (identifier, user['id']))
            return
        db.execute('UPDATE file_entries SET deleting=1 WHERE id=? AND user_id=?', (identifier, user['id']))
    try:
        finish_deletion(row)
    except OSError:
        raise HTTPException(503, 'Deletion is pending. Reconnect the library drive; the server will finish it after restart.')
