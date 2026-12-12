"""《越过这条线》原声。120 BPM，分轨合成，剪辑点以秒标记。"""
import sys
import wave

import numpy as np

rate = 48000
rng = np.random.default_rng(187)
music = np.zeros((60 * rate, 2))
drums = np.zeros_like(music)
fx = np.zeros_like(music)
tau = np.pi * 2
exp, sin = np.exp, np.sin


def time(length):
    return np.arange(round(rate * length)) / rate


def mix(track, start, signal, pan=0):
    begin = round(rate * start)
    n = min(len(track) - begin, len(signal))
    if n > 0:
        track[begin:begin+n] += signal[:n, None] * np.sqrt([1-pan, 1+pan])


def noise(t, width):
    x = rng.standard_normal(len(t))
    if width == 1:
        return x
    return np.convolve(x, np.ones(width) / np.sqrt(width), 'same')


def freq(note):
    return 440 * 2 ** ((note-69)/12)


def kick(s, gain=1):
    t = time(.45)
    wavelet = sin(tau * (49*t + 2.6*(1-exp(-58*t)))) * exp(-10*t)
    mix(drums, s, gain * (.76*wavelet + .088*noise(t, 3)*exp(-230*t)))


def clap(s):
    t = time(.29)
    for i in range(3):
        x = noise(t, 5+i)
        x -= np.roll(x, 7+i)
        mix(drums, s+.009*i, x * exp(-t*(82 if i < 2 else 23)) * .075, (i-1)*.48)
    mix(drums, s, .23*sin(tau*191*t)*exp(-32*t))


def hat(s, strong, pan):
    t = time(.22)
    x = noise(t, 1)
    mix(drums, s, (x-np.roll(x, 1)) * exp(-t*(30 if strong else 90)) * (.053 if strong else .027), pan)


def bass(s, note, duration):
    t = time(duration)
    p = tau * freq(note) * (t+.003*(1-exp(-80*t)))
    tone = sin(p)+.38*sin(2*p)+.27*sin(3*p)+.11*sin(4*p)
    env = np.clip(t*260, 0, 1)*np.clip((duration-t)*30, 0, 1)*exp(-2*t)
    mix(music, s, .43*np.tanh(1.4*tone)*env)


def keys(s, chord, length, amp):
    t = time(length)
    env = (1-exp(-140*t))*exp(-2.8*t/length)*np.clip((length-t)*10, 0, 1)
    for i, note in enumerate(chord):
        p = tau*freq(note)*t
        tone = sin(p+.55*sin(2*p)*exp(-9*t)) + .41*sin(p*1.003) + .17*sin(3*p)
        mix(music, s+i*.009, tone*env*amp, (i-1.5)*.39)


def pluck(s, note, gain=.19, pan=.1, track=music, length=.78):
    t = time(length)
    p = tau*freq(note)*t + .065*sin(31*t)
    env = (1-exp(-260*t))*exp(-6*t/length)
    sound = gain*env*(sin(p + .83*sin(2*p)*exp(-14*t))+.29*sin(p*2.008)+.17*sin(p*3))
    for j, vol in enumerate([1, .23, .12, .06]):
        mix(track, s+j*.375, sound*vol, pan if j%2==0 else -.52)


def tap(s, note, pan=0):
    t = time(.118)
    x = .37*sin(tau*freq(note)*t)*exp(-53*t)+.19*noise(t, 3)*exp(-138*t)
    mix(fx, s, x, pan)
    mix(fx, s+.053, x*.43, pan)


def sweep(end, length, gain=.1, direction=1):
    t = time(length)
    u = t/length
    air = (noise(t, 23)-noise(t, 5)*.35)*sin(np.pi*u)**3
    for p in [-1, 1]:
        mix(fx, end-length, air*gain*(1+direction*p*(2*u-1))*.7, p)


# 两次撞墙，左右两组按键交替应答。
for s in [.5, 1.25]:
    tap(s, 52, -.3)
    kick(s, .7)
for i, note in enumerate([74, 69, 71, 78]):
    pluck(i*.5, note, .15, (-1)**i*.55)
    tap(2+i*.375, note-16, (-1)**i*.55)

# D 大调。中段撤掉底鼓给搜索留白，拉远至三台设备时重现动机。
changes = [
    (31, [59, 62, 66, 69]), (33, [57, 61, 64, 71]),
    (35, [57, 62, 66, 73]), (30, [57, 61, 64, 69]),
    (31, [59, 62, 66, 69]), (33, [61, 64, 69, 71]),
    (38, [57, 62, 66, 73]), (35, [59, 62, 66, 69]),
]
for bar in range(1, 28):
    s = 2 * bar
    root, chord = changes[(bar-2) % 8]
    quiet = bar in (1, 10, 11, 12, 21, 22)
    keys(s, chord, 1.9, .073 if quiet else .092)
    if quiet:
        bass(s, root, .71)
        for j in range(4):
            pluck(s+.375*j, chord[j]+12, .105, -.55+.32*j)
        continue
    for i in range(4):
        if s+i*.5 >= 55:
            break
        kick(s+i*.5)
        if i%2:
            clap(s+i*.5)
        hat(s+i*.5+.25, True, .38)
        for d in [.136, .393]:
            hat(s+.5*i+d, False, -.33)
    for step, offset, length in [(0,0,.31),(3,12,.19),(5,7,.23),(8,0,.32),(11,12,.115),(12,7,.19),(14,12,.17)]:
        if s+step*.125 < 55:
            bass(s+step*.125, root+offset, length)
    for step in [3, 7, 10, 14]:
        keys(s+step*.125, chord, .22, .064)
    if bar in [4, 7, 9, 15, 18, 24, 26]:
        for i in range(8):
            pluck(s+.25*i, chord[i%4]+12, .069, sin(i*2)*.58, length=.41)

theme = [(0,78),(.375,81),(.75,83),(1.5,81),(1.75,78),(2.25,76),
         (2.625,74),(3.25,69),(3.75,73),(4,74),(4.625,78),(5,81),
         (5.375,78),(5.75,76),(6.25,73),(6.75,69),(7.25,71),(7.5,73)]
for start in [4, 12, 28, 36, 48]:
    for dt, note in theme:
        if start+dt < 55 and not 42 <= start+dt < 46:
            pluck(start+dt, note, .155, .24, length=.98)
if 'combinations' in sys.argv:
    # 镜头切换、搜索逐字输入、抽屉拖放和接通麦克风。
    for s in [1.94, 4, 6, 8.88, 12, 16.62, 20, 24.55, 26.16, 28.85, 32, 35.66, 37.99, 40, 42.55, 47, 51.38, 55.55]:
        sweep(s+.12, 1.19 if s==16.62 else .66)
    for s in [2.42, 4, 8.88, 14.52, 19, 25.1, 28.93, 33.6, 36.55, 38.36, 42.39, 51.25]:
        pluck(s, 81, .18, .23, fx)
        pluck(s+.119, 86, .15, .47, fx)
    for i, s in enumerate([2.4, 9.72, 10.5, 10.7, 10.9, 11.1, 11.3, 11.5, 12.61, 14.5, 19, 21.72, 22.41, 22.96, 23.51, 26.7, 28.5, 32.57, 35, 37.25, 38.4, 42.06, 44.5, 51.1]):
        tap(s, 60+(i*5)%11, -.4 if 12<s<15 or 32<s<35 else .33)
else:
    for s in [3.95, 6.1, 8.99, 12, 16.76, 20.5, 24, 26.4, 30, 32, 35, 37.79, 40, 42, 44.25, 48, 51.98, 55.45]:
        sweep(s+.15, .62 if s!=16.76 else 1.46, direction=-1 if s in [30, 37.79] else 1)
    for s in [4, 9, 14.5, 19, 27.57, 37.8, 40.5, 45, 46.61, 52, 55.5]:
        pluck(s, 81, .2, .23, fx)
        pluck(s+.119, 86, .17, .47, fx)
    for i, s in enumerate([10.75, 11, 11.25, 11.5, 13, 13.75, 14.52, 18.98, 25.07, 25.59, 27.55, 33.5, 35, 40.45, 46.54]):
        tap(s, 60+(i*5)%11, -.4 if 12<s<15 else .33)
    for j in range(7):
        pluck(35.56+.18*j, [81,78,76,74,73,69,66][j], .09, .75-j*.25, fx, .34)
for s in [55.5, 56]:
    kick(s, .76)
keys(55.5, [57,61,64,71], .49, .11)
keys(56, [54,61,64,69], 3.9, .153)
bass(56,38,1.75)
for j,n in enumerate([69,74,78,81,86]):
    pluck(56+.1875*j,n,.24,-.5+.25*j,fx,2.37)

t = time(60)
duck = 1-.52*exp(-11*(t%.5))*(t<55)
out = music*duck[:,None] + drums + fx
for delay, decay in [(.023,.066),(.046,.062),(.083,.048),(.158,.035),(.211,.024)]:
    n = round(rate*delay)
    out[n:] += decay*out[:-n,::-1]
out *= np.clip((60-t)*1.35,0,1)[:,None]
out = .86*np.tanh(out*.987)
print('RMS / Peak dBFS', 20*np.log10([np.sqrt(np.mean(out**2)), abs(out).max()]))
with wave.open(sys.argv[1], 'wb') as f:
    f.setparams((2,2,rate,0,'NONE',''))
    f.writeframes((out*32767).astype('<i2').tobytes())
