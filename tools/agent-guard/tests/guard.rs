//! Spawns the real binary with `sh -c` helpers. Grandchildren are checked by the pid
//! they write to a file, never by a pattern over every process of the machine.
#![cfg(unix)]
#![forbid(unsafe_code)]

use rustix::io::Errno;
use rustix::process::{Pid, Signal, getpgid, kill_process, kill_process_group, test_kill_process};
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Output, Stdio};
use std::time::{Duration, Instant};

const GUARD: &str = env!("CARGO_BIN_EXE_agent-guard");

/// A scratch directory removed on drop, also when the test fails.
struct Scratch(PathBuf);

impl std::ops::Deref for Scratch {
    type Target = Path;
    fn deref(&self) -> &Path {
        &self.0
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn scratch(name: &str) -> Scratch {
    let dir = std::env::temp_dir().join(format!("agent-guard-test-{}-{name}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    Scratch(dir)
}

fn guard(args: &[&str]) -> Command {
    let mut command = Command::new(GUARD);
    command.args(args).stdin(Stdio::null());
    command
}

fn stderr_lines(output: &Output) -> Vec<String> {
    String::from_utf8_lossy(&output.stderr)
        .lines()
        .map(str::to_owned)
        .collect()
}

fn wait_for_pid(file: &PathBuf) -> i32 {
    let end = Instant::now() + Duration::from_secs(10);
    while Instant::now() < end {
        if let Some(pid) = std::fs::read_to_string(file)
            .ok()
            .and_then(|t| t.trim().parse().ok())
        {
            return pid;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    panic!("no pid in {}", file.display());
}

fn pid(raw: i32) -> Pid {
    Pid::from_raw(raw).expect("a pid")
}

fn alive(raw: i32) -> bool {
    test_kill_process(pid(raw)) != Err(Errno::SRCH)
}

fn assert_gone(pid: i32, what: &str) {
    let end = Instant::now() + Duration::from_secs(5);
    while Instant::now() < end {
        if !alive(pid) {
            return;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    panic!("{what} (pid {pid}) is still running");
}

#[test]
fn passes_the_exit_code_and_stdout_through() {
    for code in [0, 3] {
        let output = guard(&[
            "--",
            "sh",
            "-c",
            &format!("printf 'out\\n  json'; exit {code}"),
        ])
        .output()
        .unwrap();
        assert_eq!(output.status.code(), Some(code));
        assert_eq!(output.stdout, b"out\n  json");
        assert!(
            output.stderr.is_empty(),
            "the guard wrote on stderr: {:?}",
            stderr_lines(&output)
        );
    }
}

#[test]
fn a_helper_killed_by_a_signal_gives_128_plus_n() {
    let output = guard(&["--", "sh", "-c", "kill -s KILL $$"])
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(137));
}

#[test]
fn timeout_stops_the_group_and_says_so() {
    let dir = scratch("timeout");
    let pids = dir.join("pid");
    let script = format!("sleep 300 & echo $! > '{}'; wait", pids.display());
    let started = Instant::now();
    let output = guard(&[
        "--timeout-ms",
        "500",
        "--grace-ms",
        "2000",
        "--",
        "sh",
        "-c",
        &script,
    ])
    .output()
    .unwrap();
    assert_eq!(output.status.code(), Some(124));
    assert_eq!(
        stderr_lines(&output).last().unwrap(),
        "agent-guard: timeout after 500ms"
    );
    assert!(
        started.elapsed() < Duration::from_secs(4),
        "TERM should have ended it before the grace"
    );
    assert_gone(wait_for_pid(&pids), "the grandchild");
}

#[test]
fn a_helper_that_exits_124_by_itself_leaves_no_marker() {
    let output = guard(&["--timeout-ms", "5000", "--", "sh", "-c", "exit 124"])
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(124));
    assert!(output.stderr.is_empty());
}

#[test]
fn a_helper_that_ignores_term_is_killed_after_the_grace() {
    let dir = scratch("trap");
    let pids = dir.join("pid");
    // Ignored signals are inherited: the sleep ignores TERM too.
    let script = format!(
        "trap '' TERM; sleep 300 & echo $! > '{}'; while :; do sleep 1; done",
        pids.display()
    );
    let started = Instant::now();
    let output = guard(&[
        "--timeout-ms",
        "300",
        "--grace-ms",
        "700",
        "--",
        "sh",
        "-c",
        &script,
    ])
    .output()
    .unwrap();
    assert_eq!(output.status.code(), Some(124));
    assert!(
        started.elapsed() >= Duration::from_millis(900),
        "KILL came before the grace: {:?}",
        started.elapsed()
    );
    assert_gone(wait_for_pid(&pids), "the grandchild");
}

#[test]
fn a_dead_watched_pid_gives_125_and_the_helper_never_starts() {
    let dir = scratch("watch-dead");
    let mut gone = Command::new("sh").args(["-c", "exit 0"]).spawn().unwrap();
    let pid = gone.id();
    gone.wait().unwrap();
    let marker = dir.join("started");
    let script = format!("touch '{}'", marker.display());
    let output = guard(&["--watch-pid", &pid.to_string(), "--", "sh", "-c", &script])
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(125));
    assert_eq!(
        stderr_lines(&output).last().unwrap(),
        &format!("agent-guard: watched pid {pid} exited")
    );
    assert!(!marker.exists());
}

#[test]
fn the_watched_pid_dying_stops_the_helper() {
    let dir = scratch("watch-dies");
    let pids = dir.join("pid");
    let mut watched = Command::new("sleep").arg("300").spawn().unwrap();
    let script = format!("sleep 300 & echo $! > '{}'; wait", pids.display());
    let child = guard(&[
        "--watch-pid",
        &watched.id().to_string(),
        "--grace-ms",
        "2000",
        "--",
        "sh",
        "-c",
        &script,
    ])
    .stdout(Stdio::piped())
    .stderr(Stdio::piped())
    .spawn()
    .unwrap();
    let grandchild = wait_for_pid(&pids);
    watched.kill().unwrap();
    watched.wait().unwrap(); // reaped: a zombie still counts as alive
    let output = child.wait_with_output().unwrap();
    assert_eq!(output.status.code(), Some(125));
    assert!(
        stderr_lines(&output)
            .last()
            .unwrap()
            .starts_with("agent-guard: watched pid ")
    );
    assert_gone(grandchild, "the grandchild");
}

#[test]
fn the_death_of_the_parent_stops_the_group() {
    let dir = scratch("parent");
    let helper = dir.join("helper-pid");
    let guard_pid = dir.join("guard-pid");
    // parent shell -> guard -> sh -> sleep; the parent is killed with KILL.
    let inner = format!("sleep 300 & echo $! > '{}'; wait", helper.display());
    let outer = format!(
        "'{GUARD}' --grace-ms 500 -- sh -c \"$1\" & echo $! > '{}'; wait",
        guard_pid.display()
    );
    let mut parent = Command::new("sh")
        .args(["-c", &outer, "sh", &inner])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    let sleeper = wait_for_pid(&helper);
    let guard = wait_for_pid(&guard_pid);
    parent.kill().unwrap();
    parent.wait().unwrap();
    assert_gone(sleeper, "the helper's descendant");
    assert_gone(guard, "the guard");
}

#[test]
fn a_command_that_cannot_start_gives_127() {
    let output = guard(&["--", "/nonexistent/agent-guard-helper"])
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(127));
    let last = stderr_lines(&output).pop().unwrap();
    assert!(
        last.starts_with("agent-guard: cannot start /nonexistent/agent-guard-helper: "),
        "{last}"
    );
}

#[test]
fn term_sent_to_the_guard_stops_the_group() {
    let dir = scratch("term");
    let pids = dir.join("pid");
    let script = format!("sleep 300 & echo $! > '{}'; wait", pids.display());
    let child = guard(&["--grace-ms", "2000", "--", "sh", "-c", &script])
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let grandchild = wait_for_pid(&pids);
    kill_process(Pid::from_child(&child), Signal::TERM).unwrap();
    let output = child.wait_with_output().unwrap();
    assert_eq!(output.status.code(), Some(143));
    assert_eq!(
        stderr_lines(&output).last().unwrap(),
        "agent-guard: received SIGTERM"
    );
    assert_gone(grandchild, "the grandchild");
}

#[test]
fn bad_usage_gives_2_and_a_usage_line() {
    for args in [
        vec!["--bogus", "--", "true"],
        vec!["true"],
        vec!["--timeout-ms", "x", "--", "true"],
        vec!["--parent-pid", "x", "--", "true"],
        vec!["--parent-pid", "0", "--", "true"],
        vec!["--"],
    ] {
        let output = guard(&args).output().unwrap();
        assert_eq!(output.status.code(), Some(2), "{args:?}");
        assert!(String::from_utf8_lossy(&output.stderr).contains("usage: agent-guard"));
    }
}

#[test]
fn version_prints_the_crate_version() {
    let output = guard(&["--version"]).output().unwrap();
    assert_eq!(output.status.code(), Some(0));
    assert_eq!(
        String::from_utf8_lossy(&output.stdout).trim(),
        concat!("agent-guard ", env!("CARGO_PKG_VERSION"))
    );
}

#[test]
fn a_sigkill_to_the_callers_process_group_still_stops_the_helper() {
    let dir = scratch("group-kill");
    let helper = dir.join("helper-pid");
    let guard_pid = dir.join("guard-pid");
    // Like Zed ending an agent: the parent shell leads its own group, the guard starts
    // inside it, and the whole group gets SIGKILL. The guard left the group at startup,
    // so it survives, sees its parent gone and stops the helper's group.
    let inner = format!("sleep 300 & echo $! > '{}'; wait", helper.display());
    let outer = format!(
        "'{GUARD}' --grace-ms 300 -- sh -c \"$1\" & echo $! > '{}'; wait",
        guard_pid.display()
    );
    let mut parent = Command::new("sh")
        .args(["-c", &outer, "sh", &inner])
        .process_group(0)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    let sleeper = wait_for_pid(&helper);
    let guard = wait_for_pid(&guard_pid);
    // The helper's pid is written after the guard spawned it, which is after the guard
    // left the group: once it is there, the guard is already alone in its own group.
    kill_process_group(Pid::from_child(&parent), Signal::KILL).unwrap();
    parent.wait().unwrap();
    assert_gone(sleeper, "the helper's descendant");
    assert_gone(guard, "the guard");
}

#[test]
fn the_expected_parent_pid_lets_the_helper_run_and_a_wrong_one_does_not() {
    let me = std::process::id().to_string();
    let output = guard(&["--parent-pid", &me, "--", "sh", "-c", "exit 7"])
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(7));
    let dir = scratch("parent-pid");
    let marker = dir.join("started");
    let wrong = (std::process::id() + 1).to_string();
    let output = guard(&[
        "--parent-pid",
        &wrong,
        "--",
        "touch",
        marker.to_str().unwrap(),
    ])
    .output()
    .unwrap();
    assert_eq!(output.status.code(), Some(126));
    assert_eq!(
        stderr_lines(&output).last().map(String::as_str),
        Some("agent-guard: parent process ended")
    );
    assert!(!marker.exists(), "the helper started");
}

/// The parent is already gone when the guard starts: the helper must not start.
/// Reparenting to pid 1 is what macOS does; a Linux container may use a subreaper.
#[cfg(target_os = "macos")]
#[test]
fn an_orphaned_guard_does_not_start_the_helper() {
    let dir = scratch("orphan");
    let marker = dir.join("started");
    let errors = dir.join("stderr");
    let script = format!(
        "( sleep 1; exec '{GUARD}' -- touch '{}' 2> '{}' ) & exit 0",
        marker.display(),
        errors.display()
    );
    Command::new("sh").args(["-c", &script]).status().unwrap();
    let end = Instant::now() + Duration::from_secs(10);
    while !errors.exists() && Instant::now() < end {
        std::thread::sleep(Duration::from_millis(50));
    }
    std::thread::sleep(Duration::from_millis(500));
    let text = std::fs::read_to_string(&errors).unwrap_or_default();
    assert_eq!(
        text.lines().last(),
        Some("agent-guard: parent process ended"),
        "{text}"
    );
    assert!(!marker.exists(), "the helper started");
}

/// Kills the pid on drop: a failed assertion must not leave a `sleep 300` behind.
struct Reaper(i32);

impl Drop for Reaper {
    fn drop(&mut self) {
        let _ = kill_process(pid(self.0), Signal::KILL);
    }
}

#[test]
fn background_returns_at_once_and_the_child_keeps_running_in_the_callers_group() {
    let started = Instant::now();
    let output = guard(&["--background", "--", "sleep", "300"])
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(0));
    assert!(
        started.elapsed() < Duration::from_secs(5),
        "the guard waited for the child"
    );
    let child: i32 = String::from_utf8_lossy(&output.stdout)
        .trim()
        .parse()
        .expect("a pid on stdout");
    let _reaper = Reaper(child);
    assert!(alive(child), "the child is not running");
    // No process group of its own: it is in the group of the caller (this test process).
    assert_eq!(getpgid(Some(pid(child))).unwrap(), getpgid(None).unwrap());
    assert!(output.stderr.is_empty());
}

#[test]
fn background_appends_the_output_to_the_files_and_reads_nothing() {
    let dir = scratch("background-files");
    let out = dir.join("out.log");
    let err = dir.join("err.log");
    std::fs::write(&out, "before\n").unwrap();
    let script = "echo out; echo err >&2; read line && echo \"got $line\"";
    let output = guard(&[
        "--background",
        "--stdout",
        out.to_str().unwrap(),
        "--stderr",
        err.to_str().unwrap(),
        "--",
        "sh",
        "-c",
        script,
    ])
    .output()
    .unwrap();
    assert_eq!(output.status.code(), Some(0));
    let end = Instant::now() + Duration::from_secs(5);
    while std::fs::read_to_string(&err).map_or(true, |t| t.is_empty()) && Instant::now() < end {
        std::thread::sleep(Duration::from_millis(20));
    }
    assert_eq!(std::fs::read_to_string(&out).unwrap(), "before\nout\n");
    assert_eq!(std::fs::read_to_string(&err).unwrap(), "err\n");
}

#[test]
fn background_failures_and_misuse() {
    let output = guard(&["--background", "--", "/nonexistent/agent-guard-helper"])
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(127));
    assert!(
        stderr_lines(&output)
            .last()
            .unwrap()
            .starts_with("agent-guard: cannot start /nonexistent/agent-guard-helper: ")
    );
    for args in [
        vec!["--background", "--timeout-ms", "10", "--", "true"],
        vec!["--background", "--watch-pid", "1", "--", "true"],
        vec!["--background", "--parent-pid", "1", "--", "true"],
        vec!["--stdout", "x", "--", "true"],
    ] {
        let output = guard(&args).output().unwrap();
        assert_eq!(output.status.code(), Some(2), "{args:?}");
    }
}
