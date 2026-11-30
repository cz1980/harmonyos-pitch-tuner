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
  PitchReading,
  accuracyLabel,
  formatCents,
  frequencyToMidi,
  isNaturalNote,
  midiToNoteName,
  readingFromMidi,
  BOTTOM_MIDI,
  DEFAULT_VIEW_TOP,
  FRAME_SIZE,
  HOP_SIZE,
  MAX_QUEUE,
  TOP_MIDI,
  VIEW_ROWS,
  WINDOW_MS
} from '../model/PitchTypes';

const DOMAIN: number = 0x0100;
const TAG: string = 'PitchPage';

// ------------------------------------------------------------------ 配色
// 取自参考原型实测像素值，保证与原型一致的深色卷帘观感。
const COLOR_PAGE: string = '#000000';
const COLOR_PANEL: string = '#1D2025';
const COLOR_ROW_NATURAL: string = '#2E3339';
const COLOR_ROW_SHARP: string = '#222A2C';
const COLOR_CHIP_BG: string = '#BFC8D1';
const COLOR_CHIP_TEXT: string = '#0F1216';
const COLOR_BAND: string = '#D57D01';
const COLOR_CURVE: string = '#FFF6E3';
const COLOR_PLAYHEAD: string = '#C7CFD7';
const COLOR_TRACK: string = '#3B4149';
const COLOR_TEXT_DIM: string = '#8A939C';
const COLOR_ACCENT: string = '#D57D01';

/** 播放头位置占绘图区宽度比例，右侧留出少量「未来」区域，与原型一致。 */
const PLAYHEAD_RATIO: number = 0.865;
/** 音高进入距上下边缘 EDGE_ROWS 行内才触发视口平移。 */
const EDGE_ROWS: number = 2;
/** 触发后把当前音放到距该边缘 FOLLOW_ROWS 行处，差值即回滞，避免来回抖动。 */
const FOLLOW_ROWS: number = 4;
/** 平滑系数：曲线跟随原始音高的比例。 */
const SMOOTH_ALPHA: number = 0.42;

/** 曲线上的一个采样点；valid=false 表示该时刻无有效音高，曲线在此断开。 */
class CurvePoint {
  public time: number = 0;
  public midi: number = 0;
  public noteMidi: number = 0;
  public valid: boolean = false;
}

/** 橘色参考块：某个目标标准音持续的一段时间。 */
class Band {
  public noteMidi: number = 0;
  public startTime: number = 0;
  public endTime: number = 0;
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
  /** 视口顶部对应的 MIDI 值（y=0 处的音高），随演唱音高平滑下移。 */
  @State viewTop: number = DEFAULT_VIEW_TOP;
  @State chartWidth: number = 0;
  @State chartHeight: number = 0;
  @State trackWidth: number = 0;
  @StorageProp('appForeground') @Watch('handleForegroundChange') appForeground: boolean = true;

  private ctx: CanvasRenderingContext2D = new CanvasRenderingContext2D(new RenderingContextSettings(true));
  private canvasReady: boolean = false;
  private analyzer: PitchAnalyzer = new PitchAnalyzer();
  private mic: MicCapturer = new MicCapturer();
  private points: CurvePoint[] = [];
  private pcmQueue: number[] = [];
  private recentMidi: number[] = [];
  private phase: RecogPhase = RecogPhase.IDLE;
  private targetMidi: number = 69;
  private viewTarget: number = DEFAULT_VIEW_TOP;
  /** 手势拖动开始时的视口顶部，避免累计位移换算漂移。 */
  private dragBaseTop: number = DEFAULT_VIEW_TOP;
  /** 用户手动定位视口后，暂停自动跟随，直到音高跑出画面或重新开始识别。 */
  private manualHold: boolean = false;
  private frozenTime: number = 0;
  private lastActiveMs: number = 0;
  private timerId: number = -1;
  private needsRedraw: boolean = true;
  private smoothed: number = 0;
  private hasSmoothed: boolean = false;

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
    this.recentMidi = [];
    this.targetMidi = 69;
    this.lastActiveMs = 0;
    this.smoothed = 0;
    this.hasSmoothed = false;
    // 保留用户手动调好的视口位置，不要让「开始识别」把画面弹回顶部。
    this.viewTarget = this.viewTop;
    this.clearReading();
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
    // 视口平滑跟随：只在需要时改变，避免每帧微抖。
    if (Math.abs(this.viewTop - this.viewTarget) > 0.005) {
      this.viewTop += (this.viewTarget - this.viewTop) * 0.18;
      this.needsRedraw = true;
    }
    if (this.canvasReady && this.needsRedraw) {
      this.drawChart();
      this.needsRedraw = false;
    }
  }

  private consumeFrames(): void {
    let processed: number = 0;
    // 从队列头部取连续帧，避免「取尾部丢弃头部」造成的分析窗口跳变。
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
    const freq: number = this.analyzer.detect(frame);
    if (freq <= 0) {
      this.markSilent();
      return;
    }
    const rawMidi: number = frequencyToMidi(freq);
    if (rawMidi < BOTTOM_MIDI - 1 || rawMidi > TOP_MIDI + 1) {
      this.markSilent();
      return;
    }

    // 中值滤波稳定音名判定，指数平滑稳定曲线走向，避免逐帧抖动。
    this.recentMidi.push(rawMidi);
    if (this.recentMidi.length > 5) {
      this.recentMidi.shift();
    }
    const stableMidi: number = this.medianOf(this.recentMidi);
    this.smoothed = this.hasSmoothed ? this.smoothed * (1 - SMOOTH_ALPHA) + rawMidi * SMOOTH_ALPHA : rawMidi;
    this.hasSmoothed = true;

    const clamped: number = Math.max(BOTTOM_MIDI, Math.min(TOP_MIDI, this.smoothed));
    const reading: PitchReading = readingFromMidi(clamped);
    if (!reading.valid) {
      this.markSilent();
      return;
    }
    const noteMidi: number = Math.max(BOTTOM_MIDI, Math.min(TOP_MIDI, Math.round(stableMidi)));
    this.applyReading(reading);
    this.targetMidi = noteMidi;
    this.updateViewport(clamped);
    this.pushPoint(clamped, noteMidi, true);
  }

  /**
   * 视口跟随：默认停在 E5 起算的 22 行内；唱到视口下方时整体平滑下移，
   * 让当前音至少位于底部往上 3 行处。只平移不缩放，行高与音名字号恒定。
   */
  /**
   * 视口跟随：带死区，音高停留在视口中段时视口完全不动；
   * 只有当音高逼近上下边缘时才平移一次，把它放回距边缘 FOLLOW_ROWS 行的位置。
   * 只平移不缩放，行高与音名字号恒定。
   */
  private updateViewport(pitch: number): void {
    // 用户手动定位过视口时先不抢，除非唱出了画面。
    const inView: boolean = pitch <= this.viewTop - 1 && pitch >= this.viewTop - VIEW_ROWS + 1;
    if (this.manualHold && inView) {
      return;
    }
    this.manualHold = false;

    const base: number = this.viewTarget;
    if (pitch > base - EDGE_ROWS) {
      // 逼近上边缘：整体上移，让当前音落回距顶部 FOLLOW_ROWS 行处。
      this.viewTarget = this.clampViewTop(pitch + FOLLOW_ROWS);
    } else if (pitch < base - VIEW_ROWS + EDGE_ROWS) {
      // 逼近下边缘：整体下移，让当前音落回距底部 FOLLOW_ROWS 行处。
      this.viewTarget = this.clampViewTop(pitch + VIEW_ROWS - FOLLOW_ROWS);
    }
  }

  /** 视口顶部的允许范围：上方不超过 E5，下方最多把 E2 露在最底。 */
  private clampViewTop(top: number): number {
    const minTop: number = BOTTOM_MIDI + VIEW_ROWS - 0.5;
    const maxTop: number = DEFAULT_VIEW_TOP;
    if (top < minTop) {
      return minTop;
    }
    return top > maxTop ? maxTop : top;
  }

  private medianOf(values: number[]): number {
    const sorted: number[] = values.slice();
    sorted.sort((a: number, b: number) => a - b);
    return sorted[Math.floor(sorted.length / 2)];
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
    this.pushPoint(0, 0, false);
  }

  /** 无有效音高：音名、音分、音准显示「--」，指针回到正中。 */
  private clearReading(): void {
    this.noteLabel = '--';
    this.centsLabel = '--';
    this.accuracyText = '--';
    this.pointerRatio = 0.5;
  }

  private pushPoint(midi: number, noteMidi: number, valid: boolean): void {
    const now: number = Date.now();
    const last: CurvePoint | undefined = this.points.length > 0 ? this.points[this.points.length - 1] : undefined;
    if (!valid && (last === undefined || !last.valid)) {
      // 静音只打一个断点即可，避免用无效点淹没时间轴。
      return;
    }
    const point = new CurvePoint();
    point.time = now;
    point.midi = midi;
    point.noteMidi = noteMidi;
    point.valid = valid;
    this.points.push(point);
    if (valid) {
      this.lastActiveMs = now;
    }

    const cutoff: number = now - WINDOW_MS - 2000;
    while (this.points.length > 0 && this.points[0].time < cutoff) {
      this.points.shift();
    }
  }

  // ---------------------------------------------------------------- 绘制

  private nowMs(): number {
    return this.isRecording ? Date.now() : this.frozenTime;
  }

  /**
   * 把时间换算成绘图区横坐标：最新时刻落在播放头，最早时刻落在音名标牌右侧，
   * 保证曲线与参考块不会压到左侧音名列。
   * 注意：ArkUI Canvas 的绘制单位是 vp，不可再乘设备密度。
   */
  private timeToX(time: number, plotLeft: number, width: number): number {
    const playheadX: number = width * PLAYHEAD_RATIO;
    const span: number = playheadX - plotLeft;
    const age: number = this.nowMs() - time;
    const x: number = playheadX - (age / WINDOW_MS) * span;
    if (x < plotLeft) {
      return plotLeft;
    }
    return x > playheadX ? playheadX : x;
  }

  /** 将连续相同目标音的采样点合并为一段参考块。 */
  private buildBands(): Band[] {
    const bands: Band[] = [];
    let current: Band | undefined = undefined;
    for (let i = 0; i < this.points.length; i++) {
      const point: CurvePoint = this.points[i];
      if (!point.valid) {
        if (current !== undefined) {
          bands.push(current);
          current = undefined;
        }
        continue;
      }
      if (current === undefined || current.noteMidi !== point.noteMidi) {
        if (current !== undefined) {
          bands.push(current);
        }
        const band = new Band();
        band.noteMidi = point.noteMidi;
        band.startTime = point.time;
        band.endTime = point.time;
        current = band;
      } else {
        current.endTime = point.time;
      }
    }
    if (current !== undefined) {
      bands.push(current);
    }
    return bands;
  }

  private drawChart(): void {
    if (!this.canvasReady) {
      return;
    }
    const width: number = this.chartWidth;
    const height: number = this.chartHeight;
    if (width <= 0 || height <= 0) {
      return;
    }
    const ctx = this.ctx;
    const rowHeight: number = height / VIEW_ROWS;
    const viewTop: number = this.viewTop;
    // 标牌宽度随行高走（原型约为行高的 2.3 倍），保证放大字号后文字不贴边。
    const chipWidth: number = Math.min(Math.max(rowHeight * 2.35, 42), 76);
    const playheadX: number = width * PLAYHEAD_RATIO;
    const nowMs: number = this.nowMs();
    // 视口内可见的音（含被裁切的半行）。
    const firstMidi: number = Math.min(TOP_MIDI, Math.ceil(viewTop - 0.5));
    const lastMidi: number = Math.max(BOTTOM_MIDI, Math.floor(viewTop - VIEW_ROWS + 0.5));

    ctx.clearRect(0, 0, width, height);

    // 1. 卷帘底色：白键行浅、黑键行深，逐行交替。
    for (let midi = firstMidi; midi >= lastMidi; midi--) {
      const y: number = (viewTop - midi - 0.5) * rowHeight;
      ctx.fillStyle = isNaturalNote(midi) ? COLOR_ROW_NATURAL : COLOR_ROW_SHARP;
      ctx.fillRect(0, y, width, rowHeight + 0.4);
    }

    // 2. 左侧音名标牌：浅色底 + 深色字，只标注白键音（与原型一致）。
    // 注意：Canvas 的 ctx.font 字号单位是 px（物理像素），而坐标与线宽是 vp，
    // 因此字号必须显式乘一次设备密度，否则字会小到看不清（实测差距正好是 density 倍）。
    const chipGap: number = Math.max(1, rowHeight * 0.05);
    const noteFontVp: number = Math.max(11, Math.min(rowHeight * 0.84, 26));
    const noteFontPx: number = this.getUIContext().vp2px(noteFontVp);
    ctx.font = `${noteFontPx}px sans-serif`;
    ctx.textAlign = 'center';
    ctx.textBaseline = 'middle';
    for (let midi = firstMidi; midi >= lastMidi; midi--) {
      if (!isNaturalNote(midi)) {
        continue;
      }
      const y: number = (viewTop - midi - 0.5) * rowHeight;
      ctx.fillStyle = COLOR_CHIP_BG;
      ctx.fillRect(0, y + chipGap, chipWidth, rowHeight - chipGap * 2);
      ctx.fillStyle = COLOR_CHIP_TEXT;
      ctx.fillText(midiToNoteName(midi), chipWidth / 2, y + rowHeight / 2 + 0.4);
    }

    // 3. 橘色参考块：目标标准音所在的整行，横向覆盖该音持续的时长。
    const bands: Band[] = this.buildBands();
    if (bands.length === 0) {
      // 尚未采集到音高时，给出当前目标音的参考区间，便于对照。
      ctx.globalAlpha = 0.45;
      ctx.fillStyle = COLOR_BAND;
      ctx.fillRect(chipWidth, (viewTop - this.targetMidi - 0.5) * rowHeight,
        playheadX - chipWidth, rowHeight);
      ctx.globalAlpha = 1;
    } else {
      for (let i = 0; i < bands.length; i++) {
        const band: Band = bands[i];
        const startX: number = this.timeToX(band.startTime, chipWidth, width);
        const endX: number = this.timeToX(band.endTime, chipWidth, width);
        if (endX <= chipWidth || startX >= playheadX) {
          continue;
        }
        const left: number = Math.max(chipWidth, startX - 0.6);
        ctx.fillStyle = COLOR_BAND;
        ctx.fillRect(left, (viewTop - band.noteMidi - 0.5) * rowHeight,
          Math.max(endX - left, 1.6), rowHeight);
      }
    }

    // 4. 人声音高曲线：白色描边，逐点连成折线，静音处断开。
    ctx.strokeStyle = COLOR_CURVE;
    ctx.lineWidth = Math.max(1.6, rowHeight * 0.085);
    ctx.lineCap = 'round';
    ctx.lineJoin = 'round';
    ctx.beginPath();
    let drawing: boolean = false;
    for (let i = 0; i < this.points.length; i++) {
      const point: CurvePoint = this.points[i];
      if (nowMs - point.time > WINDOW_MS) {
        continue;
      }
      if (!point.valid) {
        drawing = false;
        continue;
      }
      const x: number = this.timeToX(point.time, chipWidth, width);
      const y: number = (viewTop - point.midi) * rowHeight;
      if (drawing) {
        ctx.lineTo(x, y);
      } else {
        ctx.moveTo(x, y);
        drawing = true;
      }
    }
    ctx.stroke();

    // 5. 播放头竖线。
    ctx.fillStyle = COLOR_PLAYHEAD;
    ctx.fillRect(playheadX - 0.6, 0, 1.2, height);
  }

  // ---------------------------------------------------------------- 界面

  build() {
    Column() {
      this.buildIndicator()
      this.buildRoll()
      this.buildFooter()
    }
    .width('100%')
    .height('100%')
    .backgroundColor(COLOR_PAGE)
    .padding({ left: 10, right: 10, top: 8, bottom: 8 })
  }

  @Builder
  buildIndicator() {
    Column() {
      // 音名居中大字，两侧标出 ±50 音分端点（与原型同一行）。
      Stack({ alignContent: Alignment.Center }) {
        Row() {
          Text('-50c')
            .fontSize(11)
            .fontColor(COLOR_TEXT_DIM)
            .id('cents_minus_label')
          Blank()
          Text('+50c')
            .fontSize(11)
            .fontColor(COLOR_TEXT_DIM)
            .id('cents_plus_label')
        }
        .width('100%')

        Text(this.noteLabel)
          .id('note_label')
          .fontSize(24)
          .fontWeight(FontWeight.Bold)
          .fontColor('#FFFFFF')
          .letterSpacing(0.5)
      }
      .width('100%')
      .height(30)

      // 音分指针：白色滑条在 ±50 音分之间移动。
      Stack({ alignContent: Alignment.Center }) {
        Row()
          .width('100%')
          .height(1)
          .backgroundColor(COLOR_TRACK)
        Row() {
          Column()
            .width(9)
            .height(16)
            .backgroundColor('#FFFFFF')
            .borderRadius(3)
            .id('cents_pointer')
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .translate({ x: (this.pointerRatio - 0.5) * Math.max(this.trackWidth - 9, 0), y: 0 })
      }
      .width('100%')
      .height(20)
      .margin({ top: 2 })
      .onAreaChange((oldArea: Area, newArea: Area) => {
        const width: number = newArea.width as number;
        if (width > 0 && Math.abs(width - this.trackWidth) > 0.5) {
          this.trackWidth = width;
        }
      })

      Row() {
        Text(this.centsLabel)
          .id('cents_label')
          .fontSize(12)
          .fontColor(COLOR_ACCENT)
        Text(this.accuracyText)
          .id('accuracy_label')
          .fontSize(12)
          .fontColor(COLOR_TEXT_DIM)
          .margin({ left: 8 })
      }
      .width('100%')
      .justifyContent(FlexAlign.Center)
      .margin({ top: 2 })
      .height(16)
    }
    .width('100%')
    .padding({ left: 14, right: 14, top: 10, bottom: 10 })
    .backgroundColor(COLOR_PANEL)
    .borderRadius(14)
  }

  @Builder
  buildRoll() {
    Column() {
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
        // 手指上下拖动卷帘：向下拖看高音、向上拖看低音。
        .gesture(
          PanGesture({ fingers: 1, direction: PanDirection.Vertical, distance: 1 })
            .onActionStart(() => {
              this.dragBaseTop = this.viewTop;
              this.manualHold = true;
            })
            .onActionUpdate((event: GestureEvent) => {
              const rowHeight: number = this.chartHeight > 0 ? this.chartHeight / VIEW_ROWS : 1;
              this.viewTop = this.clampViewTop(this.dragBaseTop + event.offsetY / rowHeight);
              this.viewTarget = this.viewTop;
              this.manualHold = true;
              this.needsRedraw = true;
            })
        )
    }
    .width('100%')
    .layoutWeight(1)
    .margin({ top: 10 })
    .clip(true)
  }

  @Builder
  buildFooter() {
    Column() {
      Text(this.statusText)
        .id('status_label')
        .fontSize(12)
        .fontColor(COLOR_TEXT_DIM)
        .height(18)
        .textAlign(TextAlign.Center)
      Row() {
        Button('开始识别')
          .id('start_btn')
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .height(44)
          .layoutWeight(1)
          .enabled(!this.isRecording)
          .backgroundColor(this.isRecording ? '#26292E' : COLOR_ACCENT)
          .fontColor(this.isRecording ? '#6B7076' : '#FFFFFF')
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
          .backgroundColor(this.isRecording ? '#2E3339' : '#1A1D21')
          .fontColor(this.isRecording ? '#FFFFFF' : '#5C6167')
          .onClick(() => {
            this.onStopClick();
          })
      }
      .width('100%')
      .margin({ top: 4 })
    }
    .width('100%')
    .margin({ top: 8 })
  }
}
