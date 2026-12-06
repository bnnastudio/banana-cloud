#!/usr/bin/env python3
"""Package the compiled, unsigned app for a sideloading tool to re-sign."""
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZipFile

root = Path(__file__).resolve().parents[1]
app = root / "build/DerivedData/Build/Products/Release-iphoneos/CloudPhotos.app"
if not (app / "CloudPhotos").is_file():
    raise SystemExit("Compile the device app with scripts/build-ios.sh first.")
destination = root / "build/CloudPhotos-unsigned.ipa"
with ZipFile(destination, "w", ZIP_DEFLATED) as archive:
    for path in sorted(app.rglob("*")):
        if path.is_file():
            archive.write(path, "Payload/CloudPhotos.app/" + path.relative_to(app).as_posix())
print(f"Unsigned IPA: {destination}")
print("This IPA must be signed with a valid Apple provisioning profile before installation.")
