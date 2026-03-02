#!/system/bin/sh
# shellcheck source=PhotonEngine/service.sh
# Photon Engine 用户 CLI 界面

# ============================================================================
# 模块路径初始化
# ============================================================================
case "${0:-}" in
    /*) SCRIPT_PATH="$0" ;;
    *) SCRIPT_PATH="${PWD:-}/$0" ;;
esac
MODDIR="${SCRIPT_PATH%/*}"

SERVICE_PATH="$MODDIR/service.sh"

if [ ! -r "$SERVICE_PATH" ]; then
    echo "E: action.sh: service.sh 不存在或不可读: $SERVICE_PATH" >&2
    exit 1
fi

# 保存原始参数（使用位置参数计数避免 SC2086）
_ORIG_ARG1="${1:-}"
_ORIG_ARG2="${2:-}"
_ORIG_ARG3="${3:-}"

# 加载共享库（service.sh --lib 模式）
set -- --lib
. "$SERVICE_PATH" || {
    echo "E: action.sh: 加载共享库失败" >&2
    exit 1
}

# 恢复原始参数
set -- "$_ORIG_ARG1" "$_ORIG_ARG2" "$_ORIG_ARG3"
unset _ORIG_ARG1 _ORIG_ARG2 _ORIG_ARG3

# 确保运行时目录存在
[ -d "$STATE_DIR" ] || mkdir -p "$STATE_DIR" >/dev/null 2>&1 || :
[ -d "$CACHE_DIR" ] || mkdir -p "$CACHE_DIR" >/dev/null 2>&1 || :

# ============================================================================
# UI 输出函数
# ============================================================================
ui() {
    printf '%s\n' "$*"
}

ui_sep() {
    ui "----------------------------------------"
}

ui_title() {
    ui "✨ Photon Engine (光子引擎)"
    [ -n "${PHOTON_VERSION:-}" ] && ui "   版本: $PHOTON_VERSION"
}

ui_section() {
    ui ""
    ui "$1"
}

# 基础 TTY 检测
is_tty() {
    [ -t 0 ] && [ -t 1 ]
}

# 数字快捷执行
ui_cmd_quick() {
    case "$1" in
        1) ui_cmd_default 20 ;;
        2) ui_log_tail 20 ;;
        3) sys_restart_monitor ;;
        4) sys_boot_scan ;;
        5) ui_freeze_engine_summary ;;
        6) sys_freeze_kernel_diag ;;
        0) return 0 ;;
        *) ui "⚠️ 无效选项: $1"; return 1 ;;
    esac
}

ui_status_monitor() {
    _sm_lock="$LOCK_BASE_DIR/monitor.lock"
    if [ ! -d "$_sm_lock" ]; then
        ui "❌ 引擎核心: 未运行"
        return 0
    fi

    _sm_pid="$(io_read_line "$_sm_lock/pid")"
    _sm_st="$(io_read_line "$_sm_lock/starttime")"
    _sm_tag="$(io_read_line "$_sm_lock/tag")"
    if ! is_uint "$_sm_pid"; then
        ui "⚠️ 引擎核心: 未运行 (锁损坏)"
        return 0
    fi
    if [ ! -d "/proc/$_sm_pid" ]; then
        ui "⚠️ 引擎核心: 未运行 (锁残留 PID=$_sm_pid)"
        return 0
    fi

    _sm_cur_st="$(proc_starttime_ticks "$_sm_pid" 2>/dev/null)" || _sm_cur_st=""
    if is_uint "$_sm_st" && is_uint "$_sm_cur_st" && [ "$_sm_st" != "$_sm_cur_st" ]; then
        ui "⚠️ 引擎核心: 未运行 (PID 已复用 PID=$_sm_pid)"
        return 0
    fi

    _sm_cmd="$(proc_cmdline_text "$_sm_pid")"
    if proc_cmdline_is_photon "$_sm_cmd"; then
        ui "✅ 引擎核心: 运行中 (PID=$_sm_pid)"
    else
        ui "⚠️ 引擎核心: 运行中 (PID=$_sm_pid, 但命令行不匹配)"
    fi
    return 0
}

ui_status_env() {
    if [ -f "$STATE_DIR/charge.state" ]; then
        _se_charge="$(io_read_line "$STATE_DIR/charge.state")"
        case "$_se_charge" in
            true) ui "🔌 供电状态: 已连接" ;;
            false) ui "🔋 供电状态: 电池" ;;
            *) ui "⚠️ 供电状态: 未知($_se_charge)" ;;
        esac
    else
        ui "⚠️ 供电状态: 未知"
    fi
}

ui_status_doze() {
    _sd_until="$(io_read_line "$STATE_DIR/doze.force.light.until")"
    if is_uint "$_sd_until" && [ "$_sd_until" -gt 0 ]; then
        ui "🌙 Doze 强制: light | until=$_sd_until"
    else
        ui "🌙 Doze 强制: 无"
    fi

    _sd_fail="$(io_read_line "$STATE_DIR/doze.fail.last")"
    if [ -n "$_sd_fail" ]; then
        ui "⚠️ DozeFail: $_sd_fail"
    else
        ui "✅ DozeFail: 无记录"
    fi
}

ui_log_tail() {
    _lt_n="${1:-20}"
    is_uint "$_lt_n" || _lt_n=20
    [ "$_lt_n" -gt 200 ] && _lt_n=200
    if [ ! -f "$LOG_FILE" ]; then
        ui "⚠️ 日志: 不存在 ($LOG_FILE)"
        return 0
    fi
    if command -v tail >/dev/null 2>&1; then
        tail -n "$_lt_n" "$LOG_FILE" 2>/dev/null
    elif command -v busybox >/dev/null 2>&1; then
        busybox tail -n "$_lt_n" "$LOG_FILE" 2>/dev/null
    elif command -v toybox >/dev/null 2>&1; then
        toybox tail -n "$_lt_n" "$LOG_FILE" 2>/dev/null
    else
        ui "⚠️ 日志: tail / busybox / toybox 均不可用，拒绝输出（防止大文件瀑布）"
        ui "   提示: adb shell tail -n 50 \"$LOG_FILE\""
    fi
}

sys_freeze_wchan_map() {
    _fwm_wchan="${1:-}"
    _FW_TYPE=""
    _FW_LABEL=""
    case "$_fwm_wchan" in
        *__refrigerator*) _FW_TYPE="V1"; _FW_LABEL="❄️FreezerV1" ;;
        *do_freezer_trap*) _FW_TYPE="V2"; _FW_LABEL="❄️FreezerV2" ;;
        *do_signal_stop*) _FW_TYPE="SIGNAL"; _FW_LABEL="🧊SIGSTOP" ;;
        *get_signal*) _FW_TYPE="V2SIG"; _FW_LABEL="❄️FreezerV2(信号路径)" ;;
    esac
}

ui_freeze_engine_summary() {
    _fes_any=0
    for _fes_mf in "$CACHE_DIR"/*.method; do
        [ -f "$_fes_mf" ] || continue
        _fes_any=1
        _fes_base="${_fes_mf##*/}"
        _fes_pkg="${_fes_base%.method}"
        _fes_method="$(io_read_line "$_fes_mf")"
        case "$_fes_method" in
            CGROUP:*) _fes_method="CGROUP" ;;
            CGROUP|SIGNAL) ;;
            *) _fes_method="UNKNOWN" ;;
        esac
        _fes_pid_file="$CACHE_DIR/$_fes_pkg"
        _fes_pid_count=0
        _fes_stop_count=0
        _fes_frz_v1=0
        _fes_frz_v2=0
        _fes_frz_v2sig=0
        _fes_frz_sig=0
        if [ -r "$_fes_pid_file" ]; then
            while IFS= read -r _fes_pid; do
                is_uint "$_fes_pid" || continue
                [ -d "/proc/$_fes_pid" ] || continue
                _fes_pid_count=$(( _fes_pid_count + 1 ))
                _fes_st=""
                _fes_st="$(proc_state_char "$_fes_pid")"
                case "$_fes_st" in
                    T*|t*) _fes_stop_count=$(( _fes_stop_count + 1 )) ;;
                esac

                _fes_wchan=""
                if [ -r "/proc/$_fes_pid/wchan" ]; then
                    read -r _fes_wchan < "/proc/$_fes_pid/wchan" 2>/dev/null || _fes_wchan=""
                fi
                sys_freeze_wchan_map "$_fes_wchan"
                case "${_FW_TYPE:-}" in
                    V1) _fes_frz_v1=$(( _fes_frz_v1 + 1 )) ;;
                    V2) _fes_frz_v2=$(( _fes_frz_v2 + 1 )) ;;
                    V2SIG) _fes_frz_v2sig=$(( _fes_frz_v2sig + 1 )) ;;
                    SIGNAL) _fes_frz_sig=$(( _fes_frz_sig + 1 )) ;;
                esac
            done < "$_fes_pid_file"
        fi
        _fes_msg="🧊 $_fes_pkg | 方式=$_fes_method | 进程数=$_fes_pid_count"
        [ "$_fes_method" = "SIGNAL" ] && _fes_msg="$_fes_msg | 停止数=$_fes_stop_count"
        if [ $(( _fes_frz_v1 + _fes_frz_v2 + _fes_frz_v2sig + _fes_frz_sig )) -gt 0 ]; then
            _fes_msg="$_fes_msg | 冻结=V1:$_fes_frz_v1 V2:$_fes_frz_v2 V2S:$_fes_frz_v2sig SIG:$_fes_frz_sig"
        fi
        if [ "$_fes_method" = "SIGNAL" ] && [ "$_fes_stop_count" -eq 0 ] && [ $(( _fes_frz_v1 + _fes_frz_v2 + _fes_frz_v2sig )) -gt 0 ]; then
            _fes_msg="$_fes_msg | 注=Freezer"
        fi
        ui "$_fes_msg"
    done
    [ "$_fes_any" -eq 0 ] && ui "❄️ 无 (未发现 $CACHE_DIR/*.method)"
}

ui_freeze_engine_detail() {
    _fed_pkg="${1:-}"
    [ -n "$_fed_pkg" ] || { ui "参数错误: 缺少包名"; return 1; }
    _fed_method_raw="$(io_read_line "$CACHE_DIR/$_fed_pkg.method")"
    [ -n "$_fed_method_raw" ] || _fed_method_raw="UNKNOWN"
    case "$_fed_method_raw" in
        CGROUP:*) _fed_method="CGROUP (${_fed_method_raw#CGROUP:})" ;;
        *) _fed_method="$_fed_method_raw" ;;
    esac
    ui "📦 包名: $_fed_pkg"
    ui "🧊 方式: $_fed_method"
    _fed_pid_file="$CACHE_DIR/$_fed_pkg"
    if [ ! -r "$_fed_pid_file" ]; then
        ui "⚠️ PID: 无缓存"
        return 0
    fi
    while IFS= read -r _fed_pid; do
        is_uint "$_fed_pid" || continue
        if [ ! -d "/proc/$_fed_pid" ]; then
            ui "PID=$_fed_pid | 进程不存在"
            continue
        fi
        _fed_st="$(proc_state_char "$_fed_pid")"
        _fed_wchan=""
        if [ -r "/proc/$_fed_pid/wchan" ]; then
            read -r _fed_wchan < "/proc/$_fed_pid/wchan" 2>/dev/null || _fed_wchan=""
        fi
        sys_freeze_wchan_map "$_fed_wchan"
        _fed_type="$_FW_TYPE"
        if [ -n "$_fed_wchan" ] && [ -n "$_fed_type" ]; then
            ui "PID=$_fed_pid | 状态=$_fed_st | 类型=$_fed_type | 等待通道=${_FW_LABEL:-?}($_fed_wchan)"
        elif [ -n "$_fed_wchan" ]; then
            ui "PID=$_fed_pid | 状态=$_fed_st | 等待通道=$_fed_wchan"
        else
            ui "PID=$_fed_pid | 状态=$_fed_st"
        fi
        if [ -r "/proc/$_fed_pid/stack" ]; then
            _fed_stack_sym=""
            while IFS= read -r _fed_stack_line; do
                case "$_fed_stack_line" in
                    *'__refrigerator'*) _fed_stack_sym="__refrigerator"; break ;;
                    *'do_freezer_trap'*) _fed_stack_sym="do_freezer_trap"; break ;;
                    *'do_signal_stop'*) _fed_stack_sym="do_signal_stop"; break ;;
                    *'get_signal'*) _fed_stack_sym="get_signal"; break ;;
                esac
            done < "/proc/$_fed_pid/stack"
            [ -n "$_fed_stack_sym" ] && ui "PID=$_fed_pid | 调用栈: $_fed_stack_sym"
        fi
    done < "$_fed_pid_file"
    return 0
}

sys_freeze_kernel_diag() {
    _fkd_stack_max=120
    _fkd_wchan_sample=64
    _fkd_wchan_hide_pct=80

    if command -v ps >/dev/null 2>&1; then
        _fkd_ps_match="$(
            ps -A 2>/dev/null | while IFS= read -r _fkd_line; do
                case "$_fkd_line" in
                    *'__refrigerator'*|*'do_freezer_trap'*|*'do_signal_stop'*|*'get_signal'*)
                        set -- "$_fkd_line"
                        _fkd_pid=""
                        _fkd_sym=""
                        _fkd_type=""
                        _fkd_label=""
                        for _fkd_t in "$@"; do
                            if [ -z "$_fkd_pid" ] && is_uint "$_fkd_t"; then
                                _fkd_pid="$_fkd_t"
                            fi
                            if [ -z "$_fkd_sym" ]; then
                                sys_freeze_wchan_map "$_fkd_t"
                                if [ -n "$_FW_TYPE" ]; then
                                    _fkd_sym="$_fkd_t"
                                    _fkd_type="$_FW_TYPE"
                                    _fkd_label="$_FW_LABEL"
                                fi
                            fi
                        done
                        _fkd_name="${_fkd_line##* }"
                        if [ -n "$_fkd_pid" ] && [ -n "$_fkd_sym" ]; then
                            ui "PID=$_fkd_pid | 名称=${_fkd_name:-?} | 类型=$_fkd_type | 等待通道=${_fkd_label:-?}($_fkd_sym)"
                        else
                            ui "ps: $_fkd_line"
                        fi
                        ;;
                esac
            done
        )"
        if [ -n "$_fkd_ps_match" ]; then
            ui "$_fkd_ps_match"
            return 0
        fi
    fi

    _fkd_stack_scan=0
    _fkd_stack_hit=0
    for _fkd_sf in /proc/[0-9]*/stack; do
        [ -r "$_fkd_sf" ] || continue
        _fkd_stack_scan=$(( _fkd_stack_scan + 1 ))
        [ "$_fkd_stack_scan" -le "$_fkd_stack_max" ] || break
        _fkd_pid="${_fkd_sf#/proc/}"
        _fkd_pid="${_fkd_pid%/*}"
        _fkd_sym=""
        while IFS= read -r _fkd_line; do
            case "$_fkd_line" in
                *'__refrigerator'*) _fkd_sym="__refrigerator"; break ;;
                *'do_freezer_trap'*) _fkd_sym="do_freezer_trap"; break ;;
                *'do_signal_stop'*) _fkd_sym="do_signal_stop"; break ;;
                *'get_signal'*) _fkd_sym="get_signal"; break ;;
            esac
        done < "$_fkd_sf"
        if [ -n "$_fkd_sym" ]; then
            sys_freeze_wchan_map "$_fkd_sym"
            _fkd_name="$(io_read_line "/proc/$_fkd_pid/comm")"
            ui "PID=$_fkd_pid | 名称=${_fkd_name:-?} | 类型=$_FW_TYPE | 调用栈=${_FW_LABEL:-?}($_fkd_sym)"
            _fkd_stack_hit=1
        fi
    done
    if [ "$_fkd_stack_scan" -ge "$_fkd_stack_max" ]; then
        ui "提示: stack 扫描已达上限($_fkd_stack_max)"
    fi
    [ "$_fkd_stack_hit" -eq 1 ] && return 0

    _fkd_sample_read=0
    _fkd_sample_zero=0
    _fkd_wchan_any_read=0
    for _fkd_w in /proc/[0-9]*/wchan; do
        [ -r "$_fkd_w" ] || continue
        _fkd_wchan_any_read=1
        _fkd_sample_read=$(( _fkd_sample_read + 1 ))
        _fkd_wchan="$(io_read_line "$_fkd_w")"
        case "$_fkd_wchan" in
            ""|"0") _fkd_sample_zero=$(( _fkd_sample_zero + 1 )) ;;
        esac
        [ "$_fkd_sample_read" -ge "$_fkd_wchan_sample" ] && break
    done
    if [ "$_fkd_wchan_any_read" -eq 0 ]; then
        ui "提示: /proc/*/wchan 不可读（权限/SELinux/内核限制）"
    else
        _fkd_hide=0
        if [ "$_fkd_sample_read" -gt 0 ] && [ $(( _fkd_sample_zero * 100 / _fkd_sample_read )) -ge "$_fkd_wchan_hide_pct" ]; then
            _fkd_hide=1
        fi
        if [ "$_fkd_hide" -eq 0 ]; then
            _fkd_wchan_hit=0
            for _fkd_w in /proc/[0-9]*/wchan; do
                [ -r "$_fkd_w" ] || continue
                _fkd_wchan="$(io_read_line "$_fkd_w")"
                sys_freeze_wchan_map "$_fkd_wchan"
                [ -n "$_FW_TYPE" ] || continue
                _fkd_pid="${_fkd_w#/proc/}"
                _fkd_pid="${_fkd_pid%/*}"
                _fkd_name="$(io_read_line "/proc/$_fkd_pid/comm")"
                ui "PID=$_fkd_pid | 名称=${_fkd_name:-?} | 类型=$_FW_TYPE | 等待通道=${_FW_LABEL:-?}($_fkd_wchan)"
                _fkd_wchan_hit=1
            done
            [ "$_fkd_wchan_hit" -eq 1 ] && return 0
        else
            ui "提示: /proc/wchan 可能被隐藏（采样空/0=${_fkd_sample_zero}/${_fkd_sample_read}），跳过 wchan 全量扫描"
        fi
    fi

    _fkd_stop_found=0
    for _fkd_s in /proc/[0-9]*/status; do
        [ -r "$_fkd_s" ] || continue
        _fkd_pid="${_fkd_s#/proc/}"
        _fkd_pid="${_fkd_pid%/*}"
        _fkd_state=""
        while IFS= read -r _fkd_line; do
            case "$_fkd_line" in
                State:*)
                    _fkd_state="${_fkd_line#State:}"
                    _fkd_state="${_fkd_state#"${_fkd_state%%[!	 ]*}"}"
                    _fkd_state="${_fkd_state%% *}"
                    break
                    ;;
            esac
        done < "$_fkd_s"
        case "$_fkd_state" in
            T*)
                _fkd_name="$(io_read_line "/proc/$_fkd_pid/comm")"
                ui "PID=$_fkd_pid | 名称=${_fkd_name:-?} | 类型=SIGNAL | 状态=$_fkd_state"
                _fkd_stop_found=1
                ;;
        esac
    done
    [ "$_fkd_stop_found" -eq 1 ] && return 0

    ui "暂无冻结迹象"
}

sys_restart_monitor() {
    _drm_lock="$STATE_DIR/monitor.lock"
    if [ -d "$_drm_lock" ]; then
        _drm_pid="$(io_read_line "$_drm_lock/pid")"
        _drm_st="$(io_read_line "$_drm_lock/starttime")"
        if is_uint "$_drm_pid" && [ -d "/proc/$_drm_pid" ]; then
            _drm_cur_st="$(proc_starttime_ticks "$_drm_pid" 2>/dev/null)" || _drm_cur_st=""
            if ! ( is_uint "$_drm_st" && is_uint "$_drm_cur_st" && [ "$_drm_st" != "$_drm_cur_st" ] ); then
                kill "$_drm_pid" 2>/dev/null || :
                sleep 1
                kill -9 "$_drm_pid" 2>/dev/null || :
            fi
        fi
    fi
    if [ -x "$SERVICE_PATH" ] || [ -f "$SERVICE_PATH" ]; then
        if command -v nohup >/dev/null 2>&1; then
            nohup sh "$SERVICE_PATH" --monitor >/dev/null 2>&1 &
        else
            sh "$SERVICE_PATH" --monitor >/dev/null 2>&1 &
        fi
        ui "♻️ 已拉起监控"
    else
        ui "❌ 失败: 未找到 $SERVICE_PATH"
        return 1
    fi
    return 0
}

sys_boot_scan() {
    if [ -x "$SERVICE_PATH" ] || [ -f "$SERVICE_PATH" ]; then
        if command -v nohup >/dev/null 2>&1; then
            nohup sh "$SERVICE_PATH" --boot-scan >/dev/null 2>&1 &
        else
            sh "$SERVICE_PATH" --boot-scan >/dev/null 2>&1 &
        fi
        ui "🧹 已触发 boot-scan"
    else
        ui "❌ 失败: 未找到 $SERVICE_PATH"
        return 1
    fi
    return 0
}

ui_cmd_default() {
    ui_title
    ui_sep
    ui_section "🚀 [运行状态]"
    ui_sep
    ui_status_monitor
    ui_section "🌡️ [环境感知]"
    ui_sep
    ui_status_env
    ui_section "🌙 [Doze 状态]"
    ui_sep
    ui_status_doze
    ui_section "❄️ [冻结摘要]"
    ui_sep
    ui_freeze_engine_summary
    ui_section "🧪 [冻结诊断(内核)]"
    ui_sep
    sys_freeze_kernel_diag
    ui_section "📜 [最近日志]"
    ui_sep
    ui_log_tail "${1:-20}"
    ui_sep
    ui ""
}

ui_cmd_menu() {
    is_tty || { ui_cmd_default 20; return 0; }
    _cm_timeout=10
    while :; do
        ui ""
        ui_title
        ui_sep
        ui_section "🧭 [操作菜单]"
        ui_sep
        ui "  [1] 📊 状态面板"
        ui "  [2] 📜 日志(20行)"
        ui "  [3] ♻️ 重启监控"
        ui "  [4] 🧹 boot-scan"
        ui "  [5] ❄️ 冻结摘要"
        ui "  [6] 🧪 冻结诊断(内核)"
        ui "  [0] 🚪 退出"
        ui ""
        printf '%s' "选择 [0-6] (${_cm_timeout}秒超时自动退出): "
        _cm_choice=""
        # shellcheck disable=SC3045
        if ! read -t "$_cm_timeout" -r _cm_choice 2>/dev/null; then
            ui ""
            return 0
        fi
        case "$_cm_choice" in
            1) ui ""; ui_cmd_default 20 ;;
            2) ui_sep; ui_log_tail 20 ;;
            3) ui_sep; sys_restart_monitor ;;
            4) ui_sep; sys_boot_scan ;;
            5) ui_sep; ui_freeze_engine_summary ;;
            6) ui_sep; sys_freeze_kernel_diag ;;
            0|"") ui ""; return 0 ;;
            *) ui "⚠️ 无效选项"; continue ;;
        esac
        ui ""
        printf '%s' "回车继续 (${_cm_timeout}秒超时自动退出)..."
        # shellcheck disable=SC3045
        if ! read -t "$_cm_timeout" -r _cm_dummy 2>/dev/null; then
            ui ""
            return 0
        fi
    done
}

case "${1:-}" in
    "")
        # 无参数：TTY 则显示状态面板 + 等待输入，否则仅状态面板
        if is_tty; then
            ui_cmd_default 20
            ui ""
            ui_sep
            ui "🧭 [快捷操作]"
            ui_sep
            ui "  [1] 📊 状态面板  [2] 📜 日志  [3] ♻️ 重启监控"
            ui "  [4] 🧹 boot-scan  [5] ❄️ 冻结摘要  [6] 🧪 冻结诊断"
            ui "  [0] 🚪 退出  [m] 📋 完整菜单"
            ui ""
            printf '%s' "选择 [0-6/m] (10秒超时自动退出): "
            _main_choice=""
            # shellcheck disable=SC3045
            if read -t 10 -r _main_choice 2>/dev/null; then
                case "$_main_choice" in
                    1) ui ""; ui_cmd_default 20 ;;
                    2) ui ""; ui_log_tail 20 ;;
                    3) ui ""; sys_restart_monitor ;;
                    4) ui ""; sys_boot_scan ;;
                    5) ui ""; ui_freeze_engine_summary ;;
                    6) ui ""; sys_freeze_kernel_diag ;;
                    m|M) ui_cmd_menu ;;
                    0|"") ;;
                    *) ui ""; ui "⚠️ 无效选项: $_main_choice" ;;
                esac
            fi
        else
            ui_cmd_default 20
        fi
        ;;
    [0-6])
        # 数字快捷执行
        ui_cmd_quick "$1"
        ;;
    --status)
        ui_cmd_default "${2:-20}"
        ;;
    -l|--log)
        ui_log_tail "${2:-20}"
        ;;
    -r|--reload|--restart|--restart-monitor)
        sys_restart_monitor
        ;;
    -c|--clean|--boot-scan)
        sys_boot_scan
        ;;
    --freeze|--frozen|--freeze-list)
        ui_freeze_engine_summary
        ;;
    --freeze-detail)
        ui_freeze_engine_detail "${2:-}"
        ;;
    --freeze-kernel)
        sys_freeze_kernel_diag
        ;;
    --menu)
        ui_cmd_menu
        ;;
    -h|--help)
        ui_title
        ui_sep
        ui "用法:"
        ui "  action.sh                      显示状态面板 + 等待输入(TTY)"
        ui "  action.sh <0-6>                数字快捷执行菜单功能"
        ui "  action.sh --status [lines]     状态面板"
        ui "  action.sh --log [lines]        查看日志"
        ui "  action.sh --restart-monitor    重启监控"
        ui "  action.sh --boot-scan          触发启动扫描"
        ui "  action.sh --freeze             冻结摘要"
        ui "  action.sh --freeze-detail <pkg> 冻结详情"
        ui "  action.sh --freeze-kernel      内核冻结诊断"
        ui "  action.sh --menu               完整交互菜单"
        ui "  action.sh --help               显示帮助"
        ui ""
        ui "快捷编号:"
        ui "  1=状态面板  2=日志  3=重启监控  4=boot-scan"
        ui "  5=冻结摘要  6=冻结诊断  0=退出  m=完整菜单"
        ;;
    *)
        ui "⚠️ 未知参数: $1"
        ui "使用 --help 查看帮助"
        exit 1
        ;;
esac
