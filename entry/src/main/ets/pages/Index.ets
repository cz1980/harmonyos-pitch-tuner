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
  AccuracyState,
  PitchReading,
  accuracyLabel,
  formatCents,
  frequencyToMidi,
  midiToNoteName,
  readingFromMidi,
  BOTTOM_MIDI,
  FRAME_SIZE,
  HOP_SIZE,
  MAX_QUEUE,
  SCALE_MIDIS,
  TOP_MIDI,
  WINDOW_MS
} from '../model/PitchTypes';

const DOMAIN: number = 0x0100;
const TAG: string = 'PitchPage';

/** 曲线上的一个采样点；valid=false 表示该时刻无有效音高，曲线在此断开。 */
class CurvePoint {
  public time: number = 0;
  public midi: number = 0;
  public valid: boolean = false;
}

/** 识别状态机：空闲 / 申请授权中 / 识别中 / 停止中。 */
enum RecogPhase {
  IDLE = 0,
  REQUESTING = 1,
  RECORDING = 2,
  STOPPING = 3
}

@Entry
@Component
struct Index {
  @State noteLabel: string = '--';
  @State centsLabel: string = '--';
  @State accuracyText: string = '--';
  @State statusText: string = '未开始';
  @State isRecording: boolean = false;
  @State pointerRatio: number = 0.5;
  @State chartWidth: number = 0;
  @State chartHeight: number = 0;
  @State trackWidth: number = 0;
  @State curveMeterWidth: number = 0;
  @State pointerRightWidth: number = 0;
  @State pointerLeftWidth: number = 0;
  @StorageProp('appForeground') @Watch('handleForegroundChange') appForeground: boolean = true;

  private ctx: CanvasRenderingContext2D = new CanvasRenderingContext2D(new RenderingContextSettings(true));
  private canvasReady: boolean = false;
  private analyzer: PitchAnalyzer = new PitchAnalyzer();
  private mic: MicCapturer = new MicCapturer();
  private points: CurvePoint[] = [];
  private pcmQueue: number[] = [];
  private phase: RecogPhase = RecogPhase.IDLE;
  private targetMidi: number = 69;
  private frozenTime: number = 0;
  private lastActiveMs: number = 0;
  private timerId: number = -1;
  private needsRedraw: boolean = true;

  aboutToAppear(): void {
    this.frozenTime = Date.now();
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
    this.statusText = '请求麦克风权限';

    const hostContext = this.getUIContext().getHostContext();
    if (hostContext === undefined) {
      this.phase = RecogPhase.IDLE;
      this.statusText = '需要麦克风权限';
      return;
    }
    const granted: boolean = await ensureMicPermission(hostContext as common.UIAbilityContext);
    if (!granted) {
      this.phase = RecogPhase.IDLE;
      this.statusText = '需要麦克风权限';
      hilog.info(DOMAIN, TAG, '%{public}s', 'mic permission denied');
      return;
    }
    if (this.phase !== RecogPhase.REQUESTING) {
      // 等待授权期间用户点了停止或页面退出。
      return;
    }

    this.resetSession();
    const started: boolean = await this.mic.start((pcm: Int16Array) => {
      this.onPcm(pcm);
    });
    if (!started) {
      this.phase = RecogPhase.IDLE;
      this.statusText = '麦克风启动失败';
      return;
    }
    this.phase = RecogPhase.RECORDING;
    this.isRecording = true;
    this.statusText = '正在识别';
    this.frozenTime = Date.now();
    this.needsRedraw = true;
  }

  private async onStopClick(): Promise<void> {
    if (this.phase !== RecogPhase.RECORDING) {
      return;
    }
    await this.stopSession(true);
  }

  private async stopSession(updateStatus: boolean): Promise<void> {
    if (this.phase === RecogPhase.STOPPING) {
      return;
    }
    this.phase = RecogPhase.STOPPING;
    this.isRecording = false;
    await this.mic.stop();
    this.pcmQueue = [];
    this.phase = RecogPhase.IDLE;
    this.frozenTime = this.lastActiveMs > 0 ? this.lastActiveMs : Date.now();
    this.clearReading();
    if (updateStatus) {
      this.statusText = '已停止';
    }
    this.needsRedraw = true;
  }

  handleForegroundChange(): void {
    if (!this.appForeground && this.phase === RecogPhase.RECORDING) {
      this.stopSession(true);
    }
  }

  private resetSession(): void {
    this.points = [];
    this.pcmQueue = [];
    this.targetMidi = 69;
    this.lastActiveMs = 0;
    this.clearReading();
    this.updateMeters();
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
      this.drawChart();
      this.needsRedraw = false;
    }
  }

  private consumeFrames(): void {
    let processed: number = 0;
    while (this.pcmQueue.length >= FRAME_SIZE && processed < 4) {
      const frame = new Int16Array(FRAME_SIZE);
      const offset: number = this.pcmQueue.length - FRAME_SIZE;
      for (let i = 0; i < FRAME_SIZE; i++) {
        frame[i] = this.pcmQueue[offset + i];
      }
      this.pcmQueue.splice(0, HOP_SIZE);
      this.analyzeFrame(frame);
      processed++;
    }
    if (processed === 0) {
      this.markSilent();
    }
  }

  private analyzeFrame(frame: Int16Array): void {
    const freq: number = this.analyzer.detect(frame);
    if (freq > 0) {
      const reading: PitchReading = readingFromMidi(frequencyToMidi(freq));
      if (reading.valid) {
        this.applyReading(reading);
        this.targetMidi = reading.nearestMidi;
        this.pushPoint(reading.midiFloat, true);
        return;
      }
    }
    this.markSilent();
  }

  private applyReading(reading: PitchReading): void {
    this.noteLabel = reading.noteName;
    this.centsLabel = formatCents(reading);
    this.accuracyText = accuracyLabel(reading.accuracy);
    const clamped: number = Math.max(-50, Math.min(50, reading.cents));
    this.pointerRatio = (clamped + 50) / 100;
  }

  private markSilent(): void {
    this.clearReading();
    this.pushPoint(0, false);
  }

  /**
   * 无有效音高：音名、音分、音准显示「--」，指针回到正中；黄色基准框保持不动。
   */
  private clearReading(): void {
    this.noteLabel = '--';
    this.centsLabel = '--';
    this.accuracyText = '--';
    this.pointerRatio = 0.5;
    this.updateMeters();
  }

  private pushPoint(midi: number, valid: boolean): void {
    const now: number = Date.now();
    const point = new CurvePoint();
    point.time = now;
    point.midi = midi;
    point.valid = valid;
    this.points.push(point);
    this.lastActiveMs = now;

    const cutoff: number = now - WINDOW_MS - 1000;
    while (this.points.length > 0 && this.points[0].time < cutoff) {
      this.points.shift();
    }
    this.updateMeters();
  }

  private updateMeters(): void {
    const offset: number = (this.pointerRatio - 0.5) * this.trackWidth;
    // 最小保留 1vp，保证零偏移时度量元素仍然存在且可被识别。
    this.pointerRightWidth = offset > 0 ? offset + 1 : 1;
    this.pointerLeftWidth = offset < 0 ? -offset + 1 : 1;
    const meter: number = this.points.length * 2 + 1;
    this.curveMeterWidth = meter > 180 ? 180 : meter;
  }

  // ---------------------------------------------------------------- 绘制

  private scaleTop(midi: number): number {
    const ratio: number = (TOP_MIDI - midi) / (TOP_MIDI - BOTTOM_MIDI);
    return ratio * this.chartHeight - 7;
  }

  private pointerOffsetX(): number {
    return (this.pointerRatio - 0.5) * this.trackWidth;
  }

  private drawChart(): void {
    if (!this.canvasReady) {
      return;
    }
    const widthVp: number = this.chartWidth;
    const heightVp: number = this.chartHeight;
    if (widthVp <= 0 || heightVp <= 0) {
      return;
    }
    const ctx = this.ctx;
    // 1vp 对应的物理像素数，Canvas 绘制统一使用像素单位。
    const unit: number = this.getUIContext().vp2px(1);
    const w: number = widthVp * unit;
    const h: number = heightVp * unit;
    const rowHeight: number = h / (TOP_MIDI - BOTTOM_MIDI);

    ctx.clearRect(0, 0, w, h);

    // 浅灰横向网格线，与左侧刻度音名一一对齐。
    ctx.strokeStyle = '#4F4F4F';
    ctx.lineWidth = unit;
    for (let i = 0; i < SCALE_MIDIS.length; i++) {
      const y: number = (TOP_MIDI - SCALE_MIDIS[i]) * rowHeight;
      ctx.beginPath();
      ctx.moveTo(0, y);
      ctx.lineTo(w, y);
      ctx.stroke();
    }

    // 黄色基准框：横向覆盖全宽，纵向以目标标准音为中心，上下各 25 音分。
    const centerY: number = (TOP_MIDI - this.targetMidi) * rowHeight;
    const bandHeight: number = Math.max(rowHeight * 0.5, unit * 10);
    const top: number = centerY - bandHeight / 2;
    ctx.fillStyle = 'rgba(255, 212, 0, 0.20)';
    ctx.fillRect(0, top, w, bandHeight);
    ctx.strokeStyle = '#FFD400';
    ctx.lineWidth = unit * 2;
    ctx.strokeRect(unit, top, w - unit * 2, bandHeight);

    // 音高曲线：先白色描边，再橙色主线，保证在黄色框内外都清晰可见。
    const nowMs: number = this.isRecording ? Date.now() : this.frozenTime;
    this.drawLayer(w, rowHeight, nowMs, '#FFFFFF', unit * 5, unit * 3.2);
    this.drawLayer(w, rowHeight, nowMs, '#FF8000', unit * 2.6, unit * 1.8);
  }

  private drawLayer(w: number, rowHeight: number, nowMs: number, color: string,
    lineWidthPx: number, dotRadiusPx: number): void {
    const ctx = this.ctx;
    ctx.strokeStyle = color;
    ctx.fillStyle = color;
    ctx.lineWidth = lineWidthPx;
    ctx.lineCap = 'round';
    ctx.lineJoin = 'round';

    let hasPrev: boolean = false;
    let prevX: number = 0;
    let prevY: number = 0;
    for (let i = 0; i < this.points.length; i++) {
      const point: CurvePoint = this.points[i];
      const age: number = nowMs - point.time;
      if (age > WINDOW_MS) {
        continue;
      }
      const x: number = w - (age / WINDOW_MS) * w;
      if (!point.valid) {
        hasPrev = false;
        continue;
      }
      const y: number = (TOP_MIDI - point.midi) * rowHeight;
      if (hasPrev) {
        ctx.beginPath();
        ctx.moveTo(prevX, prevY);
        ctx.lineTo(x, y);
        ctx.stroke();
      }
      ctx.beginPath();
      ctx.arc(x, y, dotRadiusPx, 0, Math.PI * 2);
      ctx.fill();
      prevX = x;
      prevY = y;
      hasPrev = true;
    }
  }

  // ---------------------------------------------------------------- 界面

  build() {
    Column() {
      this.buildIndicator()
      this.buildChart()
      this.buildFooter()
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#121212')
    .padding({ left: 12, right: 12, top: 10, bottom: 10 })
  }

  @Builder
  buildIndicator() {
    Column() {
      Row() {
        Text('-50C')
          .fontSize(12)
          .fontColor('#D0D0D0')
          .id('cents_minus_label')
        Stack({ alignContent: Alignment.Center }) {
          Row()
            .width('100%')
            .height(2)
            .backgroundColor('#5A5A5A')
          Row()
            .width(this.pointerRightWidth)
            .height(1)
            .backgroundColor('#1C1C1C')
            .position({ x: 0, y: 0 })
            .id('pointer_right_meter')
            .hitTestBehavior(HitTestMode.None)
          Row()
            .width(this.pointerLeftWidth)
            .height(1)
            .backgroundColor('#1C1C1C')
            .position({ x: 0, y: 0 })
            .id('pointer_left_meter')
            .hitTestBehavior(HitTestMode.None)
          Row() {
            Column()
              .width(10)
              .height(18)
              .backgroundColor('#FFFFFF')
              .borderRadius(3)
              .id('cents_pointer')
          }
          .width('100%')
          .height('100%')
          .justifyContent(FlexAlign.Center)
          .translate({ x: this.pointerOffsetX(), y: 0 })
        }
        .layoutWeight(1)
        .height(24)
        .onAreaChange((oldArea: Area, newArea: Area) => {
          const width: number = newArea.width as number;
          if (width > 0 && Math.abs(width - this.trackWidth) > 0.5) {
            this.trackWidth = width;
            this.updateMeters();
          }
        })
        Text('+50C')
          .fontSize(12)
          .fontColor('#D0D0D0')
          .id('cents_plus_label')
      }
      .width('100%')

      Row() {
        Text(this.noteLabel)
          .id('note_label')
          .fontSize(22)
          .fontWeight(FontWeight.Bold)
          .fontColor('#FFFFFF')
          .width(96)
          .textAlign(TextAlign.Center)
        Text(this.centsLabel)
          .id('cents_label')
          .fontSize(15)
          .fontColor('#FFB74D')
          .width(56)
          .textAlign(TextAlign.Center)
        Text(this.accuracyText)
          .id('accuracy_label')
          .fontSize(15)
          .fontColor('#FFD400')
          .width(56)
          .textAlign(TextAlign.Center)
      }
      .width('100%')
      .justifyContent(FlexAlign.Center)
      .margin({ top: 4 })
    }
    .width('100%')
    .padding(10)
    .backgroundColor('#1C1C1C')
    .borderRadius(12)
  }

  @Builder
  buildChart() {
    Row() {
      Stack({ alignContent: Alignment.TopStart }) {
        ForEach(SCALE_MIDIS, (midi: number) => {
          Text(midiToNoteName(midi))
            .fontSize(11)
            .fontColor('#B0B0B0')
            .width('100%')
            .textAlign(TextAlign.Center)
            .position({ x: 0, y: this.scaleTop(midi) })
        }, (midi: number) => midi.toString())
      }
      .width(46)
      .height('100%')

      Stack({ alignContent: Alignment.TopStart }) {
        Canvas(this.ctx)
          .width('100%')
          .height('100%')
          .onReady(() => {
            this.canvasReady = true;
            this.needsRedraw = true;
            this.drawChart();
          })
          .onAreaChange((oldArea: Area, newArea: Area) => {
            const width: number = newArea.width as number;
            const height: number = newArea.height as number;
            if (width > 0) {
              this.chartWidth = width;
            }
            if (height > 0) {
              this.chartHeight = height;
            }
            this.needsRedraw = true;
          })
        Row()
          .width(this.curveMeterWidth)
          .height(1)
          .backgroundColor('#121212')
          .position({ x: 0, y: 0 })
          .id('curve_meter')
          .hitTestBehavior(HitTestMode.None)
      }
      .layoutWeight(1)
      .height('100%')
    }
    .width('100%')
    .layoutWeight(1)
    .margin({ top: 10 })
  }

  @Builder
  buildFooter() {
    Column() {
      Text(this.statusText)
        .id('status_label')
        .fontSize(13)
        .fontColor('#BDBDBD')
        .height(18)
        .textAlign(TextAlign.Center)
      Row() {
        Button('开始识别')
          .id('start_btn')
          .fontSize(15)
          .height(42)
          .layoutWeight(1)
          .enabled(!this.isRecording)
          .backgroundColor(this.isRecording ? '#3A3A3A' : '#FF8000')
          .fontColor(this.isRecording ? '#7A7A7A' : '#FFFFFF')
          .onClick(() => {
            this.onStartClick();
          })
        Button('停止识别')
          .id('stop_btn')
          .fontSize(15)
          .height(42)
          .layoutWeight(1)
          .margin({ left: 12 })
          .enabled(this.isRecording)
          .backgroundColor(this.isRecording ? '#2E2E2E' : '#262626')
          .fontColor(this.isRecording ? '#FFFFFF' : '#6E6E6E')
          .onClick(() => {
            this.onStopClick();
          })
      }
      .width('100%')
      .margin({ top: 6 })
    }
    .width('100%')
    .margin({ top: 8 })
  }
}