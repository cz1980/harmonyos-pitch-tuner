# 音准仪 · HarmonyOS 人声音准检测

<p align="center">
  <img src="docs/icon.png" width="112" alt="音准仪图标" />
</p>

<h3 align="center">一个用鸿蒙原生能力实现的实时人声音准检测应用</h3>

<p align="center">
  <img src="https://img.shields.io/badge/HarmonyOS-6.1.0%20(23)-00b4ff" alt="HarmonyOS" />
  <img src="https://img.shields.io/badge/ArkTS-ArkUI-3178c6" alt="ArkTS" />
  <img src="https://img.shields.io/badge/license-未指定-lightgrey" alt="license" />
</p>

<p align="center">
  <img src="docs/screenshot-dial.png" width="320" alt="界面截图" />
  <br />
  <sub>HarmonyOS 6.1 真机实拍：外圈刻度为十二平均律音名，底部弧带是八度（0–6），金色指针指向当前音高偏差点</sub>
</p>

唱一个音，界面会告诉你它是什么音、偏高还是偏低——用十二平均律调音盘的形式呈现，而不是常见的音高曲线卷帘。

---

## 功能

- **实时音高识别**：麦克风 16 kHz 单声道采集，逐帧估计基频并换算为音名 + 八度 + 音分。
- **十二平均律调音盘**：C 在正上方，每个半音占 30°，顺时针排列；金色指针落在两个音名之间时，偏移量即为音分偏差。
- **八度弧**：表盘底部 7 格（0–6），当前八度用金色高亮。
- **音准评语**：准 / 稍高 / 稍低 / 高了一点 / 低了一点，随偏差实时变化。
- **输入电平条**：14 格，由帧 RMS 折算，用来确认麦克风确实在拾音。
- **前后台安全**：退到后台立即停止采集并释放麦克风。

> 本项目为纯检测工具，**不录音、不落盘、不上传**，也没有内购或升级入口。

## 技术实现

| 环节 | 做法 |
| --- | --- |
| 采集 | `@kit.AudioKit` 的 `AudioCapturer`，16 kHz / 单声道 / S16LE，`readData` 回调送入环形队列 |
| 基频估计 | 归一化自相关，lag 16–200（对应 80–1000 Hz），RMS 能量门限 + 相关度门限，峰值做抛物线插值细化 |
| 稳定性 | 5 点中值滤波稳定音名判定，指数平滑（α=0.42）稳定指针走向 |
| 绘制 | 单个 `Canvas` 完成表盘、刻度、音名、指针、八度弧；`@State` 驱动，20 Hz 重绘 |
| 状态机 | 空闲 → 申请授权 → 识别中 → 停止中，全链路幂等，避免重复开麦 |

### 两个实现细节，踩过坑

1. **Canvas 的坐标单位是 vp，但 `ctx.font` 的字号单位是 px**。两者混用会让字小到看不清，字号必须乘一次 `vp2px(1)`，坐标则不能乘。
2. **音高坐标用 MIDI 浮点数**贯通全流程（A4 = 69），指针角度直接由 `midi % 12 * 30°` 得出，音分偏移天然体现在指针的落点上，不需要再做一层映射。

## 环境要求

| 项 | 版本 |
| --- | --- |
| DevEco Studio | 6.1.1 及以上 |
| HarmonyOS SDK | 6.1.0 (API 23) |
| 运行设备 | HarmonyOS 6.x 真机或模拟器 |

## 构建与运行

用 DevEco Studio 打开工程直接 Run 即可。命令行构建：

```bash
export DEVECO_SDK_HOME="/path/to/DevEco Studio/sdk"
export JAVA_HOME="/path/to/DevEco Studio/jbr"
export PATH="$JAVA_HOME/bin:$PATH"

./hvigorw assembleHap --mode module -p product=default
```

产物：`entry/build/default/outputs/default/entry-default-unsigned.hap`

### 关于签名

仓库里**不包含任何签名配置**（`build-profile.json5` 已剔除 `signingConfigs`），这是为了不把本机的调试证书路径和口令推到公开仓库。

首次运行请用 DevEco Studio 的 `File → Project Structure → Signing Configs` 勾选 **Automatically generate signature**，IDE 会自动生成本地调试签名。

## 权限与隐私

只申请一个权限：

```
ohos.permission.MICROPHONE
```

音频数据仅在内存中参与计算，不做持久化、不发起任何网络请求。授权被拒绝时界面停留在提示态，不会反复弹窗。

## 目录结构

```
entry/src/main/ets/
├── entryability/
│   └── EntryAbility.ets        # 入口，系统栏配色、前后台状态
├── model/
│   └── PitchTypes.ets          # 音名换算、音准评语、全局常量
├── pages/
│   └── Index.ets               # 调音盘界面与 Canvas 绘制
└── service/
    ├── MicCapturer.ets         # 麦克风采集封装（幂等 start/stop）
    ├── PermissionHelper.ets    # 运行时权限申请
    └── PitchAnalyzer.ets       # 自相关基频估计
```

## 可调参数

| 参数 | 位置 | 说明 |
| --- | --- | --- |
| `SAMPLE_RATE` / `FRAME_SIZE` / `HOP_SIZE` | `PitchTypes.ets` | 16000 Hz / 1024 / 512，约 32 ms 一帧 |
| `TOP_MIDI` / `BOTTOM_MIDI` | `PitchTypes.ets` | 音域上下限，默认 C6 (84) 与 E2 (40) |
| `CENTS_TOLERANCE` | `PitchTypes.ets` | 判定「准」的容差，默认 ±25 音分 |
| `MIN_FREQ_HZ` / `MAX_FREQ_HZ` | `PitchAnalyzer.ets` | 基频搜索范围，默认 80–1300 Hz |
| `minRms` / `minCorrelation` | `PitchAnalyzer.ets` | 灵敏度与抗噪权衡，环境嘈杂时可上调相关度门限 |
| `BAND_CELLS` / `BAND_CELL_DEG` | `Index.ets` | 八度弧的格数与单格角度 |
| `radius` 系数 | `Index.ets` | 表盘尺寸占可用区域的比例 |

## 已知限制

- **单音检测**：自相关法适用于单一音高，和弦、强混响或高噪声环境下可信度会下降。
- **音域限制**：覆盖 E2–C6，超出范围不显示读数（可改 `TOP_MIDI` / `BOTTOM_MIDI` 与 `MAX_FREQ_HZ` 一起扩展）。
- **无历史记录**：按需求移除了录制、导出等附属功能，不保存任何演唱数据。

## 许可证

本仓库尚未指定开源许可证。在未声明许可证的情况下，默认保留所有权利，他人无法合法复用。

如果需要开源，推荐补一个 [MIT](https://choosealicense.com/licenses/mit/) 或 [Apache-2.0](https://choosealicense.com/licenses/apache-2.0/) 的 `LICENSE` 文件。
