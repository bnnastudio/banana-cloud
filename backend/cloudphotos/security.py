import hashlib
import secrets
import time
import threading
from argon2 import PasswordHasher
from argon2.exceptions import VerificationError, InvalidHashError
from fastapi import Depends, HTTPException
from fastapi.security import HTTPAuthorizationCredentials, HTTPBearer
from .db import connection

passwords = PasswordHasher()
password_slots = threading.Semaphore(2)
bearer = HTTPBearer(auto_error=False)
# A real hash keeps unknown-account verification comparable to known-account verification.
DUMMY_HASH = passwords.hash(secrets.token_urlsafe(32))


def token_hash(token):
    return hashlib.sha256(token.encode()).hexdigest()


def verify_password(encoded, password):
    try:
        # Bound Argon2's memory use on a small Pi during simultaneous sign-ins.
        with password_slots:
            return passwords.verify(encoded, password)
    except (VerificationError, InvalidHashError):
        return False


def current_user(credentials: HTTPAuthorizationCredentials = Depends(bearer)):
    if not credentials or credentials.scheme.lower() != "bearer":
        raise HTTPException(401, "Please sign in.")
    digest = token_hash(credentials.credentials)
    with connection() as db:
        user = db.execute(
            "SELECT u.id,u.email,u.is_admin,u.quota_bytes,s.token_hash FROM users u JOIN sessions s ON s.user_id=u.id "
            "WHERE s.token_hash=? AND s.expires_at>? AND u.disabled=0", (digest, int(time.time()))
        ).fetchone()
    if user is None:
        raise HTTPException(401, "Your session has expired. Please sign in again.")
    return dict(user)
