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
 * 音高坐标统一使用 MIDI 浮点音高：A4 = 69, E2 = 40, C6 = 84。
 */

export const SAMPLE_RATE: number = 16000;
export const FRAME_SIZE: number = 1024;
export const HOP_SIZE: number = 512;
export const MAX_QUEUE: number = 32000;

/**
 * 可识别音域：上限 C6（84，女高音高音 C），下限 E2（40，约 82Hz）。
 * 上限受自相关搜索范围约束，见 PitchAnalyzer 的 MAX_FREQ_HZ（1300Hz）。
 */
export const TOP_MIDI: number = 84;
export const BOTTOM_MIDI: number = 40;

/** 准音容差（音分）。 */
export const CENTS_TOLERANCE: number = 25;

/** 调音盘上的十二音名（按 C 起、顺时针排列，与参考界面一致）。 */
export const DIAL_NAMES: string[] = ['C', 'C♯', 'D', 'E♭', 'E', 'F', 'F♯', 'G', 'A♭', 'A', 'B♭', 'B'];

const PITCH_CLASS_LABELS: string[] = ['C', 'C#/Db', 'D', 'D#/Eb', 'E', 'F', 'F#/Gb', 'G', 'G#/Ab', 'A', 'A#/Bb', 'B'];
const NATURAL_PITCH_CLASSES: number[] = [0, 2, 4, 5, 7, 9, 11];

/** 是否白键音（C D E F G A B）。 */
export function isNaturalNote(midi: number): boolean {
  const rounded: number = Math.round(midi);
  const pc: number = ((rounded % 12) + 12) % 12;
  return NATURAL_PITCH_CLASSES.indexOf(pc) >= 0;
}

function pitchClassOf(midi: number): number {
  return ((Math.round(midi) % 12) + 12) % 12;
}

/** 音名字母，例如 51 -> 'E'。 */
export function noteLetter(midi: number): string {
  const name: string = DIAL_NAMES[pitchClassOf(midi)];
  return name.charAt(0);
}

/** 变化音记号，升号为 ♯、降号为 ♭，自然音为空串。 */
export function noteAccidental(midi: number): string {
  const name: string = DIAL_NAMES[pitchClassOf(midi)];
  return name.length > 1 ? name.substring(1) : '';
}

/** 八度数字（科学音高记法），例如 51 -> 2。 */
export function noteOctave(midi: number): number {
  return Math.floor(Math.round(midi) / 12) - 1;
}

/** 音准评语：5 音分内算准，25 音分内算稍高/稍低，超出则为高/低了一点。 */
export function verdictLabel(cents: number, valid: boolean): string {
  if (!valid) {
    return '';
  }
  const offset: number = Math.abs(cents);
  if (offset <= 5) {
    return '准';
  }
  if (offset <= CENTS_TOLERANCE) {
    return cents > 0 ? '稍高' : '稍低';
  }
  return cents > 0 ? '高了一点' : '低了一点';
}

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
 * 由浮点音高得到读数；超出 E2~C6 音域时返回无效读数。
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