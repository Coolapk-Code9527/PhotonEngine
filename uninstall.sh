#!/system/bin/sh
# shellcheck source=PhotonEngine/service.sh

case "${0:-}" in
    /*) SCRIPT_PATH="$0" ;;
    *) SCRIPT_PATH="${PWD:-}/$0" ;;
esac
MODDIR="${SCRIPT_PATH%/*}"

ui() {
    printf '%s\n' "$*"
}

ui_sep() {
    ui "----------------------------------------"
}

ui_title() {
    ui "🧩 Photon Engine (光子引擎) 卸载清理"
}

ui_section() {
    ui "$1"
}

SERVICE_PATH="$MODDIR/service.sh"
UNINSTALL_LIB_OK="false"
if [ -r "$SERVICE_PATH" ] && [ -n "$MODDIR" ] && [ -d "$MODDIR" ] && [ -r "$MODDIR/module.prop" ]; then
    set -- --lib
    . "$SERVICE_PATH" && UNINSTALL_LIB_OK="true"
fi

if [ "$UNINSTALL_LIB_OK" != "true" ]; then
    echo "W: Photon Engine uninstall.sh: 共享库不可用，继续卸载（使用内置兜底）" >&2

    # ============================================================================
    # 兜底函数区（service.sh 不可用时的简化版本）
    # ============================================================================
    # SYNC_VERSION: v5.0.0
    # SYNC_DATE: 2025-02-26
    # SYNC_SOURCE: service.sh
    # SYNC_FUNCTIONS:
    #   - is_uint - 完整复制
    #   - io_read_line - 完整复制
    #   - proc_starttime_ticks - 完整复制
    #   - proc_cmdline_text - 完整复制
    #   - proc_kill_if_match_starttime - 完整复制
    #   - proc_cmdline_is_photon - 完整复制
    #   - sys_appops_restore_pkg - 简化版（无日志）
    #   - sys_detect_cgroup_freeze_v2 - 简化版（路径扩展）
    #   - mod_unfreeze_pkg_best_effort - 简化版（无日志）
    #   - io_safe_rm_rf - 简化版（与 service.sh 同步，含通配符检查）
    # ============================================================================

    is_uint() {
        case "${1:-}" in
            ''|*[!0-9]*) return 1 ;;
        esac
        return 0
    }

    io_read_line() {
        _rl_file="$1"
        _rl_out=""
        if [ -r "$_rl_file" ]; then
            read -r _rl_out < "$_rl_file" 2>/dev/null || _rl_out=""
        fi
        printf '%s' "$_rl_out"
    }

    proc_starttime_ticks() {
        _pst_pid="$1"
        is_uint "$_pst_pid" || return 1
        [ -r "/proc/$_pst_pid/stat" ] || return 1
        _pst_line=""
        read -r _pst_line < "/proc/$_pst_pid/stat" 2>/dev/null || return 1
        # 使用 ##* 贪婪匹配，正确处理进程名包含 ) 的情况
        _pst_rest="${_pst_line##*) }"
        # shellcheck disable=SC2086 # 有意拆词：/proc/<pid>/stat 剩余字段按空格分列
        set -- $_pst_rest
        [ "$#" -ge 20 ] || return 1
        shift 19
        is_uint "${1:-}" || return 1
        printf '%s' "$1"
        return 0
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

    proc_kill_if_match_starttime() {
        _k_pid="$1"
        _k_st="$2"
        _k_sig="${3:-15}"
        is_uint "$_k_pid" || return 1
        [ -d "/proc/$_k_pid" ] || return 1
        if is_uint "$_k_st"; then
            _k_cur_st="$(proc_starttime_ticks "$_k_pid" 2>/dev/null)" || _k_cur_st=""
            if is_uint "$_k_cur_st" && [ "$_k_st" != "$_k_cur_st" ]; then
                return 1
            fi
        fi
        kill -"$_k_sig" "$_k_pid" 2>/dev/null || :
        return 0
    }

    proc_cmdline_is_photon() {
        _c="$1"
        SERVICE_REL="photon_engine/service.sh"
        case "$_c" in
            *"$SERVICE_PATH"*|*"$SERVICE_REL"*) ;;
            *) return 1 ;;
        esac
        case "$_c" in
            *-worker-doze*|*-worker-heartbeat*|*-monitor*|*-worker*|*-boot-scan*) return 0 ;;
        esac
        return 1
    }

    sys_appops_restore_pkg() {
        _a_pkg="$1"
        [ -n "$_a_pkg" ] || return 0
        command -v cmd >/dev/null 2>&1 || return 0
        cmd appops set "$_a_pkg" RUN_IN_BACKGROUND allow 2>/dev/null || :
        cmd appops set "$_a_pkg" RUN_ANY_IN_BACKGROUND allow 2>/dev/null || :
        cmd appops set "$_a_pkg" WAKE_LOCK allow 2>/dev/null || :
        return 0
    }

    sys_detect_cgroup_freeze_v2() {
        CG_TEMPLATE=""
        
        # Req 11: 按优先级顺序检测扩展路径列表
        for _dcf_path in \
            "/sys/fs/cgroup/uid_" \
            "/sys/fs/cgroup/freezer/uid_" \
            "/dev/cg2_bpf/uid_" \
            "/dev/cg2_bpf/app/uid_" \
            "/dev/freezer/uid_" \
            "/dev/cg2/uid_"
        do
            if [ -w "${_dcf_path}0/cgroup.freeze" ]; then
                CG_TEMPLATE="$_dcf_path"
                return 0
            fi
        done
        return 1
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
            while IFS= read -r _u_pid; do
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

        # 验证解冻结果
        if [ -r "$_u_pfile" ]; then
            while IFS= read -r _u_vpid; do
                is_uint "$_u_vpid" || continue
                [ -d "/proc/$_u_vpid" ] || continue
                _u_state=""
                while IFS= read -r _u_sline; do
                    case "$_u_sline" in
                        State:*)
                            _u_state="${_u_sline#State:}"
                            _u_state="${_u_state#"${_u_state%%[![:space:]]*}"}"
                            _u_state="${_u_state%% *}"
                            break
                            ;;
                    esac
                done < "/proc/$_u_vpid/status" 2>/dev/null
                case "$_u_state" in
                    T*|t*)
                        ui "⚠️ 解冻验证: PID=$_u_vpid 仍处于冻结状态 | pkg=$_u_pkg"
                        ;;
                esac
            done < "$_u_pfile"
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
            ui "✅ 解冻: 已按缓存执行 best-effort"
        else
            ui "⚠️ 解冻: 无缓存 (未发现 $CACHE_DIR/*.method)"
        fi
        return 0
    }
fi

is_safe_moddir() {
    _d="${1:-}"
    [ -n "$_d" ] || return 1
    case "$_d" in
        "/"|"."|".."|"/."|"/.."|*/..|*/../*|*".. "*) return 1 ;;
    esac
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

    # 通配符检查（与 service.sh 同步）
    case "$_p" in
        *"*"*|*"?"*|*"["*|*"]"*)
            printf '%s\n' "[安全] io_safe_rm_rf: 拒绝通配符路径 | path=$_p" >&2
            return 1
            ;;
    esac

    # 符号链接检查（防御性编程）
    if [ -L "$_p" ]; then
        printf '%s\n' "[安全] io_safe_rm_rf: 拒绝符号链接 | path=$_p" >&2
        return 1
    fi

    _rb="${RUNTIME_BASE:-}"
    _sd="${STATE_DIR:-}"
    _cd="${CACHE_DIR:-}"
    [ -n "$_rb" ] || return 1
    [ -n "$_sd" ] || return 1
    [ -n "$_cd" ] || return 1
    case "$_sd" in
        "$_rb"/state) ;;
        *) return 1 ;;
    esac
    case "$_cd" in
        "$_rb"/cache) ;;
        *) return 1 ;;
    esac
    case "$_p" in
        "$_sd"|"$_sd"/*|"$_cd"|"$_cd"/*) ;;
        *) return 1 ;;
    esac
    rm -rf "$_p" 2>/dev/null
    return 0
}

if [ -d "/dev/shm" ] && [ -w "/dev/shm" ]; then
    RUNTIME_BASE="/dev/shm/photon_engine"
elif [ -d "/data/local/tmp" ] && [ -w "/data/local/tmp" ]; then
    RUNTIME_BASE="/data/local/tmp/photon_engine"
else
    RUNTIME_BASE="$MODDIR/runtime"
fi

STATE_DIR="$RUNTIME_BASE/state"
CACHE_DIR="$RUNTIME_BASE/cache"
UID_CACHE_DIR="$CACHE_DIR/uids"
WORKER_DIR="$STATE_DIR/workers"

# 注意: 如果 service.sh --lib 加载成功,则使用 service.sh 中的完整版函数

MODDIR_SAFE="false"
is_safe_moddir "$MODDIR" && MODDIR_SAFE="true"

sys_stop_monitor_from_lock() {
    _sm_lock="$STATE_DIR/monitor.lock"
    [ -d "$_sm_lock" ] || return 0
    _sm_pid="$(io_read_line "$_sm_lock/pid")"
    _sm_st="$(io_read_line "$_sm_lock/starttime")"
    proc_kill_if_match_starttime "$_sm_pid" "$_sm_st" 15 || return 0
    sleep 1
    proc_kill_if_match_starttime "$_sm_pid" "$_sm_st" 9 || :
    return 0
}

sys_stop_heartbeat_from_lock() {
    _sh_lock="$STATE_DIR/heartbeat.lock"
    [ -d "$_sh_lock" ] || return 0
    _sh_pid="$(io_read_line "$_sh_lock/pid")"
    _sh_st="$(io_read_line "$_sh_lock/starttime")"
    proc_kill_if_match_starttime "$_sh_pid" "$_sh_st" 15 || return 0
    sleep 1
    proc_kill_if_match_starttime "$_sh_pid" "$_sh_st" 9 || :
    return 0
}

sys_stop_workers_from_dir() {
    [ -d "$WORKER_DIR" ] || return 0
    for _swf in "$WORKER_DIR"/*; do
        [ -f "$_swf" ] || continue
        _sw_pid=""
        read -r _sw_pid < "$_swf" 2>/dev/null || _sw_pid=""
        is_uint "$_sw_pid" || continue
        [ -d "/proc/$_sw_pid" ] || continue
        _sw_cmd="$(proc_cmdline_text "$_sw_pid")"
        proc_cmdline_is_photon "$_sw_cmd" || continue
        kill -15 "$_sw_pid" 2>/dev/null || :
    done
    sleep 1
    for _swf in "$WORKER_DIR"/*; do
        [ -f "$_swf" ] || continue
        _sw_pid=""
        read -r _sw_pid < "$_swf" 2>/dev/null || _sw_pid=""
        is_uint "$_sw_pid" || continue
        [ -d "/proc/$_sw_pid" ] || continue
        _sw_cmd="$(proc_cmdline_text "$_sw_pid")"
        proc_cmdline_is_photon "$_sw_cmd" || continue
        kill -9 "$_sw_pid" 2>/dev/null || :
    done
    return 0
}

sys_stop_photon_by_cmdline_fallback() {
    # 性能优化：先用零 Fork 的 /proc/PID/comm 过滤出 shell 进程，
    # 再仅对这几个候选者执行 proc_cmdline_text（有 fork 开销）。
    # 节省约 98% 的 fork，避免 1000+ 进程全量扫描导致卸载长达 10s+。
    for _pd in /proc/[0-9]*; do
        [ -d "$_pd" ] || continue
        _pid="${_pd##*/}"
        _comm=""
        read -r _comm < "$_pd/comm" 2>/dev/null || continue
        # 仅对 shell 解释器进程执行代价高昂的 cmdline 读取
        case "$_comm" in
            sh|ash|dash|mksh|busybox) ;;
            *) continue ;;
        esac
        _cmd="$(proc_cmdline_text "$_pid")"
        [ -n "$_cmd" ] || continue
        proc_cmdline_is_photon "$_cmd" || continue
        kill -15 "$_pid" 2>/dev/null || :
    done
    sleep 1
    for _pd in /proc/[0-9]*; do
        [ -d "$_pd" ] || continue
        _pid="${_pd##*/}"
        _comm=""
        read -r _comm < "$_pd/comm" 2>/dev/null || continue
        case "$_comm" in
            sh|ash|dash|mksh|busybox) ;;
            *) continue ;;
        esac
        _cmd="$(proc_cmdline_text "$_pid")"
        [ -n "$_cmd" ] || continue
        proc_cmdline_is_photon "$_cmd" || continue
        kill -9 "$_pid" 2>/dev/null || :
    done
    return 0
}

sys_restore_bypass_charging() {
    for _rb_dir in /sys/class/power_supply/*; do
        [ -d "$_rb_dir" ] || continue
        for _rb_name in input_suspend charging_enabled charge_disable charge_enabled battery_charging_enabled; do
            _rb_node="${_rb_dir}/$_rb_name"
            [ -w "$_rb_node" ] || continue
            _rb_base="${_rb_node##*/}"
            case "$_rb_base" in
                input_suspend) printf '%s\n' "0" > "$_rb_node" 2>/dev/null ;;
                charging_enabled|charge_enabled|battery_charging_enabled) printf '%s\n' "1" > "$_rb_node" 2>/dev/null ;;
                charge_disable) printf '%s\n' "0" > "$_rb_node" 2>/dev/null ;;
            esac
        done
    done
    return 0
}

ui_title
ui_sep

ui_section "❄️ [卸载解冻]"
mod_unfreeze_all_best_effort
ui_sep

ui_section "🛑 [停止进程]"
sys_stop_monitor_from_lock
sys_stop_heartbeat_from_lock
sys_stop_workers_from_dir
sys_stop_photon_by_cmdline_fallback
ui "✅ 已请求停止 Photon 相关进程"
ui_sep

ui_section "🧹 [清理运行态]"
io_safe_rm_rf "$STATE_DIR" || :
io_safe_rm_rf "$CACHE_DIR" || :
[ "$MODDIR_SAFE" = "true" ] && [ -d "$MODDIR/runtime" ] && rm -rf "$MODDIR/runtime" 2>/dev/null
[ -d "/dev/shm/photon_engine" ] && rm -rf "/dev/shm/photon_engine" 2>/dev/null
[ -d "/dev/shm/photon_state" ] && rm -rf "/dev/shm/photon_state" 2>/dev/null
[ -d "/dev/shm/photon_cache" ] && rm -rf "/dev/shm/photon_cache" 2>/dev/null
[ -d "/data/local/tmp/photon_engine" ] && rm -rf "/data/local/tmp/photon_engine" 2>/dev/null
[ "$MODDIR_SAFE" = "true" ] && [ -d "$MODDIR/photon_state" ] && rm -rf "$MODDIR/photon_state" 2>/dev/null
[ "$MODDIR_SAFE" = "true" ] && [ -d "$MODDIR/photon_cache" ] && rm -rf "$MODDIR/photon_cache" 2>/dev/null
ui "✅ 已清理运行态目录"
ui_sep

ui_section "🗑️ [清理日志]"
[ -f "$RUNTIME_BASE/photon_engine.log" ] && rm -f "$RUNTIME_BASE/photon_engine.log" 2>/dev/null
[ -f "$RUNTIME_BASE/photon_engine.log.1" ] && rm -f "$RUNTIME_BASE/photon_engine.log.1" 2>/dev/null
# 清理模块目录下的日志
[ "$MODDIR_SAFE" = "true" ] && rm -f "$MODDIR/photon_engine.log" "$MODDIR/photon_engine.log.1" 2>/dev/null
ui "✅ 已清理日志"
ui_sep

ui_section "🌙 [恢复 Doze]"
# 防挂死：dumpsys 在部分国产 ROM 下会死锁；用 timeout 兜底，无 timeout 则异步后台发射
_dz_timeout=3
if command -v timeout >/dev/null 2>&1; then
    if timeout "$_dz_timeout" dumpsys deviceidle help >/dev/null 2>&1; then
        timeout "$_dz_timeout" dumpsys deviceidle unforce >/dev/null 2>&1 || :
        timeout "$_dz_timeout" dumpsys deviceidle motion >/dev/null 2>&1 || :
        ui "✅ 已尝试解除 Doze 强制状态"
    else
        ui "⚠️ DeviceIdle 不支持/不可用"
    fi
else
    # 无 timeout — fire-and-forget，不阻塞卸载主线程
    dumpsys deviceidle unforce >/dev/null 2>&1 &
    dumpsys deviceidle motion >/dev/null 2>&1 &
    ui "✅ 已提交 Doze 解除指令（异步后台）"
fi
ui_sep

ui_section "🔌 [恢复旁路供电]"
sys_restore_bypass_charging
ui "✅ 已尝试恢复旁路供电节点"

exit 0
