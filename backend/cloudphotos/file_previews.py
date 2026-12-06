"""Bounded, owner-authorized file thumbnails. Originals are never modified."""
import shutil
import subprocess
import tempfile
import threading
from pathlib import Path
from fastapi import HTTPException
from PIL import Image, ImageOps
from .config import settings
from .db import file_path

slots = threading.Semaphore(1)


def preview_path(row):
    return settings.data / 'file-previews' / row['user_id'] / (row['id'] + '.jpg')


def thumbnail(row):
    output = preview_path(row)
    if output.is_file():
        return output
    failure = output.with_suffix('.unavailable')
    if failure.is_file():
        raise HTTPException(415, 'A server preview is not available for this file.')
    kind = row['media_type']
    if not (kind.startswith('image/') or kind.startswith('video/') or kind == 'application/pdf'):
        raise HTTPException(415, 'Use the native document preview for this file type.')
    if not slots.acquire(blocking=False):
        raise HTTPException(429, 'A preview is being prepared. Try again shortly.', headers={'Retry-After': '2'})
    try:
        if output.is_file():
            return output
        if shutil.disk_usage(settings.data).free < settings.reserve_bytes + 8 * 1024**2:
            raise HTTPException(507, 'Insufficient space to generate a preview.')
        source = file_path(row['user_id'], row['id'])
        if not source.is_file():
            raise HTTPException(503, 'File unavailable. Check the library drive.')
        output.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(prefix='file-preview-', dir=settings.data / 'incoming') as work:
            candidate = Path(work) / 'preview.jpg'
            if kind.startswith('image/'):
                with Image.open(source) as image:
                    image.draft('RGB', (512, 512))
                    if image.width * image.height > 40_000_000:
                        raise ValueError('Image needs a native preview')
                    image.thumbnail((512, 512), Image.Resampling.LANCZOS)
                    image = ImageOps.exif_transpose(image)
                    if image.mode in ('RGBA', 'LA') or 'transparency' in image.info:
                        rgba = image.convert('RGBA')
                        canvas = Image.new('RGBA', rgba.size, 'white')
                        canvas.alpha_composite(rgba)
                        image = canvas.convert('RGB')
                    else:
                        image = image.convert('RGB')
                    image.save(candidate, 'JPEG', quality=82)
            elif kind.startswith('video/'):
                subprocess.run(['ffmpeg', '-nostdin', '-v', 'error', '-threads', '1', '-filter_threads', '1',
                                '-i', str(source), '-frames:v', '1', '-vf', 'scale=512:512:force_original_aspect_ratio=decrease',
                                '-q:v', '4', str(candidate)], check=True, timeout=30, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
            else:
                subprocess.run(['pdftoppm', '-f', '1', '-singlefile', '-scale-to', '512', '-jpeg', str(source), str(Path(work) / 'preview')],
                               check=True, timeout=30, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
            if not candidate.is_file() or candidate.stat().st_size > 4 * 1024**2:
                raise ValueError('Preview unavailable')
            candidate.replace(output)
        return output
    except HTTPException:
        raise
    except (OSError, ValueError, subprocess.SubprocessError):
        # Immutable originals need not run an expensive failing conversion on each scroll.
        try:
            output.parent.mkdir(parents=True, exist_ok=True)
            failure.touch(exist_ok=True)
        except OSError:
            pass
        raise HTTPException(415, 'A server preview is not available for this file.')
    finally:
        slots.release()
