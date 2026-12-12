# Android probes, event normalization and worker policy.
foreground_snapshot() {
    local activities windows package
    activities=$(limited dumpsys activity activities 2>/dev/null) || activities=
    windows=
    package=$(printf '%s\n' "$activities" | LC_ALL=C awk '
        function component(line, value) {
            if (!match(line, /[A-Za-z0-9_]+(\.[A-Za-z0-9_]+)+\/[A-Za-z0-9_.$]+/)) return ""
            value=substr(line,RSTART,RLENGTH); sub(/\/.*/,"",value); return value
        }
        /Display #[0-9]+/ { display=$0; sub(/^.*Display #/,"",display); sub(/[^0-9].*$/,"",display) }
        /mTopFocusedDisplayId=[0-9]+/ { focused=$0; sub(/^.*mTopFocusedDisplayId=/,"",focused); sub(/[^0-9].*$/,"",focused) }
        /topResumedActivity[:=]/ { pkg=component($0); if (pkg!="") { top[display]=pkg; if (++count==1) only=pkg } }
        END { if (focused!="" && top[focused]!="") print top[focused]; else if (count==1) print only }
    ')
    if ! valid_package "$package"; then
        windows=$(limited dumpsys window displays 2>/dev/null) || return 1
        package=$(printf '%s\n' "$windows" | LC_ALL=C awk '
            /mCurrentFocus=|mFocusedApp=/ {
                if (!match($0, /[A-Za-z0-9_]+(\.[A-Za-z0-9_]+)+\/[A-Za-z0-9_.$]+/)) next
                pkg=substr($0,RSTART,RLENGTH); sub(/\/.*/,"",pkg)
                if (/mCurrentFocus=/ && !(pkg in focus)) { focus[pkg]=1; current=pkg; n++ }
                if (/mFocusedApp=/ && !(pkg in app)) { app[pkg]=1; fallback=pkg; m++ }
            }
            END { if (n==1) print current; else if (n==0 && m==1) print fallback }
        ')
    fi
    valid_package "$package" && printf '%s\n' "$package"
}

screen_snapshot() {
    local power
    power=$(limited dumpsys power 2>/dev/null) || return 1
    printf '%s\n' "$power" | LC_ALL=C awk '
        /^[[:space:]]*mWakefulness=(Awake|Dreaming|Asleep|Dozing)[[:space:]]*$/ {
            print ($0 ~ /=(Awake|Dreaming)/ ? "awake" : "asleep"); found=1; exit
        }
        END { if (!found) exit 1 }
    '
}

keyguard_snapshot() {
    local policy
    policy=$(limited dumpsys window policy 2>/dev/null) || return 1
    printf '%s\n' "$policy" | LC_ALL=C awk '
        /^[[:space:]]*KeyguardServiceDelegate[[:space:]]*:?$/ { delegate_line=NR+1; next }
        NR==delegate_line && /^[[:space:]]*showing=(true|false)[[:space:]]*$/ {
            v=($0 ~ /showing=true/ ? "locked" : "unlocked")
            if (delegate && delegate!=v) conflict=1
            delegate=v
        }
        /^[[:space:]]*mKeyguardShowing=(true|false)[[:space:]]*$/ {
            if ($0 ~ /mKeyguardShowing=true/) explicit="locked"; else explicit="unlocked"
        }
        END {
            if (conflict || (!delegate && !explicit)) exit 1
            print (delegate ? delegate : explicit)
        }
    '
}

classify_event() {
    local tag fields component package number suffix
    case "$1" in *' I '*) suffix=${1#* I } ;; *) return 1 ;; esac
    tag=${suffix%%:*}
    tag=${tag%% *}
    fields=${suffix#*: }
    case "$tag" in
        screen_toggled)
            case "$fields" in 0|'[0]') event=screen:asleep ;; 1|'[1]') event=screen:awake ;; *) return 1 ;; esac
            ;;
        power_screen_state)
            case "$fields" in '[0,'*']') event=screen:asleep ;; '[1,'*']') event=screen:awake ;; *) return 1 ;; esac
            ;;
        wm_set_keyguard_shown) event=keyguard ;;
        wm_resume_activity|am_resume_activity|wm_restart_activity|am_restart_activity|wm_relaunch_resume_activity|am_relaunch_resume_activity)
            # Focus/task/lifecycle hints do not identify the top focused window.
            event=focus
            ;;
        wm_focused_root_task|wm_focused_stack|wm_task_moved) event=conflict ;;
        wm_set_resumed_activity|am_set_resumed_activity)
            event=focus
            case "$fields" in \[*\]) ;; *) return 0 ;; esac
            fields=${fields#\[}
            number=${fields%%,*}
            case "$number" in ''|*[!0-9]*) return 0 ;; esac
            fields=${fields#*,}
            component=${fields%%,*}
            component=${component# }
            package=${component%%/*}
            [ "$component" != "$fields" ] && [ "$component" != "$package" ] && valid_package "$package" && event="app:$package"
            ;;
        *) return 1 ;;
    esac
    return 0
}

launch_logcat() {
    # Exec retains the identity written here, allowing cleanup even if a reader crashes.
    local session=$1
    printf '%s %s\n' "$$" "$(proc_start "$$")" > "$session/logger.tmp"
    mv -f "$session/logger.tmp" "$session/logger" || exit 1
    # One initial entry is replayed by logcat; the readers discard it by epoch cutoff.
    exec logcat -b events -v epoch -s -T 1 \
        wm_set_resumed_activity:I am_set_resumed_activity:I \
        wm_resume_activity:I am_resume_activity:I wm_restart_activity:I am_restart_activity:I \
        wm_relaunch_resume_activity:I am_relaunch_resume_activity:I wm_focused_root_task:I \
        wm_focused_stack:I wm_task_moved:I wm_set_keyguard_shown:I screen_toggled:I power_screen_state:I 2>/dev/null
}

retire_listener() {
    local pid start grace=0
    if IFS=' ' read -r pid start 2>/dev/null < "$SESSION/logger" && identity_matches "$pid" "$start"; then
        kill -KILL "$pid" 2>/dev/null || true
    fi
    if IFS=' ' read -r pid start 2>/dev/null < "$SESSION/listener" && identity_matches "$pid" "$start"; then
        kill -TERM "$pid" 2>/dev/null || true
        kill -CONT "$pid" 2>/dev/null || true
        while identity_matches "$pid" "$start" && [ "$grace" -lt 5 ]; do
            sleep 0.1
            grace=$((grace + 1))
        done
        if identity_matches "$pid" "$start"; then kill -KILL "$pid" 2>/dev/null || true; fi
    fi
    rm -f "$SESSION/logger" "$SESSION/logger.tmp" "$SESSION/listener" "$SESSION/listener.tmp" "$SESSION/raw"
}

record_listener() {
    printf '%s %s\n' "$$" "$(proc_start "$$")" > "$SESSION/listener.tmp" &&
        mv -f "$SESSION/listener.tmp" "$SESSION/listener"
}

stop_listener() {
    retire_listener
    # The direct PID covers a child stopped before it could record its identity.
    if identity_matches "${listener_pid:-}" "${listener_start:-}"; then
        kill -KILL "$listener_pid" 2>/dev/null || true
    fi
    # The shell reaps async children; do not wait on one from the event loop.
    listener_pid= listener_start=
    listening=0
    stream_ready=0
    reader_announced=0
}

emit_listener() { printf '%s%s\n' "${COLOROS_EVENT_PREFIX:-}" "$1"; }

listener_main() {
    record_listener || return 1
    if [ "${LISTENER_IMPL:-shell}" = rust ]; then
        # Exec preserves the PID, so the watchdog sees a stopped native reader.
        exec "$MODDIR/bin/touch-listener" "$SH" "$MODDIR/service.sh" "$SESSION"
    fi
    shell_listener
    emit_listener '@lost'
}

shell_listener() {
    local cutoff line stamp second fraction pending= started=0 remaining timeout uptime dropped= stamp_ms
    cutoff=$(date +%s%3N 2>/dev/null)
    case "$cutoff" in ''|*[!0-9]*) cutoff="$(clock)999" ;; esac
    rm -f "$SESSION/raw"
    mkfifo "$SESSION/raw" || return 1
    "$SH" "$MODDIR/service.sh" --logcat "$SESSION" > "$SESSION/raw" &
    local logger=$!
    trap 'kill -KILL "$logger" 2>/dev/null || true; exit 0' TERM HUP INT
    exec 4< "$SESSION/raw"
    emit_listener '@ready'
    while :; do
        if [ -n "$pending" ]; then
            monotonic_cs
            remaining=$((started + 20 - uptime))
            timeout=$((remaining + 100))
            if [ "$remaining" -le 0 ] || ! IFS= read -r -t "0.${timeout#1}" -u4 line; then
                emit_listener "@$pending"
                pending=
                kill -0 "$logger" 2>/dev/null || break
                continue
            fi
        else
            IFS= read -r -u4 line || break
        fi
        # logcat -v epoch pads the epoch timestamp with leading blanks.
        line=${line#"${line%%[![:blank:]]*}"}
        stamp=${line%% *}
        second=${stamp%%.*}; fraction=${stamp#*.}
        [ "$stamp" != "$second" ] || continue
        case "$second:$fraction" in :*|*:|*[!0-9:]*) continue ;; esac
        fraction="${fraction}000"
        fraction=${fraction%${fraction#???}}
        fraction=${fraction#"${fraction%%[!0]*}"}
        [ -n "$fraction" ] || fraction=0
        stamp_ms=$((second * 1000 + fraction))
        if [ "$stamp_ms" -le "$cutoff" ]; then
            # One old line is the -T 1 replay. Two increasing lines that are
            # still far behind mean the wall clock moved backwards.
            if [ -n "$dropped" ] && [ "$stamp_ms" -ge "$dropped" ] &&
                [ "$((stamp_ms + 5000))" -lt "$cutoff" ]; then
                cutoff=$((stamp_ms - 1000))
                dropped=
            else
                if [ -z "$dropped" ] || [ "$stamp_ms" -gt "$dropped" ]; then dropped=$stamp_ms; fi
                continue
            fi
        fi
        dropped=
        classify_event "$line" || continue
        if [ -z "$pending" ]; then monotonic_cs; started=$uptime; fi
        case "$event" in
            screen:*|keyguard)
                pending=
                emit_listener "@$event"
                ;;
            app:*)
                case "$pending" in
                    ''|app:*) [ -z "$pending" ] || [ "$pending" = "$event" ] || event=conflict ;;
                    conflict) event=conflict ;;
                esac
                pending=$event
                ;;
            focus) [ -n "$pending" ] || pending=focus ;;
            conflict) pending=conflict ;;
        esac
    done
    wait "$logger" 2>/dev/null || true
    return 1
}

monotonic_cs() {
    local raw seconds fraction
    IFS=' ' read -r raw ignored < /proc/uptime || raw=0.00
    seconds=${raw%%.*}; fraction=${raw#*.}
    uptime=$((seconds * 100 + 1$fraction - 100))
}

start_listener() {
    local selected=$1
    retire_listener
    listener_generation=$((listener_generation + 1))
    LISTENER_IMPL=$selected COLOROS_EVENT_PREFIX="L$$.$worker_start.$listener_generation " \
        "$SH" "$MODDIR/service.sh" --listener "$SESSION" 3>&- 7>&- > "$SESSION/inbox" &
    listener_pid=$!
    listener_start=$(proc_start "$listener_pid")
    listening=1
    stream_ready=0
    reader_announced=0
    native_error=
    listener_started=$SECONDS
    next_probe=$((SECONDS + 5))
    seen_awake=0
    seen_asleep=0
}

worker_ready() {
    [ "$stream_ready" = 1 ] && [ "$screen" != unknown ] && [ -n "$applied" ] &&
        [ "$applied" = "$target" ] && [ "${stopping:-0}" = 0 ]
}

worker_publish() {
    local signature old_state ready=0
    worker_ready && ready=1
    if [ -n "$error$backend_error$stream_error" ]; then state=degraded
    elif [ "$screen" = asleep ]; then state=paused
    elif [ "$stream_ready" = 1 ]; then state=running
    else state=starting
    fi
    [ "${stopping:-0}" = 0 ] || state=stopping
    lookup "$names" "$foreground"
    # Keep volatile values (timestamps, counters) out of this signature. It gates
    # every status-file write, so a volatile field would turn it into a disk write
    # per event. Only change-derived fields belong here.
    signature="pid=$$
start=$worker_start
state=$state
ready=$ready
screen=$screen
keyguard=$keyguard
foreground_package=$foreground
foreground_name=$found
target=$target
rate=$applied
global=$global_rate
backend=$backend
fallback=$fallback
supervisor=$supervisor_state
mode=$mode
error=${error:-$stream_error}
backend_error=$backend_error"
    if [ "$signature" != "$last_signature" ]; then
        printf '%s\nupdated=%s\n' "$signature" "$(clock)" > "$SESSION/status.tmp" && \
            mv -f "$SESSION/status.tmp" "$SESSION/status" && last_signature=$signature
    fi
    case "$state" in paused) old_state=running ;; *) old_state=$state ;; esac
    if [ "$last_description" != "$old_state" ]; then
        last_description=$old_state
        module_description "$old_state"
    fi
}

run_hal() (
    # Hold this lock through the timeout and HAL process if a worker is killed.
    lock_wait hal 6 55 && limited "$@"
)

apply_target() {
    local command
    lookup "$mappings" "$target"
    command=$found
    [ -n "$command" ] || { error=rate_mapping_invalid; return 1; }
    if [ "${1:-}" != force ] && [ "$command" = "$last_command" ]; then
        applied=$target
        return 0
    fi
    set -- $command
    # Only validated touchHidlTest argument vectors reach this command.
    if run_hal "$@" >/dev/null 2>&1; then
        last_command=$command
        applied=$target
        case "$error" in apply_failed|rate_mapping_invalid) error= ;; esac
        lookup "$names" "$foreground"
        log_message "rate=$applied foreground=${foreground:--}${found:+ name=$found}"
        return 0
    fi
    # A nonzero return does not prove the HAL left the hardware unchanged.
    last_command=
    applied=
    error=apply_failed
    log_message "error=apply_failed target=$target"
    return 1
}

set_foreground() {
    local previous_mode=$mode cadence=60
    foreground=$1
    if valid_package "$foreground"; then
        lookup "$rules" "$foreground"
        target=${found:-$global_rate}
        [ "$error" != foreground_unknown ] && [ "$error" != apply_failed ] || error=
        apply_target || true
    else
        target=$global_rate
        if [ -n "$global_rate" ]; then apply_target || true; fi
        case "$error" in ''|foreground_unknown) error=foreground_unknown ;; esac
    fi
    mode=events
    if [ "$fallback_enabled" = 1 ] && [ -n "$foreground" ]; then
        case "$fallback_apps" in
            *" $foreground "*) mode=watchlist; cadence=$interval ;;
        esac
    fi
    if [ "$stream_ready" = 0 ]; then
        mode=recovery
        cadence=15
    fi
    if [ "$next_focus" = 0 ] || [ "$mode" != "$previous_mode" ]; then next_focus=$((SECONDS + cadence)); fi
}

sync_foreground() {
    local package
    next_focus=0
    keyguard=$(keyguard_snapshot) || keyguard=unknown
    case "$keyguard" in
        unlocked)
            [ "$error" != keyguard_unknown ] || error=
            package=$(foreground_snapshot) || package=
            set_foreground "$package"
            ;;
        *)
            [ "$error" != foreground_unknown ] || error=
            [ "$error" != keyguard_unknown ] || error=
            foreground= target=$global_rate mode=events
            if apply_target && [ "$keyguard" = unknown ]; then error=keyguard_unknown; fi
            if [ "$keyguard" = locked ]; then next_focus=$((SECONDS + 60)); else next_focus=$((SECONDS + 15)); fi
            ;;
    esac
    monotonic_cs; last_confirm_cs=$uptime
    confirm_pending=0
}

# One trailing check per burst corrects transitional focus events without
# turning every log line into a dumpsys call.
schedule_confirm() {
    [ "$confirm_pending" = 0 ] || return 0
    confirm_pending=1
    monotonic_cs; confirm_start_cs=$uptime
    if [ "$screen" != asleep ] &&
        { [ "$next_focus" = 0 ] || [ "$next_focus" -gt "$((SECONDS + 1))" ]; }; then
        next_focus=$((SECONDS + 1))
    fi
}

request_foreground() {
    local now
    monotonic_cs
    now=$uptime
    if [ "$last_confirm_cs" = 0 ] ||
        [ "$((now - last_confirm_cs))" -ge "$confirm_gap_cs" ]; then
        sync_foreground
    else
        schedule_confirm
    fi
}

set_screen() {
    local previous=$screen
    screen=$1
    case "$screen" in
        asleep)
            mode=paused
            keyguard=unknown
            next_focus=0
            confirm_pending=0
            foreground=
            target=$global_rate
            # Always push the global rate: a previous worker may have left an
            # app rate behind and this process cannot read the HAL state.
            apply_target || true
            ;;
        awake)
            if [ "$previous" != "$screen" ] || [ "${2:-}" = force ]; then sync_foreground; fi
            ;;
        unknown)
            mode=recovery next_focus=0 confirm_pending=0 keyguard=unknown foreground= target=$global_rate
            apply_target || true
            ;;
    esac
}

sync_screen() {
    local power
    if power=$(screen_snapshot); then
        [ "$error" != power_unknown ] || error=
        set_screen "$power" "${1:-}"
        next_power=$((SECONDS + 60))
    else
        if [ "$screen" != asleep ]; then set_screen unknown; fi
        if [ "$error" != apply_failed ]; then error=power_unknown; fi
        next_power=$((SECONDS + 15))
    fi
}

finish_worker() {
    trap '' HUP INT TERM
    # A handoff or a restart keeps the current rate; only a real stop restores
    # the global rate, otherwise the HAL would flicker between two values.
    if [ "${stopping:-0}" = 0 ] && [ "${handoff:-0}" = 0 ]; then
        stopping=1
        target=$global_rate
        foreground=
        if apply_target force; then
            printf 'restored=1\n' > "$RUN/stop.status"
        else
            log_message error=restore_failed
            printf 'error=restore_failed\n' > "$RUN/stop.status"
        fi
    fi
    worker_publish
    stop_listener
    rm -f "$SESSION/restart"
}

on_worker_signal() {
    if enabled && [ -f "$SESSION/restart" ]; then
        handoff=1
        # Never leave the marker behind: a later stop must restore the rate.
        rm -f "$SESSION/restart"
    fi
    # A supervisor that is already gone means this is a handoff too. Restoring
    # the global rate here would make the HAL flicker before the new worker
    # re-applies the app rate.
    if enabled && [ "$handoff" = 0 ] && [ "$(owner_session_state)" != alive ]; then
        handoff=1
    fi
    finish_worker
    exit 75
}

# The supervisor identity this worker was started with. "replaced" means a new
# supervisor is already running and this worker must hand over.
owner_session_state() {
    local pid start boot name
    IFS=' ' read -r pid start boot name 2>/dev/null < "$RUN/owner" || { printf 'missing\n'; return; }
    if [ "$boot" != "$(boot_id)" ] || ! identity_matches "$pid" "$start"; then
        printf 'missing\n'
    elif [ "$name" = "${SESSION##*/}" ]; then
        if proc_stopped "$pid" && identity_matches "$pid" "$start"; then
            kill -CONT "$pid" 2>/dev/null || true
        fi
        printf 'alive\n'
    else
        printf 'replaced\n'
    fi
}

switch_to_rust() {
    local reason
    if [ "$backend" = rust ] && [ "$fallback" = 0 ]; then return 0; fi
    reason=$(rust_verify)
    if [ "$reason" != ok ]; then
        fallback=1
        backend_error=rust_$reason
        rust_retry_at=$((SECONDS + 1800))
        if [ "$backend" != shell ]; then
            backend=shell
            stop_listener
            start_listener shell
        fi
        worker_publish
        return 1
    fi
    fallback=0
    backend_error=
    rust_retry_at=0
    rust_failures=0
    rust_down_since=0
    rust_ever_ready=0
    backend=rust
    stop_listener
    start_listener rust
    worker_publish
}

# Applies the saved listener preference. A profile save is enough to switch:
# both listeners ship in the same package, so no reinstall is involved.
apply_backend_preference() {
    if [ "$preferred" = shell ]; then
        fallback=0
        rust_retry_at=0
        rust_failures=0
        rust_down_since=0
        backend_error=
        if [ "$backend" != shell ]; then
            backend=shell
            stop_listener
            start_listener shell
        fi
        worker_publish
        return 0
    fi
    switch_to_rust
}

configure_initial_backend() {
    local rust_reason
    preferred=$configured_backend
    backend=$preferred
    if [ "$backend" = rust ]; then
        rust_reason=$(rust_verify)
        case "$rust_reason" in
            ok) ;;
            *)
                # Keep the event source alive instead of retrying a listener
                # that cannot load: Rust is an optimisation, Shell is the floor.
                backend=shell
                fallback=1
                backend_error=rust_$rust_reason
                rust_retry_at=$((SECONDS + 1800))
                log_message "error=backend_fallback reason=$rust_reason"
                ;;
        esac
    fi
}

logger_healthy() {
    local pid start
    IFS=' ' read -r pid start 2>/dev/null < "$SESSION/logger" &&
        identity_matches "$pid" "$start" && ! proc_stopped "$pid"
}

accept_worker_record() {
    local prefix="L$$.$worker_start.$listener_generation "
    case "$record" in
        "$prefix"*) record=${record#"$prefix"}; return 0 ;;
        @stop|@reload:request.*|@resync:request.*) return 0 ;;
        *) return 1 ;;
    esac
}

worker_main() {
    local state screen=unknown keyguard=unknown foreground= target= applied= last_command= error= backend_error= stream_error=
    local worker_start last_signature= last_description= listener_pid= listener_start= listener_generation=0 listening=0 stream_ready=0
    local backend preferred record wait_for deadline next_probe next_power next_focus next_retry
    local reader_announced listener_started control result request pending_request= rust_ever_ready=0
    local seen_awake seen_asleep retry_delay=1 stopping=0 rust_failures=0 screen_hint confirmed native_error=
    local confirm_pending=0 last_confirm_cs=0 confirm_start_cs=0 confirm_gap_cs previous_foreground=
    local confirm_after_app supervisor_state=alive next_supervisor=0 next_handoff=0 handoff=0 tick=0
    local fallback=0 rust_retry_at=0 rust_down_since=0
    confirm_gap_cs=${TOUCH_CONFIRM_GAP_MS:-500}
    case "$confirm_gap_cs" in ''|*[!0-9]*) confirm_gap_cs=500 ;; esac
    confirm_gap_cs=$((confirm_gap_cs / 10))
    confirm_after_app=${TOUCH_CONFIRM_AFTER_APP:-1}
    case "$confirm_after_app" in 0|1) ;; *) confirm_after_app=1 ;; esac
    worker_start=$(proc_start "$$") || return 1
    printf '%s %s\n' "$$" "$worker_start" > "$SESSION/worker.tmp" &&
        mv -f "$SESSION/worker.tmp" "$SESSION/worker" || return 1
    # The supervisor runs at -1000 so it can rebuild a lost worker. This process
    # and its listener stay reclaimable: a runaway child is killed and restarted.
    printf '%s\n' 0 > /proc/self/oom_score_adj 2>/dev/null || true
    if ! load_profile; then
        if ensure_profile && load_profile; then
            log_message "error=config_recovered"
        else
            log_message error=config_invalid
            return 1
        fi
    fi
    configure_initial_backend
    exec 3<> "$SESSION/inbox"
    trap 'on_worker_signal' HUP INT TERM
    mode=recovery
    next_retry=0
    start_listener "$backend"
    next_power=0
    next_focus=0
    worker_publish
    while :; do
        # A stop must win over a handoff, so this check comes first.
        enabled || break
        if [ "$next_supervisor" -le "$SECONDS" ]; then
            supervisor_state=$(owner_session_state)
            case "$supervisor_state" in
                alive) printf '%s:%s\n' "$$" "$worker_start" >&7 || return 1 ;;
                replaced)
                    handoff=1
                    finish_worker
                    return 75
                    ;;
                missing)
                    if [ "$next_handoff" -le "$SECONDS" ]; then
                        start_service
                        tick=0
                        while [ "$tick" -lt 12 ]; do
                            supervisor_state=$(owner_session_state)
                            case "$supervisor_state" in alive|replaced) break ;; esac
                            sleep 0.25
                            tick=$((tick + 1))
                        done
                        if [ "$supervisor_state" != missing ]; then
                            handoff=1
                            finish_worker
                            return 75
                        fi
                        next_handoff=$((SECONDS + 60))
                        log_message "error=handoff_failed"
                        worker_publish
                    fi
                    ;;
            esac
            next_supervisor=$((SECONDS + 5))
        fi
        if [ "$fallback" = 1 ] && [ "$rust_retry_at" -gt 0 ] && [ "$SECONDS" -ge "$rust_retry_at" ]; then
            switch_to_rust
        fi
        if [ "$listening" = 1 ] && [ "$next_probe" -le "$SECONDS" ]; then
            if ! identity_matches "$listener_pid" "$listener_start" || proc_stopped "$listener_pid" ||
                { [ "$stream_ready" = 1 ] && ! logger_healthy; } ||
                { [ "$stream_ready" = 0 ] && [ "$((SECONDS - listener_started))" -ge 5 ] &&
                    { [ "$reader_announced" = 0 ] || ! logger_healthy; }; }; then
                stop_listener
                stream_error=event_stream_lost
                log_message "error=$stream_error backend=$backend${native_error:+ native_error=$native_error}"
                if [ "$backend" = rust ]; then
                    rust_failures=$((rust_failures + 1))
                    [ "$rust_down_since" -gt 0 ] || rust_down_since=$SECONDS
                    if [ "$rust_failures" -ge 3 ] &&
                        { [ "$rust_ever_ready" = 0 ] || [ "$((SECONDS - rust_down_since))" -ge 60 ]; }; then
                        fallback=1
                        backend=shell
                        backend_error=rust_failed
                        rust_retry_at=$((SECONDS + 1800))
                        log_message "error=backend_fallback reason=rust_failed failures=$rust_failures"
                    elif [ "$rust_failures" -ge 2 ]; then backend_error=rust_unstable
                    else backend_error=rust_start_failed; fi
                fi
                [ "$((SECONDS - listener_started))" -lt 30 ] || retry_delay=1
                next_retry=$((SECONDS + retry_delay))
                if [ "$backend_error" = rust_failed ] && [ "$fallback" = 1 ]; then next_retry=$SECONDS; fi
                [ "$retry_delay" -ge 8 ] || retry_delay=$((retry_delay * 2))
                if [ "$screen" != unknown ]; then sync_screen force; fi
                worker_publish
            elif [ "$stream_ready" = 0 ] && [ "$reader_announced" = 1 ] && logger_healthy; then
                stream_ready=1
                stream_error=
                if [ "$backend" = rust ]; then rust_ever_ready=1; fi
                if [ "$fallback" = 0 ]; then
                    case "$backend_error" in rust_start_failed|rust_unstable|rust_failed) backend_error= ;; esac
                fi
                sync_screen force
                worker_publish
            elif [ "$stream_ready" = 1 ] && [ "$((SECONDS - listener_started))" -ge 60 ]; then
                rust_failures=0 rust_down_since=0 retry_delay=1
            fi
            next_probe=$((SECONDS + 5))
            if [ "$stream_ready" = 0 ] && [ "$listening" = 1 ]; then next_probe=$((listener_started + 5)); fi
        fi
        if [ "$listening" = 0 ] && [ "$SECONDS" -ge "$next_retry" ]; then start_listener "$backend"; fi
        if [ "$next_power" -gt 0 ] && [ "$SECONDS" -ge "$next_power" ]; then
            [ "$error" != power_unknown ] || error=
            sync_screen
            worker_publish
        fi
        if [ "$next_focus" -gt 0 ] && [ "$SECONDS" -ge "$next_focus" ]; then
            if [ "$confirm_pending" = 1 ]; then
                monotonic_cs
                if [ "$((uptime - confirm_start_cs))" -lt "$confirm_gap_cs" ]; then
                    next_focus=$((SECONDS + 1))
                    continue
                fi
            fi
            sync_foreground
            worker_publish
        fi
        if [ -n "$pending_request" ]; then
            if [ ! -d "$pending_request" ]; then
                pending_request=
            elif worker_ready; then
                worker_publish
                printf 'ok\n' 2>/dev/null > "$pending_request/result" || true
                pending_request=
            fi
        fi
        # Keep the low-frequency power poll even when the listener PID is healthy.
        wait_for=0
        for deadline in "$next_power" "$next_focus" "$next_supervisor"; do
            if [ "$deadline" -gt 0 ] && { [ "$wait_for" = 0 ] || [ "$deadline" -lt "$wait_for" ]; }; then wait_for=$deadline; fi
        done
        if [ "$listening" = 0 ] && { [ "$wait_for" = 0 ] || [ "$next_retry" -lt "$wait_for" ]; }; then wait_for=$next_retry; fi
        if [ "$listening" = 1 ] && [ "$next_probe" -gt 0 ] && { [ "$wait_for" = 0 ] || [ "$next_probe" -lt "$wait_for" ]; }; then wait_for=$next_probe; fi
        if [ "$wait_for" = 0 ]; then
            IFS= read -r -u3 record || continue
        else
            wait_for=$((wait_for - SECONDS))
            [ "$wait_for" -gt 0 ] || wait_for=1
            IFS= read -r -t "$wait_for" -u3 record || continue
        fi
        accept_worker_record || continue
        case "$record" in
            @stop) enabled || break ;;
            @reload:request.*|@resync:request.*)
                control=${record%%:*}
                request=${record#*:}
                case "$request" in *[!A-Za-z0-9.]*) continue ;; esac
                request=$SESSION/$request
                [ -d "$request" ] || continue
                result=ok
                if [ "$control" = @reload ]; then
                    if load_profile; then
                        preferred=$configured_backend
                        apply_backend_preference
                    else
                        error=config_invalid
                        result=failed
                    fi
                else
                    next_probe=$SECONDS
                    # Manual retry of the selected Rust listener after a fallback.
                    [ "$fallback" = 0 ] || switch_to_rust
                fi
                if [ "$result" = ok ]; then
                    error=
                    sync_screen force
                    case "$error" in apply_failed|rate_mapping_invalid) result=failed ;; esac
                fi
                if [ "$result" = ok ]; then
                    pending_request=$request  # Ack only after the active listener and target are ready.
                else
                    printf 'failed\n' 2>/dev/null > "$request/result" || true
                fi
                ;;
            @ready)
                reader_announced=1
                next_probe=$((SECONDS + 1))
                continue
                ;;
            @lost)
                # This record belongs to the current generation. The probe will
                # retire it without blocking on a PID reported by another reader.
                reader_announced=0
                stream_ready=0
                listener_started=$((SECONDS - 5))
                next_probe=$SECONDS
                continue
                ;;
            @native-error:*)
                native_error=${record#@native-error:}
                log_message "native_error=$native_error backend=$backend"
                continue
                ;;
            @screen:*)
                screen_hint=${record#@screen:}
                case "$screen_hint:$screen:$seen_awake:$seen_asleep" in
                    awake:awake:1:*|asleep:asleep:*:1) continue ;;
                esac
                if confirmed=$(screen_snapshot); then
                    if [ "$screen_hint" = "$confirmed" ]; then
                        case "$confirmed" in awake) seen_awake=1 ;; asleep) seen_asleep=1 ;; esac
                    fi
                    [ "$error" != power_unknown ] || error=
                    set_screen "$confirmed"
                    if [ "$screen_hint" != "$confirmed" ]; then next_power=$((SECONDS + 2))

                    else next_power=$((SECONDS + 60)); fi
                else
                    if [ "$screen" != asleep ]; then set_screen unknown; fi
                    next_power=$((SECONDS + 15))
                    if [ "$error" != apply_failed ]; then error=power_unknown; fi
                fi
                ;;
            @keyguard)
                if [ "$screen" != asleep ]; then sync_foreground; fi
                ;;
            @app:*)
                [ "$screen" != asleep ] || continue
                if [ "$screen:$keyguard" = awake:unlocked ]; then
                    previous_foreground=$foreground
                    set_foreground "${record#@app:}"
                    if [ "$confirm_after_app" = 1 ] && [ "$previous_foreground" != "$foreground" ]; then
                        confirm_pending=0
                        schedule_confirm
                    fi
                elif [ "$screen" = awake ]; then
                    request_foreground
                fi
                ;;
            @focus|@conflict) [ "$screen" != awake ] || request_foreground ;;
            *) continue ;;
        esac
        worker_publish
    done
    finish_worker
}
