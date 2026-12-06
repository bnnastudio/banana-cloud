#!/usr/bin/env python3
"""Guided first installation of Banana Cloud on a Linux server."""
import argparse
import hashlib
import ipaddress
import json
import os
import platform
import re
import shlex
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent
STATE = ROOT / '.banana-cloud-setup.json'
LOG = ROOT / 'banana-cloud-setup.log'
DOCKER = ['docker']
PROJECT = 'banana-cloud'


class SetupError(Exception):
    pass


def ask(message, default=None):
    suffix = f' [{default}]' if default is not None else ''
    value = input(message + suffix + ': ').strip()
    return value or default or ''


def confirm(message):
    return ask(message + ' (y/N)').lower() in ('y', 'yes')


def save_state(plan):
    with tempfile.NamedTemporaryFile(mode='w', dir=ROOT, prefix='.banana-cloud-setup-', delete=False) as output:
        temporary = Path(output.name)
        json.dump(plan, output, indent=2)
        output.write('\n')
        output.flush()
        os.fsync(output.fileno())
    try:
        os.replace(temporary, STATE)
    finally:
        temporary.unlink(missing_ok=True)


def command(args, quiet=False, interactive=False, check=True):
    if interactive:
        result = subprocess.run(args, cwd=ROOT)
    elif quiet:
        with LOG.open('a') as log:
            result = subprocess.run(args, cwd=ROOT, stdout=log, stderr=subprocess.STDOUT)
    else:
        result = subprocess.run(args, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    if check and result.returncode:
        if not quiet and not interactive and result.stderr:
            with LOG.open('a') as log:
                log.write(result.stderr)
        raise SetupError(f'This step could not finish. Details: {LOG}' if quiet else 'The command could not finish. Check Docker access and the message above.')
    return result


def sudo():
    if not shutil.which('sudo'):
        raise SetupError('sudo is required for this step. Ask the server administrator for help.')
    command(['sudo', '-v'], interactive=True)
    return ['sudo']


def install_docker():
    values = {}
    for line in Path('/etc/os-release').read_text().splitlines():
        if '=' in line:
            key, value = line.split('=', 1)
            values[key] = shlex.split(value)[0] if value else ''
    if values.get('ID') not in ('debian', 'raspbian') or values.get('VERSION_CODENAME') not in ('bookworm', 'trixie'):
        raise SetupError('Install Docker Engine and its Compose plugin using https://docs.docker.com/engine/install/ for your OS, then run setup again.')
    arch = command(['dpkg', '--print-architecture']).stdout.strip()
    if arch not in ('arm64', 'amd64'):
        raise SetupError('The guided installer needs 64-bit Raspberry Pi OS / Debian (arm64 or amd64).')
    print('\nDocker runs the server and its media tools. It is not installed yet.')
    if not confirm('Install Docker Engine and Compose from Docker\'s official Debian repository'):
        raise SetupError('No Docker packages were installed. Install Docker first, then run setup again.')
    privileged = sudo()
    # Existing package conflicts are left for the administrator; never remove software automatically.
    conflicts = command(['dpkg-query', '-W', '-f=${db:Status-Status} ${binary:Package}\\n', 'docker.io', 'podman-docker', 'containerd', 'runc'], check=False).stdout
    if any(line.startswith('installed ') for line in conflicts.splitlines()):
        raise SetupError('Existing container packages need review. Follow Docker\'s Debian installation guide; no packages were removed.')
    command(privileged + ['apt-get', 'update'], quiet=True)
    command(privileged + ['apt-get', 'install', '-y', 'ca-certificates', 'curl'], quiet=True)
    key = Path('/etc/apt/keyrings/docker.asc')
    sources = (Path('/etc/apt/sources.list.d/docker.sources'), Path('/etc/apt/sources.list.d/docker.list'))
    if not any(path.exists() for path in sources):
        with tempfile.TemporaryDirectory(prefix='banana-cloud-docker-') as scratch:
            key_file = Path(scratch) / 'docker.asc'
            request = urllib.request.Request('https://download.docker.com/linux/debian/gpg', headers={'User-Agent': 'BananaCloud-Setup'})
            with urllib.request.urlopen(request, timeout=30) as response:
                key_file.write_bytes(response.read())
            source_file = Path(scratch) / 'docker.sources'
            source_file.write_text('Types: deb\nURIs: https://download.docker.com/linux/debian\n'
                                   f'Suites: {values["VERSION_CODENAME"]}\nComponents: stable\nArchitectures: {arch}\n'
                                   'Signed-By: /etc/apt/keyrings/docker.asc\n')
            command(privileged + ['install', '-d', '-m', '0755', '/etc/apt/keyrings'], quiet=True)
            if not key.exists():
                command(privileged + ['install', '-m', '0644', str(key_file), str(key)], quiet=True)
            command(privileged + ['install', '-m', '0644', str(source_file), str(sources[0])], quiet=True)
    print('Installing Docker. This can take a few minutes…', flush=True)
    command(privileged + ['apt-get', 'update'], quiet=True)
    command(privileged + ['apt-get', 'install', '-y', 'docker-ce', 'docker-ce-cli', 'containerd.io', 'docker-buildx-plugin', 'docker-compose-plugin'], quiet=True)
    command(privileged + ['systemctl', 'enable', '--now', 'docker'], quiet=True)


def prepare_docker():
    global DOCKER
    if not shutil.which('docker'):
        install_docker()
    if command(DOCKER + ['info'], check=False).returncode:
        print('Docker needs administrator access. Your system password may be requested.')
        DOCKER = sudo() + ['docker']
        command(DOCKER + ['info'])
    command(DOCKER + ['compose', 'version'])
    host = command(DOCKER + ['context', 'inspect', '--format', '{{.Endpoints.docker.Host}}']).stdout.strip()
    if os.environ.get('DOCKER_HOST') and not os.environ.get('DOCKER_CONTEXT'):
        host = os.environ['DOCKER_HOST']
    if not host.startswith('unix://'):
        raise SetupError('Use Docker on this server. Remote Docker contexts cannot safely use the selected local drive.')
    info = json.loads(command(DOCKER + ['info', '--format', '{{json .}}']).stdout)
    if any('rootless' in option for option in info.get('SecurityOptions', [])):
        raise SetupError('Rootless Docker needs a custom storage/user mapping. Use the advanced server guide for this host.')
    ids = command(DOCKER + ['ps', '-aq', '--filter', 'label=com.docker.compose.project=' + PROJECT]).stdout.split()
    for identifier in ids:
        working = command(DOCKER + ['inspect', '--format', '{{ index .Config.Labels "com.docker.compose.project.working_dir" }}', identifier]).stdout.strip()
        if Path(working).resolve() != ROOT:
            raise SetupError('A Banana Cloud deployment already uses this Docker project name. Use its original folder to manage it.')


def mounted_drives():
    result = command(['findmnt', '--json', '--list', '--output', 'TARGET,SOURCE,FSTYPE,OPTIONS,UUID,MAJ:MIN'])
    rows = json.loads(result.stdout)['filesystems']
    root = next(row for row in rows if row['target'] == '/')
    return [row for row in rows if str(row.get('source', '')).startswith('/dev/')
            and row.get('uuid') and row.get('maj:min') != root.get('maj:min')
            and row['target'] not in ('/', '/boot', '/boot/firmware')
            and not row['target'].startswith(('/proc/', '/sys/', '/dev/', '/run/docker/'))
            and 'ro' not in row.get('options', '').split(',')]


def validate_mount(plan):
    for row in mounted_drives():
        if Path(row['target']).resolve() == Path(plan['mount']).resolve() and row['uuid'] == plan['uuid']:
            data = Path(plan['data'])
            if not data.resolve().is_relative_to(Path(row['target']).resolve()) or data.resolve() == Path(row['target']).resolve():
                break
            return
    raise SetupError('The selected drive is no longer mounted in the expected place. Reconnect/mount it and run setup again.')


def new_plan():
    drives = mounted_drives()
    if not drives:
        raise SetupError('No writable mounted data drive was found. Connect and mount your drive, then run setup again. No drive was changed.')
    print('\n2 of 4 · Choose storage\n')
    for index, row in enumerate(drives, 1):
        free = shutil.disk_usage(row['target']).free / 1e9
        print(f'  {index}. {row["target"]} · {free:.0f} GB free · {row["fstype"]}')
    while True:
        choice = ask('Drive number', '1' if len(drives) == 1 else None)
        if choice.isdigit() and 1 <= int(choice) <= len(drives):
            drive = drives[int(choice) - 1]
            break
        print('Enter a number from the list.')
    data = Path(drive['target']).resolve() / 'BananaCloud'
    if any(character in str(data) for character in "\r\n$`'\\"):
        raise SetupError('Use a mount path without quotes, backslashes, dollar signs or newlines. The advanced guide explains mount configuration.')
    if data.is_symlink() or (data.exists() and (not data.is_dir() or any(data.iterdir()))):
        raise SetupError('That drive already has a BananaCloud folder containing files. Use the existing installation; this installer will not overwrite it.')
    for candidate in ('CloudPhotos', 'cloudphotos', 'banana-cloud'):
        if (Path(drive['target']) / candidate / 'library.sqlite3').exists():
            raise SetupError('An existing library was found on this drive. Follow the upgrade guide to keep using it; a second library was not created.')
    port = 8000
    while True:
        value = ask('Server port', str(port))
        if not value.isdigit() or not 1024 <= int(value) <= 65535:
            print('Choose a port between 1024 and 65535. Usually 8000 is correct.'); continue
        port = int(value)
        try:
            with socket.socket() as probe:
                probe.bind(('0.0.0.0', port))
            break
        except OSError:
            print('That port is already in use. Choose another port.')
    plan = {'format': 1, 'version': (ROOT / 'VERSION').read_text().strip(), 'mount': str(Path(drive['target']).resolve()), 'uuid': drive['uuid'], 'data': str(data),
            'port': port, 'uid': os.getuid(), 'gid': os.getgid()}
    print(f'\nNew library folder: {data}\nHome-network port: {port}\nExisting files stay in place. The drive will not be formatted.')
    if not confirm('Create this library and start installation'):
        raise SetupError('Setup cancelled before creating a library or configuration.')
    validate_mount(plan)
    data.mkdir(exist_ok=True)
    try:
        with tempfile.NamedTemporaryFile(dir=data):
            pass
        (data / '.cloudphotos-volume').touch(exist_ok=False)
    except OSError as error:
        raise SetupError('The drive is not writable by your Linux user. Check its mount permissions, then run setup again.') from error
    config = (f"SSD_PATH='{data}'\nPUID={plan['uid']}\nPGID={plan['gid']}\nHOST_BIND=0.0.0.0\n"
              f'API_PORT={port}\nCOMPOSE_PROJECT_NAME={PROJECT}\nPHOTOS_DOMAIN=photos.example.com\n')
    plan['env_sha256'] = hashlib.sha256(config.encode()).hexdigest()
    # State precedes .env so a partial write can be inspected without overwriting an installation.
    save_state(plan)
    with (ROOT / '.env').open('x') as output:
        output.write(config)
    return plan


def compose(*args):
    return DOCKER + ['compose', '--project-name', PROJECT, '--project-directory', str(ROOT), *args]


def addresses(port):
    host = socket.gethostname().split('.')[0]
    result = [f'http://{host}.local:{port}'] if re.fullmatch(r'[A-Za-z0-9-]+', host) else []
    output = command(['hostname', '-I'], check=False).stdout
    for value in output.split():
        try:
            ip = ipaddress.ip_address(value)
            if ip.version == 4 and ip.is_private and not ip.is_loopback and not ip.is_link_local:
                result.append(f'http://{ip}:{port}')
        except ValueError:
            pass
    return list(dict.fromkeys(result))


def show_connection(plan):
    print('\n✓ Banana Cloud is ready.\n\nOn your iPhone, join the same home Wi-Fi and open one of these addresses in Safari:\n')
    for address in addresses(plan['port']):
        print('  ' + address)
    print('\nThe welcome page explains how to install the app and copy your server address.\n'
          'Sign in using the administrator email and password you created. Add family accounts in Settings → Manage Family.\n'
          'Family storage starts at 0 GB until you allocate it. For away-from-home access, follow docs/remote-access.md.\n'
          'Keep the data drive mounted before Docker starts after a reboot; see docs/backend-install.md.\n')


def main():
    parser = argparse.ArgumentParser(description='Install a new Banana Cloud server with guided drive selection and account setup. Existing installations are not upgraded or overwritten.')
    parser.add_argument('--version', action='version', version=(ROOT / 'VERSION').read_text().strip())
    parser.parse_args()
    if platform.system() != 'Linux' or sys.maxsize <= 2**32:
        raise SetupError('Run this installer on your 64-bit Raspberry Pi / Linux server. On a Mac or PC, follow docs/quick-start.md to install the iPhone app.')
    if not sys.stdin.isatty():
        raise SetupError('Run python3 setup.py in an interactive terminal so passwords can be entered privately.')
    if os.getuid() == 0:
        raise SetupError('Run python3 setup.py as your normal Linux user. Setup will request sudo only when needed.')
    if not shutil.which('findmnt'):
        raise SetupError('Install the util-linux package (findmnt), then run setup again.')
    os.umask(0o077)
    print('\n  🍌 Banana Cloud · Guided setup\n\n1 of 4 · Prepare the server\n')
    if (ROOT / '.env').exists():
        if not STATE.exists():
            raise SetupError('This folder already has server settings. Use the existing installation or the advanced upgrade guide; no settings were changed.')
        plan = json.loads(STATE.read_text())
        if plan.get('format') != 1 or hashlib.sha256((ROOT / '.env').read_bytes()).hexdigest() != plan.get('env_sha256'):
            raise SetupError('Server settings have changed since guided setup. Use docs/backend-install.md to manage this installation.')
        validate_mount(plan)
        if not (Path(plan['data']) / '.cloudphotos-volume').is_file():
            raise SetupError('The library marker is missing. Check the drive; do not recreate markers on an unmounted path.')
        if plan.get('complete'):
            print('Guided setup is already complete. Use the advanced server guide for updates.')
            show_connection(plan)
            return
        if plan.get('version') != (ROOT / 'VERSION').read_text().strip():
            raise SetupError('The downloaded version changed during setup. Use the advanced server guide before changing an existing server.')
        print('Resuming your saved setup. Existing settings and accounts will be kept.')
    else:
        if STATE.exists():
            raise SetupError('A partial setup record exists without .env. Review the saved setup before continuing; it was not overwritten.')
        plan = None
    prepare_docker()
    if plan is None:
        plan = new_plan()
    validate_mount(plan)
    print('\n3 of 4 · Start Banana Cloud\n\nPreparing the server. The first download/build can take several minutes…', flush=True)
    command(compose('up', '-d', '--build', 'api'), quiet=True)
    for attempt in range(45):
        try:
            with urllib.request.urlopen(f'http://127.0.0.1:{plan["port"]}/health', timeout=2) as response:
                if json.load(response).get('status') == 'ok':
                    break
        except (OSError, ValueError):
            pass
        time.sleep(2)
    else:
        raise SetupError(f'The server has not become ready. See {LOG} and run Docker Compose logs. You can run setup again to resume.')
    validate_mount(plan)
    print('\n4 of 4 · Create your administrator\n')
    count_code = 'import json; from cloudphotos.db import connection; db=connection(); c=db.__enter__(); print(json.dumps({"users":c.execute("SELECT COUNT(*) FROM users").fetchone()[0],"admins":c.execute("SELECT COUNT(*) FROM users WHERE is_admin=1 AND disabled=0").fetchone()[0]})); db.__exit__(None,None,None)'
    accounts = json.loads(command(compose('exec', '-T', 'api', 'python', '-c', count_code)).stdout)
    count = accounts['users']
    if count and not accounts['admins']:
        raise SetupError('Accounts exist without an active administrator. Use the local make-admin command in the advanced guide; setup did not change those accounts.')
    if count == 0:
        while True:
            email = ask('Your email address')
            if '@' in email and len(email) <= 254:
                break
            print('Enter the email address you will use to sign in.')
        maximum = max(0, int((shutil.disk_usage(plan['data']).free - 268435456) / 1e9))
        if maximum < 1:
            raise SetupError('At least 1 GB of free library space is needed to create your allowance.')
        while True:
            quota = ask('Your personal allowance in GB', str(min(200, maximum)))
            if quota.isdigit() and 1 <= int(quota) <= maximum:
                break
            print(f'Choose an allowance from 1 to {maximum} GB.')
        print('Choose your Banana Cloud password at the hidden prompt below.')
        command(compose('exec', 'api', 'python', '-m', 'cloudphotos.admin', 'setup-admin', email, '--quota-gb', quota), interactive=True)
    else:
        print('An account already exists. Sign in with your existing administrator; no accounts or passwords were changed.')
    plan['complete'] = True
    save_state(plan)
    show_connection(plan)


if __name__ == '__main__':
    try:
        main()
    except (SetupError, OSError, ValueError, KeyError) as error:
        print(f'\nSetup paused: {error}\nYour existing library files were not removed.', file=sys.stderr)
        sys.exit(1)
    except (KeyboardInterrupt, EOFError):
        print('\nSetup paused. Run python3 setup.py again when ready.', file=sys.stderr)
        sys.exit(130)
