//! Linux only, in a binary of its own: the test process becomes a child subreaper
//! (PR_SET_CHILD_SUBREAPER), so an orphan is adopted by it and not by pid 1, as under
//! `systemd --user` in a desktop session. That state must not leak into other tests.
#![cfg(target_os = "linux")]
#![forbid(unsafe_code)]

use rustix::io::Errno;
use rustix::process::{Pid, WaitOptions, getpid, set_child_subreaper, test_kill_process, waitpid};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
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
    let dir = std::env::temp_dir().join(format!("agent-guard-sub-{}-{name}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    Scratch(dir)
}

fn become_subreaper() {
    set_child_subreaper(Some(getpid())).expect("PR_SET_CHILD_SUBREAPER");
}

fn wait_for_pid(file: &Path) -> i32 {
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

/// A process is gone once it is reaped: as a subreaper we are its parent, and a zombie
/// still answers to kill(pid, 0). Only this pid is waited for, never any child.
fn assert_gone(raw: i32, what: &str) {
    let pid = Pid::from_raw(raw).expect("a pid");
    let end = Instant::now() + Duration::from_secs(10);
    while Instant::now() < end {
        match waitpid(Some(pid), WaitOptions::NOHANG) {
            Ok(Some(_)) => return,
            // Not our child (adopted by someone else): gone when kill says so.
            Err(Errno::CHILD) if test_kill_process(pid) == Err(Errno::SRCH) => return,
            _ => {}
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    panic!("{what} (pid {raw}) is still running");
}

/// Scenario A: the guard is re-parented to the test process (not pid 1) when its
/// parent is killed: it must still stop the helper and exit.
#[test]
fn a_guard_reparented_to_a_subreaper_stops_the_helper() {
    become_subreaper();
    let dir = scratch("kill");
    let helper = dir.join("helper-pid");
    let guard_pid = dir.join("guard-pid");
    let inner = format!("sleep 300 & echo $! > '{}'; wait", helper.display());
    let outer = format!(
        "'{GUARD}' --parent-pid $$ --grace-ms 500 -- sh -c \"$1\" & echo $! > '{}'; wait",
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

/// Scenario B: a --parent-pid that is not the real parent gives 126, same marker,
/// and the helper does not start.
#[test]
fn a_parent_pid_that_is_not_the_parent_gives_126() {
    let dir = scratch("mismatch");
    let marker = dir.join("started");
    let wrong = (std::process::id() + 1).to_string();
    let output = Command::new(GUARD)
        .args(["--parent-pid", &wrong, "--", "touch"])
        .arg(&*marker)
        .stdin(Stdio::null())
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(126));
    assert_eq!(
        String::from_utf8_lossy(&output.stderr).lines().last(),
        Some("agent-guard: parent process ended")
    );
    assert!(!marker.exists(), "the helper started");
}

/// The case the option exists for: the guard starts already orphaned, adopted by a
/// subreaper that is not pid 1. Without --parent-pid it would look legitimate.
#[test]
fn a_guard_started_after_its_parent_died_does_not_start_the_helper() {
    become_subreaper();
    let dir = scratch("orphan");
    let marker = dir.join("started");
    let errors = dir.join("stderr");
    let script = format!(
        "me=$$; ( sleep 1; exec '{GUARD}' --parent-pid $me -- touch '{}' 2> '{}' ) & exit 0",
        marker.display(),
        errors.display()
    );
    Command::new("sh").args(["-c", &script]).status().unwrap();
    // The shell creates the file through the redirection, before `exec`: wait for the
    // marker itself, not for the file.
    let marker_line = "agent-guard: parent process ended";
    let end = Instant::now() + Duration::from_secs(10);
    let mut text = String::new();
    while Instant::now() < end {
        text = std::fs::read_to_string(&errors).unwrap_or_default();
        if text.lines().last() == Some(marker_line) {
            break;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    assert_eq!(text.lines().last(), Some(marker_line), "{text}");
    assert!(!marker.exists(), "the helper started");
}
