# TwinTone

> **Do not use recording in older builds.** A Mac restarted during video encoder testing. This version removes recording and rejects `--record`. Update your checkout and avoid older recording scripts.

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

Drag the windows closer together. Adjust both targets in 5% steps using the minus and plus buttons or keyboard shortcuts. Default 75%, range 50–100%. Keep the framing and target size fixed during a measurement. 重新开始 restores the starting settings and starts a fresh measurement with the same chart size.

1. Allow camera access. Hold the locked iPhone horizontally with both charts in view. Align the dot with the circle and hold still when it turns green. A stand helps. 全屏 blacks out both backgrounds without enlarging the charts. Double-click a chart in full-screen mode to bring both charts together at the shared screen edges. You can also drag either chart flush to any edge. Zoom keeps it against that edge and the controls move out of the way. Click 退出全屏 or press Esc once to return to the previous sizes and positions. TwinTone disables automatic brightness and adjusts only the MacBook panel, starting at 100% and stepping down for up to four backlight levels. Keep the dot inside the fixed circle. Each backlight level (including confirmation) and each color measurement gets up to five seconds. A stable 18-frame window finishes early. Otherwise TwinTone uses the best available paired sample and flags it for visual review. Leaving the circle briefly does not reset the timer. A final middle-gray check is diagnostic only. Monitor brightness stays fixed. If the reference is still dimmer at maximum, the app reports the limit.
2. Click any number and type a percentage for brightness or an integer from -100 to +100 for the relative white adjustments. Press Return to apply or Tab to advance. Adjust 内屏亮度 with ±1 or ±10, or hold Option and click ±1 for 0.1 percentage point steps. Its reset button restores the measured level. Adjust the white fields by eye using the cool/warm and green/magenta controls. Use ±10 for large steps and ±1 for fine changes. 重置 resets one row and 全部重置 resets brightness and both offsets. 返回重测亮度 repeats the brightness step without losing your offsets. Click 确认并继续 to proceed.
3. Frame both targets again. TwinTone applies a gray ramp anchored to your chosen white, photographs it again, then measures colors on the better baseline. It applies a trial matrix and adjusts its strength using new camera measurements. Two layouts of a separate chart are reserved for scoring.
4. Select 原颜色 (original), 仅纸白 (when manually adjusted), 灰阶 (gray ramp), or 自动校色 (color) at fixed brightness. The lowest measured loss is shown first. The check mark and save button indicate which choice will be saved. Space cycles between the pencil photograph, chart and white on both displays. Esc in windowed mode or 恢复原设置 restores the starting settings.

## Privacy and recovery

Session files in `.runs/` include display identifiers, paths and measured colors. Keep that directory private. No images or metrics are sent to a server by the app.

If interrupted, reconnect the same screens and run `./twintone restore` in the same checkout to recover the latest run’s initial profile and brightness settings. Keep the original profile and session files available. Avoid changing profiles, switching HDR or disconnecting screens during a run.

This experimental tool measures relative appearance. Phone processing and panel spectra can bias the readings. Use a suitable instrument for work that requires traceable color or luminance accuracy.

## Photo credit

[Colored Pencils](https://commons.wikimedia.org/wiki/File:Colored_Pencils.jpg) by [Alessandro Muiesan](https://www.flickr.com/photos/obliot/3254399904/) is included unchanged under [CC BY 2.0](https://creativecommons.org/licenses/by/2.0/). The MIT license covers the code.
