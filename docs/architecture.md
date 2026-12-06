# Architecture

## Client and presentation

The iOS client uses SwiftUI, UIKit, PhotoKit, MapKit, AVFoundation, CryptoKit and Keychain, without third-party Swift packages. The visible app is Banana Cloud; internal target, module, persistence and background-session names retain CloudPhotos compatibility.

An over-full-screen transparent host keeps the grid underneath. A UIKit snapshot handles tile-to-image opening and image-only closing; chrome and backdrop fade separately. A UIKit page controller owns horizontal interactive progress and commits selection when navigation completes. Only the current/adjacent pages remain cached. Photo zoom uses UIScrollView; horizontal page navigation is locked while zoomed. A video keeps its AVPlayerLayer in place during dismissal to avoid snapshot/reparenting jumps. Light/dark backgrounds follow the system appearance.

Listings, recent JPEG previews and eligible recent original videos use account-scoped on-device caches. The current item takes priority over background warming. Keychain stores login credentials; queue manifests do not contain passwords or long-lived tokens. Updates must preserve the installed bundle identifier/team and persistence keys.

## Server and storage

FastAPI serves the API, SQLite stores metadata in WAL mode, and a dedicated mounted-drive directory stores original bytes and derivatives. Run **one API process/container per data directory**. A bounded worker extracts metadata/previews; do not add multiple Uvicorn workers or replicas.

```text
.cloudphotos-volume         Startup marker in the mounted data directory
library.sqlite3             Accounts, sessions, metadata, albums, allocations and trash
library.sqlite3-wal/-shm     Live SQLite journals when present
originals/                  Personal and Family originals in generated paths
previews/                   Regenerable photo/video JPEG previews
files/                      Private file originals
file-previews/              Regenerable document previews
incoming/                   Temporary uploads; interrupted parts removed at startup
streams/                    Legacy derivative location; original video playback is used
```

Photos use Pillow/pillow-heif; FFprobe/FFmpeg extract video metadata and posters; Poppler supports document previews. JPEG display previews are up to 2,560 pixels; share/export retrieves originals. The application preserves original file bytes, including HDR video metadata. Original playback uses HTTP byte ranges through a short-lived, session-linked, one-file ticket. Request paths must not be logged because tickets are bearer secrets.

Uploads are streamed with bounded memory, hashed, flushed and committed only after checksum verification. Generated UUID paths are used rather than user-supplied filenames as storage paths. Duplicate checks and uniqueness are scoped to a user's personal library, or separately to Family. Upload reservations, quotas, maximum upload size, free-space reserve and the volume marker guard storage. A failed preview leaves its original stored for retry.

Retries restart the original upload from byte zero. A crash between filesystem rename and database commit can leave an unreferenced file; there is no automatic orphan cleanup. Do not delete arbitrary files from the live data tree.

## Accounts and access

Argon2id hashes passwords. Random session tokens are hashed with SHA-256 server-side and expire after 30 days by default. Login attempts are limited by normalised email and socket peer. Arbitrary forwarded IP headers are not trusted, so proxy clients share a peer-level limit. Logout, password reset and disabling an account revoke sessions/playback access.

Personal endpoints scope all reads and changes to the authenticated user. Accepted shared-album membership grants access to that album's originals; pending invites do not. Contributor roles can add only their own personal originals. Family uses separate media, favourites, trash, tickets, reservations and quota records. All active household accounts can read Family; contributors or administrators can remove their Family items. Personal originals remain private.

Administrators can create/disable accounts, reset member passwords and allocate space through authenticated admin routes. Local terminal administration bootstraps the first administrator. There is no public signup, email delivery or public album link.

The container runs as a regular user with a read-only root filesystem, dropped capabilities and only the data directory plus temporary space writable. The app does not implement end-to-end encryption or encryption at rest: the server operator can access originals, account emails, metadata and backups. HTTPS protects Internet transport. Dependency ranges are bounded but not a lockfile; record resolved versions/images for reproducible deployments.

## Metadata and API

Capture dates, dimensions, orientation, camera details and location come from embedded EXIF/QuickTime metadata where available. Dates with explicit offsets become UTC; EXIF dates without offsets are treated as UTC because no reliable original timezone is available. Missing capture dates use file/import time. GPS is never inferred from current device location.

The server's `/docs` and `/openapi.json` describe the live API. `/api/` endpoints require a bearer session except login and scoped playback routes; `/health` is public. Principal route groups:

| Group | Purpose |
| --- | --- |
| `/api/auth/*`, `/api/capabilities`, `/api/stats` | Authentication, supported features and storage |
| `/api/media/*`, `/api/playback/*` | Personal metadata, hashes, uploads, previews, originals and playback |
| `/api/albums/*`, `/api/album-invitations` | Albums, contributions, invitations and role management |
| `/api/files/*` | Private folders, originals and previews |
| `/api/family/*` | Administrator accounts/allocations and the separate shared library |
| Trash routes in the live schema | Personal/Family restoration and permanent deletion |

Schema 4 is retained in release 1.10.1. Existing 1.9.0 clients/servers remain compatible. Functional access-control, upload, lifecycle and device gesture/playback checks remain pending; compilation and syntax checks do not prove these behaviours.

## Guided installation

`setup.py` runs on the Linux host and is for first installations. It lists mounted non-root filesystems with UUIDs, validates the selected mount before writing/starting, and creates a dedicated data folder and marker. Existing configuration/library detection prevents accidental reinstallation. A private local setup record supports resuming; password entry remains inside the local admin CLI and is never placed in `.env`, a URL or command argument. The atomic `setup-admin` transaction refuses if any users already exist.

The public `/` welcome page serves only static instructions. It has no registration, administration or photo access, and derives the copyable base address from the browser origin. Inline script/style hashes constrain its content-security policy.
