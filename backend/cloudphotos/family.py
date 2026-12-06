"""Family account administration; no access to another person's library contents."""
import re
import sqlite3
import uuid
from typing import Annotated
from fastapi import APIRouter, Depends, HTTPException
from pydantic import BaseModel, Field
from .db import connection
from .processing import iso_now
from .security import current_user, passwords, password_slots
from .storage import DEFAULT_QUOTA, check_allocation, family_pool, storage_json, validate_session

User = Annotated[dict, Depends(current_user)]
router = APIRouter(prefix='/api/family')


class NewUser(BaseModel):
    email: str = Field(min_length=3, max_length=254)
    password: str = Field(min_length=12, max_length=1024)
    quota_bytes: int = Field(default=DEFAULT_QUOTA, ge=0, le=1_000_000_000_000_000)
    is_admin: bool = False


class UserChange(BaseModel):
    quota_bytes: int | None = Field(default=None, ge=0, le=1_000_000_000_000_000)
    is_admin: bool | None = None
    disabled: bool | None = None


class PasswordChange(BaseModel):
    password: str = Field(min_length=12, max_length=1024)


def require_admin(user):
    with connection() as db:
        validate_session(db, user, admin=True)


def account_json(db, row):
    return {"id": row['id'], "email": row['email'], "created_at": row['created_at'],
            "disabled": bool(row['disabled']), **storage_json(db, row['id'])}


def withdraw_sharing(db, user_id):
    db.execute('DELETE FROM album_media WHERE album_id IN (SELECT id FROM albums WHERE user_id=?) '
               'AND media_id IN (SELECT id FROM media WHERE user_id<>?)', (user_id, user_id))
    db.execute('DELETE FROM album_media WHERE media_id IN (SELECT id FROM media WHERE user_id=?) '
               'AND album_id IN (SELECT id FROM albums WHERE user_id<>?)', (user_id, user_id))
    db.execute('DELETE FROM album_members WHERE user_id=? OR album_id IN (SELECT id FROM albums WHERE user_id=?)', (user_id, user_id))


@router.get('')
def family(user: User):
    with connection() as db:
        db.execute('BEGIN')
        validate_session(db, user, admin=True)
        rows = db.execute('SELECT * FROM users ORDER BY disabled,email COLLATE NOCASE').fetchall()
        return {**family_pool(db), "users": [account_json(db, row) for row in rows]}


@router.post('/users', status_code=201)
def add_user(body: NewUser, user: User):
    require_admin(user)
    email = body.email.strip().lower()
    if not re.fullmatch(r'[^\s@]+@[^\s@]+\.[^\s@]+', email):
        raise HTTPException(422, 'Enter a valid email address.')
    with password_slots:
        encoded = passwords.hash(body.password)
    try:
        with connection() as db:
            db.execute('BEGIN IMMEDIATE')
            validate_session(db, user, admin=True)
            check_allocation(db, body.quota_bytes)
            identifier = str(uuid.uuid4())
            db.execute('INSERT INTO users(id,email,password_hash,created_at,quota_bytes,is_admin) VALUES (?,?,?,?,?,?)',
                       (identifier, email, encoded, iso_now(), body.quota_bytes, body.is_admin))
            return account_json(db, db.execute('SELECT * FROM users WHERE id=?', (identifier,)).fetchone())
    except sqlite3.IntegrityError:
        raise HTTPException(409, 'That email already has an account. Restore the removed account if needed.')


@router.patch('/users/{identifier}')
def update_user(identifier: str, body: UserChange, user: User):
    with connection() as db:
        db.execute('BEGIN IMMEDIATE')
        validate_session(db, user, admin=True)
        row = db.execute('SELECT * FROM users WHERE id=?', (identifier,)).fetchone()
        if row is None:
            raise HTTPException(404, 'Family member not found.')
        quota = row['quota_bytes'] if body.quota_bytes is None else body.quota_bytes
        disabled = bool(row['disabled']) if body.disabled is None else body.disabled
        admin = bool(row['is_admin']) if body.is_admin is None else body.is_admin
        if identifier == user['id'] and (disabled or not admin):
            raise HTTPException(409, 'You cannot remove your own administrator access.')
        if row['is_admin'] and not row['disabled'] and (disabled or not admin):
            count = db.execute('SELECT COUNT(*) FROM users WHERE is_admin=1 AND disabled=0').fetchone()[0]
            if count <= 1:
                raise HTTPException(409, 'Keep at least one active family administrator.')
        check_allocation(db, quota, existing=row, disabled=disabled)
        db.execute('UPDATE users SET quota_bytes=?,disabled=?,is_admin=? WHERE id=?', (quota, disabled, admin, identifier))
        if disabled:
            db.execute('DELETE FROM sessions WHERE user_id=?', (identifier,))
            withdraw_sharing(db, identifier)
        return account_json(db, db.execute('SELECT * FROM users WHERE id=?', (identifier,)).fetchone())


@router.delete('/users/{identifier}', status_code=204)
def remove_user(identifier: str, user: User):
    update_user(identifier, UserChange(disabled=True), user)


@router.post('/users/{identifier}/password', status_code=204)
def reset_password(identifier: str, body: PasswordChange, user: User):
    require_admin(user)
    with password_slots:
        encoded = passwords.hash(body.password)
    with connection() as db:
        db.execute('BEGIN IMMEDIATE')
        validate_session(db, user, admin=True)
        if not db.execute('SELECT 1 FROM users WHERE id=?', (identifier,)).fetchone():
            raise HTTPException(404, 'Family member not found.')
        if identifier == user['id']:
            raise HTTPException(409, 'Use the local administrator command to reset your own password.')
        db.execute('UPDATE users SET password_hash=? WHERE id=?', (encoded, identifier))
        db.execute('DELETE FROM sessions WHERE user_id=?', (identifier,))
