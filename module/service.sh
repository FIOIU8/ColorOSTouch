#!/system/bin/sh
# Shared control and worker entry point. The optional Rust binary replaces the event reader.
set -f
umask 077
MODDIR=${0%/*}
[ "$MODDIR" != "$0" ] || MODDIR=.
MODDIR=$(CDPATH= cd -- "$MODDIR" && pwd) || exit 1
RUN=${COLOROS_RUNTIME_DIR:-/data/adb/ColorOSTouch}
SH=${COLOROS_SHELL:-/system/bin/sh}
CONFIG="$MODDIR/touch_profile.conf"
FLAG="$MODDIR/touch_enabled.flag"
LOG="$RUN/touch.log"

fail() { printf '%s\n' "$*" >&2; exit 1; }
valid_package() {
    case "$1" in
        *[!A-Za-z0-9_.]*|.*|*.|*..*) return 1 ;;
        *.*) return 0 ;;
        *) return 1 ;;
    esac
}
limited() { timeout -k 1 4 "$@"; }
# Never mix kernel locks with a userspace election or unlink an active lock file.
lock_tool() {
    if command -v flock >/dev/null 2>&1; then
        flock "$@"
        return
    fi
    local box
    for box in /data/adb/ksu/bin/busybox /data/adb/magisk/busybox; do
        if [ -x "$box" ] && "$box" --list | grep -qx flock; then
            "$box" flock "$@"
            return
        fi
    done
    return 127
}
lock_acquire() {
    local name=$1 fd=$2 result
    eval "exec $fd> \"\$RUN/$name.lock\"" || return 127
    eval "lock_tool -n 0 <&$fd"
    result=$?
    if [ "$result" != 0 ]; then eval "exec $fd>&-"; fi
    return "$result"
}
lock_wait() {
    local name=$1 fd=$2 limit=$3 count=0 result
    while :; do
        lock_acquire "$name" "$fd" && return 0
        result=$?
        [ "$result" != 127 ] && [ "$count" -lt "$limit" ] || return "$result"
        sleep 0.1
        count=$((count + 1))
    done
}
lock_profile() { lock_wait config 5 20; }
clock() { date +%s; }

# stat fields after comm start at field 3. Refuse zombies and PID reuse.
proc_start() {
    case "$1" in ''|*[!0-9]*|0) return 1 ;; esac
    local stat
    IFS= read -r stat 2>/dev/null < "/proc/$1/stat" || return 1
    set -- ${stat##*) }
    case "$1" in Z|X|x) return 1 ;; esac
    [ -n "${20}" ] && printf '%s\n' "${20}"
}
proc_stopped() {
    case "$1" in ''|*[!0-9]*|0) return 1 ;; esac
    local stat
    IFS= read -r stat 2>/dev/null < "/proc/$1/stat" || return 1
    set -- ${stat##*) }
    case "$1" in T|t) return 0 ;; *) return 1 ;; esac
}
boot_id() { IFS= read -r boot 2>/dev/null < /proc/sys/kernel/random/boot_id && printf '%s\n' "$boot"; }
identity_matches() { [ -n "$2" ] && [ "$(proc_start "$1")" = "$2" ]; }
read_owner() {
    IFS=' ' read -r owner_pid owner_start owner_boot session_name 2>/dev/null < "$RUN/owner" || return 1
    case "$session_name" in session.[A-Za-z0-9]*) ;; *) return 1 ;; esac
    case "$session_name" in *[!A-Za-z0-9.]*) return 1 ;; esac
    [ "$owner_boot" = "$(boot_id)" ] && identity_matches "$owner_pid" "$owner_start" || return 1
    SESSION="$RUN/$session_name"
}
enabled() {
    local value
    IFS= read -r value 2>/dev/null < "$FLAG" && [ "$value" = 1 ]
}
set_enabled() {
    local temp
    temp=$(mktemp "$MODDIR/.enabled.XXXXXX") || return 1
    printf '%s\n' "$1" > "$temp" && mv -f "$temp" "$FLAG" && return 0
    rm -f "$temp"
    return 1
}
module_description() {
    local ksud
    ksud=$(command -v ksud) || ksud=/data/adb/ksud
    [ -x "$ksud" ] || return 0
    export KSU_MODULE=ColorOSTouch
    limited "$ksud" module config set --temp override.description \
        "ColorOS Touch · $1" 8>&- >/dev/null 2>&1 || true
}
# The listener preference lives in the profile so the WebUI can change it without
# reinstalling. Read only the header, and never fork just for a status line.
config_backend() {
    local line= count=0
    if [ -f "$CONFIG" ]; then
        while IFS= read -r line && [ "$count" -lt 2 ]; do
            count=$((count + 1))
            case "$line" in
                backend=*) printf '%s\n' "${line#backend=}"; return ;;
            esac
        done < "$CONFIG"
    fi
    printf 'shell\n'
}
log_message() {
    # Bound the root-only event log. No per-heartbeat logging.
    if [ -f "$LOG" ] && [ "$(wc -c < "$LOG")" -ge 131072 ]; then
        mv -f "$LOG" "$LOG.1"
    fi
    printf '%s %s\n' "$(clock)" "$*" >> "$LOG"
}

. "$MODDIR/profile.sh"
. "$MODDIR/worker.sh"

init_runtime() {
    mkdir -p "$RUN" && chmod 0700 "$RUN" || fail runtime_unavailable
}
lock_control() {
    init_runtime
    lock_acquire control 9
    case $? in 0) ;; 127) fail lock_unavailable ;; *) fail control_busy ;; esac
}

wait_for_service() {
    local tick=0 pid start ready
    while [ "$tick" -lt 112 ]; do
        if [ ! -f "$RUN/stopping" ] && read_owner && [ -r "$SESSION/status" ]; then
            pid= start= ready=
            while IFS='=' read -r key value; do
                case "$key" in pid) pid=$value ;; start) start=$value ;; ready) ready=$value ;; esac
            done < "$SESSION/status"
            if [ "$ready" = 1 ] && identity_matches "$pid" "$start" && ! proc_stopped "$pid" &&
                { [ "$pid" != "${1:-}" ] || [ "$start" != "${2:-}" ]; }; then return 0; fi
        fi
        case "$tick" in 4|16|32|48|64|80|96) start_service ;; esac
        sleep 0.25
        tick=$((tick + 1))
    done
    return 1
}

send_control() {
    [ -p "$SESSION/inbox" ] || return 1
    timeout -k 1 2 "$SH" -c 'printf "@%s\n" "$2" > "$1"' sh "$SESSION/inbox" "$1"
}
request_control() {
    local request id count=0 result
    read_owner || return 1
    request=$(mktemp -d "$SESSION/request.XXXXXX") || return 1
    id=${request##*/}
    if send_control "$1:$id"; then
        while [ "$count" -lt 88 ]; do
            if IFS= read -r result 2>/dev/null < "$request/result"; then
                rm -f "$request/result"
                rmdir "$request" 2>/dev/null || true
                [ "$result" = ok ]
                return
            fi
            [ -d "$request" ] || break
            sleep 0.25
            count=$((count + 1))
        done
    fi
    rm -f "$request/result"
    rmdir "$request" 2>/dev/null || true
    return 1
}

start_service() {
    read_owner && [ ! -f "$RUN/stopping" ] && return 0
    # Detach from the caller's session: a manager that cleans up the boot or
    # control process group must not take the supervisor with it.
    if command -v setsid >/dev/null 2>&1; then
        setsid "$SH" "$MODDIR/service.sh" --supervise 3>&- 5>&- 6>&- 7>&- 8>&- 9>&- </dev/null >/dev/null 2>&1 &
    else
        nohup "$SH" "$MODDIR/service.sh" --supervise 3>&- 5>&- 6>&- 7>&- 8>&- 9>&- </dev/null >/dev/null 2>&1 &
    fi
}

show_status() {
    local is_enabled=0 key value pid start state worker_state preferred
    enabled && is_enabled=1
    printf 'enabled=%s\nexperimental=%s\n' "$is_enabled" "$(rust_capability)"
    if [ "$is_enabled" = 0 ]; then
        printf 'state=disabled\n'
        if read_owner; then printf 'stopping=1\n'; elif [ -f "$RUN/stop.status" ]; then cat "$RUN/stop.status"; fi
        return 0
    fi
    preferred=$(config_backend)
    printf 'preferred_backend=%s\n' "$preferred"
    if ! read_owner; then
        printf 'state=stopped\n'
        [ ! -f "$RUN/boot.error" ] || cat "$RUN/boot.error"
        return 0
    fi
    pid= start= worker_state=
    if [ -f "$SESSION/status" ]; then
        state=$(cat "$SESSION/status")
        while IFS='=' read -r key value; do
            case "$key" in pid) pid=$value ;; start) start=$value ;; state) worker_state=$value ;; esac
        done <<EOF
$state
EOF
    fi
    if identity_matches "$pid" "$start" && ! proc_stopped "$pid"; then
        printf '%s\n' "$state"
    else
        printf 'state=starting\n'
        [ ! -f "$SESSION/supervisor.error" ] || cat "$SESSION/supervisor.error"
    fi
}

rust_check() {
    [ -x "$MODDIR/bin/touch-listener" ] || { printf 'binary_missing\n'; return; }
    # COLOROS_NATIVE_ABI_OK is a test-only hook for the x86_64 emulator harness.
    if [ "${COLOROS_NATIVE_ABI_OK:-0}" != 1 ] && [ "$(getprop ro.product.cpu.abi)" != arm64-v8a ]; then
        printf 'abi_unsupported\n'; return
    fi
    printf 'ok\n'
}
rust_verify() {
    # The ELF header is checked once at worker start; status only needs rust_check.
    local reason hex magic machine
    reason=$(rust_check)
    [ "$reason" = ok ] || { printf '%s\n' "$reason"; return; }
    # Test-only: the device harness stands in a script for the binary to exercise
    # the listener failure path. Release builds never set this.
    if [ "${COLOROS_RUST_SKIP_ELF:-0}" = 1 ]; then
        printf 'ok\n'
        return
    fi
    hex=$(od -An -tx1 -N20 -v "$MODDIR/bin/touch-listener" 2>/dev/null | tr -d ' \n')
    magic=$(printf '%s' "$hex" | cut -c1-8)
    machine=$(printf '%s' "$hex" | cut -c37-40)
    if [ "$magic" != 7f454c46 ]; then
        printf 'elf_invalid\n'
    elif [ "$machine" = b700 ]; then
        printf 'ok\n'
    elif [ "$machine" = 3e00 ] && [ "${COLOROS_NATIVE_ABI_OK:-0}" = 1 ]; then
        # Test-only: the x86_64 emulator harness runs an x86_64 listener.
        printf 'ok\n'
    else
        printf 'elf_invalid\n'
    fi
}
rust_capability() {
    [ "$(rust_check)" = ok ] && printf '1\n' || printf '0\n'
}

retire_session() {
    local file pid start
    for file in "$1/logger" "$1/listener"; do
        if [ -r "$file" ] && IFS=' ' read -r pid start 2>/dev/null < "$file" &&
            identity_matches "$pid" "$start"; then
            kill -KILL "$pid" 2>/dev/null || true
        fi
    done
}

# A crashed supervisor leaves its worker and FIFOs behind. Reclaim them before a
# new worker starts, so two processes never drive the HAL at once.
stop_worker_pid() {
    local pid=$1 start=$2 tick=0
    identity_matches "$pid" "$start" || return 0
    kill -TERM "$pid" 2>/dev/null || true
    kill -CONT "$pid" 2>/dev/null || true
    while identity_matches "$pid" "$start" && [ "$tick" -lt 40 ]; do
        sleep 0.25
        tick=$((tick + 1))
    done
    if identity_matches "$pid" "$start" && ! proc_stopped "$pid"; then
        kill -KILL "$pid" 2>/dev/null || true
        tick=0
        while identity_matches "$pid" "$start" && [ "$tick" -lt 4 ]; do
            sleep 0.25
            tick=$((tick + 1))
        done
    fi
    ! identity_matches "$pid" "$start"
}

takeover_sessions() {
    local dir pid start key value glob=0 dir_boot current_boot result=0
    current_boot=$(boot_id) || return 1
    case $- in *f*) glob=1 ;; esac
    set +f
    for dir in "$RUN"/session.*; do
        [ -d "$dir" ] || continue
        dir_boot=
        IFS= read -r dir_boot 2>/dev/null < "$dir/boot" || dir_boot=
        # Never act on a PID recorded on a different boot.
        if [ -n "$current_boot" ] && [ "$dir_boot" = "$current_boot" ]; then
            pid= start=
            if [ -r "$dir/worker" ]; then
                IFS=' ' read -r pid start < "$dir/worker"
            elif [ -r "$dir/status" ]; then
                # A session from the previous module version has no worker file.
                while IFS='=' read -r key value; do
                    case "$key" in pid) pid=$value ;; start) start=$value ;; esac
                done < "$dir/status"
            fi
            if ! stop_worker_pid "$pid" "$start"; then result=1; continue; fi
            retire_session "$dir"
        fi
        rm -rf "$dir"
    done
    [ "$glob" = 0 ] || set -f
    return "$result"
}

# A FIFO heartbeat does not write to storage. Count time since the last tick
# rather than treating an alive PID (or a stale status snapshot) as healthy.
watch_worker() {
    local beat last=$SECONDS
    while identity_matches "$supervisor_worker" "$supervisor_worker_start"; do
        if proc_stopped "$supervisor_worker" || [ "$((SECONDS - last))" -ge 40 ]; then
            log_message 'error=worker_unresponsive'
            printf 'error=worker_unresponsive\n' > "$SESSION/supervisor.error"
            : > "$SESSION/restart"
            stop_worker_pid "$supervisor_worker" "$supervisor_worker_start" || sleep 5
            continue
        fi
        if IFS= read -r -t 2 -u7 beat && [ "$beat" = "$supervisor_worker:$supervisor_worker_start" ]; then
            last=$SECONDS
        fi
    done
    wait "$supervisor_worker"
}

supervise() {
    init_runtime
    lock_acquire service 8
    case "$?" in
        0) ;;
        127) printf 'error=lock_unavailable\n' > "$RUN/boot.error"; return 1 ;;
        *) return 0 ;;
    esac
    # We own the service lock now: any previous supervisor has finished.
    rm -f "$RUN/stopping"
    trap 'supervisor_cleanup' EXIT
    # Keep the supervisor out of the OOM killer's candidate set. The worker and
    # listener stay reclaimable so a runaway child is killed and restarted.
    printf '%s\n' -1000 > /proc/self/oom_score_adj 2>/dev/null ||
        printf '%s\n' -900 > /proc/self/oom_score_adj 2>/dev/null || true
    rm -f "$RUN/boot.error" "$RUN/stop.status"
    if ! takeover_sessions; then
        printf 'error=worker_unresponsive\n' > "$RUN/boot.error"
        return 1
    fi
    if ! enabled; then
        read_owner || rm -f "$RUN/owner"
        module_description disabled
        return 0
    fi
    SESSION=$(mktemp -d "$RUN/session.XXXXXX") || return 1
    trap 'exit 0' HUP INT TERM
    supervisor_worker=
    printf '%s\n' "$(boot_id)" > "$SESSION/boot" || return 1
    mkfifo "$SESSION/inbox" "$SESSION/heartbeat" || return 1
    exec 7<> "$SESSION/heartbeat"
    printf '%s %s %s %s\n' "$$" "$(proc_start "$$")" "$(boot_id)" "${SESSION##*/}" > "$SESSION/owner"
    mv -f "$SESSION/owner" "$RUN/owner" || return 1
    if ! ensure_profile; then
        printf 'error=config_invalid\n' > "$RUN/boot.error"
        module_description error
        return 1
    fi
    local delay=1 elapsed started result
    while enabled; do
        started=$(clock)
        "$SH" "$MODDIR/service.sh" --worker "$SESSION" 8>&- &
        supervisor_worker=$!
        supervisor_worker_start=$(proc_start "$supervisor_worker")
        watch_worker
        result=$?
        supervisor_worker=
        retire_listener
        rm -f "$SESSION/restart" "$SESSION/worker" "$SESSION/status"
        enabled || break
        if [ "$result" = 75 ]; then
            # A requested restart or handoff is not an error.
            rm -f "$SESSION/supervisor.error"
            delay=1
        else
            printf 'error=worker_exited\n' > "$SESSION/supervisor.error"
            module_description restarting
            elapsed=$(($(clock) - started))
            [ "$elapsed" -lt 30 ] || delay=1
            sleep "$delay" 8>&- &
            supervisor_sleep=$!
            wait "$supervisor_sleep"
            supervisor_sleep=
            [ "$delay" -ge 32 ] || delay=$((delay * 2))
        fi
    done
}

supervisor_cleanup() {
    trap '' HUP INT TERM
    # Keep enable/restart from trusting this tree while it is being torn down.
    [ -z "${SESSION:-}" ] || : > "$RUN/stopping"
    [ -z "${supervisor_sleep:-}" ] || kill "$supervisor_sleep" 2>/dev/null || true
    if [ -n "${supervisor_worker:-}" ]; then
        if ! stop_worker_pid "$supervisor_worker" "${supervisor_worker_start:-}"; then
            # Leave the identity for takeover; it must not start a second writer.
            return 1
        fi
    fi
    if [ -n "${SESSION:-}" ]; then
        local owner_pid owner_start owner_boot
        if IFS=' ' read -r owner_pid owner_start owner_boot 2>/dev/null < "$RUN/owner" &&
            [ "$owner_pid" = "$$" ] && [ "$owner_boot" = "$(boot_id)" ] &&
            identity_matches "$owner_pid" "$owner_start"; then
            rm -f "$RUN/owner"
        fi
        retire_listener
        rm -rf "$SESSION"
    fi
    enabled || module_description disabled
}

restore_if_needed() {
    local needed=$1 result SESSION=$RUN target applied= last_command= error= foreground= global_rate mappings names
    if IFS= read -r result 2>/dev/null < "$RUN/stop.status"; then
        case "$result" in restored=1) return 0 ;; error=restore_failed) needed=1 ;; esac
    fi
    [ "$needed" = 1 ] || return 0
    if load_profile; then
        target=$global_rate
        if apply_target force; then
            printf 'restored=1\n' > "$RUN/stop.status"
            return 0
        fi
    fi
    printf 'error=restore_failed\n' > "$RUN/stop.status"
    return 1
}

case "${1:-}" in
    --supervise) supervise ;;
    --worker) SESSION=$2; worker_main ;;
    --listener) SESSION=$2; listener_main ;;
    --logcat) launch_logcat "$2" ;;
    --classify) classify_event "$2" && printf '@%s\n' "$event" ;;
    --foreground) foreground_snapshot ;;
    --power) screen_snapshot ;;
    --validate) validate_profile "$2" ;;
    config)
        lock_control
        ensure_profile || fail config_invalid
        cat "$CONFIG"
        ;;
    status) show_status ;;
    logs) if [ -f "$LOG" ]; then tail -n 100 "$LOG"; fi ;;
    apps) limited cmd package list packages -3 ;;
    enable)
        lock_control
        ensure_profile || fail config_invalid
        previous_enabled=0
        enabled && previous_enabled=1
        set_enabled 1 || fail enable_failed
        start_service
        # Report a start that never produced a verifiable supervisor instead of
        # leaving the switch on with nothing running. Restore the previous
        # switch state when the wait gave up.
        if ! wait_for_service; then
            set_enabled "$previous_enabled" || true
            if [ "$previous_enabled" = 0 ] && read_owner; then send_control stop || true; fi
            fail enable_failed
        fi
        ;;
    disable)
        lock_control
        was_enabled=0
        if enabled || [ -f "$RUN/restore.pending" ] || read_owner; then
            was_enabled=1
            : > "$RUN/restore.pending" || fail disable_failed
        fi
        set_enabled 0 || fail disable_failed
        if read_owner; then send_control stop || true; fi
        # Holding the service lock proves a supervisor is not still cleaning up.
        tick=0
        while ! lock_acquire service 8; do
            [ "$tick" -lt 64 ] || fail disable_pending
            if read_owner; then
                kill -CONT "$owner_pid" 2>/dev/null || true
                if IFS=' ' read -r disable_pid disable_start 2>/dev/null < "$SESSION/worker" &&
                    identity_matches "$disable_pid" "$disable_start"; then kill -CONT "$disable_pid" 2>/dev/null || true; fi
                if [ "$tick" -ge 20 ]; then kill -TERM "$owner_pid" 2>/dev/null || true; fi
            fi
            sleep 0.25
            tick=$((tick + 1))
        done
        takeover_sessions || fail disable_pending
        rm -f "$RUN/owner" "$RUN/stopping"
        restore_if_needed "$was_enabled" || fail restore_failed
        rm -f "$RUN/restore.pending"
        exit 0
        ;;
    restart)
        lock_control
        enabled || fail disabled
        restart_pid= restart_start=
        if read_owner && IFS=' ' read -r restart_pid restart_start 2>/dev/null < "$SESSION/worker" &&
            identity_matches "$restart_pid" "$restart_start"; then
            : > "$SESSION/restart" || fail restart_failed
            kill -TERM "$restart_pid" 2>/dev/null || true
            kill -CONT "$restart_pid" 2>/dev/null || true
        elif read_owner; then
            kill -TERM "$owner_pid" 2>/dev/null || true
        fi
        wait_for_service "$restart_pid" "$restart_start" || fail restart_failed
        ;;
    diag)
        [ -d "$RUN" ] || { printf 'runtime=missing\n'; exit 0; }
        printf 'edition=%s\n' "$(module_edition)"
        enabled && printf 'enabled=1\n' || printf 'enabled=0\n'
        if read_owner; then
            printf 'supervisor=%s\nsupervisor_start=%s\n' "$owner_pid" "$owner_start"
            printf 'supervisor_oom=%s\n' "$(cat "/proc/$owner_pid/oom_score_adj" 2>/dev/null)"
            printf 'supervisor_fds=%s\n' "$(ls "/proc/$owner_pid/fd" 2>/dev/null | wc -l)"
        else
            printf 'supervisor=missing\n'
        fi
        if [ -n "${SESSION:-}" ] && [ -r "$SESSION/status" ]; then
            diag_pid= diag_start=
            while IFS='=' read -r key value; do
                case "$key" in
                    pid) diag_pid=$value ;;
                    start) diag_start=$value ;;
                    state|backend|fallback) printf 'worker_%s=%s\n' "$key" "$value" ;;
                esac
            done < "$SESSION/status"
            if identity_matches "$diag_pid" "$diag_start"; then
                printf 'worker=alive\n'
                printf 'worker_oom=%s\n' "$(cat "/proc/$diag_pid/oom_score_adj" 2>/dev/null)"
                printf 'worker_fds=%s\n' "$(ls "/proc/$diag_pid/fd" 2>/dev/null | wc -l)"
            else
                printf 'worker=missing\n'
            fi
        fi
        printf 'sessions=%s\n' "$(set +f; ls -d "$RUN"/session.* 2>/dev/null | wc -l)"
        if validate_profile "$CONFIG" >/dev/null 2>&1; then printf 'config=valid\n'; else printf 'config=invalid\n'; fi
        ;;
    save)
        lock_control
        save_profile "${2:-}" || fail config_invalid
        if enabled; then
            if read_owner; then
                request_control reload || fail saved_not_applied
            else
                start_service
                wait_for_service || fail saved_not_applied
            fi
        fi
        ;;
    resync)
        lock_control
        enabled || fail disabled
        if read_owner; then
            request_control resync || fail resync_failed
        else
            start_service
            wait_for_service || fail resync_failed
        fi
        ;;
    ''|boot)
        # KernelSU and Magisk boot hooks can fire before Android's services are ready.
        if enabled; then init_runtime; start_service; else module_description disabled; fi
        ;;
    *) fail invalid_operation ;;
esac
