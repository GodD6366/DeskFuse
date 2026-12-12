"""Render the original DeskFuse score and in-sync foley. No samples or sound fonts."""
from pathlib import Path
import wave

import numpy as np

rate = 48000
mix = np.zeros((54 * rate, 2))
rng = np.random.default_rng(42)
tau = np.pi * 2


def time(length):
    return np.arange(round(length * rate)) / rate


def add(start, sound, level, pan=0):
    i = round(start * rate)
    dest = mix[i:i + len(sound)]
    dest += sound[:len(dest), None] * level * np.sqrt([1 - pan, 1 + pan])


def pitch(midi):
    return 440 * 2 ** ((midi - 69) / 12)


def chime(start, note, volume, pan=0, decay=.42):
    t = time(decay * 7)
    phase = tau * pitch(note) * t
    sound = np.sin(phase + .7 * np.sin(2 * phase) * np.exp(-17*t))
    sound += .2 * np.sin(phase * 2.005) + .06 * np.sin(phase * 5.02)
    sound *= np.exp(-t / decay) * (1 - np.exp(-200*t))
    add(start, sound, volume, pan)
    add(start+.375, sound, volume*.19, -pan)
    add(start+.75, sound, volume*.08, pan)


def wash(start, duration, pan):
    t = time(duration)
    n = rng.normal(size=len(t))
    air = np.convolve(n, np.hanning(52)/10, mode='same')
    env = np.sin(t*np.pi/duration)**3
    add(start, air*env, .052, pan)
    add(start+.08, air*env, .032, -pan)


# D major, 120 bpm. Voicings leave the upper register for gesture cues.
chords = [(31, 54, 57, 59, 62), (35, 54, 57, 61, 62),
          (38, 52, 54, 57, 61), (33, 52, 56, 59, 61)]
for bar in range(25):
    start = bar*2
    root, *notes = chords[bar % 4]
    t = time(3.2)
    for j, n in enumerate(notes):
        phase = tau*pitch(n)*t
        pad = np.sin(phase) + .45*np.sin(phase*1.003) + .12*np.sin(phase*2)
        pad *= np.sin(np.pi*t/3.2)**1.5
        add(start, pad, .042, (j-1.5)*.45)
    if bar < 2:
        chime(start+.25, notes[-1]+12, .105, .4-bar*.32, .82)
        continue
    for beat in range(4):
        at = start + beat*.5
        t = time(.48)
        bass = (np.sin(tau*pitch(root)*t)+.21*np.sin(2*tau*pitch(root)*t))
        add(at, bass*np.exp(-6*t)*(1-np.exp(-22*t)), .205 if beat % 2 == 0 else .125)
        if bar in (8, 12, 24, 27):
            continue
        if beat in (0, 2) or (14 <= bar < 24 and beat == 3):
            kick = np.sin(tau*(48*t-2.6*np.exp(-33*t)))*np.exp(-13*t)
            add(at, kick*(1-np.exp(-1200*t)), .32)
        noise = rng.normal(size=len(t))
        tick = np.diff(noise, prepend=0) * np.exp(-51*t)
        add(at+.25, tick, .017, .35*(-1)**beat)
        if beat % 2:
            add(at, np.convolve(noise, np.ones(9)/9, mode='same')*np.exp(-24*t), .11)
    for j, slot in enumerate([0, 3, 4, 6] if bar % 2 == 0 else [1, 2, 5]):
        n = notes[[0, 2, 1, 3][j]] + (12 if bar >= 8 else 0)
        chime(start+slot*.25, n, .06 if j else .085, -.45+.3*j, .29)

for at in (4.4, 7.5, 10.56, 14, 16.8, 20, 23, 27, 31, 33.72, 39, 46, 50):
    wash(at-.59, 1.08, -.53)
for at, count, pan in [(4.42, 13, -.48), (11.04, 14, .48), (35.09, 7, .25)]:
    for k in range(count):
        t = time(.07)
        click = rng.normal(size=len(t))*.45 + np.sin(t*tau*rng.uniform(620,970))
        add(at+.55+(k+1)/7, click*np.exp(-89*t), .094, pan)
for at, note, pan in [(8.50,66,-.32),(9.16,73,-.32),(15,74,.42),(18,81,-.42),
                      (21.5,78,0),(24.5,62,-.4),(25.65,74,-.4),(28.24,69,.4),
                      (29.55,78,.4),(33.45,74,-.2),(35.4,62,.2),(37.05,81,.4),(39.42,81,.25),(42.45,78,.3)]:
    chime(at, note, .16, pan, .16)
    chime(at+.09, note+7, .084, pan, .2)
for j, n in enumerate([50, 57, 64, 66, 74, 81]):
    chime(50.1+j*.19, n, .135, (j-2.5)*.2, 1.14)

mix[-2*rate:] *= np.linspace(1, 0, 2*rate)[:, None]**2
mix = np.tanh(mix*1.7)
mix *= .84 / np.max(np.abs(mix))
path = Path(__file__).resolve().parents[2] / 'artifacts/film/score.wav'
path.parent.mkdir(parents=True, exist_ok=True)
with wave.open(str(path), 'wb') as audio:
    audio.setparams((2, 2, rate, 0, 'NONE', 'NONE'))
    audio.writeframes((mix * 32767).astype('<i2').tobytes())
