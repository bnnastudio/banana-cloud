"""One low-priority streaming-copy worker. Uploaded originals are never changed."""
import asyncio
import json
import logging
import math
import shutil
import time
from fractions import Fraction
from pathlib import Path
from .config import settings
from .db import connection, original_path

log = logging.getLogger(__name__)


class ResourcePressure(Exception):
    pass


def stream_path(row):
    return settings.data / 'streams' / row['user_id'] / (row['id'] + '.mp4')


def available_memory():
    for line in Path('/proc/meminfo').read_text().splitlines():
        if line.startswith('MemAvailable:'):
            return int(line.split()[1]) * 1024
    return 0


async def command(*args, timeout=60, capture=False, guard_memory=False):
    process = await asyncio.create_subprocess_exec(*args, stdout=asyncio.subprocess.PIPE if capture else asyncio.subprocess.DEVNULL,
                                                   stderr=asyncio.subprocess.PIPE)
    async def errors():
        tail = b''
        while chunk := await process.stderr.read(4096):
            tail = (tail + chunk)[-4096:]
        return tail.decode(errors='replace')
    diagnostics = asyncio.create_task(errors())
    async def collect():
        output = await process.stdout.read() if capture else None
        await process.wait()
        return output, None
    result = asyncio.create_task(collect())
    try:
        async with asyncio.timeout(timeout):
            while not result.done():
                if guard_memory and available_memory() < 256 * 1024**2:
                    raise ResourcePressure('Video conversion paused for memory pressure.')
                await asyncio.wait([result], timeout=2)
        output, _ = await result
        if process.returncode:
            raise RuntimeError('Streaming conversion failed: ' + (await diagnostics)[-1500:])
        return output
    finally:
        if process.returncode is None:
            process.terminate()
            try:
                await asyncio.wait_for(process.wait(), 8)
            except asyncio.TimeoutError:
                process.kill()
                await process.wait()
        if not result.done():
            result.cancel()
        await asyncio.gather(result, return_exceptions=True)
        if not diagnostics.done():
            diagnostics.cancel()
        await asyncio.gather(diagnostics, return_exceptions=True)


async def create_stream(row):
    output = stream_path(row)
    if output.is_file():
        return
    if available_memory() < 750 * 1024**2:
        raise ResourcePressure('Video conversion deferred for memory pressure.')
    source = original_path(row['user_id'], row['id'])
    probe = json.loads(await command('ffprobe', '-v', 'error', '-show_entries',
        'stream=codec_type,codec_name,width,height,avg_frame_rate,color_transfer,pix_fmt:format=duration,bit_rate',
        '-of', 'json', str(source), capture=True))
    video = next(s for s in probe['streams'] if s.get('codec_type') == 'video')
    audio = next((s for s in probe['streams'] if s.get('codec_type') == 'audio'), {})
    duration = float(probe.get('format', {}).get('duration', row.get('duration') or 0))
    if not math.isfinite(duration) or duration <= 0:
        raise ValueError('Video duration unavailable.')
    bitrate = float(probe.get('format', {}).get('bit_rate', 0) or 0)
    copy = video.get('codec_name') == 'h264' and video.get('pix_fmt') in ('yuv420p', 'yuvj420p') and video.get('color_transfer') not in ('smpte2084', 'arib-std-b67') and audio.get('codec_name') in (None, 'aac') and 0 < bitrate <= 3_000_000 and max(video.get('width', 0), video.get('height', 0)) <= 1280
    expected = int(source.stat().st_size * 1.05) + 8 * 1024**2 if copy else int(duration * 3_200_000 / 8) + 32 * 1024**2
    # Reserve room for muxing and filesystem overhead, in addition to the normal reserve.
    if shutil.disk_usage(settings.data).free < settings.reserve_bytes + expected * 2:
        raise ResourcePressure('Insufficient free space for a streaming copy.')
    output.parent.mkdir(parents=True, exist_ok=True)
    temporary = output.with_suffix('.partial.mp4')
    temporary.unlink(missing_ok=True)
    args = ['nice', '-n', '15', 'ffmpeg', '-nostdin', '-v', 'error', '-y', '-threads', '1', '-filter_threads', '1',
            '-i', str(source), '-map', '0:v:0', '-map', '0:a:0?', '-sn', '-dn', '-map_metadata', '-1']
    if copy:
        args += ['-c', 'copy']
    else:
        try:
            rate = max(1, min(30, float(Fraction(video.get('avg_frame_rate', '30')))))
        except (ValueError, ZeroDivisionError):
            rate = 30
        filters = ['fps=' + str(rate), "scale='min(iw,1280)':'min(ih,1280)':force_original_aspect_ratio=decrease:force_divisible_by=2", 'setsar=1']
        hdr = video.get('color_transfer') in ('smpte2084', 'arib-std-b67')
        if hdr:
            filters += ['zscale=transfer=linear:npl=100', 'format=gbrpf32le', 'tonemap=mobius:desat=0',
                        'zscale=primaries=bt709:transfer=bt709:matrix=bt709:range=limited']
        filters.append('format=yuv420p')
        args += ['-vf', ','.join(filters), '-c:v', 'libx264', '-preset', 'veryfast', '-crf', '23', '-threads', '1',
                 '-maxrate', '3M', '-bufsize', '6M', '-g', str(round(rate * 2)), '-r', str(rate),
                 '-pix_fmt', 'yuv420p', '-c:a', 'aac', '-b:a', '128k']
        if hdr:
            args += ['-colorspace', 'bt709', '-color_trc', 'bt709', '-color_primaries', 'bt709']
    args += ['-fs', str(expected), '-movflags', '+faststart', '-f', 'mp4', str(temporary)]
    try:
        await command(*args, timeout=max(900, min(21600, duration * 60)), guard_memory=True)
        result = json.loads(await command('ffprobe', '-v', 'error', '-show_entries', 'format=duration', '-of', 'json', str(temporary), capture=True))
        rendered = float(result['format']['duration'])
        if not math.isfinite(rendered) or rendered < duration - max(0.5, 2 / 30):
            raise ValueError('Streaming copy did not contain the complete video.')
        temporary.replace(output)
    finally:
        temporary.unlink(missing_ok=True)


async def streaming_loop():
    while True:
        with connection() as db:
            db.execute('BEGIN IMMEDIATE')
            row = db.execute("SELECT m.* FROM video_stream_jobs j JOIN media m ON m.id=j.media_id JOIN users u ON u.id=m.user_id "
                             "WHERE j.state='pending' AND j.retry_after<=? AND m.status='ready' AND u.disabled=0 "
                             "ORDER BY j.priority_at DESC,m.created_at DESC LIMIT 1", (int(time.time()),)).fetchone()
            if row:
                db.execute("UPDATE video_stream_jobs SET state='working' WHERE media_id=?", (row['id'],))
        if row is None:
            await asyncio.sleep(5)
            continue
        try:
            await create_stream(dict(row))
            with connection() as db:
                db.execute("UPDATE video_stream_jobs SET state='ready' WHERE media_id=?", (row['id'],))
        except asyncio.CancelledError:
            with connection() as db:
                db.execute("UPDATE video_stream_jobs SET state='pending' WHERE media_id=?", (row['id'],))
            raise
        except ResourcePressure as error:
            log.info('Streaming copy deferred: %s', error)
            with connection() as db:
                db.execute("UPDATE video_stream_jobs SET retry_after=?,state='pending' WHERE media_id=?", (int(time.time()) + 60, row['id']))
        except Exception as error:
            log.warning('Streaming copy deferred for %s (%s): %s; original preserved.', row['id'], type(error).__name__, error)
            with connection() as db:
                db.execute("UPDATE video_stream_jobs SET attempts=attempts+1,retry_after=?,state=CASE WHEN attempts>=2 THEN 'failed' ELSE 'pending' END WHERE media_id=?",
                           (int(time.time()) + 3600, row['id']))
