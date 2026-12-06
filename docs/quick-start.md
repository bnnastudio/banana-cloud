# Start using Banana Cloud

**Joining someone else's family cloud?** Start at [Install on your iPhone](#2-install-on-your-iphone). Only one person needs to set up the server.

## 1. Set up your cloud

You need a Raspberry Pi / Linux server with a **64-bit OS**, an attached drive that is **already mounted**, and an Internet connection for the initial download. Use your normal Linux account. Your drive's existing files stay in place; the installer does not format it.

Download and extract the [server package](https://github.com/bnnastudio/banana-cloud/releases/download/v1.10.1/banana-cloud-backend-v1.10.1.tar.gz) (or the [source ZIP](https://github.com/bnnastudio/banana-cloud/archive/refs/heads/main.zip)), open a terminal in the extracted folder **on the Pi**, and run:

```bash
python3 setup.py
```

If you prefer Git and already have it installed:

```bash
git clone https://github.com/bnnastudio/banana-cloud.git
cd banana-cloud
python3 setup.py
```

The installer walks you through:

1. **Prepare the server.** Reuse Docker, or approve its installation from Docker's official repository on supported Raspberry Pi OS / Debian 12 or 13.
2. **Choose storage.** Pick your mounted drive from the list. Setup creates a dedicated `BananaCloud` folder, checks free space and saves the settings for you.
3. **Start Banana Cloud.** The first download/build can take several minutes. You do not need to edit a configuration file.
4. **Create your administrator.** Enter your email, allowance and a new Banana Cloud password at a hidden prompt.

At the end, setup shows your server address, such as `http://your-pi.local:8000`. Open it in Safari on your iPhone, on the same home Wi-Fi. The welcome page helps you install the app and copy the address.

If setup is interrupted, run the same command in the same folder to resume. Finished setups are not restarted or upgraded by rerunning the wizard. An existing `.env` or library is not overwritten. If your drive is not mounted yet, use [the storage section of the server guide](backend-install.md#identify-and-mount-the-existing-drive).

Keep the drive mounted before Docker starts after a reboot. The installer does not change your disk format, mount settings, router or DNS. [Remote access](remote-access.md) is a separate step when you're ready to connect away from home.

## 2. Install on your iPhone

**You do not need Xcode if you use the prebuilt IPA.** You need a Mac or Windows computer for the initial signing/install, your iPhone with iOS 18+, a USB cable and your Apple Account.

**[Download the iPhone app (.ipa)](https://github.com/bnnastudio/banana-cloud/releases/download/v1.10.1/BananaCloud-v1.10.1-build16-unsigned.ipa)** from the public [1.10.1 release](https://github.com/bnnastudio/banana-cloud/releases/tag/v1.10.1). If you prefer to build it yourself, use [the Xcode instructions](ios-install.md#build-from-source-with-xcode).

1. On your computer, download **Sideloadly** from [sideloadly.io](https://sideloadly.io/). Follow its prerequisites for your computer; Windows needs the Apple components linked by Sideloadly.
2. Download `BananaCloud-…-unsigned.ipa` from [Banana Cloud Releases](https://github.com/bnnastudio/banana-cloud/releases). Choose the **IPA**, not a source/backend archive.
3. Connect and unlock your iPhone. Tap **Trust** if it asks to trust the computer.
4. Open Sideloadly, select your **iPhone**, drag in the IPA, sign in with your Apple Account and choose **Start**. Enter Apple credentials only in the signing tool's own flow.
5. Follow the iPhone's prompts to enable **Developer Mode** and trust the developer if required. Launch **Banana Cloud**.

Sideloadly signs the unsigned download for your device; no App Store or TestFlight is involved. Signing needs renewal. Its optional automatic refresh can handle renewal when your paired computer and iPhone are connected/available. See [Sideloadly's installation and refresh information](https://sideloadly.io/faq.html).

For an update, use the same Apple Account and bundle identifier, and install over the existing app. Keep your previous custom identifier if you used one. Do not delete the working app to update it. See [iPhone installation details](ios-install.md).

## 3. Connect and add your first photos

1. Open your server's welcome page and tap **Copy address**, or ask your administrator for the address.
2. In Banana Cloud, paste it into **Server**, enter your Banana Cloud email/password and tap **Sign In**. These are the credentials created on your server.
3. Tap **+** to add photos. Allow Photos access if you want already-added badges or automatic backup.

The administrator can add people in **Settings → Manage Family**. Personal accounts normally have 200 GB; Family has a separate allowance that the administrator must allocate before uploads. Each person keeps a private Library alongside the shared Family library.

For a large first backup, keep the app open on Wi-Fi and power. Prepared transfers can continue when switching apps or locking the phone; force-quitting pauses background work until relaunch.

## If something gets stuck

| What you see | What to do |
| --- | --- |
| No drive listed | Mount the attached drive first. Setup never guesses or formats a disk. |
| Drive permission error | Make the dedicated data folder writable by your Linux user; see the advanced storage guide. Avoid changing permissions across the whole drive. |
| Setup paused during download/build | Read `banana-cloud-setup.log` in the project folder, fix the reported issue and run `python3 setup.py` again. |
| Existing settings/library detected | Keep using the existing installation. Follow the backup-first [upgrade guide](backend-install.md#back-up-before-upgrading). |
| iPhone isn't shown in Sideloadly | Unlock it, reconnect the cable, trust the computer and check Sideloadly's official prerequisites. |
| App opens but sign-in fails | Check the server address and use your Banana Cloud account, rather than your Apple Account. |
| Works at home only | Set up [public HTTPS](remote-access.md) before connecting from mobile data. |

Installer execution, Docker installation and device signing checks remain deferred. Source, compilation and packaging checks have passed; end-to-end installation has not been exercised.
