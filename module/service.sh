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
lock_tool() {
    if command -v flock >/dev/null 2>&1; then
        flock "$@"
    elif [ -x /data/adb/ksu/bin/busybox ]; then
        /data/adb/ksu/bin/busybox flock "$@"
    elif [ -x /data/adb/magisk/busybox ]; then
        /data/adb/magisk/busybox flock "$@"
    else
        return 127
    fi
}
lock_ready() {
    command -v flock >/dev/null 2>&1 && return 0
    [ -x /data/adb/ksu/bin/busybox ] || [ -x /data/adb/magisk/busybox ]
}
# flock when available; otherwise an atomic mkdir lease with the same identity
# checks. A lease left by a dead process is reclaimed under a short-lived
# mutex, and a missing owner is given a grace period instead of being trusted.
lock_owner_alive() {
    local pid start boot
    IFS=' ' read -r pid start boot 2>/dev/null < "$1/owner" || return 1
    [ "$boot" = "$(boot_id)" ] && identity_matches "$pid" "$start"
}
lock_reclaim() {
    local name=$1 dir reclaim age
    dir=$RUN/$name.lock.d
    reclaim=$RUN/$name.reclaim
    if ! mkdir "$reclaim" 2>/dev/null; then
        # Only a reclaimer that died inside the mutex can leave it behind.
        age=$(( $(clock) - $(stat -c %Y "$reclaim" 2>/dev/null || clock) ))
        [ "$age" -ge 30 ] || return 1
        rm -rf "$reclaim"
        mkdir "$reclaim" 2>/dev/null || return 1
    fi
    if lock_owner_alive "$dir"; then
        rmdir "$reclaim" 2>/dev/null || true
        return 1
    fi
    rm -rf "$dir"
    rmdir "$reclaim" 2>/dev/null || true
    return 0
}
lock_acquire() {
    local name=$1 fd=$2 attempt=0 missing=0 start
    if lock_ready; then
        eval "exec $fd> \"\$RUN/$name.lock\""
        eval "lock_tool -n 0 <&$fd"
        return
    fi
    while [ "$attempt" -lt 50 ]; do
        attempt=$((attempt + 1))
        if mkdir "$RUN/$name.lock.d" 2>/dev/null; then
            start=$(proc_start "$$") || return 127
            printf '%s %s %s\n' "$$" "$start" "$(boot_id)" > "$RUN/$name.lock.d/owner" || return 127
            return 0
        fi
        if [ -f "$RUN/$name.lock.d/owner" ]; then
            missing=0
            lock_owner_alive "$RUN/$name.lock.d" && return 1
            lock_reclaim "$name" && continue
            return 1
        fi
        missing=$((missing + 1))
        if [ "$missing" -ge 10 ]; then
            lock_reclaim "$name" && { missing=0; continue; }
            return 1
        fi
        sleep 0.1
    done
    return 1
}
lock_release() {
    local name=$1 dir pid start boot
    lock_ready && return 0
    dir=$RUN/$name.lock.d
    IFS=' ' read -r pid start boot 2>/dev/null < "$dir/owner" || return 0
    if [ "$pid" = "$$" ] && [ "$boot" = "$(boot_id)" ] && identity_matches "$pid" "$start"; then
        rm -rf "$dir"
    fi
}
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
boot_id() { IFS= read -r boot < /proc/sys/kernel/random/boot_id && printf '%s\n' "$boot"; }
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
    lock_acquire control 9 || fail control_busy
    lock_ready || trap 'lock_release control' EXIT
}
wait_for_service() {
    # Wait until a worker is actually alive, not just a supervisor PID. A rapid
    # disable/enable can catch the previous supervisor while it is shutting down,
    # so retry the start after it disappears.
    local tick=0 pid start state
    while [ "$tick" -lt 48 ]; do
        if [ ! -f "$RUN/stopping" ] && read_owner && [ -r "$SESSION/status" ]; then
            pid= start= state=
            while IFS='=' read -r key value; do
                case "$key" in pid) pid=$value ;; start) start=$value ;; state) state=$value ;; esac
            done < "$SESSION/status"
            [ "$state" != stopping ] && identity_matches "$pid" "$start" && return 0
        fi
        case "$tick" in
            4|12|20|28|36|44) start_service ;;
        esac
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
    local attempt=0
    while [ "$attempt" -lt 4 ] && read_owner; do
        if send_control "$1"; then return 0; fi
        attempt=$((attempt + 1))
        sleep 0.1
    done
    return 1
}

start_service() {
    read_owner && [ ! -f "$RUN/stopping" ] && return 0
    # Detach from the caller's session: a manager that cleans up the boot or
    # control process group must not take the supervisor with it.
    if command -v setsid >/dev/null 2>&1; then
        setsid "$SH" "$MODDIR/service.sh" --supervise 3>&- 9>&- </dev/null >/dev/null 2>&1 &
    else
        nohup "$SH" "$MODDIR/service.sh" --supervise 3>&- 9>&- </dev/null >/dev/null 2>&1 &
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
    if identity_matches "$pid" "$start"; then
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
takeover_sessions() {
    local dir pid start key value tick glob=0 dir_boot current_boot
    current_boot=$(boot_id)
    case $- in *f*) glob=1 ;; esac
    set +f
    for dir in "$RUN"/session.*; do
        [ -d "$dir" ] || continue
        dir_boot=
        IFS= read -r dir_boot 2>/dev/null < "$dir/boot" || dir_boot=
        # Anything created before this boot is dead by definition. Remove it
        # without trusting boot-relative start times against new PIDs.
        if [ -n "$current_boot" ] && [ -n "$dir_boot" ] && [ "$dir_boot" != "$current_boot" ]; then
            rm -rf "$dir"
            continue
        fi
        pid= start=
        if [ -r "$dir/status" ]; then
            while IFS='=' read -r key value; do
                case "$key" in pid) pid=$value ;; start) start=$value ;; esac
            done < "$dir/status"
        fi
        if identity_matches "$pid" "$start"; then
            kill -TERM "$pid" 2>/dev/null || true
            tick=0
            while [ "$tick" -lt 20 ] && identity_matches "$pid" "$start"; do
                sleep 0.1
                tick=$((tick + 1))
            done
            if identity_matches "$pid" "$start"; then kill -KILL "$pid" 2>/dev/null || true; fi
        fi
        retire_session "$dir"
        rm -rf "$dir"
    done
    [ "$glob" = 0 ] || set -f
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
    takeover_sessions
    if ! enabled; then
        read_owner || rm -f "$RUN/owner"
        module_description disabled
        return 0
    fi
    SESSION=$(mktemp -d "$RUN/session.XXXXXX") || return 1
    trap 'exit 0' HUP INT TERM
    supervisor_worker=
    printf '%s\n' "$(boot_id)" > "$SESSION/boot" || return 1
    mkfifo "$SESSION/inbox" || return 1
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
        wait "$supervisor_worker"
        result=$?
        supervisor_worker=
        retire_listener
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
        kill -TERM "$supervisor_worker" 2>/dev/null || true
        for tick in 1 2 3 4 5 6 7 8; do
            proc_start "$supervisor_worker" >/dev/null || break
            sleep 1
        done
        if proc_start "$supervisor_worker" >/dev/null; then kill -KILL "$supervisor_worker" 2>/dev/null || true; fi
    fi
    if [ -n "${SESSION:-}" ]; then
        local owner_pid owner_start owner_boot
        if IFS=' ' read -r owner_pid owner_start owner_boot 2>/dev/null < "$RUN/owner" &&
            [ "$owner_pid" = "$$" ] && [ "$owner_boot" = "$(boot_id)" ] &&
            identity_matches "$owner_pid" "$owner_start"; then
            rm -f "$RUN/owner"
        fi
        retire_listener
        rm -f "$SESSION/inbox" "$SESSION/status" "$SESSION/status.tmp" \
            "$SESSION/supervisor.error" "$SESSION/owner" "$SESSION/raw" "$SESSION/boot"
        rmdir "$SESSION" 2>/dev/null || true
    fi
    lock_release service
    enabled || module_description disabled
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
            fail enable_failed
        fi
        ;;
    disable)
        lock_control
        set_enabled 0 || fail disable_failed
        # An orphan worker notices the flag within one probe cycle. If a
        # supervisor is reachable, stop it through the inbox first.
        if read_owner; then
            if ! send_control stop; then
                identity_matches "$owner_pid" "$owner_start" && kill -TERM "$owner_pid" 2>/dev/null || true
            fi
        else
            log_message "error=disable_owner_missing"
        fi
        # A SIGSTOPped worker cannot see the flag or @stop. Resume what we can,
        # bound the wait, and report failure instead of claiming success while
        # the tree is still alive.
        tick=0
        while [ "$tick" -lt 60 ] && read_owner; do
            kill -CONT "$owner_pid" 2>/dev/null || true
            disable_pid= disable_start=
            if [ -r "$SESSION/status" ]; then
                while IFS='=' read -r key value; do
                    case "$key" in pid) disable_pid=$value ;; start) disable_start=$value ;; esac
                done < "$SESSION/status"
                identity_matches "$disable_pid" "$disable_start" && kill -CONT "$disable_pid" 2>/dev/null || true
            fi
            [ "$tick" -lt 20 ] || kill -TERM "$owner_pid" 2>/dev/null || true
            sleep 0.25
            tick=$((tick + 1))
        done
        read_owner && fail disable_pending
        ;;
    restart)
        lock_control
        enabled || fail disabled
        restart_pid= restart_start=
        if read_owner && [ -r "$SESSION/status" ]; then
            while IFS='=' read -r key value; do
                case "$key" in pid) restart_pid=$value ;; start) restart_start=$value ;; esac
            done < "$SESSION/status"
        fi
        if identity_matches "$restart_pid" "$restart_start"; then
            : > "$SESSION/restart"
            kill -TERM "$restart_pid" 2>/dev/null || true
            tick=0
            while [ "$tick" -lt 32 ]; do
                sleep 0.25
                tick=$((tick + 1))
                [ -r "$SESSION/status" ] || continue
                restart_new= restart_new_start=
                while IFS='=' read -r key value; do
                    case "$key" in pid) restart_new=$value ;; start) restart_new_start=$value ;; esac
                done < "$SESSION/status"
                if identity_matches "$restart_new" "$restart_new_start" &&
                    [ "$restart_new" != "$restart_pid" ]; then
                    exit 0
                fi
            done
            fail restart_failed
        fi
        # No verifiable worker: replace the whole tree.
        restart_owner= restart_owner_start=
        if read_owner; then
            restart_owner=$owner_pid
            restart_owner_start=$owner_start
            kill -TERM "$restart_owner" 2>/dev/null || true
            tick=0
            # Cleanup can block on a slow HAL restore; wait for this exact
            # supervisor, not just for any owner file to disappear.
            while identity_matches "$restart_owner" "$restart_owner_start" && [ "$tick" -lt 150 ]; do
                sleep 0.1
                tick=$((tick + 1))
            done
        fi
        start_service
        wait_for_service || fail restart_failed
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
        if enabled; then request_control reload || start_service; fi
        ;;
    resync)
        lock_control
        enabled || fail disabled
        request_control resync || { start_service; }
        ;;
    ''|boot)
        # KernelSU and Magisk boot hooks can fire before Android's services are ready.
        if enabled; then init_runtime; start_service; else module_description disabled; fi
        ;;
    *) fail invalid_operation ;;
esac
