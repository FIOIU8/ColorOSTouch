use super::{classify, stamp_of, Merger};
use std::ffi::OsStr;
use std::io::{self, Read, Write};
use std::os::fd::{AsRawFd, RawFd};
use std::os::raw::{c_int, c_ulong};
use std::os::unix::process::CommandExt;
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const PR_SET_PDEATHSIG: c_int = 1;
const SIGKILL: c_int = 9;
const SIGTERM: c_int = 15;
const POLLIN: i16 = 1;

/// How often a blocked reader wakes to check that its logcat child is alive.
const HEALTH_INTERVAL: Duration = Duration::from_secs(60);
/// A timestamp this far behind the previous one means the wall clock moved.
const CLOCK_TOLERANCE: Duration = Duration::from_secs(5);
/// A single partial line larger than this is discarded instead of buffered.
const MAX_PENDING: usize = 65536;

#[repr(C)]
struct PollFd {
    fd: RawFd,
    events: i16,
    revents: i16,
}

const _: () = assert!(std::mem::size_of::<PollFd>() == 8);

// Both Android's bionic and the Linux host use an unsigned long for nfds_t.
extern "C" {
    fn poll(fds: *mut PollFd, nfds: c_ulong, timeout: i32) -> c_int;
    fn prctl(option: c_int, ...) -> c_int;
    fn getppid() -> c_int;
}

fn wait_readable(fd: RawFd, timeout: i32) -> io::Result<bool> {
    let mut item = PollFd {
        fd,
        events: POLLIN,
        revents: 0,
    };
    // One valid pollfd points to live stack storage for the duration of this call.
    match unsafe { poll(&mut item, 1, timeout) } {
        -1 => Err(io::Error::last_os_error()),
        count => Ok(count != 0),
    }
}

/// A SIGSTOPped logcat still returns `Ok(None)` from `try_wait`, but it will
/// never write again. `/proc/<pid>/stat` exposes the stopped state (`T`/`t`).
fn process_stopped(pid: u32) -> bool {
    let Ok(stat) = std::fs::read_to_string(format!("/proc/{pid}/stat")) else {
        return false;
    };
    let Some((_, rest)) = stat.rsplit_once(')') else {
        return false;
    };
    matches!(rest.split_whitespace().next(), Some("T" | "t"))
}

/// The worker records the shell before it execs this listener. If the worker
/// dies, ask the kernel to terminate this process too, so no orphan keeps
/// writing events into the session.
fn adopt_parent_exit() {
    unsafe { prctl(PR_SET_PDEATHSIG, SIGTERM as c_ulong) };
    // The parent may have died before the prctl call took effect.
    if unsafe { getppid() } <= 1 {
        std::process::exit(0);
    }
}

fn report(prefix: &str, kind: &str) {
    let mut out = io::stdout().lock();
    let _ = writeln!(out, "{prefix}@native-error:{kind}");
    let _ = out.flush();
}

/// `logcat` is a grandchild of the worker, so `PR_SET_PDEATHSIG` on this process
/// does not cover it. Setting the death signal before exec makes the kernel kill
/// it even when this process is SIGKILLed.
fn spawn_logcat(shell: &OsStr, script: &OsStr, session: &OsStr) -> io::Result<Child> {
    let mut command = Command::new(shell);
    command
        .arg(script)
        .arg("--logcat")
        .arg(session)
        .stdin(Stdio::null())
        .stdout(Stdio::piped());
    unsafe {
        command.pre_exec(|| {
            if prctl(PR_SET_PDEATHSIG, SIGKILL as c_ulong) == -1 {
                return Err(io::Error::last_os_error());
            }
            Ok(())
        });
    }
    command.spawn()
}

pub fn listen() -> io::Result<()> {
    adopt_parent_exit();
    // `panic = "abort"` still runs the hook before aborting.
    let prefix = std::env::var("COLOROS_EVENT_PREFIX").unwrap_or_default();
    let panic_prefix = prefix.clone();
    std::panic::set_hook(Box::new(move |_| report(&panic_prefix, "panic")));
    let arguments: Vec<_> = std::env::args_os().skip(1).collect();
    let [shell, script, session] = arguments.as_slice() else {
        report(&prefix, "args");
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "Expected shell, script, session",
        ));
    };
    let cutoff = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default();
    let mut child = match spawn_logcat(shell, script, session) {
        Ok(child) => child,
        Err(error) => {
            report(&prefix, "spawn");
            return Err(error);
        }
    };
    let Some(reader) = child.stdout.take() else {
        report(&prefix, "stdout");
        let _ = child.kill();
        let _ = child.wait();
        return Err(io::Error::other("native listener started without a pipe"));
    };
    let result = {
        let child_pid = child.id();
        let mut alive = || !matches!(child.try_wait(), Ok(Some(_))) && !process_stopped(child_pid);
        forward(
            reader,
            io::stdout().lock(),
            cutoff,
            &prefix,
            HEALTH_INTERVAL,
            &mut alive,
        )
    };
    let _ = child.kill();
    let _ = child.wait();
    match result {
        // The worker closed the inbox: a normal shutdown, not a failure.
        Err(error) if error.kind() == io::ErrorKind::BrokenPipe => Ok(()),
        other => other,
    }
}

fn forward<R, W, F>(
    reader: R,
    mut out: W,
    mut cutoff: Duration,
    prefix: &str,
    health_interval: Duration,
    mut alive: F,
) -> io::Result<()>
where
    R: Read + AsRawFd,
    W: Write,
    F: FnMut() -> bool,
{
    let mut reader = reader;
    let mut incoming = Vec::new();
    let mut chunk = [0_u8; 8192];
    let mut merger = Merger::new();
    let mut last_stamp: Option<Duration> = None;
    let mut dropped_stamp: Option<Duration> = None;
    let mut overflow_reported = false;
    let mut next_health = Instant::now() + health_interval;
    writeln!(out, "{prefix}@ready")?;
    out.flush()?;
    loop {
        let now = Instant::now();
        if now >= next_health {
            if !alive() {
                return Ok(());
            }
            next_health = now + health_interval;
        }
        if let Some(event) = merger.take_expired(now) {
            event.write_to(&mut out, prefix)?;
            out.flush()?;
        }
        let until_health = next_health.saturating_duration_since(now);
        let wait = merger
            .timeout(now)
            .unwrap_or(until_health)
            .min(until_health);
        let timeout = wait.as_nanos().div_ceil(1_000_000) as i32;
        match wait_readable(reader.as_raw_fd(), timeout) {
            Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
            Err(error) => return Err(error),
            Ok(false) => continue,
            Ok(true) => {}
        }
        let count = loop {
            match reader.read(&mut chunk) {
                Ok(count) => break count,
                Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
                Err(error) => return Err(error),
            }
        };
        if count == 0 {
            // Match the shell reader: keep the last event before reporting EOF.
            if let Some(event) = merger.flush() {
                event.write_to(&mut out, prefix)?;
                out.flush()?;
            }
            return Ok(());
        }
        incoming.extend_from_slice(&chunk[..count]);
        let mut consumed = 0;
        for line in incoming.split_inclusive(|byte| *byte == b'\n') {
            if !line.ends_with(b"\n") {
                break;
            }
            consumed += line.len();
            // Report on the line length, not on the buffer length: a complete
            // line and the newline may arrive in the same read, in which case
            // the partial buffer never exceeds the limit.
            if line.len() > MAX_PENDING && !overflow_reported {
                overflow_reported = true;
                writeln!(out, "{prefix}@native-error:line_too_long")?;
                out.flush()?;
            }
            let Ok(line) = std::str::from_utf8(&line[..line.len() - 1]) else {
                continue;
            };
            let Some(stamp) = stamp_of(line) else {
                continue;
            };
            // A backwards jump means the wall clock changed, not that every
            // following event is stale; re-base the cutoff instead of dropping
            // the whole stream until the clock catches up.
            if let Some(previous) = last_stamp {
                if stamp + CLOCK_TOLERANCE < previous {
                    cutoff = stamp.saturating_sub(Duration::from_secs(1));
                    last_stamp = Some(stamp);
                    dropped_stamp = None;
                }
            }
            if stamp <= cutoff {
                // A single old line is the logcat -T 1 replay. Two increasing
                // lines that are still behind the cutoff mean the clock moved
                // backwards before any line was accepted.
                let rebase = dropped_stamp
                    .is_some_and(|previous| stamp >= previous && stamp + CLOCK_TOLERANCE < cutoff);
                if rebase {
                    cutoff = stamp.saturating_sub(Duration::from_secs(1));
                } else {
                    dropped_stamp = Some(stamp);
                    continue;
                }
            }
            dropped_stamp = None;
            if last_stamp.is_none_or(|previous| stamp > previous) {
                last_stamp = Some(stamp);
            }
            let Some(event) = classify(line) else {
                continue;
            };
            let now = Instant::now();
            if let Some(previous) = merger.take_expired(now) {
                previous.write_to(&mut out, prefix)?;
                out.flush()?;
            }
            // Convert transient logcat slices into owned storage before retaining them.
            if let Some(event) = merger.push(event.into_owned(), now) {
                event.write_to(&mut out, prefix)?;
                out.flush()?;
            }
        }
        incoming.drain(..consumed);
        if incoming.len() > MAX_PENDING {
            // The remainder is one unterminated line; drop it and say so once.
            incoming.clear();
            if !overflow_reported {
                overflow_reported = true;
                writeln!(out, "{prefix}@native-error:line_too_long")?;
                out.flush()?;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::net::UnixStream;
    use std::sync::{Arc, Mutex};
    use std::thread;

    type Record = (Instant, String);
    type CollectorState = Arc<Mutex<(String, Vec<Record>)>>;

    #[derive(Clone, Default)]
    struct Collector {
        state: CollectorState,
    }

    impl Collector {
        fn records(&self) -> Vec<Record> {
            self.state.lock().unwrap().1.clone()
        }
    }

    impl Write for Collector {
        fn write(&mut self, buffer: &[u8]) -> io::Result<usize> {
            let mut state = self.state.lock().unwrap();
            state.0.push_str(&String::from_utf8_lossy(buffer));
            while let Some(index) = state.0.find('\n') {
                let line = state.0[..index].to_string();
                state.0 = state.0[index + 1..].to_string();
                state.1.push((Instant::now(), line));
            }
            Ok(buffer.len())
        }

        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }

    fn spawn_forward_with(
        cutoff: Duration,
    ) -> (UnixStream, Collector, thread::JoinHandle<io::Result<()>>) {
        let (reader, writer) = UnixStream::pair().unwrap();
        let sink = Collector::default();
        let handle = {
            let sink = sink.clone();
            thread::spawn(move || forward(reader, sink, cutoff, "", HEALTH_INTERVAL, || true))
        };
        (writer, sink, handle)
    }

    fn spawn_forward() -> (UnixStream, Collector, thread::JoinHandle<io::Result<()>>) {
        spawn_forward_with(Duration::ZERO)
    }

    const APP_ONE: &[u8] = b"12.200 1 1 I wm_set_resumed_activity: [0,one.app/.Main,resume]\n";
    const APP_TWO: &[u8] = b"12.300 1 1 I wm_set_resumed_activity: [0,two.app/.Main,resume]\n";

    #[test]
    fn idle_pipe_wakes_for_health_check_and_tags_ready() {
        let (_writer, reader) = UnixStream::pair().unwrap();
        let mut output = Vec::new();
        forward(
            reader,
            &mut output,
            Duration::ZERO,
            "L1.2 ",
            Duration::from_millis(10),
            || false,
        )
        .unwrap();
        assert_eq!(output, b"L1.2 @ready\n");
    }

    #[test]
    fn lone_app_waits_for_merge_window() {
        let (mut writer, sink, handle) = spawn_forward();
        let start = Instant::now();
        writer.write_all(APP_ONE).unwrap();
        thread::sleep(Duration::from_millis(400));
        drop(writer);
        handle.join().unwrap().unwrap();
        let records = sink.records();
        assert_eq!(records[0].1, "@ready");
        let app = records
            .iter()
            .find(|(_, line)| line == "@app:one.app")
            .expect("app event");
        assert!(app.0.duration_since(start) >= Duration::from_millis(180));
    }

    #[test]
    fn conflicting_apps_merge_to_conflict() {
        let (mut writer, sink, handle) = spawn_forward();
        writer.write_all(APP_ONE).unwrap();
        thread::sleep(Duration::from_millis(50));
        writer.write_all(APP_TWO).unwrap();
        thread::sleep(Duration::from_millis(400));
        drop(writer);
        handle.join().unwrap().unwrap();
        let records = sink.records();
        assert!(
            records.iter().any(|(_, line)| line == "@conflict"),
            "{records:?}"
        );
        assert!(!records.iter().any(|(_, line)| line.starts_with("@app:")));
    }

    #[test]
    fn eof_flushes_pending_event() {
        let (mut writer, sink, handle) = spawn_forward();
        writer.write_all(APP_ONE).unwrap();
        drop(writer);
        handle.join().unwrap().unwrap();
        let records = sink.records();
        assert!(
            records.iter().any(|(_, line)| line == "@app:one.app"),
            "{records:?}"
        );
    }

    #[test]
    fn invalid_utf8_is_skipped() {
        let (mut writer, sink, handle) = spawn_forward();
        writer.write_all(b"12.200 1 1 I \xff\n").unwrap();
        writer.write_all(APP_ONE).unwrap();
        drop(writer);
        handle.join().unwrap().unwrap();
        let records = sink.records();
        assert!(
            records.iter().any(|(_, line)| line == "@app:one.app"),
            "{records:?}"
        );
    }

    #[test]
    fn clock_rollback_keeps_events() {
        let (mut writer, sink, handle) = spawn_forward_with(Duration::from_secs(12));
        writer
            .write_all(b"12.500 1 1 I wm_set_resumed_activity: [0,one.app/.Main,resume]\n")
            .unwrap();
        writer
            .write_all(b"5.000 1 1 I wm_set_resumed_activity: [0,two.app/.Main,resume]\n")
            .unwrap();
        thread::sleep(Duration::from_millis(400));
        drop(writer);
        handle.join().unwrap().unwrap();
        let records = sink.records();
        assert!(
            records.iter().any(|(_, line)| line == "@conflict"),
            "the rolled-back line must still be processed: {records:?}"
        );
    }

    #[test]
    fn clock_rollback_before_first_event_keeps_events() {
        let (mut writer, sink, handle) = spawn_forward_with(Duration::from_secs(12));
        writer
            .write_all(b"5.000 1 1 I wm_set_resumed_activity: [0,one.app/.Main,resume]\n")
            .unwrap();
        writer
            .write_all(b"5.100 1 1 I wm_set_resumed_activity: [0,two.app/.Main,resume]\n")
            .unwrap();
        thread::sleep(Duration::from_millis(400));
        drop(writer);
        handle.join().unwrap().unwrap();
        let records = sink.records();
        assert!(
            records.iter().any(|(_, line)| line == "@app:two.app"),
            "a second line behind the cutoff must re-base it: {records:?}"
        );
    }

    #[test]
    fn one_historical_replay_is_still_dropped() {
        let (mut writer, sink, handle) = spawn_forward_with(Duration::from_secs(12));
        writer
            .write_all(b"5.000 1 1 I wm_set_resumed_activity: [0,one.app/.Main,resume]\n")
            .unwrap();
        writer
            .write_all(b"12.500 1 1 I wm_set_resumed_activity: [0,two.app/.Main,resume]\n")
            .unwrap();
        thread::sleep(Duration::from_millis(400));
        drop(writer);
        handle.join().unwrap().unwrap();
        let records = sink.records();
        assert!(
            !records.iter().any(|(_, line)| line == "@app:one.app"),
            "the single -T 1 replay must stay dropped: {records:?}"
        );
        assert!(
            records.iter().any(|(_, line)| line == "@app:two.app"),
            "{records:?}"
        );
    }

    #[test]
    fn oversized_line_is_reported_once() {
        let (mut writer, sink, handle) = spawn_forward();
        // A real overlong logcat line still ends with a newline; the following
        // line must not be glued to the truncated remainder.
        writer.write_all(&vec![b'x'; MAX_PENDING + 1024]).unwrap();
        writer.write_all(b"\n").unwrap();
        // Let the reader hit the limit and discard before the next line arrives.
        thread::sleep(Duration::from_millis(100));
        writer.write_all(APP_ONE).unwrap();
        thread::sleep(Duration::from_millis(400));
        drop(writer);
        handle.join().unwrap().unwrap();
        let records = sink.records();
        let reports = records
            .iter()
            .filter(|(_, line)| line == "@native-error:line_too_long")
            .count();
        assert_eq!(reports, 1, "{records:?}");
        assert!(
            records.iter().any(|(_, line)| line == "@app:one.app"),
            "{records:?}"
        );
    }

    #[test]
    fn stopped_child_is_detected() {
        let mut child = Command::new("sleep").arg("30").spawn().unwrap();
        let pid = child.id();
        assert!(!process_stopped(pid));
        let status = Command::new("kill")
            .args(["-STOP", &pid.to_string()])
            .status()
            .unwrap();
        assert!(status.success());
        let mut stopped = false;
        for _ in 0..100 {
            if process_stopped(pid) {
                stopped = true;
                break;
            }
            thread::sleep(Duration::from_millis(10));
        }
        let _ = child.kill();
        let _ = child.wait();
        assert!(stopped, "SIGSTOPped child must be reported as not alive");
    }
}
