use rustix::io::Errno;
use rustix::process::{
    Pid, Signal, WaitId, WaitIdOptions, getppid, kill_process_group, setpgid, test_kill_process,
    waitid,
};
use signal_hook::consts::{SIGHUP, SIGINT, SIGTERM};
use signal_hook::flag;
use std::fs::OpenOptions;
use std::os::unix::process::{CommandExt, ExitStatusExt};
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, Instant};

/// How often the limits are checked (timeout, watched pid, parent, signals).
const CHECK_EVERY: Duration = Duration::from_millis(200);
/// How often the helper's exit is looked at: a short helper must not wait for a check.
const POLL: Duration = Duration::from_millis(10);
const USAGE: &str = "usage: agent-guard [--timeout-ms N] [--grace-ms N] [--watch-pid PID] [--parent-pid PID] -- <cmd> [args...]\n       agent-guard --background [--stdout FILE] [--stderr FILE] -- <cmd> [args...]\n       agent-guard --version";

struct Options {
    timeout: Option<Duration>,
    grace: Duration,
    watch_pid: Option<Pid>,
    /// `--parent-pid`: the pid the caller expects as parent (see `run`).
    parent_pid: Option<Pid>,
    /// `--background`: start the command and return at once (see `run_background`).
    background: bool,
    stdout: Option<PathBuf>,
    stderr: Option<PathBuf>,
    command: Vec<String>,
}

enum Parsed {
    Run(Options),
    Version,
}

fn parse(args: &[String]) -> Result<Parsed, String> {
    let mut timeout = None;
    let mut grace = None;
    let mut watch_pid = None;
    let mut parent_pid = None;
    let mut background = false;
    let mut stdout = None;
    let mut stderr = None;
    let mut iter = args.iter();
    let mut command = None;
    while let Some(arg) = iter.next() {
        match arg.as_str() {
            "--version" => return Ok(Parsed::Version),
            "--background" => background = true,
            "--stdout" => stdout = Some(path(iter.next(), "--stdout")?),
            "--stderr" => stderr = Some(path(iter.next(), "--stderr")?),
            "--timeout-ms" => {
                let ms = number(iter.next(), "--timeout-ms")?;
                timeout = (ms > 0).then(|| Duration::from_millis(ms));
            }
            "--grace-ms" => grace = Some(Duration::from_millis(number(iter.next(), "--grace-ms")?)),
            "--watch-pid" => watch_pid = Some(pid_arg(iter.next(), "--watch-pid")?),
            "--parent-pid" => parent_pid = Some(pid_arg(iter.next(), "--parent-pid")?),
            "--" => {
                command = Some(iter.cloned().collect::<Vec<_>>());
                break;
            }
            other => return Err(format!("unknown argument {other}")),
        }
    }
    if background
        && (timeout.is_some() || grace.is_some() || watch_pid.is_some() || parent_pid.is_some())
    {
        return Err("--background takes no timeout, grace, watch-pid or parent-pid".to_string());
    }
    if !background && (stdout.is_some() || stderr.is_some()) {
        return Err("--stdout and --stderr need --background".to_string());
    }
    match command {
        Some(command) if !command.is_empty() => Ok(Parsed::Run(Options {
            timeout,
            grace: grace.unwrap_or(Duration::from_millis(5000)),
            watch_pid,
            parent_pid,
            background,
            stdout,
            stderr,
            command,
        })),
        _ => Err("missing -- <cmd>".to_string()),
    }
}

fn path(value: Option<&String>, flag: &str) -> Result<PathBuf, String> {
    value
        .map(PathBuf::from)
        .ok_or_else(|| format!("{flag} needs a file"))
}

fn pid_arg(value: Option<&String>, flag: &str) -> Result<Pid, String> {
    i32::try_from(number(value, flag)?)
        .ok()
        .filter(|p| *p > 0)
        .and_then(Pid::from_raw)
        .ok_or_else(|| format!("{flag}: not a pid"))
}

fn number(value: Option<&String>, flag: &str) -> Result<u64, String> {
    value
        .and_then(|v| v.parse().ok())
        .ok_or_else(|| format!("{flag} needs a number"))
}

/// Signals the guard answers to; the flag below holds the number of the one received.
const HANDLED: [i32; 3] = [SIGTERM, SIGINT, SIGHUP];

fn install_handlers() -> Arc<AtomicUsize> {
    let received = Arc::new(AtomicUsize::new(0));
    for signal in HANDLED {
        // signal-hook keeps the handler async-signal-safe: it only stores `signal`.
        // A failure leaves the default action (the guard dies, the group lives): say so.
        if let Err(error) = flag::register_usize(signal, Arc::clone(&received), signal as usize) {
            eprintln!("agent-guard: cannot handle signal {signal}: {error}");
        }
    }
    received
}

/// True unless the process is certainly gone: EPERM means it exists.
fn pid_alive(pid: Pid) -> bool {
    test_kill_process(pid) != Err(Errno::SRCH)
}

/// Has the leader exited? Looks without reaping (NOWAIT): while the zombie is not
/// reaped, nobody can reuse its pid as a group id, so the group kill below cannot
/// hit a stranger.
fn leader_exited(pgid: Pid) -> bool {
    matches!(
        waitid(
            WaitId::Pid(pgid),
            WaitIdOptions::EXITED | WaitIdOptions::NOHANG | WaitIdOptions::NOWAIT
        ),
        Ok(Some(_))
    )
}

/// A group that is already gone (ESRCH) is not an error.
fn kill_group(pgid: Pid, signal: Signal) {
    let _ = kill_process_group(pgid, signal);
}

/// TERM to the group, wait up to `grace` for the leader, then KILL the group anyway
/// (descendants may outlive the leader), then reap. Returns the exit code to use when
/// the reaping itself failed: the guard does not guess a status.
fn stop(child: &mut Child, pgid: Pid, grace: Duration) -> Option<i32> {
    kill_group(pgid, Signal::TERM);
    let end = Instant::now() + grace;
    while Instant::now() < end && !leader_exited(pgid) {
        std::thread::sleep(POLL);
    }
    kill_group(pgid, Signal::KILL);
    child
        .wait()
        .err()
        .map(|error| decided(1, &format!("wait failed: {error}")))
}

/// Leave the caller's process group. Zed ends an agent with SIGKILL to its group, and
/// the supervisor that started us is in that group: a guard left in it would die with
/// the supervisor, and the helper, which is in a group of its own, would live on (it
/// may wait for a sign-in forever). Alone in its group the guard survives, sees its
/// parent change, and stops the helper's group. EPERM: already a group leader.
fn leave_process_group() {
    if let Err(error) = setpgid(None, None)
        && error != Errno::PERM
    {
        eprintln!("agent-guard: cannot leave the process group: {error}");
    }
}

fn decided(code: i32, reason: &str) -> i32 {
    eprintln!("agent-guard: {reason}");
    code
}

fn signal_name(signal: usize) -> &'static str {
    match i32::try_from(signal) {
        Ok(SIGTERM) => "SIGTERM",
        Ok(SIGINT) => "SIGINT",
        _ => "SIGHUP",
    }
}

/// `--background`: start the command detached and return at once, printing its pid.
/// No input (/dev/null), output appended to the given files or sent to /dev/null.
/// Unlike the normal mode the command stays in the caller's process group, on
/// purpose: a signal sent to that group (the SIGKILL Zed sends to an agent's group)
/// then reaches the supervisor started this way too. That is all the group does: if
/// the launcher ends normally or becomes nono through `exec`, the supervisor keeps
/// running and stops by itself when the agent's pid is gone. Only the guard that
/// runs the credential helper leaves the group (see `leave_process_group`). Nothing
/// else is done here: no limits, no group, no signal handling.
fn run_background(options: &Options) -> i32 {
    let open = |file: &Option<PathBuf>| -> Result<Stdio, String> {
        match file {
            None => Ok(Stdio::null()),
            Some(file) => OpenOptions::new()
                .create(true)
                .append(true)
                .open(file)
                .map(Stdio::from)
                .map_err(|error| format!("cannot open {}: {error}", file.display())),
        }
    };
    let (stdout, stderr) = match (open(&options.stdout), open(&options.stderr)) {
        (Ok(stdout), Ok(stderr)) => (stdout, stderr),
        (Err(message), _) | (_, Err(message)) => return decided(1, &message),
    };
    match Command::new(&options.command[0])
        .args(&options.command[1..])
        .stdin(Stdio::null())
        .stdout(stdout)
        .stderr(stderr)
        .spawn()
    {
        // The Child is dropped, not waited for and not killed. When the guard exits the
        // nearest subreaper adopts it (`systemd --user` on an Ubuntu desktop), else
        // pid 1 (launchd on macOS); whoever adopts it also reaps it when it ends.
        Ok(child) => {
            println!("{}", child.id());
            0
        }
        Err(error) => decided(
            127,
            &format!("cannot start {}: {error}", options.command[0]),
        ),
    }
}

pub fn run() -> i32 {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let options = match parse(&args) {
        Ok(Parsed::Version) => {
            println!("agent-guard {}", env!("CARGO_PKG_VERSION"));
            return 0;
        }
        Ok(Parsed::Run(options)) => options,
        Err(message) => {
            eprintln!("agent-guard: {message}\n{USAGE}");
            return 2;
        }
    };

    if options.background {
        return run_background(&options);
    }
    leave_process_group();
    // Already orphaned: the supervisor is gone, nobody wants a helper. Without
    // --parent-pid only pid 1 (or no parent) is recognised. On Linux an orphan goes to
    // the nearest subreaper (`systemd --user` under a desktop session), not to pid 1,
    // and a reparented guard looks like one started by that subreaper: only the caller
    // knows who the parent should be. Whatever the parent is at startup, any later
    // change counts as its death (the loop below compares with this value, not with 1).
    let parent = getppid();
    let orphaned = match options.parent_pid {
        Some(expected) => parent != Some(expected),
        None => parent.is_none_or(|pid| pid.as_raw_nonzero().get() == 1),
    };
    if orphaned {
        return decided(126, "parent process ended");
    }
    if let Some(pid) = options.watch_pid
        && !pid_alive(pid)
    {
        return decided(125, &format!("watched pid {} exited", pid.as_raw_nonzero()));
    }
    let received = install_handlers();

    let mut child = match Command::new(&options.command[0])
        .args(&options.command[1..])
        .process_group(0)
        .spawn()
    {
        Ok(child) => child,
        Err(error) => {
            return decided(
                127,
                &format!("cannot start {}: {error}", options.command[0]),
            );
        }
    };
    let pgid = Pid::from_child(&child);
    let started = Instant::now();
    let mut last_check = started;

    loop {
        if leader_exited(pgid) {
            let status = match child.wait() {
                Ok(status) => status,
                Err(error) => return decided(1, &format!("wait failed: {error}")),
            };
            return status
                .code()
                .unwrap_or_else(|| 128 + status.signal().unwrap_or(0));
        }
        let signal = received.load(Ordering::SeqCst);
        if signal == 0 && last_check.elapsed() < CHECK_EVERY {
            std::thread::sleep(POLL);
            continue;
        }
        last_check = Instant::now();
        if signal != 0 {
            if let Some(code) = stop(&mut child, pgid, options.grace) {
                return code;
            }
            return decided(
                128 + signal as i32,
                &format!("received {}", signal_name(signal)),
            );
        }
        if options
            .timeout
            .is_some_and(|limit| started.elapsed() >= limit)
        {
            if let Some(code) = stop(&mut child, pgid, options.grace) {
                return code;
            }
            let ms = options.timeout.map_or(0, |limit| limit.as_millis());
            return decided(124, &format!("timeout after {ms}ms"));
        }
        if let Some(pid) = options.watch_pid
            && !pid_alive(pid)
        {
            if let Some(code) = stop(&mut child, pgid, options.grace) {
                return code;
            }
            return decided(125, &format!("watched pid {} exited", pid.as_raw_nonzero()));
        }
        if getppid() != parent {
            if let Some(code) = stop(&mut child, pgid, options.grace) {
                return code;
            }
            return decided(126, "parent process ended");
        }
    }
}
