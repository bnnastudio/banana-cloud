# Contributions

Banana Cloud is maintained by bnnastudio. Suggestions and bug reports are welcome through issues. Pull requests are proposals; only the owner or explicitly authorised maintainers can merge them.

No open-source license or contributor agreement has been selected. Please discuss proposed code contributions with the owner before submitting substantial work.

For bug reports, include the app version/build, iOS version, backend version, whether you used LAN or HTTPS, and steps to reproduce. Remove passwords, tokens, private server addresses, account emails, photo locations and personal media from reports and logs.

Follow the existing SwiftUI and Python structure. Preserve existing bundle identifiers and persisted storage keys for app updates. Keep personal and Family access checks separate. Do not include deployment data, signing credentials or `.env` files.

Functional testing is currently deferred. The compile workflow builds the unsigned app and checks Python syntax without importing the backend or accessing a photo library. Do not describe those checks as device or end-to-end verification.
