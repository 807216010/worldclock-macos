# WorldClock

一款极轻量的原生 macOS 菜单栏世界时钟，附带零权限的活跃用机喝水/休息提醒。
A tiny native macOS menu bar world clock with a zero-permission active-time hydration reminder.

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

## 中文说明

### 亮点

- **约 496 KB 通用双架构原生应用**：同时支持 Apple Silicon 与 Intel，纯 Objective-C / AppKit / IOKit，零第三方依赖。
- **零隐私权限、零权限弹窗**：不申请辅助功能、屏幕录制、通知等隐私权限；所有活跃状态判断均使用无权限系统信号。
- **严格活跃用机计时**：
  - 亮屏时每 30 秒轻量采样一次活跃时间；
  - 合盖 / 息屏 / 锁屏立即停表，不产生唤醒；
  - 5 分钟无操作自动暂停计时，同时识别全屏视频持有的 `PreventUserIdleDisplaySleep` 防息屏断言，看视频不会被误判为离开；
  - 离开 15 分钟自动归零本次累计，避免回来看到过期提醒。
- **毛玻璃喝水提醒弹窗**：原生 `NSVisualEffectView` 浮层卡片，适配深浅色、跨空间与全屏应用，支持「稍后 5 分钟」。
- **37 KB 纯代码矢量图标**：`AppIcon.icns` 由代码直接绘制生成，无外部素材。

### 菜单功能与手动测试

- 菜单栏显示时钟，可固定常用城市、添加自定义城市、切换 12/24 小时制、显示日期与秒数。
- 健康提醒子菜单可开启/关闭提醒、设置提醒间隔、查看「本次已活跃 X 分钟 · 距下次提醒约 Y 分钟」，并可触发测试提醒。
- 支持登录时启动、单实例保护。

### 本地构建

依赖：macOS 13+、Xcode Command Line Tools（`clang`、`xcrun`），以及用于生成图标的 `python3` 与 Pillow。

```bash
bash build.sh
```

脚本会自动探测可用的 macOS SDK（也可用 `WC_SDK=/path/to/MacOSX.sdk` 指定），产物位于 `build/WorldClock.app`，并会执行签名校验与 `--self-test` 自检。

> macOS 上也可直接用 Xcode Command Line Tools 构建，无需完整 Xcode；`build.sh` 末尾给出了生成图标预览图的示例命令。

### 预编译包首次打开

预编译 zip 中的 `WorldClock.app` 使用本地 ad-hoc 自签，未经过 Apple 公证。若首次打开被系统拦截，可执行：

```bash
xattr -cr /Applications/WorldClock.app
```

然后再打开应用。

### 许可与支持

- 本项目以 **MIT License** 开源，详见 [LICENSE](LICENSE)。
- 是否使用完全自愿；如果这个工具帮到了你，可以通过 [爱发电](https://ifdian.net/a/xuanjing) 克制地支持作者。

## English

### Highlights

- **~496 KB universal app** (Apple Silicon + Intel): native Objective-C / AppKit / IOKit, zero third-party dependencies.
- **Zero privacy permissions / zero permission prompts**: no Accessibility, Screen Recording or Notification permission is needed; all activity signals are permission-free system APIs.
- **Strict active-usage timing**:
  - Light 30-second sampling while the display is on;
  - Stops immediately on lid close / screen sleep / screen lock with no wakeups;
  - Pauses after 5 minutes without input, while honoring the `PreventUserIdleDisplaySleep` assertion held by full-screen video playback;
  - Resets the session after 15 minutes away.
- **Frosted-glass reminder card**: native `NSVisualEffectView` floating card, works across Spaces and full-screen apps, light/dark appearance, with a 5-minute active-time snooze.
- **37 KB pure-code vector icon**: `AppIcon.icns` is rendered directly in code with no external assets.

### Menu & Manual Testing

- Menu bar clock with pinned cities, custom cities, 12/24-hour format, date and seconds.
- Health reminder submenu: enable/disable, choose interval, view current active session and time to next reminder, and trigger a test reminder.
- Launch at login and single-instance guard are included.

### Build Locally

Requirements: macOS 13+, Xcode Command Line Tools (`clang`, `xcrun`), and `python3` with Pillow for icon generation.

```bash
bash build.sh
```

The script auto-detects a usable macOS SDK (or accepts `WC_SDK=/path/to/MacOSX.sdk`), writes `build/WorldClock.app`, then verifies the signature and runs `--self-test`.

### Opening the Prebuilt App

The prebuilt `WorldClock.app` is ad-hoc signed locally and not notarized by Apple. If Gatekeeper blocks the first launch, run:

```bash
xattr -cr /Applications/WorldClock.app
```

and open it again.

### License & Support

- Licensed under the **MIT License**; see [LICENSE](LICENSE).
- Completely optional: if this tool is useful to you, you can support the author via [ifdian.net/a/xuanjing](https://ifdian.net/a/xuanjing).
