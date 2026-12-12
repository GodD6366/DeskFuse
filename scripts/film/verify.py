"""Validate both encoded deliveries before they are used on the website."""
import json
from pathlib import Path
import subprocess
import sys


def verify(path: Path, fps: int):
    probe = subprocess.check_output([
        'ffprobe', '-v', 'error', '-of', 'json', '-show_streams', str(path)
    ])
    video, audio = json.loads(probe)['streams']
    expected = [
        (video, dict(codec_name='h264', width=1920, height=1080, pix_fmt='yuv420p',
                     avg_frame_rate=f'{fps}/1', nb_frames=str(fps * 54))),
        (audio, dict(codec_name='aac', channels=2, sample_rate='48000'))
    ]
    for stream, fields in expected:
        for key, value in fields.items():
            if stream.get(key) != value:
                raise ValueError(f'{path}: {key} expected {value}, got {stream.get(key)}')
        if abs(float(stream['duration']) - 54) > .025:
            raise ValueError(f'{path}: wrong duration {stream["duration"]}')
    # Seek past complete top-level MP4 boxes instead of searching the compressed data.
    with path.open('rb') as movie:
        while True:
            header = movie.read(8)
            size = int.from_bytes(header[:4], 'big')
            if size < 8 or header[4:] == b'mdat':
                raise ValueError(f'{path}: missing faststart header')
            if header[4:] == b'moov':
                break
            movie.seek(size - 8, 1)
    print(f'{path.name} 1080p{fps} H.264 yuv420p / AAC 48 kHz stereo '
          f'{int(audio["bit_rate"]) / 1000:.1f} kbps / 54s / faststart OK')


if __name__ == '__main__':
    verify(Path(sys.argv[1]), 60)
    verify(Path(sys.argv[2]), 30)
