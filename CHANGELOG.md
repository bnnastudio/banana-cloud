# Changelog

Versions use semantic versioning. iOS build numbers increase for each distributed build.

## 1.10.1 — 2026-12-06

- Added `python3 setup.py`: a four-step first-install wizard for mounted-drive selection, optional official Docker installation, configuration, startup and administrator creation. Existing configurations/libraries are preserved.
- Added atomic, local-only `setup-admin` account bootstrap with a configurable allowance and hidden password prompt. It refuses to modify an existing household.
- Added a lightweight server welcome page with connection instructions and a copy-address button.
- Replaced Xcode-first instructions with a short Mac/Windows IPA signing guide, plus separate instructions for people joining an existing family.
- Included the wizard and welcome page in source/backend release packages.
- Switched GitHub compilation to the standard Intel macOS runner after earlier ARM jobs could not acquire capacity.

App: 1.10.1, build 16. Backend: 1.10.1, schema 4. No changes to the iOS interface or installed app identity. Installer execution, package installation, drive writes, account creation and device signing remain untested; syntax, compilation and packaging checks only.

## 1.10.0 — draft

- Renamed the installed app and backend presentation to **Banana Cloud**.
- Replaced SwiftUI page selection with a native UIKit pager. Selection and video activation now change after the swipe completes; cancelled swipes keep the previous item active.
- Retained outgoing photo detail and video posters during page transitions, limited retained pages to the current item and neighbours, and prevented vertical dismissal during horizontal paging.
- Disabled page navigation while a photo is zoomed and queued filmstrip navigation until a running transition finishes.
- Prepared public source/backend packages, signing and server instructions, versioned checksums, and a draft-only GitHub release workflow.

App: 1.10.0, build 15. Backend: 1.10.0, schema 4. The app remains compatible with backend 1.9.0; this release does not require a disk or database migration from 1.9.0.

Verification: unsigned device compilation and packaging, source syntax and release manifest checks. No simulator, device, upload, deletion, gesture or playback tests have been run. Swipe smoothness and cancellation still need checking on an iPhone before publishing the draft.

## 1.9.0 — earlier private build

Added the Family photo library with its own administrator-allocated allowance, separate Family favourites and Recently Deleted. Existing personal libraries remain private. Improved thumbnail capture and presentation readiness for opening animations.

Earlier private builds introduced Files, household administration, automatic Photos backup, recent-media caching, original HDR video playback, shared albums and cloud deletion. This is the first prepared GitHub release; older private builds are not included as public releases.
