#!/system/bin/sh
# Run from an isolated, uniquely named adb-pushed directory with no root privileges.
set -eu
BASE=$(pwd)
case "$BASE" in /data/local/tmp/coloros-verify.*) ;; *) echo 'Use a fresh /data/local/tmp/coloros-verify.* directory' >&2; exit 2 ;; esac
cd "$BASE"
export COLOROS_RUNTIME_DIR="$BASE/runtime" COLOROS_SHELL=/system/bin/sh
export TOUCH_FIXTURE_DIR="$BASE" PATH="$BASE/mock:$PATH"
# The harness decides which binary to test; release builds still accept arm64 only.
if [ -f module/bin/touch-listener ]; then
    printf 'edition=universal\n' > module/edition.conf
    export COLOROS_NATIVE_ABI_OK=1 COLOROS_DEFAULT_BACKEND=rust
else
    printf 'edition=shell\n' > module/edition.conf
fi
mkdir -p mock
cat > mock/logcat <<'SH'
#!/system/bin/sh
printf '%s 1000 1000 I wm_set_resumed_activity: [0,com.old.app/.Main,resume]\n' "$(( $(date +%s) - 90 )).123"
exec cat "$TOUCH_FIXTURE_DIR/events"
SH
cat > mock/dumpsys <<'SH'
#!/system/bin/sh
printf '%s\n' "$*" >> "$TOUCH_FIXTURE_DIR/queries"
case "$1" in
  power) printf '  mWakefulness=%s\n' "$(cat "$TOUCH_FIXTURE_DIR/power")" ;;
  window) [ "$2" = policy ] && printf '  KeyguardServiceDelegate\n    showing=%s\n' "$(cat "$TOUCH_FIXTURE_DIR/keyguard")" ;;
  activity) printf 'Display #0 (activities from top to bottom):\n  topResumedActivity=ActivityRecord{abc u0 %s/.Main t2}\n' "$(cat "$TOUCH_FIXTURE_DIR/foreground")" ;;
  *) exit 1 ;;
esac
SH
cat > mock/touchHidlTest <<'SH'
#!/system/bin/sh
printf '%s\n' "$*" >> "$TOUCH_FIXTURE_DIR/touch_calls"
[ ! -e "$TOUCH_FIXTURE_DIR/fail-touch" ]
SH
cat > mock/ksud <<'SH'
#!/system/bin/sh
printf '%s\n' "$*" >> "$TOUCH_FIXTURE_DIR/description_calls"
SH
chmod 0755 mock/*
mkfifo events
exec 6<> events
printf 'Awake\n' > power
printf 'false\n' > keyguard
printf 'app.lawnchair\n' > foreground
: > touch_calls
: > queries
ctl() { /system/bin/sh "$BASE/module/service.sh" "$@"; }
cleanup() { ctl disable >/dev/null 2>&1 || true; }
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; ctl status >&2; ctl logs >&2; exit 1; }
expect() {
    local count=0 snapshot
    while [ "$count" -lt 75 ]; do
        snapshot=$(ctl status)
        if printf '%s\n' "$snapshot" | grep -Fxq "$1"; then return 0; fi
        count=$((count + 1)); sleep 0.15
    done
    fail "$1"
}
line() { printf '         %s 1000 1000 I %s\n' "$(date +%s.%3N)" "$1" >&6; }
tap() { printf 'PASS %s\n' "$*"; }
activity_queries() { awk '/^activity/ { n++ } END { print n + 0 }' queries; }
native_pids() {
    for dir in /proc/[0-9]*; do
        [ -r "$dir/cmdline" ] || continue
        # Match the executable argument only; outer test shells may also contain
        # the path in their command line.
        case "$(tr '\0' '\n' < "$dir/cmdline" 2>/dev/null | head -n 1)" in
            */touch-listener) printf '%s\n' "${dir#/proc/}" ;;
        esac
    done
}
for script in module/*.sh; do /system/bin/sh -n "$script"; done
while IFS= read -r row; do
    tab=$(printf '\t')
    expected=${row%%"$tab"*}
    received=$(ctl --classify "${row#*"$tab"}") || received=
    [ "$received" = "$expected" ] || fail "parser: $row -> $received"
done < event_fixtures.tsv
tap 'Android mksh syntax and shared classifier fixtures'
printf 'fallback_package=com.tencent.tmgp.sgame\n' >> module/monitor_config.conf
ctl config > before
[ "$(grep -F 'fallback_app=' before)" = 'fallback_app=com.tencent.tmgp.sgame' ] || fail migration
[ "$(grep -F 'fallback_method=' before)" = fallback_method=polling ] || fail migration_method
if ctl save 'bm90IHZhbGlk'; then fail invalid_config_accepted; fi
ctl config | cmp - before || fail invalid_config_changed_file
if [ "${TOUCH_TEST_RUST_FAIL:-0}" = 1 ] || [ "${TOUCH_TEST_RUST_BROKEN:-0}" = 1 ]; then
    [ -f module/bin/touch-listener ] || fail native_binary_missing
    # Exercise the listener failure path with a script standing in for the ELF.
    export COLOROS_RUST_SKIP_ELF=1
    cat > module/bin/touch-listener <<'SH'
#!/system/bin/sh
printf '%s@native-error:spawn\n' "$COLOROS_EVENT_PREFIX"
exit 1
SH
    chmod 0755 module/bin/touch-listener
fi
if [ "${TOUCH_TEST_RUST_FALLBACK:-0}" = 1 ]; then
    [ -f module/bin/touch-listener ] || fail native_binary_missing
    unset COLOROS_RUST_SKIP_ELF
    printf '#!/system/bin/sh\nexit 0\n' > module/bin/touch-listener
    chmod 0755 module/bin/touch-listener
    ctl enable
    expect backend=shell
    expect backend_error=rust_elf_invalid
    expect fallback=1
    expect state=degraded
    ctl disable
    expect enabled=0
    tap 'Non-ELF Rust listener falls back to Shell at startup'
    exit 0
fi
ctl enable
ctl enable
if [ "${TOUCH_TEST_RUST_FAIL:-0}" = 1 ] || [ "${TOUCH_TEST_RUST_BROKEN:-0}" = 1 ]; then
    expect backend=shell
    expect backend_error=rust_failed
    expect fallback=1
    expect ready=1
    grep -F 'native_error=spawn' runtime/touch.log >/dev/null || fail native_error_log
    ctl disable
    expect enabled=0
    tap 'Persistent cold-start native failure falls back to Shell before enable returns'
    exit 0
fi
expect state=running
expect rate=125
if [ -f module/bin/touch-listener ]; then expect backend=rust; fi
pid=$(ctl status | sed -n 's/^pid=//p')
[ "$(wc -l < touch_calls)" -eq 1 ] || fail repeated_initial_HAL
tap 'Legacy migration, invalid-save rollback, double enable and initial HAL deduplication'
if [ "${TOUCH_TEST_ORPHAN:-0}" = 1 ]; then
    [ -f module/bin/touch-listener ] || fail native_binary_missing
    IFS=' ' read -r owner owner_token boot session < runtime/owner
    old_native=$(native_pids | head -n 1)
    [ -n "$old_native" ] || fail native_missing
    IFS=' ' read -r wrapper token < "runtime/$session/listener"
    [ "$wrapper" = "$old_native" ] || fail native_pid_not_tracked
    kill -KILL "$wrapper"
    ctl resync >/dev/null 2>&1 || true
    n=0
    while kill -0 "$old_native" 2>/dev/null && [ "$n" -lt 30 ]; do sleep .1; n=$((n + 1)); done
    ! kill -0 "$old_native" 2>/dev/null || fail native_orphan_after_wrapper_kill
    n=0
    while [ "$(native_pids | wc -l)" -ne 1 ] && [ "$n" -lt 100 ]; do sleep .1; n=$((n + 1)); done
    [ "$(native_pids | wc -l)" -eq 1 ] || fail native_not_restarted
    [ "$(native_pids)" != "$old_native" ] || fail native_did_not_restart
    expect backend=rust
    expect "pid=$pid"
    ctl disable
    expect enabled=0
    tap 'Native listener retains the tracked PID and restarts as one process'
    exit 0
fi
printf 'com.tencent.tmgp.sgame\n' > foreground
: > queries
line 'wm_set_resumed_activity: [0,com.tencent.tmgp.sgame/.Main,resume]'
expect rate=360
n=0
while [ "$(activity_queries)" -lt 1 ] && [ "$n" -lt 25 ]; do sleep .1; n=$((n + 1)); done
sleep .5
[ "$(activity_queries)" -eq 1 ] || fail app_confirmation_activity:$(activity_queries)
[ "$(wc -l < touch_calls)" -eq 2 ] || fail app_confirmation_HAL
tap 'Explicit app switch schedules one authoritative confirmation'
line 'wm_set_resumed_activity: [0,com.tencent.tmgp.sgame/.Lobby,resume]'
sleep .35
[ "$(wc -l < touch_calls)" -eq 2 ] || fail duplicate_HAL
printf 'com.tencent.tmgp.sgame\n' > foreground
line 'wm_set_resumed_activity: [0,app.lawnchair/.Main,resume]'
line 'wm_focused_root_task: [0,1,2,3,focusChanged]'
sleep .35
[ "$(wc -l < touch_calls)" -eq 2 ] || fail ambiguous_focus_applied_wrong_HAL
expect foreground_package=com.tencent.tmgp.sgame
sleep 2.2
: > queries
n=0
while [ "$n" -lt 4 ]; do
    line 'wm_focused_root_task: [0,1,2,3,focusChanged]'
    sleep .25
    n=$((n + 1))
done
sleep 2.5
n=$(activity_queries)
[ "$n" -ge 1 ] && [ "$n" -le 3 ] || fail focus_confirmation_not_coalesced:$n
[ "$(wc -l < touch_calls)" -eq 2 ] || fail focus_confirmation_HAL
expect foreground_package=com.tencent.tmgp.sgame
tap 'Focus burst is coalesced into bounded confirmations'
sed 's/com.tencent.tmgp.sgame=360/com.tencent.tmgp.sgame=240/' "${BASE}/module/touch_profile.conf" > changed
printf 'com.tencent.tmgp.sgame\n' > foreground
ctl save "$(base64 changed | tr -d '\n')"
expect rate=240
expect "pid=$pid"
tap 'Foreground switch, same-command deduplication and reload with stable worker PID'
printf 'Dozing\n' > power
line 'screen_toggled: 0'
expect state=paused
expect rate=125
printf 'Awake\n' > power
line 'screen_toggled: 1'
expect rate=240
printf 'Dozing\n' > power
line 'screen_toggled: 0'
expect state=paused
expect rate=125
before_queries=$(wc -l < queries)
IFS=' ' read -r owner owner_token boot session < runtime/owner
published=$(stat -c '%Y' "runtime/$session/status")
line 'wm_set_resumed_activity: [0,com.tencent.tmgp.sgame/.Main,resume]'
sleep "${TOUCH_TEST_IDLE_SECONDS:-0.4}"
[ "$(wc -l < queries)" -eq "$before_queries" ] || fail paused_foreground_query
[ "$(stat -c '%Y' "runtime/$session/status")" = "$published" ] || fail paused_status_rewritten
sleep 5.5
[ "$(wc -l < queries)" -eq "$before_queries" ] || fail paused_probe_foreground_query
[ "$(stat -c '%Y' "runtime/$session/status")" = "$published" ] || fail paused_probe_status_rewritten
before_activity=$(awk '/^activity/ { n++ } END { print n + 0 }' queries)
IFS=' ' read -r old_listener old_listener_start < "runtime/$session/listener"
kill -KILL "$old_listener"
n=0
new_listener=
new_listener_start=
while [ "$n" -lt 100 ]; do
    new_listener=
    new_listener_start=
    if [ -r "runtime/$session/listener" ] &&
        IFS=' ' read -r new_listener new_listener_start < "runtime/$session/listener" &&
        { [ "$new_listener" != "$old_listener" ] || [ "$new_listener_start" != "$old_listener_start" ]; }; then
        break
    fi
    sleep .15
    n=$((n + 1))
done
{ [ -n "$new_listener" ] && { [ "$new_listener" != "$old_listener" ] || [ "$new_listener_start" != "$old_listener_start" ]; }; } || fail listener_not_restarted_without_resync
expect state=paused
[ "$(awk '/^activity/ { n++ } END { print n + 0 }' queries)" -eq "$before_activity" ] || fail restart_foreground_query
tap 'Silent listener death while paused is detected and restarted without resync'
ctl resync
sleep .25
expect state=paused
printf 'Awake\n' > power
line 'screen_toggled: 1'
expect rate=240
tap 'Confirmed sleep restores global, suppresses foreground queries and wake restores rule'
printf 'true\n' > keyguard
line 'wm_set_keyguard_shown: [0,1,0,test]'
expect keyguard=locked
expect rate=125
line 'wm_set_resumed_activity: [0,com.tencent.tmgp.sgame/.Main,resume]'
ctl resync
expect rate=125
printf 'false\n' > keyguard
line 'wm_set_keyguard_shown: [0,0,0,test]'
expect keyguard=unlocked
expect rate=240
tap 'An awake lock screen uses the global preset despite the previous foreground app'

if [ "${TOUCH_TEST_MISSED_WAKE:-0}" = 1 ]; then
    printf 'Asleep\n' > power
    line 'screen_toggled: 0'
    expect state=paused
    printf 'Awake\n' > power # deliberately omit the wake event
    count=0
    while [ "$count" -lt 68 ]; do
        [ "$(ctl status | sed -n 's/^screen=//p')" != awake ] || break
        sleep 1; count=$((count + 1))
    done
    expect screen=awake
    expect rate=240
    tap 'Low-frequency polling recovers a lost wake event'
fi
pid=$(ctl status | sed -n 's/^pid=//p')
IFS=' ' read -r owner owner_token boot session < runtime/owner
kill -KILL "$owner"
n=0
new_owner=
new_token=
new_boot=
new_session=
while [ "$n" -lt 75 ]; do
    if [ -r runtime/owner ]; then
        IFS=' ' read -r new_owner new_token new_boot new_session < runtime/owner
        if [ -n "$new_owner" ] && [ "$new_owner" != "$owner" ] && [ -n "$new_session" ]; then break; fi
    fi
    sleep .15
    n=$((n + 1))
done
[ -n "$new_owner" ] && [ "$new_owner" != "$owner" ] || fail supervisor_not_replaced
expect state=running
newer=$(ctl status | sed -n 's/^pid=//p')
[ -n "$newer" ] && [ "$newer" != "$pid" ] || fail worker_not_replaced
pid=$newer
tap 'A killed supervisor is replaced by the worker handoff'
pid=$(ctl status | sed -n 's/^pid=//p')
rate=$(ctl status | sed -n 's/^rate=//p')
ctl restart
expect state=running
newer=$(ctl status | sed -n 's/^pid=//p')
[ "$newer" != "$pid" ] || fail restart_kept_worker
[ "$(ctl status | sed -n 's/^rate=//p')" = "$rate" ] || fail restart_changed_rate
pid=$newer
tap 'Restart replaces the worker without changing the rate'
IFS=' ' read -r owner owner_token boot session < runtime/owner
IFS=' ' read -r worker worker_start < "runtime/$session/worker"
printf 'L%s.%s.0 @lost\n' "$worker" "$worker_start" > "runtime/$session/inbox"
ctl resync
expect "pid=$pid"
expect ready=1
tap 'Stale listener records cannot block a control acknowledgment'

kill -STOP "$pid"
n=0
while [ "$n" -lt 75 ]; do
    newer=$(ctl status | sed -n 's/^pid=//p')
    if [ -n "$newer" ] && [ "$newer" != "$pid" ]; then break; fi
    sleep .15; n=$((n + 1))
done
[ -n "$newer" ] && [ "$newer" != "$pid" ] || fail stopped_worker_not_rebuilt
expect ready=1
pid=$newer
tap 'The supervisor replaces a SIGSTOPped worker'
IFS=' ' read -r owner owner_token boot session < runtime/owner
IFS=' ' read -r logger token < "runtime/$session/logger"
kill -KILL "$logger"
expect state=running
expect rate=240
n=0
new_logger=
while [ "$n" -lt 100 ]; do
    new_logger=
    if [ -r "runtime/$session/logger" ] &&
        IFS=' ' read -r new_logger token < "runtime/$session/logger" &&
        [ "$logger" != "$new_logger" ]; then
        break
    fi
    sleep .15
    n=$((n + 1))
done
[ -n "$new_logger" ] && [ "$logger" != "$new_logger" ] || fail logcat_not_restarted
expect "pid=$pid"
ctl disable
expect enabled=0
expect restored=1
ctl disable # repeated disable is successful and does not need a running owner
n=0
while [ -f runtime/owner ] && [ "$n" -lt 60 ]; do sleep .15; n=$((n + 1)); done
[ ! -f runtime/owner ] || fail shutdown_owner
! kill -0 "$pid" 2>/dev/null || fail shutdown_worker
! kill -0 "$new_logger" 2>/dev/null || fail shutdown_logger
[ "$(tail -n 1 touch_calls)" = '-c wo 0 26 0' ] || fail shutdown_restore
tap 'Event reconnect, single worker, disable restoration and child cleanup'
ctl enable
expect state=running
pid=$(ctl status | sed -n 's/^pid=//p')
IFS=' ' read -r owner owner_token boot session < runtime/owner
kill -KILL "$owner"
# Disable before the worker's next handoff tick: the flag must win.
ctl disable
expect enabled=0
n=0
while [ -f runtime/owner ] && [ "$n" -lt 60 ]; do sleep .15; n=$((n + 1)); done
[ ! -f runtime/owner ] || fail orphan_disable_owner
n=0
while kill -0 "$pid" 2>/dev/null && [ "$n" -lt 60 ]; do sleep .15; n=$((n + 1)); done
! kill -0 "$pid" 2>/dev/null || fail orphan_disable_worker
tap 'Disable after supervisor death stops the orphan worker'
