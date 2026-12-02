/*
 * Copyright (c) 2026 Huawei Device Co., Ltd.
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

import { SAMPLE_RATE } from '../model/PitchTypes';

/**
 * 基频搜索范围（Hz）。
 * 下限 80Hz 覆盖低音 E2；上限取 1300Hz 而不是 1000Hz——若把上限压在 1000Hz，
 * 1000Hz 附近的正周期峰值会落在搜索起点以内，算法退而取 2 倍周期，
 * 表现为 B5 及以上整体低八度（实测 -1200 音分）。留出余量后 C6 仍准确。
 */
const MIN_FREQ_HZ: number = 80;
const MAX_FREQ_HZ: number = 1300;

/**
 * 基于归一化自相关的基频估计。
 * 只处理单声道 16bit PCM；解析失败返回 -1 表示无有效音高。
 */
export class PitchAnalyzer {
  private minLag: number = 0;
  private maxLag: number = 0;
  private minRms: number = 0.008;
  private minCorrelation: number = 0.55;

  constructor() {
    this.minLag = Math.floor(SAMPLE_RATE / MAX_FREQ_HZ);
    this.maxLag = Math.floor(SAMPLE_RATE / MIN_FREQ_HZ);
  }

  public detect(pcm: Int16Array): number {
    const n: number = pcm.length;
    if (n < this.maxLag * 2) {
      return -1;
    }

    let sumSquare: number = 0;
    for (let i = 0; i < n; i++) {
      const v: number = pcm[i] / 32768;
      sumSquare += v * v;
    }
    const rms: number = Math.sqrt(sumSquare / n);
    if (rms < this.minRms) {
      return -1;
    }

    const maxLag: number = Math.min(this.maxLag, Math.floor(n / 2));
    const corrs: number[] = [];
    let bestLag: number = 0;
    let bestCorr: number = 0;

    for (let lag = this.minLag; lag <= maxLag; lag++) {
      let corr: number = 0;
      let energyA: number = 0;
      let energyB: number = 0;
      const limit: number = n - lag;
      for (let i = 0; i < limit; i++) {
        const a: number = pcm[i] / 32768;
        const b: number = pcm[i + lag] / 32768;
        corr += a * b;
        energyA += a * a;
        energyB += b * b;
      }
      let norm: number = 0;
      if (energyA > 0 && energyB > 0) {
        norm = corr / Math.sqrt(energyA * energyB);
      }
      corrs.push(norm);
      if (norm > bestCorr) {
        bestCorr = norm;
        bestLag = lag;
      }
    }

    if (bestLag === 0 || bestCorr < this.minCorrelation) {
      return -1;
    }

    // 取「足够强的第一个局部峰」，避免把八度以下的亚谐波当成基频。
    const peakThreshold: number = bestCorr * 0.9;
    let lagIndex: number = bestLag;
    let chosen: number = -1;
    const count: number = corrs.length;
    for (let i = 1; i < count - 1; i++) {
      const value: number = corrs[i];
      if (value >= peakThreshold && value >= corrs[i - 1] && value >= corrs[i + 1]) {
        chosen = i;
        break;
      }
    }
    if (chosen >= 0) {
      lagIndex = this.minLag + chosen;
    }

    // 抛物线插值细化峰位置。
    const k: number = lagIndex - this.minLag;
    let refinedLag: number = lagIndex;
    if (k > 0 && k < count - 1) {
      const y0: number = corrs[k - 1];
      const y1: number = corrs[k];
      const y2: number = corrs[k + 1];
      const denom: number = y0 - 2 * y1 + y2;
      if (Math.abs(denom) > 1e-9) {
        refinedLag = lagIndex + 0.5 * (y0 - y2) / denom;
      }
    }
    if (refinedLag <= 0) {
      return -1;
    }

    const freq: number = SAMPLE_RATE / refinedLag;
    if (freq < MIN_FREQ_HZ || freq > MAX_FREQ_HZ) {
      return -1;
    }
    return freq;
  }
}