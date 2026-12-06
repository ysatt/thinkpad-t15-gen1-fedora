#!/usr/bin/env python3
"""
Generate the ThinkPad T15 Gen 1 Warm Dolby impulse response (DolbyMusicBalanced_T15.irs)
from DolbyMusicBalanced.irs using Python 3 standard library only (zero external packages).

DSP chain (48 kHz, 24-bit stereo, 2048 frames, minimum-phase RBJ biquads):
  1. 80 Hz 3rd-order Butterworth HPF (18 dB/oct) for sub-70 Hz excursion/rattle protection
  2. 480 Hz -5.0 dB low-shelf (S=0.75) placing 150-250 Hz bass cleanly at the -0.50 dBFS ceiling
  3. 8400 Hz -1.4 dB peaking (Q=1.05) softening the 6.5-10 kHz treble ridge to ~-2.0 dBFS
  4. 9190 Hz -0.85 dB L-only peaking (Q=3.2) removing L/R treble asymmetry from the original T14 IR
  5. 128-sample half-cosine tail fade-out for clean truncation
  6. 65536-pt zero-padded FFT peak normalization across 20 Hz to 20 kHz strictly <= -0.50 dBFS

Usage:
  python3 audio/generate-t15-irs.py <input_DolbyMusicBalanced.irs> <output_DolbyMusicBalanced_T15.irs>
"""

import math
import sys
import wave


def biquad_hpf(fc, Q, fs):
    w0 = 2.0 * math.pi * fc / fs
    alpha = math.sin(w0) / (2.0 * Q)
    c = math.cos(w0)
    b0 = (1.0 + c) / 2.0
    b1 = -(1.0 + c)
    b2 = (1.0 + c) / 2.0
    a0 = 1.0 + alpha
    a1 = -2.0 * c
    a2 = 1.0 - alpha
    return (b0 / a0, b1 / a0, b2 / a0, a1 / a0, a2 / a0)


def biquad_hpf_1st(fc, fs):
    k = math.tan(math.pi * fc / fs)
    a0 = 1.0 + k
    return (1.0 / a0, -1.0 / a0, 0.0, (k - 1.0) / a0, 0.0)


def biquad_lowshelf(fc, gain_db, S, fs):
    A = 10.0 ** (gain_db / 40.0)
    w0 = 2.0 * math.pi * fc / fs
    c = math.cos(w0)
    alpha = math.sin(w0) / 2.0 * math.sqrt((A + 1.0 / A) * (1.0 / S - 1.0) + 2.0)
    t = 2.0 * math.sqrt(A) * alpha
    b0 = A * ((A + 1.0) - (A - 1.0) * c + t)
    b1 = 2.0 * A * ((A - 1.0) - (A + 1.0) * c)
    b2 = A * ((A + 1.0) - (A - 1.0) * c - t)
    a0 = (A + 1.0) + (A - 1.0) * c + t
    a1 = -2.0 * ((A - 1.0) + (A + 1.0) * c)
    a2 = (A + 1.0) + (A - 1.0) * c - t
    return (b0 / a0, b1 / a0, b2 / a0, a1 / a0, a2 / a0)


def biquad_peaking(fc, gain_db, Q, fs):
    A = 10.0 ** (gain_db / 40.0)
    w0 = 2.0 * math.pi * fc / fs
    alpha = math.sin(w0) / (2.0 * Q)
    c = math.cos(w0)
    b0 = 1.0 + alpha * A
    b1 = -2.0 * c
    b2 = 1.0 - alpha * A
    a0 = 1.0 + alpha / A
    a1 = -2.0 * c
    a2 = 1.0 - alpha / A
    return (b0 / a0, b1 / a0, b2 / a0, a1 / a0, a2 / a0)


def apply_biquad(x, coeffs):
    b0, b1, b2, a1, a2 = coeffs
    y = [0.0] * len(x)
    x1 = x2 = y1 = y2 = 0.0
    for i, x0 in enumerate(x):
        y0 = b0 * x0 + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
        y[i] = y0
        x2, x1 = x1, x0
        y2, y1 = y1, y0
    return y


def fft_radix2(x):
    n = len(x)
    if n == 0 or (n & (n - 1)) != 0:
        raise ValueError(f"FFT length must be a positive power of two, got {n}")
    a = [complex(v) for v in x]
    j = 0
    for i in range(1, n):
        bit = n >> 1
        while j & bit:
            j ^= bit
            bit >>= 1
        j ^= bit
        if i < j:
            a[i], a[j] = a[j], a[i]
    length = 2
    while length <= n:
        ang = -2.0 * math.pi / length
        wlen = complex(math.cos(ang), math.sin(ang))
        half = length >> 1
        for i in range(0, n, length):
            w = 1.0 + 0.0j
            for k in range(half):
                u = a[i + k]
                v = a[i + k + half] * w
                a[i + k] = u + v
                a[i + k + half] = u - v
                w *= wlen
        length <<= 1
    return a


def main():
    if len(sys.argv) != 3:
        print(f"Usage: {sys.argv[0]} <input.irs> <output.irs>", file=sys.stderr)
        sys.exit(1)

    in_path, out_path = sys.argv[1], sys.argv[2]

    N = 2048
    FADE = 128
    N_FFT = 65536
    EXPECTED_SR = 48000

    with wave.open(in_path, "rb") as w:
        nchannels = w.getnchannels()
        sampwidth = w.getsampwidth()
        comptype = w.getcomptype()
        sr = w.getframerate()
        nf = w.getnframes()
        if nchannels != 2:
            print(f"ERROR: Expected 2 channels (stereo), got {nchannels} in '{in_path}'.", file=sys.stderr)
            sys.exit(1)
        if sampwidth != 3:
            print(f"ERROR: Expected 24-bit PCM (sampwidth=3), got sampwidth={sampwidth} in '{in_path}'.", file=sys.stderr)
            sys.exit(1)
        if comptype != "NONE":
            print(f"ERROR: Expected uncompressed PCM (comptype='NONE'), got '{comptype}' in '{in_path}'.", file=sys.stderr)
            sys.exit(1)
        if sr != EXPECTED_SR:
            print(f"ERROR: Expected {EXPECTED_SR} Hz sample rate, got {sr} Hz in '{in_path}'.", file=sys.stderr)
            sys.exit(1)
        if nf <= 0 or nf > N:
            print(f"ERROR: Expected 1..{N} frames, got {nf} in '{in_path}'.", file=sys.stderr)
            sys.exit(1)
        raw = w.readframes(nf)

    if len(raw) != nf * 6:
        print(f"ERROR: Expected {nf * 6} raw frame bytes, got {len(raw)} in '{in_path}'.", file=sys.stderr)
        sys.exit(1)

    L, R = [], []
    for i in range(0, len(raw), 6):
        L.append(int.from_bytes(raw[i:i + 3], "little", signed=True) / (1 << 23))
        R.append(int.from_bytes(raw[i + 3:i + 6], "little", signed=True) / (1 << 23))

    L += [0.0] * (N - len(L))
    R += [0.0] * (N - len(R))

    common_filters = [
        biquad_hpf(80.0, 1.0, sr),
        biquad_hpf_1st(80.0, sr),
        biquad_lowshelf(480.0, -5.0, 0.75, sr),
        biquad_peaking(8400.0, -1.4, 1.05, sr),
    ]
    L2, R2 = list(L), list(R)
    for coeffs in common_filters:
        L2 = apply_biquad(L2, coeffs)
        R2 = apply_biquad(R2, coeffs)
    L2 = apply_biquad(L2, biquad_peaking(9190.0, -0.85, 3.2, sr))

    for i in range(FADE):
        w_fade = 0.5 * (1.0 + math.cos(math.pi * i / (FADE - 1)))
        L2[N - FADE + i] *= w_fade
        R2[N - FADE + i] *= w_fade

    # Pack both real channels into one complex FFT and unpack via conjugate symmetry.
    Z = fft_radix2([complex(l, r) for l, r in zip(L2, R2)] + [0j] * (N_FFT - N))
    df = sr / N_FFT
    k_min = max(1, int(math.ceil(20.0 / df)))
    k_max = int(math.floor(20000.0 / df))
    peak_mag = 0.0
    for k in range(k_min, k_max + 1):
        zk = Z[k]
        znk_conj = Z[N_FFT - k].conjugate()
        fl = 0.5 * (zk + znk_conj)
        fr = -0.5j * (zk - znk_conj)
        mag = max(abs(fl), abs(fr))
        if mag > peak_mag:
            peak_mag = mag
    if peak_mag <= 0.0:
        print("ERROR: Filtered IR has zero energy in 20 Hz - 20 kHz band; cannot normalize.", file=sys.stderr)
        sys.exit(1)
    scale = (10.0 ** (-0.502 / 20.0)) / peak_mag
    L2 = [v * scale for v in L2]
    R2 = [v * scale for v in R2]

    td_peak = max(max(abs(v) for v in L2), max(abs(v) for v in R2))
    if td_peak > 1.0:
        td_db = 20.0 * math.log10(td_peak)
        print(
            f"WARNING: Post-normalization time-domain peak {td_peak:.6f} (+{td_db:.2f} dBFS) exceeds 0 dBFS; clamping to full scale.",
            file=sys.stderr,
        )

    out_bytes = bytearray()
    max_int = (1 << 23) - 1
    for l, r in zip(L2, R2):
        il = max(-max_int, min(max_int, int(round(l * max_int))))
        ir = max(-max_int, min(max_int, int(round(r * max_int))))
        out_bytes.extend(il.to_bytes(3, "little", signed=True))
        out_bytes.extend(ir.to_bytes(3, "little", signed=True))

    with wave.open(out_path, "wb") as w:
        w.setnchannels(2)
        w.setsampwidth(3)
        w.setframerate(sr)
        w.writeframes(bytes(out_bytes))


if __name__ == "__main__":
    main()
