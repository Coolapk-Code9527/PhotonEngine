# Photon Engine (光子引擎)

> **基于 POSIX Shell 的下一代全场景能效调度系统** > *Next-gen energy efficiency scheduling system based on POSIX Shell.*

---

## ⚡ 简介 (Introduction)

**光子引擎 (Photon Engine)** 并不是一个简单的“杀后台”脚本。它是一个具备**环境感知**能力的智能调度器。

抛弃了传统的轮询机制，光子引擎采用 **事件总线 (Event Bus)** 架构，通过双缓冲 Logcat 监听系统核心事件（锁屏、应用切换、充电、游戏），以 **毫秒级** 的速度响应并调整系统策略。

它由纯 Shell 编写，遵循 POSIX 标准，**零后台服务、零依赖、极低开销**。

### 核心特性 (Key Features)

* **🧊 动态墓碑 (Dynamic Freezer)**
    * **视界感知**：精准识别前台、小窗、分屏、画中画应用，绝不误杀可见目标。
    * **音频/下载豁免**：智能检测媒体播放与前台服务，听歌、下载不中断。
    * **OOM 锚定**：对微信等关键应用实行 "OOM Pinning" 技术，内存不足时优先保活，彻底告别消息延迟。

* **🎮 游戏/充电联动 (Game & Power)**
    * **旁路供电**：检测到 [游戏中] + [充电中] 时，自动激活硬件级旁路供电（需硬件支持），大幅降低发热。
    * **算力聚焦**：进入游戏自动暂停心跳同步与 Doze，锁定线程优先级，从内核层榨取性能。

* **💤 深度休眠 (Force Doze)**
    * 锁屏秒进 Doze 深度休眠，切断无关唤醒，待机如关机。

* **🧠 原生性能 (Native Performance)**
    * **0 外部调用**：核心循环完全使用 Shell 内建指令，无 `fork/exec` 开销。
    * **全兼容监听**：独创 `Events` + `System` 双缓冲日志解析，兼容 MIUI、HyperOS、ColorOS、AOSP 等 Android 10-15 全机型。

---

## 📱 环境要求 (Requirements)

* **Android OS**: Android 10 (API 29) 及以上
* **Root**: Magisk / KernelSU / APatch
* **Tools**: 系统自带 Toybox 即可 (推荐安装 Busybox 以获得最佳兼容性)
* **安装方式**: 推荐使用对应管理器安装；若使用 ZIP 刷入流程，本仓库的 update-binary 依赖 Magisk 的 util_functions，等同于仅 Magisk 可用

---

## ⚙️ 配置说明 (Configuration)

安装后，配置文件位于：
`$MODDIR/service.sh`

其中 `$MODDIR` 表示模块目录（由 Magisk / KernelSU / APatch 管理器决定，避免在脚本与文档中硬编码固定路径）。

请使用文本编辑器（如 MT管理器）修改 `service.sh` 开头的配置区域：

| 变量名 | 默认值 | 说明 |
| :--- | :--- | :--- |
| **ENABLE_GAME_MODE** | `"true"` | 开启游戏模式检测与优化 |
| **ENABLE_KEEP_ALIVE** | `"true"` | 开启关键进程保活 (OOM锚定) |
| **ENABLE_OVERLAY_PROTECT** | `"true"` | 悬浮窗显示中不冻结（自动回退兼容差异） |
| **ENABLE_PIP_PROTECT** | `"true"` | 画中画显示中不冻结（自动回退兼容差异） |
| **LIST_MODE** | `"BLACKLIST"` | 名单模式：`BLACKLIST` (黑名单) 或 `WHITELIST` (白名单) |
| **GAME_PKGS** | `...` | **游戏名单**：在此添加你的游戏包名，以空格分隔 |
| **PARTIAL_CONFIG** | `...` | **柔性保活配置**：格式为 `包名:关键词`，匹配到的进程将不会被冻结且防杀 |

> **💡 小贴士**：修改配置后，建议在终端执行 `action.sh` 选择重启服务，或直接重启手机。

---
