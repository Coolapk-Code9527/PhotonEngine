#!/system/bin/sh
# shellcheck source=PhotonEngine/service.sh
# Photon Engine Installer Script
# Power by Magisk / KernelSU / APatch

##########################################################################################
# 安装配置
##########################################################################################

# 声明 SKIPUNZIP=1 跳过默认安装步骤, 开启手动解压模式
# SKIPUNZIP=1

##########################################################################################
# 辅助函数
##########################################################################################

# --- UI 输出函数 ---
# Magisk 框架提供 ui_print，此处添加回退
if ! command -v ui_print >/dev/null 2>&1; then
    ui_print() { printf '%s\n' "$*"; }
fi
if ! command -v abort >/dev/null 2>&1; then
    abort() { ui_print "❌ 安装中止"; exit 1; }
fi

# 带图标的输出（统一 4 空格前缀）
ui_ok()   { ui_print "    ✅ $*"; }
ui_warn() { ui_print "    ⚠️  $*"; }
ui_err()  { ui_print "    ❌ $*"; }
ui_info() { ui_print "    ℹ️  $*"; }
ui_sep()  { ui_print "    ────────────────────────────────────"; }
ui_head() { ui_print ""; ui_print "  $*"; ui_sep; }

# --- 权限设置回退 ---
# Magisk 框架提供 set_perm/set_perm_recursive，非 Magisk 环境需要回退
if ! command -v set_perm >/dev/null 2>&1; then
    set_perm() {
        _sp_file="$1" _sp_uid="$2" _sp_gid="$3" _sp_mode="$4"
        chown "$_sp_uid:$_sp_gid" "$_sp_file" 2>/dev/null || :
        chmod "$_sp_mode" "$_sp_file" 2>/dev/null || :
    }
fi
if ! command -v set_perm_recursive >/dev/null 2>&1; then
    set_perm_recursive() {
        _spr_dir="$1" _spr_uid="$2" _spr_gid="$3" _spr_dmode="$4" _spr_fmode="$5"
        chown -R "$_spr_uid:$_spr_gid" "$_spr_dir" 2>/dev/null || :
        find "$_spr_dir" -type d -exec chmod "$_spr_dmode" {} \; 2>/dev/null || :
        find "$_spr_dir" -type f -exec chmod "$_spr_fmode" {} \; 2>/dev/null || :
    }
fi

# 安全设置单文件权限
set_perm_safe() {
    _spf_path="$1"
    _spf_uid="${2:-0}"
    _spf_gid="${3:-0}"
    _spf_mode="${4:-0644}"
    [ -f "$_spf_path" ] || return 0
    set_perm "$_spf_path" "$_spf_uid" "$_spf_gid" "$_spf_mode"
}


##########################################################################################
# 环境检测函数
##########################################################################################

# 检测安装管理器
sys_detect_manager() {
    INSTALL_MANAGER="Unknown"
    if [ -n "${MAGISK_VER_CODE:-}" ] || [ -n "${MAGISK_VER:-}" ]; then
        INSTALL_MANAGER="Magisk"
    elif [ -n "${KSU:-}" ] || [ -n "${KSU_VER:-}" ] || [ -n "${KERNELSU_VER_CODE:-}" ]; then
        INSTALL_MANAGER="KernelSU"
    elif [ -n "${APATCH:-}" ] || [ -n "${APATCH_VER:-}" ]; then
        INSTALL_MANAGER="APatch"
    fi
}

# 读取模块版本
sys_read_module_version() {
    MODULE_VERSION=""
    [ -r "$MODPATH/module.prop" ] || return 0
    while IFS= read -r _line; do
        case "$_line" in
            version=*) MODULE_VERSION="${_line#version=}"; break ;;
        esac
    done < "$MODPATH/module.prop"
}

# 加载共享库（service.sh --lib 模式）
sys_load_shared_lib() {
    CUSTOMIZE_LIB_OK="false"
    _lib_path="$MODPATH/service.sh"
    
    if [ ! -r "$_lib_path" ]; then
        ui_warn "共享库: service.sh 不可读"
        return 1
    fi
    
    # 通过位置参数传递 --lib 标志
    set -- --lib
    if . "$_lib_path"; then
        CUSTOMIZE_LIB_OK="true"
        # Req 7: 复用 service.sh 的工具检测逻辑
        if command -v sys_detect_tools_once >/dev/null 2>&1; then
            sys_detect_tools_once
        fi
        return 0
    fi
    
    ui_warn "共享库: 加载失败（安装继续）"
    return 1
}

##########################################################################################
# 核心环境检测
##########################################################################################

# 检测 /dev/shm 可写性
sys_check_dev_shm() {
    if [ ! -d "/dev/shm" ]; then
        mkdir -p "/dev/shm" >/dev/null 2>&1 || :
    fi
    
    if [ ! -d "/dev/shm" ]; then
        ui_warn "/dev/shm: 不存在"
        ui_info "回退: /data/local/tmp 或 \$MODDIR/runtime"
        return 1
    fi
    
    _test_file="/dev/shm/.photon_test.$$"
    if : > "$_test_file" 2>/dev/null; then
        rm -f "$_test_file" 2>/dev/null
        ui_ok "/dev/shm: 可写"
        return 0
    fi
    
    ui_warn "/dev/shm: 不可写"
    ui_info "回退: /data/local/tmp 或 \$MODDIR/runtime"
    return 1
}

# 检测 cgroup freezer
sys_check_cgroup_freezer() {
    if [ "$CUSTOMIZE_LIB_OK" = "true" ]; then
        # 检查函数是否存在
        if command -v sys_detect_cgroup_freeze_v2 >/dev/null 2>&1; then
            if sys_detect_cgroup_freeze_v2 >/dev/null 2>&1; then
                case "$DETECTED_FREEZE_METHOD" in
                    CGROUP)
                        ui_ok "cgroup.freeze: 可用"
                        ui_info "模板: $CG_TEMPLATE"
                        return 0
                        ;;
                esac
            fi
        fi
    fi
    
    ui_warn "cgroup.freeze: 未检测到"
    ui_info "回退: SIGSTOP 信号冻结"
    return 1
}


##########################################################################################
# 工具检测函数
##########################################################################################

# 检测 stat -c 支持
sys_check_stat_c() {
    # Req 7: 优先使用共享库检测结果
    if [ "$CUSTOMIZE_LIB_OK" = "true" ] && [ "${HAS_STAT_C:-}" = "true" ]; then
        ui_ok "stat -c: 支持 (via service.sh)"
        return 0
    fi
    
    if ! command -v stat >/dev/null 2>&1; then
        ui_warn "stat: 缺失"
        ui_info "影响: UID/mtime 快路径降级"
        return 1
    fi
    
    if stat -c %u / >/dev/null 2>&1; then
        ui_ok "stat -c: 支持"
        return 0
    fi
    
    ui_warn "stat -c: 不支持"
    ui_info "影响: UID/mtime 快路径降级"
    return 1
}

# 检测 pgrep -u 支持
sys_check_pgrep_u() {
    # Req 7: 优先使用共享库检测结果
    if [ "$CUSTOMIZE_LIB_OK" = "true" ] && [ "${HAS_PGREP_U:-}" = "true" ]; then
        ui_ok "pgrep -u: 支持 (via service.sh)"
        return 0
    fi
    
    if ! command -v pgrep >/dev/null 2>&1; then
        ui_warn "pgrep: 缺失"
        ui_info "影响: 进程检索走兼容模式"
        return 1
    fi
    
    pgrep -u 0 >/dev/null 2>&1
    case "$?" in
        0|1)
            ui_ok "pgrep -u: 支持"
            return 0
            ;;
    esac
    
    ui_warn "pgrep -u: 不支持"
    ui_info "影响: 进程检索走兼容模式"
    return 1
}

# 检测 tail 工具
sys_check_tail() {
    if command -v tail >/dev/null 2>&1; then
        ui_ok "tail: 支持"
        return 0
    fi
    
    # busybox/toybox 回退
    for _box in busybox toybox; do
        if command -v "$_box" >/dev/null 2>&1; then
            if "$_box" tail --help >/dev/null 2>&1; then
                ui_ok "tail: 支持 ($_box)"
                return 0
            fi
        fi
    done
    
    ui_warn "tail: 缺失"
    ui_info "影响: 日志查看输出全量"
    return 1
}

# 检测 tr 工具
sys_check_tr() {
    if command -v tr >/dev/null 2>&1; then
        ui_ok "tr: 支持"
        return 0
    fi
    
    ui_warn "tr: 缺失"
    ui_info "影响: /proc/cmdline 文本化降级"
    return 1
}

# 检测 timeout 工具
sys_check_timeout() {
    # Req 7: 优先使用共享库检测结果
    if [ "$CUSTOMIZE_LIB_OK" = "true" ] && [ "${HAS_TIMEOUT:-}" = "true" ]; then
        ui_ok "timeout: 支持 (via service.sh)"
        return 0
    fi
    
    if command -v timeout >/dev/null 2>&1; then
        ui_ok "timeout: 支持"
        return 0
    fi
    
    ui_warn "timeout: 缺失"
    ui_info "影响: 命令超时控制不可用"
    return 1
}

# 检测 ps -A 支持
sys_check_ps_diag() {
    if ! command -v ps >/dev/null 2>&1; then
        ui_warn "ps: 缺失"
        ui_info "影响: 冻结诊断走 /proc 回退"
        return 1
    fi
    
    if ps -A >/dev/null 2>&1; then
        ui_ok "ps -A: 支持"
        return 0
    fi
    
    ui_warn "ps -A: 不支持"
    ui_info "影响: 冻结诊断走 /proc 回退"
    return 1
}


##########################################################################################
# Android 服务检测
##########################################################################################

# 检测 settings 命令
sys_check_settings() {
    # Req 7: 优先使用共享库检测结果
    if [ "$CUSTOMIZE_LIB_OK" = "true" ] && [ "${HAS_SETTINGS_BIN:-}" = "true" ]; then
        ui_ok "settings: 支持 (via service.sh)"
        return 0
    fi
    
    if [ -x "/system/bin/settings" ] || command -v settings >/dev/null 2>&1; then
        ui_ok "settings: 支持"
        return 0
    fi
    
    ui_warn "settings: 缺失"
    ui_info "影响: 部分系统配置探测受限"
    return 1
}

# 检测 cmd 命令
sys_check_cmd() {
    # Req 7: 优先使用共享库检测结果
    if [ "$CUSTOMIZE_LIB_OK" = "true" ] && [ "${HAS_CMD_BIN:-}" = "true" ]; then
        ui_ok "cmd: 支持 (via service.sh)"
        return 0
    fi
    
    if [ -x "/system/bin/cmd" ] || command -v cmd >/dev/null 2>&1; then
        ui_ok "cmd: 支持"
        return 0
    fi
    
    ui_warn "cmd: 缺失"
    ui_info "影响: AppOps/包管理能力降级"
    return 1
}

# 检测 pm 命令
sys_check_pm() {
    # Req 7: 优先使用共享库检测结果
    if [ "$CUSTOMIZE_LIB_OK" = "true" ] && [ "${HAS_PM_BIN:-}" = "true" ]; then
        ui_ok "pm: 支持 (via service.sh)"
        return 0
    fi
    
    if [ -x "/system/bin/pm" ] || command -v pm >/dev/null 2>&1; then
        ui_ok "pm: 支持"
        return 0
    fi
    
    ui_warn "pm: 缺失"
    ui_info "影响: 包管理能力降级"
    return 1
}

# 检测 am 命令
sys_check_am() {
    # Req 7: 优先使用共享库检测结果
    if [ "$CUSTOMIZE_LIB_OK" = "true" ] && [ "${HAS_AM_BIN:-}" = "true" ]; then
        ui_ok "am: 支持 (via service.sh)"
        return 0
    fi
    
    if [ -x "/system/bin/am" ] || command -v am >/dev/null 2>&1; then
        ui_ok "am: 支持"
        return 0
    fi
    
    ui_warn "am: 缺失"
    ui_info "影响: trim-memory 等能力降级"
    return 1
}

# 检测 renice 命令
sys_check_renice() {
    # Req 7: 优先使用共享库检测结果
    if [ "$CUSTOMIZE_LIB_OK" = "true" ] && [ "${HAS_RENICE:-}" = "true" ]; then
        ui_ok "renice: 支持 (via service.sh)"
        return 0
    fi
    
    if command -v renice >/dev/null 2>&1; then
        ui_ok "renice: 支持"
        return 0
    fi
    
    ui_warn "renice: 缺失"
    ui_info "影响: 游戏线程优化降级"
    return 1
}

# 检测 DeviceIdle (Doze) 支持
sys_check_doze() {
    if dumpsys deviceidle help >/dev/null 2>&1; then
        ui_ok "DeviceIdle: 支持"
        return 0
    fi
    
    ui_warn "DeviceIdle: 不支持"
    ui_info "影响: Doze 功能自动禁用"
    return 1
}


##########################################################################################
# 权限设置
##########################################################################################

set_permissions() {
    # 默认规则: 目录 755, 文件 644
    set_perm_recursive "$MODPATH" 0 0 0755 0644
    
    # 可执行脚本
    set_perm_safe "$MODPATH/service.sh"      0 0 0755
    set_perm_safe "$MODPATH/action.sh"       0 0 0755
    set_perm_safe "$MODPATH/webui.sh"        0 0 0755
    set_perm_safe "$MODPATH/post-fs-data.sh" 0 0 0755
    set_perm_safe "$MODPATH/uninstall.sh"    0 0 0755
}

##########################################################################################
# 主安装流程
##########################################################################################

# --- 1. 初始化 ---
sys_detect_manager
sys_read_module_version

# --- 2. 欢迎界面 ---
ui_print ""
ui_print "  ✨ Photon Engine (光子引擎)"
ui_sep
[ -n "$MODULE_VERSION" ] && ui_info "版本: $MODULE_VERSION"
ui_info "管理器: $INSTALL_MANAGER"
ui_sep
ui_print ""

# --- 3. 加载共享库 ---
sys_load_shared_lib

# --- 4. 核心环境检测 ---
ui_head "📋 [核心环境]"

# 必需工具检测
_critical_fail="false"

if ! command -v getprop >/dev/null 2>&1; then
    ui_err "getprop: 缺失（无法判断系统状态）"
    _critical_fail="true"
fi

if ! command -v logcat >/dev/null 2>&1; then
    ui_err "logcat: 缺失（无法进行事件监听）"
    _critical_fail="true"
fi

if ! command -v dumpsys >/dev/null 2>&1; then
    ui_err "dumpsys: 缺失（关键功能不可用）"
    _critical_fail="true"
fi

[ "$_critical_fail" = "true" ] && abort

# Android 版本信息
_sdk="$(getprop ro.build.version.sdk 2>/dev/null)"
_rel="$(getprop ro.build.version.release 2>/dev/null)"
_arch="$(getprop ro.product.cpu.abi 2>/dev/null)"

[ -n "$_sdk" ] && ui_ok "Android SDK: $_sdk"
[ -n "$_rel" ] && ui_ok "Android 版本: $_rel"
[ -n "$_arch" ] && ui_ok "CPU 架构: $_arch"

# SDK 版本检查 (Android 10+ = SDK 29+)
case "$_sdk" in
    ''|*[!0-9]*) : ;;
    *)
        if [ "$_sdk" -lt 29 ]; then
            ui_warn "Android 版本过低 (SDK $_sdk < 29)"
            ui_info "建议: Android 10+ 以获得最佳体验"
        fi
        ;;
esac

sys_check_dev_shm

ui_print ""


# --- 5. 能力探测 ---
ui_head "🧪 [能力探测]"

# 工具链检测
sys_check_stat_c
sys_check_pgrep_u
sys_check_tr
sys_check_tail
sys_check_timeout
sys_check_ps_diag

ui_print ""

# --- 6. Android 服务检测 ---
ui_head "📱 [Android 服务]"

sys_check_cmd
sys_check_pm
sys_check_am
sys_check_settings
sys_check_renice
sys_check_doze

ui_print ""

# --- 7. 冻结引擎检测 ---
ui_head "❄️  [冻结引擎]"

sys_check_cgroup_freezer

ui_print ""

# --- 8. 设置权限 ---
ui_head "🔐 [设置权限]"

set_permissions
ui_ok "权限设置完成"

ui_print ""

# --- 9. 安装完成 ---
ui_print ""
ui_sep
ui_print ""
ui_print "  🎉 安装成功"
ui_sep
ui_info "生效方式: 重启设备"
ui_info "日志路径: \$MODDIR/photon_engine.log"
ui_info "配置文件: \$MODDIR/service.sh (头部)"
ui_print ""
ui_sep
