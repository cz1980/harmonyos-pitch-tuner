#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
PitchAnalyzer 音准回归测试。

把 entry/src/main/ets/service/PitchAnalyzer.ets 的自相关算法原样移植到 Python，
用合成音（1/3/6 次谐波）扫过整个音域，检查每个半音的检测误差。

用途：修改分析器参数（MIN_FREQ_HZ / MAX_FREQ_HZ / 门限）后跑一次，
确认没有引入音准退化或八度错误。**改算法时请同步本文件**。

    python tools/pitch_accuracy_test.py

历史问题（本测试用于防复发）：
- minLag 取 SR/1000 时，987Hz(B5) 起真实周期峰值落在搜索起点以内，
  算法退取 2 倍周期，表现为 B5 及以上恒定低八度（-1200 音分）。
"""
import math
import random
import sys

SAMPLE_RATE = 16000
FRAME_SIZE = 1024
MIN_FREQ_HZ = 80
MAX_FREQ_HZ = 1300
MIN_RMS = 0.008
MIN_CORRELATION = 0.55

MIN_LAG = SAMPLE_RATE // MAX_FREQ_HZ
MAX_LAG = SAMPLE_RATE // MIN_FREQ_HZ
NOTE_NAMES = ['C', 'C#', 'D', 'D#', 'E', 'F', 'F#', 'G', 'G#', 'A', 'A#', 'B']


def detect(pcm):
    """与 ArkTS 实现一一对应，返回基频 Hz，失败返回 -1。"""
    n = len(pcm)
    if n < MAX_LAG * 2:
        return -1
    sum_square = sum((v / 32768) ** 2 for v in pcm)
    if math.sqrt(sum_square / n) < MIN_RMS:
        return -1

    max_lag = min(MAX_LAG, n // 2)
    corrs = []
    best_lag, best_corr = 0, 0.0
    for lag in range(MIN_LAG, max_lag + 1):
        corr = energy_a = energy_b = 0.0
        limit = n - lag
        for i in range(limit):
            a = pcm[i] / 32768
            b = pcm[i + lag] / 32768
            corr += a * b
            energy_a += a * a
            energy_b += b * b
        norm = corr / math.sqrt(energy_a * energy_b) if energy_a > 0 and energy_b > 0 else 0.0
        corrs.append(norm)
        if norm > best_corr:
            best_corr, best_lag = norm, lag
    if best_lag == 0 or best_corr < MIN_CORRELATION:
        return -1

    # 取「足够强的第一个局部峰」，避免把 2 倍周期当成基频
    threshold = best_corr * 0.9
    lag_index, count = best_lag, len(corrs)
    for i in range(1, count - 1):
        if corrs[i] >= threshold and corrs[i] >= corrs[i - 1] and corrs[i] >= corrs[i + 1]:
            lag_index = MIN_LAG + i
            break

    k = lag_index - MIN_LAG
    refined = float(lag_index)
    if 0 < k < count - 1:
        y0, y1, y2 = corrs[k - 1], corrs[k], corrs[k + 1]
        denom = y0 - 2 * y1 + y2
        if abs(denom) > 1e-9:
            refined = lag_index + 0.5 * (y0 - y2) / denom
    if refined <= 0:
        return -1

    freq = SAMPLE_RATE / refined
    return freq if MIN_FREQ_HZ <= freq <= MAX_FREQ_HZ else -1


def synth(freq, harmonics, noise=0.01, seed=5):
    random.seed(seed)
    out = []
    for i in range(FRAME_SIZE):
        t = i / SAMPLE_RATE
        v = sum((1.0 / h) * math.sin(2 * math.pi * freq * h * t) for h in range(1, harmonics + 1))
        v = v / 2.0 + noise * random.uniform(-1, 1)
        out.append(int(max(-1.0, min(1.0, v)) * 9000))
    return out


def note_name(freq):
    midi = round(69 + 12 * math.log2(freq / 440.0))
    return NOTE_NAMES[midi % 12] + str(midi // 12 - 1)


def main():
    top_midi = 84          # C6，与 PitchTypes.TOP_MIDI 一致
    bottom_midi = 40       # E2，与 PitchTypes.BOTTOM_MIDI 一致
    tolerance = 10.0       # 允许的最大偏差（音分）
    failures = []

    print(f"搜索范围 {MIN_FREQ_HZ}-{MAX_FREQ_HZ}Hz (minLag={MIN_LAG})，"
          f"检查 {note_name(440 * 2 ** ((bottom_midi - 69) / 12))}"
          f"-{note_name(440 * 2 ** ((top_midi - 69) / 12))}")
    print(f"{'音名':>5} {'频率':>8} | {'1次谐波':>9} {'3次':>9} {'6次':>9}")
    print("-" * 48)

    for midi in range(bottom_midi, top_midi + 1):
        freq = 440.0 * 2 ** ((midi - 69) / 12)
        cells, worst = [], 0.0
        for harmonics in (1, 3, 6):
            got = detect(synth(freq, harmonics))
            if got < 0:
                cells.append('丢弃')
                worst = 999.0
                continue
            cents = 1200 * math.log2(got / freq)
            cells.append(f"{cents:+.1f}c")
            worst = max(worst, abs(cents))
        flag = '' if worst <= tolerance else '  <-- 超差'
        if worst > tolerance:
            failures.append((note_name(freq), freq, cells, worst))
        print(f"{note_name(freq):>5} {freq:8.1f} | {cells[0]:>9} {cells[1]:>9} {cells[2]:>9}{flag}")

    print("-" * 48)
    if failures:
        print(f"失败：{len(failures)} 个音高偏差超过 {tolerance} 音分")
        for name, freq, cells, worst in failures:
            print(f"  {name} {freq:.1f}Hz -> {cells} (最大 {worst:.0f}c)")
        return 1
    print(f"通过：{top_midi - bottom_midi + 1} 个半音全部在 ±{tolerance:.0f} 音分内")
    return 0


if __name__ == '__main__':
    sys.exit(main())
