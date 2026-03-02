#!/system/bin/sh
# ============================================================================
# Photon Engine 核心引擎
# ============================================================================
# 基于 POSIX Shell 的 Android 全场景能效调度器

# ============================================================================
# 模块路径初始化
# ============================================================================
case "${0:-}" in
    /*) SCRIPT_PATH="$0" ;;
    *) SCRIPT_PATH="${PWD:-}/$0" ;;
esac
MODDIR="${SCRIPT_PATH%/*}"

# 检测运行模式
case "${1:-}" in
    --lib) _MODE="lib" ;;
    *) _MODE="runtime" ;;
esac

# MODDIR 检查（根据模式选择策略）
if [ "$_MODE" = "lib" ]; then
    # --lib 模式：基础检查（MODDIR 非空且目录存在）
    if [ -z "$MODDIR" ] || [ ! -d "$MODDIR" ]; then
        echo "E: Photon Engine 启动失败：MODDIR 不可信（MODE=$_MODE, SCRIPT_PATH=$SCRIPT_PATH）" >&2
        exit 1
    fi
    # module.prop 缺失仅警告（可能在安装阶段）
    if [ ! -r "$MODDIR/module.prop" ]; then
        echo "W: MODDIR 环境不完整（module.prop 不可读），可能在安装阶段（MODE=$_MODE）" >&2
    fi
else
    # 运行模式：严格检查（MODDIR + module.prop）
    if [ -z "$MODDIR" ] || [ ! -d "$MODDIR" ] || [ ! -r "$MODDIR/module.prop" ]; then
        echo "E: Photon Engine 启动失败：MODDIR 不可信（MODE=$_MODE, SCRIPT_PATH=$SCRIPT_PATH）" >&2
        exit 1
    fi
fi

# ============================================================================
# 路径配置
# ============================================================================
# 路径配置
# ============================================================================
# 运行态基础目录优先级: /dev/shm > /data/local/tmp > MODDIR
if [ -d "/dev/shm" ] && [ -w "/dev/shm" ]; then
    RUNTIME_BASE="/dev/shm/photon_engine"
elif [ -d "/data/local/tmp" ] && [ -w "/data/local/tmp" ]; then
    RUNTIME_BASE="/data/local/tmp/photon_engine"
else
    RUNTIME_BASE="$MODDIR/runtime"
fi

# 运行态子目录（统一管理）
# 依赖脚本: action.sh, uninstall.sh
STATE_DIR="$RUNTIME_BASE/state"           # 状态文件目录
CACHE_DIR="$RUNTIME_BASE/cache"           # 缓存目录
UID_CACHE_DIR="$CACHE_DIR/uids"           # UID 解析缓存
WORKER_DIR="$STATE_DIR/workers"           # Worker 进程锁目录
WORKER_SPAWN_LAST_DIR="$STATE_DIR/worker.spawn.last"  # Worker 分发防抖时间戳
FG_CACHE_FILE="$STATE_DIR/fg_cache"       # 前台应用缓存
FG_CACHE_UPTIME_FILE="$STATE_DIR/fg_cache.uptime"  # 前台缓存更新时间
ENV_CACHE_UPTIME_FILE="$STATE_DIR/env.detect.uptime"  # 环境检测更新时间
ENV_CACHE_LAUNCHER_FILE="$STATE_DIR/env.launcher"  # 启动器包名缓存
ENV_CACHE_IME_FILE="$STATE_DIR/env.ime"   # 输入法包名缓存
ENV_CACHE_DIALER_FILE="$STATE_DIR/env.dialer"  # 拨号器包名缓存
DEFER_DIR="$STATE_DIR/defer"              # 延迟操作队列

# 锁目录基础路径（统一到运行态目录）
LOCK_BASE_DIR="$STATE_DIR"

# 运行态目录预创建（非 --lib 模式，为后续启动准备 /dev/shm）
case "${1:-}" in
    --lib) : ;;
    *)
        [ ! -d "/dev/shm" ] && mkdir -p "/dev/shm" >/dev/null 2>&1
        ;;
esac

# 模块版本号（从 module.prop 读取）
PHOTON_VERSION=""
if [ -r "$MODDIR/module.prop" ]; then
    while IFS= read -r _mp_line; do
        case "$_mp_line" in
            version=*) PHOTON_VERSION="${_mp_line#version=}"; break ;;
        esac
    done < "$MODDIR/module.prop"
fi

# 脚本路径（用于进程识别）
# 依赖脚本: action.sh, customize.sh, uninstall.sh
# --lib 模式: 必须初始化
SERVICE_PATH="$SCRIPT_PATH"
SERVICE_REL="photon_engine/service.sh"

# ============================================================================
# 用户配置区（可根据需求调整）
# ============================================================================
# 约定：
# - 功能开关：true 启用 / false 禁用
# - 参数调整：注意单位和范围限制
# - 仅改值不改结构即可生效

# --- 日志配置 ---
# 依赖脚本: action.sh
# --lib 模式: 必须初始化
LOG_MODE="DEBUG"                          # 日志级别：NONE/DEBUG/INFO
LOG_FILE="$RUNTIME_BASE/photon_engine.log" # 日志文件路径（统一到运行态目录）
CLEAR_LOGCAT_ON_DEBUG="false"             # DEBUG 模式是否清空 logcat

# --- 监控与进程管理配置 ---
MONITOR_LEVEL="3"                         # Logcat 监控级别（1/2/3，级别越高监控越全面）
MAX_WORKER_PROCESSES=50                   # Worker 进程数量上限
WORKER_CLEANUP_INTERVAL=300               # Worker 清理间隔（秒）
FG_CACHE_TTL=2                            # 前台应用缓存 TTL（秒）
ENV_DETECT_TIMEOUT=30                     # 环境检测超时时间（秒）
ENV_DETECT_TTL=300                        # 环境检测缓存 TTL（秒）  # OPT-C01

# --- 保护机制缓存 TTL 配置 ---
APPOPS_CACHE_TTL=2                        # AppOps 缓存 TTL（秒）
OVERLAY_CACHE_TTL=2                       # Overlay 缓存 TTL（秒）
PIP_CACHE_TTL=2                           # PiP 缓存 TTL（秒）

# --- 功能开关 ---
ENABLE_FREEZER="true"                     # 冻结引擎（动态应用冻结）
ENABLE_DOZE="true"                        # 深度休眠（锁屏即进入 Doze）
ENABLE_MEMORY_GUARD="true"                # 内存守护（阈值监控与回收）
ENABLE_HEARTBEAT="true"                   # 心跳守护（兜底解冻与白名单维护）
ENABLE_BOOT_SCAN="true"                  # 启动扫描（开机预热 + Worker 分发）
ENABLE_GAME_MODE="true"                   # 游戏模式（性能优化与旁路充电）
ENABLE_KEEP_ALIVE="true"                  # 分层保活（OOM 评分调整）

# --- 保护机制开关 ---
ENABLE_AUDIO_PROTECT="true"               # 媒体播放保护（播放中不冻结）
ENABLE_APPOPS_PROTECT="true"              # AppOps 敏感权限保护
ENABLE_OVERLAY_PROTECT="true"             # 悬浮窗保护
ENABLE_PIP_PROTECT="true"                 # 画中画保护
ENABLE_PROC_STATE_CHECK="true"            # 进程状态校验（ProcState/AMS 级别）
ENABLE_WAKELOCK_BLOCK="true"              # WakeLock 屏蔽（通过 AppOps 控制）

# --- 冻结引擎参数 ---
FREEZE_METHOD="AUTO"                      # 冻结方式：AUTO（自动检测）/SIGNAL（强制信号）
FREEZE_SIGNAL="-19"                       # 冻结信号（SIGSTOP）
PID_CACHE_TTL_S=3                         # PID 缓存 TTL（秒）# OPT-F03
UNFREEZE_DEBOUNCE_S=3                     # 解冻防抖时间（秒）
FREEZE_RECHECK_SWITCH_GAP_S=3             # 冻结重检切换间隔（秒）
UNFREEZE_SELFHEAL_CHECK_INTERVAL_S=2      # 解冻自愈检查间隔（秒）
UNFREEZE_FORCE_MIN_INTERVAL_S=5           # 强制解冻最小间隔（秒）
ENABLE_FREEZE_TRIM="false"                  # 冻结时执行内存裁剪（建议关闭以避免 CPU 飙升）# OPT-P02
FREEZE_DELAY=30                           # Worker 冻结延迟（秒，范围：0-600）
WORKER_SPAWN_DEBOUNCE_S=1                 # Worker 分发防抖时间（秒）# P0-FIX

# --- Cgroup 故障控制 ---
CG_RUNTIME_FAIL_WINDOW_S=60               # 故障窗口时间（秒）
CG_RUNTIME_FAIL_THRESHOLD=3               # 故障阈值（次数）
CG_RUNTIME_DISABLE_S=120                  # 故障后禁用时长（秒）
CG_RUNTIME_REDETECT_DELAY_S=30            # 重新检测延迟（秒）

# --- Doze 配置 ---
DOZE_DELAY=5                              # Doze 进入延迟（秒）
DOZE_TYPE="deep"                          # Doze 类型：deep（深度）/light（轻度）
DOZE_FALLBACK_LIGHT="true"                # Deep 失败时回退到 Light
DOZE_SKIP_ON_AUDIO="true"                 # 音频播放时跳过 Doze
DOZE_ENSURE_ENABLED="true"                # 确保 Doze 功能已启用

# --- 心跳与启动扫描参数 ---
HEARTBEAT_INTERVAL=1800                   # 心跳间隔（秒，默认 30 分钟）
HEARTBEAT_DURATION=30                     # 心跳持续时间（秒）
BOOT_SCAN_DELAY=40                        # 启动扫描延迟（秒）

# --- 游戏模式参数 ---
GAME_THREAD_OPT="true"                    # 线程优先级优化（renice/top-app）
GAME_CLEAN_MEM="true"                     # 内存清理（trim/drop_caches）
GAME_BYPASS_CHARGING="true"               # 旁路充电
GAME_DROP_CACHE_MIN_INTERVAL=120          # Drop Cache 最小间隔（秒）

# --- OOM 评分配置 ---
# OOM 保护阈值：OOM 评分 < 此值的主进程被核心豁免
# Android OOM 评分范围：-1000（永不杀死）到 1000（优先杀死）
# 常见值：-1000=系统核心, 0=前台, 100=可见, 200=服务, 600=缓存, 906=空进程
# 默认值 -1：仅豁免 OOM < -1 的系统核心进程（如 system_server）
OOM_PROTECT_LIMIT="-1"
OOM_ADJ_FROZEN="600"                      # 冻结状态 OOM 评分
OOM_ADJ_ACTIVE="0"                        # 活跃状态 OOM 评分
OOM_ADJ_PROTECT="200"                     # 保护状态 OOM 评分

# --- 魔法数字常量 ---
MEM_THRESHOLD_MAX_KB="3145728"            # 内存阈值上限 (3GB)
LOG_ROTATE_SIZE_BYTES="5242880"           # 日志轮转阈值 (5MB)
DOZE_FAIL_WINDOW_S="600"                  # Doze 失败检测窗口（秒）
DOZE_FAIL_THRESHOLD="3"                   # Doze 失败阈值（次数）
DOZE_FAIL_FORCE_S="900"                   # Doze 强制等待时间（秒）

# --- 日志抑制参数 ---
TOKEN_INVALID_LOG_WINDOW=15               # Token 无效日志抑制窗口（秒）
TOKEN_WRITE_FAIL_LOG_WINDOW=30            # Token 写入失败日志抑制窗口（秒）
TOKEN_WRITE_FAIL_LOG_GLOBAL_WINDOW=10     # Token 写入失败全局日志抑制窗口（秒）
OBS_LOG_TOPBG="true"                      # 记录前后台切换日志
TOP_DEBOUNCE_S="3"                        # Top 事件防抖窗口（秒）
OBS_LOG_SCREEN="true"                     # 记录屏幕状态日志
OBS_LOG_POWER="true"                      # 记录电源状态日志
OBS_LOG_MEM="true"                        # 记录内存状态日志
OBS_EVENT_MIN_INTERVAL=10                 # 事件日志最小间隔（秒）  # OPT-C03: 延长 TTL 提升缓存命中率

# --- 包名列表配置 ---
LIST_MODE="BLACKLIST"                     # 列表模式：BLACKLIST（黑名单）/WHITELIST（白名单）
RECENTS_PKGS="com.dw.recents com.dw.launcher com.android.systemui com.android.launcher3 com.miui.home com.huawei.android.launcher com.oppo.launcher"
PARTIAL_CONFIG="com.tencent.mm:com.tencent.mm|:push|:keyguard com.tencent.mobileqq:com.tencent.mobileqq|:MS"
GAME_PKGS="com.miHoYo.GenshinImpact com.tencent.tmgp.sgame com.tencent.tmgp.pubgmhd com.netease.party com.hypergryph.arknights com.miHoYo.hkrpg"
BASE_SKIP_PKGS="com.android.packageinstaller com.google.android.packageinstaller com.android.permissioncontroller com.google.android.permissioncontroller com.android.vpndialogs com.android.phone com.android.server.telecom com.android.systemui com.google.android.documentsui com.android.documentsui com.android.systemui.fs com.android.deskclock com.android.mms com.android.contacts com.android.camera"
SKIP_PKGS=""                              # 用户自定义跳过包名
TARGET_PKGS=""                            # 用户自定义目标包名
EXTRA_SYSTEM_PKGS="com.android.chrome com.miui.analytics com.miui.system.ad.solution"

# --- 用户范围配置 ---
UID_USER_SCOPE="ALL"                      # 用户范围：ALL（所有）/OWNER（主用户）/ALLOW（允许列表）/DENY（拒绝列表）
UID_USER_ALLOW="0"                        # 允许的用户 ID 列表（空格分隔）
UID_USER_DENY="999"                       # 拒绝的用户 ID 列表（空格分隔）

# --- 防逃逸增强配置 ---
ENABLE_PIXEL_WINDOW_FILTER="true"         # 1像素/透明窗口过滤（防保活逃逸）
ENABLE_SCHEDGROUP_SYNC="true"             # 冻结时同步设置 schedGroup 为 background
ENABLE_ISOLATED_PROC_TRACK="true"         # 追踪 isolated 进程（UID 99000-99999）
ENABLE_FORK_PROC_DETECT="false"           # 检测 fork 逃逸进程（已禁用：原实现收集线程而非子进程）

# --- Cgroup 与旁路充电路径候选 ---
CGROUP_TOP_CANDIDATES="/dev/cpuctl/top-app /sys/fs/cgroup/cpuctl/top-app /sys/fs/cgroup/cpu/top-app /dev/cpuset/top-app /dev/stune/top-app /sys/fs/cgroup/stune/top-app"
CGROUP_BG_CANDIDATES="/dev/cpuctl/background /sys/fs/cgroup/cpuctl/background /sys/fs/cgroup/cpu/background /dev/cpuset/background"
BYPASS_NODES="/sys/class/power_supply/battery/input_suspend /sys/class/power_supply/battery/charging_enabled"

# --- Logcat 监控标签配置 ---
MONITOR_LEVEL_1_TAGS="wm_set_resumed_activity ActivityTaskManager PowerManagerService"
MONITOR_LEVEL_2_TAGS="wm_set_resumed_activity ActivityTaskManager WindowManager PowerManagerService"
MONITOR_LEVEL_3_TAGS="ActivityTaskManager ActivityManager PowerManagerService WindowManager wm_set_resumed_activity"

# ============================================================================
# 运行态变量区（系统自动管理，不建议手动修改）
# ============================================================================

# --- 进程与角色状态 ---
PHOTON_ROLE="unknown"                     # 运行态：当前角色（monitor/worker/worker-doze/heartbeat/boot-scan）
MONITOR_LOCK_DIR=""                       # 运行态：Monitor 进程锁目录
MONITOR_LOGCAT_PID=""                     # 运行态：Logcat 进程 PID
MONITOR_FIFO_PATH=""                      # 运行态：Monitor FIFO 路径
LOG_READY=""                              # 运行态：日志文件可写状态（1/0）
LOG_STDERR_ONCE=0                         # 运行态：stderr 限频计数器

# --- 环境检测状态 ---
TOOLS_DETECTED="false"                    # 运行态：工具检测完成标记
HAS_CMD_BIN="false"                       # 运行态：cmd 命令可用性
CMD_BIN=""                                # 运行态：cmd 命令名称（为空表示不可用）
HAS_PM_BIN="false"                        # 运行态：pm 命令可用性
HAS_SETTINGS_BIN="false"                  # 运行态：settings 命令可用性
HAS_DUMPSYS_BIN="false"                   # 运行态：dumpsys 命令可用性
HAS_RENICE="false"                        # 运行态：renice 命令可用性
HAS_AM_BIN="false"                        # 运行态：am 命令可用性
HAS_TIMEOUT="false"                       # 运行态：timeout 命令可用性
HAS_DOZE_CMD="false"                      # 运行态：Doze 命令可用性
DOZE_DETECT_NEXT_UPTIME=0                 # 运行态：下次 Doze 检测时间
DEVICE_HAS_RUN_ANY_IN_BG=""               # 运行态：设备是否支持 RUN_ANY_IN_BACKGROUND AppOps

# --- 设备信息缓存 ---
DEVICE_INFO_CACHED="false"                # 运行态：设备信息缓存状态
DEVICE_MANUFACTURER=""                    # 运行态：设备制造商
DEVICE_MODEL=""                           # 运行态：设备型号
ANDROID_VERSION=""                        # 运行态：Android 版本
ANDROID_SDK=""                            # 运行态：Android SDK 版本
DETECTED_USERS="0"                        # 运行态：检测到的用户列表
DETECTED_LAUNCHER=""                      # 运行态：检测到的启动器包名
DETECTED_IME=""                           # 运行态：检测到的输入法包名
DETECTED_DIALER=""                        # 运行态：检测到的拨号器包名
ENV_KEY_APPS_DETECTED="false"             # 运行态：关键应用是否已检测（惰性初始化标记）

# --- Cgroup 与冻结方式检测 ---
CGROUP_BG_PATH=""                         # 运行态：Background Cgroup 路径
CGROUP_TOP_PATH=""                        # 运行态：Top-app Cgroup 路径
CGROUP_PATHS_DETECTED="false"             # 运行态：Cgroup 路径检测状态
DETECTED_FREEZE_METHOD="SIGNAL"           # 运行态：检测到的冻结方式
CG_TEMPLATE=""                            # 运行态：Cgroup 模板路径
FREEZE_DETECT_ONCE="false"                # 运行态：冻结方式检测完成标记
FREEZE_DETECT_CONFIG=""                   # 运行态：冻结检测配置
CG_RUNTIME_FAIL_COUNT=0                   # 运行态：Cgroup 运行时故障计数
CG_RUNTIME_FAIL_SINCE_UPTIME=0            # 运行态：Cgroup 故障起始时间
CG_RUNTIME_DISABLE_UNTIL_UPTIME=0         # 运行态：Cgroup 禁用截止时间
BYPASS_NODES_DETECTED="false"             # 运行态：旁路充电节点检测状态
BYPASS_NODE_SKIP_WARNED=0                 # 运行态：旁路充电跳过警告计数
MEM_THRESHOLD_KB=0                        # 运行态：内存阈值（KB）

# --- 前台应用缓存 ---
LAST_LOG_PKG=""                           # 运行态：上次日志包名
LAST_FG_CHECK_TIME=0                      # 运行态：上次前台检查时间
LAST_FG_APP=""                            # 运行态：上次前台应用
LAST_FG_NEGATIVE="false"                  # 运行态：上次前台检查结果为负

# --- 电池快照缓存（统一） ---
BATT_CACHE_SCENE=""                       # 运行态：当前缓存场景
BATT_CACHE_UPTIME=0                       # 运行态：缓存时间戳
BATT_CACHE_LEVEL=""                       # 运行态：电池电量
BATT_CACHE_STATUS=""                      # 运行态：电池状态
BATT_CACHE_POWERED=""                     # 运行态：充电状态
BATT_CACHE_STR=""                         # 运行态：快照字符串
BATT_CACHE_MODE=""                        # 运行态：缓存模式
BATT_SNAPSHOT_CACHE_HIT=0                 # 运行态：缓存命中次数
BATT_SNAPSHOT_CACHE_MISS=0                # 运行态：缓存未命中次数

# --- PID 解析器统计 (Task 11.2) ---
PID_STAT_CACHE_HIT=0                      # 运行态：PID 缓存命中次数
PID_STAT_PGREP_HIT=0                      # 运行态：pgrep 模式使用次数
PID_STAT_PROC_HIT=0                       # 运行态：/proc 遍历使用次数
_SCIC_CACHE_PKG=""
_SCIC_CACHE_UPTIME=0
_SCIC_CACHE_RESULT=1
_SCIC_CACHE_TTL=2

# --- 冻结保护链路快照上下文 ---
PROTECT_CTX_READY="false"
PROTECT_CTX_PKG=""
PROTECT_CTX_MEDIA_SESSION_FILE=""
PROTECT_CTX_AUDIO_FILE=""
PROTECT_CTX_APPOPS_FILE=""
PROTECT_CTX_WINDOW_FILE=""
PROTECT_CTX_ACTIVITY_FILE=""

# === 系统初始化 ===
umask 022
if command -v nohup >/dev/null 2>&1; then
    HAS_NOHUP=true
else
    HAS_NOHUP=false
fi


# ============================================================================
# PART 1: 核心工具函数
# ============================================================================
log__ts_update() {
    _ts_line=""
    if read -r _ts_line < "/proc/uptime" 2>/dev/null; then
        _ts_t="${_ts_line%% *}"
        _ts_i="${_ts_t%%.*}"
        _ts_f="${_ts_t#*.}"
        [ "$_ts_f" = "$_ts_t" ] && _ts_f="0"
    else
        _ts_i="0"
        _ts_f="0"
    fi
    # Pad right with 0s to ensure at least 3 digits
    _ts_f="${_ts_f}000"
    _ts_f3="${_ts_f%"${_ts_f#???}"}"

    # Also ensure _ts_i is valid uint
    case "$_ts_i" in ''|*[!0-9]*) _ts_i="0" ;; esac
    return 0
}
log__ensure_ready_or_silent() {
    if [ "${LOG_READY:-}" != "1" ]; then
        if [ -n "${LOG_FILE:-}" ] && : >> "$LOG_FILE" 2>/dev/null; then
            LOG_READY="1"
        else
            LOG_READY="0"
        fi
    fi
    if [ "$LOG_READY" != "1" ]; then
        case "${LOG_STDERR_ONCE:-0}" in ''|*[!0-9]*) LOG_STDERR_ONCE=0 ;; esac
        if [ "$LOG_STDERR_ONCE" -eq 0 ]; then
            LOG_STDERR_ONCE=1
            printf '[U%06d.%03d] E %-12s %s\n' "$_ts_i" "$_ts_f3" "${PHOTON_ROLE:-?}" "⚠️ [日志] LOG_FILE 不可写，已静默 | 路径=${LOG_FILE:-}" >&2
        fi
        return 1
    fi
    return 0
}
log() {
    _lvl="${1:-I}"
    [ "$#" -gt 0 ] && shift
    [ "${LOG_MODE:-NONE}" = "NONE" ] && return 0

    case "$_lvl" in
        E|W|I|D) ;;
        *) _lvl="I" ;;
    esac

    if [ "${LOG_MODE:-NONE}" != "DEBUG" ] && [ "$_lvl" = "D" ]; then
        return 0
    fi

    log__ts_update
    log__ensure_ready_or_silent || return 0
    printf '[U%06d.%03d] %s %-12s %s\n' "$_ts_i" "$_ts_f3" "$_lvl" "${PHOTON_ROLE:-?}" "$*" >> "$LOG_FILE" 2>/dev/null
    return 0
}
sys_log_rotate_check() {
    [ "${LOG_MODE:-NONE}" = "NONE" ] && return 0
    [ -f "$LOG_FILE" ] || return 0
    _slrc_size=0
    if sys_file_size_bytes "$LOG_FILE"; then
        _slrc_size="$SYS_FILE_SIZE_OUT"
    fi
    case "$_slrc_size" in ''|*[!0-9]*) _slrc_size=0 ;; esac
    if [ "$_slrc_size" -gt "$LOG_ROTATE_SIZE_BYTES" ]; then
        if mv -f "$LOG_FILE" "$LOG_FILE.1" 2>/dev/null; then
            # P0-5: 轮转后重置 LOG_READY，确保后续写入重新检测文件可写性
            LOG_READY="0"
            log D "📝 [日志] 轮转: 超过阈值 | size=$_slrc_size"
        else
            log W "⚠️ [日志] 轮转失败 | size=$_slrc_size"
        fi
    fi
}
sys_bg_spawn() {
    SYS_BG_SPAWN_LAST_PID=""
    if [ "$HAS_NOHUP" = "true" ]; then
        nohup "$@" >/dev/null 2>&1 &
    else
        "$@" >/dev/null 2>&1 &
    fi
    SYS_BG_SPAWN_LAST_PID="$!"
}
is_uint() { case "${1-}" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac; }
is_uint_nz() { case "${1-}" in ''|*[!0-9]*|0) return 1 ;; *) return 0 ;; esac; }
is_safe_var_name() { case "${1-}" in ''|[0-9]*|*[!A-Za-z0-9_]* ) return 1 ;; *) return 0 ;; esac; }
var_get() {
    _vg_name="$1"
    _vg_def="$2"
    is_safe_var_name "$_vg_name" || { VAR_GET_OUT="$_vg_def"; return 1; }
    eval "_vg_set=\${$_vg_name+x}"
    if [ -n "$_vg_set" ]; then
        eval "VAR_GET_OUT=\${$_vg_name-}"
        return 0
    fi
    VAR_GET_OUT="$_vg_def"
    return 2
}
var_set() {
    _vs_name="$1"
    _vs_val="$2"
    is_safe_var_name "$_vs_name" || return 1
    eval "$_vs_name=\$(printf '%s' \"\$_vs_val\")"
}
ensure_uint() { is_safe_var_name "$2" || return 1; is_uint "$1" || var_set "$2" "${3:-0}"; }
util_num_clamp() { _n="$1"; _d="$2"; _min="$3"; _max="$4"; is_safe_var_name "$_n" || return 1; var_get "$_n" "$_d"; _v="$VAR_GET_OUT"; case "$_v" in ''|*[!0-9]*) _v="$_d" ;; esac; [ "$_v" -lt "$_min" ] && _v="$_min"; [ "$_v" -gt "$_max" ] && _v="$_max"; var_set "$_n" "$_v"; }
util_bool_sanitize() { _n="$1"; _d="$2"; is_safe_var_name "$_n" || return 1; var_get "$_n" "$_d"; _v="$VAR_GET_OUT"; case "$_v" in true|false) ;; *) var_set "$_n" "$_d" ;; esac; }
io_atomic_write_quiet() { io_atomic_write_str "$1" "$2" >/dev/null 2>&1 || :; }

sys_now_uptime_s_update() {
    _nu_line=""
    _nu_s="0"
    if read -r _nu_line < "/proc/uptime" 2>/dev/null; then
        _nu_s="${_nu_line%%.*}"
    fi
    is_uint "$_nu_s" || _nu_s="0"
    SYS_NOW_UPTIME_S="$_nu_s"
    return 0
}
sys_now_uptime_ms_update() {
    _nu_line=""
    _nu_t="0"
    _nu_i="0"
    _nu_f=""
    _nu_f3="000"
    if read -r _nu_line < "/proc/uptime" 2>/dev/null; then
        _nu_t="${_nu_line%% *}"
        _nu_i="${_nu_t%%.*}"
        case "$_nu_t" in
            *.*) _nu_f="${_nu_t#*.}" ;;
            *) _nu_f="" ;;
        esac
    fi
    is_uint "$_nu_i" || _nu_i="0"
    is_uint "$_nu_f" || _nu_f=""
    case "${#_nu_f}" in
        0) _nu_f3="000" ;;
        1) _nu_f3="${_nu_f}00" ;;
        2) _nu_f3="${_nu_f}0" ;;
        *) _nu_f3="${_nu_f%"${_nu_f#???}"}" ;;
    esac
    SYS_NOW_UPTIME_MS=$(( _nu_i * 1000 + _nu_f3 ))
    return 0
}
debug_timer_start() {
    [ "${LOG_MODE:-NONE}" = "DEBUG" ] || return 0
    is_safe_var_name "$1" || return 0
    sys_now_uptime_s_update
    var_set "$1" "$SYS_NOW_UPTIME_S"
}
debug_timer_end() {
    [ "${LOG_MODE:-NONE}" = "DEBUG" ] || return 0
    is_safe_var_name "$1" || return 0
    is_safe_var_name "$2" || return 0
    if var_get "$1" ""; then
        _dte_t0="$VAR_GET_OUT"
    else
        return 0
    fi
    [ -n "$_dte_t0" ] || return 0
    sys_now_uptime_s_update
    var_set "$2" "$(( SYS_NOW_UPTIME_S - _dte_t0 ))"
}
debug_timer_ms_start() {
    [ "${LOG_MODE:-NONE}" = "DEBUG" ] || return 0
    sys_now_uptime_ms_update
    _DTMS_T0="$SYS_NOW_UPTIME_MS"
}
debug_timer_ms_end() {
    [ "${LOG_MODE:-NONE}" = "DEBUG" ] || return 0
    is_safe_var_name "$1" || return 0
    [ -n "${_DTMS_T0:-}" ] || return 0
    sys_now_uptime_ms_update
    var_get "$1" "0"
    _dte_prev="$VAR_GET_OUT"
    is_uint "$_dte_prev" || _dte_prev="0"
    var_set "$1" "$(( _dte_prev + SYS_NOW_UPTIME_MS - _DTMS_T0 ))"
    _DTMS_T0=""
}
io_read_line() {
    _rl_file="$1"
    _rl_out=""
    if [ -r "$_rl_file" ] && read -r _rl_out < "$_rl_file" 2>/dev/null; then
        printf '%s' "$_rl_out"
        return 0
    fi
    printf '%s' ""
    return 1
}
proc_starttime_ticks() {
    sys_pid_starttime_ticks "$1"
}
proc_cmdline_text() {
    _pc_pid="$1"
    [ -r "/proc/$_pc_pid/cmdline" ] || { printf '%s' ""; return 0; }
    if command -v tr >/dev/null 2>&1; then
        tr '\000' ' ' < "/proc/$_pc_pid/cmdline" 2>/dev/null || :
    else
        cat "/proc/$_pc_pid/cmdline" 2>/dev/null || :
    fi
    return 0
}
proc_state_char() {
    _ps_pid="$1"
    _ps_s=""
    # OPT-P01: 优先使用 /proc/$pid/stat (O(1))
    if [ -r "/proc/$_ps_pid/stat" ]; then
        _ps_line=""
        if read -r _ps_line < "/proc/$_ps_pid/stat" 2>/dev/null; then
            # 移除 PID 和 Comm: "123 (my app process) S ..." -> " S ..."
            _ps_rest="${_ps_line##*) }"
            # 提取第一个字符 (State)
            _ps_s="${_ps_rest%% *}"
        fi
    fi

    # Fallback: 循环读取 /proc/$pid/status (O(N))
    if [ -z "$_ps_s" ] && [ -r "/proc/$_ps_pid/status" ]; then
        while IFS= read -r _ps_line; do
            case "$_ps_line" in
                State:*)
                    _ps_s="${_ps_line#State:}"
                    sys_trim_ws "$_ps_s"
                    _ps_s="${SYS_TRIM_WS_OUT:-}"
                    _ps_s="${_ps_s%%[[:space:]]*}"
                    break
                    ;;
            esac
        done < "/proc/$_ps_pid/status"
    fi
    printf '%s' "$_ps_s"
}
proc_kill_if_match_starttime() {
    _k_pid="$1"
    _k_st="$2"
    _k_sig="${3:-15}"
    is_uint "$_k_pid" || return 1
    [ -d "/proc/$_k_pid" ] || return 1
    if is_uint "$_k_st"; then
        proc_starttime_ticks "$_k_pid" 2>/dev/null || :
        _k_cur_st="$SYS_PID_STARTTIME_OUT"
        if is_uint "$_k_cur_st" && [ "$_k_st" != "$_k_cur_st" ]; then
            return 1
        fi
    fi
    kill -"$_k_sig" "$_k_pid" 2>/dev/null || :
    return 0
}
proc_cmdline_is_photon() {
    _c="$1"
    case "$_c" in
        *"$SERVICE_PATH"*|*"$SERVICE_REL"*) ;;
        *) return 1 ;;
    esac
    case "$_c" in
        *-worker-doze*|*-worker-heartbeat*|*-monitor*|*-worker*|*-boot-scan*) return 0 ;;
    esac
    return 1
}
sys_new_token_update() {
    _nt_line=""
    SYS_NEW_TOKEN_OUT="0.$$"
    if read -r _nt_line < "/proc/uptime" 2>/dev/null; then
        _nt_uptime="${_nt_line%% *}"
        _nt_s="${_nt_uptime%%.*}"
        _nt_f="${_nt_uptime#*.}"
        [ "$_nt_f" = "$_nt_uptime" ] && _nt_f="0"
        is_uint "$_nt_s" || _nt_s="0"
        is_uint "$_nt_f" || _nt_f="0"
        SYS_NEW_TOKEN_OUT="${_nt_s}.${_nt_f}.$$"
        return 0
    fi
    _nt_s="$(date +%s 2>/dev/null)"
    SYS_NEW_TOKEN_OUT="${_nt_s}.0.$$"
    return 0
}
sys_ltrim_ws() {
    _v="$1"
    _v="${_v#"${_v%%[![:space:]]*}"}"
    SYS_LTRIM_WS_OUT="$_v"
    return 0
}
sys_ws_first_token() {
    sys_ltrim_ws "$1"
    _v="${SYS_LTRIM_WS_OUT:-}"
    _v="${_v%%[[:space:]]*}"
    SYS_WS_FIRST_TOKEN_OUT="$_v"
    return 0
}
validate_pkg_name() {
    _vpn_pkg="$1"
    case "${#_vpn_pkg}" in
        [0-2]) return 1 ;;
    esac
    case "$_vpn_pkg" in
        ????????????????????????????????????????????????????????????????????????????????????????????????????????????????????????????????????????????????????????????????????????????????????????????????????????????????????????????????????????????????????????????????*) return 1 ;;
    esac
    case "$_vpn_pkg" in
        .|..*|*..|*..*|.*|*.) return 1 ;;
        *.*) ;;
        *) return 1 ;;
    esac
    # Strict validation: Starts with letter, only alphanumeric/underscore/dot, segments not starting with digit
    case "$_vpn_pkg" in
        [!a-zA-Z]*) return 1 ;;
        *[!a-zA-Z0-9_.]*) return 1 ;;
        *.[0-9]*) return 1 ;;
    esac
    return 0
}
io_atomic_write_str() {
    _aw_file="$1"
    _aw_value="$2"
    [ -n "$_aw_file" ] || return 1
    _aw_tmp="${_aw_file}.$$.tmp"
    if ! printf '%s\n' "$_aw_value" > "$_aw_tmp" 2>/dev/null; then
        rm -f "$_aw_tmp" 2>/dev/null
        return 1
    fi
    if ! mv -f "$_aw_tmp" "$_aw_file" 2>/dev/null; then
        rm -f "$_aw_tmp" 2>/dev/null
        return 1
    fi
    return 0
}
io_write_str() {
    _iws_file="$1"
    _iws_value="$2"
    [ -n "$_iws_file" ] || return 1
    printf '%s\n' "$_iws_value" > "$_iws_file" 2>/dev/null || return 1
    return 0
}
sys_log_rate_check() {
    _slrc_pkg="$1"
    _slrc_gprefix="$2"
    _slrc_pprefix="$3"
    _slrc_gwin="${4:-5}"; is_uint "$_slrc_gwin" || _slrc_gwin=5
    _slrc_pwin="${5:-15}"; is_uint "$_slrc_pwin" || _slrc_pwin=15
    sys_now_uptime_s_update
    _slrc_now="$SYS_NOW_UPTIME_S"; is_uint "$_slrc_now" || _slrc_now=0
    [ "$_slrc_now" -gt 0 ] || return 1

    # 使用哈希键避免前缀字符（如.）导致的非法变量名，同时保持粒度隔离
    sys_pkg_hash "$_slrc_gprefix"
    _slrc_gkey="${SYS_PKG_HASH_OUT:-RATE}"
    is_safe_var_name "$_slrc_gkey" || _slrc_gkey="RATE"

    # OPT-IO04: 使用内存缓存替代文件存储
    # 全局窗口 - 使用全局变量
    _slrc_gvar="RATE_CACHE_${_slrc_gkey}_global"
    is_safe_var_name "$_slrc_gvar" || return 1
    var_get "$_slrc_gvar" "0"
    _slrc_g_last="$VAR_GET_OUT"
    is_uint "$_slrc_g_last" || _slrc_g_last=0
    [ "$_slrc_gwin" -gt 0 ] && [ $((_slrc_now - _slrc_g_last)) -lt "$_slrc_gwin" ] && return 1

    # 包级窗口 - 使用 prefix+pkg 组合哈希后的变量名
    sys_pkg_hash "$_slrc_pprefix:$_slrc_pkg"
    _slrc_pkey="${SYS_PKG_HASH_OUT:-PKG}"
    is_safe_var_name "$_slrc_pkey" || _slrc_pkey="PKG"
    _slrc_pvar="RATE_CACHE_${_slrc_pkey}"
    is_safe_var_name "$_slrc_pvar" || return 1
    var_get "$_slrc_pvar" "0"
    _slrc_p_last="$VAR_GET_OUT"
    is_uint "$_slrc_p_last" || _slrc_p_last=0
    [ "$_slrc_pwin" -gt 0 ] && [ $((_slrc_now - _slrc_p_last)) -lt "$_slrc_pwin" ] && return 1

    # 更新内存缓存时间戳
    var_set "$_slrc_gvar" "$_slrc_now" || return 1
    var_set "$_slrc_pvar" "$_slrc_now" || return 1
    return 0
}
io_safe_rm_rf() {
    _p="$1"
    [ -n "$_p" ] || return 1
    case "$_p" in
        "/"|"."|".."|"") return 1 ;;
    esac
    case "$_p" in
        *".."*) return 1 ;;
    esac
    case "$_p" in
        *"*"*|*"?"*|*"["*|*"]"*)
            printf '%s\n' "[安全] io_safe_rm_rf: 拒绝通配符路径 | path=$_p" >&2
            return 1
            ;;
    esac

    # 符号链接检查（防御性编程）
    if [ -L "$_p" ]; then
        printf '%s\n' "[安全] io_safe_rm_rf: 拒绝符号链接 | path=$_p" >&2
        log W "⚠️ [安全] 拒绝删除符号链接 | path=$_p"
        return 1
    fi

    _rb="${RUNTIME_BASE:-}"
    _sd="${STATE_DIR:-}"
    _cd="${CACHE_DIR:-}"
    _lb="${LOCK_BASE_DIR:-}"
    [ -n "$_rb" ] || return 1
    [ -n "$_sd" ] || return 1
    [ -n "$_cd" ] || return 1
    [ -n "$_lb" ] || return 1
    case "$_sd" in
        "$_rb"/state) ;;
        *) return 1 ;;
    esac
    case "$_cd" in
        "$_rb"/cache) ;;
        *) return 1 ;;
    esac
    case "$_lb" in
        "$_sd") ;;
        *) return 1 ;;
    esac

    case "$_p" in
        "$_sd"|"$_sd"/*|"$_cd"|"$_cd"/*|"$_lb"|"$_lb"/*) ;;
        *) return 1 ;;
    esac
    rm -rf "$_p" 2>/dev/null
    return 0
}
lock_acquire_dir() {
    _lk_dir="$1"
    _lk_ttl_s="${2:-0}"
    _lk_tag="${3:-}"
    [ -n "$_lk_dir" ] || return 1
    [ -L "$_lk_dir" ] && return 1
    is_uint "$_lk_ttl_s" || _lk_ttl_s=0

    _lk_marker_file="${_lk_dir}/.photon_lock"
    _lk_pid_file="${_lk_dir}/pid"
    _lk_st_file="${_lk_dir}/starttime"
    _lk_up_file="${_lk_dir}/uptime"
    _lk_tag_file="${_lk_dir}/tag"
    _lk_ready_file="${_lk_dir}/ready"

    _lk_attempt=0
    while [ "$_lk_attempt" -lt 3 ]; do
        _lk_attempt=$(( _lk_attempt + 1 ))

        if mkdir "$_lk_dir" 2>/dev/null; then
            sys_now_uptime_s_update
            _lk_now_uptime="$SYS_NOW_UPTIME_S"
            _lk_self_st=""
            sys_pid_starttime_ticks "$$" 2>/dev/null || :
            _lk_self_st="$SYS_PID_STARTTIME_OUT"
            if ! is_uint_nz "$_lk_self_st"; then
                lock_release_dir "$_lk_dir" >/dev/null 2>&1
                return 1
            fi
            if ! io_atomic_write_str "$_lk_pid_file" "$$"; then
                lock_release_dir "$_lk_dir" >/dev/null 2>&1
                return 1
            fi
            if ! io_atomic_write_str "$_lk_st_file" "$_lk_self_st"; then
                lock_release_dir "$_lk_dir" >/dev/null 2>&1
                return 1
            fi
            if ! io_atomic_write_str "$_lk_up_file" "$_lk_now_uptime"; then
                lock_release_dir "$_lk_dir" >/dev/null 2>&1
                return 1
            fi
            [ -n "$_lk_tag" ] && io_atomic_write_str "$_lk_tag_file" "$_lk_tag" 2>/dev/null
            io_atomic_write_str "$_lk_marker_file" "1" 2>/dev/null || :
            # 二次验证: 确认 pid 文件仍是自己的 PID（防 TOCTOU 竞态）
            _lk_verify_pid=""
            read -r _lk_verify_pid < "$_lk_pid_file" 2>/dev/null || _lk_verify_pid=""
            if [ "$_lk_verify_pid" != "$$" ]; then
                lock_release_dir "$_lk_dir" >/dev/null 2>&1 || :
                return 1
            fi
            if ! io_atomic_write_str "$_lk_ready_file" "1"; then
                lock_release_dir "$_lk_dir" >/dev/null 2>&1
                return 1
            fi
            return 0
        fi

        [ -L "$_lk_dir" ] && return 1
        if [ -d "$_lk_dir" ] && [ ! -f "$_lk_ready_file" ]; then
            if [ "$_lk_attempt" -lt 2 ]; then
                _lk_wait_s="$_lk_attempt"
                [ "$_lk_wait_s" -lt 1 ] && _lk_wait_s=1
                [ "$_lk_wait_s" -gt 2 ] && _lk_wait_s=2
                sleep "$_lk_wait_s"
                continue
            fi
        fi

        if [ -d "$_lk_dir" ] && [ ! -f "$_lk_marker_file" ]; then
            lock_release_dir "$_lk_dir" >/dev/null 2>&1 || return 1
            continue
        fi

        _lk_old_pid=""
        _lk_old_st=""
        _lk_old_up=""
        read -r _lk_old_pid < "$_lk_pid_file" 2>/dev/null || _lk_old_pid=""
        read -r _lk_old_st < "$_lk_st_file" 2>/dev/null || _lk_old_st=""
        read -r _lk_old_up < "$_lk_up_file" 2>/dev/null || _lk_old_up=""

        _lk_damaged="false"
        is_uint "$_lk_old_pid" || _lk_damaged="true"
        is_uint_nz "$_lk_old_st" || _lk_damaged="true"
        is_uint "$_lk_old_up" || _lk_damaged="true"
        if [ "$_lk_damaged" = "true" ]; then
            lock_release_dir "$_lk_dir" >/dev/null 2>&1 || return 1
            continue
        fi

        if [ ! -d "/proc/$_lk_old_pid" ]; then
            _lk_check_pid=""
            read -r _lk_check_pid < "$_lk_pid_file" 2>/dev/null
            if [ "$_lk_check_pid" = "$_lk_old_pid" ]; then
                lock_release_dir "$_lk_dir" >/dev/null 2>&1 || return 1
            fi
            continue
        fi

        _lk_cur_st=""
        sys_pid_starttime_ticks "$_lk_old_pid" 2>/dev/null || :
        _lk_cur_st="$SYS_PID_STARTTIME_OUT"
        if ! is_uint_nz "$_lk_cur_st"; then
            lock_release_dir "$_lk_dir" >/dev/null 2>&1 || return 1
            continue
        fi
        if [ -n "$_lk_old_st" ] && [ -n "$_lk_cur_st" ] && [ "$_lk_old_st" != "$_lk_cur_st" ]; then
            lock_release_dir "$_lk_dir" >/dev/null 2>&1 || return 1
            continue
        fi

        if [ -n "$_lk_old_st" ] && [ -n "$_lk_cur_st" ] && [ "$_lk_old_st" = "$_lk_cur_st" ]; then
            # P2-FIX: 锁被持有时等待重试而非直接失败
            if [ "$_lk_attempt" -lt 3 ]; then
                _lk_wait_s="$_lk_attempt"
                [ "$_lk_wait_s" -lt 1 ] && _lk_wait_s=1
                [ "$_lk_wait_s" -gt 2 ] && _lk_wait_s=2
                sleep "$_lk_wait_s"
                continue
            fi
            return 1
        fi

        sys_now_uptime_s_update
        _lk_now_uptime="$SYS_NOW_UPTIME_S"
        if [ "$_lk_ttl_s" -gt 0 ] && [ "$_lk_old_up" -gt 0 ] && [ "$_lk_now_uptime" -gt 0 ]; then
            if [ $(( _lk_now_uptime - _lk_old_up )) -gt "$_lk_ttl_s" ]; then
                lock_release_dir "$_lk_dir" >/dev/null 2>&1 || return 1
                continue
            fi
        fi

        return 1
    done
    return 1
}
lock_release_dir() {
    _lkr_dir="$1"
    [ -n "$_lkr_dir" ] || return 0
    [ -L "$_lkr_dir" ] && return 1
    [ -d "$_lkr_dir" ] || return 0
    io_safe_rm_rf "$_lkr_dir" && return 0
    # 首次删除失败，检查 marker 确认是合法锁目录后重试
    _lkr_marker="${_lkr_dir}/.photon_lock"
    [ -f "$_lkr_marker" ] || return 1
    io_safe_rm_rf "$_lkr_dir" && return 0
    return 1
}
validate_config() {
    util_num_clamp FREEZE_DELAY 30 0 600
    util_num_clamp DOZE_DELAY 5 0 120
    util_bool_sanitize ENABLE_DOZE true
    case "${DOZE_TYPE:-deep}" in deep|light) ;; *) DOZE_TYPE="deep" ;; esac
    util_num_clamp MAX_WORKER_PROCESSES 50 1 200
    util_num_clamp WORKER_CLEANUP_INTERVAL 300 0 3600
    util_num_clamp FG_CACHE_TTL 2 0 10
    util_num_clamp ENV_DETECT_TTL 300 0 3600  # OPT-C01: 默认 300s，上限 3600s
    util_bool_sanitize CLEAR_LOGCAT_ON_DEBUG false
    util_num_clamp HEARTBEAT_INTERVAL 1800 30 86400
    util_num_clamp HEARTBEAT_DURATION 30 0 600
    util_num_clamp OBS_EVENT_MIN_INTERVAL 10 0 120  # OPT-C03: 默认 10s，上限 120s
    util_bool_sanitize OBS_LOG_SCREEN true
    util_bool_sanitize OBS_LOG_POWER true
    util_bool_sanitize OBS_LOG_MEM true
    util_bool_sanitize ENABLE_FREEZER true
    util_num_clamp CG_RUNTIME_DISABLE_UNTIL_UPTIME 0 0 86400

    # R3-19: 补充遗漏参数验证
    # P0-6: 默认值改为 40 以匹配配置区声明
    util_num_clamp BOOT_SCAN_DELAY 40 0 600
    util_num_clamp GAME_DROP_CACHE_MIN_INTERVAL 120 0 3600
    util_num_clamp UNFREEZE_DEBOUNCE_S 3 0 30
    util_num_clamp FREEZE_RECHECK_SWITCH_GAP_S 3 0 60
    util_num_clamp MEM_THRESHOLD_KB 3145728 0 16777216
    util_num_clamp LOG_ROTATE_SIZE_BYTES 5242880 1048576 52428800
    util_bool_sanitize ENABLE_FREEZE_TRIM false
    # P0-1: 支持数字信号格式 -19/-20 以及字符串 SIGSTOP/SIGTSTP
    case "${FREEZE_SIGNAL:--19}" in
        -19|-20|SIGSTOP|SIGTSTP) ;;
        *) FREEZE_SIGNAL="-19" ;;
    esac
}
sys_cleanup_tmp_files() {
    # 清理 STATE_DIR 中的 .tmp 文件
    if [ -d "$STATE_DIR" ]; then
        rm -f "$STATE_DIR"/*.tmp 2>/dev/null
        rm -f "$STATE_DIR"/*.*.tmp 2>/dev/null
    fi
    # 清理 CACHE_DIR 中的 .tmp 文件
    if [ -d "$CACHE_DIR" ]; then
        rm -f "$CACHE_DIR"/*.tmp 2>/dev/null
        rm -f "$CACHE_DIR"/*.*.tmp 2>/dev/null
    fi
}
sys_require_runtime_init() {
    _srri_role="${1:-unknown}"
    if ! sys_runtime_init "$_srri_role"; then
        log E "❌ [初始化] 运行态初始化失败 | role=$_srri_role"
        exit 78
    fi
    return 0
}
sys_runtime_init() {
    _sri_role="${1:-unknown}"
    validate_config

    # 关键目录创建（带失败检测）
    if [ ! -d "$STATE_DIR" ]; then
        if ! mkdir -p "$STATE_DIR" 2>/dev/null; then
            log E "❌ [初始化] STATE_DIR 创建失败 | path=$STATE_DIR"
            return 1
        fi
    fi
    if [ ! -d "$CACHE_DIR" ]; then
        if ! mkdir -p "$CACHE_DIR" 2>/dev/null; then
            log E "❌ [初始化] CACHE_DIR 创建失败 | path=$CACHE_DIR"
            return 1
        fi
    fi
    if [ ! -d "$UID_CACHE_DIR" ]; then
        if ! mkdir -p "$UID_CACHE_DIR" 2>/dev/null; then
            log E "❌ [初始化] UID_CACHE_DIR 创建失败 | path=$UID_CACHE_DIR"
            return 1
        fi
    fi
    if [ ! -d "$WORKER_DIR" ]; then
        if ! mkdir -p "$WORKER_DIR" 2>/dev/null; then
            log E "❌ [初始化] WORKER_DIR 创建失败 | path=$WORKER_DIR"
            return 1
        fi
    fi
    if [ ! -d "$WORKER_SPAWN_LAST_DIR" ]; then
        if ! mkdir -p "$WORKER_SPAWN_LAST_DIR" 2>/dev/null; then
            log E "❌ [初始化] WORKER_SPAWN_LAST_DIR 创建失败 | path=$WORKER_SPAWN_LAST_DIR"
            return 1
        fi
    fi
    if [ ! -d "$DEFER_DIR" ]; then
        if ! mkdir -p "$DEFER_DIR" 2>/dev/null; then
            log E "❌ [初始化] DEFER_DIR 创建失败 | path=$DEFER_DIR"
            return 1
        fi
    fi

    case "$_sri_role" in
        monitor)
            io_safe_rm_rf "$UID_CACHE_DIR"
            io_safe_rm_rf "$WORKER_DIR"
            io_safe_rm_rf "$WORKER_SPAWN_LAST_DIR"
            io_safe_rm_rf "$FG_CACHE_FILE"
            io_safe_rm_rf "$FG_CACHE_UPTIME_FILE"
            io_safe_rm_rf "$ENV_CACHE_UPTIME_FILE"
            io_safe_rm_rf "$ENV_CACHE_LAUNCHER_FILE"
            io_safe_rm_rf "$ENV_CACHE_IME_FILE"
            io_safe_rm_rf "$ENV_CACHE_DIALER_FILE"
            io_safe_rm_rf "$DEFER_DIR"
            rm -f "$STATE_DIR/home.resolve.warned" "$STATE_DIR/ime.resolve.warned" "$STATE_DIR/dial.resolve.warned" 2>/dev/null
            rm -f "$STATE_DIR/env.last" 2>/dev/null
            rm -f "$STATE_DIR/freeze.detect.config" "$STATE_DIR/freeze.detect.method" "$STATE_DIR/freeze.detect.template" 2>/dev/null
            rm -f "$STATE_DIR/cg.detect.fail.warned" "$STATE_DIR/cg.fuse.warned" 2>/dev/null
            if [ -n "${RUNTIME_BASE:-}" ] && [ -n "${STATE_DIR:-}" ] && [ "$STATE_DIR" = "$RUNTIME_BASE/state" ] && [ -d "$STATE_DIR" ]; then
                _sri_had_f=0
                case "$-" in
                    *f*) _sri_had_f=1 ;;
                esac
                set +f
                rm -f "$STATE_DIR/.cache.appops."* "$STATE_DIR/.cache.overlay."* "$STATE_DIR/.cache.pip."* \
                      "$STATE_DIR/.dumpsys."* "$STATE_DIR/.media_session."* 2>/dev/null
                [ "$_sri_had_f" -eq 1 ] && set -f
            fi

            # 清理其他候选目录的残留（防止 RUNTIME_BASE 切换后产生孤儿）
            case "$RUNTIME_BASE" in
                /dev/shm/*)
                    rm -rf "/data/local/tmp/photon_engine" 2>/dev/null
                    [ -n "${MODDIR:-}" ] && rm -rf "$MODDIR/runtime" 2>/dev/null
                    ;;
                /data/local/tmp/*)
                    rm -rf "/dev/shm/photon_engine" 2>/dev/null
                    [ -n "${MODDIR:-}" ] && rm -rf "$MODDIR/runtime" 2>/dev/null
                    ;;
                *)
                    rm -rf "/dev/shm/photon_engine" 2>/dev/null
                    rm -rf "/data/local/tmp/photon_engine" 2>/dev/null
                    ;;
            esac

            if [ ! -d "$UID_CACHE_DIR" ]; then
                if ! mkdir -p "$UID_CACHE_DIR" 2>/dev/null; then
                    log E "❌ [初始化] UID_CACHE_DIR 重建失败 | path=$UID_CACHE_DIR"
                    return 1
                fi
            fi
            if [ ! -d "$WORKER_DIR" ]; then
                if ! mkdir -p "$WORKER_DIR" 2>/dev/null; then
                    log E "❌ [初始化] WORKER_DIR 重建失败 | path=$WORKER_DIR"
                    return 1
                fi
            fi
            if [ ! -d "$WORKER_SPAWN_LAST_DIR" ]; then
                if ! mkdir -p "$WORKER_SPAWN_LAST_DIR" 2>/dev/null; then
                    log E "❌ [初始化] WORKER_SPAWN_LAST_DIR 重建失败 | path=$WORKER_SPAWN_LAST_DIR"
                    return 1
                fi
            fi
            if [ ! -d "$DEFER_DIR" ]; then
                if ! mkdir -p "$DEFER_DIR" 2>/dev/null; then
                    log E "❌ [初始化] DEFER_DIR 重建失败 | path=$DEFER_DIR"
                    return 1
                fi
            fi

            trap 'sys_monitor_cleanup' EXIT
            trap 'sys_monitor_exit_record INT; sys_monitor_cleanup; exit 0' INT
            trap 'sys_monitor_exit_record TERM; sys_monitor_cleanup; exit 0' TERM
            trap 'sys_monitor_exit_record HUP; sys_monitor_cleanup; exit 0' HUP
            trap 'sys_monitor_exit_record QUIT; sys_monitor_cleanup; exit 0' QUIT
            trap 'sys_monitor_exit_record ABRT; sys_monitor_cleanup; exit 0' ABRT
            ;;
    esac
}
_spd_emit() {
    if [ "$_spd_use_tmp" = "true" ]; then
        printf '%s\n' "$1" >> "$_spd_tmp"
    else
        log I "$1"
    fi
}
sys_print_dashboard() {
    sys_cache_device_info
    spd_device="$DEVICE_MANUFACTURER $DEVICE_MODEL"
    spd_android="Android $ANDROID_VERSION (SDK $ANDROID_SDK)"
    # OPT-F02: 从 /proc/version 读取内核版本，避免 Fork
    if read -r spd_kernel_full < /proc/version 2>/dev/null; then
        spd_kernel_full="${spd_kernel_full#Linux version }"
        spd_kernel_full="${spd_kernel_full%% *}"
    else
        spd_kernel_full="$(uname -r 2>/dev/null)"
    fi
    spd_kernel="$spd_kernel_full"
    spd_mem_str="$((MEM_THRESHOLD_KB / 1024))MB"
    spd_monitor_desc=""
    spd_recents_state="Default"
    spd_recents_count=0
    spd_list_mode="${LIST_MODE:-BLACKLIST}"
    spd_list_count=0
    spd_list_label="黑名单"
    spd_base_skip_count=0
    spd_extra_system_count=0
    spd_uptime_s=""
    spd_uptime_h=0
    spd_uptime_m=0
    spd_uptime_ss=0
    spd_thread_renice="false"
    spd_thread_topapp="false"
    spd_bypass_nodes_n=0
    spd_bypass_desc="不支持"

    case "$spd_kernel_full" in
        *-*-*)
            spd_k_a="${spd_kernel_full%%-*}"
            spd_k_rest="${spd_kernel_full#*-}"
            spd_k_b="${spd_k_rest%%-*}"
            spd_kernel="${spd_k_a}-${spd_k_b}…"
            ;;
        *-*)
            spd_k_a="${spd_kernel_full%%-*}"
            spd_k_rest="${spd_kernel_full#*-}"
            spd_k_b="${spd_k_rest%%-*}"
            spd_kernel="${spd_k_a}-${spd_k_b}"
            ;;
    esac

    case "$MONITOR_LEVEL" in
        1) spd_monitor_desc="Level 1 (轻量级)" ;;
        2) spd_monitor_desc="Level 2 (标准)" ;;
        3) spd_monitor_desc="Level 3 (完整)" ;;
        *) spd_monitor_desc="Level 2 (标准)" ;;
    esac

    if [ -n "${RECENTS_PKGS:-}" ]; then
        set -f
        # shellcheck disable=SC2086
        set -- $RECENTS_PKGS
        spd_recents_count=$#
        set +f
        [ "$spd_recents_count" -gt 0 ] && spd_recents_state="Configured"
    fi

    case "$spd_list_mode" in
        WHITELIST)
            spd_list_label="白名单"
            set -f
            # shellcheck disable=SC2086
            set -- ${TARGET_PKGS:-}
            spd_list_n=$#
            spd_list_count="$spd_list_n"
            set +f
            [ "$spd_list_n" -eq 0 ] && spd_list_count="未配置"
            ;;
        *)
            spd_list_label="黑名单"
            set -f
            # shellcheck disable=SC2086
            set -- ${SKIP_PKGS:-}
            spd_list_n=$#
            spd_list_count="$spd_list_n"
            set +f
            [ "$spd_list_n" -eq 0 ] && spd_list_count="未配置"
            ;;
    esac

    if [ -n "${BASE_SKIP_PKGS:-}" ]; then
        set -f
        # shellcheck disable=SC2086
        set -- $BASE_SKIP_PKGS
        spd_base_skip_count=$#
        set +f
    fi

    if [ -n "${EXTRA_SYSTEM_PKGS:-}" ]; then
        set -f
        # shellcheck disable=SC2086
        set -- $EXTRA_SYSTEM_PKGS
        spd_extra_system_count=$#
        set +f
    fi

    sys_detect_tools_once
    [ "${HAS_RENICE:-false}" = "true" ] && spd_thread_renice="true"

    if [ "$CGROUP_PATHS_DETECTED" != "true" ]; then
        sys_detect_cgroup_paths
    fi
    if [ -n "$CGROUP_TOP_PATH" ] && [ -w "$CGROUP_TOP_PATH/cgroup.procs" ]; then
        spd_thread_topapp="true"
    fi

    if [ "$BYPASS_NODES_DETECTED" != "true" ]; then
        sys_detect_bypass_nodes
    fi
    for spd_bn in $BYPASS_NODES; do
        [ -w "$spd_bn" ] || continue
        spd_bypass_nodes_n=$((spd_bypass_nodes_n + 1))
    done
    [ "$spd_bypass_nodes_n" -gt 0 ] && spd_bypass_desc="可用(${spd_bypass_nodes_n})"

    sys_now_uptime_s_update
    spd_uptime_s="$SYS_NOW_UPTIME_S"
    is_uint "$spd_uptime_s" || spd_uptime_s=0
    spd_uptime_h=$((spd_uptime_s / 3600))
    spd_uptime_m=$(((spd_uptime_s % 3600) / 60))
    spd_uptime_ss=$((spd_uptime_s % 60))

    case "$spd_uptime_h" in
        [0-9]) spd_uptime_h2="0$spd_uptime_h" ;;
        *) spd_uptime_h2="$spd_uptime_h" ;;
    esac
    case "$spd_uptime_m" in
        [0-9]) spd_uptime_m2="0$spd_uptime_m" ;;
        *) spd_uptime_m2="$spd_uptime_m" ;;
    esac
    case "$spd_uptime_ss" in
        [0-9]) spd_uptime_ss2="0$spd_uptime_ss" ;;
        *) spd_uptime_ss2="$spd_uptime_ss" ;;
    esac

    sys_now_uptime_s_update
    _spd_tmp="$STATE_DIR/.dashboard.$$.$SYS_NOW_UPTIME_S"
    # 输出辅助：根据临时文件可用性选择输出方式
    _spd_use_tmp="false"
    if : > "$_spd_tmp" 2>/dev/null; then
        _spd_use_tmp="true"
    fi

    _spd_emit "========================================"
    _spd_emit "✨ Photon Engine ${PHOTON_VERSION:-?} | 🧭 系统仪表盘"
    _spd_emit "----------------------------------------"
    _spd_emit "📱 设备: ${spd_device:-未知}"
    _spd_emit "🤖 系统: ${spd_android:-未知}"
    _spd_emit "🐧 内核: ${spd_kernel:-未知}"
    _spd_emit "⏱️ 运行: ${spd_uptime_h2}:${spd_uptime_m2}:${spd_uptime_ss2} | 阈值: ${spd_mem_str:-?} | 监控: ${spd_monitor_desc:-?}"
    _spd_emit "🧩 Recents: ${spd_recents_state:-?}(${spd_recents_count:-0}) | 名单: ${spd_list_label:-?}(${spd_list_count:-?})"
    _spd_emit "🧱 固定跳过: ${spd_base_skip_count:-0} | 额外系统: ${spd_extra_system_count:-0}"
    _spd_emit "🏠 桌面: ${DETECTED_LAUNCHER:-未知}"
    _spd_emit "⌨️ 输入法: ${DETECTED_IME:-未知}"
    _spd_emit "📞 拨号: ${DETECTED_DIALER:-未知}"
    _spd_emit "🧊 冻结: ${DETECTED_FREEZE_METHOD:-未知} | 延迟:${FREEZE_DELAY:-?}s | 信号:${FREEZE_SIGNAL:-?}"
    _spd_emit "👥 用户: ${DETECTED_USERS:-0} | UID范围: ${UID_USER_SCOPE:-ALL}"
    _spd_emit "🧯 OOM: LIMIT=${OOM_PROTECT_LIMIT:-?} | ADJ P/A/F=${OOM_ADJ_PROTECT:-?}/${OOM_ADJ_ACTIVE:-?}/${OOM_ADJ_FROZEN:-?}"
    _spd_emit "🌙 Doze: ${ENABLE_DOZE:-?}(${DOZE_TYPE:-?},${DOZE_DELAY:-?}s) | 内存守护:${ENABLE_MEMORY_GUARD:-?}"
    _spd_emit "🎮 游戏模式: ${ENABLE_GAME_MODE:-?} | 心跳: ${ENABLE_HEARTBEAT:-?}(${HEARTBEAT_INTERVAL:-?}s/${HEARTBEAT_DURATION:-?}s)"
    _spd_emit "🧵 线程优化: cfg=${GAME_THREAD_OPT:-?} | renice=${spd_thread_renice:-?} | top-app=${spd_thread_topapp:-?}"
    _spd_emit "👁️ Top/Bg观测: ${OBS_LOG_TOPBG:-false}"
    _spd_emit "🔌 充电旁路: cfg=${GAME_BYPASS_CHARGING:-?} | nodes=${spd_bypass_desc:-?}"
    _spd_emit "📁 状态: ${STATE_DIR:-?} | 缓存: ${CACHE_DIR:-?}"
    _spd_emit "📝 日志: ${LOG_FILE:-?}"
    _spd_emit "========================================"

    # 临时文件路径：批量写入日志后清理
    if [ "$_spd_use_tmp" = "true" ]; then
        if [ "${LOG_MODE:-NONE}" != "NONE" ]; then
            log__ts_update
            log__ensure_ready_or_silent && while IFS= read -r _line; do
                printf '[U%06d.%03d] I %-12s %s\n' "$_ts_i" "$_ts_f3" "${PHOTON_ROLE:-?}" "$_line"
            done < "$_spd_tmp" >> "$LOG_FILE" 2>/dev/null
        fi
        rm -f "$_spd_tmp" 2>/dev/null
    fi
}
sys_cleanup_workers() {
    scw_max_workers="$1"
    [ -z "$scw_max_workers" ] && scw_max_workers="$MAX_WORKER_PROCESSES"

    # 1. Dirty Read & Interval Check (Before Lock)
    scw_interval="${WORKER_CLEANUP_INTERVAL:-0}"
    is_uint "$scw_interval" || scw_interval=0

    scw_need_cleanup="true"
    scw_now_uptime=0
    if [ "$scw_interval" -gt 0 ]; then
        sys_now_uptime_s_update
        scw_now_uptime="$SYS_NOW_UPTIME_S"
        scw_last_uptime="0"
        if [ -f "$STATE_DIR/worker_cleanup.uptime" ]; then
            read -r scw_last_uptime < "$STATE_DIR/worker_cleanup.uptime" 2>/dev/null
        fi
        is_uint "$scw_last_uptime" || scw_last_uptime=0

        if [ "$scw_now_uptime" -gt 0 ] && [ "$scw_last_uptime" -gt 0 ]; then
            if [ $((scw_now_uptime - scw_last_uptime)) -lt "$scw_interval" ]; then
                scw_need_cleanup="false"
            fi
        fi
    fi

    # 2. Lockless Check (If cleanup not needed)
    if [ "$scw_need_cleanup" = "false" ]; then
        # Quick file count
        set -- "$WORKER_DIR"/*
        if [ ! -e "$1" ] && [ ! -L "$1" ]; then
            scw_quick_count=0
        else
            scw_quick_count=$#
        fi

        if [ "$scw_quick_count" -lt "$scw_max_workers" ]; then
            return 0
        fi
        # Else: Count >= MAX, try to acquire lock to cleanup (maybe some are dead)
    fi

    # 3. Acquire Lock (With Fallback)
    scw_guard_lock="$LOCK_BASE_DIR/worker_cleanup.guard"
    if ! lock_acquire_dir "$scw_guard_lock" 5 "cleanup"; then
        # Lock failed (timeout) - Fallback Strategy
        set -- "$WORKER_DIR"/*
        if [ ! -e "$1" ] && [ ! -L "$1" ]; then
            scw_quick_count=0
        else
            scw_quick_count=$#
        fi

        if [ "$scw_quick_count" -lt "$scw_max_workers" ]; then
            log D "[清理] 锁超时: 快速检查通过 ($scw_quick_count < $scw_max_workers)"
            return 0
        else
            log D "[清理] 锁超时: 快速检查失败 ($scw_quick_count >= $scw_max_workers)"
            return 1
        fi
    fi

    # 4. Perform Cleanup
    scw_alive_count=0
    for scw_worker_file in "$WORKER_DIR"/*; do
        [ -f "$scw_worker_file" ] || continue

        scw_worker_pid=""
        scw_worker_st=""
        read -r scw_worker_pid scw_worker_st < "$scw_worker_file" 2>/dev/null || scw_worker_pid=""
        is_uint "$scw_worker_pid" || { rm -f "$scw_worker_file" 2>/dev/null; continue; }
        is_uint_nz "$scw_worker_st" || { rm -f "$scw_worker_file" 2>/dev/null; continue; }

        if [ -d "/proc/$scw_worker_pid" ]; then
            scw_cur_st=""
            sys_pid_starttime_ticks "$scw_worker_pid" 2>/dev/null || :
            scw_cur_st="$SYS_PID_STARTTIME_OUT"
            if [ -n "$scw_cur_st" ] && [ "$scw_cur_st" = "$scw_worker_st" ]; then
                scw_alive_count=$((scw_alive_count + 1))
            else
                rm -f "$scw_worker_file" 2>/dev/null
            fi
        else
            rm -f "$scw_worker_file" 2>/dev/null
        fi
    done

    if [ "$scw_alive_count" -ge "$scw_max_workers" ]; then
        log W "⚠️ [清理] Worker进程数: $scw_alive_count, 已达上限"
        # Req 8: 释放 Guard 锁
        lock_release_dir "$scw_guard_lock"
        return 1
    fi

    if [ "$scw_need_cleanup" = "true" ] && [ "$scw_now_uptime" -gt 0 ]; then
        io_atomic_write_str "$STATE_DIR/worker_cleanup.uptime" "$scw_now_uptime" 2>/dev/null
    fi

    # Req 8: 释放 Guard 锁
    lock_release_dir "$scw_guard_lock"
    return 0
}


# ============================================================================
# PART 2: 系统检测函数
# ============================================================================
sys_should_log_token_invalid() {
    _pkg="$1"
    case "$_pkg" in
        *.*) ;;
        *) return 1 ;;
    esac
    case "$_pkg" in
        *"="*|*"["*|*"]"*|*"/"*|*"\\"*|*":"*|*" "*)
            return 1
            ;;
    esac

    _win="${TOKEN_INVALID_LOG_WINDOW:-15}"; is_uint "$_win" || _win=15
    _gwin="${TOKEN_INVALID_LOG_GLOBAL_WINDOW:-5}"; is_uint "$_gwin" || _gwin=5
    sys_log_rate_check "$_pkg" "token.invalid" "token.invalid" "$_gwin" "$_win"
}
sys_should_log_token_write_fail() {
    _pkg="$1"
    validate_pkg_name "$_pkg" || return 1

    _win="${TOKEN_WRITE_FAIL_LOG_WINDOW:-30}"; is_uint "$_win" || _win=30
    _gwin="${TOKEN_WRITE_FAIL_LOG_GLOBAL_WINDOW:-10}"; is_uint "$_gwin" || _gwin=10
    sys_log_rate_check "$_pkg" "token.writefail" "token.writefail" "$_gwin" "$_win"
}
sys_pid_starttime_ticks() {
    _pst_pid="$1"
    SYS_PID_STARTTIME_OUT=""
    is_uint "$_pst_pid" || return 1
    [ -r "/proc/$_pst_pid/stat" ] || return 1
    _pst_line=""
    read -r _pst_line < "/proc/$_pst_pid/stat" 2>/dev/null || return 1
    _pst_rest="${_pst_line##*) }"
    set -f
    # shellcheck disable=SC2086
    set -- $_pst_rest
    set +f
    [ "$#" -ge 20 ] || return 1
    shift 19
    is_uint "${1:-}" || return 1
    SYS_PID_STARTTIME_OUT="$1"
    return 0
}
sys_trim_ws() {
    _v="$1"
    _v="${_v#"${_v%%[![:space:]]*}"}"
    _v="${_v%"${_v##*[![:space:]]}"}"
    SYS_TRIM_WS_OUT="$_v"
    return 0
}
sys_read_uint_file() {
    _ruf_path="$1"
    _ruf_def="$2"
    SYS_READ_UINT_FILE_OUT="$_ruf_def"
    read -r _ruf_v < "$_ruf_path" 2>/dev/null || _ruf_v=""
    _ruf_v="${_ruf_v%%[!0-9]*}"
    case "$_ruf_v" in
        ''|*[!0-9]*) ;;
        *) SYS_READ_UINT_FILE_OUT="$_ruf_v" ;;
    esac
    is_uint "$SYS_READ_UINT_FILE_OUT" || SYS_READ_UINT_FILE_OUT="0"
    return 0
}
sys_is_system_app_rc() {
    _sisar_pkg="$1"
    validate_pkg_name "$_sisar_pkg" || return 1
    # OPT-L01: 惰性检测关键应用
    sys_detect_key_apps_lazy
    if [ "$_sisar_pkg" = "$DETECTED_LAUNCHER" ] || \
       [ "$_sisar_pkg" = "$DETECTED_IME" ] || \
       [ "$_sisar_pkg" = "$DETECTED_DIALER" ]; then
        return 0
    fi
    sys_is_recents_app_rc "$_sisar_pkg" && return 0
    return 1
}
sys_pkg_has_freeze_marker() {
    _phfm_pkg="$1"
    validate_pkg_name "$_phfm_pkg" || return 1
    # 冻结标记：PID 缓存文件（CACHE_DIR/$pkg）或冻结方法文件（.method）
    # 注：.unfreeze.backoff 已从判据中移除（该文件当前无写入路径，会产生假阳性）
    [ -f "$CACHE_DIR/$_phfm_pkg" ] || \
    [ -f "$CACHE_DIR/$_phfm_pkg.method" ]
}
sys_check_cached_pids_alive() {
    _scpa_cache_file="$1"
    _scpa_all_frozen="true"
    _scpa_has_live="false"

    [ -f "$_scpa_cache_file" ] || return 1

    while read -r _scpa_line; do
        sys_pid_start_parse "$_scpa_line"
        _scpa_pid="$_ps_pid"
        [ -n "$_scpa_pid" ] || continue

        if [ -d "/proc/$_scpa_pid" ]; then
            _scpa_has_live="true"
            # 检查进程是否处于冻结态：
            # Photon 在 do_cgroup 和 do_signal 两条路径均写入 oom_score_adj=600
            # 解冻时由 mod_freezer__oom_adj_promote_active 重置为活跃值
            # 因此 oom_score_adj=600 是冻结态的唯一一致判据
            _scpa_oom=""
            [ -r "/proc/$_scpa_pid/oom_score_adj" ] && \
                read -r _scpa_oom < "/proc/$_scpa_pid/oom_score_adj" 2>/dev/null
            if [ "$_scpa_oom" != "${OOM_ADJ_FROZEN:-600}" ]; then
                _scpa_all_frozen="false"
            fi
        fi
    done < "$_scpa_cache_file"

    # 返回条件：有存活 PID 且全部处于冻结状态（SIGSTOP 或 cgroup.freeze）
    [ "$_scpa_has_live" = "true" ] && [ "$_scpa_all_frozen" = "true" ] && return 0
    return 1
}
sys_pkg_unfreeze_next_uptime_read() {
    _punr_pkg="$1"
    SYS_PKG_UNFREEZE_NEXT_UPTIME_OUT="0"
    validate_pkg_name "$_punr_pkg" || return 1
    _punr_file="$STATE_DIR/$_punr_pkg.unfreeze.next_uptime"
    if [ -f "$_punr_file" ]; then
        sys_read_uint_file "$_punr_file" "0"
        SYS_PKG_UNFREEZE_NEXT_UPTIME_OUT="$SYS_READ_UINT_FILE_OUT"
    fi
    is_uint "$SYS_PKG_UNFREEZE_NEXT_UPTIME_OUT" || SYS_PKG_UNFREEZE_NEXT_UPTIME_OUT="0"
    return 0
}
sys_pkg_unfreeze_force_throttle_ok() {
    _puft_pkg="$1"
    _puft_now="$2"
    _puft_min="$3"
    validate_pkg_name "$_puft_pkg" || return 1
    is_uint "$_puft_now" || _puft_now=0
    is_uint "$_puft_min" || _puft_min=0

    SYS_PKG_UNFREEZE_FORCE_LAST_UPTIME_OUT="0"
    _puft_last_file="$STATE_DIR/$_puft_pkg.unfreeze.force.last_uptime"
    if [ -f "$_puft_last_file" ]; then
        sys_read_uint_file "$_puft_last_file" "0"
        SYS_PKG_UNFREEZE_FORCE_LAST_UPTIME_OUT="$SYS_READ_UINT_FILE_OUT"
    fi
    is_uint "$SYS_PKG_UNFREEZE_FORCE_LAST_UPTIME_OUT" || SYS_PKG_UNFREEZE_FORCE_LAST_UPTIME_OUT=0

    if [ "$_puft_min" -gt 0 ] && [ "$_puft_now" -gt 0 ] && [ "$SYS_PKG_UNFREEZE_FORCE_LAST_UPTIME_OUT" -gt 0 ]; then
        if [ $(( _puft_now - SYS_PKG_UNFREEZE_FORCE_LAST_UPTIME_OUT )) -lt "$_puft_min" ]; then
            return 1
        fi
    fi
    return 0
}
sys_pkg_unfreeze_force_throttle_mark() {
    _puftm_pkg="$1"
    _puftm_now="$2"
    validate_pkg_name "$_puftm_pkg" || return 1
    is_uint "$_puftm_now" || _puftm_now=0
    [ "$_puftm_now" -gt 0 ] || return 1
    io_atomic_write_quiet "$STATE_DIR/$_puftm_pkg.unfreeze.force.last_uptime" "$_puftm_now"
    return 0
}
sys_should_log_unfreeze_obs() {
    _slo_reason="$1"
    _slo_pkg="$2"
    _slo_win="$3"
    _slo_gwin="$4"
    validate_pkg_name "$_slo_pkg" || return 1
    is_uint "$_slo_win" || _slo_win=10
    is_uint "$_slo_gwin" || _slo_gwin=2
    sys_log_rate_check "$_slo_pkg" "unfreeze.obs.$_slo_reason" "unfreeze.obs.$_slo_reason" "$_slo_gwin" "$_slo_win"
}
sys_pkg_token_write() {
    _ptw_pkg="$1"
    validate_pkg_name "$_ptw_pkg" || return 1
    SYS_PKG_TOKEN_WRITE_OUT=""
    sys_new_token_update || return 1
    SYS_PKG_TOKEN_WRITE_OUT="$SYS_NEW_TOKEN_OUT"
    if ! io_atomic_write_str "$STATE_DIR/$_ptw_pkg.token" "$SYS_PKG_TOKEN_WRITE_OUT" 2>/dev/null; then
        SYS_PKG_TOKEN_WRITE_OUT=""
        return 1
    fi
    return 0
}
sys_persist_tools_cache() {
    [ -n "$STATE_DIR" ] || return 1
    _ptc_file="$STATE_DIR/tools.cache"
    _ptc_payload="has_cmd_bin=$HAS_CMD_BIN
has_pm_bin=$HAS_PM_BIN
has_settings_bin=$HAS_SETTINGS_BIN
has_dumpsys_bin=$HAS_DUMPSYS_BIN
has_renice=$HAS_RENICE
has_am_bin=$HAS_AM_BIN
has_timeout=$HAS_TIMEOUT
has_stat_c=$HAS_STAT_C
has_pgrep_u=$HAS_PGREP_U
cmd_bin=${CMD_BIN:-}"
    io_atomic_write_str "$_ptc_file" "$_ptc_payload" >/dev/null 2>&1 || return 1
    return 0
}
sys_load_tools_cache() {
    [ -n "$STATE_DIR" ] || return 1
    _ltc_file="$STATE_DIR/tools.cache"
    [ -r "$_ltc_file" ] || return 1

    _ltc_kv_found=0
    while IFS='=' read -r _ltc_k _ltc_v; do
        case "$_ltc_k" in
            has_cmd_bin) HAS_CMD_BIN="$_ltc_v"; _ltc_kv_found=$((_ltc_kv_found + 1)) ;;
            has_pm_bin) HAS_PM_BIN="$_ltc_v"; _ltc_kv_found=$((_ltc_kv_found + 1)) ;;
            has_settings_bin) HAS_SETTINGS_BIN="$_ltc_v"; _ltc_kv_found=$((_ltc_kv_found + 1)) ;;
            has_dumpsys_bin) HAS_DUMPSYS_BIN="$_ltc_v"; _ltc_kv_found=$((_ltc_kv_found + 1)) ;;
            has_renice) HAS_RENICE="$_ltc_v"; _ltc_kv_found=$((_ltc_kv_found + 1)) ;;
            has_am_bin) HAS_AM_BIN="$_ltc_v"; _ltc_kv_found=$((_ltc_kv_found + 1)) ;;
            has_timeout) HAS_TIMEOUT="$_ltc_v"; _ltc_kv_found=$((_ltc_kv_found + 1)) ;;
            has_stat_c) HAS_STAT_C="$_ltc_v"; _ltc_kv_found=$((_ltc_kv_found + 1)) ;;
            has_pgrep_u) HAS_PGREP_U="$_ltc_v"; _ltc_kv_found=$((_ltc_kv_found + 1)) ;;
            cmd_bin) CMD_BIN="$_ltc_v"; _ltc_kv_found=$((_ltc_kv_found + 1)) ;;
        esac
    done < "$_ltc_file"

    if [ "$_ltc_kv_found" -le 0 ]; then
        # Backward compatibility for old space-delimited cache format.
        read -r HAS_CMD_BIN HAS_PM_BIN HAS_SETTINGS_BIN HAS_DUMPSYS_BIN \
            HAS_RENICE HAS_AM_BIN HAS_TIMEOUT HAS_STAT_C HAS_PGREP_U \
            CMD_BIN < "$_ltc_file" 2>/dev/null || return 1
    fi

    # 验证缓存有效性
    case "$HAS_CMD_BIN" in
        true|false) ;;
        *) return 1 ;;
    esac
    case "$HAS_PM_BIN" in true|false) ;; *) return 1 ;; esac
    case "$HAS_SETTINGS_BIN" in true|false) ;; *) return 1 ;; esac
    case "$HAS_DUMPSYS_BIN" in true|false) ;; *) return 1 ;; esac
    case "$HAS_RENICE" in true|false) ;; *) return 1 ;; esac
    case "$HAS_AM_BIN" in true|false) ;; *) return 1 ;; esac
    case "$HAS_TIMEOUT" in true|false) ;; *) return 1 ;; esac
    case "$HAS_STAT_C" in true|false) ;; *) return 1 ;; esac
    case "$HAS_PGREP_U" in true|false) ;; *) return 1 ;; esac
    if [ "$HAS_CMD_BIN" = "true" ]; then
        if [ -z "$CMD_BIN" ]; then
            return 1
        fi
        case "$CMD_BIN" in
            cmd|/system/bin/cmd) ;;
            *) return 1 ;;
        esac
    else
        CMD_BIN=""
    fi
    return 0
}
sys_detect_tools_once() {
    [ "$TOOLS_DETECTED" = "true" ] && return 0

    # OPT-L03: 尝试从缓存加载，节省 command -v 检查
    if sys_load_tools_cache; then
        TOOLS_DETECTED="true"
        return 0
    fi

    TOOLS_DETECTED="true"

    if [ -x "/system/bin/cmd" ]; then
        HAS_CMD_BIN="true"
        CMD_BIN="cmd"
    else
        HAS_CMD_BIN="false"
        CMD_BIN=""
    fi

    if [ -x "/system/bin/pm" ]; then
        HAS_PM_BIN="true"
    else
        HAS_PM_BIN="false"
    fi

    if [ -x "/system/bin/settings" ]; then
        HAS_SETTINGS_BIN="true"
    else
        HAS_SETTINGS_BIN="false"
    fi

    if [ -x "/system/bin/dumpsys" ]; then
        HAS_DUMPSYS_BIN="true"
    else
        HAS_DUMPSYS_BIN="false"
    fi

    if command -v renice >/dev/null 2>&1; then
        HAS_RENICE="true"
    else
        HAS_RENICE="false"
    fi

    if [ -x "/system/bin/am" ] || command -v am >/dev/null 2>&1; then
        HAS_AM_BIN="true"
    else
        HAS_AM_BIN="false"
    fi

    if command -v timeout >/dev/null 2>&1; then
        HAS_TIMEOUT="true"
    else
        HAS_TIMEOUT="false"
    fi

    HAS_STAT_C="false"
    if command -v stat >/dev/null 2>&1; then
        if stat -c %u / >/dev/null 2>&1; then
            HAS_STAT_C="true"
        fi
    fi

    HAS_PGREP_U="false"
    if command -v pgrep >/dev/null 2>&1; then
        pgrep -u 0 >/dev/null 2>&1
        case "$?" in
            0|1) HAS_PGREP_U="true" ;;
        esac
    fi

    HAS_PS_O="false"
    if ps -A -o UID,PID >/dev/null 2>&1; then
        HAS_PS_O="true"
    elif ps -o UID,PID >/dev/null 2>&1; then
        HAS_PS_O="true"
    fi

    # OPT-L03: 写入缓存供后续 Worker 使用
    sys_persist_tools_cache

    return 0
}
sys_persist_device_info() {
    _spdi_cache_file="$STATE_DIR/device.info"
    _spdi_payload="sdk=$ANDROID_SDK
manufacturer=$DEVICE_MANUFACTURER
model=$DEVICE_MODEL
android=$ANDROID_VERSION"
    io_atomic_write_str "$_spdi_cache_file" "$_spdi_payload" >/dev/null 2>&1 || return 1
    return 0
}
sys_load_device_info() {
    _sldi_cache_file="$STATE_DIR/device.info"
    [ -r "$_sldi_cache_file" ] || return 1

    _sldi_kv_found=0
    while IFS='=' read -r _sldi_k _sldi_v; do
        case "$_sldi_k" in
            sdk) ANDROID_SDK="$_sldi_v"; _sldi_kv_found=$((_sldi_kv_found + 1)) ;;
            manufacturer) DEVICE_MANUFACTURER="$_sldi_v"; _sldi_kv_found=$((_sldi_kv_found + 1)) ;;
            model) DEVICE_MODEL="$_sldi_v"; _sldi_kv_found=$((_sldi_kv_found + 1)) ;;
            android) ANDROID_VERSION="$_sldi_v"; _sldi_kv_found=$((_sldi_kv_found + 1)) ;;
        esac
    done < "$_sldi_cache_file"

    if [ "$_sldi_kv_found" -le 0 ]; then
        # Backward compatibility for old space-delimited cache format.
        read -r ANDROID_SDK DEVICE_MANUFACTURER DEVICE_MODEL ANDROID_VERSION < "$_sldi_cache_file"
    fi

    # Validate at least one field is non-empty.
    [ -n "$ANDROID_SDK" ] || [ -n "$DEVICE_MANUFACTURER" ] || [ -n "$DEVICE_MODEL" ] || [ -n "$ANDROID_VERSION" ] || return 1
    return 0
}
sys_cache_device_info_from_file() {
    _scdf_build_prop="/system/build.prop"
    [ -r "$_scdf_build_prop" ] || return 1
    _scdf_found=0
    while IFS='=' read -r _scdf_key _scdf_value; do
        case "$_scdf_key" in
            ro.build.version.sdk) ANDROID_SDK="$_scdf_value"; _scdf_found=$((_scdf_found + 1)) ;;
            ro.product.manufacturer) DEVICE_MANUFACTURER="$_scdf_value"; _scdf_found=$((_scdf_found + 1)) ;;
            ro.product.model) DEVICE_MODEL="$_scdf_value"; _scdf_found=$((_scdf_found + 1)) ;;
            ro.build.version.release) ANDROID_VERSION="$_scdf_value"; _scdf_found=$((_scdf_found + 1)) ;;
        esac
        # 提前退出：找到所有 4 个字段后停止
        [ "$_scdf_found" -ge 4 ] && break
    done < "$_scdf_build_prop"
    # 至少找到 1 个字段才算成功
    [ "$_scdf_found" -gt 0 ] && return 0
    return 1
}
sys_cache_device_info() {
    [ "$DEVICE_INFO_CACHED" = "true" ] && return 0
    DEVICE_INFO_CACHED="true"
    # OPT-L02: 优先从持久化缓存加载
    if sys_load_device_info; then
        return 0
    fi
    # OPT-F01: 优先从文件读取，失败时回退到 getprop
    if sys_cache_device_info_from_file; then
        # 文件读取成功，检查是否有缺失字段并补充
        [ -z "$DEVICE_MANUFACTURER" ] && DEVICE_MANUFACTURER="$(getprop ro.product.manufacturer 2>/dev/null)"
        [ -z "$DEVICE_MODEL" ] && DEVICE_MODEL="$(getprop ro.product.model 2>/dev/null)"
        [ -z "$ANDROID_VERSION" ] && ANDROID_VERSION="$(getprop ro.build.version.release 2>/dev/null)"
        [ -z "$ANDROID_SDK" ] && ANDROID_SDK="$(getprop ro.build.version.sdk 2>/dev/null)"
    else
        # 回退到 getprop（兼容性保障）
        DEVICE_MANUFACTURER="$(getprop ro.product.manufacturer 2>/dev/null)"
        DEVICE_MODEL="$(getprop ro.product.model 2>/dev/null)"
        ANDROID_VERSION="$(getprop ro.build.version.release 2>/dev/null)"
        ANDROID_SDK="$(getprop ro.build.version.sdk 2>/dev/null)"
    fi
    # OPT-L02: 持久化设备信息供后续启动使用
    sys_persist_device_info
    return 0
}
sys_appops_restore_pkg() {
    _a_pkg="$1"
    [ -n "$_a_pkg" ] || return 0
    command -v cmd >/dev/null 2>&1 || return 0
    cmd appops set "$_a_pkg" RUN_IN_BACKGROUND allow >/dev/null 2>&1 || :
    cmd appops set "$_a_pkg" RUN_ANY_IN_BACKGROUND allow >/dev/null 2>&1 || :
    cmd appops set "$_a_pkg" WAKE_LOCK allow >/dev/null 2>&1 || :
    return 0
}
sys_path_uid() {
    _spu_path="$1"
    SYS_PATH_UID_OUT=""
    [ -n "$_spu_path" ] || return 1

    sys_detect_tools_once

    if [ "${HAS_STAT_C:-false}" = "true" ]; then
        _spu_u=""
        _spu_u="$(stat -c %u "$_spu_path" 2>/dev/null)" || _spu_u=""
        is_uint "$_spu_u" || _spu_u=""
        if [ -n "$_spu_u" ]; then
            SYS_PATH_UID_OUT="$_spu_u"
            return 0
        fi
    fi

    _spu_line=""
    _spu_line="$(ls -nd "$_spu_path" 2>/dev/null)" || _spu_line=""
    [ -n "$_spu_line" ] || return 1
    _spu_had_f=0
    case "$-" in
        *f*) _spu_had_f=1 ;;
    esac
    set -f
    # shellcheck disable=SC2086
    set -- $_spu_line
    [ "$_spu_had_f" -eq 0 ] && set +f
    _spu_u="${3:-}"
    is_uint "$_spu_u" || return 1
    SYS_PATH_UID_OUT="$_spu_u"
    return 0
}
sys_file_mtime_s() {
    _sfm_path="$1"
    SYS_FILE_MTIME_OUT=""
    [ -n "$_sfm_path" ] || return 1

    sys_detect_tools_once
    [ "${HAS_STAT_C:-false}" = "true" ] || return 1

    _sfm_t=""
    _sfm_t="$(stat -c %Y "$_sfm_path" 2>/dev/null)" || _sfm_t=""
    is_uint "$_sfm_t" || return 1
    SYS_FILE_MTIME_OUT="$_sfm_t"
    return 0
}
sys_file_size_bytes() {
    _sfs_path="$1"
    SYS_FILE_SIZE_OUT=""
    [ -n "$_sfs_path" ] || return 1

    sys_detect_tools_once

    if [ "${HAS_STAT_C:-false}" = "true" ]; then
        _sfs_sz=""
        _sfs_sz="$(stat -c %s "$_sfs_path" 2>/dev/null)" || _sfs_sz=""
        is_uint "$_sfs_sz" || _sfs_sz=""
        if [ -n "$_sfs_sz" ]; then
            SYS_FILE_SIZE_OUT="$_sfs_sz"
            return 0
        fi
    fi

    _sfs_line=""
    _sfs_line="$(ls -ln "$_sfs_path" 2>/dev/null)" || _sfs_line=""
    [ -n "$_sfs_line" ] || return 1
    _sfs_had_f=0
    case "$-" in
        *f*) _sfs_had_f=1 ;;
    esac
    set -f
    # shellcheck disable=SC2086
    set -- $_sfs_line
    [ "$_sfs_had_f" -eq 0 ] && set +f
    _sfs_sz="${5:-}"
    is_uint "$_sfs_sz" || return 1
    SYS_FILE_SIZE_OUT="$_sfs_sz"
    return 0
}
sys_resolve_packagename_from_output() {
    _out="$1"
    SYS_RESOLVE_PKG_OUT=""
    case "$_out" in
        *packageName=*)
            _pkg="${_out#*packageName=}"
            _pkg="${_pkg%%[[:space:]]*}"
            sys_trim_ws "$_pkg"
            _pkg="$SYS_TRIM_WS_OUT"
            [ -n "$_pkg" ] || return 1
            SYS_RESOLVE_PKG_OUT="$_pkg"
            return 0
            ;;
    esac
    return 1
}
sys_detect_charge_state() {
    SYS_CHARGE_STATE_OUT="false"

    for _cs_ps in /sys/class/power_supply/*; do
        [ -d "$_cs_ps" ] || continue

        if [ -r "$_cs_ps/online" ]; then
            _cs_v=""
            read -r _cs_v < "$_cs_ps/online" 2>/dev/null || _cs_v=""
            case "$_cs_v" in
                ''|0) ;;
                *) SYS_CHARGE_STATE_OUT="true"; return 0 ;;
            esac
        fi

        if [ -r "$_cs_ps/status" ]; then
            _cs_v=""
            read -r _cs_v < "$_cs_ps/status" 2>/dev/null || _cs_v=""
            case "$_cs_v" in
                Charging|Full) SYS_CHARGE_STATE_OUT="true"; return 0 ;;
            esac
        fi
    done

    sys_detect_tools_once
    if [ "${HAS_DUMPSYS_BIN:-false}" = "true" ]; then
        _cs_out="$(sys_dumpsys_safe 2 battery 2>/dev/null)"
        case "$_cs_out" in
            *"powered: true"*) SYS_CHARGE_STATE_OUT="true" ;;
        esac
    fi
    return 0
}
sys_battery_status_desc() {
    _bsd_code="$1"
    SYS_BATT_STATUS_DESC_OUT="Unknown"
    case "$_bsd_code" in
        1) SYS_BATT_STATUS_DESC_OUT="Unknown" ;;
        2) SYS_BATT_STATUS_DESC_OUT="Charging" ;;
        3) SYS_BATT_STATUS_DESC_OUT="Discharging" ;;
        4) SYS_BATT_STATUS_DESC_OUT="Not charging" ;;
        5) SYS_BATT_STATUS_DESC_OUT="Full" ;;
    esac
    return 0
}
sys_battery_parse_dumpsys() {
    _bpd_out="$1"
    SYS_BATT_LEVEL_OUT=""
    SYS_BATT_SCALE_OUT=""
    SYS_BATT_STATUS_CODE_OUT=""
    SYS_BATT_PLUGGED_OUT=""
    SYS_BATT_POWERED_OUT=""
    SYS_BATT_TEMP_C10_OUT=""
    SYS_BATT_VOLT_MV_OUT=""
    SYS_BATT_AC_POWERED_OUT=""
    SYS_BATT_USB_POWERED_OUT=""
    SYS_BATT_WLS_POWERED_OUT=""

    case "$_bpd_out" in
        *"powered: true"*) SYS_BATT_POWERED_OUT="true" ;;
        *"powered: false"*) SYS_BATT_POWERED_OUT="false" ;;
    esac

    _bpd_ifs_old="$IFS"
    IFS='
'
    _bpd_found=0  # OPT-A04: 必需字段计数器
    for _bpd_line in $_bpd_out; do
        case "$_bpd_line" in
            *"level:"*)
                _bpd_v="${_bpd_line#*level:}"
                sys_ws_first_token "$_bpd_v"
                _bpd_v="${SYS_WS_FIRST_TOKEN_OUT:-}"
                case "$_bpd_v" in
                    ''|*[!0-9]*) ;;
                    *) SYS_BATT_LEVEL_OUT="$_bpd_v"; _bpd_found=$((_bpd_found + 1)) ;;
                esac
                ;;
            *"scale:"*)
                _bpd_v="${_bpd_line#*scale:}"
                sys_ws_first_token "$_bpd_v"
                _bpd_v="${SYS_WS_FIRST_TOKEN_OUT:-}"
                case "$_bpd_v" in
                    ''|*[!0-9]*) ;;
                    *) SYS_BATT_SCALE_OUT="$_bpd_v" ;;
                esac
                ;;
            *"status:"*)
                _bpd_v="${_bpd_line#*status:}"
                sys_ws_first_token "$_bpd_v"
                _bpd_v="${SYS_WS_FIRST_TOKEN_OUT:-}"
                case "$_bpd_v" in
                    ''|*[!0-9]*) ;;
                    *) SYS_BATT_STATUS_CODE_OUT="$_bpd_v"; _bpd_found=$((_bpd_found + 1)) ;;
                esac
                ;;
            *"plugged:"*)
                _bpd_v="${_bpd_line#*plugged:}"
                sys_ws_first_token "$_bpd_v"
                _bpd_v="${SYS_WS_FIRST_TOKEN_OUT:-}"
                case "$_bpd_v" in
                    ''|*[!0-9]*) ;;
                    *) SYS_BATT_PLUGGED_OUT="$_bpd_v"; _bpd_found=$((_bpd_found + 1)) ;;
                esac
                ;;
            *"temperature:"*)
                _bpd_v="${_bpd_line#*temperature:}"
                sys_ws_first_token "$_bpd_v"
                _bpd_v="${SYS_WS_FIRST_TOKEN_OUT:-}"
                case "$_bpd_v" in
                    ''|*[!0-9]*) ;;
                    *) SYS_BATT_TEMP_C10_OUT="$_bpd_v"; _bpd_found=$((_bpd_found + 1)) ;;
                esac
                ;;
            *"voltage:"*)
                _bpd_v="${_bpd_line#*voltage:}"
                sys_ws_first_token "$_bpd_v"
                _bpd_v="${SYS_WS_FIRST_TOKEN_OUT:-}"
                case "$_bpd_v" in
                    ''|*[!0-9]*) ;;
                    *) SYS_BATT_VOLT_MV_OUT="$_bpd_v" ;;
                esac
                ;;
            *"AC powered:"*)
                _bpd_v="${_bpd_line#*AC powered:}"
                sys_ws_first_token "$_bpd_v"
                _bpd_v="${SYS_WS_FIRST_TOKEN_OUT:-}"
                case "$_bpd_v" in
                    true|false) SYS_BATT_AC_POWERED_OUT="$_bpd_v" ;;
                esac
                ;;
            *"USB powered:"*)
                _bpd_v="${_bpd_line#*USB powered:}"
                sys_ws_first_token "$_bpd_v"
                _bpd_v="${SYS_WS_FIRST_TOKEN_OUT:-}"
                case "$_bpd_v" in
                    true|false) SYS_BATT_USB_POWERED_OUT="$_bpd_v" ;;
                esac
                ;;
            *"Wireless powered:"*)
                _bpd_v="${_bpd_line#*Wireless powered:}"
                sys_ws_first_token "$_bpd_v"
                _bpd_v="${SYS_WS_FIRST_TOKEN_OUT:-}"
                case "$_bpd_v" in
                    true|false) SYS_BATT_WLS_POWERED_OUT="$_bpd_v" ;;
                esac
                ;;
        esac
        # OPT-A04: 找到所有 4 个必需字段后提前退出
        [ "$_bpd_found" -ge 4 ] && break
    done
    IFS="$_bpd_ifs_old"

    if [ -n "$SYS_BATT_LEVEL_OUT" ] && [ -n "$SYS_BATT_SCALE_OUT" ]; then
        case "$SYS_BATT_SCALE_OUT" in
            ''|0|*[!0-9]*) ;;
            *)
                if [ "$SYS_BATT_SCALE_OUT" -ne 100 ]; then
                    SYS_BATT_LEVEL_OUT=$((SYS_BATT_LEVEL_OUT * 100 / SYS_BATT_SCALE_OUT))
                fi
                ;;
        esac
    fi

    sys_battery_status_desc "${SYS_BATT_STATUS_CODE_OUT:-}"
    return 0
}
sys_batt_cache_load() {
    _bcl_key="${1:-default}"
    SYS_BATT_CACHE_UPTIME_OUT=0
    SYS_BATT_CACHE_MODE_OUT=""
    SYS_BATT_CACHE_LEVEL_OUT=""
    SYS_BATT_CACHE_POWERED_OUT=""
    SYS_BATT_CACHE_STATUS_OUT=""
    SYS_BATT_CACHE_STR_OUT=""

    # 如果请求的场景与当前内存缓存匹配，直接返回
    if [ "$BATT_CACHE_SCENE" = "$_bcl_key" ]; then
        SYS_BATT_CACHE_UPTIME_OUT="$BATT_CACHE_UPTIME"
        SYS_BATT_CACHE_MODE_OUT="$BATT_CACHE_MODE"
        SYS_BATT_CACHE_LEVEL_OUT="$BATT_CACHE_LEVEL"
        SYS_BATT_CACHE_POWERED_OUT="$BATT_CACHE_POWERED"
        SYS_BATT_CACHE_STATUS_OUT="$BATT_CACHE_STATUS"
        SYS_BATT_CACHE_STR_OUT="$BATT_CACHE_STR"
        return 0
    fi

    # 尝试从文件系统加载其他场景的缓存
    _bcl_cache_file="$STATE_DIR/batt_cache.$_bcl_key"
    if [ -r "$_bcl_cache_file" ]; then
        # 格式: uptime|mode|level|powered|status|str
        _bcl_line=""
        read -r _bcl_line < "$_bcl_cache_file" 2>/dev/null || :
        if [ -n "$_bcl_line" ]; then
            # 使用 IFS='|' 分割字段
            _bcl_old_ifs="$IFS"
            IFS='|'
            # shellcheck disable=SC2086
            set -- $_bcl_line
            IFS="$_bcl_old_ifs"
            SYS_BATT_CACHE_UPTIME_OUT="${1:-0}"
            SYS_BATT_CACHE_MODE_OUT="${2:-}"
            SYS_BATT_CACHE_LEVEL_OUT="${3:-}"
            SYS_BATT_CACHE_POWERED_OUT="${4:-}"
            SYS_BATT_CACHE_STATUS_OUT="${5:-}"
            SYS_BATT_CACHE_STR_OUT="${6:-}"
        fi
    fi
    return 0
}
sys_batt_cache_store() {
    _bcs_key="${1:-default}"
    _bcs_uptime="${2:-0}"
    _bcs_mode="${3:-}"
    _bcs_level="${4:-}"
    _bcs_powered="${5:-}"
    _bcs_status="${6:-}"
    _bcs_str="${7:-}"

    # 如果当前内存缓存是其他场景，先保存到文件
    if [ -n "$BATT_CACHE_SCENE" ] && [ "$BATT_CACHE_SCENE" != "$_bcs_key" ]; then
        _bcs_old_file="$STATE_DIR/batt_cache.$BATT_CACHE_SCENE"
        printf '%s|%s|%s|%s|%s|%s\n' "$BATT_CACHE_UPTIME" "$BATT_CACHE_MODE" "$BATT_CACHE_LEVEL" "$BATT_CACHE_POWERED" "$BATT_CACHE_STATUS" "$BATT_CACHE_STR" > "$_bcs_old_file" 2>/dev/null || :
    fi

    # 更新内存缓存
    BATT_CACHE_SCENE="$_bcs_key"
    BATT_CACHE_UPTIME="$_bcs_uptime"
    BATT_CACHE_MODE="$_bcs_mode"
    BATT_CACHE_LEVEL="$_bcs_level"
    BATT_CACHE_POWERED="$_bcs_powered"
    BATT_CACHE_STATUS="$_bcs_status"
    BATT_CACHE_STR="$_bcs_str"
    return 0
}
sys_battery_get_snapshot() {
    _bgs_mode="${1:-}"
    _bgs_key="${2:-default}"
    SYS_BATT_SNAPSHOT_LEVEL=""
    SYS_BATT_SNAPSHOT_POWERED=""
    SYS_BATT_SNAPSHOT_STATUS=""
    SYS_BATT_SNAPSHOT_STR=""

    _bgs_cache_on="false"
    _bgs_cache_win=0
    _bgs_cache_now=0
    if [ "${PHOTON_ROLE:-}" = "monitor" ]; then
        _bgs_cache_win="${OBS_EVENT_MIN_INTERVAL:-2}"
        is_uint "$_bgs_cache_win" || _bgs_cache_win=0
        if [ "$_bgs_cache_win" -gt 0 ]; then
            _bgs_cache_on="true"
            sys_now_uptime_s_update
            _bgs_cache_now="${SYS_NOW_UPTIME_S:-0}"
            is_uint "$_bgs_cache_now" || _bgs_cache_now=0
            is_uint "$BATT_CACHE_UPTIME" || BATT_CACHE_UPTIME=0

            case "$_bgs_key" in
                screen_off|screen_on|power_connected|power_disconnected) ;;
                *) _bgs_key="default" ;;
            esac

            sys_batt_cache_load "$_bgs_key"
            _bgs_c_uptime="$SYS_BATT_CACHE_UPTIME_OUT"
            _bgs_c_mode="$SYS_BATT_CACHE_MODE_OUT"
            _bgs_c_level="$SYS_BATT_CACHE_LEVEL_OUT"
            _bgs_c_powered="$SYS_BATT_CACHE_POWERED_OUT"
            _bgs_c_status="$SYS_BATT_CACHE_STATUS_OUT"
            _bgs_c_str="$SYS_BATT_CACHE_STR_OUT"

            is_uint "$_bgs_c_uptime" || _bgs_c_uptime=0

            if [ "$_bgs_cache_now" -gt 0 ] && [ "$_bgs_c_uptime" -gt 0 ] && \
               [ $(( _bgs_cache_now - _bgs_c_uptime )) -lt "$_bgs_cache_win" ] && \
               [ "$_bgs_c_mode" = "$_bgs_mode" ] && \
               [ -n "$_bgs_c_str" ]; then
                SYS_BATT_SNAPSHOT_LEVEL="$_bgs_c_level"
                SYS_BATT_SNAPSHOT_POWERED="$_bgs_c_powered"
                SYS_BATT_SNAPSHOT_STATUS="$_bgs_c_status"
                SYS_BATT_SNAPSHOT_STR="$_bgs_c_str"
                BATT_SNAPSHOT_CACHE_HIT=$(( BATT_SNAPSHOT_CACHE_HIT + 1 ))
                return 0
            fi
            BATT_SNAPSHOT_CACHE_MISS=$(( BATT_SNAPSHOT_CACHE_MISS + 1 ))
        fi
    fi

    sys_detect_tools_once
    _bgs_force_dumpsys="false"
    [ "$_bgs_mode" = "detailed" ] && _bgs_force_dumpsys="true"

    _bgs_level=""
    if [ "${HAS_CMD_BIN:-false}" = "true" ]; then
        _bgs_level="$("$CMD_BIN" battery get level 2>/dev/null)" || _bgs_level=""
        sys_ws_first_token "$_bgs_level"
        _bgs_level="${SYS_WS_FIRST_TOKEN_OUT:-}"
        case "$_bgs_level" in
            ''|*[!0-9]*) _bgs_level="" ;;
            *)
                if [ "$_bgs_level" -ge 0 ] && [ "$_bgs_level" -le 100 ]; then
                    SYS_BATT_SNAPSHOT_LEVEL="$_bgs_level"
                fi
                ;;
        esac
    fi

    if { [ "$_bgs_force_dumpsys" = "true" ] || [ -z "$SYS_BATT_SNAPSHOT_LEVEL" ]; } && \
       [ "${HAS_DUMPSYS_BIN:-false}" = "true" ]; then
        _bgs_out="$(dumpsys battery 2>/dev/null)" || _bgs_out=""
        if [ -n "$_bgs_out" ]; then
            sys_battery_parse_dumpsys "$_bgs_out"
            [ -n "${SYS_BATT_LEVEL_OUT:-}" ] && SYS_BATT_SNAPSHOT_LEVEL="${SYS_BATT_LEVEL_OUT:-}"
            SYS_BATT_SNAPSHOT_POWERED="${SYS_BATT_POWERED_OUT:-}"
            SYS_BATT_SNAPSHOT_STATUS="${SYS_BATT_STATUS_DESC_OUT:-}"
        fi
    fi

    if [ -n "$SYS_BATT_SNAPSHOT_LEVEL" ]; then
        _bgs_str="level=${SYS_BATT_SNAPSHOT_LEVEL}%"
    else
        _bgs_str="level=?"
    fi

    if [ -n "$SYS_BATT_SNAPSHOT_POWERED" ]; then
        _bgs_str="$_bgs_str | powered=$SYS_BATT_SNAPSHOT_POWERED"
    fi
    if [ -n "$SYS_BATT_SNAPSHOT_STATUS" ]; then
        _bgs_str="$_bgs_str | status=$SYS_BATT_SNAPSHOT_STATUS"
    fi
    if [ -n "${SYS_BATT_PLUGGED_OUT:-}" ]; then
        case "$SYS_BATT_PLUGGED_OUT" in
            ''|*[!0-9]*) ;;
            *) _bgs_str="$_bgs_str | plugged=$SYS_BATT_PLUGGED_OUT" ;;
        esac
    fi
    if [ "${SYS_BATT_AC_POWERED_OUT:-}" = "true" ] || \
       [ "${SYS_BATT_USB_POWERED_OUT:-}" = "true" ] || \
       [ "${SYS_BATT_WLS_POWERED_OUT:-}" = "true" ]; then
        _bgs_src=""
        [ "${SYS_BATT_AC_POWERED_OUT:-}" = "true" ] && _bgs_src="${_bgs_src}${_bgs_src:+,}AC"
        [ "${SYS_BATT_USB_POWERED_OUT:-}" = "true" ] && _bgs_src="${_bgs_src}${_bgs_src:+,}USB"
        [ "${SYS_BATT_WLS_POWERED_OUT:-}" = "true" ] && _bgs_src="${_bgs_src}${_bgs_src:+,}WLS"
        [ -n "$_bgs_src" ] && _bgs_str="$_bgs_str | src=$_bgs_src"
    fi

    if [ -n "${SYS_BATT_TEMP_C10_OUT:-}" ]; then
        case "$SYS_BATT_TEMP_C10_OUT" in
            ''|*[!0-9]*) ;;
            *)
                _bgs_ti=$((SYS_BATT_TEMP_C10_OUT / 10))
                _bgs_td=$((SYS_BATT_TEMP_C10_OUT % 10))
                _bgs_str="$_bgs_str | temp=${_bgs_ti}.${_bgs_td}C"
                ;;
        esac
    fi
    if [ -n "${SYS_BATT_VOLT_MV_OUT:-}" ]; then
        case "$SYS_BATT_VOLT_MV_OUT" in
            ''|*[!0-9]*) ;;
            *) _bgs_str="$_bgs_str | volt=${SYS_BATT_VOLT_MV_OUT}mV" ;;
        esac
    fi

    SYS_BATT_SNAPSHOT_STR="$_bgs_str"

    if [ "$_bgs_cache_on" = "true" ] && [ "$_bgs_cache_now" -gt 0 ]; then
        sys_batt_cache_store "$_bgs_key" "$_bgs_cache_now" "$_bgs_mode" "$SYS_BATT_SNAPSHOT_LEVEL" "$SYS_BATT_SNAPSHOT_POWERED" "$SYS_BATT_SNAPSHOT_STATUS" "$SYS_BATT_SNAPSHOT_STR"
    fi
    return 0
}
sys_mem_usage_summary() {
    SYS_MEM_SUMMARY_OUT=""
    _mus_total_kb=0
    _mus_avail_kb=0

    while read -r _mus_line; do
        case "$_mus_line" in
            MemTotal:*)
                _mus_v="${_mus_line#MemTotal:}"
                sys_ws_first_token "$_mus_v"
                _mus_v="${SYS_WS_FIRST_TOKEN_OUT:-}"
                case "$_mus_v" in
                    ''|*[!0-9]*) ;;
                    *) _mus_total_kb="$_mus_v" ;;
                esac
                ;;
            MemAvailable:*)
                _mus_v="${_mus_line#MemAvailable:}"
                sys_ws_first_token "$_mus_v"
                _mus_v="${SYS_WS_FIRST_TOKEN_OUT:-}"
                case "$_mus_v" in
                    ''|*[!0-9]*) ;;
                    *) _mus_avail_kb="$_mus_v" ;;
                esac
                ;;
        esac
        [ "$_mus_total_kb" -gt 0 ] && [ "$_mus_avail_kb" -gt 0 ] && break
    done < "/proc/meminfo"

    if [ "$_mus_total_kb" -gt 0 ]; then
        _mus_used_kb=$(( _mus_total_kb - _mus_avail_kb ))
        _mus_pct=$(( _mus_used_kb * 100 / _mus_total_kb ))
        _mus_avail_mb=$(( _mus_avail_kb / 1024 ))
        _mus_total_mb=$(( _mus_total_kb / 1024 ))
        SYS_MEM_SUMMARY_OUT="mem=${_mus_pct}%(${_mus_avail_mb}/${_mus_total_mb}MB)"
    fi
    return 0
}
sys_obs_event_allow() {
    _oea_tag="$1"
    _oea_win_override="${2:-}"
    SYS_OBS_EVENT_ALLOW_OUT="true"

    case "$_oea_tag" in
        screen|power|screen_off|screen_on|power_connected|power_disconnected|doze_exit) ;;
        *) SYS_OBS_EVENT_ALLOW_OUT="false"; return 0 ;;
    esac

    _oea_win="${OBS_EVENT_MIN_INTERVAL:-2}"
    is_uint "$_oea_win_override" && [ "$_oea_win_override" -ge 0 ] && _oea_win="$_oea_win_override"
    case "$_oea_win" in ''|*[!0-9]*) _oea_win=2 ;; esac
    [ "$_oea_win" -le 0 ] && return 0

    sys_now_uptime_s_update
    _oea_now="$SYS_NOW_UPTIME_S"
    is_uint "$_oea_now" || _oea_now=0

    _oea_file="$STATE_DIR/obs.${_oea_tag}.uptime"
    _oea_last=0
    [ -f "$_oea_file" ] && read -r _oea_last < "$_oea_file" 2>/dev/null || _oea_last=0
    is_uint "$_oea_last" || _oea_last=0

    if [ "$_oea_now" -gt 0 ] && [ "$_oea_last" -gt 0 ]; then
        if [ $(( _oea_now - _oea_last )) -lt "$_oea_win" ]; then
            SYS_OBS_EVENT_ALLOW_OUT="false"
            return 0
        fi
    fi

    if [ "$_oea_now" -gt 0 ]; then
        io_atomic_write_str "$_oea_file" "$_oea_now" 2>/dev/null || :
    fi
    return 0
}
sys_drop_caches_once() {
    sdc_tag="${1:-dropcache}"
    sdc_disable_file="$STATE_DIR/drop_caches.disabled"
    sdc_warn_file="$STATE_DIR/drop_caches.warned"
    sdc_now=0

    sys_now_uptime_s_update
    sdc_now="${SYS_NOW_UPTIME_S:-0}"
    is_uint "$sdc_now" || sdc_now=0

    if [ -f "$sdc_disable_file" ]; then
        return 1
    fi

    sync
    if echo 1 > /proc/sys/vm/drop_caches 2>/dev/null; then
        :
    else
        if [ "$sdc_now" -gt 0 ]; then
            io_atomic_write_str "$sdc_disable_file" "$sdc_now" 2>/dev/null || :
        fi
        if [ "${LOG_MODE:-NONE}" = "DEBUG" ]; then
            if [ ! -f "$sdc_warn_file" ]; then
                io_atomic_write_str "$sdc_warn_file" "$sdc_now" 2>/dev/null || :
                log W "⚠️ [内存] drop_caches 写入失败，已熔断(本次启动) | tag=$sdc_tag | node=/proc/sys/vm/drop_caches"
            fi
        fi
        return 1
    fi

    return 0
}
sys_cache_check() {
    _scc_file="$1"
    _scc_ttl="${2:-2}"
    SYS_CACHE_HIT="false"
    SYS_CACHE_VALUE="false"
    [ -f "$_scc_file" ] || return 0
    sys_now_uptime_s_update
    _scc_now="${SYS_NOW_UPTIME_S:-0}"
    case "$_scc_now" in ''|*[!0-9]*) _scc_now=0 ;; esac
    [ "$_scc_now" -gt 0 ] || return 0
    _scc_last=0; _scc_val="false"
    IFS=' ' read -r _scc_last _scc_val < "$_scc_file" 2>/dev/null || return 0
    case "$_scc_last" in ''|*[!0-9]*) return 0 ;; esac
    case "$_scc_val" in true|false) ;; *) _scc_val="false" ;; esac
    # 使用配置化 TTL 参数
    is_uint "$_scc_ttl" || _scc_ttl=2
    [ "$_scc_last" -gt 0 ] && [ $((_scc_now - _scc_last)) -lt "$_scc_ttl" ] || return 0
    SYS_CACHE_HIT="true"
    SYS_CACHE_VALUE="$_scc_val"
    return 0
}
sys_cache_write() {
    sys_now_uptime_s_update
    io_atomic_write_str "$1" "${SYS_NOW_UPTIME_S:-0} $2" 2>/dev/null || :
}
sys_pkg_hash() {
    _sph_pkg="$1"
    _sph_len=${#_sph_pkg}
    # 使用长度 + 多位置字符权重，避免循环内 Fork
    # 提取首字符、尾字符、中间字符（如果存在）
    _sph_first="${_sph_pkg%"${_sph_pkg#?}"}"
    _sph_last="${_sph_pkg#"${_sph_pkg%?}"}"
    # 中间位置字符（长度/2）
    _sph_mid_pos=$((_sph_len / 2))
    _sph_mid=""
    if [ "$_sph_mid_pos" -gt 0 ] && [ "$_sph_mid_pos" -lt "$_sph_len" ]; then
        _sph_tmp="$_sph_pkg"
        _sph_j=0
        while [ "$_sph_j" -lt "$_sph_mid_pos" ]; do
            _sph_tmp="${_sph_tmp#?}"
            _sph_j=$((_sph_j + 1))
        done
        _sph_mid="${_sph_tmp%"${_sph_tmp#?}"}"
    fi
    # 使用 case 获取字符权重（零 Fork）
    case "$_sph_first" in
        [a-f]) _sph_fw=1 ;; [g-l]) _sph_fw=2 ;; [m-r]) _sph_fw=3 ;;
        [s-z]) _sph_fw=4 ;; [0-4]) _sph_fw=5 ;; [5-9]) _sph_fw=6 ;;
        [._]) _sph_fw=7 ;; *) _sph_fw=8 ;;
    esac
    case "$_sph_last" in
        [a-f]) _sph_lw=1 ;; [g-l]) _sph_lw=2 ;; [m-r]) _sph_lw=3 ;;
        [s-z]) _sph_lw=4 ;; [0-4]) _sph_lw=5 ;; [5-9]) _sph_lw=6 ;;
        [._]) _sph_lw=7 ;; *) _sph_lw=8 ;;
    esac
    case "$_sph_mid" in
        [a-f]) _sph_mw=1 ;; [g-l]) _sph_mw=2 ;; [m-r]) _sph_mw=3 ;;
        [s-z]) _sph_mw=4 ;; [0-4]) _sph_mw=5 ;; [5-9]) _sph_mw=6 ;;
        [._]) _sph_mw=7 ;; *) _sph_mw=0 ;;
    esac
    # 组合哈希：长度*31 + 首字符*127 + 尾字符*17 + 中间字符*53
    SYS_PKG_HASH_OUT="h$(( (_sph_len * 31 + _sph_fw * 127 + _sph_lw * 17 + _sph_mw * 53) % 1000 ))"
}
sys_worker_guard_bucket() {
    _swgb_pkg="$1"
    _swgb_len=${#_swgb_pkg}
    # 简单哈希：长度 + 首字符权重 + 尾字符权重
    # 避免 printf Fork，使用纯字符串操作 + case 语句
    _swgb_first="${_swgb_pkg%"${_swgb_pkg#?}"}"
    _swgb_last="${_swgb_pkg#"${_swgb_pkg%?}"}"
    # 使用 case 获取字符权重（零 Fork）
    case "$_swgb_first" in
        [a-m]) _swgb_fw=1 ;; [n-z]) _swgb_fw=2 ;; [0-9]) _swgb_fw=3 ;; *) _swgb_fw=4 ;;
    esac
    case "$_swgb_last" in
        [a-m]) _swgb_lw=1 ;; [n-z]) _swgb_lw=2 ;; [0-9]) _swgb_lw=3 ;; *) _swgb_lw=4 ;;
    esac
    SYS_WORKER_GUARD_BUCKET_OUT=$(( (_swgb_len + _swgb_fw * 3 + _swgb_lw * 5) % 8 ))
}
sys_init_pkg_hash() {
    _siph_hash_base="$STATE_DIR/.hash"

    # 创建哈希目录
    mkdir -p "$_siph_hash_base.skip" "$_siph_hash_base.target" \
             "$_siph_hash_base.game" "$_siph_hash_base.recents" 2>/dev/null

    # 清理旧哈希（防止残留）
    rm -f "$_siph_hash_base.skip/"* "$_siph_hash_base.target/"* \
          "$_siph_hash_base.game/"* "$_siph_hash_base.recents/"* 2>/dev/null

    # M2-FIX: 使用 subshell 隔离 set -f（启动时调用一次，Fork 开销可接受）
    (
        set -f
        # 填充 SKIP_PKGS 哈希
        for _siph_pkg in $SKIP_PKGS; do
            validate_pkg_name "$_siph_pkg" || continue  # H1-FIX
            : > "$_siph_hash_base.skip/$_siph_pkg"
        done

        # 填充 TARGET_PKGS 哈希
        for _siph_pkg in $TARGET_PKGS; do
            validate_pkg_name "$_siph_pkg" || continue  # H1-FIX
            : > "$_siph_hash_base.target/$_siph_pkg"
        done

        # 填充 GAME_PKGS 哈希
        for _siph_pkg in $GAME_PKGS; do
            validate_pkg_name "$_siph_pkg" || continue  # H1-FIX
            : > "$_siph_hash_base.game/$_siph_pkg"
        done

        # 填充 RECENTS_PKGS 哈希
        for _siph_pkg in $RECENTS_PKGS; do
            validate_pkg_name "$_siph_pkg" || continue  # H1-FIX
            : > "$_siph_hash_base.recents/$_siph_pkg"
        done
    )
}
sys_is_in_hash() {
    [ -f "$STATE_DIR/.hash.$1/$2" ]
}
sys_init_users() {
    DETECTED_USERS="0"
    for user_dir in /data/user/*; do
        [ ! -d "$user_dir" ] && continue
        siu_uid_name="${user_dir##*/}"
        case "$siu_uid_name" in
            *[!0-9]*) ;;
            "0") ;;
            *) DETECTED_USERS="$DETECTED_USERS $siu_uid_name" ;;
        esac
    done
    sys_users_apply_scope
}
sys_users_apply_scope() {
    _scope="${UID_USER_SCOPE:-ALL}"
    _in="$DETECTED_USERS"
    _out=""

    case "$_scope" in
        OWNER)
            DETECTED_USERS="0"
            return 0
            ;;
        ALLOW)
            set -f
            for _u in ${UID_USER_ALLOW:-0}; do
                is_uint "$_u" || continue
                case " $_in " in
                    *" $_u "*) _out="${_out}${_out:+ }$_u" ;;
                esac
            done
            set +f
            [ -n "$_out" ] || _out="0"
            DETECTED_USERS="$_out"
            return 0
            ;;
        DENY)
            set -f
            for _u in $_in; do
                is_uint "$_u" || continue
                case " ${UID_USER_DENY:-} " in
                    *" $_u "*) continue ;;
                esac
                _out="${_out}${_out:+ }$_u"
            done
            set +f
            [ -n "$_out" ] || _out="0"
            DETECTED_USERS="$_out"
            return 0
            ;;
        *) return 0 ;;
    esac
}
sys_get_all_uids() {
    sgu_pkg="$1"
    # P0-2: 初始化输出变量，供调用方直接使用（避免命令替换 fork）
    SYS_GET_ALL_UIDS_OUT=""
    validate_pkg_name "$sgu_pkg" || return 0
    [ "${#sgu_pkg}" -gt 128 ] && return 0
    sgu_cache_file="$UID_CACHE_DIR/$sgu_pkg"

    if [ -f "$sgu_cache_file" ]; then
        sgu_cached_uids=""
        read -r sgu_cached_uids < "$sgu_cache_file" 2>/dev/null || sgu_cached_uids=""
        SYS_GET_ALL_UIDS_OUT="$sgu_cached_uids"
        # 注意：不使用 printf/echo 输出到 stdout。
        # 所有调用方均通过 SYS_GET_ALL_UIDS_OUT 读取结果。
        # monitor 进程的 stdout 被重定向到日志文件，任何裸 printf 都会污染日志格式。
        return
    fi

    sgu_uids=""
    sgu_base_uid=""
    if [ -r "/data/system/packages.list" ]; then
        set -f
        while IFS= read -r sgu_line; do
            case "$sgu_line" in
                "$sgu_pkg "*)
                    # shellcheck disable=SC2086
                    set -- $sgu_line
                    sgu_base_uid="${2:-}"
                    break
                    ;;
            esac
        done < "/data/system/packages.list"
        set +f
        is_uint "$sgu_base_uid" || sgu_base_uid=""
    fi

    if [ -n "$sgu_base_uid" ]; then
        for sgu_user in $DETECTED_USERS; do
            is_uint "$sgu_user" || continue
            if [ "$sgu_user" = "0" ]; then
                sgu_uids="${sgu_uids}${sgu_uids:+ }$sgu_base_uid"
            else
                sgu_uids="${sgu_uids}${sgu_uids:+ }$((sgu_user * 100000 + sgu_base_uid))"
            fi
        done
    fi

    if [ -z "$sgu_uids" ]; then
        if [ -d "/data/data/$sgu_pkg" ]; then
            sgu_u=""
            # OPT-UID: 优先直接使用 stat -c %u (User 0)
            if [ "${HAS_STAT_C:-false}" = "true" ]; then
                 sgu_u="$(stat -c %u "/data/data/$sgu_pkg" 2>/dev/null)" || sgu_u=""
            fi
            # 回退到标准封装
            if [ -z "$sgu_u" ]; then
                sys_path_uid "/data/data/$sgu_pkg" && sgu_u="$SYS_PATH_UID_OUT"
            fi
            [ -n "$sgu_u" ] && sgu_uids="$sgu_u"
        fi

        for sgu_user in $DETECTED_USERS; do
            [ "$sgu_user" = "0" ] && continue
            sgu_path="/data/user/$sgu_user/$sgu_pkg"
            if [ -d "$sgu_path" ]; then
                sgu_u=""
                sys_path_uid "$sgu_path" && sgu_u="$SYS_PATH_UID_OUT"
                if [ -n "$sgu_u" ]; then
                    case " $sgu_uids " in
                        *" $sgu_u "*) ;;
                        *) sgu_uids="$sgu_uids $sgu_u" ;;
                    esac
                fi
            fi
        done
    fi

    if [ -n "$sgu_uids" ]; then
        io_atomic_write_str "$sgu_cache_file" "${sgu_uids# }" 2>/dev/null
        SYS_GET_ALL_UIDS_OUT="${sgu_uids# }"
        # 注意：不使用 printf/echo 输出到 stdout，避免污染 monitor 日志。
        # 调用方请读取 SYS_GET_ALL_UIDS_OUT 获取 UID 列表。
    fi
}
sys_parse_uid_str() {
    # 兼容 ps -o UID 输出：可能是 "u0_a123" 或纯数字 "10123"
    # 以及常见系统用户别名
    _spus_in="$1"
    SYS_PARSE_UID_OUT=""
    case "$_spus_in" in
        u*_a*)
            # 解析 uX_aY -> X * 100000 + 10000 + Y
            _spus_u="${_spus_in%%_a*}"
            _spus_u="${_spus_u#u}"
            _spus_a="${_spus_in##*_a}"
            if is_uint "$_spus_u" && is_uint "$_spus_a"; then
                SYS_PARSE_UID_OUT=$(( _spus_u * 100000 + 10000 + _spus_a ))
                return 0
            fi
            return 1
            ;;
        u*_i*)
            # 解析 uX_iY -> X * 100000 + 99000 + Y (Isolated)
            _spus_u="${_spus_in%%_i*}"
            _spus_u="${_spus_u#u}"
            _spus_i="${_spus_in##*_i}"
            if is_uint "$_spus_u" && is_uint "$_spus_i"; then
                SYS_PARSE_UID_OUT=$(( _spus_u * 100000 + 99000 + _spus_i ))
                return 0
            fi
            return 1
            ;;
        root) SYS_PARSE_UID_OUT=0; return 0 ;;
        system) SYS_PARSE_UID_OUT=1000; return 0 ;;
        radio) SYS_PARSE_UID_OUT=1001; return 0 ;;
        bluetooth) SYS_PARSE_UID_OUT=1002; return 0 ;;
        graphics) SYS_PARSE_UID_OUT=1003; return 0 ;;
        input) SYS_PARSE_UID_OUT=1004; return 0 ;;
        audio) SYS_PARSE_UID_OUT=1005; return 0 ;;
        camera) SYS_PARSE_UID_OUT=1006; return 0 ;;
        log) SYS_PARSE_UID_OUT=1007; return 0 ;;
        compass) SYS_PARSE_UID_OUT=1008; return 0 ;;
        mount) SYS_PARSE_UID_OUT=1009; return 0 ;;
        wifi) SYS_PARSE_UID_OUT=1010; return 0 ;;
        adb) SYS_PARSE_UID_OUT=2000; return 0 ;;
        shell) SYS_PARSE_UID_OUT=2000; return 0 ;;
        *[!0-9]*) return 1 ;; # 其他非数字格式暂不处理
        *)
            SYS_PARSE_UID_OUT="$_spus_in"
            return 0
            ;;
    esac
}
sys_get_pids_update() {
    sgp_target_uids="$1"
    sgp_iso_pkg="${2:-}"  # OPT-A03: 可选包名参数
    SYS_GET_PIDS_OUT=""
    SYS_GET_PIDS_MODE_OUT=""
    SYS_GET_PIDS_ISOLATED_OUT=""  # OPT-A03: isolated 进程输出
    if [ -z "$sgp_target_uids" ]; then
        SYS_GET_PIDS_MODE_OUT="uids_empty"
        return 0
    fi

    sgp_tried_pgrep="false"
    sgp_tried_proc="false"

    sgp_ttl_s="${PID_CACHE_TTL_S:-0}"
    is_uint "$sgp_ttl_s" || sgp_ttl_s=0

    sgp_cache_base=""
    # OPT-IO02: 缓存文件格式合并 - 单文件格式 "uptime pids..."
    if [ "$sgp_ttl_s" -gt 0 ] && [ -n "${CACHE_DIR:-}" ]; then
        sgp_uid_key=""
        for sgp_u in $sgp_target_uids; do
            case "$sgp_u" in
                ''|*[!0-9]*) continue ;;
            esac
            sgp_uid_key="${sgp_uid_key}${sgp_uid_key:+_}$sgp_u"
        done
        if [ -n "$sgp_uid_key" ] && [ "${#sgp_uid_key}" -le 80 ]; then
            sgp_cache_base="$CACHE_DIR/.pids.u_${sgp_uid_key}"
            if [ -f "$sgp_cache_base" ]; then
                # OPT-IO02: 单文件格式读取 - 第一个字段是时间戳，后续是 PIDs
                sgp_cached_uptime=""
                sgp_cached_pids=""
                read -r sgp_cached_uptime sgp_cached_pids < "$sgp_cache_base" 2>/dev/null || :
                # 验证时间戳格式
                case "$sgp_cached_uptime" in
                    ''|*[!0-9]*) sgp_cached_uptime=0 ;;
                esac
                sys_now_uptime_s_update
                sgp_now_uptime="${SYS_NOW_UPTIME_S:-0}"
                case "$sgp_now_uptime" in
                    ''|*[!0-9]*) sgp_now_uptime=0 ;;
                esac
                if [ "$sgp_cached_uptime" -gt 0 ] && [ "$sgp_now_uptime" -gt 0 ] && [ $((sgp_now_uptime - sgp_cached_uptime)) -le "$sgp_ttl_s" ]; then
                    # Task 12.2: 缓存容错 - 校验 PID 格式（应为空格分隔的数字列表）
                    sgp_cache_valid="true"
                    if [ -n "$sgp_cached_pids" ]; then
                        for sgp_chk_pid in $sgp_cached_pids; do
                            case "$sgp_chk_pid" in
                                ''|*[!0-9]*) sgp_cache_valid="false"; break ;;
                            esac
                        done
                    fi
                    if [ "$sgp_cache_valid" = "true" ] && [ -n "$sgp_cached_pids" ]; then
                        SYS_GET_PIDS_MODE_OUT="cache"
                        SYS_GET_PIDS_OUT="$sgp_cached_pids"
                        # Task 11.2: PID 解析器统计
                        PID_STAT_CACHE_HIT=$((${PID_STAT_CACHE_HIT:-0} + 1))
                        return 0
                    fi
                    # 缓存无效时删除并重新获取（避免坏缓存被永久复用）
                    [ "$sgp_cache_valid" = "false" ] && rm -f "$sgp_cache_base" 2>/dev/null
                fi
            fi
        fi
    fi

    sgp_pids=""

    sys_detect_tools_once
    sgp_uid_count=0
    for sgp_u in $sgp_target_uids; do
        sgp_uid_count=$((sgp_uid_count + 1))
        # [ "$sgp_uid_count" -gt 10 ] && break  # OPT-A01: 移除硬限制，通过策略自动选择
    done

    # 兼容性检查：如果需要追踪 isolated 进程，则禁用 ps/pgrep 快速路径（因无法匹配 99xxx UID）
    # 或者必须在 ps/pgrep 中实现 isolated 逻辑（过于复杂，回退 /proc 更安全）
    sgp_allow_fast_path="true"
    [ -n "$sgp_iso_pkg" ] && sgp_allow_fast_path="false"

    # 策略 1: Bulk PS (UID > 1 且 ps -o 可用)
    if [ "$sgp_allow_fast_path" = "true" ] && [ "$sgp_uid_count" -gt 1 ] && [ "${HAS_PS_O:-false}" = "true" ]; then
        sgp_tried_ps="true"
        # 批量获取所有 UID,PID (ps -A -o UID,PID)
        # 注意：ps -A 可能包含大量进程，但在 Shell 中处理比多次 Fork pgrep 快
        _ps_out=""
        # 尝试 ps -A -o UID,PID (Toybox)
        # 部分版本可能输出 USER PID，需要解析
        if _ps_out="$(ps -A -o UID,PID 2>/dev/null)"; then
             # 构建 UID 查找字符串 " uid1 uid2 "
             sgp_uid_lookup=" $sgp_target_uids "

             # 读取输出流，零 Fork 解析
             while read -r _ps_u _ps_p; do
                 case "$_ps_u" in
                     UID|USER) continue ;; # Skip header
                 esac

                 # 解析 UID 字符串 (u0_a123 -> 10123)
                 sys_parse_uid_str "$_ps_u" || continue
                 _ps_uid_num="$SYS_PARSE_UID_OUT"

                 # 匹配 UID
                 case "$sgp_uid_lookup" in
                     *" $_ps_uid_num "*)
                         sgp_pids="${sgp_pids}${sgp_pids:+ }$_ps_p"
                         ;;
                 esac
             done <<EOF
$_ps_out
EOF
        fi

        if [ -n "$sgp_pids" ]; then
            SYS_GET_PIDS_MODE_OUT="ps_bulk"
            SYS_GET_PIDS_OUT="$sgp_pids"
            # 统计 ps 命中
            PID_STAT_PS_HIT=$((${PID_STAT_PS_HIT:-0} + 1))
            return 0
        fi
    fi

    # 策略 2: Pgrep (单 UID 或 PS 失败)
    if [ "$sgp_allow_fast_path" = "true" ] && [ "${HAS_PGREP_U:-false}" = "true" ]; then  # OPT-A01
        sgp_tried_pgrep="true"
        for sgp_u in $sgp_target_uids; do
            sgp_p=$(pgrep -u "$sgp_u" 2>/dev/null)
            [ -n "$sgp_p" ] && sgp_pids="${sgp_pids}${sgp_pids:+ }$sgp_p"
        done
    fi

    if [ -n "$sgp_pids" ]; then
        SYS_GET_PIDS_MODE_OUT="pgrep"
        SYS_GET_PIDS_OUT="$sgp_pids"
        # Task 11.2: PID 解析器统计
        PID_STAT_PGREP_HIT=$((${PID_STAT_PGREP_HIT:-0} + 1))
        return 0
    fi

    sgp_tried_proc="true"
    # Task 11.2: PID 解析器统计
    PID_STAT_PROC_HIT=$((${PID_STAT_PROC_HIT:-0} + 1))
    sgp_proc_count=0
    sgp_proc_max="${PID_PROC_MAX:-2000}"
    is_uint "$sgp_proc_max" || sgp_proc_max=2000
    sgp_proc_timeout_s="${PID_PROC_TIMEOUT_S:-5}"
    is_uint "$sgp_proc_timeout_s" || sgp_proc_timeout_s=5
    sys_now_uptime_s_update
    sgp_proc_start="${SYS_NOW_UPTIME_S:-0}"

    # UID 查找表优化：当 UID 数量 > 5 时构建 case 模式
    sgp_uid_lookup=" $sgp_target_uids "

    for sgp_dir in /proc/[0-9]*; do
        [ -d "$sgp_dir" ] || continue

        # 超时检查（每 100 进程检查一次）
        sgp_proc_count=$((sgp_proc_count + 1))
        if [ $((sgp_proc_count % 100)) -eq 0 ]; then
            sys_now_uptime_s_update
            if [ $((SYS_NOW_UPTIME_S - sgp_proc_start)) -ge "$sgp_proc_timeout_s" ]; then
                SYS_GET_PIDS_MODE_OUT="proc_timeout"
                log W "⏱️ [PID] /proc 遍历超时 | count=$sgp_proc_count | timeout=${sgp_proc_timeout_s}s"
                break
            fi
        fi

        # 进程数上限
        if [ "$sgp_proc_count" -ge "$sgp_proc_max" ]; then
            SYS_GET_PIDS_MODE_OUT="proc_max"
            log W "⏱️ [PID] /proc 遍历达上限 | max=$sgp_proc_max"
            break
        fi

        [ -r "$sgp_dir/status" ] || continue

        # OPT-A03: 提取 PID 用于后续处理
        sgp_p="${sgp_dir##*/}"

        # 优化：仅读取 Uid 行后立即退出
        while IFS= read -r sgp_line; do
            case "$sgp_line" in
                Uid:*)
                    # 内建字符串操作解析 Uid 字段
                    sgp_uid_rest="${sgp_line#Uid:}"
                    sgp_uid_rest="${sgp_uid_rest#"${sgp_uid_rest%%[! 	]*}"}"
                    sgp_p_uid="${sgp_uid_rest%%[	 ]*}"

                    # UID 查找表匹配
                    case "$sgp_uid_lookup" in
                        *" $sgp_p_uid "*)
                            case " $sgp_pids " in
                                *" $sgp_p "*) ;;
                                *) sgp_pids="${sgp_pids}${sgp_pids:+ }$sgp_p" ;;
                            esac
                            ;;
                    esac

                    # OPT-A03: 同时检测 isolated UID (99000-99999)
                    if [ -n "$sgp_iso_pkg" ] && [ "$ENABLE_ISOLATED_PROC_TRACK" = "true" ]; then
                        case "$sgp_p_uid" in
                            ''|*[!0-9]*) ;;
                            *)
                                if [ "$sgp_p_uid" -ge 99000 ] && [ "$sgp_p_uid" -le 99999 ]; then
                                    # 检查 cmdline 是否包含目标包名
                                    sgp_iso_cmd=""
                                    [ -r "$sgp_dir/cmdline" ] && read -r sgp_iso_cmd < "$sgp_dir/cmdline" 2>/dev/null
                                    case "$sgp_iso_cmd" in
                                        *"$sgp_iso_pkg"*)
                                            case " $SYS_GET_PIDS_ISOLATED_OUT " in
                                                *" $sgp_p "*) ;;
                                                *) SYS_GET_PIDS_ISOLATED_OUT="${SYS_GET_PIDS_ISOLATED_OUT}${SYS_GET_PIDS_ISOLATED_OUT:+ }$sgp_p" ;;
                                            esac
                                            ;;
                                    esac
                                fi
                                ;;
                        esac
                    fi
                    break
                    ;;
            esac
        done < "$sgp_dir/status" 2>/dev/null
    done

    if [ -n "$sgp_pids" ]; then
        # 保留原有模式标记（除非已被超时/上限覆盖）
        case "$SYS_GET_PIDS_MODE_OUT" in
            proc_timeout|proc_max) ;;
            *) SYS_GET_PIDS_MODE_OUT="proc" ;;
        esac
        if [ -n "$sgp_cache_base" ] && [ "$sgp_ttl_s" -gt 0 ]; then
            sys_now_uptime_s_update
            sgp_now_uptime="${SYS_NOW_UPTIME_S:-0}"
            case "$sgp_now_uptime" in
                ''|*[!0-9]*) sgp_now_uptime=0 ;;
            esac
            if [ "$sgp_now_uptime" -gt 0 ]; then
                # OPT-IO02: 单文件格式写入 - "uptime pids..."
                io_atomic_write_str "$sgp_cache_base" "$sgp_now_uptime $sgp_pids" >/dev/null 2>&1 || :
            fi
        fi
        SYS_GET_PIDS_OUT="$sgp_pids"
        return 0
    fi

    if [ "$sgp_tried_proc" = "true" ]; then
        if [ "$sgp_tried_pgrep" = "true" ]; then
            if [ "${sgp_tried_ps:-false}" = "true" ]; then
                SYS_GET_PIDS_MODE_OUT="ps+pgrep+proc0"
            else
                SYS_GET_PIDS_MODE_OUT="pgrep+proc0"
            fi
        else
            SYS_GET_PIDS_MODE_OUT="proc0"
        fi
    elif [ "$sgp_tried_pgrep" = "true" ]; then
        if [ "${sgp_tried_ps:-false}" = "true" ]; then
            SYS_GET_PIDS_MODE_OUT="ps+pgrep0"
        else
            SYS_GET_PIDS_MODE_OUT="pgrep0"
        fi
    elif [ "${sgp_tried_ps:-false}" = "true" ]; then
        SYS_GET_PIDS_MODE_OUT="ps0"
    else
        SYS_GET_PIDS_MODE_OUT="none0"
    fi
    return 0
}
sys_get_pids_update_with_isolated() {
    _sgpwi_pkg="$1"
    _sgpwi_uids="$2"
    _sgpwi_ttl_s="${3:-}"

    # 保存原 TTL 设置
    _sgpwi_orig_ttl="${PID_CACHE_TTL_S:-}"
    [ -n "$_sgpwi_ttl_s" ] && PID_CACHE_TTL_S="$_sgpwi_ttl_s"

    # 调用 sys_get_pids_update 并传递包名用于 isolated 检测
    sys_get_pids_update "$_sgpwi_uids" "$_sgpwi_pkg"

    # 恢复原 TTL 设置
    [ -n "$_sgpwi_ttl_s" ] && PID_CACHE_TTL_S="$_sgpwi_orig_ttl"
}
sys_verify_pid() {
    svp_pid="$1"
    svp_expected_pkg="$2"
    svp_expected_uids="$3"

    [ ! -d "/proc/$svp_pid" ] && return 1

    svp_actual_uid=""
    if [ -r "/proc/$svp_pid/status" ]; then
        while IFS= read -r svp_line; do
            case "$svp_line" in
                Uid:*)
                    svp_uid_rest="${svp_line#Uid:}"
                    sys_ws_first_token "$svp_uid_rest"
                    svp_actual_uid="${SYS_WS_FIRST_TOKEN_OUT:-}"
                    break
                    ;;
            esac
        done < "/proc/$svp_pid/status"
    fi

    [ -z "$svp_actual_uid" ] && return 1

    case " $svp_expected_uids " in
        *" $svp_actual_uid "*) ;;
        *) return 1 ;;
    esac

    svp_cmdline=""
    [ -r "/proc/$svp_pid/cmdline" ] && read -r svp_cmdline < "/proc/$svp_pid/cmdline" 2>/dev/null

    [ -z "$svp_cmdline" ] && return 1

    case "$svp_cmdline" in
        "$svp_expected_pkg"*) return 0 ;;
        *"$svp_expected_pkg"*) return 0 ;;
        *) return 1 ;;
    esac
}
sys_pid_starttime() {
    sps_pid="$1"
    sps_line=""
    sps_rest=""
    sps_w=""
    sps_n=0
    sps_want=20
    sps_keep_f=""
    SYS_PID_STARTTIME_OUT=""

    [ -r "/proc/$sps_pid/stat" ] || return 1
    read -r sps_line < "/proc/$sps_pid/stat" 2>/dev/null || return 1
    case "$sps_line" in
        *") "*) ;;
        *) return 1 ;;
    esac

    sps_rest="${sps_line##*) }"

    case "$-" in
        *f*) sps_keep_f="true" ;;
        *) sps_keep_f="false" ;;
    esac
    set -f
    for sps_w in $sps_rest; do
        sps_n=$((sps_n + 1))
        if [ "$sps_n" -eq "$sps_want" ]; then
            SYS_PID_STARTTIME_OUT="$sps_w"
            break
        fi
    done
    [ "$sps_keep_f" = "true" ] || set +f

    case "$SYS_PID_STARTTIME_OUT" in
        ''|*[!0-9]*) return 1 ;;
    esac

    return 0
}
sys_pid_cgv2_path() {
    spcp_pid="$1"
    SYS_PID_CGV2_PATH_OUT=""

    [ -r "/proc/$spcp_pid/cgroup" ] || return 1
    while IFS= read -r spcp_line; do
        case "$spcp_line" in
            0::*)
                SYS_PID_CGV2_PATH_OUT="${spcp_line#0::}"
                [ -n "$SYS_PID_CGV2_PATH_OUT" ] || return 1
                return 0
                ;;
        esac
    done < "/proc/$spcp_pid/cgroup"
    return 1
}
sys_pid_cache_line() {
    spcl_pid="$1"
    SYS_PID_CACHE_LINE_OUT="$spcl_pid"
    if sys_pid_starttime "$spcl_pid"; then
        SYS_PID_CACHE_LINE_OUT="$spcl_pid $SYS_PID_STARTTIME_OUT"
    fi
    return 0
}
sys_cgroup_freeze_nodes_collect() {
    scfnc_template="$1"
    scfnc_uids="$2"
    scfnc_pids="$3"
    SYS_CGROUP_FREEZE_NODES_OUT=""

    [ -n "$scfnc_template" ] || return 0

    scfnc_nodes=""
    scfnc_root="${scfnc_template%/uid_}"

    for scfnc_u in $scfnc_uids; do
        scfnc_node="${scfnc_template}${scfnc_u}/cgroup.freeze"
        if [ -f "$scfnc_node" ] && [ -w "$scfnc_node" ]; then
            case " $scfnc_nodes " in
                *" $scfnc_node "*) ;;
                *) scfnc_nodes="${scfnc_nodes}${scfnc_nodes:+ }$scfnc_node" ;;
            esac
        fi
    done

    for scfnc_pid in $scfnc_pids; do
        [ -d "/proc/$scfnc_pid" ] || continue
        sys_pid_cgv2_path "$scfnc_pid" || continue
        scfnc_cg_path="$SYS_PID_CGV2_PATH_OUT"
        scfnc_try_root="$scfnc_root"

        case "$scfnc_cg_path" in
            /app/*)
                case "$scfnc_try_root" in
                    */app) scfnc_try_root="${scfnc_try_root%/app}" ;;
                esac
                ;;
        esac

        scfnc_node="${scfnc_try_root}${scfnc_cg_path}/cgroup.freeze"
        if [ -f "$scfnc_node" ] && [ -w "$scfnc_node" ]; then
            case " $scfnc_nodes " in
                *" $scfnc_node "*) ;;
                *) scfnc_nodes="${scfnc_nodes}${scfnc_nodes:+ }$scfnc_node" ;;
            esac
        fi
    done

    SYS_CGROUP_FREEZE_NODES_OUT="$scfnc_nodes"
    return 0
}
sys_verify_pid_cached() {
    svpc_pid="$1"
    svpc_expected_uids="$2"
    svpc_expected_start="$3"

    [ -d "/proc/$svpc_pid" ] || return 1

    if [ -z "$svpc_expected_uids" ]; then
        case "$svpc_expected_start" in
            ''|*[!0-9]*) return 1 ;;
        esac
        if sys_pid_starttime "$svpc_pid"; then
            [ "$SYS_PID_STARTTIME_OUT" = "$svpc_expected_start" ] && return 0
        fi
        return 1
    fi

    svpc_actual_uid=""
    if [ -r "/proc/$svpc_pid/status" ]; then
        while IFS= read -r svpc_line; do
            case "$svpc_line" in
                Uid:*)
                    svpc_uid_rest="${svpc_line#Uid:}"
                    sys_ws_first_token "$svpc_uid_rest"
                    svpc_actual_uid="${SYS_WS_FIRST_TOKEN_OUT:-}"
                    break
                    ;;
            esac
        done < "/proc/$svpc_pid/status"
    fi

    [ -n "$svpc_actual_uid" ] || return 1
    case " $svpc_expected_uids " in
        *" $svpc_actual_uid "*) ;;
        *) return 1 ;;
    esac

    case "$svpc_expected_start" in
        ''|*[!0-9]*) return 0 ;;
    esac

    if sys_pid_starttime "$svpc_pid"; then
        [ "$SYS_PID_STARTTIME_OUT" = "$svpc_expected_start" ] && return 0
    fi
    return 1
}
sys_pid_start_parse() {
    _ps_line="$1"
    _ps_pid="${_ps_line%%[[:space:]]*}"
    case "$_ps_pid" in
        ''|*[!0-9]*) _ps_pid=""; _ps_start=""; return ;;
    esac
    _ps_start=""
    _ps_rest="${_ps_line#"$_ps_pid"}"
    sys_ltrim_ws "$_ps_rest"
    _ps_rest="${SYS_LTRIM_WS_OUT:-}"
    if [ -n "$_ps_rest" ]; then
        _ps_start="${_ps_rest%%[[:space:]]*}"
        case "$_ps_start" in
            ''|*[!0-9]*) _ps_start="" ;;
        esac
    fi
}
sys_dumpsys_safe() {
    sys_detect_tools_once
    [ "${HAS_DUMPSYS_BIN:-false}" = "true" ] || return 127

    _sds_timeout_s="${1:-0}"
    shift
    case "$_sds_timeout_s" in
        ''|*[!0-9]*) _sds_timeout_s=0 ;;
    esac
    if [ "$_sds_timeout_s" -le 0 ]; then
        dumpsys "$@" 2>/dev/null
        return $?
    fi
    if [ "${HAS_TIMEOUT:-false}" = "true" ]; then
        timeout "$_sds_timeout_s" dumpsys "$@" 2>/dev/null
        return $?
    fi

    sys_now_uptime_s_update
    _sds_tmp="$STATE_DIR/.dumpsys.$$.$SYS_NOW_UPTIME_S"
    dumpsys "$@" > "$_sds_tmp" 2>/dev/null &
    _sds_pid="$!"
    _sds_waited_s=0
    _sds_killed="false"
    while kill -0 "$_sds_pid" 2>/dev/null; do
        if [ "$_sds_waited_s" -ge "$_sds_timeout_s" ]; then
            kill -9 "$_sds_pid" 2>/dev/null
            _sds_killed="true"
            break
        fi
        sleep 1
        _sds_waited_s=$(( _sds_waited_s + 1 ))
    done
    _sds_rc=0
    if [ "$_sds_killed" != "true" ]; then
        wait "$_sds_pid" 2>/dev/null
        _sds_rc=$?
    else
        wait "$_sds_pid" 2>/dev/null
        _sds_rc=124
    fi
    if [ -s "$_sds_tmp" ]; then
        while IFS= read -r _sds_line; do
            printf '%s\n' "$_sds_line"
        done < "$_sds_tmp" 2>/dev/null
    fi
    rm -f "$_sds_tmp" 2>/dev/null
    return "$_sds_rc"
}
sys_fg_cache_write() {
    _fg_pkg="$1"
    case "$_fg_pkg" in
        *.*) ;;
        *) return 1 ;;
    esac
    case "$_fg_pkg" in
        *"="*|*"["*|*"]"*|*"/"*|*"\\"*|*":"*|*" "*) return 1 ;;
    esac

    if [ "$_fg_pkg" = "${LAST_FG_APP:-}" ]; then
        sys_now_uptime_s_update
        LAST_FG_CHECK_TIME="$SYS_NOW_UPTIME_S"
        io_atomic_write_str "$FG_CACHE_UPTIME_FILE" "$LAST_FG_CHECK_TIME" >/dev/null 2>&1 || :
        return 0
    fi

    io_atomic_write_str "$FG_CACHE_FILE" "$_fg_pkg" || return 1
    LAST_FG_APP="$_fg_pkg"
    sys_now_uptime_s_update
    LAST_FG_CHECK_TIME="$SYS_NOW_UPTIME_S"
    io_atomic_write_str "$FG_CACHE_UPTIME_FILE" "$LAST_FG_CHECK_TIME" >/dev/null 2>&1 || :
    return 0
}
sys_get_foreground_app_cached() {
    sgfac_mode="${1:-}"
    if [ "$PHOTON_ROLE" != "monitor" ]; then
        if [ -f "$FG_CACHE_FILE" ]; then
            sgfac_cached_fg=""
            read -r sgfac_cached_fg < "$FG_CACHE_FILE" 2>/dev/null || sgfac_cached_fg=""
            sys_now_uptime_s_update
            sgfac_now_uptime="${SYS_NOW_UPTIME_S:-0}"
            case "$sgfac_now_uptime" in ''|*[!0-9]*) sgfac_now_uptime=0 ;; esac

            sgfac_last_uptime=0
            if [ -f "$FG_CACHE_UPTIME_FILE" ]; then
                read -r sgfac_last_uptime < "$FG_CACHE_UPTIME_FILE" 2>/dev/null || sgfac_last_uptime=0
            fi
            case "$sgfac_last_uptime" in ''|*[!0-9]*) sgfac_last_uptime=0 ;; esac

            if [ "$sgfac_mode" != "stale_ok" ]; then
                if [ "$FG_CACHE_TTL" -gt 0 ] && [ "$sgfac_now_uptime" -gt 0 ] && [ "$sgfac_last_uptime" -gt 0 ]; then
                    if [ $((sgfac_now_uptime - sgfac_last_uptime)) -ge "$FG_CACHE_TTL" ]; then
                        printf '%s\n' ""
                        return 0
                    fi
                fi
            fi
            printf '%s\n' "$sgfac_cached_fg"
            return 0
        fi
        printf '%s\n' ""
        return 0
    fi

    if [ "$sgfac_mode" = "stale_ok" ]; then
        if [ "${LAST_FG_NEGATIVE:-false}" = "true" ]; then
            printf '%s\n' ""
            return 0
        fi
        if [ -n "$LAST_FG_APP" ]; then
            printf '%s\n' "$LAST_FG_APP"
            return 0
        fi
        if [ -f "$FG_CACHE_FILE" ]; then
            sgfac_cached_fg=""
            read -r sgfac_cached_fg < "$FG_CACHE_FILE" 2>/dev/null || sgfac_cached_fg=""
            printf '%s\n' "$sgfac_cached_fg"
            return 0
        fi
        printf '%s\n' ""
        return 0
    fi

    sys_now_uptime_s_update
    sgfac_current_time="$SYS_NOW_UPTIME_S"
    sgfac_cache_age=$((sgfac_current_time - LAST_FG_CHECK_TIME))

    if [ "$sgfac_cache_age" -lt "$FG_CACHE_TTL" ]; then
        if [ "${LAST_FG_NEGATIVE:-false}" = "true" ]; then
            printf '%s\n' ""
            return 0
        fi
        if [ -n "$LAST_FG_APP" ]; then
            printf '%s\n' "$LAST_FG_APP"
            return 0
        fi
    fi

    sgfac_fg_app="$(sys_get_foreground_app)"
    if [ -n "$sgfac_fg_app" ]; then
        LAST_FG_NEGATIVE="false"
        sys_fg_cache_write "$sgfac_fg_app" >/dev/null 2>&1
    else
        LAST_FG_NEGATIVE="true"
        sys_now_uptime_s_update
        LAST_FG_CHECK_TIME="$SYS_NOW_UPTIME_S"
    fi
    printf '%s\n' "$sgfac_fg_app"
    return 0
}
sys_get_foreground_app() {
    if [ "${PHOTON_ROLE:-}" != "monitor" ]; then
        sys_get_foreground_app_cached
        return
    fi

    sgfa_raw_out=""
    sys_now_uptime_s_update
    _sgfa_tmp="$STATE_DIR/.fg_window.$$.$SYS_NOW_UPTIME_S"
    sys_dumpsys_safe 2 window > "$_sgfa_tmp" 2>/dev/null
    # shellcheck disable=SC2094
    # shellcheck disable=SC2094
    while IFS= read -r _sgfa_line; do
        case "$_sgfa_line" in
            *mCurrentFocus*|*mFocusedApp*)
                sgfa_raw_out="$_sgfa_line"
                break
                ;;
        esac
    done < "$_sgfa_tmp"
    rm -f "$_sgfa_tmp" 2>/dev/null

    sgfa_pkg_str="${sgfa_raw_out##*u[0-9]* }"
    [ "$sgfa_pkg_str" = "$sgfa_raw_out" ] && sgfa_pkg_str="${sgfa_raw_out##*\{}"
    sgfa_pkg_str="${sgfa_pkg_str%%/*}"
    sgfa_pkg_str="${sgfa_pkg_str%%\}*}"
    sgfa_pkg_str="${sgfa_pkg_str%% }"

    case "$sgfa_pkg_str" in
        *.*)
            echo "$sgfa_pkg_str"
            return
            ;;
    esac

    sys_now_uptime_s_update
    _sgfa_tmp="$STATE_DIR/.fg_activity.$$.$SYS_NOW_UPTIME_S"
    sys_dumpsys_safe 2 activity activities > "$_sgfa_tmp" 2>/dev/null
    set -f
    # shellcheck disable=SC2094
    while IFS= read -r _sgfa_line; do
        case "$_sgfa_line" in
            *ResumedActivity*)
                # shellcheck disable=SC2086
                set -- $_sgfa_line
                for _sgfa_tok in "$@"; do
                    case "$_sgfa_tok" in
                        *.*/*.*)
                            sgfa_pkg_str="${_sgfa_tok%%/*}"
                            sgfa_pkg_str="${sgfa_pkg_str%%\}*}"
                            sgfa_pkg_str="${sgfa_pkg_str%%]*}"
                            sgfa_pkg_str="${sgfa_pkg_str%%)*}"
                            sgfa_pkg_str="${sgfa_pkg_str%%,*}"
                            case "$sgfa_pkg_str" in
                                *.*)
                                    echo "$sgfa_pkg_str"
                                    # shellcheck disable=SC2094
                                    rm -f "$_sgfa_tmp" 2>/dev/null
                                    set +f
                                    return
                                    ;;
                            esac
                            ;;
                    esac
                done
                ;;
        esac
    done < "$_sgfa_tmp"
    set +f
    rm -f "$_sgfa_tmp" 2>/dev/null
}
sys_is_game_app_rc() {
    # OPT-A02: 优先哈希查找 O(1)，回退 case 匹配
    sys_is_in_hash game "$1" && return 0
    case " $GAME_PKGS " in
        *" $1 "*) return 0 ;;
        *) return 1 ;;
    esac
}
sys_is_recents_app_rc() {
    # OPT-A02: 优先哈希查找 O(1)，回退 case 匹配
    sys_is_in_hash recents "$1" && return 0
    case " $RECENTS_PKGS " in
        *" $1 "*) return 0 ;;
        *) return 1 ;;
    esac
}
sys_is_valid_target() {
    sivt_pkg="$1"
    sivt_uids="$2"
    sivt_first_uid="${sivt_uids%% *}"

    # OPT-L01: 惰性检测关键应用
    sys_detect_key_apps_lazy
    if [ "$sivt_pkg" = "$DETECTED_LAUNCHER" ] || \
       [ "$sivt_pkg" = "$DETECTED_IME" ] || \
       [ "$sivt_pkg" = "$DETECTED_DIALER" ]; then
        return 1
    fi

    if sys_is_recents_app_rc "$sivt_pkg"; then
        return 1
    fi

    if [ "$sivt_pkg" = "com.android.systemui" ] || [ "$sivt_pkg" = "android" ]; then
        return 1
    fi

    case " $BASE_SKIP_PKGS " in
        *" $sivt_pkg "*) return 1 ;;
    esac

    if [ -z "$sivt_first_uid" ] || [ "$sivt_first_uid" -lt 10000 ]; then
        return 1
    fi

    case " $EXTRA_SYSTEM_PKGS " in
        *" $sivt_pkg "*)
            # R3-18: 用户 SKIP_PKGS 优先于 EXTRA_SYSTEM_PKGS
            # OPT-A02: 优先哈希查找
            if sys_is_in_hash skip "$sivt_pkg"; then
                :  # 用户豁免，继续后续 LIST_MODE 检查
            else
                return 0  # 非豁免，作为有效目标
            fi
            ;;
    esac

    if [ "$LIST_MODE" = "WHITELIST" ]; then
        # OPT-A02: 优先哈希查找 O(1)，回退 case 匹配
        sys_is_in_hash target "$sivt_pkg" && return 0
        case " $TARGET_PKGS " in
            *" $sivt_pkg "*) return 0 ;;
            *) return 1 ;;
        esac
    else
        # OPT-A02: 优先哈希查找 O(1)，回退 case 匹配
        sys_is_in_hash skip "$sivt_pkg" && return 1
        case " $SKIP_PKGS " in
            *" $sivt_pkg "*) return 1 ;;
        esac
        return 0
    fi
}
sys_check_process_keep() {
    scpk_pid="$1"
    scpk_pattern="$2"
    scpk_cmdline=""

    [ -f "/proc/$scpk_pid/cmdline" ] && read -r scpk_cmdline < "/proc/$scpk_pid/cmdline"

    scpk_old_ifs="$IFS"
    IFS="|"
    SYS_CHECK_PROCESS_KEEP_OUT=""

    set -f
    for scpk_key in $scpk_pattern; do
        case "$scpk_cmdline" in
            *"$scpk_key"*)
                SYS_CHECK_PROCESS_KEEP_OUT="$scpk_key"
                break
                ;;
        esac
    done
    set +f

    IFS="$scpk_old_ifs"
}
sys_protect_ctx_cleanup() {
    for _spc_file in \
        "$PROTECT_CTX_MEDIA_SESSION_FILE" \
        "$PROTECT_CTX_AUDIO_FILE" \
        "$PROTECT_CTX_APPOPS_FILE" \
        "$PROTECT_CTX_WINDOW_FILE" \
        "$PROTECT_CTX_ACTIVITY_FILE"; do
        [ -n "$_spc_file" ] && rm -f "$_spc_file" 2>/dev/null
    done
    PROTECT_CTX_READY="false"
    PROTECT_CTX_PKG=""
    PROTECT_CTX_MEDIA_SESSION_FILE=""
    PROTECT_CTX_AUDIO_FILE=""
    PROTECT_CTX_APPOPS_FILE=""
    PROTECT_CTX_WINDOW_FILE=""
    PROTECT_CTX_ACTIVITY_FILE=""
    return 0
}
sys_protect_ctx_prepare() {
    _spc_pkg="$1"
    validate_pkg_name "$_spc_pkg" || return 1
    sys_protect_ctx_cleanup

    sys_now_uptime_s_update
    _spc_now="${SYS_NOW_UPTIME_S:-0}"
    is_uint "$_spc_now" || _spc_now=0
    _spc_base="$STATE_DIR/.protect.$$_${_spc_now}.$_spc_pkg"

    if [ "${HAS_DUMPSYS_BIN:-false}" = "true" ]; then
        PROTECT_CTX_MEDIA_SESSION_FILE="${_spc_base}.media_session"
        PROTECT_CTX_AUDIO_FILE="${_spc_base}.audio"
        PROTECT_CTX_WINDOW_FILE="${_spc_base}.window"
        PROTECT_CTX_ACTIVITY_FILE="${_spc_base}.activity"

        # OPT-P01: 并行执行 dumpsys 减少等待时间
        sys_dumpsys_safe 2 media_session > "$PROTECT_CTX_MEDIA_SESSION_FILE" 2>/dev/null &
        _spc_pid1=$!
        sys_dumpsys_safe 2 audio > "$PROTECT_CTX_AUDIO_FILE" 2>/dev/null &
        _spc_pid2=$!
        sys_dumpsys_safe 2 window windows > "$PROTECT_CTX_WINDOW_FILE" 2>/dev/null &
        _spc_pid3=$!
        sys_dumpsys_safe 2 activity activities > "$PROTECT_CTX_ACTIVITY_FILE" 2>/dev/null &
        _spc_pid4=$!

        wait "$_spc_pid1" 2>/dev/null
        wait "$_spc_pid2" 2>/dev/null
        wait "$_spc_pid3" 2>/dev/null
        wait "$_spc_pid4" 2>/dev/null
    fi

    if [ "${HAS_CMD_BIN:-false}" = "true" ]; then
        PROTECT_CTX_APPOPS_FILE="${_spc_base}.appops"
        "$CMD_BIN" appops get "$_spc_pkg" > "$PROTECT_CTX_APPOPS_FILE" 2>/dev/null || :
    fi

    PROTECT_CTX_PKG="$_spc_pkg"
    PROTECT_CTX_READY="true"
    return 0
}
sys_check_audio_active() {
    scaa_pkg="$1"
    case "$scaa_pkg" in
        *.*) ;;
        *) return 1 ;;
    esac
    case "$scaa_pkg" in
        *"="*|*"["*|*"]"*|*"/"*|*"\\"*|*":"*|*" "*) return 1 ;;
    esac

    case " $AUDIO_MEDIASESSION_PKGS " in
        *" $scaa_pkg "*)
            return 0
            ;;
    esac

    if [ "$AUDIO_MEDIASESSION_READY" = "true" ] && [ "$AUDIO_MEDIASESSION_STRICT" = "true" ]; then
        return 1
    fi

    [ "$HAS_DUMPSYS_BIN" = "true" ] || return 1

    _scaa_ms_file=""
    _scaa_audio_file=""
    if [ "$PROTECT_CTX_READY" = "true" ] && [ "$PROTECT_CTX_PKG" = "$scaa_pkg" ]; then
        [ -r "$PROTECT_CTX_MEDIA_SESSION_FILE" ] && _scaa_ms_file="$PROTECT_CTX_MEDIA_SESSION_FILE"
        [ -r "$PROTECT_CTX_AUDIO_FILE" ] && _scaa_audio_file="$PROTECT_CTX_AUDIO_FILE"
    fi

    if [ -z "$_scaa_ms_file" ]; then
        sys_now_uptime_s_update
        _scaa_tmp="$STATE_DIR/.audio_check.$$.$SYS_NOW_UPTIME_S"
        sys_dumpsys_safe 2 media_session > "$_scaa_tmp" 2>/dev/null || :
        _scaa_ms_file="$_scaa_tmp"
    fi

    while IFS= read -r line; do
        case "$line" in
            *"package=$scaa_pkg"*)
                [ -n "${_scaa_tmp:-}" ] && rm -f "$_scaa_tmp" 2>/dev/null
                return 0
                ;;
        esac
    done < "$_scaa_ms_file"

    if [ -z "$_scaa_audio_file" ]; then
        if [ -z "${_scaa_tmp:-}" ]; then
            sys_now_uptime_s_update
            _scaa_tmp="$STATE_DIR/.audio_check.$$.$SYS_NOW_UPTIME_S"
        fi
        sys_dumpsys_safe 2 audio > "$_scaa_tmp" 2>/dev/null || :
        _scaa_audio_file="$_scaa_tmp"
    fi

    scaa_in_block="false"
    scaa_res=1
    while IFS= read -r line; do
        case "$line" in
            *"Event logs:"*|*"Audio event log:"*)
                break
                ;;
        esac
        case "$line" in
            *"piid:"*) scaa_in_block="false" ;;
        esac
        case "$line" in
            *"$scaa_pkg"*) scaa_in_block="true" ;;
        esac
        if [ "$scaa_in_block" = "true" ]; then
            case "$line" in
                *"state:started"*)
                    scaa_res=0
                    break
                    ;;
            esac
        fi
    done < "$_scaa_audio_file"

    [ -n "${_scaa_tmp:-}" ] && rm -f "$_scaa_tmp" 2>/dev/null
    return "$scaa_res"
}
sys_check_appops_active() {
    scao_pkg="$1"
    case "$scao_pkg" in
        *.*) ;;
        *) return 1 ;;
    esac
    case "$scao_pkg" in
        *"="*|*"["*|*"]"*|*"/"*|*"\\"*|*":"*|*" "*) return 1 ;;
    esac

    scao_cache_file="$STATE_DIR/.cache.appops.$scao_pkg"
    sys_cache_check "$scao_cache_file" "$APPOPS_CACHE_TTL"
    if [ "$SYS_CACHE_HIT" = "true" ]; then
        [ "$SYS_CACHE_VALUE" = "true" ] && return 0
        return 1
    fi

    [ "$HAS_CMD_BIN" = "true" ] || return 1

    _scao_tmp=""
    _scao_file=""
    if [ "$PROTECT_CTX_READY" = "true" ] && [ "$PROTECT_CTX_PKG" = "$scao_pkg" ] && [ -r "$PROTECT_CTX_APPOPS_FILE" ]; then
        _scao_file="$PROTECT_CTX_APPOPS_FILE"
    else
        sys_now_uptime_s_update
        _scao_tmp="$STATE_DIR/.appops.$$.$SYS_NOW_UPTIME_S"
        "$CMD_BIN" appops get "$scao_pkg" > "$_scao_tmp" 2>/dev/null || { rm -f "$_scao_tmp" 2>/dev/null; sys_cache_write "$scao_cache_file" "false"; return 1; }
        _scao_file="$_scao_tmp"
    fi

    while IFS= read -r scao_line; do
        case "$scao_line" in
            *COARSE_LOCATION*|*FINE_LOCATION*|*CAMERA*|*RECORD_AUDIO*|*MONITOR_LOCATION*|*MONITOR_HIGH_POWER_LOCATION*)
                case "$scao_line" in
                    *"(running)"*|*"running="*)
                        rm -f "$_scao_tmp" 2>/dev/null
                        sys_cache_write "$scao_cache_file" "true"
                        return 0
                        ;;
                esac
                ;;
        esac
    done < "$_scao_file"

    [ -n "$_scao_tmp" ] && rm -f "$_scao_tmp" 2>/dev/null
    sys_cache_write "$scao_cache_file" "false"
    return 1
}
sys_is_isolated_uid() {
    _siu_uid="$1"
    is_uint "$_siu_uid" || return 1
    [ "$_siu_uid" -ge 99000 ] && [ "$_siu_uid" -le 99999 ] && return 0
    return 1
}
sys_get_isolated_pids_for_pkg() {
    _gip_pkg="$1"
    SYS_ISOLATED_PIDS_OUT=""
    [ "$ENABLE_ISOLATED_PROC_TRACK" = "true" ] || return 0
    validate_pkg_name "$_gip_pkg" || return 0

    # P2-11: 添加遍历上限保护，复用 PID_PROC_MAX 配置（默认 500）
    _gip_count=0
    _gip_max="${PID_PROC_MAX:-500}"
    is_uint "$_gip_max" || _gip_max=500

    for _gip_dir in /proc/[0-9]*; do
        # P2-11: 超过上限时提前退出
        _gip_count=$(( _gip_count + 1 ))
        [ "$_gip_count" -gt "$_gip_max" ] && break

        [ -d "$_gip_dir" ] || continue
        [ -r "$_gip_dir/status" ] || continue
        _gip_pid="${_gip_dir##*/}"

        # 零 fork: 直接读取 status 文件解析 UID
        _gip_uid=""
        while IFS= read -r _gip_line; do
            case "$_gip_line" in
                Uid:*)
                    _gip_uid_rest="${_gip_line#Uid:}"
                    sys_ws_first_token "$_gip_uid_rest"
                    _gip_uid="${SYS_WS_FIRST_TOKEN_OUT:-}"
                    break
                    ;;
            esac
        done < "$_gip_dir/status" 2>/dev/null

        # 检查是否为 isolated UID (99000-99999)
        is_uint "$_gip_uid" || continue
        # shellcheck disable=SC2015
        [ "$_gip_uid" -ge 99000 ] && [ "$_gip_uid" -le 99999 ] || continue

        # 检查 cmdline 是否包含目标包名
        _gip_cmd=""
        [ -r "$_gip_dir/cmdline" ] && read -r _gip_cmd < "$_gip_dir/cmdline" 2>/dev/null
        case "$_gip_cmd" in
            *"$_gip_pkg"*)
                SYS_ISOLATED_PIDS_OUT="${SYS_ISOLATED_PIDS_OUT}${SYS_ISOLATED_PIDS_OUT:+ }$_gip_pid"
                ;;
        esac
    done
}
sys_is_fork_escaped_proc() {
    _ifep_pid="$1"
    _ifep_expected="$2"
    [ "$ENABLE_FORK_PROC_DETECT" = "true" ] || return 1
    is_uint "$_ifep_pid" || return 1
    [ -r "/proc/$_ifep_pid/status" ] || return 1

    # 读取 PPid
    _ifep_ppid=""
    while IFS= read -r _ifep_line; do
        case "$_ifep_line" in
            PPid:*)
                _ifep_ppid="${_ifep_line#PPid:}"
                sys_trim_ws "$_ifep_ppid"
                _ifep_ppid="$SYS_TRIM_WS_OUT"
                break
                ;;
        esac
    done < "/proc/$_ifep_pid/status" 2>/dev/null

    is_uint "$_ifep_ppid" || return 1

    # zygote 派生进程 PPid 通常 < 1000
    [ "$_ifep_ppid" -lt 1000 ] && return 1

    # 检查是否在预期父进程列表中
    case " $_ifep_expected " in
        *" $_ifep_ppid "*) return 1 ;;
    esac

    # 检查父进程是否为系统进程
    _ifep_parent_cmd=""
    [ -r "/proc/$_ifep_ppid/cmdline" ] && read -r _ifep_parent_cmd < "/proc/$_ifep_ppid/cmdline" 2>/dev/null

    case "$_ifep_parent_cmd" in
        /*|""|*"zygote"*|*"init"*) return 1 ;;  # 系统进程
        *) return 0 ;;  # 应用 fork 的子进程
    esac
}
sys_schedgroup_set_background() {
    _ssb_pid="$1"
    is_uint "$_ssb_pid" || return 1
    [ -d "/proc/$_ssb_pid" ] || return 1

    # 优先使用已检测的 CGROUP_BG_PATH
    if [ -n "$CGROUP_BG_PATH" ] && [ -w "$CGROUP_BG_PATH/cgroup.procs" ]; then
        echo "$_ssb_pid" >> "$CGROUP_BG_PATH/cgroup.procs" 2>/dev/null && return 0
    fi

    # 回退: 尝试 cpuctl/background
    for _ssb_path in /dev/cpuctl/background/tasks /sys/fs/cgroup/cpuctl/background/cgroup.procs; do
        [ -w "$_ssb_path" ] || continue
        echo "$_ssb_pid" >> "$_ssb_path" 2>/dev/null && return 0
    done

    return 1
}
sys_schedgroup_set_background_batch() {
    _ssbb_pids="$1"
    [ -z "$_ssbb_pids" ] && return 1

    # 确定目标 cgroup 路径
    _ssbb_target=""
    if [ -n "$CGROUP_BG_PATH" ] && [ -w "$CGROUP_BG_PATH/cgroup.procs" ]; then
        _ssbb_target="$CGROUP_BG_PATH/cgroup.procs"
    else
        for _ssbb_path in /dev/cpuctl/background/tasks /sys/fs/cgroup/cpuctl/background/cgroup.procs; do
            if [ -w "$_ssbb_path" ]; then
                _ssbb_target="$_ssbb_path"
                break
            fi
        done
    fi
    [ -z "$_ssbb_target" ] && return 1

    # 批量写入（跳过无效 PID）
    _ssbb_ok=0
    for _ssbb_pid in $_ssbb_pids; do
        is_uint "$_ssbb_pid" || continue
        [ -d "/proc/$_ssbb_pid" ] || continue
        echo "$_ssbb_pid" >> "$_ssbb_target" 2>/dev/null && _ssbb_ok=1
    done
    [ "$_ssbb_ok" -eq 1 ] && return 0
    return 1
}
sys_window_is_pixel_or_transparent() {
    _wpt_line="$1"
    [ -z "$_wpt_line" ] && return 1

    # 检测 1 像素或 0 尺寸窗口
    case "$_wpt_line" in
        *" 1x"*|*"x1 "*|*" 0x0"*|*"(1x"*|*"x1)"*|*"(0x0)"*)
            return 0
            ;;
        *"w=1 "*|*" h=1"*|*"w=0 "*|*" h=0"*)
            return 0
            ;;
    esac

    # 检测完全透明窗口
    case "$_wpt_line" in
        *"alpha=0.0"*|*"mAlpha=0.0"*|*"alpha=0 "*|*"mAlpha=0 "*)
            return 0
            ;;
    esac

    return 1
}
sys_check_overlay_active() {
    scoa_pkg="$1"
    [ -z "$scoa_pkg" ] && return 1
    validate_pkg_name "$scoa_pkg" || return 1
    [ "${#scoa_pkg}" -gt 128 ] && return 1

    scoa_cache_file="$STATE_DIR/.cache.overlay.$scoa_pkg"
    sys_cache_check "$scoa_cache_file" "$OVERLAY_CACHE_TTL"
    if [ "$SYS_CACHE_HIT" = "true" ]; then
        [ "$SYS_CACHE_VALUE" = "true" ] && return 0
        return 1
    fi

    _scoa_tmp=""
    _scoa_file=""
    scoa_seen="false"
    if [ "${HAS_CMD_BIN:-false}" = "true" ]; then
        if [ "$PROTECT_CTX_READY" = "true" ] && [ "$PROTECT_CTX_PKG" = "$scoa_pkg" ] && [ -r "$PROTECT_CTX_APPOPS_FILE" ]; then
            _scoa_file="$PROTECT_CTX_APPOPS_FILE"
        else
            sys_now_uptime_s_update
            _scoa_tmp="$STATE_DIR/.overlay.$$.$SYS_NOW_UPTIME_S"
            "$CMD_BIN" appops get "$scoa_pkg" > "$_scoa_tmp" 2>/dev/null || :
            _scoa_file="$_scoa_tmp"
        fi
        if [ -f "$_scoa_file" ]; then
            while IFS= read -r scoa_line; do
                case "$scoa_line" in
                    *SYSTEM_ALERT_WINDOW*)
                        scoa_seen="true"
                        case "$scoa_line" in
                            *"(running)"*|*"running="*)
                                rm -f "$_scoa_tmp" 2>/dev/null
                                sys_cache_write "$scoa_cache_file" "true"
                                return 0
                                ;;
                        esac
                        ;;
                esac

                if [ "$scoa_seen" = "true" ]; then
                    case "$scoa_line" in
                        *"(running)"*|*"running="*)
                            rm -f "$_scoa_tmp" 2>/dev/null
                            sys_cache_write "$scoa_cache_file" "true"
                            return 0
                            ;;
                        [A-Z_]*:*|*" "[A-Z_]*:*)
                            # 遇到新 op 名称行，重置状态
                            scoa_seen="false"
                            case "$scoa_line" in
                                *SYSTEM_ALERT_WINDOW*) scoa_seen="true" ;;
                            esac
                            ;;
                    esac
                fi
            done < "$_scoa_file"
        fi
        [ -n "$_scoa_tmp" ] && rm -f "$_scoa_tmp" 2>/dev/null
    fi

    if [ "$scoa_seen" != "true" ]; then
        _scoa_wtmp=""
        _scoa_wfile=""
        if [ "$PROTECT_CTX_READY" = "true" ] && [ "$PROTECT_CTX_PKG" = "$scoa_pkg" ] && [ -r "$PROTECT_CTX_WINDOW_FILE" ]; then
            _scoa_wfile="$PROTECT_CTX_WINDOW_FILE"
        else
            sys_now_uptime_s_update
            _scoa_wtmp="$STATE_DIR/.overlay_wm.$$.$SYS_NOW_UPTIME_S"
            sys_dumpsys_safe 2 window windows > "$_scoa_wtmp" 2>/dev/null || :
            _scoa_wfile="$_scoa_wtmp"
        fi
        while IFS= read -r scoa_wline; do
            case "$scoa_wline" in
                *"appop=SYSTEM_ALERT_WINDOW"*"$scoa_pkg"*|*"$scoa_pkg"*"appop=SYSTEM_ALERT_WINDOW"*)
                    # FR-1: 过滤 1 像素/透明窗口
                    if [ "$ENABLE_PIXEL_WINDOW_FILTER" = "true" ]; then
                        if sys_window_is_pixel_or_transparent "$scoa_wline"; then
                            continue
                        fi
                    fi
                    rm -f "$_scoa_wtmp" 2>/dev/null
                    sys_cache_write "$scoa_cache_file" "true"
                    return 0
                    ;;
            esac
        done < "$_scoa_wfile"
        [ -n "$_scoa_wtmp" ] && rm -f "$_scoa_wtmp" 2>/dev/null
    fi

    sys_cache_write "$scoa_cache_file" "false"
    return 1
}
sys_check_pip_active() {
    scpa_pkg="$1"
    [ -z "$scpa_pkg" ] && return 1
    validate_pkg_name "$scpa_pkg" || return 1
    [ "${#scpa_pkg}" -gt 128 ] && return 1

    scpa_cache_file="$STATE_DIR/.cache.pip.$scpa_pkg"
    sys_cache_check "$scpa_cache_file" "$PIP_CACHE_TTL"
    if [ "$SYS_CACHE_HIT" = "true" ]; then
        [ "$SYS_CACHE_VALUE" = "true" ] && return 0
        return 1
    fi

    _scpa_tmp=""
    _scpa_file=""
    if [ "$PROTECT_CTX_READY" = "true" ] && [ "$PROTECT_CTX_PKG" = "$scpa_pkg" ] && [ -r "$PROTECT_CTX_ACTIVITY_FILE" ]; then
        _scpa_file="$PROTECT_CTX_ACTIVITY_FILE"
    else
        sys_now_uptime_s_update
        _scpa_tmp="$STATE_DIR/.pip.$$.$SYS_NOW_UPTIME_S"
        sys_dumpsys_safe 2 activity activities > "$_scpa_tmp" 2>/dev/null || :
        _scpa_file="$_scpa_tmp"
    fi

    scpa_countdown=0
    while IFS= read -r scpa_line; do
        if [ "$scpa_countdown" -gt 0 ]; then
            case "$scpa_line" in
                *"mWindowingMode=2"*|*"windowingMode=2"*|*"WINDOWING_MODE_PINNED"*|*"PINNED"*|*"pinned"*)
                    rm -f "$_scpa_tmp" 2>/dev/null
                    sys_cache_write "$scpa_cache_file" "true"
                    return 0
                    ;;
            esac
            scpa_countdown=$((scpa_countdown - 1))
        fi

        case "$scpa_line" in
            *"$scpa_pkg"*)
                scpa_countdown=40
                ;;
        esac
    done < "$_scpa_file"
    [ -n "$_scpa_tmp" ] && rm -f "$_scpa_tmp" 2>/dev/null

    _scpa_wtmp=""
    _scpa_wfile=""
    if [ "$PROTECT_CTX_READY" = "true" ] && [ "$PROTECT_CTX_PKG" = "$scpa_pkg" ] && [ -r "$PROTECT_CTX_WINDOW_FILE" ]; then
        _scpa_wfile="$PROTECT_CTX_WINDOW_FILE"
    else
        sys_now_uptime_s_update
        _scpa_wtmp="$STATE_DIR/.pip_wm.$$.$SYS_NOW_UPTIME_S"
        sys_dumpsys_safe 2 window windows > "$_scpa_wtmp" 2>/dev/null || :
        _scpa_wfile="$_scpa_wtmp"
    fi

    scpa_countdown=0
    while IFS= read -r scpa_wline; do
        if [ "$scpa_countdown" -gt 0 ]; then
            case "$scpa_wline" in
                *"mWindowingMode=2"*|*"windowingMode=2"*|*"WINDOWING_MODE_PINNED"*|*"PINNED"*|*"pinned"*)
                    rm -f "$_scpa_wtmp" 2>/dev/null
                    sys_cache_write "$scpa_cache_file" "true"
                    return 0
                    ;;
            esac
            scpa_countdown=$((scpa_countdown - 1))
        fi

        case "$scpa_wline" in
            *"$scpa_pkg"*)
                scpa_countdown=40
                ;;
        esac
    done < "$_scpa_wfile"
    [ -n "$_scpa_wtmp" ] && rm -f "$_scpa_wtmp" 2>/dev/null

    sys_cache_write "$scpa_cache_file" "false"
    return 1
}
sys_check_importance() {
    sci_pkg="$1"

    sci_states=""
    sys_now_uptime_s_update
    _sci_tmp="$STATE_DIR/.procstate.$$.$SYS_NOW_UPTIME_S"
    sys_dumpsys_safe 2 activity processes "$sci_pkg" > "$_sci_tmp" 2>/dev/null
    while IFS= read -r sci_line; do
        case "$sci_line" in
            *curProcState=*)
                _sci_rest="${sci_line#*curProcState=}"
                _sci_val="${_sci_rest%%[!0-9]*}"
                case "$_sci_val" in
                    ''|*[!0-9]*) ;;
                    *)
                        sci_states="${sci_states}${sci_states:+ }$_sci_val"
                        ;;
                esac
                ;;
        esac
    done < "$_sci_tmp"
    rm -f "$_sci_tmp" 2>/dev/null

    if [ -z "$sci_states" ]; then
        return 1
    fi

    for sci_s in $sci_states; do
        if [ "$sci_s" -le 6 ]; then
            return 0
        fi
    done

    return 1
}
sys_check_importance_cached() {
    _scic_pkg="$1"

    # 更新当前时间
    sys_now_uptime_s_update
    _scic_now="$SYS_NOW_UPTIME_S"

    # 检查缓存有效性
    if [ "$_SCIC_CACHE_PKG" = "$_scic_pkg" ] && \
       [ $((_scic_now - _SCIC_CACHE_UPTIME)) -lt "$_SCIC_CACHE_TTL" ]; then
        return "$_SCIC_CACHE_RESULT"
    fi

    # 缓存未命中，执行实际检测
    sys_check_importance "$_scic_pkg"
    _SCIC_CACHE_RESULT=$?
    _SCIC_CACHE_PKG="$_scic_pkg"
    _SCIC_CACHE_UPTIME="$_scic_now"
    return "$_SCIC_CACHE_RESULT"
}
sys_ctrl_bypass_charging() {
    if [ "$BYPASS_NODES_DETECTED" != "true" ]; then
        sys_detect_bypass_nodes
    fi

    scbc_enable="${1:-0}"
    case "$scbc_enable" in
        1) ;;
        *) scbc_enable=0 ;;
    esac

    scbc_success="false"
    scbc_snapshot="${STATE_DIR}/bypass_chg.snapshot"

    if [ "$scbc_enable" -eq 0 ]; then
        if [ -f "$scbc_snapshot" ]; then
            scbc_warned=0
            while IFS= read -r scbc_line; do
                [ -n "$scbc_line" ] || continue
                case "$scbc_line" in
                    *=*) ;;
                    *) continue ;;
                esac

                scbc_node="${scbc_line%%=*}"
                scbc_old="${scbc_line#*=}"
                case "$scbc_node" in
                    /sys/class/power_supply/*/*) ;;
                    *) continue ;;
                esac
                [ -w "$scbc_node" ] || continue

                if printf '%s\n' "$scbc_old" > "$scbc_node" 2>/dev/null; then
                    scbc_success="true"
                else
                    if [ "${LOG_MODE:-NONE}" = "DEBUG" ] && [ "$scbc_warned" -eq 0 ]; then
                        log W "⚠️ [旁路] 快照回滚失败（已限频）：$scbc_node"
                        scbc_warned=1
                    fi
                fi
            done < "$scbc_snapshot"

            io_safe_rm_rf "$scbc_snapshot"
        fi

        echo "$scbc_success"
        return 0
    fi

    scbc_snap_buf=""
    for scbc_node in $BYPASS_NODES; do
        case "$scbc_node" in
            /sys/class/power_supply/*/*) ;;
            *)
                if [ "${LOG_MODE:-NONE}" = "DEBUG" ] && [ "${BYPASS_NODE_SKIP_WARNED:-0}" -eq 0 ]; then
                    log W "⚠️ [旁路] 跳过非白名单节点: $scbc_node"
                    BYPASS_NODE_SKIP_WARNED=1
                fi
                continue
                ;;
        esac
        [ -r "$scbc_node" ] || continue
        [ -w "$scbc_node" ] || continue

        scbc_old=""
        if ! IFS= read -r scbc_old < "$scbc_node" 2>/dev/null; then
            continue
        fi

        scbc_base="${scbc_node##*/}"
        scbc_val=""
        case "$scbc_base" in
            input_suspend)
                if [ "$scbc_enable" -eq 1 ]; then scbc_val="1"; else scbc_val="0"; fi
                ;;
            charging_enabled|charge_enabled|battery_charging_enabled)
                if [ "$scbc_enable" -eq 1 ]; then scbc_val="0"; else scbc_val="1"; fi
                ;;
            charge_disable)
                if [ "$scbc_enable" -eq 1 ]; then scbc_val="1"; else scbc_val="0"; fi
                ;;
            *)
                continue
                ;;
        esac

        if printf '%s\n' "$scbc_val" > "$scbc_node" 2>/dev/null; then
            scbc_success="true"
            scbc_snap_buf="${scbc_snap_buf}${scbc_node}=${scbc_old}
"
        fi
    done

    if [ "$scbc_success" = "true" ]; then
        if ! printf '%s' "$scbc_snap_buf" > "$scbc_snapshot" 2>/dev/null; then
            io_safe_rm_rf "$scbc_snapshot"
        fi
    else
        [ -e "$scbc_snapshot" ] && io_safe_rm_rf "$scbc_snapshot"
    fi

    echo "$scbc_success"
}
sys_detect_bypass_nodes() {
    [ "$BYPASS_NODES_DETECTED" = "true" ] && return 0
    BYPASS_NODES_DETECTED="true"

    _sbn_nodes=""
    for _sbn_dir in /sys/class/power_supply/*; do
        [ -d "$_sbn_dir" ] || continue
        for _sbn_name in input_suspend charging_enabled charge_disable charge_enabled battery_charging_enabled; do
            _sbn_p="${_sbn_dir}/$_sbn_name"
            [ -w "$_sbn_p" ] || continue
            case " $_sbn_nodes " in
                *" $_sbn_p "*) ;;
                *) _sbn_nodes="${_sbn_nodes}${_sbn_nodes:+ }$_sbn_p" ;;
            esac
        done
    done

    [ -n "$_sbn_nodes" ] && BYPASS_NODES="$_sbn_nodes"
    return 0
}
sys_detect_cgroup_paths() {
    [ "$CGROUP_PATHS_DETECTED" = "true" ] && return 0
    CGROUP_PATHS_DETECTED="true"

    _scp_top=""
    for _scp_p in $CGROUP_TOP_CANDIDATES; do
        if [ -d "$_scp_p" ] && [ -w "$_scp_p/cgroup.procs" ]; then
            _scp_top="$_scp_p"
            break
        fi
    done
    [ -n "$_scp_top" ] && CGROUP_TOP_PATH="$_scp_top"

    _scp_bg=""
    for _scp_p in $CGROUP_BG_CANDIDATES; do
        if [ -d "$_scp_p" ] && [ -w "$_scp_p/cgroup.procs" ]; then
            _scp_bg="$_scp_p"
            break
        fi
    done
    [ -n "$_scp_bg" ] && CGROUP_BG_PATH="$_scp_bg"

    return 0
}
sys_detect_cgroup_freeze_v2() {
    _cdf_path=""
    _cdf_template=""
    _cdf_uid_part=""
    _cdf_uid=""
    _cdf_cur=""
    SYS_CG_DETECT_NOFILE_N=0
    SYS_CG_DETECT_NOWRITE_N=0
    SYS_CG_DETECT_WRITEFAIL_N=0
    SYS_CG_DETECT_NOWRITE_EX=""
    SYS_CG_DETECT_WRITEFAIL_EX=""

    for _cdf_path in \
        /sys/fs/cgroup/uid_*/cgroup.freeze \
        /sys/fs/cgroup/uid_*/pid_*/cgroup.freeze \
        /sys/fs/cgroup/app/uid_*/cgroup.freeze \
        /sys/fs/cgroup/app/uid_*/pid_*/cgroup.freeze \
        /sys/fs/cgroup/*/uid_*/cgroup.freeze \
        /sys/fs/cgroup/*/uid_*/pid_*/cgroup.freeze \
        /dev/cg2_bpf/uid_*/cgroup.freeze \
        /dev/cg2_bpf/uid_*/pid_*/cgroup.freeze \
        /dev/cg2_bpf/app/uid_*/cgroup.freeze \
        /dev/cg2_bpf/app/uid_*/pid_*/cgroup.freeze \
        /dev/cg2_bpf/*/uid_*/cgroup.freeze \
        /dev/cg2_bpf/*/uid_*/pid_*/cgroup.freeze \
        /dev/freezer/uid_*/cgroup.freeze \
        /dev/freezer/uid_*/pid_*/cgroup.freeze \
        /dev/freezer/app/uid_*/cgroup.freeze \
        /dev/freezer/app/uid_*/pid_*/cgroup.freeze \
        /dev/freezer/*/uid_*/cgroup.freeze \
        /dev/freezer/*/uid_*/pid_*/cgroup.freeze
    do
        if [ ! -f "$_cdf_path" ]; then
            SYS_CG_DETECT_NOFILE_N=$((SYS_CG_DETECT_NOFILE_N + 1))
            continue
        fi

        _cdf_uid_part="${_cdf_path##*/uid_}"
        _cdf_uid="${_cdf_uid_part%%/*}"
        case "$_cdf_uid" in
            ''|*[!0-9]*) _cdf_uid=0 ;;
        esac
        if [ "$_cdf_uid" -lt 10000 ]; then
            continue
        fi

        if [ ! -r "$_cdf_path" ] || [ ! -w "$_cdf_path" ]; then
            SYS_CG_DETECT_NOWRITE_N=$((SYS_CG_DETECT_NOWRITE_N + 1))
            _cdf_prev_is_uid0="false"
            case "$SYS_CG_DETECT_NOWRITE_EX" in
                */uid_0/cgroup.freeze) _cdf_prev_is_uid0="true" ;;
            esac
            if [ -z "$SYS_CG_DETECT_NOWRITE_EX" ] || { [ "$_cdf_prev_is_uid0" = "true" ] && [ "$_cdf_uid" -ge 10000 ]; }; then
                SYS_CG_DETECT_NOWRITE_EX="$_cdf_path"
            fi
            continue
        fi

        _cdf_cur=""
        if read -r _cdf_cur < "$_cdf_path" 2>/dev/null; then
            if printf '%s\n' "$_cdf_cur" > "$_cdf_path" 2>/dev/null; then
                _cdf_dir="${_cdf_path%/cgroup.freeze}"
                _cdf_root="${_cdf_dir%/uid_*}"
                _cdf_template="${_cdf_root}/uid_"
                break
            fi
        fi

        SYS_CG_DETECT_WRITEFAIL_N=$((SYS_CG_DETECT_WRITEFAIL_N + 1))
        _cdf_prev_is_uid0="false"
        case "$SYS_CG_DETECT_WRITEFAIL_EX" in
            */uid_0/cgroup.freeze) _cdf_prev_is_uid0="true" ;;
        esac
        if [ -z "$SYS_CG_DETECT_WRITEFAIL_EX" ] || { [ "$_cdf_prev_is_uid0" = "true" ] && [ "$_cdf_uid" -ge 10000 ]; }; then
            SYS_CG_DETECT_WRITEFAIL_EX="$_cdf_path"
        fi
    done

    if [ -n "$_cdf_template" ]; then
        CG_TEMPLATE="$_cdf_template"
        DETECTED_FREEZE_METHOD="CGROUP"
        return 0
    fi

    CG_TEMPLATE=""
    DETECTED_FREEZE_METHOD="SIGNAL"
    return 1
}
sys_cgroup_runtime_mark_success() {
    CG_RUNTIME_FAIL_COUNT=0
    CG_RUNTIME_FAIL_SINCE_UPTIME=0
    CG_RUNTIME_DISABLE_UNTIL_UPTIME=0
    return 0
}
sys_cgroup_runtime_mark_fail() {
    sys_now_uptime_s_update
    scgmf_now="${SYS_NOW_UPTIME_S:-0}"
    case "$scgmf_now" in
        ''|*[!0-9]*) return 0 ;;
    esac

    case "${CG_RUNTIME_FAIL_WINDOW_S:-60}" in
        ''|*[!0-9]*) CG_RUNTIME_FAIL_WINDOW_S=60 ;;
    esac
    case "${CG_RUNTIME_FAIL_THRESHOLD:-3}" in
        ''|*[!0-9]*) CG_RUNTIME_FAIL_THRESHOLD=3 ;;
    esac
    case "${CG_RUNTIME_DISABLE_S:-120}" in
        ''|*[!0-9]*) CG_RUNTIME_DISABLE_S=120 ;;
    esac
    case "${CG_RUNTIME_REDETECT_DELAY_S:-30}" in
        ''|*[!0-9]*) CG_RUNTIME_REDETECT_DELAY_S=30 ;;
    esac

    case "${CG_RUNTIME_FAIL_SINCE_UPTIME:-0}" in
        ''|*[!0-9]*) CG_RUNTIME_FAIL_SINCE_UPTIME=0 ;;
    esac
    case "${CG_RUNTIME_FAIL_COUNT:-0}" in
        ''|*[!0-9]*) CG_RUNTIME_FAIL_COUNT=0 ;;
    esac

    if [ "$CG_RUNTIME_FAIL_SINCE_UPTIME" -le 0 ] || [ $((scgmf_now - CG_RUNTIME_FAIL_SINCE_UPTIME)) -gt "$CG_RUNTIME_FAIL_WINDOW_S" ]; then
        CG_RUNTIME_FAIL_SINCE_UPTIME="$scgmf_now"
        CG_RUNTIME_FAIL_COUNT=1
    else
        CG_RUNTIME_FAIL_COUNT=$((CG_RUNTIME_FAIL_COUNT + 1))
    fi

    if [ "$CG_RUNTIME_FAIL_COUNT" -ge "$CG_RUNTIME_FAIL_THRESHOLD" ]; then
        CG_RUNTIME_DISABLE_UNTIL_UPTIME=$((scgmf_now + CG_RUNTIME_DISABLE_S))
        DETECTED_FREEZE_METHOD="SIGNAL"
        CG_TEMPLATE=""
        if [ -n "${STATE_DIR:-}" ]; then
            io_atomic_write_str "$STATE_DIR/cg.redetect.next_uptime" $((CG_RUNTIME_DISABLE_UNTIL_UPTIME + CG_RUNTIME_REDETECT_DELAY_S)) >/dev/null 2>&1 || :
        fi
    fi
    return 0
}
sys_env_warn_once_persist() {
    _sew_file="$1"
    shift
    [ -n "$_sew_file" ] || return 0
    if [ ! -f "$_sew_file" ]; then
        log W "$*"
        io_atomic_write_str "$_sew_file" "1" >/dev/null 2>&1 || :
    fi
    return 0
}
sys_env_detect_pkg_fallback() {
    _sed_order="${1:-}"
    _sed_settings_key="${2:-}"
    _sed_settings_mode="${3:-}"
    _sed_action="${4:-}"
    _sed_category="${5:-}"
    _sed_data="${6:-}"
    _sed_max_try="${7:-1}"
    _sed_timeout_raw="${8:-0}"

    SYS_ENV_DETECT_PKG_OUT=""
    SYS_ENV_DETECT_SETTINGS_RAW_OUT=""

    is_uint "$_sed_max_try" || _sed_max_try=1
    [ "$_sed_max_try" -lt 1 ] && _sed_max_try=1

    _sed_try=1
    while [ "$_sed_try" -le "$_sed_max_try" ]; do
        _sed_pkg=""

        for _sed_step in $_sed_order; do
            case "$_sed_step" in
                cmd)
                    if [ "${HAS_CMD_BIN:-false}" = "true" ] && [ -n "$_sed_action" ]; then
                        _sed_out=""
                        if [ -n "$_sed_category" ] && [ -n "$_sed_data" ]; then
                            _sed_out="$("$CMD_BIN" package resolve-activity -a "$_sed_action" -c "$_sed_category" -d "$_sed_data" 2>/dev/null)"
                        elif [ -n "$_sed_category" ]; then
                            _sed_out="$("$CMD_BIN" package resolve-activity -a "$_sed_action" -c "$_sed_category" 2>/dev/null)"
                        elif [ -n "$_sed_data" ]; then
                            _sed_out="$("$CMD_BIN" package resolve-activity -a "$_sed_action" -d "$_sed_data" 2>/dev/null)"
                        else
                            _sed_out="$("$CMD_BIN" package resolve-activity -a "$_sed_action" 2>/dev/null)"
                        fi
                        sys_resolve_packagename_from_output "$_sed_out" 2>/dev/null || :
                        _sed_pkg="${SYS_RESOLVE_PKG_OUT:-}"
                        [ -n "$_sed_pkg" ] && break
                    fi
                    ;;
                pm)
                    if [ "${HAS_PM_BIN:-false}" = "true" ] && [ -n "$_sed_action" ]; then
                        _sed_out=""
                        if [ -n "$_sed_category" ] && [ -n "$_sed_data" ]; then
                            _sed_out="$(pm resolve-activity -a "$_sed_action" -c "$_sed_category" -d "$_sed_data" 2>/dev/null)"
                        elif [ -n "$_sed_category" ]; then
                            _sed_out="$(pm resolve-activity -a "$_sed_action" -c "$_sed_category" 2>/dev/null)"
                        elif [ -n "$_sed_data" ]; then
                            _sed_out="$(pm resolve-activity -a "$_sed_action" -d "$_sed_data" 2>/dev/null)"
                        else
                            _sed_out="$(pm resolve-activity -a "$_sed_action" 2>/dev/null)"
                        fi
                        sys_resolve_packagename_from_output "$_sed_out" 2>/dev/null || :
                        _sed_pkg="${SYS_RESOLVE_PKG_OUT:-}"
                        [ -n "$_sed_pkg" ] && break
                    fi
                    ;;
                settings)
                    if [ "${HAS_SETTINGS_BIN:-false}" = "true" ] && [ -n "$_sed_settings_key" ]; then
                        SYS_ENV_DETECT_SETTINGS_RAW_OUT="$(settings get secure "$_sed_settings_key" 2>/dev/null)"
                        _sed_s="$SYS_ENV_DETECT_SETTINGS_RAW_OUT"
                        case "$_sed_settings_mode" in
                            component_pkg)
                                sys_trim_ws "${_sed_s%%/*}"
                                _sed_pkg="${SYS_TRIM_WS_OUT:-}"
                                ;;
                            home)
                                sys_trim_ws "$_sed_s"
                                _sed_s="${SYS_TRIM_WS_OUT:-}"
                                case "$_sed_s" in
                                    null|"") _sed_pkg="" ;;
                                    */*) _sed_pkg="${_sed_s%%/*}" ;;
                                    *) _sed_pkg="$_sed_s" ;;
                                esac
                                ;;
                            *)
                                sys_trim_ws "$_sed_s"
                                _sed_pkg="${SYS_TRIM_WS_OUT:-}"
                                ;;
                        esac
                        case "$_sed_pkg" in
                            null|"") _sed_pkg="" ;;
                        esac
                        [ -n "$_sed_pkg" ] && break
                    fi
                    ;;
            esac
        done

        if [ -n "$_sed_pkg" ]; then
            SYS_ENV_DETECT_PKG_OUT="$_sed_pkg"
            return 0
        fi

        if [ "$_sed_try" -ge "$_sed_max_try" ]; then
            break
        fi
        case "$_sed_timeout_raw" in
            0) break ;;
        esac
        sleep "$_sed_try"
        _sed_try=$(( _sed_try + 1 ))
    done

    SYS_ENV_DETECT_PKG_OUT=""
    return 1
}
sys_env_check_cgroup_fuse() {
    _secf_uptime="$1"
    is_uint "$_secf_uptime" || _secf_uptime=0

    is_uint "${CG_RUNTIME_DISABLE_UNTIL_UPTIME:-0}" || CG_RUNTIME_DISABLE_UNTIL_UPTIME=0
    if [ "$CG_RUNTIME_DISABLE_UNTIL_UPTIME" -gt 0 ] && [ "$_secf_uptime" -gt 0 ] && [ "$_secf_uptime" -lt "$CG_RUNTIME_DISABLE_UNTIL_UPTIME" ]; then
        _secf_warn_file="$STATE_DIR/cg.fuse.warned"
        if [ -n "${STATE_DIR:-}" ] && [ ! -f "$_secf_warn_file" ]; then
            _secf_left_s=$((CG_RUNTIME_DISABLE_UNTIL_UPTIME - _secf_uptime))
            log W "⚠️ [熔断] Cgroup 临时禁用中 | 剩余:${_secf_left_s}s | 期间强制 SIGNAL"
            io_atomic_write_quiet "$_secf_warn_file" "1"
        fi
        DETECTED_FREEZE_METHOD="SIGNAL"
        CG_TEMPLATE=""
    fi

    if [ "$_secf_uptime" -gt 0 ] && [ -f "$STATE_DIR/cg.redetect.next_uptime" ]; then
        _secf_redetect_next=0
        read -r _secf_redetect_next < "$STATE_DIR/cg.redetect.next_uptime" 2>/dev/null || _secf_redetect_next=0
        is_uint "$_secf_redetect_next" || _secf_redetect_next=0
        if [ "$_secf_redetect_next" -gt 0 ] && [ "$_secf_uptime" -ge "$_secf_redetect_next" ]; then
            rm -f "$STATE_DIR/cg.redetect.next_uptime" 2>/dev/null
            rm -f "$STATE_DIR/freeze.detect.config" "$STATE_DIR/freeze.detect.method" "$STATE_DIR/freeze.detect.template" 2>/dev/null
            rm -f "$STATE_DIR/cg.fuse.warned" 2>/dev/null
            FREEZE_DETECT_ONCE="false"
            FREEZE_DETECT_CONFIG=""
            CG_RUNTIME_FAIL_SINCE_UPTIME=0
            CG_RUNTIME_FAIL_COUNT=0
            CG_RUNTIME_DISABLE_UNTIL_UPTIME=0
        fi
    fi
}
sys_env_detect_key_apps() {
    _sedka_use_cache="$1"
    _sedka_now_uptime="$2"
    is_uint "$_sedka_now_uptime" || _sedka_now_uptime=0

    if [ "$_sedka_use_cache" = "true" ]; then
        DETECTED_LAUNCHER=""
        DETECTED_IME=""
        DETECTED_DIALER=""
        [ -f "$ENV_CACHE_LAUNCHER_FILE" ] && read -r DETECTED_LAUNCHER < "$ENV_CACHE_LAUNCHER_FILE" 2>/dev/null || DETECTED_LAUNCHER=""
        [ -f "$ENV_CACHE_IME_FILE" ] && read -r DETECTED_IME < "$ENV_CACHE_IME_FILE" 2>/dev/null || DETECTED_IME=""
        [ -f "$ENV_CACHE_DIALER_FILE" ] && read -r DETECTED_DIALER < "$ENV_CACHE_DIALER_FILE" 2>/dev/null || DETECTED_DIALER=""
        [ "$DETECTED_LAUNCHER" = "-" ] && DETECTED_LAUNCHER=""
        [ "$DETECTED_IME" = "-" ] && DETECTED_IME=""
        [ "$DETECTED_DIALER" = "-" ] && DETECTED_DIALER=""
        [ -n "$DETECTED_LAUNCHER" ] && validate_pkg_name "$DETECTED_LAUNCHER" || DETECTED_LAUNCHER=""
        [ -n "$DETECTED_IME" ] && validate_pkg_name "$DETECTED_IME" || DETECTED_IME=""
        [ -n "$DETECTED_DIALER" ] && validate_pkg_name "$DETECTED_DIALER" || DETECTED_DIALER=""
        return 0
    fi

    _sedka_prev_launcher="${DETECTED_LAUNCHER:-}"
    _sedka_prev_ime="${DETECTED_IME:-}"
    _sedka_prev_dialer="${DETECTED_DIALER:-}"

    DETECTED_LAUNCHER=""
    _sedka_home_settings=""
    sys_env_detect_pkg_fallback \
        "cmd pm settings" \
        "default_home_app" \
        "home" \
        "android.intent.action.MAIN" \
        "android.intent.category.HOME" \
        "" \
        3 \
        "${ENV_DETECT_TIMEOUT:-30}" \
        >/dev/null 2>&1 || :
    DETECTED_LAUNCHER="${SYS_ENV_DETECT_PKG_OUT:-}"
    _sedka_home_settings="$SYS_ENV_DETECT_SETTINGS_RAW_OUT"
    sys_trim_ws "$_sedka_home_settings"
    _sedka_home_settings="${SYS_TRIM_WS_OUT:-}"

    if [ -z "$DETECTED_LAUNCHER" ] && [ -z "$_sedka_prev_launcher" ] && [ -n "${STATE_DIR:-}" ]; then
        _sedka_warn="$STATE_DIR/home.resolve.warned"
        if [ ! -f "$_sedka_warn" ]; then
            _sedka_err_log=""
            if [ "$HAS_CMD_BIN" = "true" ]; then
                _sedka_err_full="$("$CMD_BIN" package resolve-activity -a android.intent.action.MAIN -c android.intent.category.HOME 2>&1)"
                sys_now_uptime_s_update
                _sedka_err_tmp="$STATE_DIR/.home_resolve_err.$$.$SYS_NOW_UPTIME_S"
                if printf '%s\n' "$_sedka_err_full" > "$_sedka_err_tmp" 2>/dev/null; then
                    IFS= read -r _sedka_err_log < "$_sedka_err_tmp" 2>/dev/null || _sedka_err_log=""
                    rm -f "$_sedka_err_tmp" 2>/dev/null
                else
                    rm -f "$_sedka_err_tmp" 2>/dev/null
                    _sedka_err_log=""
                fi
            fi
            sys_env_warn_once_persist "$_sedka_warn" "⚠️ [环境] 桌面探测失败: default_home_app(settings)=${_sedka_home_settings:-null} | cmd_err=${_sedka_err_log:-none}"
        fi
    fi

    DETECTED_IME=""
    _sedka_ime_out=""
    sys_env_detect_pkg_fallback \
        "settings" \
        "default_input_method" \
        "component_pkg" \
        "" \
        "" \
        "" \
        1 \
        0 \
        >/dev/null 2>&1 || :
    DETECTED_IME="${SYS_ENV_DETECT_PKG_OUT:-}"
    _sedka_ime_out="$SYS_ENV_DETECT_SETTINGS_RAW_OUT"

    if [ -z "$DETECTED_IME" ] || [ "$DETECTED_IME" = "null" ]; then
        DETECTED_IME=""
        if [ -z "$_sedka_prev_ime" ]; then
            _sedka_warn="$STATE_DIR/ime.resolve.warned"
            if [ ! -f "$_sedka_warn" ]; then
                sys_env_warn_once_persist "$_sedka_warn" "⚠️ [环境] 输入法探测失败: default_input_method=${_sedka_ime_out:-?}"
            fi
        fi
    fi

    DETECTED_DIALER=""
    _sedka_dialer_out=""
    sys_env_detect_pkg_fallback \
        "cmd pm settings" \
        "dialer_default_application" \
        "pkg" \
        "android.intent.action.DIAL" \
        "" \
        "tel:10086" \
        1 \
        0 \
        >/dev/null 2>&1 || :
    DETECTED_DIALER="${SYS_ENV_DETECT_PKG_OUT:-}"
    _sedka_dialer_out="$SYS_ENV_DETECT_SETTINGS_RAW_OUT"

    if [ -z "$DETECTED_DIALER" ] && [ -z "$_sedka_prev_dialer" ]; then
        _sedka_warn="$STATE_DIR/dial.resolve.warned"
        if [ ! -f "$_sedka_warn" ]; then
            sys_env_warn_once_persist "$_sedka_warn" "⚠️ [环境] 拨号探测失败: dialer_default_application=${_sedka_dialer_out:-?}"
        fi
    fi
}
sys_detect_key_apps_lazy() {
    [ "$ENV_KEY_APPS_DETECTED" = "true" ] && return 0

    # 执行实际检测（使用缓存模式，避免 Fork）
    sys_env_detect_key_apps "true" "0"
    ENV_KEY_APPS_DETECTED="true"
}
sys_env_update_cache() {
    _seuc_uptime="$1"
    is_uint "$_seuc_uptime" || _seuc_uptime=0
    [ "$_seuc_uptime" -le 0 ] && return 0

    _seuc_launcher="${DETECTED_LAUNCHER:-}"
    _seuc_ime="${DETECTED_IME:-}"
    _seuc_dialer="${DETECTED_DIALER:-}"
    [ -n "$_seuc_launcher" ] || _seuc_launcher="-"
    [ -n "$_seuc_ime" ] || _seuc_ime="-"
    [ -n "$_seuc_dialer" ] || _seuc_dialer="-"
    _seuc_packed="${_seuc_launcher}|${_seuc_ime}|${_seuc_dialer}"

    _seuc_last=""
    [ -f "$STATE_DIR/env.last" ] && read -r _seuc_last < "$STATE_DIR/env.last" 2>/dev/null || _seuc_last=""
    if [ "$_seuc_packed" != "$_seuc_last" ]; then
        io_atomic_write_str "$STATE_DIR/env.last" "$_seuc_packed" >/dev/null 2>&1 || :
    fi

    io_atomic_write_str "$ENV_CACHE_UPTIME_FILE" "$_seuc_uptime" >/dev/null 2>&1 || :
    io_atomic_write_str "$ENV_CACHE_LAUNCHER_FILE" "$_seuc_launcher" >/dev/null 2>&1 || :
    io_atomic_write_str "$ENV_CACHE_IME_FILE" "$_seuc_ime" >/dev/null 2>&1 || :
    io_atomic_write_str "$ENV_CACHE_DIALER_FILE" "$_seuc_dialer" >/dev/null 2>&1 || :
}
sys_env_detect_capabilities() {
    is_uint "$DOZE_DETECT_NEXT_UPTIME" || DOZE_DETECT_NEXT_UPTIME=0
    if [ "$HAS_DOZE_CMD" != "true" ] && [ "${ENABLE_DOZE:-false}" = "true" ]; then
        _sedc_up_line=""
        _sedc_up_s="0"
        if read -r _sedc_up_line < "/proc/uptime" 2>/dev/null; then
            _sedc_up_s="${_sedc_up_line%%.*}"
        fi
        is_uint "$_sedc_up_s" || _sedc_up_s="0"

        if [ "$DOZE_DETECT_NEXT_UPTIME" -le 0 ] || [ "$_sedc_up_s" -ge "$DOZE_DETECT_NEXT_UPTIME" ]; then
            if [ "$HAS_DUMPSYS_BIN" = "true" ] && sys_dumpsys_safe 2 deviceidle help >/dev/null 2>&1; then
                HAS_DOZE_CMD="true"
                DOZE_DETECT_NEXT_UPTIME=0
            else
                DOZE_DETECT_NEXT_UPTIME=$(( _sedc_up_s + 300 ))
            fi
        fi
    fi

    _sedc_mem_total_kb=0
    while read -r _sedc_line; do
        case "$_sedc_line" in
            MemTotal:*)
                _sedc_mem_total_kb="${_sedc_line#MemTotal:}"
                sys_ws_first_token "$_sedc_mem_total_kb"
                _sedc_mem_total_kb="${SYS_WS_FIRST_TOKEN_OUT:-}"
                break
                ;;
        esac
    done < "/proc/meminfo"

    is_uint "$_sedc_mem_total_kb" || _sedc_mem_total_kb=0
    [ "$_sedc_mem_total_kb" -le 0 ] && return 0

    _sedc_mem_total_gb=$((_sedc_mem_total_kb / 1024 / 1024))

    if [ "$_sedc_mem_total_gb" -le 8 ]; then
        MEM_THRESHOLD_KB=$((_sedc_mem_total_kb / 10))
    elif [ "$_sedc_mem_total_gb" -lt 16 ]; then
        MEM_THRESHOLD_KB=$((_sedc_mem_total_kb * 15 / 100))
    else
        MEM_THRESHOLD_KB=$((_sedc_mem_total_kb / 10))
        [ "$MEM_THRESHOLD_KB" -gt "$MEM_THRESHOLD_MAX_KB" ] && MEM_THRESHOLD_KB="$MEM_THRESHOLD_MAX_KB"
    fi
}
sys_detect_appops_capability() {
    [ -n "$DEVICE_HAS_RUN_ANY_IN_BG" ] && return 0  # 已检测
    DEVICE_HAS_RUN_ANY_IN_BG="false"
    [ "${HAS_CMD_BIN:-false}" = "true" ] || return 0
    # 使用 android 包测试（系统包，始终存在）
    if "$CMD_BIN" appops get android RUN_ANY_IN_BACKGROUND >/dev/null 2>&1; then
        DEVICE_HAS_RUN_ANY_IN_BG="true"
    fi
}
sys_env_detect_freeze_method() {
    [ "$FREEZE_DETECT_ONCE" = "true" ] && [ "$FREEZE_DETECT_CONFIG" = "$FREEZE_METHOD" ] && return 0

    _sedfm_cache_ok="false"
    if [ -n "${STATE_DIR:-}" ] && [ -f "$STATE_DIR/freeze.detect.config" ]; then
        _sedfm_fc=""
        read -r _sedfm_fc < "$STATE_DIR/freeze.detect.config" 2>/dev/null || _sedfm_fc=""
        if [ "$_sedfm_fc" = "$FREEZE_METHOD" ] && [ -f "$STATE_DIR/freeze.detect.method" ]; then
            _sedfm_fm=""
            read -r _sedfm_fm < "$STATE_DIR/freeze.detect.method" 2>/dev/null || _sedfm_fm=""
            case "$_sedfm_fm" in
                CGROUP)
                    _sedfm_ft=""
                    [ -f "$STATE_DIR/freeze.detect.template" ] && read -r _sedfm_ft < "$STATE_DIR/freeze.detect.template" 2>/dev/null || _sedfm_ft=""
                    if [ -n "$_sedfm_ft" ]; then
                        DETECTED_FREEZE_METHOD="CGROUP"
                        CG_TEMPLATE="$_sedfm_ft"
                        _sedfm_cache_ok="true"
                    fi
                    ;;
                SIGNAL)
                    DETECTED_FREEZE_METHOD="SIGNAL"
                    CG_TEMPLATE=""
                    _sedfm_cache_ok="true"
                    ;;
            esac
        fi
    fi

    if [ "$_sedfm_cache_ok" != "true" ]; then
        DETECTED_FREEZE_METHOD="SIGNAL"
        CG_TEMPLATE=""

        case "$FREEZE_METHOD" in
            SIGNAL) : ;;
            AUTO|*)
                if ! sys_detect_cgroup_freeze_v2 >/dev/null 2>&1; then
                    _sedfm_warn_file="$STATE_DIR/cg.detect.fail.warned"
                    if [ -n "${STATE_DIR:-}" ] && [ ! -f "$_sedfm_warn_file" ]; then
                        _sedfm_nowrite_ex="${SYS_CG_DETECT_NOWRITE_EX:-none}"
                        _sedfm_writefail_ex="${SYS_CG_DETECT_WRITEFAIL_EX:-none}"
                        log W "⚠️ [探测] Cgroup freeze 不可用，已回退 SIGNAL | 不存在:${SYS_CG_DETECT_NOFILE_N:-0} | 不可写:${SYS_CG_DETECT_NOWRITE_N:-0}(例:$_sedfm_nowrite_ex) | 写0失败:${SYS_CG_DETECT_WRITEFAIL_N:-0}(例:$_sedfm_writefail_ex) | 说明:例为探测样例路径，不代表应用UID"
                        io_atomic_write_str "$_sedfm_warn_file" "1" >/dev/null 2>&1 || :
                    fi
                fi
                ;;
        esac

        FREEZE_DETECT_ONCE="true"
        FREEZE_DETECT_CONFIG="$FREEZE_METHOD"

        if [ "${PHOTON_ROLE:-}" = "monitor" ] && [ -n "${STATE_DIR:-}" ]; then
            io_atomic_write_str "$STATE_DIR/freeze.detect.config" "$FREEZE_METHOD" >/dev/null 2>&1 || :
            io_atomic_write_str "$STATE_DIR/freeze.detect.method" "$DETECTED_FREEZE_METHOD" >/dev/null 2>&1 || :
            io_atomic_write_str "$STATE_DIR/freeze.detect.template" "$CG_TEMPLATE" >/dev/null 2>&1 || :
        fi
    else
        FREEZE_DETECT_ONCE="true"
        FREEZE_DETECT_CONFIG="$FREEZE_METHOD"
    fi
}
sys_detect_environment() {
    sys_init_users
    sys_init_pkg_hash  # OPT-A02: 初始化包名哈希表
    sys_detect_cgroup_paths
    sys_detect_bypass_nodes
    sys_detect_tools_once

    sys_now_uptime_s_update
    sde_now_uptime="${SYS_NOW_UPTIME_S:-0}"
    is_uint "$sde_now_uptime" || sde_now_uptime=0

    sys_env_check_cgroup_fuse "$sde_now_uptime"

    sde_use_cache="false"
    sde_ttl="${ENV_DETECT_TTL:-0}"
    is_uint "$sde_ttl" || sde_ttl=0
    if [ "${PHOTON_ROLE:-}" != "monitor" ] && [ "$sde_ttl" -gt 0 ] && [ "$sde_now_uptime" -gt 0 ] && [ -f "$ENV_CACHE_UPTIME_FILE" ]; then
        sde_cache_uptime=0
        read -r sde_cache_uptime < "$ENV_CACHE_UPTIME_FILE" 2>/dev/null || sde_cache_uptime=0
        is_uint "$sde_cache_uptime" || sde_cache_uptime=0
        if [ "$sde_cache_uptime" -gt 0 ] && [ $((sde_now_uptime - sde_cache_uptime)) -lt "$sde_ttl" ]; then
            sde_use_cache="true"
        fi
    fi

    # OPT-L01: Monitor 角色立即检测并更新缓存，Worker 角色惰性检测
    if [ "${PHOTON_ROLE:-}" = "monitor" ]; then
        sys_env_detect_key_apps "$sde_use_cache" "$sde_now_uptime"
        ENV_KEY_APPS_DETECTED="true"
        sys_env_update_cache "$sde_now_uptime"
    else
        # Worker 角色：重置标记，延迟到首次需要时检测
        ENV_KEY_APPS_DETECTED="false"
    fi

    sys_env_detect_capabilities
    sys_detect_appops_capability  # OPT-F05: 检测 RUN_ANY_IN_BACKGROUND 支持

    sys_detect_charge_state
    _sde_charge_new="${SYS_CHARGE_STATE_OUT:-false}"
    case "$_sde_charge_new" in
        true) ;;
        *) _sde_charge_new="false" ;;
    esac

    _sde_charge_old=""
    [ -f "$STATE_DIR/charge.state" ] && read -r _sde_charge_old < "$STATE_DIR/charge.state" 2>/dev/null || _sde_charge_old=""
    if [ "$_sde_charge_new" != "$_sde_charge_old" ]; then
        io_atomic_write_str "$STATE_DIR/charge.state" "$_sde_charge_new" >/dev/null 2>&1 || :
    fi

    sys_env_detect_freeze_method
}
sys_has_active_worker() {
    shaw_pkg="$1"

    for shaw_worker_file in "$WORKER_DIR"/"${shaw_pkg}"_*; do
        [ ! -f "$shaw_worker_file" ] && continue

        shaw_worker_pid=""
        shaw_worker_st=""
        read -r shaw_worker_pid shaw_worker_st < "$shaw_worker_file" 2>/dev/null || shaw_worker_pid=""
        is_uint "$shaw_worker_pid" || { rm -f "$shaw_worker_file" 2>/dev/null; continue; }
        is_uint_nz "$shaw_worker_st" || { rm -f "$shaw_worker_file" 2>/dev/null; continue; }

        if [ -d "/proc/$shaw_worker_pid" ]; then
            shaw_cur_st=""
            sys_pid_starttime_ticks "$shaw_worker_pid" 2>/dev/null || :
            shaw_cur_st="$SYS_PID_STARTTIME_OUT"
        else
            shaw_cur_st=""
        fi
        if [ -n "$shaw_cur_st" ] && [ "$shaw_cur_st" = "$shaw_worker_st" ]; then
            return 0
        else
            rm -f "$shaw_worker_file" 2>/dev/null
        fi
    done

    return 1
}
sys_doze_fail_record() {
    _dfr_type="${1:-}"
    _dfr_deep="${2:-}"
    _dfr_light="${3:-}"
    _dfr_reason="${4:-}"
    _dfr_power="${5:-}"
    [ -n "$STATE_DIR" ] || return 0

    sys_now_uptime_s_update
    _dfr_uptime="${SYS_NOW_UPTIME_S:-0}"

    _dfr_screen=""
    [ -f "$STATE_DIR/screen.state" ] && read -r _dfr_screen < "$STATE_DIR/screen.state" 2>/dev/null || _dfr_screen=""
    _dfr_charge=""
    [ -f "$STATE_DIR/charge.state" ] && read -r _dfr_charge < "$STATE_DIR/charge.state" 2>/dev/null || _dfr_charge=""

    _dfr_line="uptime=${_dfr_uptime} type=${_dfr_type:-?} deep=${_dfr_deep:-?} light=${_dfr_light:-?} screen=${_dfr_screen:-?} charge=${_dfr_charge:-?}"
    [ -n "$_dfr_reason" ] && _dfr_line="${_dfr_line} reason=$_dfr_reason"
    [ -n "$_dfr_power" ] && _dfr_line="${_dfr_line} power=$_dfr_power"

    io_atomic_write_str "$STATE_DIR/doze.fail.last" "$_dfr_line" >/dev/null 2>&1 || :
    return 0
}
sys_doze_power_summary() {
    [ "$HAS_DUMPSYS_BIN" = "true" ] || { echo ""; return 0; }
    [ -n "$STATE_DIR" ] || { echo ""; return 0; }

    sys_now_uptime_s_update
    _dps_tmp="$STATE_DIR/.doze.power.$$.$SYS_NOW_UPTIME_S"
    sys_dumpsys_safe 2 power > "$_dps_tmp" 2>/dev/null || :

    _dps_sum=""
    _dps_n=0
    if [ -f "$_dps_tmp" ]; then
        while IFS= read -r _dps_line; do
            case "$_dps_line" in
                *"mWakefulness="*|*"Wake Locks:"*|*"WakeLock"*|*"Suspend Blockers"*|*"Locks held:"*)
                    sys_ltrim_ws "$_dps_line"
                    _dps_line="${SYS_LTRIM_WS_OUT:-}"
                    _dps_sum="${_dps_sum}${_dps_sum:+;}${_dps_line}"
                    _dps_n=$(( _dps_n + 1 ))
                    [ "$_dps_n" -ge 8 ] && break
                    ;;
            esac
        done < "$_dps_tmp"
        rm -f "$_dps_tmp" 2>/dev/null
    fi

    echo "$_dps_sum"
    return 0
}
sys_doze_effective_type() {
    _det_type="${DOZE_TYPE:-deep}"
    [ "$_det_type" = "deep" ] || { echo "$_det_type"; return 0; }
    [ -n "$STATE_DIR" ] || { echo "$_det_type"; return 0; }

    sys_now_uptime_s_update
    _det_now="${SYS_NOW_UPTIME_S:-0}"
    case "$_det_now" in
        ''|*[!0-9]*) _det_now=0 ;;
    esac

    _det_until_file="$STATE_DIR/doze.force.light.until"
    _det_until=0
    [ -f "$_det_until_file" ] && read -r _det_until < "$_det_until_file" 2>/dev/null || _det_until=0
    case "$_det_until" in
        ''|*[!0-9]*) _det_until=0 ;;
    esac

    if [ "$_det_now" -gt 0 ] && [ "$_det_until" -gt "$_det_now" ]; then
        echo "light"
        return 0
    fi

    [ "$_det_until" -gt 0 ] && rm -f "$_det_until_file" 2>/dev/null
    echo "$_det_type"
    return 0
}
sys_doze_fail_bump() {
    [ -n "$STATE_DIR" ] || return 0

    sys_now_uptime_s_update
    _dfb_now="${SYS_NOW_UPTIME_S:-0}"
    case "$_dfb_now" in
        ''|*[!0-9]*) return 0 ;;
    esac

    _dfb_win_s="$DOZE_FAIL_WINDOW_S"
    _dfb_th="$DOZE_FAIL_THRESHOLD"
    _dfb_force_s="$DOZE_FAIL_FORCE_S"

    _dfb_start_file="$STATE_DIR/doze.fail.win.start"
    _dfb_count_file="$STATE_DIR/doze.fail.win.count"
    _dfb_start=0
    _dfb_count=0
    [ -f "$_dfb_start_file" ] && read -r _dfb_start < "$_dfb_start_file" 2>/dev/null || _dfb_start=0
    [ -f "$_dfb_count_file" ] && read -r _dfb_count < "$_dfb_count_file" 2>/dev/null || _dfb_count=0
    case "$_dfb_start" in
        ''|*[!0-9]*) _dfb_start=0 ;;
    esac
    case "$_dfb_count" in
        ''|*[!0-9]*) _dfb_count=0 ;;
    esac

    if [ "$_dfb_start" -le 0 ] || [ $(( _dfb_now - _dfb_start )) -gt "$_dfb_win_s" ]; then
        _dfb_start="$_dfb_now"
        _dfb_count=1
    else
        _dfb_count=$(( _dfb_count + 1 ))
    fi

    io_atomic_write_str "$_dfb_start_file" "$_dfb_start" >/dev/null 2>&1 || :
    io_atomic_write_str "$_dfb_count_file" "$_dfb_count" >/dev/null 2>&1 || :

    if [ "${DOZE_TYPE:-deep}" = "deep" ] && [ "$_dfb_count" -ge "$_dfb_th" ]; then
        _dfb_until=$(( _dfb_now + _dfb_force_s ))
        io_atomic_write_str "$STATE_DIR/doze.force.light.until" "$_dfb_until" >/dev/null 2>&1 || :
    fi
    return 0
}
sys_logcat_parse_clean_pkg() {
    LOGCAT_PARSE_CLEAN_PKG_OUT="$1"
    LOGCAT_PARSE_CLEAN_PKG_OUT="${LOGCAT_PARSE_CLEAN_PKG_OUT%%\}*}"
    LOGCAT_PARSE_CLEAN_PKG_OUT="${LOGCAT_PARSE_CLEAN_PKG_OUT%%:*}"
    LOGCAT_PARSE_CLEAN_PKG_OUT="${LOGCAT_PARSE_CLEAN_PKG_OUT%% *}"
    sys_ltrim_ws "$LOGCAT_PARSE_CLEAN_PKG_OUT"
    LOGCAT_PARSE_CLEAN_PKG_OUT="${SYS_LTRIM_WS_OUT:-}"
}
sys_logcat_parse_extract_after_user_prefix() {
    LOGCAT_PARSE_USER_PREFIX_OUT=""
    case "$1" in
        *" u"[0-9]*" "*)
            _lpeu_temp="${1#* u}"
            _lpeu_temp="${_lpeu_temp#*[0-9] }"
            LOGCAT_PARSE_USER_PREFIX_OUT="${_lpeu_temp%%/*}"
            ;;
        *"u"[0-9]*" "*)
            _lpeu_temp="${1#*u}"
            _lpeu_temp="${_lpeu_temp#*[0-9] }"
            LOGCAT_PARSE_USER_PREFIX_OUT="${_lpeu_temp%%/*}"
            ;;
    esac
}
sys_logcat_parse_extract_pkg() {
    lpe_line="$1"
    lpe_pkg=""
    lpe_event=""
    case "$lpe_line" in
        *"wm_set_resumed_activity"*)
            lpe_event="wm_set_resumed_activity"
            lpe_temp="${lpe_line#*[[]}"
            lpe_temp="${lpe_temp#*,}"
            lpe_pkg="${lpe_temp%%/*}"
            ;;
        *" Displayed "*)
            lpe_event="Displayed"
            lpe_temp="${lpe_line#* Displayed }"
            lpe_temp="${lpe_temp%%:*}"
            lpe_pkg="${lpe_temp%%/*}"
            ;;
        *"next-top-activity"*)
            lpe_event="next-top-activity"
            lpe_temp="${lpe_line#*next-top-activity \{}"
            lpe_temp="${lpe_temp%%\}*}"
            lpe_pkg="${lpe_temp%%/*}"
            ;;
        *"cmp="*)
            lpe_event="cmp="
            lpe_temp="${lpe_line#*cmp=}"
            lpe_pkg="${lpe_temp%%/*}"
            ;;
        *"->startActivity"*|*"-> startActivity"*)
            lpe_event="->startActivity"
            case "$lpe_line" in
                *"ActivityRecord{"*)
                    lpe_temp="${lpe_line#*ActivityRecord\{}"
                    sys_logcat_parse_extract_after_user_prefix "$lpe_temp"
                    lpe_pkg="$LOGCAT_PARSE_USER_PREFIX_OUT"
                    [ -z "$lpe_pkg" ] && lpe_pkg="${lpe_temp%%/*}"
                    ;;
            esac
            ;;
        *"realActivity="*)
            lpe_event="realActivity="
            lpe_temp="${lpe_line#*realActivity=}"
            lpe_pkg="${lpe_temp%%/*}"
            ;;
        *"Input focus has changed to"*|*"Focus entering"*)
            lpe_event="InputFocus"
            case "$lpe_line" in *"null"*) return 1 ;; esac
            sys_logcat_parse_extract_after_user_prefix "$lpe_line"
            lpe_pkg="$LOGCAT_PARSE_USER_PREFIX_OUT"
            ;;
        *"setFocusedApp"*|*"Set focused app"*)
            lpe_event="SetFocused"
            case "$lpe_line" in
                *"Package{"*)
                    lpe_temp="${lpe_line#*Package\{}"
                    sys_logcat_parse_extract_after_user_prefix "$lpe_temp"
                    lpe_pkg="$LOGCAT_PARSE_USER_PREFIX_OUT"
                    ;;
                *"ActivityRecord{"*)
                    lpe_temp="${lpe_line#*ActivityRecord\{}"
                    sys_logcat_parse_extract_after_user_prefix "$lpe_temp"
                    lpe_pkg="$LOGCAT_PARSE_USER_PREFIX_OUT"
                    ;;
            esac
            ;;
        *)
            return 1
            ;;
    esac
    if [ -n "$lpe_pkg" ]; then
        sys_logcat_parse_clean_pkg "$lpe_pkg"
        lpe_pkg="$LOGCAT_PARSE_CLEAN_PKG_OUT"
    fi
    if [ -n "$lpe_pkg" ] && [ -n "$lpe_event" ]; then
        LOGCAT_PARSE_PKG_OUT="$lpe_pkg"
        # shellcheck disable=SC2034
        LOGCAT_PARSE_EVENT_OUT="$lpe_event"
        return 0
    fi
    return 1
}


# ============================================================================
# PART 3: 冻结引擎
# ============================================================================
mod_freezer__validate_args() {
    [ -z "$mff_pkg" ] && return 1
    validate_pkg_name "$mff_pkg" || return 1
    [ "$ENABLE_FREEZER" != "true" ] && return 1

    mff_lock_dir="$LOCK_BASE_DIR/pkg.$mff_pkg.lock"
    if ! lock_acquire_dir "$mff_lock_dir" 30 "freeze"; then
        return 1
    fi

    # shellcheck disable=SC2034  # eval 间接读写 (debug_timer_start/end)
    mff_debug_t0=""
    # shellcheck disable=SC2034
    mff_dbg_pid_t0=""
    # shellcheck disable=SC2034
    mff_dbg_op_t0=""
    mff_dbg_pid_dt=""
    mff_dbg_op_dt=""
    mff_dbg_op_t0_ms=""
    mff_dbg_op_dt_ms=""
    mff_dbg_op_appops_ms=0
    mff_dbg_op_cgroup_ms=0
    mff_dbg_op_signal_ms=0
    mff_dbg_op_trim_ms=0
    mff_dbg_slept2="false"
    mff_dbg_trim_n=0
    debug_timer_start mff_debug_t0

    if [ -n "$mff_expect_token" ]; then
        mff_cur_token=""
        [ -f "$STATE_DIR/$mff_pkg.token" ] && read -r mff_cur_token < "$STATE_DIR/$mff_pkg.token" 2>/dev/null
        if [ "$mff_expect_token" != "$mff_cur_token" ]; then
            if [ "${LOG_MODE:-NONE}" = "DEBUG" ] && sys_should_log_token_invalid "$mff_pkg"; then
                log D "🔄 [Worker] Token 失效(锁内) | pkg=$mff_pkg"
            fi
            lock_release_dir "$mff_lock_dir"
            return 1
        fi
    fi

    mff_is_recheck="false"
    [ "$mff_force_lock" = "RECHECK" ] && mff_is_recheck="true"

    mff_has_cache="false"
    [ -f "$CACHE_DIR/$mff_pkg" ] && mff_has_cache="true"

    mff_defer_file="$DEFER_DIR/$mff_pkg"

    return 0
}
mod_freezer__recheck_unfreeze_if_needed() {
    if [ "${mff_is_recheck:-false}" = "true" ] && [ "${mff_has_cache:-false}" = "true" ]; then
        lock_release_dir "$mff_lock_dir"
        mod_freezer_unfreeze "$mff_pkg"
        return 0
    fi
    return 1
}
mod_freezer__check_foreground() {
    debug_timer_start mff_dbg_pid_t0
    # OPT-A03: 使用合并接口，在单次 /proc 遍历中同时收集普通 PID 和 isolated PID
    sys_get_pids_update_with_isolated "$mff_pkg" "$mff_uids" "$PID_CACHE_TTL_S"
    mff_pids="$SYS_GET_PIDS_OUT"

    # OPT-A03: 直接使用 sys_get_pids_update 输出的 isolated PID，无需再次遍历
    [ -n "$SYS_GET_PIDS_ISOLATED_OUT" ] && mff_pids="$mff_pids $SYS_GET_PIDS_ISOLATED_OUT"

    # FR-4: 已移除线程遍历逻辑
    # 原因: Cgroup 冻结是进程级别的，会自动冻结所有线程，无需单独处理
    # 原实现遍历 /proc/[pid]/task/ 收集线程 ID，导致 PID 列表膨胀
    # 如需检测 fork 子进程，应使用 sys_is_fork_escaped_proc 检查 PPid

    mff_has_oom_zero="false"
    mff_score=""

    if [ "$mff_is_foreground" != "true" ] && [ -n "$mff_pids" ]; then
        for mff_pid in $mff_pids; do
            if [ -f "/proc/$mff_pid/oom_score_adj" ]; then
                mff_score=""
                read -r mff_score < "/proc/$mff_pid/oom_score_adj" 2>/dev/null
                if [ "$mff_score" = "0" ]; then
                    mff_has_oom_zero="true"
                    break
                fi
            fi
        done
    fi
    debug_timer_end mff_dbg_pid_t0 mff_dbg_pid_dt

    mff_need_sleep_recheck="false"
    if [ "$mff_is_foreground" = "true" ]; then
        mff_need_sleep_recheck="true"
    elif [ "$mff_has_oom_zero" = "true" ]; then
        mff_fg_cached=""
        [ -f "$STATE_DIR/monitor.fg" ] && read -r mff_fg_cached < "$STATE_DIR/monitor.fg" 2>/dev/null || mff_fg_cached=""
        if [ -n "$mff_fg_cached" ] && [ "$mff_pkg" = "$mff_fg_cached" ]; then
            if [ "$LAST_LOG_PKG" != "$mff_pkg" ]; then
                log I "🛡️ [维持] $mff_pkg | 状态:前台活跃 (监控确认)"
                LAST_LOG_PKG="$mff_pkg"
            fi
            rm -f "$mff_defer_file" 2>/dev/null
            if mod_freezer__recheck_unfreeze_if_needed; then
                return 1
            fi
            lock_release_dir "$mff_lock_dir"
            return 1
        fi

        mff_gap_s="${FREEZE_RECHECK_SWITCH_GAP_S:-3}"
        is_uint "$mff_gap_s" || mff_gap_s=3
        if [ "$mff_gap_s" -gt 0 ]; then
            mff_now=0
            sys_now_uptime_s_update
            mff_now="${SYS_NOW_UPTIME_S:-0}"
            is_uint "$mff_now" || mff_now=0

            mff_last_sw=0
            mff_last_sw_pkg=""
            if [ -f "$STATE_DIR/monitor.last_switch_pkg" ]; then
                read -r mff_last_sw_pkg < "$STATE_DIR/monitor.last_switch_pkg" 2>/dev/null || mff_last_sw_pkg=""
            fi
            if [ -f "$STATE_DIR/monitor.last_switch_uptime" ]; then
                sys_read_uint_file "$STATE_DIR/monitor.last_switch_uptime" "0"
                mff_last_sw="$SYS_READ_UINT_FILE_OUT"
            fi
            if [ -n "$mff_last_sw_pkg" ] && [ "$mff_last_sw_pkg" = "$mff_pkg" ] && [ "$mff_now" -gt 0 ] && [ "$mff_last_sw" -gt 0 ] && [ $((mff_now - mff_last_sw)) -lt "$mff_gap_s" ]; then
                mff_need_sleep_recheck="true"
            fi
        fi
    fi

    if [ "$mff_need_sleep_recheck" = "true" ]; then
        sleep 2
        mff_dbg_slept2="true"
        mff_real_fg=$(sys_get_foreground_app_cached stale_ok)
        if [ -z "$mff_real_fg" ]; then
            mff_real_fg=$(sys_get_foreground_app)
        fi

        if [ "$mff_pkg" = "$mff_real_fg" ]; then
            if [ "$LAST_LOG_PKG" != "$mff_pkg" ]; then
                log I "🛡️ [维持] $mff_pkg | 状态:前台活跃 (复核确认)"
                LAST_LOG_PKG="$mff_pkg"
            fi
            rm -f "$mff_defer_file" 2>/dev/null
            if mod_freezer__recheck_unfreeze_if_needed; then
                return 1
            fi
            lock_release_dir "$mff_lock_dir"
            return 1
        fi
    fi

    return 0
}
mod_freezer__check_protections() {
    sys_protect_ctx_prepare "$mff_pkg" || :

    if [ "$ENABLE_AUDIO_PROTECT" = "true" ]; then
        if sys_check_audio_active "$mff_pkg"; then
            log I "🛡️ [豁免] $mff_pkg | UIDs:$mff_uids | 原因:媒体播放"
            : > "$mff_defer_file" 2>/dev/null
            if mod_freezer__recheck_unfreeze_if_needed; then
                sys_protect_ctx_cleanup
                return 1
            fi
            lock_release_dir "$mff_lock_dir"
            sys_protect_ctx_cleanup
            return 1
        fi
    fi

    if [ "$ENABLE_OVERLAY_PROTECT" = "true" ]; then
        if sys_check_overlay_active "$mff_pkg"; then
            log I "🛡️ [豁免] $mff_pkg | UIDs:$mff_uids | 原因:悬浮窗(Overlay)"
            : > "$mff_defer_file" 2>/dev/null
            if mod_freezer__recheck_unfreeze_if_needed; then
                sys_protect_ctx_cleanup
                return 1
            fi
            lock_release_dir "$mff_lock_dir"
            sys_protect_ctx_cleanup
            return 1
        fi
    fi

    if [ "$ENABLE_PIP_PROTECT" = "true" ]; then
        if sys_check_pip_active "$mff_pkg"; then
            log I "🛡️ [豁免] $mff_pkg | UIDs:$mff_uids | 原因:画中画(PiP)"
            : > "$mff_defer_file" 2>/dev/null
            if mod_freezer__recheck_unfreeze_if_needed; then
                sys_protect_ctx_cleanup
                return 1
            fi
            lock_release_dir "$mff_lock_dir"
            sys_protect_ctx_cleanup
            return 1
        fi
    fi

    if [ "$ENABLE_APPOPS_PROTECT" = "true" ]; then
        if sys_check_appops_active "$mff_pkg"; then
            log I "🛡️ [豁免] $mff_pkg | UIDs:$mff_uids | 原因:敏感权限运行中"
            : > "$mff_defer_file" 2>/dev/null
            if mod_freezer__recheck_unfreeze_if_needed; then
                sys_protect_ctx_cleanup
                return 1
            fi
            lock_release_dir "$mff_lock_dir"
            sys_protect_ctx_cleanup
            return 1
        fi
    fi

    sys_protect_ctx_cleanup
    return 0
}
mod_freezer__check_oom_score() {
    [ -n "$mff_pids" ] || return 0

    mff_cmdline=""

    for mff_pid in $mff_pids; do
        [ -f "/proc/$mff_pid/cmdline" ] || continue
        read -r mff_cmdline < "/proc/$mff_pid/cmdline" 2>/dev/null || continue

        case "$mff_cmdline" in
            /*|*"zygote"*|*"daemon"*|*"sandbox"*|*"mount"*|"sh"|"sh "*|*/sh|*/sh" "*)
                continue
                ;;
        esac

        mff_is_main_process="false"
        case "$mff_cmdline" in
            "$mff_pkg") mff_is_main_process="true" ;;
            "$mff_pkg:"*) mff_is_main_process="false" ;;
            "$mff_pkg"*) mff_is_main_process="true" ;;
        esac
        if [ "$mff_is_main_process" = "false" ]; then
            case "$mff_pkg" in
                "$mff_cmdline"*)
                    case "$mff_cmdline" in
                        *:*) ;;
                        *) mff_is_main_process="true" ;;
                    esac
                    ;;
            esac
        fi

        [ -f "/proc/$mff_pid/oom_score_adj" ] || continue
        mff_score=""
        read -r mff_score < "/proc/$mff_pid/oom_score_adj" 2>/dev/null || continue
        [ -n "$mff_score" ] || continue

        if [ "$mff_score" -eq 0 ] && [ "$mff_pkg" = "$mff_real_fg" ]; then
            if [ "$LAST_LOG_PKG" != "$mff_pkg" ]; then
                log I "🛡️ [维持] $mff_pkg | 状态:前台(OOM0)"
                LAST_LOG_PKG="$mff_pkg"
            fi
            lock_release_dir "$mff_lock_dir"
            return 1
        fi

        if [ "$mff_score" -lt "$OOM_PROTECT_LIMIT" ]; then
            if [ "$mff_is_main_process" = "true" ]; then
                log I "🛡️ [系统] $mff_pkg | 核心豁免 (OOM: $mff_score)"
                rm -f "$mff_defer_file" 2>/dev/null
                lock_release_dir "$mff_lock_dir"
                return 1
            fi
            continue
        fi
    done

    return 0
}
mod_freezer__check_procstate() {
    [ -n "$mff_pids" ] || return 0
    [ "$ENABLE_PROC_STATE_CHECK" = "true" ] || return 0

    if sys_check_importance_cached "$mff_pkg"; then
        log I "🛡️ [豁免] $mff_pkg | UIDs:$mff_uids | 原因:重要进程(ProcState)"
        : > "$mff_defer_file" 2>/dev/null
        if mod_freezer__recheck_unfreeze_if_needed; then
            return 1
        fi
        lock_release_dir "$mff_lock_dir"
        return 1
    fi

    return 0
}
mod_freezer__do_cgroup() {
    [ "$mff_current_method" = "CGROUP" ] || return 0
    [ -n "$CG_TEMPLATE" ] || return 0

    mff_cg_nodes=""
    mff_cg_fail_nodes=""
    sys_cgroup_freeze_nodes_collect "$CG_TEMPLATE" "$mff_uids" "$mff_pids"
    mff_cg_nodes="$SYS_CGROUP_FREEZE_NODES_OUT"

    [ -n "$mff_cg_nodes" ] || return 0

    mff_cg_fail="false"
    mff_cg_ok_nodes=""
    for mff_cg_node in $mff_cg_nodes; do
        if echo 1 > "$mff_cg_node" 2>/dev/null; then
            case " $mff_cg_ok_nodes " in
                *" $mff_cg_node "*) ;;
                *) mff_cg_ok_nodes="${mff_cg_ok_nodes}${mff_cg_ok_nodes:+ }$mff_cg_node" ;;
            esac
        else
            mff_cg_fail="true"
            case " $mff_cg_fail_nodes " in
                *" $mff_cg_node "*) ;;
                *) mff_cg_fail_nodes="${mff_cg_fail_nodes}${mff_cg_fail_nodes:+ }$mff_cg_node" ;;
            esac
        fi
    done

    if [ "$mff_cg_fail" = "true" ] && [ -n "$mff_cg_ok_nodes" ]; then
        for mff_cg_node in $mff_cg_ok_nodes; do
            echo 0 > "$mff_cg_node" 2>/dev/null || :
        done
    fi

    if [ "$mff_cg_fail" = "true" ]; then
        if [ -z "$mff_partial_rule" ]; then
            mff_dbg_nodes="${mff_cg_fail_nodes:-${mff_cg_nodes:-}}"
            [ -n "$mff_dbg_nodes" ] && mff_dbg_nodes=" | 节点:$mff_dbg_nodes"
            log W "⚠️ [降级] $mff_pkg | 原因:Cgroup写入失败 | CG_TEMPLATE:$CG_TEMPLATE$mff_dbg_nodes"
        fi
        sys_cgroup_runtime_mark_fail
        mff_current_method="SIGNAL"
        return 0
    fi

    sys_cgroup_runtime_mark_success
    mff_frozen_count=1
    mff_cpu_mark="🧊Cg"
    mff_bg_ok="false"

    for mff_pid in $mff_pids; do
        [ -d "/proc/$mff_pid" ] || continue

        sys_pid_cache_line "$mff_pid"
        mff_cache_lines="${mff_cache_lines}${mff_cache_lines:+
}$SYS_PID_CACHE_LINE_OUT"

        if [ "$mff_trim_allow" = "true" ] && [ "$mff_trim_done" != "true" ]; then
            debug_timer_ms_start
            am send-trim-memory "$mff_pid" UI_HIDDEN 2>/dev/null
            debug_timer_ms_end mff_dbg_op_trim_ms
            mff_trim_done="true"
            mff_dbg_trim_n=$((mff_dbg_trim_n + 1))
        fi

        if [ -n "$mff_bg_cg_procs" ] && [ "$mff_bg_ok" != "true" ] && echo "$mff_pid" > "$mff_bg_cg_procs" 2>/dev/null; then
            mff_bg_ok="true"
        fi

        echo "$OOM_ADJ_FROZEN" > "/proc/$mff_pid/oom_score_adj" 2>/dev/null
    done

    [ "$mff_bg_ok" = "true" ] && mff_cpu_mark="🧊Cg+💤Bg"
    return 0
}
mod_freezer__do_signal() {
    [ "$mff_current_method" = "SIGNAL" ] || return 0

    # OPT-B01: 收集需要发送信号的 PID，循环结束后批量发送
    mff_signal_pids=""

    for mff_pid in $mff_pids; do
        [ -d "/proc/$mff_pid" ] || continue

        if [ -n "$mff_partial_rule" ]; then
            sys_check_process_keep "$mff_pid" "$mff_partial_rule"
            mff_last_match="$SYS_CHECK_PROCESS_KEEP_OUT"

            if [ -n "$mff_last_match" ]; then
                if [ "$ENABLE_KEEP_ALIVE" = "true" ]; then
                    echo "$OOM_ADJ_PROTECT" > "/proc/$mff_pid/oom_score_adj" 2>/dev/null
                fi
                case " $mff_protect_pids " in
                    *" $mff_pid "*) ;;
                    *) mff_protect_pids="${mff_protect_pids}${mff_protect_pids:+ }$mff_pid" ;;
                esac
                mff_skipped_count=$((mff_skipped_count + 1))
                continue
            fi
        fi

        if [ "$mff_trim_allow" = "true" ] && [ "$mff_trim_done" != "true" ]; then
            debug_timer_ms_start
            am send-trim-memory "$mff_pid" UI_HIDDEN 2>/dev/null
            debug_timer_ms_end mff_dbg_op_trim_ms
            mff_trim_done="true"
            mff_dbg_trim_n=$((mff_dbg_trim_n + 1))
        fi

        if [ -n "$mff_bg_cg_procs" ] && echo "$mff_pid" > "$mff_bg_cg_procs" 2>/dev/null; then
            mff_cpu_mark="💤Bg"
        fi

        echo "$OOM_ADJ_FROZEN" > "/proc/$mff_pid/oom_score_adj" 2>/dev/null
        # OPT-B01: 收集 PID 而非逐个发送信号
        mff_signal_pids="${mff_signal_pids}${mff_signal_pids:+ }$mff_pid"
        mff_pid_str="$mff_pid_str $mff_pid"

        sys_pid_cache_line "$mff_pid"
        if [ -z "$mff_cache_lines" ]; then
            mff_cache_lines="$SYS_PID_CACHE_LINE_OUT"
        else
            mff_cache_lines="${mff_cache_lines}
$SYS_PID_CACHE_LINE_OUT"
        fi
        mff_frozen_count=$((mff_frozen_count + 1))
    done

    # OPT-B01: 批量发送 FREEZE_SIGNAL，减少 50-70% 循环开销
    # shellcheck disable=SC2086
    if [ -n "$mff_signal_pids" ]; then
        # 直接批量发送，移除冗余的 stat 检查 (kill 会自行处理不存在的 PID)
        kill $FREEZE_SIGNAL $mff_signal_pids 2>/dev/null || :
    fi

    return 0
}
mod_freezer__oom_adj_promote_active() {
    _mfo_pid="${1:-}"
    _mfo_mode="${2:-}"
    case "$_mfo_pid" in
        ''|*[!0-9]*) return 1 ;;
    esac
    _mfo_file="/proc/$_mfo_pid/oom_score_adj"
    [ -f "$_mfo_file" ] || return 1
    _mfo_adj=""
    read -r _mfo_adj < "$_mfo_file" 2>/dev/null || _mfo_adj=""
    case "$_mfo_mode" in
        protect_only)
            case "$_mfo_adj" in
                "$OOM_ADJ_PROTECT") printf '%s\n' "$OOM_ADJ_ACTIVE" > "$_mfo_file" 2>/dev/null ;;
            esac
            ;;
        frozen_or_protect)
            case "$_mfo_adj" in
                "$OOM_ADJ_FROZEN"|"$OOM_ADJ_PROTECT") printf '%s\n' "$OOM_ADJ_ACTIVE" > "$_mfo_file" 2>/dev/null ;;
            esac
            ;;
    esac
    return 0
}
mod_freezer_freeze() {
    mff_pkg="$1"
    mff_force_lock="$2"
    mff_uids_override="${3:-}"
    mff_expect_token="${4:-}"

    mod_freezer__validate_args || return

    mff_real_fg=$(sys_get_foreground_app_cached)
    mff_is_foreground="false"

    if [ "$mff_pkg" = "$mff_real_fg" ]; then
        mff_is_foreground="true"
    fi

    mff_uids=""
    if [ -n "$mff_uids_override" ]; then
        mff_uids="$mff_uids_override"
        io_atomic_write_str "$UID_CACHE_DIR/$mff_pkg" "$mff_uids" 2>/dev/null || :
    else
        sys_get_all_uids "$mff_pkg"
        mff_uids="$SYS_GET_ALL_UIDS_OUT"
    fi

    if ! sys_is_valid_target "$mff_pkg" "$mff_uids"; then
        rm -f "$mff_defer_file" 2>/dev/null
        if mod_freezer__recheck_unfreeze_if_needed; then
            return
        fi
        lock_release_dir "$mff_lock_dir"
        return
    fi

    mod_freezer__check_foreground || return

    mod_freezer__check_oom_score || return

    mod_freezer__check_protections || return

    mod_mem_check

    mod_freezer__check_procstate || return

    if [ -n "$mff_pids" ]; then
        mff_partial_rule=""
        for mff_rule in $PARTIAL_CONFIG; do
            case "$mff_rule" in
                "$mff_pkg:"*)
                    mff_partial_rule="${mff_rule#*:}"
                    break
                    ;;
            esac
        done

        mff_trim_allow="false"
        # OPT-P02: 默认禁用内存裁剪以避免高 RES 应用冻结时 CPU 飙升
        # 仅在显式开启且环境满足时启用
        if [ "${ENABLE_FREEZE_TRIM:-false}" = "true" ]; then
            sys_detect_tools_once
            if [ "${HAS_AM_BIN:-false}" = "true" ] && [ -n "${STATE_DIR:-}" ]; then
                mff_trim_interval=30
                mff_trim_last=0
                mff_trim_file="$STATE_DIR/$mff_pkg.trim.uptime"
                if [ -f "$mff_trim_file" ]; then
                    read -r mff_trim_last < "$mff_trim_file" 2>/dev/null || mff_trim_last=0
                fi
                is_uint "$mff_trim_last" || mff_trim_last=0
                sys_now_uptime_s_update
                mff_trim_now="${SYS_NOW_UPTIME_S:-0}"
                is_uint "$mff_trim_now" || mff_trim_now=0
                if [ "$mff_trim_now" -gt 0 ]; then
                    if [ "$mff_trim_last" -le 0 ] || [ $((mff_trim_now - mff_trim_last)) -ge "$mff_trim_interval" ]; then
                        mff_trim_allow="true"
                        io_atomic_write_str "$mff_trim_file" "$mff_trim_now" 2>/dev/null || :
                    fi
                fi
            fi
        fi

        debug_timer_start mff_dbg_op_t0
        if [ "${LOG_MODE:-NONE}" = "DEBUG" ]; then
            sys_now_uptime_ms_update
            mff_dbg_op_t0_ms="$SYS_NOW_UPTIME_MS"
            mff_dbg_op_appops_ms=0; mff_dbg_op_cgroup_ms=0; mff_dbg_op_signal_ms=0; mff_dbg_op_trim_ms=0
        fi

        debug_timer_ms_start
        mod_appops_set_pkg "$mff_pkg" "ignore"
        debug_timer_ms_end mff_dbg_op_appops_ms

        mff_current_method="$DETECTED_FREEZE_METHOD"
        [ -n "$mff_partial_rule" ] && mff_current_method="SIGNAL"
        mff_method_file="$CACHE_DIR/$mff_pkg.method"

        if [ "$mff_current_method" = "CGROUP" ]; then
            sys_now_uptime_s_update
            mff_now_uptime="${SYS_NOW_UPTIME_S:-0}"
            case "$mff_now_uptime" in
                ''|*[!0-9]*) mff_now_uptime=0 ;;
            esac
            if [ "${CG_RUNTIME_DISABLE_UNTIL_UPTIME:-0}" -gt 0 ] && [ "$mff_now_uptime" -gt 0 ] && [ "$mff_now_uptime" -lt "$CG_RUNTIME_DISABLE_UNTIL_UPTIME" ]; then
                mff_current_method="SIGNAL"
            fi
        fi

        mff_pid_str=""
        mff_cache_lines=""
        mff_cpu_mark=""
        mff_skipped_count=0
        mff_frozen_count=0
        mff_last_match=""
        mff_protect_pids=""
        mff_trim_done="false"

        if [ "$CGROUP_PATHS_DETECTED" != "true" ]; then
            sys_detect_cgroup_paths
        fi
        mff_bg_cg_procs=""
        if [ -n "$CGROUP_BG_PATH" ] && [ -w "$CGROUP_BG_PATH/cgroup.procs" ]; then
            mff_bg_cg_procs="$CGROUP_BG_PATH/cgroup.procs"
        fi

        debug_timer_ms_start
        mod_freezer__do_cgroup
        debug_timer_ms_end mff_dbg_op_cgroup_ms

        debug_timer_ms_start
        mod_freezer__do_signal
        debug_timer_ms_end mff_dbg_op_signal_ms

        # FR-2: 冻结成功后同步 schedGroup (OPT-B02: 批量优化)
        if [ "$ENABLE_SCHEDGROUP_SYNC" = "true" ] && [ "$mff_frozen_count" -gt 0 ]; then
            sys_schedgroup_set_background_batch "$mff_pids" 2>/dev/null || :
        fi

        if [ "$mff_frozen_count" -gt 0 ]; then
            if [ -n "$mff_cache_lines" ]; then
                io_atomic_write_str "$CACHE_DIR/$mff_pkg" "$mff_cache_lines" 2>/dev/null || :
            else
                io_atomic_write_str "$CACHE_DIR/$mff_pkg" "" 2>/dev/null || :
            fi
            io_atomic_write_str "$UID_CACHE_DIR/$mff_pkg" "$mff_uids" >/dev/null 2>&1 || :
            if [ "$mff_current_method" = "CGROUP" ] && [ -n "$CG_TEMPLATE" ]; then
                io_atomic_write_str "$mff_method_file" "CGROUP:$CG_TEMPLATE" 2>/dev/null || :
            else
                io_atomic_write_str "$mff_method_file" "$mff_current_method" 2>/dev/null || :
            fi
            if [ -n "$mff_protect_pids" ]; then
                mff_protect_lines=""
                for mff_pid in $mff_protect_pids; do
                    if [ -n "$mff_protect_lines" ]; then
                        mff_protect_lines="${mff_protect_lines}
$mff_pid"
                    else
                        mff_protect_lines="$mff_pid"
                    fi
                done
                io_atomic_write_str "$CACHE_DIR/$mff_pkg.protect" "$mff_protect_lines" 2>/dev/null || :
            else
                rm -f "$CACHE_DIR/$mff_pkg.protect" 2>/dev/null
            fi
        else
            rm -f "$CACHE_DIR/$mff_pkg" 2>/dev/null
            rm -f "$mff_method_file" 2>/dev/null
            rm -f "$CACHE_DIR/$mff_pkg.protect" 2>/dev/null
        fi

        if [ "$mff_frozen_count" -gt 0 ]; then
            rm -f "$mff_defer_file" 2>/dev/null
            if [ "$mff_skipped_count" -gt 0 ]; then
                log W "⚠️ [分层] $mff_pkg | 冻结:$mff_frozen_count | 保留:$mff_skipped_count (匹配:$mff_last_match)"
            else
                mff_log_msg="❄️ [冻结] $mff_pkg | UIDs:$mff_uids"

                if [ "$mff_current_method" = "CGROUP" ]; then
                    mff_log_msg="$mff_log_msg | 方式:Cgroup"
                else
                    mff_log_msg="$mff_log_msg | 方式:Signal"
                fi
                [ "$mff_current_method" = "SIGNAL" ] && mff_log_msg="$mff_log_msg | PIDs:$mff_pid_str"
                [ -n "$mff_cpu_mark" ] && mff_log_msg="$mff_log_msg | 状态:$mff_cpu_mark"

                log I "$mff_log_msg"
            fi
        elif [ "$mff_skipped_count" -gt 0 ]; then
            rm -f "$mff_defer_file" 2>/dev/null
            for mff_pid in $mff_protect_pids; do
                mod_freezer__oom_adj_promote_active "$mff_pid" "protect_only"
            done
            debug_timer_ms_start
            mod_appops_set_pkg "$mff_pkg" "allow"
            debug_timer_ms_end mff_dbg_op_appops_ms

            rm -f "$CACHE_DIR/$mff_pkg"
            rm -f "$CACHE_DIR/$mff_pkg.method" 2>/dev/null
            rm -f "$CACHE_DIR/$mff_pkg.protect" 2>/dev/null
            log I "🛡️ [配置] $mff_pkg | UIDs:$mff_uids | 策略:保留核心进程"
        else
            rm -f "$mff_defer_file" 2>/dev/null
            debug_timer_ms_start
            mod_appops_set_pkg "$mff_pkg" "allow"
            debug_timer_ms_end mff_dbg_op_appops_ms

            rm -f "$CACHE_DIR/$mff_pkg"
            rm -f "$CACHE_DIR/$mff_pkg.method" 2>/dev/null
            rm -f "$CACHE_DIR/$mff_pkg.protect" 2>/dev/null
        fi
    else
        if [ "$mff_is_recheck" = "true" ] && [ "$mff_has_cache" = "true" ]; then
            # RECHECK + 进程已消失：必须清理冻结状态，防止幽灵冻结
            # 路径A(CGROUP): 写 cgroup.freeze=0
            if [ -n "$CG_TEMPLATE" ] && [ -n "$mff_uids" ]; then
                mod_freezer__force_unfreeze_cgroup "$mff_uids" "$CG_TEMPLATE"
                if [ "${LOG_MODE:-NONE}" = "DEBUG" ]; then
                    log D "🔧 [清理] $mff_pkg | UIDs:$mff_uids | 强制解冻Cgroup(进程已死) | 结果:$MOD_FREEZER__FORCE_UNFREEZE_RESULT"
                fi
                if [ "$MOD_FREEZER__FORCE_UNFREEZE_RESULT" != "true" ]; then
                    log W "⚠️ [清理] $mff_pkg | UIDs:$mff_uids | Cgroup解冻失败"
                fi
            fi
            # 路径B(SIGNAL): 读取缓存 PID 并发送 SIGCONT，避免遗留 SIGSTOP 幽灵冻结
            # (CGROUP 方式也写 oom_score_adj=600 需要重置，统一处理)
            _mff_cached_pids=""
            if [ -f "$CACHE_DIR/$mff_pkg" ]; then
                while read -r _mff_cached_line; do
                    sys_pid_start_parse "$_mff_cached_line"
                    [ -n "$_ps_pid" ] && _mff_cached_pids="${_mff_cached_pids}${_mff_cached_pids:+ }$_ps_pid"
                done < "$CACHE_DIR/$mff_pkg"
            fi
            if [ -n "$_mff_cached_pids" ]; then
                for _mff_cp in $_mff_cached_pids; do
                    [ -d "/proc/$_mff_cp" ] || continue
                    # 重置 oom_score_adj（CGROUP 和 SIGNAL 两路均写了600）
                    printf '%s\n' "$OOM_ADJ_ACTIVE" > "/proc/$_mff_cp/oom_score_adj" 2>/dev/null
                done
                # shellcheck disable=SC2086
                kill -18 $_mff_cached_pids 2>/dev/null || :
                [ "${LOG_MODE:-NONE}" = "DEBUG" ] && \
                    log D "🔧 [清理] $mff_pkg | 发送SIGCONT缓存PIDs(进程已死) | pids=$_mff_cached_pids"
            fi
        fi
        rm -f "$mff_defer_file" 2>/dev/null
        rm -f "$CACHE_DIR/$mff_pkg"
        rm -f "$CACHE_DIR/$mff_pkg.method" 2>/dev/null
        rm -f "$CACHE_DIR/$mff_pkg.protect" 2>/dev/null
    fi

    debug_timer_end mff_dbg_op_t0 mff_dbg_op_dt
    if [ "${LOG_MODE:-NONE}" = "DEBUG" ] && [ -n "$mff_dbg_op_t0_ms" ]; then
        sys_now_uptime_ms_update
        mff_dbg_op_dt_ms=$((SYS_NOW_UPTIME_MS - mff_dbg_op_t0_ms))
    fi

    debug_timer_end mff_debug_t0 mff_debug_dt
    if [ "${LOG_MODE:-NONE}" = "DEBUG" ] && [ -n "$mff_debug_dt" ]; then
        if [ "$mff_debug_dt" -ge 3 ]; then
            log D "🐢 [慢] freeze | pkg=$mff_pkg | cost=${mff_debug_dt}s | pid=${mff_dbg_pid_dt:-?}s | op=${mff_dbg_op_dt:-?}s | op_ms=${mff_dbg_op_dt_ms:-?}ms | op_appops=${mff_dbg_op_appops_ms:-0}ms | op_cgroup=${mff_dbg_op_cgroup_ms:-0}ms | op_signal=${mff_dbg_op_signal_ms:-0}ms | op_trim=${mff_dbg_op_trim_ms:-0}ms | slept2=$mff_dbg_slept2 | trim_n=$mff_dbg_trim_n"
        fi
    fi
    lock_release_dir "$mff_lock_dir"
}
mod_freezer__force_unfreeze_cgroup() {
    _mffu_uids="$1"
    _mffu_cg_template="$2"
    MOD_FREEZER__FORCE_UNFREEZE_RESULT="true"

    if [ -n "$_mffu_uids" ] && [ -n "$_mffu_cg_template" ]; then
        for _mffu_uid in $_mffu_uids; do
            _mffu_node="${_mffu_cg_template}${_mffu_uid}/cgroup.freeze"
            if [ -f "$_mffu_node" ]; then
                echo 0 > "$_mffu_node" 2>/dev/null || :
                read -r _mffu_state < "$_mffu_node" 2>/dev/null || _mffu_state=""
                [ "$_mffu_state" = "0" ] || MOD_FREEZER__FORCE_UNFREEZE_RESULT="false"
            fi
        done
    fi
}
mod_freezer__unfreeze_validate() {
    [ -z "$mfu_pkg" ] && return 1
    validate_pkg_name "$mfu_pkg" || return 1

    if [ "$ENABLE_FREEZER" != "true" ]; then
        [ -f "$CACHE_DIR/$mfu_pkg" ] || return 1
    fi

    is_uint "$mfu_duration_s" || mfu_duration_s=0

    mfu_lock_dir="$LOCK_BASE_DIR/pkg.$mfu_pkg.lock"
    if ! lock_acquire_dir "$mfu_lock_dir" 30 "unfreeze"; then
        return 1
    fi

    sys_get_all_uids "$mfu_pkg"
    mfu_uids="$SYS_GET_ALL_UIDS_OUT"
    if [ -z "$mfu_uids" ] && [ -f "$UID_CACHE_DIR/$mfu_pkg" ]; then
        read -r mfu_uids < "$UID_CACHE_DIR/$mfu_pkg" 2>/dev/null || mfu_uids=""
    fi

    return 0
}
mod_freezer__unfreeze_cache() {
    mfu_cache_pairs=""
    mfu_cached_any="false"
    mfu_verified_pids=""
    mfu_uids_empty="false"

    if [ -f "$CACHE_DIR/$mfu_pkg" ]; then
        while read -r mfu_line; do
            sys_pid_start_parse "$mfu_line"
            mfu_pid="$_ps_pid"
            mfu_start="$_ps_start"
            [ -n "$mfu_pid" ] || continue

            mfu_cached_any="true"
            mfu_cache_pairs="${mfu_cache_pairs}${mfu_cache_pairs:+
}${mfu_pid}${mfu_start:+ $mfu_start}"
        done < "$CACHE_DIR/$mfu_pkg"
    fi

    if [ -z "$mfu_uids" ] && [ -n "$mfu_cache_pairs" ]; then
        while IFS= read -r mfu_line; do
            sys_pid_start_parse "$mfu_line"
            mfu_pid="$_ps_pid"
            [ -n "$mfu_pid" ] || continue
            [ -d "/proc/$mfu_pid" ] || continue
            mfu_uid_first=""
            while IFS= read -r mfu_uid_line; do
                case "$mfu_uid_line" in
                    Uid:*)
                        # shellcheck disable=SC2086
                        set -- $mfu_uid_line
                        mfu_uid_first="${2:-}"
                        break
                        ;;
                esac
            done < "/proc/$mfu_pid/status" 2>/dev/null
            case "$mfu_uid_first" in
                ''|*[!0-9]*) continue ;;
            esac
            case " $mfu_uids " in
                *" $mfu_uid_first "*) ;;
                *) mfu_uids="${mfu_uids}${mfu_uids:+ }$mfu_uid_first" ;;
            esac
        done <<EOF
$mfu_cache_pairs
EOF
    fi

    [ -z "$mfu_uids" ] && mfu_uids_empty="true"

    if [ -n "$mfu_cache_pairs" ]; then
        while IFS= read -r mfu_line; do
            sys_pid_start_parse "$mfu_line"
            mfu_pid="$_ps_pid"
            mfu_start="$_ps_start"
            if sys_verify_pid_cached "$mfu_pid" "$mfu_uids" "$mfu_start"; then
                mfu_verified_pids="${mfu_verified_pids}${mfu_verified_pids:+ }$mfu_pid"
            fi
        done <<EOF
$mfu_cache_pairs
EOF
        mfu_pids="$mfu_verified_pids"
    fi

    if [ -z "$mfu_pids" ]; then
        sys_get_pids_update "$mfu_uids"
        mfu_pids="$SYS_GET_PIDS_OUT"
        mfu_verified_pids="$mfu_pids"
    fi
    MOD_FREEZER_UNFREEZE_PIDS_OUT="$mfu_pids"

    mfu_protect_pids=""
    if [ -f "$CACHE_DIR/$mfu_pkg.protect" ]; then
        while IFS= read -r mfu_pid; do
            case "$mfu_pid" in
                ''|*[!0-9]*) continue ;;
            esac
            case " $mfu_protect_pids " in
                *" $mfu_pid "*) ;;
                *) mfu_protect_pids="${mfu_protect_pids}${mfu_protect_pids:+ }$mfu_pid" ;;
            esac
        done < "$CACHE_DIR/$mfu_pkg.protect" 2>/dev/null
    fi

    return 0
}
mod_freezer__unfreeze_cgroup() {
    mfu_cgroup_res="false"
    mfu_cgroup_fail_nodes=""
    mfu_cg_nodes=""

    [ "$mfu_method" = "CGROUP" ] || return 0
    [ -n "$mfu_cg_template" ] || return 0

    if [ "$mfu_in_cg_disable" = "true" ] && [ "$mfu_method_src" = "CACHE" ]; then
        return 0
    fi

    sys_cgroup_freeze_nodes_collect "$mfu_cg_template" "$mfu_uids" "$mfu_pids"
    mfu_cg_nodes="$SYS_CGROUP_FREEZE_NODES_OUT"

    [ -n "$mfu_cg_nodes" ] || return 0

    mfu_cg_fail="false"
    mfu_cg_any="false"
    for mfu_cg_node in $mfu_cg_nodes; do
        if echo 0 > "$mfu_cg_node" 2>/dev/null; then
            mfu_cg_any="true"
        else
            mfu_cg_fail="true"
            case " $mfu_cgroup_fail_nodes " in
                *" $mfu_cg_node "*) ;;
                *) mfu_cgroup_fail_nodes="${mfu_cgroup_fail_nodes}${mfu_cgroup_fail_nodes:+ }$mfu_cg_node" ;;
            esac
        fi
    done

    if [ "$mfu_cg_any" = "true" ] && [ "$mfu_cg_fail" = "false" ]; then
        mfu_cgroup_res="true"
    fi

    if [ "$mfu_cgroup_res" = "true" ]; then
        sys_cgroup_runtime_mark_success
    elif [ -n "$mfu_cgroup_fail_nodes" ]; then
        sys_cgroup_runtime_mark_fail
    fi

    return 0
}
mod_freezer__unfreeze_signal() {
    mod_appops_set_pkg "$mfu_pkg" "allow"

    if [ "$mfu_duration_s" -gt 0 ] && [ "$HAS_DOZE_CMD" = "true" ]; then
        sys_dumpsys_safe 2 deviceidle tempwhitelist -d "$mfu_duration_s" "$mfu_pkg" >/dev/null 2>&1
    fi

    if [ "$mfu_uids_empty" != "true" ]; then
        for mfu_pid in $mfu_protect_pids; do
            if sys_verify_pid_cached "$mfu_pid" "$mfu_uids" ""; then
                mod_freezer__oom_adj_promote_active "$mfu_pid" "protect_only"
            fi
        done
    fi

    for mfu_pid in $mfu_pids; do
        mod_freezer__oom_adj_promote_active "$mfu_pid" "frozen_or_protect"
    done

    # OPT-B01: 批量发送 SIGCONT (18)，减少 50-70% 循环开销
    # shellcheck disable=SC2086
    [ -n "$mfu_pids" ] && kill -18 $mfu_pids 2>/dev/null

    return 0
}
mod_freezer__cleanup_cache() {
    _mfcc_pkg="$1"
    _mfcc_mode="${2:-full}"

    if [ "$_mfcc_mode" = "full" ]; then
        rm -f "$CACHE_DIR/$_mfcc_pkg" "$CACHE_DIR/$_mfcc_pkg.method" "$CACHE_DIR/$_mfcc_pkg.protect" "$STATE_DIR/$_mfcc_pkg.token" "$STATE_DIR/$_mfcc_pkg.unfreeze.next_uptime" "$STATE_DIR/$_mfcc_pkg.appops" 2>/dev/null
        # Task 12.1: 清理 PID 缓存文件（基于 UID）
        # 同时清理 OPT-IO02 合并 UID 键格式（如 .pids.u_10123_1010123）
        sys_get_all_uids "$_mfcc_pkg"
        _mfcc_uid_key=""
        for _mfcc_uid in $SYS_GET_ALL_UIDS_OUT; do
            rm -f "$CACHE_DIR/.pids.u_${_mfcc_uid}" "$CACHE_DIR/.pids.u_${_mfcc_uid}.uptime" 2>/dev/null
            _mfcc_uid_key="${_mfcc_uid_key}${_mfcc_uid_key:+_}$_mfcc_uid"
        done
        # 清理合并键格式缓存（sys_get_pids_update 使用此格式写入）
        [ -n "$_mfcc_uid_key" ] && rm -f "$CACHE_DIR/.pids.u_${_mfcc_uid_key}" 2>/dev/null
    else
        rm -f "$CACHE_DIR/$_mfcc_pkg.method" "$CACHE_DIR/$_mfcc_pkg.protect" "$STATE_DIR/$_mfcc_pkg.token" "$STATE_DIR/$_mfcc_pkg.appops" 2>/dev/null
    fi
}
mod_freezer_unfreeze() {
    mfu_pkg="$1"
    mfu_duration_s="${2:-0}"
    mfu_pids=""
    mfu_method=""
    mfu_cached_any="false"

    MOD_FREEZER_UNFREEZE_PIDS_OUT=""

    mod_freezer__unfreeze_validate || return

    mfu_cgroup_res="false"

    mod_freezer__unfreeze_cache

    mfu_method_line="$DETECTED_FREEZE_METHOD"
    mfu_method_src="GLOBAL"
    if [ -f "$CACHE_DIR/$mfu_pkg.method" ]; then
        read -r mfu_method_line < "$CACHE_DIR/$mfu_pkg.method" 2>/dev/null || mfu_method_line="$DETECTED_FREEZE_METHOD"
        mfu_method_src="CACHE"
    fi

    mfu_method="$DETECTED_FREEZE_METHOD"
    mfu_cg_template=""
    case "$mfu_method_line" in
        CGROUP:*)
            mfu_method="CGROUP"
            mfu_cg_template="${mfu_method_line#CGROUP:}"
            ;;
        CGROUP) mfu_method="CGROUP" ;;
        SIGNAL) mfu_method="SIGNAL" ;;
        *) mfu_method="$DETECTED_FREEZE_METHOD" ;;
    esac
    [ -n "$mfu_cg_template" ] || mfu_cg_template="$CG_TEMPLATE"

    mfu_in_cg_disable="false"
    sys_now_uptime_s_update
    mfu_now_uptime="${SYS_NOW_UPTIME_S:-0}"
    case "$mfu_now_uptime" in
        ''|*[!0-9]*) mfu_now_uptime=0 ;;
    esac
    case "${CG_RUNTIME_DISABLE_UNTIL_UPTIME:-0}" in
        ''|*[!0-9]*) CG_RUNTIME_DISABLE_UNTIL_UPTIME=0 ;;
    esac
    if [ "$mfu_now_uptime" -gt 0 ] && [ "$CG_RUNTIME_DISABLE_UNTIL_UPTIME" -gt 0 ] && [ "$mfu_now_uptime" -lt "$CG_RUNTIME_DISABLE_UNTIL_UPTIME" ]; then
        mfu_in_cg_disable="true"
    fi

    mod_freezer__unfreeze_cgroup

    if [ -z "$mfu_pids" ]; then
        if [ "$mfu_method" != "CGROUP" ]; then
            if [ "$mfu_cached_any" = "true" ]; then
                log D "⚠️ [警告] 解冻扫描无结果(进程已退出或PID校验失败): $mfu_pkg"
            else
                log D "⚡ [解冻] 跳过(无存活进程): $mfu_pkg"
            fi
            MOD_FREEZER_UNFREEZE_PIDS_OUT=""

            mod_appops_set_pkg "$mfu_pkg" "allow"

            mod_freezer__cleanup_cache "$mfu_pkg" "full"
            lock_release_dir "$mfu_lock_dir"
            return
        fi

        mod_appops_set_pkg "$mfu_pkg" "allow"
        mfu_node_count=0
        if [ -n "${mfu_cg_nodes:-}" ]; then
            set -f
            # shellcheck disable=SC2086
            set -- $mfu_cg_nodes
            mfu_node_count=$#
            set +f
        fi

        if [ "$mfu_in_cg_disable" = "true" ] && [ "$mfu_method_src" = "CACHE" ]; then
            mfu_log_msg="⚡ [解冻] $mfu_pkg | 方式:Signal(熔断) | Cgroup回放:${mfu_cgroup_res:-false} | UIDs:$mfu_uids"
        else
            mfu_log_msg="⚡ [解冻] $mfu_pkg | 方式:Cgroup | UIDs:$mfu_uids"
        fi
        [ "$mfu_uids_empty" = "true" ] && mfu_log_msg="$mfu_log_msg | UID:空"
        mfu_log_msg="$mfu_log_msg | 节点:$mfu_node_count"
        if [ "$mfu_cgroup_res" = "true" ]; then
            log I "$mfu_log_msg"
        else
            if [ "$mfu_in_cg_disable" = "true" ] && [ "$mfu_method_src" = "CACHE" ]; then
                mfu_log_msg="$mfu_log_msg | Cgroup回放:失败"
            else
                mfu_log_msg="$mfu_log_msg | Cgroup:失败"
            fi
            [ -n "$mfu_cgroup_fail_nodes" ] && mfu_log_msg="$mfu_log_msg | 失败节点:$mfu_cgroup_fail_nodes"
            log W "$mfu_log_msg"
        fi
        if [ "$mfu_cgroup_res" = "true" ]; then
            mod_freezer__cleanup_cache "$mfu_pkg" "full"
        else
            mod_freezer__force_unfreeze_cgroup "$mfu_uids" "$mfu_cg_template"
            if [ "${LOG_MODE:-NONE}" = "DEBUG" ]; then
                log D "[解冻] 强制解冻(进程不存在) | pkg=$mfu_pkg | uids=${mfu_uids:-空} | result=$MOD_FREEZER__FORCE_UNFREEZE_RESULT"
            fi
            if [ "$MOD_FREEZER__FORCE_UNFREEZE_RESULT" = "true" ]; then
                mod_freezer__cleanup_cache "$mfu_pkg" "full"
            else
                if [ "${LOG_MODE:-NONE}" = "DEBUG" ]; then
                    log D "[解冻] 清理缓存(解冻失败) | pkg=$mfu_pkg"
                fi
                # Req 5: 解冻失败时统一使用 full 模式清理，避免状态不一致
                mod_freezer__cleanup_cache "$mfu_pkg" "full"
            fi
        fi
        MOD_FREEZER_UNFREEZE_PIDS_OUT=""
        lock_release_dir "$mfu_lock_dir"
        return
    fi

    mod_freezer__unfreeze_signal

    mfu_log_msg="⚡ [解冻] $mfu_pkg | PIDs: ${mfu_pids# }"
    if [ "$mfu_method" = "CGROUP" ]; then
        if [ "$mfu_in_cg_disable" = "true" ] && [ "$mfu_method_src" = "CACHE" ]; then
            mfu_log_msg="$mfu_log_msg | 方式:Signal(熔断)"
        else
            mfu_log_msg="$mfu_log_msg | 方式:Cgroup"
        fi
        if [ "$mfu_cgroup_res" != "true" ]; then
            if [ "$mfu_in_cg_disable" = "true" ] && [ "$mfu_method_src" = "CACHE" ]; then
                mfu_log_msg="$mfu_log_msg | Cgroup回放:失败"
            else
                mfu_log_msg="$mfu_log_msg | Cgroup:失败"
            fi
            [ -n "$mfu_cgroup_fail_nodes" ] && mfu_log_msg="$mfu_log_msg | 失败节点:$mfu_cgroup_fail_nodes"
        elif [ "$mfu_in_cg_disable" = "true" ] && [ "$mfu_method_src" = "CACHE" ]; then
            mfu_log_msg="$mfu_log_msg | Cgroup回放:成功"
        fi
    else
        mfu_log_msg="$mfu_log_msg | 方式:Signal"
        if [ -n "$mfu_cg_template" ] && [ -n "$mfu_uids" ]; then
            mod_freezer__force_unfreeze_cgroup "$mfu_uids" "$mfu_cg_template"
        fi
    fi
    if [ "$mfu_method" = "CGROUP" ] && [ "$mfu_cgroup_res" != "true" ]; then
        log W "$mfu_log_msg"

        mod_freezer__force_unfreeze_cgroup "$mfu_uids" "$mfu_cg_template"
        if [ "${LOG_MODE:-NONE}" = "DEBUG" ]; then
            log D "[解冻] 强制解冻(Cgroup失败) | pkg=$mfu_pkg | uids=${mfu_uids:-空} | pids=$mfu_pids | result=$MOD_FREEZER__FORCE_UNFREEZE_RESULT"
        fi
        if [ "$MOD_FREEZER__FORCE_UNFREEZE_RESULT" = "true" ]; then
            mod_freezer__cleanup_cache "$mfu_pkg" "full"
        else
            if [ "${LOG_MODE:-NONE}" = "DEBUG" ]; then
                log D "[解冻] 清理缓存(解冻失败) | pkg=$mfu_pkg"
            fi
            # Req 5: 解冻失败时统一使用 full 模式清理，避免状态不一致
            mod_freezer__cleanup_cache "$mfu_pkg" "full"
        fi

        MOD_FREEZER_UNFREEZE_PIDS_OUT=""
        lock_release_dir "$mfu_lock_dir"
        return
    fi

    log I "$mfu_log_msg"

    mod_freezer__cleanup_cache "$mfu_pkg" "full"
    lock_release_dir "$mfu_lock_dir"
}
mod_unfreeze_pkg_best_effort() {
    _u_pkg="$1"
    [ -n "$_u_pkg" ] || return 0

    _u_method="$(io_read_line "$CACHE_DIR/$_u_pkg.method")"
    case "$_u_method" in
        CGROUP|SIGNAL|V2_UID_TEMPLATE) ;;
        *) _u_method="UNKNOWN" ;;
    esac
    case "$_u_method" in
        V2_UID_TEMPLATE) _u_method="CGROUP" ;;
    esac

    _u_pfile="$CACHE_DIR/$_u_pkg"
    if [ -r "$_u_pfile" ]; then
        while IFS= read -r _u_line; do
            # 缓存格式为 "PID starttime"（由 sys_pid_cache_line 写入），须用 sys_pid_start_parse 解析
            sys_pid_start_parse "$_u_line"
            _u_pid="$_ps_pid"
            is_uint "$_u_pid" || continue
            [ -d "/proc/$_u_pid" ] || continue
            kill -CONT "$_u_pid" 2>/dev/null || :
        done < "$_u_pfile"
    fi

    if [ "$_u_method" = "CGROUP" ] && [ -n "${CG_TEMPLATE:-}" ] && [ -r "$UID_CACHE_DIR/$_u_pkg" ]; then
        _u_uids="$(io_read_line "$UID_CACHE_DIR/$_u_pkg")"
        for _u_uid in $_u_uids; do
            is_uint "$_u_uid" || continue
            _u_node="${CG_TEMPLATE}${_u_uid}/cgroup.freeze"
            [ -w "$_u_node" ] || continue
            printf '%s\n' "0" > "$_u_node" 2>/dev/null || :
        done
    fi

    sys_appops_restore_pkg "$_u_pkg"
    return 0
}
mod_unfreeze_all_best_effort() {
    sys_detect_cgroup_freeze_v2 >/dev/null 2>&1 || :
    _ua_any=0
    for _ua_mf in "$CACHE_DIR"/*.method; do
        [ -f "$_ua_mf" ] || continue
        _ua_any=1
        _ua_base="${_ua_mf##*/}"
        _ua_pkg="${_ua_base%.method}"
        mod_unfreeze_pkg_best_effort "$_ua_pkg"
    done
    if [ "$_ua_any" -eq 1 ]; then
        log I "解冻: 已按缓存执行 best-effort"
    else
        log W "解冻: 无缓存 (未发现 $CACHE_DIR/*.method)"
    fi
    return 0
}


# ============================================================================
# PART 4: 功能模块
# ============================================================================
mod_doze_ensure_enabled_once() {
    [ "${DOZE_ENSURE_ENABLED:-false}" = "true" ] || return 0
    [ "$HAS_DOZE_CMD" = "true" ] || return 0

    mdee_flag="$STATE_DIR/doze.enable.once"
    [ -f "$mdee_flag" ] && return 0

    if sys_dumpsys_safe 2 deviceidle enable >/dev/null 2>&1; then
        io_atomic_write_str "$mdee_flag" "1" >/dev/null 2>&1 || :
    else
        io_atomic_write_str "$mdee_flag" "0" >/dev/null 2>&1 || :
    fi
    return 0
}
mod_doze_enter() {
    [ "$ENABLE_DOZE" != "true" ] && return
    [ "$HAS_DOZE_CMD" != "true" ] && return

    [ -f "$STATE_DIR/game.mode" ] && return

    case "${DOZE_SKIP_ON_AUDIO:-true}" in
        true)
            if [ "${ENABLE_AUDIO_PROTECT:-false}" = "true" ] && \
               [ "${AUDIO_MEDIASESSION_READY:-false}" = "true" ] && \
               [ "${AUDIO_MEDIA_PLAYING:-false}" = "true" ]; then
                log D "🎵 [休眠] 跳过: 检测到媒体播放"
                return
            fi
            ;;
    esac

    mde_screen_status=""
    mde_raw_screen=$(sys_dumpsys_safe 2 deviceidle get screen 2>/dev/null)
    mde_screen_status="${mde_raw_screen%%[[:space:]]*}"
    [ "$mde_screen_status" = "true" ] && return

    mod_doze_ensure_enabled_once
    mde_type="$(sys_doze_effective_type)"
    sys_dumpsys_safe 2 deviceidle force-idle "$mde_type" >/dev/null 2>&1

    mde_actual_state=""
    mde_raw_state=$(sys_dumpsys_safe 2 deviceidle get "$mde_type" 2>/dev/null)
    mde_actual_state="${mde_raw_state%%[[:space:]]*}"

    if [ "$mde_actual_state" = "IDLE" ]; then
        rm -f "$STATE_DIR/doze.fail.win.start" "$STATE_DIR/doze.fail.win.count" "$STATE_DIR/doze.force.light.until" 2>/dev/null
        log I "🌙 [休眠] 成功进入 Doze ($mde_type)"
    else
        if [ "$mde_type" = "deep" ] && [ "${DOZE_FALLBACK_LIGHT:-true}" = "true" ]; then
            sys_dumpsys_safe 2 deviceidle force-idle light >/dev/null 2>&1

            mde_light_state=""
            mde_raw_light=$(sys_dumpsys_safe 2 deviceidle get light 2>/dev/null)
            mde_light_state="${mde_raw_light%%[[:space:]]*}"

            if [ "$mde_light_state" = "IDLE" ]; then
                rm -f "$STATE_DIR/doze.fail.win.start" "$STATE_DIR/doze.fail.win.count" "$STATE_DIR/doze.force.light.until" 2>/dev/null
                log I "🌙 [休眠] 回退成功: deep=$mde_actual_state -> light=IDLE"
            else
                log W "⚠️ [休眠] 进入失败: deep=$mde_actual_state light=$mde_light_state (可能持有Wakelock或前台服务)"
                sys_doze_fail_bump
                sys_doze_fail_record "$mde_type" "$mde_actual_state" "$mde_light_state" "enter_fail"
                sys_obs_event_allow "doze_fail" 30
                if [ "$SYS_OBS_EVENT_ALLOW_OUT" = "true" ]; then
                    _dd_pwr_sum="$(sys_doze_power_summary)"
                    sys_doze_fail_record "$mde_type" "$mde_actual_state" "$mde_light_state" "enter_fail" "${_dd_pwr_sum:-}"
                    [ -n "$_dd_pwr_sum" ] && log W "⚠️ [休眠] DozeFailDiag: deep=$mde_actual_state light=$mde_light_state | $_dd_pwr_sum"
                fi
            fi
        else
            log W "⚠️ [休眠] 进入失败: 状态=$mde_actual_state (可能持有Wakelock或前台服务)"
            sys_doze_fail_bump
            sys_doze_fail_record "$mde_type" "$mde_actual_state" "" "enter_fail"
            sys_obs_event_allow "doze_fail" 30
            if [ "$SYS_OBS_EVENT_ALLOW_OUT" = "true" ]; then
                _dd_pwr_sum="$(sys_doze_power_summary)"
                sys_doze_fail_record "$mde_type" "$mde_actual_state" "" "enter_fail" "${_dd_pwr_sum:-}"
                [ -n "$_dd_pwr_sum" ] && log W "⚠️ [休眠] DozeFailDiag: state=$mde_actual_state | $_dd_pwr_sum"
            fi
        fi
    fi
}
mod_doze_exit() {
    [ "$ENABLE_DOZE" != "true" ] && return
    [ "$HAS_DOZE_CMD" != "true" ] && return

    sys_obs_event_allow "doze_exit" 2
    [ "$SYS_OBS_EVENT_ALLOW_OUT" = "true" ] || return

    sys_dumpsys_safe 2 deviceidle unforce >/dev/null 2>&1
    sys_dumpsys_safe 2 deviceidle motion >/dev/null 2>&1
    sys_dumpsys_safe 2 deviceidle step >/dev/null 2>&1
    log I "🔓 [唤醒] 退出休眠"
}
mod_monitor_handle_screen_event() {
    _mhse_type="$1"

    if [ "$_mhse_type" = "SCREEN_OFF" ]; then
        if [ "$OBS_LOG_SCREEN" = "true" ]; then
            sm_prev_state=""
            [ -f "$STATE_DIR/screen.state" ] && read -r sm_prev_state < "$STATE_DIR/screen.state" 2>/dev/null || sm_prev_state=""
            if [ "$sm_prev_state" != "OFF" ]; then
                sys_obs_event_allow "screen_off"
                if [ "$SYS_OBS_EVENT_ALLOW_OUT" = "true" ]; then
                    sys_battery_get_snapshot "detailed" "screen_off"
                    sm_obs_batt="${SYS_BATT_SNAPSHOT_STR:-}"
                    sm_obs_level="${SYS_BATT_SNAPSHOT_LEVEL:-}"
                    sm_obs_powered="${SYS_BATT_SNAPSHOT_POWERED:-}"
                    sm_obs_mem=""
                    if [ "$OBS_LOG_MEM" = "true" ]; then
                        sys_mem_usage_summary
                        sm_obs_mem="${SYS_MEM_SUMMARY_OUT:-}"
                    fi
                    sm_obs_msg="🔋 [电量] 锁屏前 | ${sm_obs_batt:-level=?}"
                    [ -n "$sm_obs_mem" ] && sm_obs_msg="$sm_obs_msg | $sm_obs_mem"
                    log I "$sm_obs_msg"

                    if [ -n "$sm_obs_level" ]; then
                        io_atomic_write_str "$STATE_DIR/screen.off.level" "$sm_obs_level" >/dev/null 2>&1 || :
                    fi
                    sys_now_uptime_s_update
                    io_atomic_write_str "$STATE_DIR/screen.off.uptime" "$SYS_NOW_UPTIME_S" >/dev/null 2>&1 || :
                    # shellcheck disable=SC2015
                    [ -n "$sm_obs_powered" ] && io_atomic_write_str "$STATE_DIR/screen.off.powered" "$sm_obs_powered" >/dev/null 2>&1 || :
                fi
            fi
        fi
        if [ "$ENABLE_FREEZER" = "true" ] || [ "$ENABLE_DOZE" = "true" ]; then
            io_atomic_write_str "$STATE_DIR/screen.state" "OFF"
            sys_new_token_update
            sm_token="$SYS_NEW_TOKEN_OUT"
            io_atomic_write_str "$STATE_DIR/screen.token" "$sm_token"
            sys_bg_spawn sh "$SCRIPT_PATH" --worker-doze "$sm_token"
            [ "$ENABLE_DOZE" = "true" ] && log I "🔒 [锁屏] 准备进入休眠..."
        fi
        return 0
    fi

    if [ "$_mhse_type" = "SCREEN_ON" ]; then
        if [ "$OBS_LOG_SCREEN" = "true" ]; then
            sm_prev_state=""
            [ -f "$STATE_DIR/screen.state" ] && read -r sm_prev_state < "$STATE_DIR/screen.state" 2>/dev/null || sm_prev_state=""
            if [ "$sm_prev_state" != "ON" ]; then
                sys_obs_event_allow "screen_on"
                if [ "$SYS_OBS_EVENT_ALLOW_OUT" = "true" ]; then
                    sys_battery_get_snapshot "detailed" "screen_on"
                    sm_on_level="${SYS_BATT_SNAPSHOT_LEVEL:-}"
                    sm_obs_batt="${SYS_BATT_SNAPSHOT_STR:-}"
                    sm_obs_mem=""
                    if [ "$OBS_LOG_MEM" = "true" ]; then
                        sys_mem_usage_summary
                        sm_obs_mem="${SYS_MEM_SUMMARY_OUT:-}"
                    fi

                    sm_off_level=""
                    sm_off_uptime=0
                    [ -f "$STATE_DIR/screen.off.level" ] && read -r sm_off_level < "$STATE_DIR/screen.off.level" 2>/dev/null || sm_off_level=""
                    [ -f "$STATE_DIR/screen.off.uptime" ] && read -r sm_off_uptime < "$STATE_DIR/screen.off.uptime" 2>/dev/null || sm_off_uptime=0
                    case "$sm_off_uptime" in
                        ''|*[!0-9]*) sm_off_uptime=0 ;;
                    esac

                    sys_now_uptime_s_update
                    sm_now_uptime="$SYS_NOW_UPTIME_S"
                    case "$sm_now_uptime" in
                        ''|*[!0-9]*) sm_now_uptime=0 ;;
                    esac

                    sm_obs_msg="🔋 [电量] 亮屏后 | ${sm_obs_batt:-level=?}"

                    case "$sm_off_level" in
                        ''|*[!0-9]*) sm_off_level="" ;;
                    esac
                    case "$sm_on_level" in
                        ''|*[!0-9]*) sm_on_level="" ;;
                    esac
                    if [ -n "$sm_off_level" ] && [ -n "$sm_on_level" ]; then
                        sm_delta=$((sm_on_level - sm_off_level))
                        sm_delta_str="$sm_delta"
                        [ "$sm_delta" -gt 0 ] && sm_delta_str="+$sm_delta"
                        sm_obs_msg="$sm_obs_msg | from=${sm_off_level}%->${sm_on_level}% | Δ=${sm_delta_str}%"
                    fi

                    if [ "$sm_now_uptime" -gt 0 ] && [ "$sm_off_uptime" -gt 0 ] && [ "$sm_now_uptime" -ge "$sm_off_uptime" ]; then
                        sm_off_dur_s=$((sm_now_uptime - sm_off_uptime))
                        sm_off_h=$((sm_off_dur_s / 3600))
                        sm_off_m=$(((sm_off_dur_s % 3600) / 60))
                        sm_off_s=$((sm_off_dur_s % 60))
                        case "$sm_off_h" in
                            [0-9]) sm_off_h2="0$sm_off_h" ;;
                            *) sm_off_h2="$sm_off_h" ;;
                        esac
                        case "$sm_off_m" in
                            [0-9]) sm_off_m2="0$sm_off_m" ;;
                            *) sm_off_m2="$sm_off_m" ;;
                        esac
                        case "$sm_off_s" in
                            [0-9]) sm_off_s2="0$sm_off_s" ;;
                            *) sm_off_s2="$sm_off_s" ;;
                        esac
                        sm_obs_msg="$sm_obs_msg | off=${sm_off_h2}:${sm_off_m2}:${sm_off_s2}"
                    fi

                    [ -n "$sm_obs_mem" ] && sm_obs_msg="$sm_obs_msg | $sm_obs_mem"
                    log I "$sm_obs_msg"
                fi
            fi
        fi
        io_atomic_write_str "$STATE_DIR/screen.state" "ON"
        [ "$ENABLE_DOZE" = "true" ] && mod_doze_exit
        return 0
    fi

    return 0
}
mod_performance_boost() {
    mpb_pkg="$1"
    mpb_arg_pids="${2:-}"

    # P3-FIX: 前置防抖检查（移到函数开头）
    sys_now_uptime_s_update
    mpb_now="${SYS_NOW_UPTIME_S:-0}"
    is_uint "$mpb_now" || mpb_now=0

    mpb_last_uptime=0
    mpb_last_pkg=""
    [ -f "$STATE_DIR/topbg.last_uptime" ] && read -r mpb_last_uptime < "$STATE_DIR/topbg.last_uptime" 2>/dev/null || mpb_last_uptime=0
    [ -f "$STATE_DIR/topbg.last_pkg" ] && read -r mpb_last_pkg < "$STATE_DIR/topbg.last_pkg" 2>/dev/null || mpb_last_pkg=""
    is_uint "$mpb_last_uptime" || mpb_last_uptime=0

    mpb_debounce_s="${TOP_DEBOUNCE_S:-3}"
    is_uint "$mpb_debounce_s" || mpb_debounce_s=3

    # P3-FIX: 防抖检查 - 同一包名在窗口内跳过
    if [ -n "$mpb_last_pkg" ] && [ "$mpb_last_pkg" = "$mpb_pkg" ]; then
        if [ "$mpb_now" -gt 0 ] && [ "$mpb_last_uptime" -gt 0 ]; then
            if [ $((mpb_now - mpb_last_uptime)) -lt "$mpb_debounce_s" ]; then
                [ "${LOG_MODE:-NONE}" = "DEBUG" ] && \
                    log D "⏳ [Top] 防抖跳过 | pkg=$mpb_pkg | elapsed=$((mpb_now - mpb_last_uptime))s"
                return 0
            fi
        fi
    fi

    # P3-FIX: 更新防抖状态（在操作之前）
    [ "$mpb_now" -gt 0 ] && io_atomic_write_quiet "$STATE_DIR/topbg.last_uptime" "$mpb_now"
    io_atomic_write_quiet "$STATE_DIR/topbg.last_pkg" "$mpb_pkg"

    mpb_src="uids"
    mpb_uids=""
    mpb_pids=""
    mpb_pid_mode=""

    if [ -n "$mpb_arg_pids" ]; then
        mpb_src="arg"
        mpb_valid=""
        set -f
        for mpb_pid in $mpb_arg_pids; do
            case "$mpb_pid" in
                ''|*[!0-9]*) continue ;;
            esac
            [ -d "/proc/$mpb_pid" ] || continue
            case " $mpb_valid " in
                *" $mpb_pid "*) ;;
                *) mpb_valid="${mpb_valid}${mpb_valid:+ }$mpb_pid" ;;
            esac
        done
        set +f
        mpb_pids="$mpb_valid"
        [ -n "$mpb_pids" ] && mpb_pid_mode="arg"
    fi

    if [ -z "$mpb_pids" ]; then
        mpb_src="uids"
        sys_get_all_uids "$mpb_pkg"
        mpb_uids="$SYS_GET_ALL_UIDS_OUT"
        sys_get_pids_update "$mpb_uids"
        mpb_pids="$SYS_GET_PIDS_OUT"
        mpb_pid_mode="$SYS_GET_PIDS_MODE_OUT"

        mpb_retry_tried="false"
        mpb_retry_hit="false"
        if [ "${LOG_MODE:-NONE}" = "DEBUG" ] && [ "${OBS_LOG_TOPBG:-false}" = "true" ] && [ "${TOP_PIDS0_RETRY:-false}" = "true" ]; then
            case "${mpb_pid_mode:-}" in
                *0)
                    mpb_retry_tried="true"
                    mpb_retry_s="${TOP_PIDS0_RETRY_S:-1}"
                    case "$mpb_retry_s" in
                        ''|*[!0-9]*) mpb_retry_s=1 ;;
                    esac
                    [ "$mpb_retry_s" -gt 0 ] && sleep "$mpb_retry_s"
                    sys_get_pids_update "$mpb_uids"
                    mpb_pids="$SYS_GET_PIDS_OUT"
                    mpb_pid_mode="$SYS_GET_PIDS_MODE_OUT"
                    [ -n "$mpb_pids" ] && mpb_retry_hit="true"
                    ;;
            esac
        fi
    else
        if [ "${LOG_MODE:-NONE}" = "DEBUG" ] && [ "${OBS_LOG_TOPBG:-false}" = "true" ]; then
            sys_get_all_uids "$mpb_pkg"
            mpb_uids="$SYS_GET_ALL_UIDS_OUT"
        fi
    fi

    sys_detect_tools_once
    mpb_has_renice="${HAS_RENICE:-false}"

    if [ "$CGROUP_PATHS_DETECTED" != "true" ]; then
        sys_detect_cgroup_paths
    fi
    mpb_cg_procs=""
    if [ -n "$CGROUP_TOP_PATH" ] && [ -w "$CGROUP_TOP_PATH/cgroup.procs" ]; then
        mpb_cg_procs="$CGROUP_TOP_PATH/cgroup.procs"
    fi

    mpb_did_renice="false"
    mpb_did_top="false"

    for mpb_pid in $mpb_pids; do
        if [ -d "/proc/$mpb_pid" ]; then
            if [ "$mpb_has_renice" = "true" ]; then
                if renice -n -10 -p "$mpb_pid" 2>/dev/null; then
                    mpb_did_renice="true"
                elif renice -10 -p "$mpb_pid" 2>/dev/null; then
                    mpb_did_renice="true"
                fi
            fi

            if [ -n "$mpb_cg_procs" ]; then
                echo "$mpb_pid" > "$mpb_cg_procs" 2>/dev/null
                mpb_did_top="true"
            fi
        fi
    done

    if [ "${LOG_MODE:-NONE}" = "DEBUG" ] && [ "${OBS_LOG_TOPBG:-false}" = "true" ]; then
        mpb_uids_empty="false"
        [ -z "$mpb_uids" ] && mpb_uids_empty="true"

        mpb_cg_top_w="false"
        [ -n "$mpb_cg_procs" ] && mpb_cg_top_w="true"

        set -f
        # shellcheck disable=SC2086
        set -- $mpb_pids
        mpb_pid_n=$#
        set +f
        log D "🚀 [Top] $mpb_pkg | top=${mpb_did_top:-false} | renice=${mpb_did_renice:-false} | pids=$mpb_pid_n | src=$mpb_src | pid_mode=${mpb_pid_mode:-} | retry=${mpb_retry_tried:-false}:${mpb_retry_hit:-false} | uids_empty=$mpb_uids_empty | cg_top_w=$mpb_cg_top_w | has_renice=$mpb_has_renice"
    fi
}
mod_game_enter() {
    mge_pkg="$1"
    [ -n "$mge_pkg" ] || return

    if [ -f "$STATE_DIR/game.mode" ]; then
        mge_old_pkg=""
        read -r mge_old_pkg < "$STATE_DIR/game.mode" 2>/dev/null || mge_old_pkg=""
        if [ -n "$mge_old_pkg" ] && [ "$mge_old_pkg" != "$mge_pkg" ]; then
            mod_game_exit
        else
            return
        fi
    fi

    io_atomic_write_str "$STATE_DIR/game.mode" "$mge_pkg" 2>/dev/null || return
    log I "🎮 [游戏] 模式启动: $mge_pkg"

    if [ "$GAME_THREAD_OPT" = "true" ]; then
        mod_performance_boost "$mge_pkg"
    fi

    if [ "$GAME_CLEAN_MEM" = "true" ]; then
        sys_now_uptime_s_update
        mge_now_uptime="$SYS_NOW_UPTIME_S"
        mge_last_uptime="0"
        if [ -f "$STATE_DIR/last_dropcache.uptime" ]; then
            read -r mge_last_uptime < "$STATE_DIR/last_dropcache.uptime" 2>/dev/null || mge_last_uptime="0"
        fi
        is_uint "$mge_last_uptime" || mge_last_uptime=0
        if [ "$mge_now_uptime" -gt 0 ] && [ "$mge_last_uptime" -gt 0 ]; then
            if [ $((mge_now_uptime - mge_last_uptime)) -lt "$GAME_DROP_CACHE_MIN_INTERVAL" ]; then
                :
            else
                if sys_drop_caches_once "game"; then
                    log D "🧹 [游戏] Drop Cache 完成 | tag=game"
                else
                    log D "🧹 [游戏] Drop Cache 跳过/失败 | tag=game"
                fi
                io_atomic_write_str "$STATE_DIR/last_dropcache.uptime" "$mge_now_uptime" 2>/dev/null
            fi
        else
            if sys_drop_caches_once "game"; then
                log D "🧹 [游戏] Drop Cache 完成 | tag=game"
            else
                log D "🧹 [游戏] Drop Cache 跳过/失败 | tag=game"
            fi
            [ "$mge_now_uptime" -gt 0 ] && io_atomic_write_str "$STATE_DIR/last_dropcache.uptime" "$mge_now_uptime" 2>/dev/null
        fi
    fi

    mge_charge_st="false"
    [ -f "$STATE_DIR/charge.state" ] && read -r mge_charge_st < "$STATE_DIR/charge.state" 2>/dev/null

    if [ "$GAME_BYPASS_CHARGING" = "true" ] && [ "$mge_charge_st" = "true" ]; then
        mge_bypass_res="$(sys_ctrl_bypass_charging 1)"
        if [ "$mge_bypass_res" = "true" ]; then
            log I "🔌 [电源] 旁路供电: 已启用"
        else
            log I "🔌 [电源] 旁路供电: 未生效(无可写节点或权限不足)"
        fi
    fi
}
mod_game_exit() {
    [ ! -f "$STATE_DIR/game.mode" ] && return

    rm -f "$STATE_DIR/game.mode"
    log I "🎮 [游戏] 模式结束"

    [ "$GAME_BYPASS_CHARGING" = "true" ] && sys_ctrl_bypass_charging 0 >/dev/null
}
mod_power_event() {
    pe_new=""
    case "${1:-}" in
        connected) pe_new="true" ;;
        disconnected) pe_new="false" ;;
        *) return 0 ;;
    esac

    pe_old=""
    [ -f "$STATE_DIR/charge.state" ] && read -r pe_old < "$STATE_DIR/charge.state" 2>/dev/null || pe_old=""
    if [ "$pe_new" != "$pe_old" ]; then
        io_atomic_write_str "$STATE_DIR/charge.state" "$pe_new" >/dev/null 2>&1 || :
    fi

    if [ "$pe_new" = "true" ]; then
        pe_msg="🔌 [电源] 已连接"
        if [ "$OBS_LOG_POWER" = "true" ]; then
            sys_obs_event_allow "power_connected"
            if [ "$SYS_OBS_EVENT_ALLOW_OUT" = "true" ]; then
                sys_battery_get_snapshot "detailed" "power_connected"
                pe_msg="$pe_msg | ${SYS_BATT_SNAPSHOT_STR:-level=?}"
                if [ "${SYS_BATT_SNAPSHOT_POWERED:-}" = "true" ] && [ "${SYS_BATT_SNAPSHOT_STATUS:-}" = "Not charging" ]; then
                    pe_msg="$pe_msg | 已插但未充电"
                elif [ "${SYS_BATT_SNAPSHOT_STATUS:-}" = "Full" ]; then
                    pe_msg="$pe_msg | 已满电"
                fi
                if [ "$OBS_LOG_MEM" = "true" ]; then
                    sys_mem_usage_summary
                    [ -n "${SYS_MEM_SUMMARY_OUT:-}" ] && pe_msg="$pe_msg | $SYS_MEM_SUMMARY_OUT"
                fi
            fi
        fi
        log I "$pe_msg"

        if [ "$ENABLE_GAME_MODE" = "true" ] && \
           [ "$GAME_BYPASS_CHARGING" = "true" ] && \
           [ -f "$STATE_DIR/game.mode" ]; then
            pe_bypass_res="$(sys_ctrl_bypass_charging 1)"
            if [ "$pe_bypass_res" = "true" ]; then
                log I "🔌 [电源] 旁路供电: 已启用"
            else
                log I "🔌 [电源] 旁路供电: 未生效(无可写节点或权限不足)"
            fi
        fi
    elif [ "$pe_new" = "false" ]; then
        pe_msg="🔋 [电源] 已断开"
        if [ "$OBS_LOG_POWER" = "true" ]; then
            sys_obs_event_allow "power_disconnected"
            if [ "$SYS_OBS_EVENT_ALLOW_OUT" = "true" ]; then
                sys_battery_get_snapshot "detailed" "power_disconnected"
                pe_msg="$pe_msg | ${SYS_BATT_SNAPSHOT_STR:-level=?}"
                if [ "$OBS_LOG_MEM" = "true" ]; then
                    sys_mem_usage_summary
                    [ -n "${SYS_MEM_SUMMARY_OUT:-}" ] && pe_msg="$pe_msg | $SYS_MEM_SUMMARY_OUT"
                fi
            fi
        fi
        log I "$pe_msg"

        [ "$GAME_BYPASS_CHARGING" = "true" ] && sys_ctrl_bypass_charging 0 >/dev/null
    fi
}
mod_appops_set_pkg() {
    _mas_pkg="$1"
    _mas_mode="$2"
    [ -n "$_mas_pkg" ] || return 0
    case "$_mas_mode" in
        ignore|allow) ;;
        *) return 0 ;;
    esac

    sys_detect_tools_once
    [ "${HAS_CMD_BIN:-false}" = "true" ] || return 0

    # 状态缓存：避免重复设置相同状态（减少 fork 开销）
    _mas_cache_file="$STATE_DIR/$_mas_pkg.appops"
    _mas_cached=""
    [ -f "$_mas_cache_file" ] && read -r _mas_cached < "$_mas_cache_file" 2>/dev/null
    [ "$_mas_cached" = "$_mas_mode" ] && return 0

    # Fix: >/dev/null 2>&1 同时抑制 cmd 的 stdout 错误信息（cmd 错误走 stdout，非 stderr）
    # Fix: 跟踪成功状态，仅在至少一次调用成功时更新缓存，避免 Binder 失败后"幽灵状态"
    _mas_ok=0
    "$CMD_BIN" appops set "$_mas_pkg" RUN_IN_BACKGROUND "$_mas_mode" >/dev/null 2>&1 \
        && _mas_ok=1
    # OPT-F05: 仅在设备支持时调用 RUN_ANY_IN_BACKGROUND
    if [ "$DEVICE_HAS_RUN_ANY_IN_BG" = "true" ]; then
        "$CMD_BIN" appops set "$_mas_pkg" RUN_ANY_IN_BACKGROUND "$_mas_mode" >/dev/null 2>&1 \
            && _mas_ok=1
    fi
    if [ "$ENABLE_WAKELOCK_BLOCK" = "true" ]; then
        "$CMD_BIN" appops set "$_mas_pkg" WAKE_LOCK "$_mas_mode" >/dev/null 2>&1 \
            && _mas_ok=1
    fi

    # 仅在至少一次调用成功时更新缓存；失败时保留旧缓存，下次调用将重试
    [ "$_mas_ok" -eq 1 ] && io_atomic_write_quiet "$_mas_cache_file" "$_mas_mode"
    return 0
}
mod_mem_check() {
    [ "$ENABLE_MEMORY_GUARD" != "true" ] && return
    [ "$MEM_THRESHOLD_KB" -eq 0 ] && return

    mmc_mem_avail_kb=0
    while read -r mmc_line; do
        case "$mmc_line" in
            MemAvailable:*)
                mmc_mem_avail_kb="${mmc_line#MemAvailable:}"
                sys_ws_first_token "$mmc_mem_avail_kb"
                mmc_mem_avail_kb="${SYS_WS_FIRST_TOKEN_OUT:-}"
                break
                ;;
        esac
    done < "/proc/meminfo"

    if [ "$mmc_mem_avail_kb" -lt "$MEM_THRESHOLD_KB" ]; then
        mmc_oldest_pkg=""
        mmc_oldest_mtime=""
        for mmc_file in "$CACHE_DIR"/*; do
            [ -f "$mmc_file" ] || continue
            mmc_base="${mmc_file##*/}"
            case "$mmc_base" in
                *.method) continue ;;
                *.*) ;;
                *) continue ;;
            esac
            mmc_mtime=""
            sys_file_mtime_s "$mmc_file" && mmc_mtime="$SYS_FILE_MTIME_OUT"
            if [ -z "$mmc_oldest_pkg" ]; then
                mmc_oldest_mtime="$mmc_mtime"
                mmc_oldest_pkg="$mmc_base"
                continue
            fi
            if [ -n "$mmc_mtime" ] && [ -n "$mmc_oldest_mtime" ] && [ "$mmc_mtime" -lt "$mmc_oldest_mtime" ]; then
                mmc_oldest_mtime="$mmc_mtime"
                mmc_oldest_pkg="$mmc_base"
                continue
            fi
            if [ -n "$mmc_mtime" ] && [ -z "$mmc_oldest_mtime" ]; then
                mmc_oldest_mtime="$mmc_mtime"
                mmc_oldest_pkg="$mmc_base"
            fi
        done

        if [ -n "$mmc_oldest_pkg" ] && [ -f "$CACHE_DIR/$mmc_oldest_pkg" ]; then
            sys_get_all_uids "$mmc_oldest_pkg"
            mmc_uids="$SYS_GET_ALL_UIDS_OUT"
            mmc_pids=""
            while read -r mmc_line; do
                sys_pid_start_parse "$mmc_line"
                mmc_pid="$_ps_pid"
                [ -n "$mmc_pid" ] || continue
                mmc_pids="$mmc_pids $mmc_pid"
            done < "$CACHE_DIR/$mmc_oldest_pkg"

            mmc_killed=0
            for mmc_pid in $mmc_pids; do
                if [ -n "$mmc_uids" ] && sys_verify_pid "$mmc_pid" "$mmc_oldest_pkg" "$mmc_uids"; then
                    kill -9 "$mmc_pid" 2>/dev/null && mmc_killed=$((mmc_killed + 1))
                fi
            done

            # R3-6: 完整清理所有关联缓存（PID/.method/.protect/.token/.unfreeze.*）
            mod_freezer__cleanup_cache "$mmc_oldest_pkg" "full"

            log I "🧹 [内存] 清理: $mmc_oldest_pkg | killed=$mmc_killed | 剩余:$((mmc_mem_avail_kb/1024))MB"
        fi
    fi
}


# ============================================================================
# PART 5: Worker 入口
# ============================================================================
do_freeze_worker() {
    sys_detect_environment "Worker"

    dfw_pkg="$1"
    dfw_token="$2"

    [ "$ENABLE_FREEZER" != "true" ] && return
    validate_pkg_name "$dfw_pkg" || return

    log D "🔧 [Worker] 开始 | pkg=$dfw_pkg"

    # OPT-R01: Worker Guard 锁分片 - 按包名哈希分配桶，提升并发度 8 倍
    sys_worker_guard_bucket "$dfw_pkg"
    dfw_guard_lock="$LOCK_BASE_DIR/workers.guard.$SYS_WORKER_GUARD_BUCKET_OUT.lock"
    # bucket 锁超时 → 写入 DEFER_DIR 供 Doze worker 兜底处理
    dfw_guard_try=0
    while ! lock_acquire_dir "$dfw_guard_lock" 10 "worker_guard"; do
        dfw_guard_try=$((dfw_guard_try + 1))
        if [ "$dfw_guard_try" -ge 3 ]; then
            validate_pkg_name "$dfw_pkg" && \
                : > "$DEFER_DIR/$dfw_pkg" 2>/dev/null
            [ "${LOG_MODE:-NONE}" = "DEBUG" ] && \
                log D "🔧 [Worker] Guard 锁超时 → 写入 DEFER | pkg=$dfw_pkg"
            return
        fi
        sleep 1
    done
    # Worker 进程数超上限 → 写入 DEFER_DIR 供 Doze worker 兜底
    if ! sys_cleanup_workers "$MAX_WORKER_PROCESSES"; then
        validate_pkg_name "$dfw_pkg" && \
            : > "$DEFER_DIR/$dfw_pkg" 2>/dev/null
        log D "🔧 [Worker] Worker上限/清理锁冲突 → 写入 DEFER | pkg=$dfw_pkg"
        lock_release_dir "$dfw_guard_lock"
        return
    fi
    sys_pid_starttime_ticks "$$" 2>/dev/null || :
    dfw_worker_st="$SYS_PID_STARTTIME_OUT"
    case "$dfw_worker_st" in ''|*[!0-9]*|0) lock_release_dir "$dfw_guard_lock"; return ;; esac
    io_atomic_write_str "$WORKER_DIR/${dfw_pkg}_$$" "$$ $dfw_worker_st"
    lock_release_dir "$dfw_guard_lock"
    trap 'rm -f "$WORKER_DIR/${dfw_pkg}_$$" 2>/dev/null' EXIT INT TERM HUP QUIT ABRT

    dfw_total_delay="${FREEZE_DELAY:-0}"
    is_uint "$dfw_total_delay" || dfw_total_delay=0

    dfw_remaining="$dfw_total_delay"
    while [ "$dfw_remaining" -gt 0 ]; do
        # OPT-R02: Token 验证间隔从 4s 延长到 10s，减少 60-80% I/O
        dfw_sleep_s=10
        [ "$dfw_remaining" -lt "$dfw_sleep_s" ] && dfw_sleep_s="$dfw_remaining"
        sleep "$dfw_sleep_s"
        dfw_remaining=$((dfw_remaining - dfw_sleep_s))

        dfw_current_token=""
        [ -f "$STATE_DIR/$dfw_pkg.token" ] && read -r dfw_current_token < "$STATE_DIR/$dfw_pkg.token" 2>/dev/null
        if [ "$dfw_token" != "$dfw_current_token" ]; then
            if [ "${LOG_MODE:-NONE}" = "DEBUG" ] && sys_should_log_token_invalid "$dfw_pkg"; then
                log D "🔄 [Worker] Token 失效 | pkg=$dfw_pkg"
            fi
            return
        fi
    done

    dfw_current_token=""
    [ -f "$STATE_DIR/$dfw_pkg.token" ] && read -r dfw_current_token < "$STATE_DIR/$dfw_pkg.token" 2>/dev/null
    if [ "$dfw_token" != "$dfw_current_token" ]; then
        if [ "${LOG_MODE:-NONE}" = "DEBUG" ] && sys_should_log_token_invalid "$dfw_pkg"; then
            log D "🔄 [Worker] Token 失效 | pkg=$dfw_pkg"
        fi
        return
    fi

    dfw_fg=""
    [ -f "$STATE_DIR/monitor.fg" ] && read -r dfw_fg < "$STATE_DIR/monitor.fg" 2>/dev/null || dfw_fg=""
    if [ -n "$dfw_fg" ] && [ "$dfw_pkg" = "$dfw_fg" ]; then
        if [ "${LOG_MODE:-NONE}" = "DEBUG" ]; then
            log D "🛡️ [Worker] 跳过冻结(当前前台) | pkg=$dfw_pkg"
        fi
        return
    fi

    dfw_now=0
    sys_now_uptime_s_update
    dfw_now="${SYS_NOW_UPTIME_S:-0}"
    is_uint "$dfw_now" || dfw_now=0

    dfw_unfreeze_next=0
    dfw_unfreeze_next_file="$STATE_DIR/$dfw_pkg.unfreeze.next_uptime"
    if [ -f "$dfw_unfreeze_next_file" ]; then
        sys_read_uint_file "$dfw_unfreeze_next_file" "0"
        dfw_unfreeze_next="$SYS_READ_UINT_FILE_OUT"
    fi
    if [ "$dfw_now" -gt 0 ] && [ "$dfw_unfreeze_next" -gt 0 ] && [ "$dfw_now" -lt "$dfw_unfreeze_next" ]; then
        if [ "${LOG_MODE:-NONE}" = "DEBUG" ]; then
            log D "🛡️ [Worker] 跳过冻结(解冻防抖) | pkg=$dfw_pkg"
        fi
        return
    fi

    dfw_gap_s="${FREEZE_RECHECK_SWITCH_GAP_S:-3}"
    is_uint "$dfw_gap_s" || dfw_gap_s=3
    if [ "$dfw_gap_s" -gt 0 ]; then
        dfw_last_sw=0
        dfw_last_sw_pkg=""
        if [ -f "$STATE_DIR/monitor.last_switch_pkg" ]; then
            read -r dfw_last_sw_pkg < "$STATE_DIR/monitor.last_switch_pkg" 2>/dev/null || dfw_last_sw_pkg=""
        fi
        if [ -f "$STATE_DIR/monitor.last_switch_uptime" ]; then
            sys_read_uint_file "$STATE_DIR/monitor.last_switch_uptime" "0"
            dfw_last_sw="$SYS_READ_UINT_FILE_OUT"
        fi
        if [ -n "$dfw_last_sw_pkg" ] && [ "$dfw_last_sw_pkg" = "$dfw_pkg" ] && [ "$dfw_now" -gt 0 ] && [ "$dfw_last_sw" -gt 0 ] && [ $((dfw_now - dfw_last_sw)) -lt "$dfw_gap_s" ]; then
            if [ "${LOG_MODE:-NONE}" = "DEBUG" ]; then
                log D "🛡️ [Worker] 跳过冻结(切换防抖) | pkg=$dfw_pkg | gap=${dfw_gap_s}s"
            fi
            return
        fi
    fi

    mod_freezer_freeze "$dfw_pkg" "" "" "$dfw_token"
    log D "✅ [Worker] 完成 | pkg=$dfw_pkg"
}
do_screen_off_worker() {
    # sys_detect_environment 已由 dispatcher (--worker-doze 分支) 调用，此处无需重复
    dsow_token="$1"
    sleep "$DOZE_DELAY"

    dsow_current_state="OFF"
    [ -f "$STATE_DIR/screen.state" ] && read -r dsow_current_state < "$STATE_DIR/screen.state" 2>/dev/null || dsow_current_state="OFF"

    dsow_current_token=""
    [ -f "$STATE_DIR/screen.token" ] && read -r dsow_current_token < "$STATE_DIR/screen.token" 2>/dev/null || dsow_current_token=""

    if [ "$dsow_current_state" = "ON" ] || [ "$dsow_token" != "$dsow_current_token" ]; then
        log D "🔒 [锁屏] 跳过 | state=$dsow_current_state"
        return
    fi

    log I "🔒 [锁屏] 复核后台应用..."

    AUDIO_MEDIASESSION_READY="false"
    AUDIO_MEDIASESSION_STRICT="false"
    AUDIO_MEDIASESSION_PKGS=""
    AUDIO_MEDIA_PLAYING="false"

    if [ "$ENABLE_AUDIO_PROTECT" = "true" ]; then
        sys_now_uptime_s_update
        _ms_tmp="$STATE_DIR/.media_session.$$.$SYS_NOW_UPTIME_S"
        sys_dumpsys_safe 2 media_session > "$_ms_tmp" 2>/dev/null
        if [ -s "$_ms_tmp" ]; then
            AUDIO_MEDIASESSION_STRICT="true"
            while IFS= read -r line; do
                case "$line" in
                    *"STATE_PLAYING"*|*"state=PLAYING"*)
                        AUDIO_MEDIA_PLAYING="true"
                        ;;
                    *"state=3"*)
                        case "$line" in
                            *"state=3"[0-9]*|*"state=3="[0-9]*) ;;
                            *) AUDIO_MEDIA_PLAYING="true" ;;
                        esac
                        ;;
                esac
                case "$line" in
                    *"package="*)
                        temp="${line#*package=}"
                        [ "$temp" = "$line" ] && continue
                        mpkg="${temp%% *}"
                        mpkg="${mpkg%%,*}"
                        mpkg="${mpkg%%\}*}"
                        mpkg="${mpkg%%]*}"
                        mpkg="${mpkg%%)*}"
                        case "$mpkg" in
                            *.*)
                                case " $AUDIO_MEDIASESSION_PKGS " in
                                    *" $mpkg "*) ;;
                                    # P1-8: 使用条件空格避免前导空格
                                    *) AUDIO_MEDIASESSION_PKGS="${AUDIO_MEDIASESSION_PKGS}${AUDIO_MEDIASESSION_PKGS:+ }$mpkg" ;;
                                esac
                                ;;
                        esac
                        ;;
                esac
            done < "$_ms_tmp"
            AUDIO_MEDIASESSION_READY="true"
        fi
        rm -f "$_ms_tmp" 2>/dev/null
    fi

    if [ "$ENABLE_FREEZER" = "true" ]; then
        for file in "$CACHE_DIR"/*; do
            [ ! -f "$file" ] && continue
            dsow_pkg="${file##*/}"
            case "$dsow_pkg" in
                *.method|*.protect|*.appops) continue ;;
            esac
            validate_pkg_name "$dsow_pkg" || { rm -f "$file" 2>/dev/null; continue; }
            # 检查缓存中的 PID 是否仍存活，若全部存活且处于冻结态则跳过重复冻结
            # 注意: 不可使用 cgroup.procs 判断，冻结进程在某些内核(4.19)上不出现在 cgroup.procs
            if sys_check_cached_pids_alive "$file"; then
                continue
            fi

            mod_freezer_freeze "$dsow_pkg" "RECHECK"
        done

        for file in "$DEFER_DIR"/*; do
            [ ! -f "$file" ] && continue
            dsow_pkg="${file##*/}"
            validate_pkg_name "$dsow_pkg" || { rm -f "$file" 2>/dev/null; continue; }

            mod_freezer_freeze "$dsow_pkg" "RECHECK"
        done
    fi

    [ "$ENABLE_DOZE" = "true" ] && mod_doze_enter
}
do_heartbeat_daemon() {
    [ "$ENABLE_HEARTBEAT" != "true" ] && return
    HEARTBEAT_LOCK_DIR="$LOCK_BASE_DIR/heartbeat.lock"
    if ! lock_acquire_dir "$HEARTBEAT_LOCK_DIR" 0 "heartbeat"; then
        log W "⚠️ [心跳] 已存在实例，跳过"
        return
    fi
    trap 'lock_release_dir "$HEARTBEAT_LOCK_DIR" 2>/dev/null' EXIT INT TERM HUP QUIT ABRT
    log I "💓 [心跳] 守护启动"

    dhd_interval="${HEARTBEAT_INTERVAL:-1800}"
    is_uint "$dhd_interval" || dhd_interval=1800
    [ "$dhd_interval" -lt 30 ] && dhd_interval=30

    dhd_duration="${HEARTBEAT_DURATION:-0}"
    is_uint "$dhd_duration" || dhd_duration=0

    sys_now_uptime_s_update
    dhd_next_uptime="$SYS_NOW_UPTIME_S"
    is_uint "$dhd_next_uptime" || dhd_next_uptime=0
    dhd_next_uptime=$((dhd_next_uptime + dhd_interval))
    log I "💓 [心跳] 已进入守护 | interval=${dhd_interval}s | duration=${dhd_duration}s | 下次触发: ${dhd_interval}s 后(U${dhd_next_uptime})"

    dhd_monitor_lock="$LOCK_BASE_DIR/monitor.lock"

    while true; do
        dhd_interval="${HEARTBEAT_INTERVAL:-1800}"
        is_uint "$dhd_interval" || dhd_interval=1800
        [ "$dhd_interval" -lt 30 ] && dhd_interval=30
        sleep "$dhd_interval"

        # monitor 存活检测：锁目录不存在或 PID 已死则自行退出
        if [ ! -d "$dhd_monitor_lock" ]; then
            log I "💓 [心跳] Monitor 锁不存在，自行退出"
            break
        fi
        if [ -f "$dhd_monitor_lock/pid" ]; then
            dhd_mon_pid=""
            read -r dhd_mon_pid < "$dhd_monitor_lock/pid" 2>/dev/null
            if [ -n "$dhd_mon_pid" ] && ! kill -0 "$dhd_mon_pid" 2>/dev/null; then
                log I "💓 [心跳] Monitor(pid=$dhd_mon_pid) 已退出，自行退出"
                break
            fi
        fi

        sys_now_uptime_s_update
        dhd_uptime="$SYS_NOW_UPTIME_S"
        is_uint "$dhd_uptime" || dhd_uptime=0

        dhd_pkg=""
        if [ -f "$FG_CACHE_FILE" ]; then
            read -r dhd_pkg < "$FG_CACHE_FILE" 2>/dev/null
        fi
        dhd_source="fg_cache"
        if [ -z "$dhd_pkg" ]; then
            sys_detect_environment "Heartbeat"
            # 注意：PHOTON_ROLE="heartbeat"（非 "monitor"），sys_get_foreground_app 内部
            # 会走 sys_get_foreground_app_cached 路径（读缓存），并非真正查询 dumpsys。
            # 标签修正为 fg_live_or_cache，避免日志误导。
            dhd_pkg="$(sys_get_foreground_app)"
            dhd_source="fg_live_or_cache"
        fi

        validate_pkg_name "$dhd_pkg" || dhd_pkg=""
        dhd_last_file="$STATE_DIR/heartbeat.last"
        dhd_cache_before="0"
        dhd_cache_after="0"
        dhd_action="noop"
        dhd_duration=0
        dhd_reason=""

        if [ -z "$dhd_pkg" ]; then
            dhd_reason="前台未知"
            log I "💓 [心跳] 运行中 | 前台未知 | source=$dhd_source"
        else
            if [ -f "$CACHE_DIR/$dhd_pkg" ]; then
                dhd_cache_before="1"
                dhd_duration="${HEARTBEAT_DURATION:-0}"
                case "$dhd_duration" in
                    ''|*[!0-9]*) dhd_duration=0 ;;
                esac
                dhd_action="unfreeze"
                mod_freezer_unfreeze "$dhd_pkg" "$dhd_duration"
                [ -f "$CACHE_DIR/$dhd_pkg" ] && dhd_cache_after="1"
                [ "$dhd_cache_after" = "0" ] && dhd_reason="缓存已清理" || dhd_reason="缓存仍存在"
                log I "💓 [心跳] 兜底解冻 | pkg=$dhd_pkg | duration=${dhd_duration}s | cache=${dhd_cache_before}->${dhd_cache_after} | source=$dhd_source"
            else
                dhd_reason="前台未被冻结"
                log I "💓 [心跳] 运行中 | pkg=$dhd_pkg | 前台未被冻结 | source=$dhd_source"
            fi
        fi

        io_atomic_write_str "$dhd_last_file" "uptime=$dhd_uptime pkg=${dhd_pkg:-} source=$dhd_source action=$dhd_action duration=$dhd_duration cache_before=$dhd_cache_before cache_after=$dhd_cache_after reason=$dhd_reason" >/dev/null 2>&1 || :

        sys_cleanup_workers "$MAX_WORKER_PROCESSES"
    done
}
do_boot_scan() {
    dbs_init_lock="$LOCK_BASE_DIR/init.lock"
    if ! lock_acquire_dir "$dbs_init_lock" 0 "boot_scan"; then
        return
    fi
    trap 'lock_release_dir "$dbs_init_lock" >/dev/null 2>&1' EXIT INT TERM HUP QUIT ABRT
    [ "$ENABLE_FREEZER" != "true" ] && {
        log D "🧹 [启动扫描] 已禁用，跳过"
        return
    }

    sleep "$BOOT_SCAN_DELAY"
    sys_detect_environment "启动扫描"

    log I "🧹 [启动扫描] 开始扫描..."

    dbs_raw_output=""
    dbs_source="CMD"
    sys_detect_tools_once

    if [ "${HAS_CMD_BIN:-false}" = "true" ]; then
        dbs_raw_output=$("$CMD_BIN" package list packages -3 -U 2>/dev/null)
        case "$dbs_raw_output" in
            *"package:"*) ;;
            *) dbs_raw_output="" ;;
        esac
    fi

    if [ -z "$dbs_raw_output" ] && [ "${HAS_PM_BIN:-false}" = "true" ]; then
        dbs_source="PM_UID"
        dbs_raw_output=$(pm list packages -3 -U 2>/dev/null)
        case "$dbs_raw_output" in
            *"package:"*) ;;
            *) dbs_raw_output="" ;;
        esac
    fi

    if [ -z "$dbs_raw_output" ] && [ "${HAS_PM_BIN:-false}" = "true" ]; then
        dbs_source="PM_BARE"
        dbs_raw_output=$(pm list packages -3 2>/dev/null)
        case "$dbs_raw_output" in
            *"package:"*) ;;
            *) dbs_raw_output="" ;;
        esac
    fi

    if [ -z "$dbs_raw_output" ]; then
        log W "⚠️ [启动扫描] 扫描失败: 无法获取应用列表"
        return
    fi

    sys_now_uptime_s_update
    dbs_tmp="$STATE_DIR/.boot_scan.$$.$SYS_NOW_UPTIME_S"
    if ! printf '%s\n' "$dbs_raw_output" > "$dbs_tmp" 2>/dev/null; then
        rm -f "$dbs_tmp" 2>/dev/null
        log W "⚠️ [启动扫描] 扫描失败: 无法写入临时文件"
        return
    fi

    dbs_current_fg=""
    if [ -f "$STATE_DIR/monitor.fg" ]; then
        read -r dbs_current_fg < "$STATE_DIR/monitor.fg" 2>/dev/null || dbs_current_fg=""
    fi
    if ! validate_pkg_name "$dbs_current_fg"; then
        dbs_current_fg=""
    fi
    if [ -z "$dbs_current_fg" ] && [ -f "$FG_CACHE_FILE" ]; then
        read -r dbs_current_fg < "$FG_CACHE_FILE" 2>/dev/null || dbs_current_fg=""
        if ! validate_pkg_name "$dbs_current_fg"; then
            dbs_current_fg=""
        fi
    fi
    if [ -z "$dbs_current_fg" ]; then
        dbs_current_fg="$(sys_get_foreground_app)"
        validate_pkg_name "$dbs_current_fg" || dbs_current_fg=""
    fi
    dbs_count_total=0
    dbs_count_skip_fg=0
    dbs_count_valid=0
    dbs_count_uid_pre=0
    dbs_count_uid_fallback=0
    dbs_count_junk=0
    dbs_count_skip_cached=0
    dbs_debug_t0=""

    sys_now_uptime_s_update
    dbs_start_uptime="$SYS_NOW_UPTIME_S"
    dbs_debug_t0="$dbs_start_uptime"

    # P1-FIX: 预先检测冻结方法和 Cgroup 路径（循环外）
    sys_env_detect_freeze_method
    _dbs_method="$DETECTED_FREEZE_METHOD"
    _dbs_template="$CG_TEMPLATE"

    # P1-FIX: 批量收集有效目标（使用 | 分隔符，POSIX 兼容）
    _dbs_targets=""
    _dbs_targets_uids=""
    _dbs_batch_count=0

    while IFS= read -r dbs_line; do
        [ -z "$dbs_line" ] && continue

        case "$dbs_line" in
            package:*) ;;
            *)
                dbs_count_junk=$((dbs_count_junk + 1))
                continue
                ;;
        esac
        dbs_count_total=$((dbs_count_total + 1))

        dbs_temp="${dbs_line#package:}"
        dbs_pkg=""
        dbs_uid_str=""
        dbs_uids=""

        case "$dbs_temp" in
            *" uid:"*)
                dbs_pkg="${dbs_temp% uid:*}"
                dbs_uid_str="${dbs_temp##*uid:}"
                ;;
            *)
                dbs_pkg="${dbs_temp%% *}"
                sys_get_all_uids "$dbs_pkg"
                dbs_uid_str="$SYS_GET_ALL_UIDS_OUT"
                ;;
        esac

        [ -z "$dbs_pkg" ] && continue
        validate_pkg_name "$dbs_pkg" || { dbs_count_junk=$((dbs_count_junk + 1)); continue; }
        [ "${#dbs_pkg}" -gt 128 ] && { dbs_count_junk=$((dbs_count_junk + 1)); continue; }

        if [ "$dbs_pkg" = "$dbs_current_fg" ]; then
            dbs_count_skip_fg=$((dbs_count_skip_fg + 1))
            continue
        fi

        if [ -n "$dbs_uid_str" ]; then
            dbs_base_uid="${dbs_uid_str%% *}"
            is_uint "$dbs_base_uid" || dbs_base_uid=""
            if [ -n "$dbs_base_uid" ]; then
                dbs_uids=""
                for dbs_user in $DETECTED_USERS; do
                    is_uint "$dbs_user" || continue
                    if [ "$dbs_user" = "0" ]; then
                        dbs_uids="${dbs_uids}${dbs_uids:+ }$dbs_base_uid"
                    else
                        dbs_uids="${dbs_uids}${dbs_uids:+ }$((dbs_user * 100000 + dbs_base_uid))"
                    fi
                done
            fi
        fi

        if [ -z "$dbs_uids" ]; then
            dbs_uids="$dbs_uid_str"
            dbs_count_uid_fallback=$((dbs_count_uid_fallback + 1))
        else
            io_atomic_write_str "$UID_CACHE_DIR/$dbs_pkg" "$dbs_uids" 2>/dev/null || :
            dbs_count_uid_pre=$((dbs_count_uid_pre + 1))
        fi

        if sys_is_valid_target "$dbs_pkg" "$dbs_uids"; then
            dbs_count_valid=$((dbs_count_valid + 1))
            # 跳过已存在冻结缓存的应用
            if [ -f "$CACHE_DIR/$dbs_pkg" ]; then
                dbs_count_skip_cached=$((dbs_count_skip_cached + 1))
                continue
            fi
            # P1-FIX: 收集到批量列表而非立即处理
            _dbs_targets="${_dbs_targets}${_dbs_targets:+|}$dbs_pkg"
            _dbs_targets_uids="${_dbs_targets_uids}${_dbs_targets_uids:+|}$dbs_uids"
            _dbs_batch_count=$((_dbs_batch_count + 1))
        fi
    done < "$dbs_tmp"
    rm -f "$dbs_tmp" 2>/dev/null

    # Phase 2: 对有运行进程的后台应用分发 Worker（安全冻结）
    if [ -n "$_dbs_targets" ] && [ "$ENABLE_BOOT_SCAN" = "true" ]; then
        _dbs_dispatched=0
        _dbs_skipped_dead=0
        _dbs_old_ifs="$IFS"
        IFS='|'
        for _dbs_dispatch_pkg in $_dbs_targets; do
            [ -z "$_dbs_dispatch_pkg" ] && continue
            # 检查 cgroup.procs 是否有实际运行进程
            _dbs_has_live="false"
            if [ -n "$_dbs_template" ]; then
                _dbs_d_uids=""
                [ -f "$UID_CACHE_DIR/$_dbs_dispatch_pkg" ] && \
                    read -r _dbs_d_uids < "$UID_CACHE_DIR/$_dbs_dispatch_pkg" 2>/dev/null
                for _dbs_d_uid in $_dbs_d_uids; do
                    is_uint "$_dbs_d_uid" || continue
                    _dbs_procs="${_dbs_template}${_dbs_d_uid}/cgroup.procs"
                    if [ -r "$_dbs_procs" ]; then
                        read -r _dbs_first_pid < "$_dbs_procs" 2>/dev/null
                        [ -n "$_dbs_first_pid" ] && { _dbs_has_live="true"; break; }
                    fi
                done
            fi
            if [ "$_dbs_has_live" = "true" ]; then
                sys_monitor_spawn_worker_if_needed "$_dbs_dispatch_pkg" || :
                _dbs_dispatched=$((_dbs_dispatched + 1))
            else
                _dbs_skipped_dead=$((_dbs_skipped_dead + 1))
            fi
        done
        IFS="$_dbs_old_ifs"
        log I "🧹 [启动扫描] Worker 分发 | 有进程:$_dbs_dispatched | 无进程:$_dbs_skipped_dead"
    fi

    if [ "${LOG_MODE:-NONE}" = "DEBUG" ] && [ -n "$dbs_debug_t0" ]; then
        sys_now_uptime_s_update
        dbs_debug_dt=$((SYS_NOW_UPTIME_S - dbs_debug_t0))
        log D "🧹 [启动扫描] 统计 | cost=${dbs_debug_dt}s | total=$dbs_count_total | valid=$dbs_count_valid | dispatched=${_dbs_dispatched:-0} | skipped_dead=${_dbs_skipped_dead:-0} | skip_fg=$dbs_count_skip_fg | skip_cached=$dbs_count_skip_cached | uid_pre=$dbs_count_uid_pre | uid_fallback=$dbs_count_uid_fallback | junk=$dbs_count_junk | source=$dbs_source"
    fi

    log I "🧹 [启动扫描] 完成: 扫描结束 (源:$dbs_source)"
    if [ -n "${STATE_DIR:-}" ]; then
        sys_now_uptime_s_update
        dbs_stats_uptime="${SYS_NOW_UPTIME_S:-0}"
        is_uint "$dbs_stats_uptime" || dbs_stats_uptime=0
        dbs_stats_cost="${dbs_debug_dt:-0}"
        is_uint "$dbs_stats_cost" || dbs_stats_cost=0
        io_atomic_write_quiet "$STATE_DIR/boot_scan.last" "uptime=$dbs_stats_uptime source=$dbs_source cost=${dbs_stats_cost}s total_pkg_lines=$dbs_count_total valid=$dbs_count_valid skip_fg=$dbs_count_skip_fg skip_cached=$dbs_count_skip_cached uid_pre=$dbs_count_uid_pre uid_fallback=$dbs_count_uid_fallback junk=$dbs_count_junk"
    fi
    lock_release_dir "$dbs_init_lock"
}


# ============================================================================
# PART 6: Monitor 主循环
# ============================================================================
sys_monitor_cleanup() {
    [ "$_MONITOR_CLEANUP_DONE" = "1" ] && return 0
    _MONITOR_CLEANUP_DONE=1
    if [ -n "$MONITOR_LOCK_DIR" ]; then
        lock_release_dir "$MONITOR_LOCK_DIR"
        MONITOR_LOCK_DIR=""
    fi
    if [ -n "$MONITOR_LOGCAT_PID" ]; then
        _smc_old_pid="$MONITOR_LOGCAT_PID"
        MONITOR_LOGCAT_PID=""
        kill "$_smc_old_pid" 2>/dev/null
        wait "$_smc_old_pid" 2>/dev/null
    fi
    if [ -n "$MONITOR_FIFO_PATH" ]; then
        rm -f "$MONITOR_FIFO_PATH" 2>/dev/null
        MONITOR_FIFO_PATH=""
    fi
    # OPT-M02: 清理遗留的临时文件
    sys_cleanup_tmp_files
}
sys_monitor_exit_record() {
    _smer_sig="${1:-?}"
    sys_now_uptime_s_update
    _smer_uptime="${SYS_NOW_UPTIME_S:-0}"
    is_uint "$_smer_uptime" || _smer_uptime=0
    io_atomic_write_quiet "$STATE_DIR/monitor.exit.last" "sig=${_smer_sig} pid=$$ uptime=${_smer_uptime}"
    log W "⚠️ [监控] 收到信号退出: ${_smer_sig}"
}
sys_monitor_update_fg_state() {
    smufs_pkg="$1"
    smufs_is_system="${2:-false}"

    validate_pkg_name "$smufs_pkg" || return 1
    util_bool_sanitize smufs_is_system "false"

    sm_current_fg_app="$smufs_pkg"
    sm_current_is_system="$smufs_is_system"
    io_atomic_write_quiet "$sm_state_fg_file" "$sm_current_fg_app"
    io_atomic_write_quiet "$sm_state_sys_file" "$sm_current_is_system"
    sys_fg_cache_write "$sm_current_fg_app" >/dev/null 2>&1 || :
    return 0
}
sys_monitor_maybe_unfreeze_fg() {
    _mmu_reason="$1" # reconnect/selfheal
    _mmu_pkg="$2"
    _mmu_bypass_next="${3:-false}" # true/false
    _mmu_now="${4:-0}"
    _mmu_next="${5:-0}"
    _mmu_marker="${6:-false}" # true/false

    validate_pkg_name "$_mmu_pkg" || return 1
    is_uint "$_mmu_now" || _mmu_now=0
    is_uint "$_mmu_next" || _mmu_next=0
    util_bool_sanitize _mmu_bypass_next "false"
    util_bool_sanitize _mmu_marker "false"

    _mmu_min="${UNFREEZE_FORCE_MIN_INTERVAL_S:-5}"
    is_uint "$_mmu_min" || _mmu_min=5

    if [ "$_mmu_marker" != "true" ]; then
        return 1
    fi

    if [ "$_mmu_reason" = "selfheal" ] && [ "$_mmu_bypass_next" != "true" ]; then
        if [ "$_mmu_now" -gt 0 ] && [ "$_mmu_next" -gt 0 ] && [ "$_mmu_now" -lt "$_mmu_next" ]; then
            return 1
        fi
    fi

    if ! sys_pkg_unfreeze_force_throttle_ok "$_mmu_pkg" "$_mmu_now" "$_mmu_min"; then
        if [ "${LOG_MODE:-NONE}" = "DEBUG" ]; then
            if sys_should_log_unfreeze_obs "$_mmu_reason" "$_mmu_pkg" 10 2; then
                log D "🩹 [自愈] 跳过(限频) | reason=$_mmu_reason | fg_pkg=$_mmu_pkg | marker=$_mmu_marker | bypass_next=$_mmu_bypass_next | now=$_mmu_now | next=$_mmu_next | min=${_mmu_min}s"
            fi
        fi
        return 1
    fi
    sys_pkg_unfreeze_force_throttle_mark "$_mmu_pkg" "$_mmu_now" >/dev/null 2>&1 || :

    if [ "${LOG_MODE:-NONE}" != "NONE" ]; then
        log I "🩹 [自愈] 触发解冻 | reason=$_mmu_reason | fg_pkg=$_mmu_pkg | marker=$_mmu_marker | bypass_next=$_mmu_bypass_next | now=$_mmu_now | next=$_mmu_next"
    fi
    mod_freezer_unfreeze "$_mmu_pkg"
    return 0
}
sys_monitor_selfheal_tick() {
    _mst_interval="${UNFREEZE_SELFHEAL_CHECK_INTERVAL_S:-2}"
    is_uint "$_mst_interval" || _mst_interval=2
    [ "$_mst_interval" -gt 0 ] || _mst_interval=2

    sys_now_uptime_s_update
    _mst_now="${SYS_NOW_UPTIME_S:-0}"
    is_uint "$_mst_now" || _mst_now=0
    [ "$_mst_now" -gt 0 ] || return 0

    is_uint "$sm_selfheal_next_check_uptime" || sm_selfheal_next_check_uptime=0
    if [ "$sm_selfheal_next_check_uptime" -gt 0 ] && [ "$_mst_now" -lt "$sm_selfheal_next_check_uptime" ]; then
        return 0
    fi
    sm_selfheal_next_check_uptime=$(( _mst_now + _mst_interval ))

    _mst_pkg="${sm_current_fg_app:-}"
    validate_pkg_name "$_mst_pkg" || return 0

    if ! sys_pkg_has_freeze_marker "$_mst_pkg"; then
        # SH-GF: 无标记时额外检查 cgroup.freeze（幽灵冻结检测）
        # 场景：标记被误删但 cgroup.freeze=1 仍残留 → 前台应用无响应
        _mst_ghost_frozen="false"
        if [ -n "$CG_TEMPLATE" ]; then
            _mst_sh_uids=""
            [ -f "$UID_CACHE_DIR/$_mst_pkg" ] && \
                read -r _mst_sh_uids < "$UID_CACHE_DIR/$_mst_pkg" 2>/dev/null
            if [ -n "$_mst_sh_uids" ]; then
                for _mst_sh_uid in $_mst_sh_uids; do
                    is_uint "$_mst_sh_uid" || continue
                    _mst_cg_node="${CG_TEMPLATE}${_mst_sh_uid}/cgroup.freeze"
                    [ -r "$_mst_cg_node" ] || continue
                    _mst_cg_val=""
                    read -r _mst_cg_val < "$_mst_cg_node" 2>/dev/null
                    if [ "$_mst_cg_val" = "1" ]; then
                        _mst_ghost_frozen="true"
                        break
                    fi
                done
            fi
        fi
        if [ "$_mst_ghost_frozen" = "true" ]; then
            # 幽灵冻结：cgroup.freeze=1 但无标记
            # 使用 mod_freezer_unfreeze 原子解冻（处理多UID/多节点/oom_score_adj/SIGCONT）
            # 而非直接写 cgroup.freeze=0（不完整，不处理 SIGSTOP/oom_adj）
            log W "⚠️ [自愈] 幽灵冻结修复 | pkg=$_mst_pkg | 调用 mod_freezer_unfreeze"
            mod_freezer_unfreeze "$_mst_pkg"
        else
            if [ "${LOG_MODE:-NONE}" = "DEBUG" ]; then
                if [ "$_mst_pkg" != "${sm_selfheal_no_marker_last_pkg:-}" ]; then
                    log D "🩹 [自愈] 跳过(无冻结标记) | pkg=$_mst_pkg"
                    sm_selfheal_no_marker_last_pkg="$_mst_pkg"
                fi
            fi
        fi
        return 0
    fi

    sys_pkg_unfreeze_next_uptime_read "$_mst_pkg" || return 0
    _mst_next="$SYS_PKG_UNFREEZE_NEXT_UPTIME_OUT"
    is_uint "$_mst_next" || _mst_next=0

    if [ "$_mst_now" -lt "$_mst_next" ]; then
        if [ "${LOG_MODE:-NONE}" = "DEBUG" ]; then
            log D "🩹 [自愈] 跳过(防抖时间未到) | pkg=$_mst_pkg | now=$_mst_now | next=$_mst_next"
        fi
        return 0
    fi

    if sys_monitor_maybe_unfreeze_fg "selfheal" "$_mst_pkg" "false" "$_mst_now" "$_mst_next" "true"; then
        _mst_debounce_s="${UNFREEZE_DEBOUNCE_S:-3}"
        is_uint "$_mst_debounce_s" || _mst_debounce_s=3
        io_atomic_write_quiet "$STATE_DIR/$_mst_pkg.unfreeze.next_uptime" $(( _mst_now + _mst_debounce_s ))
    fi
    return 0
}
sys_monitor_reconcile_after_stream() {
    # 回收已退出的子进程，防止 zombie 累积；同时清理死亡 PID，防止列表无限膨胀
    _smras_live_pids=""
    for _pid in $sm_child_pids; do
        if kill -0 "$_pid" 2>/dev/null; then
            # 进程仍存活，保留在列表中
            _smras_live_pids="${_smras_live_pids}${_smras_live_pids:+ }$_pid"
        else
            # 进程已退出，回收 zombie
            wait "$_pid" 2>/dev/null
        fi
    done
    # 用过滤后的存活列表替换原列表，避免无限累积
    sm_child_pids="$_smras_live_pids"

    sys_now_uptime_s_update
    _mras_now="${SYS_NOW_UPTIME_S:-0}"
    is_uint "$_mras_now" || _mras_now=0

    _mras_fg="$(sys_get_foreground_app)"
    validate_pkg_name "$_mras_fg" || return 0

    if [ -z "${sm_current_fg_app:-}" ] || [ "$_mras_fg" != "$sm_current_fg_app" ]; then
        _mras_is_system="false"
        if sys_is_system_app_rc "$_mras_fg"; then
            _mras_is_system="true"
        fi
        sys_monitor_update_fg_state "$_mras_fg" "$_mras_is_system" || :
    fi

    if ! sys_pkg_has_freeze_marker "$_mras_fg"; then
        if [ "${LOG_MODE:-NONE}" = "DEBUG" ]; then
            if sys_should_log_unfreeze_obs "reconnect" "$_mras_fg" 10 2; then
                log D "🩹 [自愈] reconcile | reason=reconnect | fg_pkg=$_mras_fg | marker=false | bypass_next=false | now=$_mras_now"
            fi
        fi
        return 0
    fi

    sys_pkg_unfreeze_next_uptime_read "$_mras_fg" || return 0
    _mras_next="$SYS_PKG_UNFREEZE_NEXT_UPTIME_OUT"
    is_uint "$_mras_next" || _mras_next=0

    _mras_bypass_next="false"
    if [ "$_mras_now" -gt 0 ] && [ "$_mras_next" -gt 0 ] && [ "$_mras_now" -lt "$_mras_next" ]; then
        _mras_bypass_next="true"
    fi

    sys_monitor_maybe_unfreeze_fg "reconnect" "$_mras_fg" "$_mras_bypass_next" "$_mras_now" "$_mras_next" "true" || :
    return 0
}
sys_monitor_token_write_or_warn() {
    _mtw_pkg="$1"
    validate_pkg_name "$_mtw_pkg" || return 1
    if sys_pkg_token_write "$_mtw_pkg"; then
        return 0
    fi
    if [ "${LOG_MODE:-NONE}" != "NONE" ] && sys_should_log_token_write_fail "$_mtw_pkg"; then
        log W "⚠️ [Token] 写入失败 | pkg=$_mtw_pkg"
    fi
    return 1
}
sys_monitor_write_unfreeze_next_uptime() {
    _wun_file="$1"
    _wun_now="$2"
    _wun_debounce="$3"
    [ -n "$_wun_file" ] || return 1
    is_uint "$_wun_now" || return 1
    is_uint "$_wun_debounce" || return 1
    [ "$_wun_now" -gt 0 ] || return 1
    io_atomic_write_quiet "$_wun_file" $(( _wun_now + _wun_debounce ))
    return 0
}
sys_monitor_unfreeze_pkg_with_debounce() {
    _mup_pkg="$1"
    _mup_now="$2"
    _mup_next_file="$3"
    _mup_debounce="$4"
    validate_pkg_name "$_mup_pkg" || return 1
    is_uint "$_mup_now" || _mup_now=0
    is_uint "$_mup_debounce" || _mup_debounce=3
    sys_monitor_token_write_or_warn "$_mup_pkg" || :
    mod_freezer_unfreeze "$_mup_pkg"
    sys_monitor_write_unfreeze_next_uptime "$_mup_next_file" "$_mup_now" "$_mup_debounce" || :
    return 0
}
sys_monitor_boost_pkg() {
    _mbp_pkg="$1"
    validate_pkg_name "$_mbp_pkg" || return 1
    if [ "$ENABLE_GAME_MODE" = "true" ] && sys_is_game_app_rc "$_mbp_pkg"; then
        mod_game_enter "$_mbp_pkg"
        [ "$GAME_THREAD_OPT" != "true" ] && mod_performance_boost "$_mbp_pkg" "${MOD_FREEZER_UNFREEZE_PIDS_OUT:-}"
    else
        mod_performance_boost "$_mbp_pkg" "${MOD_FREEZER_UNFREEZE_PIDS_OUT:-}"
    fi
    return 0
}
sys_worker_spawn_last_read() {
    _swlr_pkg="$1"
    SYS_WORKER_SPAWN_LAST_OUT=0
    validate_pkg_name "$_swlr_pkg" || return 1
    _swlr_file="$WORKER_SPAWN_LAST_DIR/$_swlr_pkg.uptime"
    if [ -f "$_swlr_file" ]; then
        sys_read_uint_file "$_swlr_file" "0"
        SYS_WORKER_SPAWN_LAST_OUT="${SYS_READ_UINT_FILE_OUT:-0}"
    fi
    is_uint "$SYS_WORKER_SPAWN_LAST_OUT" || SYS_WORKER_SPAWN_LAST_OUT=0
    return 0
}
sys_worker_spawn_last_write() {
    _swlw_pkg="$1"
    _swlw_uptime="$2"
    validate_pkg_name "$_swlw_pkg" || return 1
    is_uint "$_swlw_uptime" || return 1
    [ "$_swlw_uptime" -gt 0 ] || return 1
    io_atomic_write_str "$WORKER_SPAWN_LAST_DIR/$_swlw_pkg.uptime" "$_swlw_uptime" >/dev/null 2>&1 || return 1
    return 0
}
sys_monitor_spawn_worker_if_needed() {
    _msw_pkg="$1"
    validate_pkg_name "$_msw_pkg" || return 1
    [ "$ENABLE_FREEZER" = "true" ] || return 1

    # 包级别防抖检查：使用包名文件键，避免动态变量/哈希碰撞
    sys_now_uptime_s_update
    _msw_now="${SYS_NOW_UPTIME_S:-0}"
    _msw_debounce_s="${WORKER_SPAWN_DEBOUNCE_S:-1}"
    is_uint "$_msw_debounce_s" || _msw_debounce_s=1

    sys_worker_spawn_last_read "$_msw_pkg"
    _msw_last="${SYS_WORKER_SPAWN_LAST_OUT:-0}"
    is_uint "$_msw_last" || _msw_last=0

    if [ "$_msw_now" -gt 0 ] && [ "$_msw_last" -gt 0 ]; then
        if [ $((_msw_now - _msw_last)) -lt "$_msw_debounce_s" ]; then
            [ "${LOG_MODE:-NONE}" = "DEBUG" ] && \
                log D "⏳ [Worker] 防抖跳过 | pkg=$_msw_pkg | elapsed=$((_msw_now - _msw_last))s"
            return 1
        fi
    fi

    sys_has_active_worker "$_msw_pkg" && return 1

    if sys_monitor_token_write_or_warn "$_msw_pkg"; then
        _msw_token="$SYS_PKG_TOKEN_WRITE_OUT"
        sys_bg_spawn sh "$SCRIPT_PATH" --worker "$_msw_pkg" "$_msw_token"
        sys_worker_spawn_last_write "$_msw_pkg" "$_msw_now" || :
        return 0
    fi
    return 1
}
sys_monitor_consume_stream() {
    sm_selfheal_next_check_uptime=0
    sm_line_count=0
    while IFS= read -r sm_line; do
        sm_line_count=$((sm_line_count + 1))
        if [ "$sm_line_count" -gt 10000 ]; then
            sm_line_count=0
        fi
        if [ $((sm_line_count % 20)) -eq 0 ]; then
            sys_monitor_selfheal_tick
        fi
        case "$sm_line" in
            *"InputMethod"*|*"drawing"*|*"animat"*|*"orientation"*|*"config"*|\
            *"SnapshotStartingWindow"*|*"token"*|*"laying"*|*"type=1400"*|\
            *"Update InputWindowHandle"*|*"finishDrawingLocked"*|*"showSurfaceRobustly"*|*"interceptKey"*|\
            *"NOT_VISIBLE"*|*"NO_WINDOW"*|*"leaving"*|*"Ignore"*|*"START_CLASS_NOT_FOUND"*|*"result:START"*)
                continue
                ;;
        esac

        sm_event_type="UNKNOWN"
        sm_pkg=""
        sm_is_switch="false"

        case "$sm_line" in
            *"Going"*"sleep"*)
                sm_event_type="SCREEN_OFF"
                ;;
            *"Waking"*"up"*)
                sm_event_type="SCREEN_ON"
                ;;
            *"Power"*"disconnected"*)
                sm_event_type="POWER_DISCONNECTED"
                ;;
            *"Power"*"connected"*)
                sm_event_type="POWER_CONNECTED"
                ;;
            *)
                if sys_logcat_parse_extract_pkg "$sm_line"; then
                    sm_pkg="$LOGCAT_PARSE_PKG_OUT"
                    sm_is_switch="true"
                fi
                ;;
        esac

        if [ "$sm_event_type" = "SCREEN_OFF" ]; then
            mod_monitor_handle_screen_event "SCREEN_OFF"
            continue
        elif [ "$sm_event_type" = "SCREEN_ON" ]; then
            mod_monitor_handle_screen_event "SCREEN_ON"
            continue
        elif [ "$sm_event_type" = "POWER_CONNECTED" ]; then
            mod_power_event "connected"
            continue
        elif [ "$sm_event_type" = "POWER_DISCONNECTED" ]; then
            mod_power_event "disconnected"
            continue
        fi

        if [ "$sm_is_switch" = "true" ] && [ -n "$sm_pkg" ]; then
            sys_now_uptime_s_update
            sm_sw_now="${SYS_NOW_UPTIME_S:-0}"
            is_uint "$sm_sw_now" || sm_sw_now=0
            is_uint "$sm_last_switch_uptime" || sm_last_switch_uptime=0
            if [ -n "$sm_last_switch_pkg" ] && [ "$sm_pkg" = "$sm_last_switch_pkg" ] && [ "$sm_sw_now" -gt 0 ] && [ "$sm_last_switch_uptime" -gt 0 ] && [ $((sm_sw_now - sm_last_switch_uptime)) -lt 2 ]; then
                continue
            fi
            sm_last_switch_pkg="$sm_pkg"
            sm_last_switch_uptime="$sm_sw_now"
            io_atomic_write_quiet "$sm_state_lsp_file" "$sm_last_switch_pkg"
            io_atomic_write_quiet "$sm_state_lsu_file" "$sm_last_switch_uptime"

            validate_pkg_name "$sm_pkg" || continue
            sm_debounce_s="${UNFREEZE_DEBOUNCE_S:-3}"
            is_uint "$sm_debounce_s" || sm_debounce_s=3

            sm_is_new_system="false"
            if sys_is_system_app_rc "$sm_pkg"; then
                sm_is_new_system="true"
            fi

            if [ "$sm_is_new_system" = "true" ] && [ "$sm_current_is_system" = "true" ]; then
                sys_monitor_update_fg_state "$sm_pkg" "$sm_is_new_system" || :
                continue
            fi

            if [ -f "$CACHE_DIR/$sm_pkg" ]; then
                sm_next_uptime=0
                sm_next_file="$STATE_DIR/$sm_pkg.unfreeze.next_uptime"
                if [ -f "$sm_next_file" ]; then
                    sys_read_uint_file "$sm_next_file" "0"
                    sm_next_uptime="$SYS_READ_UINT_FILE_OUT"
                fi
                sm_now_uptime="${sm_sw_now:-0}"

                sm_should_skip_unfreeze="false"
                if [ "$sm_next_uptime" -gt 0 ] && [ "$sm_now_uptime" -gt 0 ] && [ "$sm_now_uptime" -lt "$sm_next_uptime" ]; then
                    sm_should_skip_unfreeze="true"
                fi

                if [ "$sm_should_skip_unfreeze" = "true" ]; then
                    # 防抖窗口内仍需检查冻结标记，避免 ghost freeze
                    if sys_pkg_has_freeze_marker "$sm_pkg"; then
                        sys_monitor_maybe_unfreeze_fg "debounce_override" "$sm_pkg" \
                            "true" "$sm_sw_now" "0" "true"
                    fi
                    sys_monitor_update_fg_state "$sm_pkg" "$sm_is_new_system" || :
                    continue
                fi
                sys_monitor_unfreeze_pkg_with_debounce "$sm_pkg" "$sm_now_uptime" "$sm_next_file" "$sm_debounce_s" || :

                sys_monitor_update_fg_state "$sm_pkg" "$sm_is_new_system" || :

                sys_monitor_boost_pkg "$sm_pkg" || :

            elif [ "$sm_pkg" != "$sm_current_fg_app" ]; then
                if [ "$sm_is_new_system" = "true" ]; then
                    if [ -n "$sm_current_fg_app" ] && [ "$sm_current_is_system" = "false" ]; then
                        sys_monitor_spawn_worker_if_needed "$sm_current_fg_app" || :
                    fi
                    sys_monitor_update_fg_state "$sm_pkg" "true" || :
                    continue
                fi

                if sys_pkg_has_freeze_marker "$sm_pkg"; then
                    sys_monitor_unfreeze_pkg_with_debounce "$sm_pkg" "$sm_sw_now" "$STATE_DIR/$sm_pkg.unfreeze.next_uptime" "$sm_debounce_s" || :
                fi

                sys_monitor_boost_pkg "$sm_pkg" || :

                if [ "$ENABLE_FREEZER" = "true" ] && [ -n "$sm_current_fg_app" ] && [ "$sm_current_is_system" = "false" ]; then
                    sys_monitor_spawn_worker_if_needed "$sm_current_fg_app" || :
                fi

                if [ "$ENABLE_GAME_MODE" = "true" ] && [ -f "$STATE_DIR/game.mode" ]; then
                    sys_is_game_app_rc "$sm_pkg" || mod_game_exit
                fi

                sys_monitor_update_fg_state "$sm_pkg" "false" || :
            fi
        fi
    done
}
start_monitor() {
    sys_detect_environment "核心"
    sys_print_dashboard

    case "$MONITOR_LEVEL" in
        1|2|3) sm_validated_level="$MONITOR_LEVEL" ;;
        *)
            log W "⚠️ [配置] 无效的 MONITOR_LEVEL: $MONITOR_LEVEL, 使用默认值: 2"
            sm_validated_level="2"
            ;;
    esac

    case "$sm_validated_level" in
        1) sm_monitor_tags="$MONITOR_LEVEL_1_TAGS" ;;
        2) sm_monitor_tags="$MONITOR_LEVEL_2_TAGS" ;;
        3) sm_monitor_tags="$MONITOR_LEVEL_3_TAGS" ;;
    esac

    sm_child_pids=""

    if [ "$ENABLE_HEARTBEAT" = "true" ]; then
        log D "💓 [心跳] 拉起守护"
        sys_bg_spawn sh "$SCRIPT_PATH" --worker-heartbeat
        sm_child_pids="$sm_child_pids $SYS_BG_SPAWN_LAST_PID"
    fi

    if [ "$ENABLE_BOOT_SCAN" = "true" ] && [ "$ENABLE_FREEZER" = "true" ]; then
        log D "🧹 [启动扫描] 拉起"
        sys_bg_spawn sh "$SCRIPT_PATH" --boot-scan
        sm_child_pids="$sm_child_pids $SYS_BG_SPAWN_LAST_PID"
    fi

    sm_token_gc_lock="$LOCK_BASE_DIR/token.gc.lock"
    if lock_acquire_dir "$sm_token_gc_lock" 5 "token_gc"; then
        if [ -n "${RUNTIME_BASE:-}" ] && [ -n "${STATE_DIR:-}" ] && [ "$STATE_DIR" = "$RUNTIME_BASE/state" ] && [ -d "$STATE_DIR" ]; then
            rm -f "$STATE_DIR/"*.token 2>/dev/null
        fi
        lock_release_dir "$sm_token_gc_lock"
    fi
    io_atomic_write_str "$STATE_DIR/screen.state" "ON"

    sm_current_fg_app=""
    sm_current_is_system="false"
    sm_last_switch_pkg=""
    sm_last_switch_uptime=0
    sm_state_fg_file="$STATE_DIR/monitor.fg"
    sm_state_sys_file="$STATE_DIR/monitor.is_system"
    sm_state_lsp_file="$STATE_DIR/monitor.last_switch_pkg"
    sm_state_lsu_file="$STATE_DIR/monitor.last_switch_uptime"
    io_atomic_write_str "$sm_state_fg_file" "" >/dev/null 2>&1 || :
    io_atomic_write_str "$sm_state_sys_file" "false" >/dev/null 2>&1 || :
    io_atomic_write_str "$sm_state_lsp_file" "" >/dev/null 2>&1 || :
    io_atomic_write_str "$sm_state_lsu_file" "0" >/dev/null 2>&1 || :

    sys_log_rotate_check

    log I "👁️ [监控] 核心监测启动 | Level $sm_validated_level"
    if [ "${LOG_MODE:-NONE}" = "DEBUG" ] && [ "${CLEAR_LOGCAT_ON_DEBUG:-false}" = "true" ]; then
        logcat -c
    fi

    sm_lc_backoff=1
    sm_lc_backoff_max=8
    sm_lc_relog_next_uptime=0

    sm_fifo_support="false"
    sm_fifo_warned="false"
    if command -v mkfifo >/dev/null 2>&1; then
        if [ -d "$STATE_DIR" ] && [ -w "$STATE_DIR" ]; then
            sm_fifo_support="true"
        fi
    fi
    if [ "${LOG_MODE:-NONE}" = "DEBUG" ]; then
        if [ "$sm_fifo_support" = "true" ]; then
            log D "👁️ [监控] 事件源: FIFO"
        else
            log D "👁️ [监控] 事件源: PIPE(回退)"
        fi
    fi
    while :; do
        # 每次重连时检查日志轮转
        sys_log_rotate_check

        if [ -f "$sm_state_fg_file" ]; then
            read -r sm_current_fg_app < "$sm_state_fg_file" 2>/dev/null || sm_current_fg_app=""
        fi
        if [ -f "$sm_state_sys_file" ]; then
            read -r sm_current_is_system < "$sm_state_sys_file" 2>/dev/null || sm_current_is_system="false"
        fi
        if [ -f "$sm_state_lsp_file" ]; then
            read -r sm_last_switch_pkg < "$sm_state_lsp_file" 2>/dev/null || sm_last_switch_pkg=""
        fi
        if [ -f "$sm_state_lsu_file" ]; then
            read -r sm_last_switch_uptime < "$sm_state_lsu_file" 2>/dev/null || sm_last_switch_uptime=0
        fi
        sys_now_uptime_s_update
        sm_lc_start_uptime="$SYS_NOW_UPTIME_S"
        if [ "$sm_fifo_support" = "true" ]; then
            MONITOR_FIFO_PATH="$STATE_DIR/monitor.$$.fifo"
            rm -f "$MONITOR_FIFO_PATH" 2>/dev/null
            if ! mkfifo "$MONITOR_FIFO_PATH" 2>/dev/null; then
                MONITOR_FIFO_PATH=""
                sm_fifo_support="false"
                if [ "$sm_fifo_warned" != "true" ]; then
                    log W "⚠️ [监控] FIFO 创建失败，回退管道模式"
                    sm_fifo_warned="true"
                fi
            fi
        fi

        if [ "$sm_fifo_support" = "true" ] && [ -n "$MONITOR_FIFO_PATH" ]; then
            # shellcheck disable=SC2086 # 有意 word splitting：多标签需拆分为独立参数
            logcat -b events -b system -b main -v tag -s $sm_monitor_tags > "$MONITOR_FIFO_PATH" 2>/dev/null &
            MONITOR_LOGCAT_PID="$!"
            if [ -n "$MONITOR_LOGCAT_PID" ] && kill -0 "$MONITOR_LOGCAT_PID" 2>/dev/null; then
                sleep 1
                if kill -0 "$MONITOR_LOGCAT_PID" 2>/dev/null; then
                    sys_monitor_consume_stream < "$MONITOR_FIFO_PATH"
                    # R3-2: 先保存 PID 再 kill + wait 回收 zombie
                    if [ -n "$MONITOR_LOGCAT_PID" ]; then
                        _sm_old_lc_pid="$MONITOR_LOGCAT_PID"
                        MONITOR_LOGCAT_PID=""
                        kill "$_sm_old_lc_pid" 2>/dev/null
                        wait "$_sm_old_lc_pid" 2>/dev/null
                    fi
                else
                    # R3-3: logcat 在 FIFO open() 前崩溃，清理并重连
                    _sm_old_lc_pid="$MONITOR_LOGCAT_PID"
                    MONITOR_LOGCAT_PID=""
                    wait "$_sm_old_lc_pid" 2>/dev/null
                    log W "⚠️ [监控] FIFO logcat 启动后立即退出(open前崩溃)，${sm_lc_backoff}s 后重连"
                fi
                if [ -n "$MONITOR_FIFO_PATH" ]; then
                    rm -f "$MONITOR_FIFO_PATH" 2>/dev/null
                    MONITOR_FIFO_PATH=""
                fi
            else
                MONITOR_LOGCAT_PID=""
                if [ -n "$MONITOR_FIFO_PATH" ]; then
                    rm -f "$MONITOR_FIFO_PATH" 2>/dev/null
                    MONITOR_FIFO_PATH=""
                fi
                sm_fifo_support="false"
                if [ "$sm_fifo_warned" != "true" ]; then
                    log W "⚠️ [监控] FIFO 写端启动失败，回退管道模式"
                    sm_fifo_warned="true"
                fi
                # shellcheck disable=SC2086 # 有意 word splitting：多标签需拆分为独立参数
                logcat -b events -b system -b main -v tag -s $sm_monitor_tags | sys_monitor_consume_stream
            fi
        else
            # shellcheck disable=SC2086 # 有意 word splitting：多标签需拆分为独立参数
            logcat -b events -b system -b main -v tag -s $sm_monitor_tags | sys_monitor_consume_stream
        fi

        sys_monitor_reconcile_after_stream

        sys_now_uptime_s_update
        sm_lc_end_uptime="$SYS_NOW_UPTIME_S"
        case "$sm_lc_end_uptime" in
            ''|*[!0-9]*) sm_lc_end_uptime=0 ;;
        esac
        case "$sm_lc_start_uptime" in
            ''|*[!0-9]*) sm_lc_start_uptime=0 ;;
        esac
        if [ "$sm_lc_end_uptime" -gt 0 ] && [ "$sm_lc_start_uptime" -gt 0 ] && [ $((sm_lc_end_uptime - sm_lc_start_uptime)) -ge 60 ]; then
            sm_lc_backoff=1
        fi

        if [ "$sm_lc_end_uptime" -gt 0 ] && [ "$sm_lc_end_uptime" -ge "$sm_lc_relog_next_uptime" ]; then
            log W "⚠️ [监控] logcat 事件源断开，${sm_lc_backoff}s 后重连"
            sm_lc_relog_next_uptime=$((sm_lc_end_uptime + 30))
        fi

        sleep "$sm_lc_backoff"
        if [ "$sm_lc_backoff" -lt "$sm_lc_backoff_max" ]; then
            sm_lc_backoff=$((sm_lc_backoff * 2))
            [ "$sm_lc_backoff" -gt "$sm_lc_backoff_max" ] && sm_lc_backoff="$sm_lc_backoff_max"
        fi
    done
}


# ============================================================================
# PART 7: 入口分发器
# ============================================================================
case "${1:-}" in
    --lib)
        :
        ;;
    --worker)
        PHOTON_ROLE="worker"
        sys_require_runtime_init "$PHOTON_ROLE"
        do_freeze_worker "$2" "$3"
        ;;
    --worker-doze)
        PHOTON_ROLE="worker-doze"
        sys_require_runtime_init "$PHOTON_ROLE"
        sys_detect_environment "Worker"
        do_screen_off_worker "$2"
        ;;
    --worker-heartbeat)
        PHOTON_ROLE="heartbeat"
        sys_require_runtime_init "$PHOTON_ROLE"
        do_heartbeat_daemon
        ;;
    --boot-scan)
        PHOTON_ROLE="boot-scan"
        sys_require_runtime_init "$PHOTON_ROLE"
        do_boot_scan
        ;;
    "")
        PHOTON_ROLE="boot"
        sys_require_runtime_init "$PHOTON_ROLE"
        BOOT_STARTED_FILE="$LOCK_BASE_DIR/boot.started"
        if [ -f "$BOOT_STARTED_FILE" ]; then
            bw_seen=""
            read -r bw_seen < "$BOOT_STARTED_FILE" 2>/dev/null || bw_seen=""
            case "$bw_seen" in ''|*[!0-9]*) bw_seen=0 ;; esac
            sys_now_uptime_s_update
            bw_now0="${SYS_NOW_UPTIME_S:-0}"
            case "$bw_now0" in ''|*[!0-9]*) bw_now0=0 ;; esac
            if [ "$bw_seen" -gt 0 ] && [ "$bw_now0" -gt 0 ] && [ $((bw_now0 - bw_seen)) -lt 1800 ]; then
                bw_monitor_alive="false"
                bw_mon_lock="$LOCK_BASE_DIR/monitor.lock"
                if [ -d "$bw_mon_lock" ]; then
                    bw_mon_pid=""
                    bw_mon_st=""
                    read -r bw_mon_pid < "$bw_mon_lock/pid" 2>/dev/null || bw_mon_pid=""
                    read -r bw_mon_st < "$bw_mon_lock/starttime" 2>/dev/null || bw_mon_st=""
                    case "$bw_mon_pid" in ''|*[!0-9]*) bw_mon_pid="" ;; esac
                    case "$bw_mon_st" in ''|*[!0-9]*|0) bw_mon_st="" ;; esac
                    if [ -n "$bw_mon_pid" ] && [ -n "$bw_mon_st" ] && [ -d "/proc/$bw_mon_pid" ]; then
                        sys_pid_starttime_ticks "$bw_mon_pid" 2>/dev/null || :
                        bw_cur_st="$SYS_PID_STARTTIME_OUT"
                        [ -n "$bw_cur_st" ] && [ "$bw_cur_st" = "$bw_mon_st" ] && bw_monitor_alive="true"
                    fi
                fi
                if [ "$bw_monitor_alive" = "true" ]; then
                    log W "⚠️ [启动] 已存在启动标记，跳过拉起监控"
                    exit 0
                fi
            fi
        fi
        BOOT_WAIT_LOCK_DIR="$LOCK_BASE_DIR/boot_wait.lock"
        if ! lock_acquire_dir "$BOOT_WAIT_LOCK_DIR" 1800 "boot_wait"; then
            log W "⚠️ [启动] boot_wait.lock 获取失败，跳过拉起监控"
            exit 0
        fi
        (
            trap 'lock_release_dir "$BOOT_WAIT_LOCK_DIR" 2>/dev/null' EXIT INT TERM HUP QUIT ABRT
            log I "⏳ [启动] 等待系统启动完成..."
            bw_start=0
            sys_now_uptime_s_update
            bw_start="${SYS_NOW_UPTIME_S:-0}"
            case "$bw_start" in
                ''|*[!0-9]*) bw_start=0 ;;
            esac
            while [ "$(getprop sys.boot_completed)" != "1" ]; do
                sleep 5
                # 增加等待日志心跳 (每 30 秒)
                sys_now_uptime_s_update
                bw_now="${SYS_NOW_UPTIME_S:-0}"
                if [ "$bw_start" -gt 0 ]; then
                    _bw_elapsed=$((bw_now - bw_start))
                    if [ "$_bw_elapsed" -ge 1800 ]; then
                        log E "⚠️ [启动] 等待超时 (${_bw_elapsed}s)，强制拉起监控"
                        break # 超时后不再退出，而是强制尝试启动
                    fi
                    if [ $((_bw_elapsed % 30)) -eq 0 ]; then
                        log D "⏳ [启动] 仍在等待系统启动... (${_bw_elapsed}s)"
                    fi
                fi
            done
            sleep 10
            sys_now_uptime_s_update
            io_atomic_write_str "$BOOT_STARTED_FILE" "${SYS_NOW_UPTIME_S:-0}" >/dev/null 2>&1 || :
            log I "🚀 [启动] 拉起监控 (Supervisor)"

            # Supervisor Loop: 守护监控进程，异常退出时自动重启
            while true; do
                # 动态检测 RUNTIME_BASE 变更 (如开机后 /dev/shm 变为可用)
                _bw_old_base="$RUNTIME_BASE"
                _bw_new_base=""
                if [ -d "/dev/shm" ] && [ -w "/dev/shm" ]; then
                    _bw_new_base="/dev/shm/photon_engine"
                elif [ -d "/data/local/tmp" ] && [ -w "/data/local/tmp" ]; then
                    _bw_new_base="/data/local/tmp/photon_engine"
                fi

                # 如果检测到更优路径，执行迁移
                if [ -n "$_bw_new_base" ] && [ "$_bw_new_base" != "$_bw_old_base" ]; then
                    # 尝试迁移日志
                    if [ -f "$LOG_FILE" ]; then
                        mkdir -p "$_bw_new_base" 2>/dev/null
                        _bw_new_log="$_bw_new_base/photon_engine.log"
                        if [ ! -e "$_bw_new_log" ]; then
                             mv "$LOG_FILE" "$_bw_new_log" 2>/dev/null
                        else
                             cat "$LOG_FILE" >> "$_bw_new_log" 2>/dev/null
                             rm -f "$LOG_FILE"
                        fi
                        log D "📋 [启动] 日志已迁移: $_bw_old_base -> $_bw_new_base"
                    fi
                    # 更新当前上下文变量
                    RUNTIME_BASE="$_bw_new_base"
                    LOG_FILE="$RUNTIME_BASE/photon_engine.log"
                fi

                # 启动监控 (捕获标准输出/错误到日志)
                # 使用 sh 调用确保环境一致性
                sh "$SCRIPT_PATH" --monitor >> "$LOG_FILE" 2>&1
                _bw_exit_code="$?"
                if [ "$_bw_exit_code" -ne 0 ]; then
                    log E "⚠️ [监控] 异常退出 (Code: $_bw_exit_code), 5秒后重启..."
                    sleep 5
                else
                    # Exit 0 通常意味着锁冲突(已有实例)或主动停止，终止守护防止死循环
                    log W "⚠️ [监控] 进程主动退出 (Code: 0)，守护结束"
                    break
                fi
            done
            # --monitor 是无限循环，正常不会返回；trap EXIT 负责释放 boot_wait.lock
        ) &
        ;;
    --monitor)
        PHOTON_ROLE="monitor"
        sys_require_runtime_init "$PHOTON_ROLE"
        MONITOR_LOCK_DIR="$LOCK_BASE_DIR/monitor.lock"
        if ! lock_acquire_dir "$MONITOR_LOCK_DIR" 0 "$SCRIPT_PATH"; then
            log W "⚠️ [监控] 已存在实例，跳过启动"
            exit 0
        fi
        start_monitor
        ;;
esac

