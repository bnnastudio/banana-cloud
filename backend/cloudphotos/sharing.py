"""Invitation-only albums. Invitations never grant read access before acceptance."""
from typing import Annotated, Literal
from contextlib import nullcontext
from fastapi import APIRouter, Depends, HTTPException
from pydantic import BaseModel, Field
from .db import connection
from .processing import iso_now
from .security import current_user
from . import __version__
import uuid

User = Annotated[dict, Depends(current_user)]
router = APIRouter(prefix="/api")

# The alias m always refers to media. Check this on each request, including tickets.
MEDIA_ACCESS_SQL = """(m.user_id=:viewer OR EXISTS(
 SELECT 1 FROM album_media ax JOIN albums al ON al.id=ax.album_id
 LEFT JOIN album_members mb ON mb.album_id=al.id AND mb.user_id=:viewer AND mb.status='active'
 WHERE ax.media_id=m.id AND (al.user_id=:viewer OR mb.user_id IS NOT NULL)
))"""
MEDIA_ACCESS_SQL = "(m.deleted_at IS NULL AND m.purging=0 AND " + MEDIA_ACCESS_SQL + ")"


def accessible_media(media_id, user_id):
    with connection() as db:
        row = db.execute("SELECT m.* FROM media m WHERE m.id=:media AND " + MEDIA_ACCESS_SQL,
                         {"media": media_id, "viewer": user_id}).fetchone()
        if row is None:
            shared = db.execute('SELECT * FROM family_media WHERE id=? AND deleted_at IS NULL AND purging=0', (media_id,)).fetchone()
            if shared is not None:
                return {**dict(shared), 'family_item': True}
    if row is None:
        raise HTTPException(404, "Photo or video not found.")
    return dict(row)


def album_access(album_id, user_id, owner_only=False, contribute=False, database=None):
    with (nullcontext(database) if database is not None else connection()) as db:
        row = db.execute("SELECT a.*,mb.role member_role FROM albums a LEFT JOIN album_members mb "
                         "ON mb.album_id=a.id AND mb.user_id=? AND mb.status='active' WHERE a.id=?",
                         (user_id, album_id)).fetchone()
    if row is None or (row["user_id"] != user_id and row["member_role"] is None):
        raise HTTPException(404, "Album not found.")
    is_owner = row["user_id"] == user_id
    if owner_only and not is_owner:
        raise HTTPException(403, "Only the album owner can do that.")
    if contribute and not is_owner and row["member_role"] != "contributor":
        raise HTTPException(403, "This album gives you viewing access only.")
    return dict(row)


def album_json(db, row, viewer):
    counts = db.execute("SELECT COUNT(*) FROM album_media am JOIN media m ON m.id=am.media_id WHERE am.album_id=? AND m.deleted_at IS NULL AND m.purging=0", (row["id"],)).fetchone()[0]
    cover = db.execute("SELECT m.id,m.status FROM album_media am JOIN media m ON m.id=am.media_id "
                       "WHERE am.album_id=? AND m.deleted_at IS NULL AND m.purging=0 ORDER BY m.captured_at DESC,m.id DESC LIMIT 1", (row["id"],)).fetchone()
    membership = db.execute("SELECT role FROM album_members WHERE album_id=? AND user_id=? AND status='active'",
                            (row["id"], viewer)).fetchone()
    members = db.execute("SELECT COUNT(*) FROM album_members WHERE album_id=? AND status='active'", (row["id"],)).fetchone()[0]
    any_members = db.execute("SELECT COUNT(*) FROM album_members WHERE album_id=?", (row["id"],)).fetchone()[0]
    owner = db.execute("SELECT email FROM users WHERE id=?", (row["user_id"],)).fetchone()
    return {"id": row["id"], "name": row["name"], "created_at": row["created_at"], "count": counts,
            "cover_id": cover[0] if cover else None, "cover_status": cover[1] if cover else None,
            "role": "owner" if row["user_id"] == viewer else membership[0],
            "owner_email": owner[0], "shared": any_members > 0, "member_count": members + 1}


class AlbumInput(BaseModel):
    name: str = Field(min_length=1, max_length=100)


class AlbumItems(BaseModel):
    media_ids: list[str] = Field(min_length=1, max_length=1000)


class Invite(BaseModel):
    email: str = Field(min_length=3, max_length=254)
    role: Literal["viewer", "contributor"] = "contributor"


class MemberRole(BaseModel):
    role: Literal["viewer", "contributor"]


@router.get("/capabilities")
def capabilities(user: User):
    return {"version": __version__, "shared_albums": True, "files": True, "family_admin": True, "storage_quotas": True, "file_colors": True, "file_previews": True, "video_streams": False, "screen_previews": True, "media_trash": True, "native_video": True, "family_library": True}


@router.get("/albums")
def list_albums(user: User):
    with connection() as db:
        db.execute("BEGIN")
        rows = db.execute("SELECT a.* FROM albums a WHERE a.user_id=? OR EXISTS(SELECT 1 FROM album_members mb "
                          "WHERE mb.album_id=a.id AND mb.user_id=? AND mb.status='active') ORDER BY a.name COLLATE NOCASE",
                          (user["id"], user["id"])).fetchall()
        return [album_json(db, row, user["id"]) for row in rows]


@router.post("/albums", status_code=201)
def create_album(body: AlbumInput, user: User):
    name = body.name.strip()
    if not name:
        raise HTTPException(422, "An album needs a name.")
    album_id = str(uuid.uuid4())
    with connection() as db:
        db.execute("INSERT INTO albums VALUES (?,?,?,?)", (album_id, user["id"], name, iso_now()))
        row = db.execute("SELECT * FROM albums WHERE id=?", (album_id,)).fetchone()
        return album_json(db, row, user["id"])


@router.patch("/albums/{album_id}")
def rename_album(album_id: str, body: AlbumInput, user: User):
    album_access(album_id, user["id"], owner_only=True)
    if not body.name.strip():
        raise HTTPException(422, "An album needs a name.")
    with connection() as db:
        db.execute("UPDATE albums SET name=? WHERE id=? AND user_id=?", (body.name.strip(), album_id, user["id"]))
    return {"ok": True}


@router.delete("/albums/{album_id}", status_code=204)
def delete_album(album_id: str, user: User):
    album_access(album_id, user["id"], owner_only=True)
    with connection() as db:
        db.execute("DELETE FROM albums WHERE id=? AND user_id=?", (album_id, user["id"]))


@router.post("/albums/{album_id}/media", status_code=204)
def add_to_album(album_id: str, body: AlbumItems, user: User):
    with connection() as db:
        db.execute("BEGIN IMMEDIATE")
        album_access(album_id, user["id"], contribute=True, database=db)
        for media_id in body.media_ids:
            # Viewing a photo elsewhere never grants permission to re-share it.
            if not db.execute("SELECT 1 FROM media WHERE id=? AND user_id=? AND deleted_at IS NULL AND purging=0", (media_id, user["id"])).fetchone():
                raise HTTPException(404, "You can add only photos and videos from your own library.")
        db.executemany("INSERT OR IGNORE INTO album_media VALUES (?,?)", [(album_id, mid) for mid in body.media_ids])


@router.delete("/albums/{album_id}/media/{media_id}", status_code=204)
def remove_from_album(album_id: str, media_id: str, user: User):
    album = album_access(album_id, user["id"])
    with connection() as db:
        row = db.execute("SELECT m.user_id FROM media m JOIN album_media am ON am.media_id=m.id "
                         "WHERE am.album_id=? AND m.id=?", (album_id, media_id)).fetchone()
        if row is None:
            raise HTTPException(404, "Photo or video not found in this album.")
        if album["user_id"] != user["id"] and row["user_id"] != user["id"]:
            raise HTTPException(403, "You can remove only your own contributions.")
        db.execute("DELETE FROM album_media WHERE album_id=? AND media_id=?", (album_id, media_id))


@router.get("/album-invitations")
def invitations(user: User):
    with connection() as db:
        rows = db.execute("SELECT a.id,a.name,u.email owner_email,mb.role,mb.created_at FROM album_members mb "
                          "JOIN albums a ON a.id=mb.album_id JOIN users u ON u.id=a.user_id "
                          "WHERE mb.user_id=? AND mb.status='invited' ORDER BY mb.created_at DESC", (user["id"],)).fetchall()
    return [dict(row) for row in rows]


@router.post("/albums/{album_id}/accept", status_code=204)
def accept_invitation(album_id: str, user: User):
    with connection() as db:
        found = db.execute("UPDATE album_members SET status='active' WHERE album_id=? AND user_id=? AND status='invited'",
                           (album_id, user["id"])).rowcount
        if not found:
            raise HTTPException(404, "Invitation not found.")


def remove_membership(db, album_id, user_id):
    # Leaving/revocation also withdraws that member's contributions from this album.
    # Original bytes and their personal library remain unchanged.
    db.execute("DELETE FROM album_media WHERE album_id=? AND media_id IN (SELECT id FROM media WHERE user_id=?)",
               (album_id, user_id))
    db.execute("DELETE FROM album_members WHERE album_id=? AND user_id=?", (album_id, user_id))


@router.post("/albums/{album_id}/leave", status_code=204)
def leave_album(album_id: str, user: User):
    with connection() as db:
        if not db.execute("SELECT 1 FROM album_members WHERE album_id=? AND user_id=?", (album_id, user["id"])).fetchone():
            raise HTTPException(404, "Invitation or membership not found.")
        remove_membership(db, album_id, user["id"])


@router.get("/albums/{album_id}/members")
def members(album_id: str, user: User):
    album = album_access(album_id, user["id"], owner_only=True)
    with connection() as db:
        owner = db.execute("SELECT id user_id,email FROM users WHERE id=?", (album["user_id"],)).fetchone()
        rows = db.execute("SELECT mb.user_id,u.email,mb.role,mb.status FROM album_members mb JOIN users u ON u.id=mb.user_id "
                          "WHERE mb.album_id=? ORDER BY u.email COLLATE NOCASE", (album_id,)).fetchall()
    return [{**dict(owner), "role": "owner", "status": "active"}] + [dict(row) for row in rows]


@router.post("/albums/{album_id}/members", status_code=201)
def invite_member(album_id: str, body: Invite, user: User):
    album_access(album_id, user["id"], owner_only=True)
    email = body.email.strip().lower()
    with connection() as db:
        target = db.execute("SELECT id FROM users WHERE email=? COLLATE NOCASE AND disabled=0", (email,)).fetchone()
        if target is None:
            raise HTTPException(404, "That account is not available. Ask the server administrator to create it first.")
        if target["id"] == user["id"]:
            raise HTTPException(422, "You already own this album.")
        if db.execute("SELECT 1 FROM album_members WHERE album_id=? AND user_id=?", (album_id, target["id"])).fetchone():
            raise HTTPException(409, "This person is already a member or has a pending invitation.")
        db.execute("INSERT INTO album_members VALUES (?,?,?,'invited',?)", (album_id, target["id"], body.role, iso_now()))
    return {"ok": True}


@router.patch("/albums/{album_id}/members/{member_id}", status_code=204)
def change_member_role(album_id: str, member_id: str, body: MemberRole, user: User):
    album_access(album_id, user["id"], owner_only=True)
    with connection() as db:
        if not db.execute("UPDATE album_members SET role=? WHERE album_id=? AND user_id=?", (body.role, album_id, member_id)).rowcount:
            raise HTTPException(404, "Member not found.")


@router.delete("/albums/{album_id}/members/{member_id}", status_code=204)
def revoke_member(album_id: str, member_id: str, user: User):
    album_access(album_id, user["id"], owner_only=True)
    with connection() as db:
        if not db.execute("SELECT 1 FROM album_members WHERE album_id=? AND user_id=?", (album_id, member_id)).fetchone():
            raise HTTPException(404, "Member not found.")
        remove_membership(db, album_id, member_id)
