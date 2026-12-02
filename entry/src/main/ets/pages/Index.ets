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

import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { MicCapturer } from '../service/MicCapturer';
import { ensureMicPermission } from '../service/PermissionHelper';
import { PitchAnalyzer } from '../service/PitchAnalyzer';
import {
  DIAL_NAMES,
  PitchReading,
  frequencyToMidi,
  noteAccidental,
  noteLetter,
  noteOctave,
  readingFromMidi,
  verdictLabel,
  BOTTOM_MIDI,
  FRAME_SIZE,
  HOP_SIZE,
  MAX_QUEUE,
  TOP_MIDI
} from '../model/PitchTypes';

const DOMAIN: number = 0x0100;
const TAG: string = 'PitchPage';

// ------------------------------------------------------------------ 配色
const C_INK: string = '#2B2A28';
const C_COPPER: string = '#B1733F';
const C_GOLD: string = '#E7B21F';
const C_GOLD_DEEP: string = '#D2A015';
const C_RED: string = '#E9402A';
const C_BLUE: string = '#2A4ED8';
const C_GREEN: string = '#3E9E4C';
const C_TICK: string = '#3C3C3C';
const C_DIAL_CENTER: string = '#FFFFFF';
const C_DIAL_EDGE: string = '#F0EBE4';
const C_DIAL_LINE: string = '#E1D9CE';
const C_BAND: string = '#414141';
const C_BAND_TEXT: string = '#EFEFEF';
const C_METER_IDLE: string = '#CEC6BA';

// ------------------------------------------------------------------ 调音盘几何
/** 每个半音对应的圆心角（度），C 在正上方、顺时针排列。 */
const STEP_DEG: number = 30;
/** 八度弧带：只标 0~6 共 7 格，以正下方 90° 为中心左右对称展开。 */
const BAND_CELLS: number = 7;
const BAND_CELL_DEG: number = 19;
const BAND_CENTER_DEG: number = 90;

/** 电平条格数。 */
const METER_BARS: number = 14;
/**
 * 音名判定的中值滤波窗口（帧）。每帧约 32 ms，7 帧≈225 ms，
 * 用来压掉换音边界上来回跳一个半音的抖动。
 */
const NOTE_MEDIAN: number = 7;
/**
 * 指针平滑系数。按 32 ms 一帧计，时间常数 τ≈97 ms；叠加中值窗口后，
 * 单个半音的跳变约 300 ms 到位。之前取 0.42（约 190 ms 到位）跟得太快，看着像在抖。
 */
const NEEDLE_ALPHA: number = 0.28;
/** 顶部区块高度（vp）。 */
const HEADER_H: number = 186;

/** 识别状态机：空闲 / 申请授权中 / 识别中 / 停止中。 */
enum RecogPhase {
  IDLE = 0,
  REQUESTING = 1,
  RECORDING = 2,
  STOPPING = 3
}

/** 音准档位，用于右边缘状态条与评语颜色。 */
enum Accent {
  NONE = 0,
  IN_TUNE = 1,
  SHARP = 2,
  FLAT = 3
}

@Entry
@Component
struct Index {
  @State letter: string = '';
  @State accidental: string = '';
  @State octaveText: string = '';
  @State verdict: string = '点开始，随后唱一个音';
  @State accent: Accent = Accent.NONE;
  @State isRecording: boolean = false;
  @State levelStep: number = 0;
  @State dialWidth: number = 0;
  @State dialHeight: number = 0;
  @StorageProp('appForeground') @Watch('handleForegroundChange') appForeground: boolean = true;

  private ctx: CanvasRenderingContext2D = new CanvasRenderingContext2D(new RenderingContextSettings(true));
  private canvasReady: boolean = false;
  private analyzer: PitchAnalyzer = new PitchAnalyzer();
  private mic: MicCapturer = new MicCapturer();
  private pcmQueue: number[] = [];
  private recentMidi: number[] = [];
  private phase: RecogPhase = RecogPhase.IDLE;
  private timerId: number = -1;
  private needsRedraw: boolean = true;
  private smoothed: number = 0;
  private hasSmoothed: boolean = false;
  private hasPitch: boolean = false;
  private needleDeg: number = 0;
  private level: number = 0;
  private meterIndexes: number[] = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13];

  aboutToAppear(): void {
    this.timerId = setInterval(() => {
      this.onTick();
    }, 50);
  }

  aboutToDisappear(): void {
    if (this.timerId >= 0) {
      clearInterval(this.timerId);
      this.timerId = -1;
    }
    if (this.phase === RecogPhase.RECORDING || this.phase === RecogPhase.REQUESTING) {
      this.phase = RecogPhase.IDLE;
      this.isRecording = false;
      this.mic.stop();
    }
  }

  // ---------------------------------------------------------------- 状态机

  private async onStartClick(): Promise<void> {
    if (this.phase !== RecogPhase.IDLE) {
      return;
    }
    this.phase = RecogPhase.REQUESTING;
    this.verdict = '请求麦克风权限';

    const hostContext = this.getUIContext().getHostContext();
    if (hostContext === undefined) {
      this.phase = RecogPhase.IDLE;
      this.verdict = '需要麦克风权限';
      return;
    }
    const granted: boolean = await ensureMicPermission(hostContext as common.UIAbilityContext);
    if (!granted) {
      this.phase = RecogPhase.IDLE;
      this.verdict = '需要麦克风权限';
      hilog.info(DOMAIN, TAG, '%{public}s', 'mic permission denied');
      return;
    }
    if (this.phase !== RecogPhase.REQUESTING) {
      return;
    }

    this.resetSession();
    const started: boolean = await this.mic.start((pcm: Int16Array) => {
      this.onPcm(pcm);
    });
    if (!started) {
      this.phase = RecogPhase.IDLE;
      this.verdict = '麦克风启动失败';
      return;
    }
    this.phase = RecogPhase.RECORDING;
    this.isRecording = true;
    this.verdict = '正在听…';
    this.needsRedraw = true;
  }

  private async onStopClick(): Promise<void> {
    if (this.phase !== RecogPhase.RECORDING) {
      return;
    }
    await this.stopSession();
  }

  private async stopSession(): Promise<void> {
    if (this.phase === RecogPhase.STOPPING) {
      return;
    }
    this.phase = RecogPhase.STOPPING;
    this.isRecording = false;
    await this.mic.stop();
    this.pcmQueue = [];
    this.phase = RecogPhase.IDLE;
    this.clearReading('已停止');
    this.needsRedraw = true;
  }

  handleForegroundChange(): void {
    if (!this.appForeground && this.phase === RecogPhase.RECORDING) {
      this.stopSession();
    }
  }

  private resetSession(): void {
    this.pcmQueue = [];
    this.recentMidi = [];
    this.smoothed = 0;
    this.hasSmoothed = false;
    this.hasPitch = false;
    this.level = 0;
    this.levelStep = 0;
    this.letter = '';
    this.accidental = '';
    this.octaveText = '';
    this.accent = Accent.NONE;
    this.needsRedraw = true;
  }

  // ---------------------------------------------------------------- 音频处理

  private onPcm(pcm: Int16Array): void {
    for (let i = 0; i < pcm.length; i++) {
      this.pcmQueue.push(pcm[i]);
    }
    const overflow: number = this.pcmQueue.length - MAX_QUEUE;
    if (overflow > 0) {
      this.pcmQueue.splice(0, overflow);
    }
  }

  private onTick(): void {
    if (this.phase === RecogPhase.RECORDING) {
      this.consumeFrames();
      this.needsRedraw = true;
    }
    if (this.canvasReady && this.needsRedraw) {
      this.drawDial();
      this.needsRedraw = false;
    }
  }

  private consumeFrames(): void {
    let processed: number = 0;
    while (this.pcmQueue.length >= FRAME_SIZE && processed < 4) {
      const frame = new Int16Array(FRAME_SIZE);
      for (let i = 0; i < FRAME_SIZE; i++) {
        frame[i] = this.pcmQueue[i];
      }
      this.pcmQueue.splice(0, HOP_SIZE);
      this.analyzeFrame(frame);
      processed++;
    }
  }

  private analyzeFrame(frame: Int16Array): void {
    this.updateLevel(frame);

    const freq: number = this.analyzer.detect(frame);
    if (freq <= 0) {
      this.clearReading('');
      return;
    }
    const rawMidi: number = frequencyToMidi(freq);
    if (rawMidi < BOTTOM_MIDI - 1 || rawMidi > TOP_MIDI + 1) {
      this.clearReading('');
      return;
    }

    // 中值滤波稳定音名判定，指数平滑稳定指针走向；指针跟随中值结果，避免被单帧野值带偏。
    this.recentMidi.push(rawMidi);
    if (this.recentMidi.length > NOTE_MEDIAN) {
      this.recentMidi.shift();
    }
    const stableMidi: number = this.medianOf(this.recentMidi);
    this.smoothed = this.hasSmoothed
      ? this.smoothed * (1 - NEEDLE_ALPHA) + stableMidi * NEEDLE_ALPHA
      : stableMidi;
    this.hasSmoothed = true;

    const reading: PitchReading = readingFromMidi(this.smoothed);
    if (!reading.valid) {
      this.clearReading('');
      return;
    }
    this.applyReading(reading, stableMidi);
  }

  private medianOf(values: number[]): number {
    const sorted: number[] = values.slice();
    sorted.sort((a: number, b: number) => a - b);
    return sorted[Math.floor(sorted.length / 2)];
  }

  /** 由平滑后的音高刷新顶部音名、评语与指针角度。 */
  private applyReading(reading: PitchReading, stableMidi: number): void {
    const displayMidi: number = Math.round(stableMidi);
    const nextLetter: string = noteLetter(displayMidi);
    const nextAcc: string = noteAccidental(displayMidi);
    const nextOctave: string = noteOctave(displayMidi).toString();
    if (nextLetter !== this.letter) {
      this.letter = nextLetter;
    }
    if (nextAcc !== this.accidental) {
      this.accidental = nextAcc;
    }
    if (nextOctave !== this.octaveText) {
      this.octaveText = nextOctave;
    }

    const nextVerdict: string = verdictLabel(reading.cents, true);
    if (nextVerdict !== this.verdict) {
      this.verdict = nextVerdict;
    }
    const nextAccent: Accent = reading.accuracy === 1 ? Accent.IN_TUNE
      : (reading.accuracy === 2 ? Accent.SHARP : Accent.FLAT);
    if (nextAccent !== this.accent) {
      this.accent = nextAccent;
    }

    this.hasPitch = true;
    // 指针角 = 音级 * 30° + 音分偏移，C 在正上方。
    this.needleDeg = (((this.smoothed % 12) + 12) % 12) * STEP_DEG;
  }

  /** 无有效音高：清空音名，评语回到等待态，指针淡出。 */
  private clearReading(whenIdle: string): void {
    this.hasPitch = false;
    if (this.letter.length > 0) {
      this.letter = '';
      this.accidental = '';
      this.octaveText = '';
    }
    if (this.accent !== Accent.NONE) {
      this.accent = Accent.NONE;
    }
    const next: string = whenIdle.length > 0 ? whenIdle
      : (this.isRecording ? '正在听…' : '点开始，随后唱一个音');
    if (next !== this.verdict) {
      this.verdict = next;
    }
  }

  /** 输入电平：把帧 RMS 折算到 -60~0dB 的 0~1 区间，驱动底部电平条。 */
  private updateLevel(frame: Int16Array): void {
    let sum: number = 0;
    for (let i = 0; i < frame.length; i++) {
      const v: number = frame[i] / 32768;
      sum += v * v;
    }
    const rms: number = Math.sqrt(sum / frame.length);
    const db: number = 20 * Math.log10(rms + 1e-6);
    let target: number = (db + 60) / 60;
    if (target < 0) {
      target = 0;
    } else if (target > 1) {
      target = 1;
    }
    this.level += (target - this.level) * 0.35;
    const step: number = Math.round(this.level * METER_BARS);
    if (step !== this.levelStep) {
      this.levelStep = step;
    }
  }

  // ---------------------------------------------------------------- 绘制

  private deg2rad(deg: number): number {
    return deg * Math.PI / 180;
  }

  /** 当前八度在弧带中的格子序号；无音高或超出 0~6 时返回 -1。 */
  private activeOctave(): number {
    if (!this.hasPitch || this.octaveText.length === 0) {
      return -1;
    }
    const value: number = Number.parseInt(this.octaveText);
    if (Number.isNaN(value)) {
      return -1;
    }
    if (value < 0) {
      return 0;
    }
    return value > BAND_CELLS - 1 ? BAND_CELLS - 1 : value;
  }

  private drawDial(): void {
    if (!this.canvasReady) {
      return;
    }
    const width: number = this.dialWidth;
    const height: number = this.dialHeight;
    if (width <= 0 || height <= 0) {
      return;
    }
    const ctx = this.ctx;
    ctx.clearRect(0, 0, width, height);

    // 八度弧外径是 1.155R，必须给左右留出余量，否则窄屏上弧带会被裁掉。
    const radius: number = Math.min(width * 0.425, height * 0.44);
    const cx: number = width / 2;
    // 圆盘 + 弧带整体（高度 2.155R）略偏上放置，避免表盘在竖向显得漂浮。
    const cy: number = (height - radius * 2.155) * 0.40 + radius;

    this.drawFace(ctx, cx, cy, radius);
    this.drawTicks(ctx, cx, cy, radius);
    this.drawNoteLabels(ctx, cx, cy, radius);
    this.drawNeedle(ctx, cx, cy, radius);
    this.drawOctaveBand(ctx, cx, cy, radius);
  }

  private drawFace(ctx: CanvasRenderingContext2D, cx: number, cy: number, radius: number): void {
    const gradient = ctx.createRadialGradient(cx, cy, radius * 0.05, cx, cy, radius);
    gradient.addColorStop(0, C_DIAL_CENTER);
    gradient.addColorStop(1, C_DIAL_EDGE);
    ctx.fillStyle = gradient;
    ctx.beginPath();
    ctx.arc(cx, cy, radius, 0, Math.PI * 2);
    ctx.fill();
    ctx.strokeStyle = C_DIAL_LINE;
    ctx.lineWidth = 1;
    ctx.stroke();
  }

  /** 刻度：每 6° 一根短刻度，每 30°（正好一个音）一根长刻度。 */
  private drawTicks(ctx: CanvasRenderingContext2D, cx: number, cy: number, radius: number): void {
    ctx.strokeStyle = C_TICK;
    ctx.lineCap = 'round';
    for (let i = 0; i < 60; i++) {
      const major: boolean = i % 5 === 0;
      const rIn: number = radius * (major ? 0.828 : 0.868);
      const rOut: number = radius * 0.922;
      const rad: number = this.deg2rad(i * 6 - 90);
      ctx.beginPath();
      ctx.moveTo(cx + rIn * Math.cos(rad), cy + rIn * Math.sin(rad));
      ctx.lineTo(cx + rOut * Math.cos(rad), cy + rOut * Math.sin(rad));
      ctx.lineWidth = major ? 2.2 : 1;
      ctx.stroke();
    }
  }

  private drawNoteLabels(ctx: CanvasRenderingContext2D, cx: number, cy: number, radius: number): void {
    const labelRadius: number = radius * 0.705;
    const fontVp: number = Math.max(11, radius * 0.125);
    // Canvas 的 ctx.font 字号单位是 px（物理像素），坐标单位是 vp，这里必须换算。
    ctx.font = `${this.getUIContext().vp2px(fontVp)}px sans-serif`;
    ctx.textAlign = 'center';
    ctx.textBaseline = 'middle';
    ctx.fillStyle = C_INK;
    for (let pc = 0; pc < 12; pc++) {
      const rad: number = this.deg2rad(pc * STEP_DEG - 90);
      ctx.fillText(DIAL_NAMES[pc], cx + labelRadius * Math.cos(rad), cy + labelRadius * Math.sin(rad));
    }
  }

  private drawNeedle(ctx: CanvasRenderingContext2D, cx: number, cy: number, radius: number): void {
    const rad: number = this.deg2rad(this.needleDeg - 90);
    const tip: number = radius * 0.805;
    ctx.globalAlpha = this.hasPitch ? 1 : 0.22;
    ctx.strokeStyle = C_GOLD;
    ctx.lineWidth = Math.max(3, radius * 0.032);
    ctx.lineCap = 'round';
    ctx.beginPath();
    ctx.moveTo(cx, cy);
    ctx.lineTo(cx + tip * Math.cos(rad), cy + tip * Math.sin(rad));
    ctx.stroke();

    // 轴心：单个圆。
    ctx.fillStyle = C_GOLD;
    ctx.beginPath();
    ctx.arc(cx, cy, radius * 0.072, 0, Math.PI * 2);
    ctx.fill();
    ctx.globalAlpha = 1;
  }

  /** 底部八度弧带：0~6 共 7 格，以正下方为中心对称，当前八度用金色高亮。 */
  private drawOctaveBand(ctx: CanvasRenderingContext2D, cx: number, cy: number, radius: number): void {
    const rIn: number = radius * 1.005;
    const rOut: number = radius * 1.155;
    const gap: number = 1.2;
    // 弧带起点：中心角 + 总跨度的一半，保证左右对称。
    const start: number = BAND_CENTER_DEG + (BAND_CELL_DEG * BAND_CELLS) / 2;
    const active: number = this.activeOctave();
    const fontVp: number = Math.max(10, radius * 0.105);
    ctx.font = `${this.getUIContext().vp2px(fontVp)}px sans-serif`;
    ctx.textAlign = 'center';
    ctx.textBaseline = 'middle';

    for (let i = 0; i < BAND_CELLS; i++) {
      const a0: number = start - i * BAND_CELL_DEG - gap / 2;
      const a1: number = start - (i + 1) * BAND_CELL_DEG + gap / 2;
      const isActive: boolean = i === active;
      ctx.fillStyle = isActive ? C_GOLD : C_BAND;
      ctx.beginPath();
      ctx.arc(cx, cy, rOut, this.deg2rad(a0), this.deg2rad(a1), true);
      ctx.arc(cx, cy, rIn, this.deg2rad(a1), this.deg2rad(a0), false);
      ctx.closePath();
      ctx.fill();

      const mid: number = this.deg2rad((a0 + a1) / 2);
      const textR: number = (rIn + rOut) / 2;
      ctx.fillStyle = isActive ? '#2B2410' : C_BAND_TEXT;
      ctx.fillText(i.toString(), cx + textR * Math.cos(mid), cy + textR * Math.sin(mid));
    }
  }

  // ---------------------------------------------------------------- 界面

  private verdictColor(): string {
    if (this.accent === Accent.SHARP) {
      return C_RED;
    }
    if (this.accent === Accent.FLAT) {
      return C_BLUE;
    }
    if (this.accent === Accent.IN_TUNE) {
      return C_GREEN;
    }
    return C_INK;
  }

  private barColor(index: number): string {
    if (index >= this.levelStep) {
      return C_METER_IDLE;
    }
    if (index < 10) {
      return C_GREEN;
    }
    if (index < 12) {
      return C_GOLD_DEEP;
    }
    return C_RED;
  }

  build() {
    Column() {
      this.buildHeader()
      this.buildDial()
      this.buildMeter()
      this.buildButtons()
    }
    .width('100%')
    .height('100%')
    .linearGradient({
      direction: GradientDirection.Bottom,
      colors: [['#F8F4EE', 0.0], ['#E8E2D9', 1.0]]
    })
  }

  @Builder
  buildHeader() {
    Column() {
      Row() {
        Text(this.letter)
          .id('note_letter')
          .fontSize(84)
          .fontColor(C_COPPER)
          .fontWeight(FontWeight.Regular)
        Column() {
          Text(this.accidental)
            .id('note_accidental')
            .fontSize(26)
            .fontColor(C_COPPER)
          Text(this.octaveText)
            .id('octave_label')
            .fontSize(32)
            .fontColor(C_COPPER)
        }
        .height(92)
        .alignItems(HorizontalAlign.Start)
        .justifyContent(FlexAlign.SpaceBetween)
        .margin({ left: 2, top: 4, bottom: 4 })
      }
      .layoutWeight(1)
      .width('100%')
      .justifyContent(FlexAlign.Center)
      .alignItems(VerticalAlign.Center)

      Row() {
        Text('♭')
          .fontSize(22)
          .fontColor(C_INK)
        Text(this.verdict)
          .id('verdict_label')
          .fontSize(17)
          .fontColor(this.verdictColor())
          .layoutWeight(1)
          .textAlign(TextAlign.Center)
          .maxLines(1)
        Text('♯')
          .fontSize(22)
          .fontColor(C_INK)
      }
      .width('100%')
      .height(42)
      .padding({ left: 18, right: 18 })

      Row()
        .width('100%')
        .height(2.5)
        .backgroundColor(C_BLUE)
    }
    .width('100%')
    .height(HEADER_H)
  }

  @Builder
  buildDial() {
    Canvas(this.ctx)
      .width('100%')
      .layoutWeight(1)
      .onReady(() => {
        this.canvasReady = true;
        this.needsRedraw = true;
        this.drawDial();
      })
      .onAreaChange((oldArea: Area, newArea: Area) => {
        const width: number = newArea.width as number;
        const height: number = newArea.height as number;
        if (width > 0) {
          this.dialWidth = width;
        }
        if (height > 0) {
          this.dialHeight = height;
        }
        this.needsRedraw = true;
      })
  }

  @Builder
  buildMeter() {
    Row({ space: 3 }) {
      ForEach(this.meterIndexes, (index: number) => {
        Column()
          .width(3.5)
          .height(11)
          .borderRadius(1.5)
          .backgroundColor(this.barColor(index))
      }, (index: number) => index.toString())
    }
    .id('level_meter')
    .width('100%')
    .height(26)
    .justifyContent(FlexAlign.Center)
  }

  @Builder
  buildButtons() {
    Row() {
      Button('开始识别')
        .id('start_btn')
        .fontSize(15)
        .fontWeight(FontWeight.Medium)
        .height(44)
        .layoutWeight(1)
        .enabled(!this.isRecording)
        .backgroundColor(this.isRecording ? '#E6DFD3' : C_GOLD)
        .fontColor(this.isRecording ? '#A9A196' : '#3B2E0E')
        .onClick(() => {
          this.onStartClick();
        })
      Button('停止识别')
        .id('stop_btn')
        .fontSize(15)
        .height(44)
        .layoutWeight(1)
        .margin({ left: 12 })
        .enabled(this.isRecording)
        .backgroundColor(this.isRecording ? '#4A4640' : '#E3DCD0')
        .fontColor(this.isRecording ? '#F5F1EA' : '#B3ABA0')
        .onClick(() => {
          this.onStopClick();
        })
    }
    .width('100%')
    .padding({ left: 18, right: 18 })
    .margin({ top: 4, bottom: 10 })
  }
}
