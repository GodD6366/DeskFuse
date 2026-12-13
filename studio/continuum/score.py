"""Continuum • original score. A quarter note is 24,000 samples or 30 frames."""
import wave
from pathlib import Path
import numpy as np

out = Path(__file__).resolve().parents[2] / 'artifacts/continuum'
out.mkdir(exist_ok=True, parents=True)
sr, beat = 48000, 24000
rng = np.random.default_rng(32)
mix = np.zeros((64 * beat, 2))
music = np.zeros_like(mix)
sin, pi, exp = np.sin, np.pi, np.exp


def time(seconds):
    return np.arange(round(seconds * sr)) / sr


def add(b, x, pan=0, bus=mix):
    i = round(b * beat)
    clip = bus[i:i+len(x)]
    clip += x[:len(clip), None] * np.sqrt([1-pan, 1+pan])


def noise(t, lag=1):
    a = rng.normal(size=len(t))
    return a - np.roll(a, lag)


def phase(t, n):
    return t * 2*pi * 440 * 2**((n-69)/12)


def key(b, n, amp, pan=0, decay=5):
    t = time(1.6)
    p = phase(t, n)
    x = sin(p + 1.9 * exp(-16*t)*sin(2*p)) + .42*sin(p*1.003) + .16*sin(4.01*p)*exp(-8*t)
    x *= amp * exp(-decay*t) * (1-exp(-900*t))
    for d, v in [(0, 1), (.75, .26), (1.5, .12), (2.25, .055)]:
        add(b+d, x*v, pan if not d else (-.68 if d == .75 else .68), music)


def kick(b):
    t = time(.48)
    x = sin(2*pi*(49*t + 3.9*(1-exp(-40*t)) + .32*(1-exp(-490*t))))
    add(b, .84*np.tanh(1.9*x)*exp(-8*t)+.075*noise(t)*exp(-480*t))


def clap(b):
    t = time(.28)
    for i in range(3):
        x = rng.normal(size=len(t))
        x = np.convolve(x, np.hanning(9)/4, 'same')
        x -= np.roll(x, 13)
        add(b+i*.017, .28*x*exp(-(110 if i<2 else 18)*t), .3*(i-1))
    add(b, .17*sin(2*pi*(182*t-46*t*t))*exp(-28*t))


def click(b, pan):
    t = time(.14)
    for d, f in [(0, 950), (.034, 470)]:
        add(b+d, (.32*sin(2*pi*t*f)+.15*noise(t, 6)+.19*sin(2*pi*t*f*2.41))*exp(-95*t), pan)


def sweep(b, length):
    t = time(length/2)
    a = (t/t[-1])**3
    x = np.convolve(rng.normal(size=len(t)), np.hanning(24)/7, 'same')
    x *= (.7+.3*sin(2*pi*t*8)) * a * .38
    add(b-length, x, -.55)
    add(b, x[::-1]*.63, .55)


# F minor 9, Db major 9, Ab major 9, Eb suspended.
changes = [(29,[53,56,60,63,67]), (25,[53,56,60,63,68]),
           (32,[51,55,60,63,70]), (27,[51,56,58,65,67])]
for bar in range(16):
    b = bar*4
    root, chord = changes[bar%4 if bar<14 else 0]
    t = time(3.45)
    env = np.minimum(1,t*4)*exp(-.53*t)*np.minimum(1,(t[-1]-t)*2)
    for i,n in enumerate(chord):
        p = phase(t,n)
        add(b, .041*env*(sin(p)+.6*sin(.996*p)+.38*sin(2.003*p)), (i-2)*.37, music)
    if bar >= 14:
        continue
    for j in range(4):
        if b+j in (6,7,11,27,30,31,47,55) or bar==7:
            continue
        kick(b+j)
        if j%2 and bar>=2:
            clap(b+j)
        if bar>=2:
            for d in (.25,.5,.75):
                t = time(.18)
                add(b+j+d, noise(t)*(.062 if d==.5 else .031)*exp(-(24 if d==.5 else 87)*t), .44 if d==.5 else -.45)
    for j, k in enumerate([0,2,3,1,4,2,1,3]):
        if bar<2 and j%2 or bar in (7,11,13) and j>=6:
            continue
        key(b+j*.5,chord[k]+12,.092 if j%2==0 else .06,.45*(-1)**j,6)
    if bar != 7:
        for pos, interval, length in [(0,0,.77),(1,12,.39),(1.5,0,.83),(2.5,7,.42),(3,0,.66),(3.75,12,.24)]:
            if bar<2 and pos or bar in (1,6,11,13) and pos>=2.5:
                continue
            t = time(length/2)
            p = phase(t,root+interval)
            x = np.tanh(1.6*sin(p)+.55*sin(2*p)+.3*sin(3*p)*exp(-9*t))
            add(b+pos, .32*x*np.minimum(1,t*350)*np.minimum(1,(t[-1]-t)*60)*exp(-2*t), 0, music)
    if bar in (3,4,5,6,8,9,10,11,12,13):
        for pos,k in [(0,2),(.75,4),(1.5,3),(2.75,1),(3.5,2)]:
            if bar in (6,11,13) and pos>2:
                continue
            t = time(.42)
            p = phase(t,chord[k]+12)
            x = sum(sin(r*p + .36*sin(p*r)) for r in (.994,1,1.006))
            add(b+pos,.064*x*np.minimum(1,95*t)*exp(-6*t),.21, music)

for b in (4,8,12,16,20,24,28,32,36,40,48,52,56):
    sweep(b, 2 if b in (8,28,40,48,56) else .82)
for b in (0,1,2,3,4,5.5,6,8,10,14,16,18,20,21,22,24,25,26,32,33,34,35,36,37,38,40,41,42,43,48,50,52,54,55,55.5,56):
    click(b,.6 if b in (16,26,38) else -.34)
for b in (4,8,16,22,26,28,34,38,40,48,56):
    t = time(2.5)
    add(b, .4*sin(2*pi*(43.65*t+2*(1-exp(-13*t))))*exp(-2.6*t))
    key(b,84 if b in (16,26,38,56) else 77,.147,.33,2.7)
for i in range(16):
    t = time(.12)
    add(54+i/8, (.025+i*.003)*noise(t,4)*exp(-50*t),sin(i))
for i,n in enumerate([65,72,79,80,84]):
    key(56+i*.5,n,.16,(-1)**i*.5,2.3)

# Stereo space with staggered early reflections
for j in range(18):
    delay = int(sr*rng.uniform(.042,.49))
    music[delay:,j%2] += music[:-delay,1-j%2]*.046
t = time(32)
duck = 1-.64*exp(-13*(t%.5))*(t<28)
mix += music*duck[:,None]
mix = np.tanh(mix*1.06)*.86*np.minimum(1,32-t[:,None])
print('RMS, peak dBFS',20*np.log10([np.mean(mix**2)**.5,abs(mix).max()]))
with wave.open(str(out/'Continuum.wav'),'wb') as w:
    w.setparams((2,2,sr,0,'NONE',''))
    w.writeframes((32767*mix).astype('<i2').tobytes())
