# Changelog

Versions use semantic versioning. iOS build numbers increase for each distributed build.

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
