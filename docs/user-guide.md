# Using Banana Cloud

## Personal and Family libraries

Library shows your private photos/videos. Family is a separate shared library that all active household accounts can see and contribute to. The administrator allocates its allowance independently; it starts at 0 GB. Adding a personal item to Family makes a separate stored copy and consumes Family space. It does not expose the rest of your private library.

Personal photos, videos and Files share one allowance: 200 decimal GB by default. Family has its own budget. Administrators can add/disable users, reset member passwords and adjust allocations through Settings → Manage Family. User removal is deactivation; stored originals remain.

Family favourites are personal to each member. Family deletion is limited to the contributor or an administrator. Family Recently Deleted is separate from personal Recently Deleted.

## Import and automatic backup

Tap **+** and select Photos or Files. Each selected item gets an inline placeholder while it is prepared and uploaded. You can continue browsing. Confirmed exact-byte duplicates within the destination library are skipped; edited or transcoded copies have different hashes.

The Photos import browser can show **Added**, queued and failure badges after permission is granted. Older imports may require **Check Existing Backups** to establish their per-device checksum index. A visual match alone is not treated as a confirmed backup.

Enable **Settings → Photo Backup → Automatic Photo Backup** for one-way backup into your personal library. Grant Full Photos Access for all assets; Limited Access includes only allowed assets. Review Wi-Fi, video, hidden-photo and charging options. Existing Apple Photos edits, favourites, albums and deletions are not mirrored. Live Photo stills and motion clips are stored separately. Unsupported original resources are archived under Files → Photo Originals; the app does not reconstruct Live Photos or render RAW.

Preparation copies the resource into app storage and calculates its checksum. Photos/iCloud originals must first be available. Prepared uploads use a persistent file-backed background URLSession queue. A successful receipt is saved before the staged original is removed. Failed transfers remain available to retry or discard; discarding a staged item does not delete the source in Apple Photos/Files.

Switching apps or locking the phone can leave prepared transfers running. iOS controls scheduling, battery and connectivity. Force-quitting prevents background work until relaunch. New discovery/preparation depends on time granted by iOS and may pause. For an initial large backup, leave Banana Cloud open on Wi-Fi and power. See [Apple's background-session behaviour](https://developer.apple.com/documentation/foundation/urlsessionconfiguration/background(withidentifier:)).

## Albums and shared albums

Collections contains favourites, albums, recent videos and Places. Long-press an album for its available actions. Create an album and add personal items without duplicating their stored originals.

To share, open the album menu → Share Album. Invite an **existing server account** as View Only or Can Add Photos. The recipient accepts through Album Invitations. Invitations stay inside Banana Cloud; no email is sent. Pending invitations cannot read originals. Contributors add only their own personal items; the album owner manages sharing. Removing the album keeps original files in their owners' libraries.

An accepted member can download originals they can see. Revoking membership prevents future access but cannot recall downloaded copies. There are no public album links.

## Files

Use Files for nested folders and documents. Three-column square tiles show available previews; colours appear as dots and tint folder icons. Open a file full screen and use Share to export it. Unsupported previews can still be exported. File operations include rename, move and delete. The photo/video Recently Deleted feature does not cover ordinary Files; read deletion confirmations carefully.

## Viewing, cache and deletion

Swipe between media, pinch or double-tap photos to zoom, and pull down the media to close. Swipe up or tap Info for capture details and embedded GPS. Places uses embedded photo coordinates rather than your current location.

The app saves a library listing and previews from the latest 20 items for faster reopening, and warms other previews lazily. Eligible original videos from those items can be cached too: maximum 256 MiB per video and 960 MiB total. Warming pauses while a viewer is open to favour playback. The operating system may evict caches. This is not a complete offline backup. Sign-out clears cached library/media state and cancels/pauses that account's queued work.

Photo/video playback uses the original video bytes, preserving available HDR/Dolby Vision metadata. Display differences can still depend on the source, device and codec; there is no server SDR streaming conversion. Photos use derived JPEG previews for browsing, while sharing retrieves the original.

**Delete from Cloud** moves your photo/video into Recently Deleted for 30 days. Restore it there or confirm permanent deletion. Storage remains used until permanent deletion. Cloud deletion does not delete a copy in Apple Photos. Family deletion affects the Family copy; private copies are separate. A single server drive can fail, so keep an independent backup.
