# Install the server

**For a new installation, start with [the guided quick start](quick-start.md).** Run `python3 setup.py` from the extracted project on your Pi. This guide covers manual setup and existing-server upgrades.

The installer is for first setup only: it uses an existing mounted drive, saves `.env` and a private setup record, and creates the first administrator through a local hidden password prompt. It does not expose a public account-creation page. Existing installations are not overwritten or upgraded.

Banana Cloud stores unchanged originals and a SQLite database in one data directory on an existing mounted drive. These instructions create an application folder; they do not format, repartition or repair the drive.

## Requirements

Use a 64-bit Linux OS, Docker Engine and the Docker Compose plugin. A Raspberry Pi 4/5 with 4 GB RAM and a reliable power supply is a practical starting point. Video preview generation can take time on a Pi. See [Docker's Debian installation guide](https://docs.docker.com/engine/install/debian/) for the host setup; choose the instructions matching your OS and architecture.

Extract the backend release package, or clone this repository. Run Compose from the directory containing `compose.yaml`. Commands below assume a Compose-managed installation; if an existing systemd service manages your container, use that service when stopping/starting it so it does not restart during a backup.

## Identify and mount the existing drive

Read the current layout first:

```bash
lsblk -o NAME,SIZE,FSTYPE,LABEL,UUID,MOUNTPOINTS
findmnt
```

Identify the intended partition by capacity, filesystem and UUID. Reuse its current mount if suitable. Do not copy a device name from an example or run formatting commands. If it is unmounted, arrange a persistent mount using its existing filesystem's supported driver and UUID. Filesystem ownership and mount options vary for ext4, NTFS and exFAT; confirm the chosen service UID can write without changing unrelated files.

The following example assumes the drive is **already mounted** at `/mnt/photos-drive`. Replace that example path with your actual mount. `mountpoint` must succeed before creating the folder:

```bash
mountpoint -q /mnt/photos-drive || exit 1
mkdir -p /mnt/photos-drive/banana-cloud
touch /mnt/photos-drive/banana-cloud/.cloudphotos-volume
```

Use a dedicated folder with permission for the `PUID`/`PGID` configured below. Avoid recursive permission changes on the whole drive. The marker is a startup guard; it does not continuously prove that a mount is healthy. Do not place the marker in an unmounted directory on the Pi's system card.

For unattended operation, configure the host to mount the drive before starting Banana Cloud and stop the service before disconnecting it. Compose refuses to create a missing data source path and the backend refuses startup without the marker. Never unplug a mounted drive while it is being used.

## Configure and start

```bash
cp .env.example .env
id -u
id -g
```

Edit `.env`:

```dotenv
SSD_PATH=/mnt/photos-drive/banana-cloud
PUID=1000
PGID=1000
HOST_BIND=0.0.0.0
API_PORT=8000
PHOTOS_DOMAIN=photos.example.com
```

Use your host user/group IDs. `0.0.0.0` is for trusted LAN-only access; restrict port 8000 to your LAN in the host firewall and do not forward it on your router. For public access behind the included HTTPS proxy, use `HOST_BIND=127.0.0.1` and follow [remote access](remote-access.md).

```bash
docker compose up -d --build api
docker compose ps
docker compose logs --tail=80 api
curl --fail http://127.0.0.1:8000/health
```

The first image build downloads dependencies and may take several minutes. Only one API process/container may use a data directory. No accounts are created automatically.

## Accounts and allocations

Create an account through a hidden terminal password prompt, then promote your first administrator:

```bash
docker compose exec api python -m cloudphotos.admin setup-admin owner@example.com --quota-gb 200
```

`setup-admin` creates the first administrator atomically and refuses if any accounts already exist. For later members, use the app or `add-user`. Passwords must be at least 12 characters. Do not put them in command arguments, release files or issue reports.

Sign in through the iOS app. The administrator can manage household accounts and allowances from **Settings → Manage Family**. Personal photos, videos and Files share a default allowance of **200 decimal GB** per new user. The shared Family library has a separate allowance and starts at **0 GB** until allocated by an administrator. All allocations must fit available drive capacity; an allowance is a logical limit rather than a reserved disk partition.

Other terminal commands:

```bash
docker compose exec api python -m cloudphotos.admin list-users
docker compose exec api python -m cloudphotos.admin set-quota person@example.com 200
docker compose exec api python -m cloudphotos.admin set-password person@example.com
docker compose exec api python -m cloudphotos.admin disable-user person@example.com
```

Disabling a user or resetting their password revokes sessions. Do not remove the last active administrator. Disabling an account keeps its stored originals; it is not permanent data erasure.

## Back up before upgrading

Keep an independent backup of the **entire data directory**, including originals, Files, SQLite and its journals. A backup on the same drive does not protect against drive failure. Keep the backup private and consider an offline or off-site copy.

For a Compose-managed server, stop the API while copying. Stop the owning systemd service instead if one manages the container:

```bash
docker compose stop api
# Copy the complete data directory to a separate mounted backup drive.
# Verify the copy before restarting or changing the deployment.
docker compose start api
```

Do not copy only `library.sqlite3` from a running server. Do not point two server instances at the same live directory. Restore checks should use a separate copy; never overwrite a live library as an experiment.

To update after a complete backup:

1. Save your `.env`, proxy configuration and previous source/container image.
2. Download/extract the new backend package into a separate directory. Keep its `.env` private and point it at the **same existing data directory**. Use the same Compose project name as the old deployment so a second server is not started.
3. Read the release notes for migration/compatibility changes. Build the new API image before stopping the old service where practical.
4. Stop the old API through its owning service. Start the new deployment and check its health/logs before uploading.
5. Keep the previous image/source and backup until satisfied. Database migrations may prevent rollback to old code; restore the entire matching backup only with the server stopped.

For an existing source checkout using the same Compose project/directory, after the backup and code update:

```bash
docker compose build api
docker compose stop api
docker compose up -d --no-deps api
docker compose logs --tail=80 api
```

Version 1.10.1 retains schema 4 from 1.9.0. No disk formatting is required. The client can continue using backend 1.9.0.
