# HiFi 测试与探针清理（2026-12-18）

Web Audio DSP 补齐后，对仓库里剩余的 HiFi 测试文件和离线探针做了一次盘点。
按当前验收范围（Windows / Linux / Android / Web）已经实现的平台清理，
尚未实现的 Apple（CoreAudio / iOS）平台保留。

## 已删除

- Flutter：`test/hifi_dsp_replay_test.dart`、`test/hifi_android_devices_test.dart`，
  以及 4 个 native 音频路径的测试文件（loader / paths / queue lifecycle / worker protocol）。
- 工具：`tool/native_hifi_check.dart`。
- 36 个 native probe 源文件及对应 CMake 目标：lazer-audio 的 ALSA、ASIO、DSP、
  engine、UAC2、resource policy、WASAPI 等离线 probe，以及
  lazer-audio-bridge 的 abi layout / seek policy probe。
- `native/lazer-audio/CMakeLists.txt` 与 `native/lazer-audio-bridge/CMakeLists.txt` 中
  指向上述文件的目标、目标定义和 ctest 条目。

## 保留

- `test/hifi_ios_settings_test.dart`：iOS 设置界面测试。
- CoreAudio policy / queue 两个 probe 及 `LAZER_AUDIO_BUILD_PROBE` 块中其余 CoreAudio 目标。
- iOS / macOS 文档与历史验收记录中的说明。
