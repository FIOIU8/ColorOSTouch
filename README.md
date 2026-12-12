# ColorOS Touch

> **语言 / Language**: 简体中文 | [English](README.en.md)

[![Release](https://img.shields.io/github/v/release/FIOIU8/ColorOSTouch?label=release)](https://github.com/FIOIU8/ColorOSTouch/releases)
[![License: MIT](https://img.shields.io/badge/license-MIT-green)](LICENSE)

按前台应用自动切换 ColorOS 触控采样率档位的 KernelSU / Magisk 模块。模块默认关闭，安装后可在支持 WebUI 的模块管理器中启用。

<table style="width:auto">
  <tr><th>概览</th><th>规则</th></tr>
  <tr>
    <td><img src="assets/screenshots/overview.png" width="220" alt="概览页"></td>
    <td><img src="assets/screenshots/rules.png" width="220" alt="规则页"></td>
  </tr>
</table>

> **正式版**
>
> 模块会调用厂商触控 HAL 指令并修改系统运行状态。使用前请自行评估风险、备份重要数据，并保留一个已验证的旧版本安装包。因使用本模块造成的任何问题由使用者自行承担。
>
> 本项目与 OPPO / ColorOS 官方无关。

## 安装包与监听后端

[Releases](https://github.com/FIOIU8/ColorOSTouch/releases) 只提供一个安装包 `ColorOSTouch-vX.Y.Z.zip`，其中同时包含两套事件监听：

| 监听后端 | 适用 | 说明 |
| --- | --- | --- |
| Shell | 全部设备 | 通过 `logcat` 读取事件，不运行 native 代码。 |
| Rust | `arm64-v8a` | 由 native 监听器读取和合并事件，CPU 更低；不可用时自动降级 Shell。 |

在 WebUI 的「高级设置 → 监听后端」选择 **Rust 优先** 或 **Shell 优先**。选择保存在配置里，切换不需要重装或重启服务；升级时保留原选择，新安装默认 Shell 优先。

Rust 优先时，若文件或 ABI 检查失败、冷启动连续失败 3 次，或曾就绪的监听器连续失败至少 3 次且距首个故障已有 60 秒，会临时降级为 Shell 监听：诊断页显示横幅，点「重新检测」可重试 Rust，30 分钟后也会自动再试。降级不跨重启保留。

## 功能

- 按前台应用选择触控采样率档位，全局档位可单独设置。
- 默认关闭；开关、规则、映射、应用名称和特殊应用名单在升级时保留。
- WebUI 提供概览、规则编辑、诊断、应用名称映射和高级设置。
- 息屏时回到全局档位并暂停前台查询；锁屏或无法确认前台时回到全局档位，亮屏期间按低频继续校准。worker 定期检查 supervisor、监听器与 logcat；supervisor 通过不写盘的 FIFO 心跳监控 worker，检测到停止或长时间无响应时尝试重建。
- 模块不申请网络权限，也不访问互联网。

## 前置条件

- ColorOS 13+ / Android 13+。
- 已 root，并安装 KernelSU 或 Magisk；建议使用支持 WebUI 的管理器。WebUI 依赖管理器注入的 JavaScript 接口（KernelSU 为 `window.ksu`）；仅安装 Magisk 不会自带该接口。
- Rust 监听仅支持 `arm64-v8a`；其他设备自动使用 Shell 监听，无需更换安装包。
- 需要系统或管理器 BusyBox 提供 `flock`。缺少该工具时模块拒绝启动，避免多个进程并发写触控 HAL。

## 安装

1. 从 [Releases](https://github.com/FIOIU8/ColorOSTouch/releases) 下载对应安装包。
2. 在 KernelSU / Magisk 管理器中安装 ZIP 并重启。
3. 打开模块 WebUI，在概览页启用模块。
4. 在「规则」页添加应用与目标档位。

### 升级

直接在管理器中覆盖安装新 ZIP，开关、规则、映射、应用名称和监听后端选择都会保留：安装器优先迁移当前 ColorOSTouch 目录的配置，再回退到更早的 ColorOSDynamic 安装。旧观察器模式会自动迁移为名单轮询。从旧的双包版本升级时无需先卸载，安装包会接管为一个合并包。

从 1.0.1 升级到 2.0.0 时，安装器会迁移配置，并把旧的 `ColorOSDynamic` 模块标记为停用和移除；重启后只保留 `ColorOSTouch` 模块，请勿再操作旧模块。旧的运行时目录 `/data/adb/ColorOSDynamic` 不再使用，确认升级正常后可手动删除。

### 卸载

在模块管理器中卸载并重启。卸载脚本会先停用服务，然后由管理器移除模块文件。

## 使用说明

- WebUI 的「最近成功下发」表示厂商指令返回成功；模块无法读取硬件当前实际频率。
- WebUI 诊断页显示当前安装包的后端类型、服务状态、前台应用、监听方式和最近日志。
- 部分游戏的游戏助手边缘滑动可能受触控档位影响，遇到问题请先在 WebUI 中停用对应规则并反馈。

## 监听与息屏

两种监听后端使用相同的规则和硬件命令。事件明确时直接更新前台，焦点不明时查询系统。明确的应用切换会在至少 500 毫秒后追加一次权威确认；连续的焦点/冲突事件合并为有限次查询，避免应用启动阶段反复调用 `dumpsys`。亮屏期间每 60 秒校准一次，名单应用可配置更短间隔。确认息屏后回到全局档并暂停前台查询。息屏期间保持约 60 秒一次的电源校验，防止漏掉唤醒事件后一直暂停。锁屏或无法确认锁屏状态时，只使用全局档，不采纳应用专属档。

服务只在状态变化时写状态文件；进程健康心跳只写 FIFO，不写盘。Shell 负责配置、状态、规则和 HAL 调用。Shell 监听通过 `logcat` 读取事件；Rust 监听由 native 读取、识别和合并事件，监听器不可用时按上文降级为 Shell 事件源并在诊断页标注。WebUI 的定时刷新只在可见的概览页工作，日志按需读取。

## 自愈与降级

- supervisor 被终止后，worker 会在一个检查周期内接手：拉起新的 supervisor、交接后退出；新 supervisor 启动时接管并驱逐旧 worker，保证任意时刻只有一个进程写 HAL。
- supervisor 以 `oom_score_adj=-1000` 运行并脱离调用方进程组；worker 与监听器保持可回收，失控时被杀并由 supervisor 重建。
- `enable` / `restart` 等待监听就绪和目标档成功下发；`disable` 等待工作进程退出并确认全局档恢复，失败会明确报告。这里的恢复确认仍以 HAL 指令返回值为准，不是硬件频率回读。
- 配置保存后，若运行中的服务未确认应用，WebUI 会保留已保存的配置并提示重试或重启。
- 诊断页的「重试启动」会在不改变当前档位的前提下重启 worker；`service.sh diag` 输出各层 PID、OOM 调整值、文件描述符数与重启相关状态，供 `adb` 排查。

## 开发与打包

```sh
node --test tools/test_rate_layout.js
bash tools/test_service_logic.sh
cargo fmt --manifest-path native/Cargo.toml -- --check
cargo clippy --locked --all-targets --manifest-path native/Cargo.toml -- -D warnings
cargo test --locked --manifest-path native/Cargo.toml
bash tools/package_module.sh --worktree
```

打包脚本默认使用 Python 3；Windows 上会自动回退到 `python`，也可以用 `COLOROS_PYTHON` 指定解释器。默认以 `HEAD` 的模块内容打包，`--worktree` 读取本地改动。只传 `--worktree` 时生成不含 native 监听器的开发包；同时提供 Rust 二进制时生成发布用的合并包：

```sh
rustup target add aarch64-linux-android
ANDROID_NDK_HOME=/path/to/ndk bash tools/build_native.sh
bash tools/package_module.sh --worktree --rust native/target/aarch64-linux-android/release/touch-listener
```

仅用于 x86_64 模拟器隔离验证的测试二进制（不会进入发布 ZIP）：

```sh
rustup target add x86_64-linux-android
ANDROID_NDK_HOME=/path/to/ndk bash tools/build_native.sh --target x86_64
```

WebUI 交互测试需要本机安装 Playwright：

```sh
npm i playwright
node tools/test_webui.js
```

在 Android 模拟器中运行 `tools/verify_on_device.sh` 时，把脚本、`tools/event_fixtures.tsv` 和仓库 `module/` 目录的内容分别推到新建的 `/data/local/tmp/coloros-verify.*` 目录与该目录下的 `module/`。脚本根据 `module/bin/touch-listener` 是否存在写入 `module/edition.conf` 与默认后端，测试两种监听；发布 ZIP 仍只接受 arm64 Android ELF。`tools/measure_listener.sh` 用同一套隔离环境输出 Shell/Rust 的相对 CPU、唤醒和调用次数，模拟器数据只用于判断方向。

```sh
# 设备端隔离度量（Rust 测试二进制需先放入 module/bin/）
adb shell "cd /data/local/tmp/coloros-measure.XXXX && /system/bin/sh measure_listener.sh 3"
```

## 发布流程

1. 更新 `module/module.prop` 中的 `version` 与 `versionCode`。
2. 在 Actions 手动运行 **Draft module release**。
3. 检查工作流生成的 `ColorOSTouch-vX.Y.Z.zip`（合并包）
4. 发布草稿。

工作流会先运行脚本语法检查、Node 测试和 cargo fmt/clippy/test，再构建 arm64 Rust 监听器并创建草稿 Release。

## 真机功耗与兼容性验收

在同一台 ColorOS 手机上对比模块关闭、Shell 监听和 Rust 监听。先让各组使用同一触控档位以衡量监听成本，再启用正常规则，验证真实使用时的触控和整机耗电。分别记录亮屏静置、定时切换应用和息屏静置三组场景。测试时拔掉充电线，保持亮度、刷新率、网络和交互脚本一致，交错重复各组。

用 Perfetto 记录模块进程及其子进程的 CPU 时间、调度唤醒和进程启动。核对 `dumpsys` 次数、HAL 调用和前台切换时延。电量使用设备可读的电量计或功耗轨。另测分屏、悬浮窗、锁屏/AOD、监听中断和长时间息屏。只有同等正确性和切换时延下 Rust 的进程 CPU 时间或唤醒次数相对 Shell 改善至少 20%，且超出重复测试波动，才考虑把 Rust 监听作为默认选择。

## 反馈

请通过 [GitHub Issues](https://github.com/FIOIU8/ColorOSTouch/issues) 反馈问题，并附上设备型号、ColorOS 版本、监听后端（Shell / Rust）、复现步骤和诊断页日志。

## 作者与许可证

作者 / 维护者：**FIOIU8**

本项目使用 [MIT License](LICENSE) 发布。
