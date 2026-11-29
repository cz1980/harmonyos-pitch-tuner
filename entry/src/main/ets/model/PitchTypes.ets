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

/**
 * 音高检测的公共常量与音名换算工具。
 * 音高坐标统一使用 MIDI 浮点音高：A4 = 69, A2 = 45, E5 = 76。
 */

export const SAMPLE_RATE: number = 16000;
export const FRAME_SIZE: number = 1024;
export const HOP_SIZE: number = 512;
export const MAX_QUEUE: number = 32000;

/** 音域上限 E5 与下限 A2 的 MIDI 编号。 */
export const TOP_MIDI: number = 76;
export const BOTTOM_MIDI: number = 45;

/** 准音容差（音分）。 */
export const CENTS_TOLERANCE: number = 25;
/** 曲线时间窗口（毫秒）。 */
export const WINDOW_MS: number = 10000;

/** 左侧刻度音名（自上而下），与网格线一一对应。 */
export const SCALE_MIDIS: number[] = [76, 74, 72, 71, 69, 67, 65, 64, 62, 60, 59, 57, 55, 53, 52, 50, 48, 47, 45];

const PITCH_CLASS_LABELS: string[] = ['C', 'C#/Db', 'D', 'D#/Eb', 'E', 'F', 'F#/Gb', 'G', 'G#/Ab', 'A', 'A#/Bb', 'B'];

export enum AccuracyState {
  NONE = 0,
  IN_TUNE = 1,
  SHARP = 2,
  FLAT = 3
}

export class PitchReading {
  public valid: boolean = false;
  public frequency: number = 0;
  public midiFloat: number = 0;
  public nearestMidi: number = 0;
  public noteName: string = '--';
  public cents: number = 0;
  public centsRaw: number = 0;
  public accuracy: AccuracyState = AccuracyState.NONE;
}

/**
 * MIDI 编号转音名文本，黑键使用「升/降并列」形式，例如 F#/Gb3。
 */
export function midiToNoteName(midi: number): string {
  const rounded: number = Math.round(midi);
  const pc: number = ((rounded % 12) + 12) % 12;
  const octave: number = Math.floor(rounded / 12) - 1;
  return PITCH_CLASS_LABELS[pc] + octave.toString();
}

export function midiToFrequency(midi: number): number {
  return 440 * Math.pow(2, (midi - 69) / 12);
}

export function frequencyToMidi(freq: number): number {
  return 69 + 12 * Math.log(freq / 440) / Math.log(2);
}

export function emptyReading(): PitchReading {
  return new PitchReading();
}

/**
 * 由浮点音高得到读数；超出 A2~E5 音域时返回无效读数。
 */
export function readingFromMidi(midiFloat: number): PitchReading {
  const reading = new PitchReading();
  const nearest: number = Math.round(midiFloat);
  if (nearest < BOTTOM_MIDI || nearest > TOP_MIDI) {
    return reading;
  }
  const centsRaw: number = (midiFloat - nearest) * 100;
  reading.valid = true;
  reading.midiFloat = midiFloat;
  reading.nearestMidi = nearest;
  reading.frequency = midiToFrequency(midiFloat);
  reading.noteName = midiToNoteName(nearest);
  reading.centsRaw = centsRaw;
  reading.cents = Math.round(centsRaw);
  if (centsRaw > CENTS_TOLERANCE) {
    reading.accuracy = AccuracyState.SHARP;
  } else if (centsRaw < -CENTS_TOLERANCE) {
    reading.accuracy = AccuracyState.FLAT;
  } else {
    reading.accuracy = AccuracyState.IN_TUNE;
  }
  return reading;
}

export function accuracyLabel(state: AccuracyState): string {
  if (state === AccuracyState.IN_TUNE) {
    return '准';
  }
  if (state === AccuracyState.SHARP) {
    return '偏高';
  }
  if (state === AccuracyState.FLAT) {
    return '偏低';
  }
  return '--';
}

/**
 * 音分数值文本，正偏差带正号、负偏差带负号，无信号为「--」。
 */
export function formatCents(reading: PitchReading): string {
  if (!reading.valid) {
    return '--';
  }
  if (reading.cents >= 0) {
    return '+' + reading.cents.toString() + 'c';
  }
  return reading.cents.toString() + 'c';
}