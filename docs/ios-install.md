# Install Banana Cloud on iPhone

Requires iOS 18+ and valid Apple signing. Building the source requires a Mac with **Xcode 26 or newer**. No App Store or TestFlight submission is needed.

## Install with Xcode

1. Open `ios/CloudPhotos.xcodeproj` in Xcode. The shared scheme and target are named **CloudPhotos**; the installed name is **Banana Cloud**.
2. In Xcode → Settings → Accounts, sign in with your Apple Account.
3. Select the app target → Signing & Capabilities. Enable automatic signing and select your team.
4. For a fresh installation, replace `com.example.bananacloud` with a unique bundle identifier you control. The public source project has no team assigned. For an update, use your installed app's existing bundle identifier and signing team.
5. Connect and trust your iPhone, select it as the destination, enable Developer Mode if asked, then choose Product → Run.
6. Follow any developer-trust prompt in iPhone Settings. Open Banana Cloud, enter your server's base URL without `/api`, and sign in with an account created by your server administrator.

Allow local network access for LAN connections. Full Photos permission is needed for whole-library backup; automatic backup starts disabled.

## Install an unsigned IPA

The release IPA is **unsigned**. It must be signed with a valid Apple provisioning profile by your chosen sideloading tool before it can run. Download the IPA from the release, check its hash against `SHA256SUMS`, and import it into your signing/sideloading tool. Sign with your own Apple Account/team and install to the registered device.

Tapping an unsigned IPA in Files or sending it through AirDrop does not install it. Do not remove a working installation just to update: keep the same bundle identifier/team and install over it to retain its login, local state and pending uploads.

Signing is subject to Apple's current provisioning rules. Free Personal Team provisioning requires regular renewal; a paid membership supports development/ad hoc distribution to registered devices. See [Apple's account overview](https://developer.apple.com/help/account/basics/about-your-developer-account/). Sharing an unsigned download does not grant signing for arbitrary devices.

## Build and archive

Compile and package without tests:

```bash
./scripts/build-ios.sh
```

Outputs: `build/DerivedData/Build/Products/Release-iphoneos/CloudPhotos.app` and `build/CloudPhotos-unsigned.ipa`.

Create a signed archive with an account already configured in Xcode:

```bash
TEAM_ID=YOUR_TEAM_ID BUNDLE_ID=com.yourname.bananacloud ./scripts/build-ios.sh
```

If `BUNDLE_ID` is omitted, the project identifier is retained. The script does not reset signing settings or regenerate the project. Open `build/CloudPhotos.xcarchive` in Xcode Organizer and use an export method available for your team and devices. See [Apple's archive export documentation](https://help.apple.com/xcode/mac/current/en.lproj/deva1f2ab5a2.html).

## Connection and background behaviour

Use a private LAN address at home or a valid public HTTPS address. Internet HTTP and invalid certificates are rejected. The address can be changed under Settings → Server Address; the app verifies your account when switching servers. See [remote access](remote-access.md).

Prepared file-backed uploads can continue when switching apps or locking the device. Force-quitting prevents background work until relaunch. Preparing new Photos/iCloud resources needs execution time granted by iOS; for an initial large backup, keep the app open on Wi-Fi and power. See [the user guide](user-guide.md).

This release has been compiled and packaged. Device installation, gesture, playback and background-transfer checks remain pending.
