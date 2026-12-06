#!/usr/bin/env python3
"""Export only publication files, then create versioned archives and checksums."""
import argparse
import ast
import hashlib
import io
import json
import plistlib
import re
import shutil
import tarfile
import tempfile
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo

ROOT = Path(__file__).resolve().parents[1]
STAMP = (2026, 1, 1, 0, 0, 0)
EXPORT_MARKER = 'Banana Cloud curated publication tree\n'
FIXED = (
    'README.md', 'VERSION', 'CHANGELOG.md', 'COPYRIGHT.md', 'CONTRIBUTING.md', 'SECURITY.md',
    '.gitignore', '.env.example', 'compose.yaml', 'deploy/Caddyfile', 'setup.py',
    'docs/backend-install.md', 'docs/ios-install.md', 'docs/user-guide.md',
    'docs/architecture.md', 'docs/remote-access.md', 'docs/releases.md', 'docs/quick-start.md',
    'scripts/build-ios.sh', 'scripts/package-ios.py', 'scripts/check-release.py',
    'scripts/prepare-release.py', 'scripts/publish-draft.sh',
    'ios/CloudPhotos.xcodeproj/project.pbxproj',
    'ios/CloudPhotos.xcodeproj/xcshareddata/xcschemes/CloudPhotos.xcscheme',
)


def publication_paths():
    paths = {ROOT / name for name in FIXED}
    for folder, suffixes in (
        ('backend', {'.py', '.txt', '.html'}),
        ('ios/CloudPhotos', {'.swift', '.plist', '.xcprivacy', '.json', '.png'}),
        ('.github', {'.md', '.yml', '.yaml', ''}),
        ('releases', {'.md'}),
    ):
        for path in (ROOT / folder).rglob('*'):
            if path.is_file() and path.suffix in suffixes and '__pycache__' not in path.parts:
                paths.add(path)
    paths.add(ROOT / 'backend/Dockerfile')
    for path in sorted(paths):
        if path.is_symlink() or not path.is_file():
            raise SystemExit(f'Missing or linked publication file: {path.relative_to(ROOT)}')
        yield path


def export_source(destination):
    destination = destination.resolve()
    if not destination.is_relative_to((ROOT / 'build').resolve()):
        raise SystemExit('Export must stay inside this checkout\'s build directory.')
    if destination.exists():
        marker = destination / '.banana-cloud-export'
        if (destination / '.git').exists() or not marker.is_file() or marker.read_text() != EXPORT_MARKER:
            raise SystemExit('Refusing to overwrite an existing repository or unrecognised directory.')
        shutil.rmtree(destination)
    destination.mkdir(parents=True)
    for path in publication_paths():
        target = destination / path.relative_to(ROOT)
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(path, target)
        target.chmod(0o755 if path.suffix == '.sh' else 0o644)
    project = destination / 'ios/CloudPhotos.xcodeproj/project.pbxproj'
    text = re.sub(r'DEVELOPMENT_TEAM = [^;]*;', 'DEVELOPMENT_TEAM = "";', project.read_text())
    text = re.sub(r'PRODUCT_BUNDLE_IDENTIFIER = [^;]*;', 'PRODUCT_BUNDLE_IDENTIFIER = com.example.bananacloud;', text)
    project.write_text(text)
    (destination / '.banana-cloud-export').write_text(EXPORT_MARKER)
    return destination


def files(root):
    return sorted(p for p in root.rglob('*') if p.is_file() and p.name != '.banana-cloud-export')


def write_zip(destination, root, paths):
    with ZipFile(destination, 'w', ZIP_DEFLATED) as archive:
        for path in paths:
            entry = ZipInfo(path.relative_to(root).as_posix(), date_time=STAMP)
            entry.compress_type = ZIP_DEFLATED
            entry.external_attr = (0o100755 if path.suffix == '.sh' else 0o100644) << 16
            archive.writestr(entry, path.read_bytes())


def write_backend(destination, root):
    import gzip
    with destination.open('wb') as raw, gzip.GzipFile(fileobj=raw, mode='wb', mtime=0, filename='') as zipped, tarfile.open(fileobj=zipped, mode='w') as archive:
        paths = [p for p in files(root) if p.relative_to(root).parts[0] in ('backend', 'deploy', 'docs') or p.relative_to(root).as_posix() in ('compose.yaml', '.env.example', 'VERSION', 'COPYRIGHT.md', 'setup.py')]
        for path in paths:
            info = tarfile.TarInfo('banana-cloud/' + path.relative_to(root).as_posix())
            data = path.read_bytes()
            info.size = len(data); info.mtime = 0; info.mode = 0o644
            archive.addfile(info, io.BytesIO(data))
        data = b'# Banana Cloud backend\n\nOn a 64-bit Raspberry Pi / Debian server, run `python3 setup.py` for guided installation. Read docs/quick-start.md first. Setup uses an existing mounted drive and never formats it. Existing installations should follow docs/backend-install.md for upgrades.\n'
        info = tarfile.TarInfo('banana-cloud/README.md'); info.size = len(data); info.mode = 0o644
        archive.addfile(info, io.BytesIO(data))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--export-only', action='store_true')
    parser.add_argument('--export-dir', type=Path, default=ROOT / 'build/github/banana-cloud')
    parser.add_argument('--ipa', type=Path, default=ROOT / 'build/CloudPhotos-unsigned.ipa')
    parser.add_argument('--output', type=Path)
    parser.add_argument('--release-state', choices=('draft', 'published'), default='draft', help='Package metadata only; does not publish to GitHub')
    args = parser.parse_args()
    version = (ROOT / 'VERSION').read_text().strip()
    project = (ROOT / 'ios/CloudPhotos.xcodeproj/project.pbxproj').read_text()
    builds = set(re.findall(r'CURRENT_PROJECT_VERSION = (\d+);', project))
    if not re.fullmatch(r'\d+\.\d+\.\d+', version) or len(builds) != 1:
        raise SystemExit('Invalid version/build. Run scripts/check-release.py.')
    build = int(next(iter(builds)))
    source = export_source(args.export_dir)
    print(f'Publication source: {source}')
    if args.export_only:
        return
    if not args.ipa.is_file():
        raise SystemExit('Build an unsigned device IPA first, or pass --ipa.')
    with ZipFile(args.ipa) as archive:
        names = archive.namelist()
        if any('_CodeSignature/' in n or n.endswith('embedded.mobileprovision') for n in names):
            raise SystemExit('Public packages must not contain signing profiles/signatures.')
        info = plistlib.loads(archive.read('Payload/CloudPhotos.app/Info.plist'))
    expected = (version, str(build), 'Banana Cloud')
    if (info['CFBundleShortVersionString'], info['CFBundleVersion'], info['CFBundleDisplayName']) != expected:
        raise SystemExit('IPA name/version/build differs from the release source.')
    if info['CFBundleIdentifier'] != 'com.example.bananacloud':
        raise SystemExit('Build the curated public project for public assets; keep your installed app identifier for private updates.')
    output = (args.output or ROOT / 'build/releases' / f'v{version}').resolve()
    if not output.is_relative_to((ROOT / 'build').resolve()) or output == source or source.is_relative_to(output) or output.is_relative_to(source):
        raise SystemExit('Asset output must be separate from the source export and inside build/.')
    output.mkdir(parents=True, exist_ok=True)
    ipa_name = f'BananaCloud-v{version}-build{build}-unsigned.ipa'
    shutil.copyfile(args.ipa, output / ipa_name)
    write_zip(output / f'banana-cloud-source-v{version}.zip', source, files(source))
    write_backend(output / f'banana-cloud-backend-v{version}.tar.gz', source)
    manifest = {
        'name': 'Banana Cloud', 'version': version, 'ios_build': build, 'backend_version': version,
        'database_schema': 4, 'minimum_ios': '18.0', 'build_requires': 'Xcode 26+',
        'ipa': ipa_name, 'signed': False, 'bundle_identifier': info['CFBundleIdentifier'],
        'release_state': args.release_state, 'license': None,
        'verification': {'device_compile': True, 'packaged': True, 'functional_tests_run': False,
                         'pending': ['guided server installation', 'Docker package setup', 'first administrator creation', 'device installation', 'horizontal swipe/cancellation', 'video playback/dismiss', 'uploads/background lifecycle', 'permissions and deletion']},
    }
    (output / 'release.json').write_text(json.dumps(manifest, indent=2) + '\n')
    names = [ipa_name, f'banana-cloud-source-v{version}.zip', f'banana-cloud-backend-v{version}.tar.gz', 'release.json']
    sums = [f'{hashlib.sha256((output / name).read_bytes()).hexdigest()}  {name}' for name in sorted(names)]
    (output / 'SHA256SUMS').write_text('\n'.join(sums) + '\n')
    print(f'Release assets ({args.release_state} metadata): {output}')
    print('No application tests were run. Nothing has been uploaded or published.')


if __name__ == '__main__':
    main()
