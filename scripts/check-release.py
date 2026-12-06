#!/usr/bin/env python3
"""Read-only source, version and package checks. Does not run application tests."""
import ast
import json
import plistlib
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
version = (ROOT / 'VERSION').read_text().strip()
if not re.fullmatch(r'\d+\.\d+\.\d+', version):
    raise SystemExit('VERSION must use major.minor.patch.')
project = (ROOT / 'ios/CloudPhotos.xcodeproj/project.pbxproj').read_text()
versions = re.findall(r'MARKETING_VERSION = ([^;]+);', project)
builds = re.findall(r'CURRENT_PROJECT_VERSION = (\d+);', project)
assert versions and set(versions) == {version}, 'Xcode version differs from VERSION'
assert builds and len(set(builds)) == 1, 'Xcode build numbers differ'
module = ast.parse((ROOT / 'backend/cloudphotos/__init__.py').read_text())
backend_version = next(ast.literal_eval(n.value) for n in module.body if isinstance(n, ast.Assign) and any(isinstance(t, ast.Name) and t.id == '__version__' for t in n.targets))
assert backend_version == version, 'Backend version differs from VERSION'
ast.parse((ROOT / 'setup.py').read_text(), filename='setup.py')
for directory in ('backend', 'scripts'):
    for path in (ROOT / directory).rglob('*.py'):
        if '__pycache__' not in path.parts:
            ast.parse(path.read_text(), filename=str(path))
with (ROOT / 'ios/CloudPhotos/Resources/Info.plist').open('rb') as handle:
    info = plistlib.load(handle)
assert info['CFBundleDisplayName'] == 'Banana Cloud'
assert (ROOT / f'releases/v{version}.md').is_file(), 'Release notes missing'
assert not (ROOT / 'LICENSE').exists(), 'Review licensing before changing the release policy'
print(json.dumps({'version': version, 'build': int(builds[0]), 'display_name': info['CFBundleDisplayName'], 'checks': 'source syntax and version consistency only; no application tests'}, indent=2))
