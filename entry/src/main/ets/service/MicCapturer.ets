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

import { audio } from '@kit.AudioKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x0100;
const TAG: string = 'MicCapturer';

/**
 * 麦克风采集封装：16kHz / 单声道 / S16LE，只输出内存中的 PCM 数据，不落盘。
 * start 与 stop 都做幂等保护，保证任何时刻最多一路采集。
 */
export class MicCapturer {
  private capturer: audio.AudioCapturer | undefined = undefined;
  private onData: ((pcm: Int16Array) => void) | undefined = undefined;
  private recording: boolean = false;

  public isRecording(): boolean {
    return this.recording;
  }

  public async start(onData: (pcm: Int16Array) => void): Promise<boolean> {
    if (this.recording) {
      return true;
    }
    this.onData = onData;

    const streamInfo: audio.AudioStreamInfo = {
      samplingRate: audio.AudioSamplingRate.SAMPLE_RATE_16000,
      channels: audio.AudioChannel.CHANNEL_1,
      sampleFormat: audio.AudioSampleFormat.SAMPLE_FORMAT_S16LE,
      encodingType: audio.AudioEncodingType.ENCODING_TYPE_RAW
    };
    const capturerInfo: audio.AudioCapturerInfo = {
      source: audio.SourceType.SOURCE_TYPE_MIC,
      capturerFlags: 0
    };
    const options: audio.AudioCapturerOptions = {
      streamInfo: streamInfo,
      capturerInfo: capturerInfo
    };

    try {
      const capturer: audio.AudioCapturer = await audio.createAudioCapturer(options);
      this.capturer = capturer;
      capturer.on('readData', (buffer: ArrayBuffer) => {
        const handler = this.onData;
        if (handler !== undefined) {
          handler(new Int16Array(buffer));
        }
      });
      await capturer.start();
      this.recording = true;
      hilog.info(DOMAIN, TAG, '%{public}s', 'capturer started');
      return true;
    } catch (e) {
      const err = e as BusinessError;
      hilog.error(DOMAIN, TAG, 'capturer start failed, code=%{public}d, msg=%{public}s', err.code, err.message);
      await this.releaseInternal();
      return false;
    }
  }

  public async stop(): Promise<void> {
    await this.releaseInternal();
  }

  private async releaseInternal(): Promise<void> {
    const capturer = this.capturer;
    this.capturer = undefined;
    this.recording = false;
    this.onData = undefined;
    if (capturer === undefined) {
      return;
    }
    try {
      await capturer.stop();
    } catch (e) {
      const err = e as BusinessError;
      hilog.warn(DOMAIN, TAG, 'capturer stop failed, code=%{public}d, msg=%{public}s', err.code, err.message);
    }
    try {
      await capturer.release();
    } catch (e) {
      const err = e as BusinessError;
      hilog.warn(DOMAIN, TAG, 'capturer release failed, code=%{public}d, msg=%{public}s', err.code, err.message);
    }
    hilog.info(DOMAIN, TAG, '%{public}s', 'capturer released');
  }
}