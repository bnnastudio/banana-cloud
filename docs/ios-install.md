# Install Banana Cloud on iPhone

**For the easiest route, use the prebuilt IPA and [the quick start](quick-start.md#2-install-on-your-iphone).** A Mac or Windows computer can sign/install it using Sideloadly; Xcode is only needed when building the source yourself.

Requires iOS 18+ and valid Apple signing. No App Store or TestFlight submission is needed. Version 1.10.1 is [publicly available](https://github.com/bnnastudio/banana-cloud/releases/tag/v1.10.1).

## Install the IPA with Sideloadly

1. Install [Sideloadly](https://sideloadly.io/) on your computer, following its official prerequisites.
2. Download the Banana Cloud **unsigned IPA** from [Releases](https://github.com/bnnastudio/banana-cloud/releases). An unsigned IPA cannot install by itself; Sideloadly signs it for your device.
3. Connect/unlock your iPhone and trust the computer. Choose your iPhone in Sideloadly, drag in the IPA and sign in with your Apple Account through Sideloadly's flow.
4. Choose Start. Follow any Developer Mode or developer-trust prompts on your iPhone, then open Banana Cloud.
5. Enter the server address and **Banana Cloud** credentials supplied by your administrator. Apple credentials are used by the signing tool; they are not entered into Banana Cloud.

Optional automatic refresh renews signing when your paired computer and phone are available. Free-account signing has a short lifetime, so keep refresh configured or re-sign before expiry. See [Sideloadly's refresh and update FAQ](https://sideloadly.io/faq.html) and [Apple's account overview](https://developer.apple.com/help/account/basics/about-your-developer-account/).

For an update, use the same Apple Account/team and bundle identifier. Install over the working app to keep its login, cache and pending uploads. If you previously used a custom identifier, enter that same identifier in the signing tool. Tapping the IPA in Files or AirDropping it does not install it.

## Build from source with Xcode

Requires a Mac with **Xcode 26 or newer**. There are no third-party Swift packages.

1. Open `ios/CloudPhotos.xcodeproj`. The target/scheme remain **CloudPhotos**; the installed name is **Banana Cloud**.
2. Sign in under Xcode → Settings → Accounts.
3. Select the app target → Signing & Capabilities. Enable automatic signing and select your team.
4. For a fresh install, replace `com.example.bananacloud` with a unique identifier you control. For an update, retain the installed identifier/team. The public source project has no team assigned.
5. Connect/trust the iPhone, select it as the destination and choose Product → Run. Follow any Developer Mode/developer-trust prompts.

### Does an Xcode-installed app expire?

Yes. Installing with Xcode still uses an Apple signing profile:

| Signing account | What to expect |
| --- | --- |
| Free Apple Account / Personal Team | The profile expires **7 days after issuance**. Rebuild and install again from Xcode to renew it. |
| Paid Apple Developer Program | Profiles usually last **up to a year**. The actual profile and signing certificate determine the expiry. Renew/re-sign before those expire. |

Expiry prevents the sideloaded app from opening; it does not delete the originals on your Pi. Install over the existing app using the same bundle identifier/team to retain its on-device state. Xcode does not automatically keep an installed free-account app renewed while your Mac is off; return to Xcode to rebuild/install, or use your sideloading tool's supported refresh flow.

Apple documents the [Personal Team seven-day limit](https://developer.apple.com/help/account/basics/about-your-developer-account) and [provisioning-profile expiration](https://developer.apple.com/documentation/technotes/tn3125-inside-code-signing-provisioning-profiles).

### Build commands

Compile and package without tests:

```bash
./scripts/build-ios.sh
```

Outputs: `build/DerivedData/Build/Products/Release-iphoneos/CloudPhotos.app` and `build/CloudPhotos-unsigned.ipa`.

Create a signed archive with an account already configured in Xcode:

```bash
TEAM_ID=YOUR_TEAM_ID BUNDLE_ID=com.yourname.bananacloud ./scripts/build-ios.sh
```

If `BUNDLE_ID` is omitted, the project identifier is retained. Open `build/CloudPhotos.xcarchive` in Xcode Organizer and use an export method available for your team/devices. See [Apple's archive export documentation](https://help.apple.com/xcode/mac/current/en.lproj/deva1f2ab5a2.html).

## Connection and background behaviour

Open your server address in Safari to see the welcome page and copy the address. Use private LAN HTTP at home or valid public HTTPS away from home. Internet HTTP and invalid certificates are rejected. The address can be changed in Settings → Server Address. See [remote access](remote-access.md).

Allow local network access for LAN connections. Full Photos permission is needed for whole-library backup; automatic backup starts disabled.

Prepared uploads can continue when switching apps or locking the device. Force-quitting prevents background work until relaunch. Preparing new Photos/iCloud resources needs execution time granted by iOS; for an initial large backup, keep the app open on Wi-Fi and power. See [the user guide](user-guide.md).

Device installation, signing, background-transfer and playback checks remain pending.
