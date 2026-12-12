import math, struct, sys, wave

out = sys.argv[1]
RATE = 44100

def write(name, samples):
    with wave.open(f"{out}/{name}", "wb") as w:
        w.setnchannels(1); w.setsampwidth(2); w.setframerate(RATE)
        w.writeframes(b"".join(struct.pack("<h", max(-32767, min(32767, int(s * 32767)))) for s in samples))

def tone(freqs, secs, amp=0.9, attack=0.01, release=0.03):
    n = int(secs * RATE)
    for i in range(n):
        t = i / RATE
        env = min(1, t / attack, (secs - t) / release) if release > 0 else min(1, t / attack)
        yield amp * env * sum(math.sin(2 * math.pi * f * t) for f in freqs) / len(freqs)

def silence(secs):
    return [0.0] * int(secs * RATE)

# Urgent alarm: rapid two-tone pulses (square-ish via harmonics), ~10 s loopable.
alarm = []
for _ in range(14):
    alarm += list(tone([988, 2964], 0.18)) + silence(0.06) + list(tone([1319, 3957], 0.18)) + silence(0.30)
write("alarm.wav", alarm)

# Early-warning alarm: rising three-note pattern, ~10 s.
warn = []
for _ in range(8):
    for f in (659, 880, 1109):
        warn += list(tone([f, 2 * f], 0.16)) + silence(0.04)
    warn += silence(0.6)
write("warning.wav", warn)

# Signal lost: slow low pulses, clearly different from the heart alarms.
lost = []
for _ in range(8):
    lost += list(tone([440, 445], 0.5, amp=0.8)) + silence(0.7)
write("signal_lost.wav", lost)

# Soft chime (low-rate / position): one gentle bell.
chime = list(tone([784, 1568, 2352], 1.2, amp=0.35, attack=0.005, release=1.0))
write("chime.wav", chime)

# Silence used to keep the audio session alive overnight.
write("silence.wav", silence(2.0))
