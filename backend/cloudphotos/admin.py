"""Local-only account administration. Passwords are read from a hidden terminal prompt."""
import argparse
import getpass
import sys
import uuid
from fastapi import HTTPException
from .db import connection, initialize
from .processing import iso_now
from .security import passwords


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    for command in ("add-user", "setup-admin", "set-password", "disable-user", "enable-user", "make-admin", "revoke-admin", "set-quota"):
        sub = commands.add_parser(command)
        sub.add_argument("email")
        if command == "set-quota":
            sub.add_argument("gb", type=int, help="Decimal GB; shared by photos, videos and files")
        if command == "setup-admin":
            sub.add_argument("--quota-gb", type=int, default=200, help="First administrator allowance in decimal GB")
    commands.add_parser("list-users")
    commands.add_parser("retry-previews")
    args = parser.parse_args()
    initialize()
    if args.command == "retry-previews":
        with connection() as db:
            count = db.execute("UPDATE media SET status='processing',processing_error=NULL WHERE status='failed'").rowcount
        print(f"Queued {count} previews. The server will process them.")
        return
    if args.command == "list-users":
        with connection() as db:
            for row in db.execute("SELECT email,disabled,is_admin,quota_bytes FROM users ORDER BY email"):
                print(f"{row['email']}  {'disabled' if row['disabled'] else 'active'}  {'admin' if row['is_admin'] else 'member'}  {row['quota_bytes'] / 1e9:g} GB")
        return
    email = args.email.strip().lower()
    if "@" not in email or len(email) > 254:
        sys.exit("Enter a valid email address.")
    with connection() as db:
        user = db.execute("SELECT * FROM users WHERE email=? COLLATE NOCASE", (email,)).fetchone()
        if args.command == "setup-admin" and db.execute("SELECT COUNT(*) FROM users").fetchone()[0]:
            sys.exit("Accounts already exist. Sign in with your existing administrator; setup did not change any accounts.")
    creates_account = args.command in ("add-user", "setup-admin")
    if creates_account and user:
        sys.exit("That user already exists. Use set-password instead.")
    if not creates_account and not user:
        sys.exit("User not found.")
    if args.command in ("add-user", "setup-admin", "set-password"):
        password = getpass.getpass("Password (at least 12 characters): ")
        if len(password) < 12 or len(password) > 1024:
            sys.exit("Password must contain 12–1024 characters.")
        if getpass.getpass("Confirm password: ") != password:
            sys.exit("Passwords did not match.")
        encoded = passwords.hash(password)
        with connection() as db:
            if creates_account:
                db.execute("BEGIN IMMEDIATE")
                from .storage import DEFAULT_QUOTA, check_allocation
                if args.command == "setup-admin" and db.execute("SELECT COUNT(*) FROM users").fetchone()[0]:
                    sys.exit("Another account was created during setup. Existing accounts were kept; no administrator was added.")
                quota = args.quota_gb * 1_000_000_000 if args.command == "setup-admin" else DEFAULT_QUOTA
                if quota < 0 or quota > 1_000_000_000_000_000:
                    sys.exit("Choose a quota between 0 and 1,000,000 GB.")
                check_allocation(db, quota)
                db.execute("INSERT INTO users (id,email,password_hash,created_at,is_admin,quota_bytes) VALUES (?,?,?,?,?,?)",
                           (str(uuid.uuid4()), email, encoded, iso_now(), args.command == "setup-admin", quota))
            else:
                db.execute("UPDATE users SET password_hash=? WHERE id=?", (encoded, user["id"]))
                db.execute("DELETE FROM sessions WHERE user_id=?", (user["id"],))
        print(f"Saved {email}.")
    elif args.command in ("make-admin", "revoke-admin", "set-quota"):
        with connection() as db:
            db.execute("BEGIN IMMEDIATE")
            if args.command == "set-quota":
                if args.gb < 0 or args.gb > 1000000:
                    sys.exit("Choose a quota between 0 and 1,000,000 GB.")
                from .storage import check_allocation
                check_allocation(db, args.gb * 1_000_000_000, existing=user, disabled=bool(user['disabled']))
                db.execute("UPDATE users SET quota_bytes=? WHERE id=?", (args.gb * 1_000_000_000, user['id']))
            else:
                if args.command == "revoke-admin" and user['is_admin'] and not user['disabled']:
                    if db.execute("SELECT COUNT(*) FROM users WHERE is_admin=1 AND disabled=0").fetchone()[0] <= 1:
                        sys.exit("Keep at least one active administrator.")
                db.execute("UPDATE users SET is_admin=? WHERE id=?", (args.command == "make-admin", user['id']))
        print(f"Updated {email}.")
    else:
        with connection() as db:
            db.execute("BEGIN IMMEDIATE")
            if args.command == "disable-user" and user['is_admin'] and not user['disabled']:
                if db.execute("SELECT COUNT(*) FROM users WHERE is_admin=1 AND disabled=0").fetchone()[0] <= 1:
                    sys.exit("Keep at least one active administrator.")
            if args.command == "enable-user":
                from .storage import check_allocation
                check_allocation(db, user['quota_bytes'], existing=user, disabled=False)
            db.execute("UPDATE users SET disabled=? WHERE id=?", (args.command == "disable-user", user["id"]))
            if args.command == "disable-user":
                db.execute("DELETE FROM sessions WHERE user_id=?", (user["id"],))
                from .family import withdraw_sharing
                withdraw_sharing(db, user['id'])
        print(f"Updated {email}.")


if __name__ == "__main__":
    try:
        main()
    except HTTPException as error:
        sys.exit(error.detail)
