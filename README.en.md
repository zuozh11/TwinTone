# TwinTone

Match an external SDR monitor to your MacBook with an iPhone. TwinTone compares both screens in the same video frame, lets you set a visual white match, and tests a candidate ICC profile on colors held out of training.

[中文](README.md) · [Contributing](CONTRIBUTING.md) · [MIT](LICENSE)

## Requirements

Use an extended desktop with the built-in panel and one external SDR monitor, an iPhone with [Continuity Camera](https://support.apple.com/en-us/102546), Xcode Command Line Tools and [uv](https://docs.astral.sh/uv/). The target needs a local RGB matrix/TRC display ICC. The app uses private macOS DisplayServices APIs for the built-in panel and ColorSync for the external display. It has no BetterDisplay dependency. The UI is in Simplified Chinese.

## Run

```sh
git clone https://github.com/zuozh11/TwinTone.git
cd TwinTone
./twintone check
./twintone run
```

The first build uses uv to provision Python 3.13, NumPy and headless OpenCV. The launcher signs the native app locally. Use `./twintone demo` to preview the interface on two screens without using the camera.

Drag the windows closer together. Adjust both targets in 5% steps using the minus and plus buttons or keyboard shortcuts. Default 75%, range 50–100%. Keep the framing and target size fixed during a measurement. 重新开始 restores the starting settings and starts a fresh measurement with the same chart size and recording preference.

1. Allow camera access. Hold the locked iPhone horizontally with both charts in view. A stand helps. TwinTone disables automatic brightness and adjusts only the MacBook panel, starting at 100% and stepping down for up to four pairs of white and gray measurements. Monitor brightness stays fixed. If the reference is still dimmer at maximum, the app reports the limit.
2. Fine-tune the MacBook backlight with 内屏亮度. Its reset button restores the measured level. Adjust the white fields by eye using the cool/warm and green/magenta controls. Use ±10 for large steps and ±1 for fine changes. 重置 resets one row and 全部重置 resets brightness and both offsets. 返回重测亮度 repeats the brightness step without losing your offsets. Click 确认并继续 to proceed.
3. Frame both targets again. TwinTone samples individual colors, fits a profile and checks it against an independent chart in two layouts. If the candidate fails, the visual white setting wins.
4. Use 开始前, 仅纸白 and 校正后 to preview the original ICC, paper white and final choice at synchronized brightness. If the candidate fails, the candidate preview is temporary and the app keeps the paper white profile when you save. Space toggles white and the test print. Click 保留最终配置 to keep the validated result and fixed brightness. Esc or 恢复原设置 restores the starting settings.

## Privacy and recovery

By default the camera stream stays in memory. The optional `./twintone run --record` writes the full camera feed and app window as two silent local movies, from stable framing through paper white adjustment and the initial result screen. Keep private material out of frame. Session files in `.runs/` include display identifiers, paths and measured colors. Keep that directory private. No images or metrics are sent to a server by the app.

If interrupted, reconnect the same screens and run `./twintone restore` in the same checkout to recover the latest run’s initial profile and brightness settings. Keep the original profile and session files available. Avoid changing profiles, switching HDR or disconnecting screens during a run.

This experimental tool measures relative appearance. Phone processing and panel spectra can bias the readings. Use a suitable instrument for work that requires traceable color or luminance accuracy.
