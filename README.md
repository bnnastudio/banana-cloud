# Banana Cloud

A native iOS photo and file library that stores your originals on your own server. Built for sideloading and a Raspberry Pi with an attached drive. No TestFlight, App Store, subscription or public registration is required.

**[Release 1.10.1 (build 16)](https://github.com/bnnastudio/banana-cloud/releases/tag/v1.10.1).** The app and server packages are publicly downloadable. Compilation and packaging have been checked; installer, device, gesture, playback and end-to-end checks remain pending.

## What it includes

- A Photos-style library, swipe paging, pinch zoom, image-only dismiss animation, filmstrip and inline video controls.
- Favourites, albums, invitation-only shared albums and a map of photo locations.
- A Family library that everyone in your household can contribute to, with a separate allowance allocated by the administrator. Personal libraries remain private.
- A Files tab with folders, square previews, colour tags, full-screen viewing and sharing.
- Manual imports, already-added badges and optional automatic backup from Apple Photos. Originals are preserved; exact-byte duplicates are skipped within each library.
- Background transfers after local preparation, inline upload placeholders and a persistent retry queue.
- A local cache of previews and eligible original videos from the latest 20 items, plus lazy loading for other items.
- Email/password accounts, administrator controls, a default 200 GB personal allowance and 30-day Recently Deleted for photos/videos.
- A FastAPI/SQLite backend, Docker Compose deployment and optional Caddy HTTPS for access away from home.

## Get started

**[Start here →](docs/quick-start.md)**

| If you are… | Start with… |
| --- | --- |
| Joining a family's existing cloud | [Install the iPhone app](docs/quick-start.md#2-install-on-your-iphone), then enter the address/account your administrator gives you |
| Setting up a new household server | Run the guided installer below on your Pi, then install the app |
| Updating an existing server | Follow the [backup-first upgrade guide](docs/backend-install.md#back-up-before-upgrading) |

For a new server, download/extract the source ZIP on a 64-bit Raspberry Pi / Linux server with an already-mounted drive, then run:

```bash
python3 setup.py
```

The four-step wizard can install Docker on supported Raspberry Pi OS / Debian, lets you choose the mounted drive, saves the configuration, starts the server and creates your administrator. It never formats a drive or overwrites an existing installation. The server's welcome page has a **Copy address** button and phone setup instructions.

On iPhone, use the prebuilt IPA with **Sideloadly on Mac or Windows**. End users do not need Xcode. Apple signing and periodic renewal are still required; [the quick start](docs/quick-start.md) explains automatic refresh. Download the [iPhone IPA](https://github.com/bnnastudio/banana-cloud/releases/download/v1.10.1/BananaCloud-v1.10.1-build16-unsigned.ipa) or [server package](https://github.com/bnnastudio/banana-cloud/releases/download/v1.10.1/banana-cloud-backend-v1.10.1.tar.gz) from the public release.

**Requirements:** iOS 18+ for the app; a Mac or Windows computer for IPA signing. Building the app from source needs Xcode 26+. The server needs a 64-bit Linux OS, a mounted data drive and Docker Compose (the wizard can install Docker on Debian 12/13). A Pi 4/5 with 4 GB RAM is a practical starting point. Native Liquid Glass is used on iOS 26, with system materials on earlier supported versions.

| Guide | Contents |
| --- | --- |
| [Quick start](docs/quick-start.md) | Guided server setup and the simplest iPhone install |
| [Using Banana Cloud](docs/user-guide.md) | Imports, automatic backup, Family, sharing, files, deletion and cache limits |
| [Server installation](docs/backend-install.md) | Existing drive, accounts, upgrades and independent backups |
| [iPhone installation](docs/ios-install.md) | Xcode, unsigned IPA files, signing and updates |
| [Remote access](docs/remote-access.md) | Domain, HTTPS, router requirements and troubleshooting |
| [Architecture](docs/architecture.md) | Storage, access boundaries, uploads, media and API |
| [Release process](docs/releases.md) | Versioning, packages, draft releases and ownership |
| [Changelog](CHANGELOG.md) | Release history and verification status |

## Build

```bash
./scripts/build-ios.sh
```

This compiles and packages the device app without running tests. It produces `build/CloudPhotos-unsigned.ipa`. The internal Xcode target, scheme and backend module retain the name `CloudPhotos` / `cloudphotos` for compatibility; the installed display name is **Banana Cloud**.

The repository contains no server accounts, passwords, signing certificates or installed photo libraries. Deployment settings belong in your own `.env`, which is ignored by Git.

## Ownership and access

This project is maintained by [bnnastudio](https://github.com/bnnastudio). A public repository does not give visitors permission to edit this repository. Changes can be proposed through pull requests; the owner decides what is merged. No collaborators are added by the release tools.

No open-source license has been selected. See [COPYRIGHT.md](COPYRIGHT.md). Public visibility still allows viewing and forking through GitHub under its terms. See [contribution guidance](CONTRIBUTING.md) and [security reporting](SECURITY.md).

## Practical limits

Automatic Photos backup is one-way: Apple Photos edits, favourites, albums and deletions are not mirrored. Live Photo stills and motion clips are stored separately; unsupported originals can be archived in Files. There is no editor, face recognition, RAW rendering or complete offline library mode.

Background work is scheduled by iOS. Switching apps or locking the phone can leave prepared uploads running; force-quitting prevents background work until relaunch. Video playback depends on original codec compatibility and bandwidth. Cached videos are limited to 256 MiB each and 960 MiB total; iOS may evict caches.

A single drive is not a backup. Keep an independent copy of the complete data directory. Originals, metadata and backups are not encrypted at rest by this application. See the installation and architecture guides before exposing a server publicly.
