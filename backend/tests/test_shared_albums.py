"""Prepared security regression checks; not run during implementation.
All storage is forced into a fresh temporary directory before app imports.
Run later with Python 3.10+ and requirements-dev.txt from the backend directory.
"""
import hashlib
import os
import secrets
import tempfile
import time
import unittest
import uuid
from pathlib import Path

_fixture = tempfile.TemporaryDirectory(prefix="cloudphotos-sharing-checks-")
os.environ["CLOUDPHOTOS_DATA"] = _fixture.name
os.environ["REQUIRE_STORAGE_MARKER"] = "false"
from fastapi.testclient import TestClient
from cloudphotos.main import app
from cloudphotos.db import connection, original_path, preview_path
from cloudphotos.processing import iso_now
from cloudphotos.security import token_hash
from cloudphotos.config import settings

if settings.data != Path(_fixture.name).resolve():
    raise RuntimeError("Refusing to run: the app was already imported with a different data directory.")


class SharedAlbumAccess(unittest.TestCase):
    def setUp(self):
        self.client = TestClient(app)
        self.client.__enter__()
        with connection() as db:
            db.execute("DELETE FROM users")
        self.users = {}
        for name in ("alice", "bob", "charlie"):
            user_id, token = str(uuid.uuid4()), secrets.token_urlsafe(24)
            self.users[name] = {"id": user_id, "header": {"Authorization": "Bearer " + token}}
            with connection() as db:
                db.execute("INSERT INTO users (id,email,password_hash,created_at) VALUES (?,?,?,?)",
                           (user_id, name + "@example.test", "unused-in-session-fixture", iso_now()))
                db.execute("INSERT INTO sessions VALUES (?,?,?)", (token_hash(token), user_id, int(time.time()) + 3600))
        self.a = self.asset("alice", favorite=True)
        self.b = self.asset("bob")
        self.album = self.call("alice", "POST", "/api/albums", json={"name": "Family"}).json()["id"]
        self.assertEqual(self.call("alice", "POST", f"/api/albums/{self.album}/media", json={"media_ids": [self.a]}).status_code, 204)

    def tearDown(self):
        self.client.__exit__(None, None, None)

    def call(self, who, method, path, **kwargs):
        return self.client.request(method, path, headers=self.users[who]["header"], **kwargs)

    def asset(self, who, favorite=False):
        media_id = str(uuid.uuid4())
        data = (who + "-original-" + media_id).encode()
        owner = self.users[who]["id"]
        with connection() as db:
            db.execute("INSERT INTO media (id,user_id,sha256,filename,media_type,size,created_at,captured_at,favorite,status) VALUES (?,?,?,?,?,?,?,?,?,'ready')",
                       (media_id, owner, hashlib.sha256(data).hexdigest(), "fixture.jpg", "image/jpeg", len(data), iso_now(), iso_now(), favorite))
        for path in (original_path(owner, media_id), preview_path(owner, media_id), preview_path(owner, media_id, "display")):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)
        return media_id

    def invite(self, role="contributor", accept=True):
        result = self.call("alice", "POST", f"/api/albums/{self.album}/members", json={"email": "bob@example.test", "role": role})
        self.assertEqual(result.status_code, 201)
        if accept:
            self.assertEqual(self.call("bob", "POST", f"/api/albums/{self.album}/accept").status_code, 204)

    def test_pending_invite_does_not_grant_read_access(self):
        self.invite(accept=False)
        self.assertEqual(len(self.call("bob", "GET", "/api/album-invitations").json()), 1)
        self.assertEqual(self.call("bob", "GET", "/api/albums").json(), [])
        self.assertEqual(self.call("charlie", "POST", f"/api/albums/{self.album}/accept").status_code, 404)
        for suffix in ("", "/thumbnail", "/thumbnail?kind=display", "/original"):
            self.assertEqual(self.call("bob", "GET", f"/api/media/{self.a}" + suffix).status_code, 404)
        self.assertEqual(self.call("bob", "GET", f"/api/media?album_id={self.album}").status_code, 404)
        self.assertEqual(self.call("bob", "POST", f"/api/media/{self.a}/playback").status_code, 404)

    def test_acceptance_shares_only_the_album_and_not_private_libraries(self):
        self.invite()
        private = self.call("bob", "GET", "/api/media").json()["items"]
        self.assertEqual({row["id"] for row in private}, {self.b})
        shared = self.call("bob", "GET", f"/api/media?album_id={self.album}").json()["items"]
        self.assertEqual({row["id"] for row in shared}, {self.a})
        self.assertFalse(shared[0]["favorite"])
        self.assertFalse(shared[0]["is_owner"])
        self.assertEqual(self.call("alice", "GET", f"/api/media/{self.b}").status_code, 404)
        self.assertEqual(self.call("bob", "GET", f"/api/media/{self.a}/original").status_code, 200)
        self.assertEqual(self.call("bob", "GET", f"/api/media/{self.a}/thumbnail").status_code, 200)

    def test_viewer_cannot_contribute_or_manage_members(self):
        self.invite(role="viewer")
        self.assertEqual(self.call("bob", "POST", f"/api/albums/{self.album}/media", json={"media_ids": [self.b]}).status_code, 403)
        self.assertEqual(self.call("bob", "PATCH", f"/api/albums/{self.album}", json={"name": "Changed"}).status_code, 403)
        self.assertEqual(self.call("bob", "DELETE", f"/api/albums/{self.album}").status_code, 403)
        self.assertEqual(self.call("bob", "GET", f"/api/albums/{self.album}/members").status_code, 403)
        self.assertEqual(self.call("bob", "PATCH", f"/api/media/{self.a}", json={"favorite": False}).status_code, 404)
        self.assertTrue(self.call("alice", "GET", f"/api/media/{self.a}").json()["favorite"])

    def test_contributor_can_add_own_originals_but_not_reshare_foreign_ids(self):
        self.invite()
        self.assertEqual(self.call("bob", "POST", f"/api/albums/{self.album}/media", json={"media_ids": [self.b]}).status_code, 204)
        private_album = self.call("bob", "POST", "/api/albums", json={"name": "Bob's"}).json()["id"]
        self.assertEqual(self.call("bob", "POST", f"/api/albums/{private_album}/media", json={"media_ids": [self.a]}).status_code, 404)
        self.assertEqual(self.call("bob", "DELETE", f"/api/albums/{self.album}/media/{self.a}").status_code, 403)
        self.assertEqual(self.call("alice", "GET", f"/api/media/{self.b}/original").status_code, 200)

    def test_revocation_invalidates_existing_video_tickets_and_file_access(self):
        self.invite()
        ticket = self.call("bob", "POST", f"/api/media/{self.a}/playback").json()["path"]
        self.assertEqual(self.client.get(ticket).status_code, 200)
        self.assertEqual(self.call("alice", "DELETE", f"/api/albums/{self.album}/members/{self.users['bob']['id']}").status_code, 204)
        self.assertEqual(self.client.get(ticket).status_code, 401)
        self.assertEqual(self.call("bob", "GET", f"/api/media/{self.a}/original").status_code, 404)
        self.assertEqual(self.call("bob", "GET", f"/api/media/{self.a}/thumbnail").status_code, 404)
        self.assertEqual(self.call("alice", "GET", f"/api/media/{self.a}/original").status_code, 200)

    def test_leaving_withdraws_contributions_without_deleting_originals(self):
        self.invite()
        self.call("bob", "POST", f"/api/albums/{self.album}/media", json={"media_ids": [self.b]})
        ticket = self.call("alice", "POST", f"/api/media/{self.b}/playback").json()["path"]
        self.assertEqual(self.call("bob", "POST", f"/api/albums/{self.album}/leave").status_code, 204)
        self.assertEqual(self.client.get(ticket).status_code, 401)
        self.assertEqual(self.call("alice", "GET", f"/api/media/{self.b}/original").status_code, 404)
        self.assertEqual(self.call("bob", "GET", f"/api/media/{self.b}/original").status_code, 200)
        self.assertEqual({row["id"] for row in self.call("alice", "GET", f"/api/media?album_id={self.album}").json()["items"]}, {self.a})

    def test_declining_an_invite_never_activates_membership(self):
        self.invite(accept=False)
        self.assertEqual(self.call("bob", "POST", f"/api/albums/{self.album}/leave").status_code, 204)
        self.assertEqual(self.call("bob", "GET", "/api/album-invitations").json(), [])
        self.assertEqual(self.call("bob", "POST", f"/api/albums/{self.album}/accept").status_code, 404)
        self.assertEqual(self.call("bob", "GET", f"/api/media/{self.a}/original").status_code, 404)


if __name__ == "__main__":
    unittest.main()
