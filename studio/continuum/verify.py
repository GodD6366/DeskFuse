"""Check the final encode against the timeline and source audio at every beat."""
from pathlib import Path
import json
import sys
import subprocess
import wave
import numpy as np

out = Path(__file__).resolve().parents[2] / 'artifacts/continuum'
mp4 = str(out / (sys.argv[1] if len(sys.argv)>1 else 'DeskFuse.mp4'))
streams = json.loads(subprocess.check_output([
    'ffprobe', '-v', 'error', '-show_streams', '-of', 'json', mp4
]))['streams']
v, a = streams
assert (v['codec_name'], v['pix_fmt'], v['width'], v['height'], v['r_frame_rate'],
        v['nb_frames']) == ('h264', 'yuv420p', 1920, 1080, '60/1', '1920')
assert (a['codec_name'], a['sample_rate'], a['channels']) == ('aac', '48000', 2)
for stream in streams:
    assert float(stream['start_time']) == 0 and abs(float(stream['duration']) - 32) < 1/60
with wave.open(str(out/'Continuum.wav')) as w:
    ref = np.frombuffer(w.readframes(w.getnframes()), '<i2').reshape(-1, 2).mean(axis=1)
pcm = subprocess.check_output(['ffmpeg', '-v', 'error', '-xerror', '-i', mp4,
                               '-vn', '-f', 'f32le', '-'])
samples = np.frombuffer(pcm, '<f4').reshape(-1, 2)
print('Decoded RMS and peak (dBFS):', 20*np.log10([np.mean(samples**2)**.5,abs(samples).max()]))
decoded = samples.mean(axis=1)
lags = []
for beat in range(64):
    i = beat*24000
    x, y = ref[i:i+24000], decoded[i:i+24000]
    corr = np.fft.irfft(np.fft.rfft(x)*np.fft.rfft(y).conj())
    lag = int(np.argmax(corr))
    lags.append(min(lag, 24000-lag))
print('Maximum AAC offset over 64 beats:', max(lags), 'samples')
assert max(lags) < 800
subprocess.run(['ffmpeg', '-v', 'error', '-xerror', '-i', mp4, '-f', 'null', '-'], check=True)
print('Full decode OK')
