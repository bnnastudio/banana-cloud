import asyncio
import json
import logging
import math
import re
import subprocess
import shutil
import uuid
from datetime import datetime, timezone
from PIL import Image, ImageOps
from pillow_heif import register_heif_opener
from .db import connection, original_path, preview_path
from .config import settings

register_heif_opener()
Image.MAX_IMAGE_PIXELS = 120_000_000
log = logging.getLogger(__name__)


def iso_now():
    return datetime.now(timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")


def normalize_date(value):
    try:
        value = value.strip().replace("Z", "+00:00")
        if re.match(r"^\d{4}:\d{2}:\d{2} ", value):
            value = value[:10].replace(":", "-") + "T" + value[11:]
        date = datetime.fromisoformat(value)
        # EXIF frequently has no timezone; preserve the wall time as UTC in that case.
        if date.tzinfo is None:
            date = date.replace(tzinfo=timezone.utc)
        return date.astimezone(timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")
    except (ValueError, AttributeError):
        return None


def gps_coordinate(value, reference):
    result = float(value[0]) + float(value[1]) / 60 + float(value[2]) / 3600
    return -result if reference in ("S", "W", b"S", b"W") else result


def make_previews(image, user_id, media_id):
    image = ImageOps.exif_transpose(image)
    # Composite transparent images onto black rather than dropping alpha arbitrarily.
    if image.mode in ("RGBA", "LA") or "transparency" in image.info:
        rgba = image.convert("RGBA")
        background = Image.new("RGBA", rgba.size, "black")
        image = Image.alpha_composite(background, rgba).convert("RGB")
    else:
        image = image.convert("RGB")
    for kind, dimension, quality in (("thumb", 480, 80), ("screen", 1280, 82), ("display", 2560, 88)):
        output = preview_path(user_id, media_id, kind)
        output.parent.mkdir(parents=True, exist_ok=True)
        copy = image.copy()
        copy.thumbnail((dimension, dimension), Image.Resampling.LANCZOS)
        temp = output.with_suffix(".tmp")
        copy.save(temp, "JPEG", quality=quality, optimize=True)
        temp.replace(output)


def make_screen_preview(user_id, media_id):
    output = preview_path(user_id, media_id, 'screen')
    source = preview_path(user_id, media_id, 'display')
    if output.is_file() or not source.is_file() or shutil.disk_usage(settings.data).free < settings.reserve_bytes + 4 * 1024**2:
        return output
    temporary = output.with_name(output.name + '.' + uuid.uuid4().hex + '.tmp')
    try:
        with Image.open(source) as image:
            image.thumbnail((1280, 1280), Image.Resampling.LANCZOS)
            image.save(temporary, 'JPEG', quality=82)
        temporary.replace(output)
    finally:
        temporary.unlink(missing_ok=True)
    return output


def photo_metadata(path):
    with Image.open(path) as image:
        exif = image.getexif()
        details = exif.get_ifd(34665) if 34665 in exif else {}
        gps = exif.get_ifd(34853) if 34853 in exif else {}
        info = {"width": image.width, "height": image.height}
        if exif.get(274) in (5, 6, 7, 8):
            info["width"], info["height"] = image.height, image.width
        captured = normalize_date(details.get(36867) or exif.get(306) or "")
        offset = details.get(36881)
        if offset and details.get(36867):
            captured = normalize_date(str(details[36867]) + str(offset)) or captured
        if captured:
            info["captured_at"] = captured
        camera = " ".join(str(exif.get(key, "")).strip() for key in (271, 272)).strip()
        if camera:
            info["camera"] = camera
        try:
            latitude = gps_coordinate(gps[2], gps[1])
            longitude = gps_coordinate(gps[4], gps[3])
            if math.isfinite(latitude) and math.isfinite(longitude) and abs(latitude) <= 90 and abs(longitude) <= 180:
                info.update(latitude=latitude, longitude=longitude)
        except (KeyError, ValueError, TypeError, ZeroDivisionError):
            pass
        # Extract original dimensions first, then shrink before making more copies.
        # JPEG draft decoding and bounded preview copies reduce memory use on a Pi.
        image.draft("RGB", (2560, 2560))
        image.thumbnail((2560, 2560), Image.Resampling.LANCZOS)
        return info, image.copy()


def video_metadata(path):
    result = subprocess.run(
        ["ffprobe", "-v", "error", "-show_format", "-show_streams", "-of", "json", str(path)],
        capture_output=True, timeout=60, check=True,
    )
    probe = json.loads(result.stdout)
    stream = next(s for s in probe["streams"] if s.get("codec_type") == "video")
    tags = {**probe.get("format", {}).get("tags", {}), **stream.get("tags", {})}
    duration = float(probe.get("format", {}).get("duration", 0))
    info = {"width": int(stream["width"]), "height": int(stream["height"]),
            "duration": duration if math.isfinite(duration) else 0}
    rotation = next((side.get("rotation", 0) for side in stream.get("side_data_list", []) if "rotation" in side), tags.get("rotate", 0))
    if abs(int(float(rotation))) % 180 == 90:
        info["width"], info["height"] = info["height"], info["width"]
    captured = normalize_date(tags.get("com.apple.quicktime.creationdate") or tags.get("creation_time", ""))
    if captured:
        info["captured_at"] = captured
    location = tags.get("com.apple.quicktime.location.ISO6709") or tags.get("location", "")
    match = re.match(r"([+-]\d+(?:\.\d+)?)([+-]\d+(?:\.\d+)?)", location)
    if match:
        lat, lon = map(float, match.groups())
        if abs(lat) <= 90 and abs(lon) <= 180:
            info.update(latitude=lat, longitude=lon)
    return info


def process_one(row, table='media'):
    assert table in ('media', 'family_media')
    path = original_path(row["user_id"], row["id"])
    try:
        if row["media_type"].startswith("image/"):
            info, image = photo_metadata(path)
            make_previews(image, row["user_id"], row["id"])
        else:
            info = video_metadata(path)
            # A bounded frame is decoded at the start; never transcode the original.
            result = subprocess.run(
                ["ffmpeg", "-v", "error", "-i", str(path), "-frames:v", "1", "-vf",
                 "scale=1920:1920:force_original_aspect_ratio=decrease", "-f", "image2pipe", "-vcodec", "mjpeg", "-threads", "1", "-"],
                capture_output=True, timeout=180, check=True,
            )
            import io
            with Image.open(io.BytesIO(result.stdout)) as image:
                make_previews(image, row["user_id"], row["id"])
        assignments = ",".join(f"{key}=?" for key in info)
        with connection() as db:
            db.execute('BEGIN IMMEDIATE')
            fresh = db.execute(f'SELECT deleted_at,purging FROM {table} WHERE id=?', (row['id'],)).fetchone()
            if fresh is None or fresh['deleted_at'] or fresh['purging']:
                for kind in ('thumb', 'screen', 'display'):
                    preview_path(row['user_id'], row['id'], kind).unlink(missing_ok=True)
                return
            db.execute(f"UPDATE {table} SET {assignments},status='ready',processing_error=NULL WHERE id=?",
                       (*info.values(), row["id"]))
    except Exception:
        log.exception("Preview processing failed for %s", row["id"])
        with connection() as db:
            db.execute(f"UPDATE {table} SET status='failed',processing_error=? WHERE id=?",
                       ("Preview unavailable. Your original is saved.", row["id"]))


async def processing_loop():
    while True:
        with connection() as db:
            row = db.execute("SELECT * FROM media WHERE status='processing' AND deleted_at IS NULL AND purging=0 ORDER BY created_at LIMIT 1").fetchone()
            shared = db.execute("SELECT * FROM family_media WHERE status='processing' AND deleted_at IS NULL AND purging=0 ORDER BY created_at LIMIT 1").fetchone()
        choices = [(item, table) for item, table in ((row, 'media'), (shared, 'family_media')) if item is not None]
        if choices:
            item, table = min(choices, key=lambda pair: pair[0]['created_at'])
            await asyncio.to_thread(process_one, dict(item), table)
        else:
            await asyncio.sleep(2)
