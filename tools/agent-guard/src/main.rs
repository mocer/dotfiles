//! Runs a command in its own process group and stops the whole group when a limit
//! is reached: a timeout, the death of a watched process (the agent), or the death
//! of the parent (the supervisor). Used by agent-creds.nu around the credential
//! helper, which may wait for a sign-in nobody completes.
//!
//! agent-guard [--timeout-ms N] [--grace-ms N] [--watch-pid PID] [--parent-pid PID]
//!             -- <cmd> [args...]
//! agent-guard --background [--stdout FILE] [--stderr FILE] -- <cmd> [args...]
//! agent-guard --version
//!
//! `--background` starts the command detached (stdin /dev/null, output appended to the
//! files or /dev/null), prints its pid and exits 0 without waiting. The command stays
//! in the caller's process group: a signal sent to the group (Zed's SIGKILL) reaches it
//! too, but if the caller ends normally or does `exec` the command keeps running (it
//! has to stop by itself). When the guard exits, the command is adopted by the nearest
//! subreaper (`systemd --user` on an Ubuntu desktop), else by pid 1 (launchd on macOS),
//! which also reaps it. The process-control rule of the repository is that no shell
//! does this job.
//!
//! Exit codes: the command's own (128+N when killed by signal N); 124 timeout;
//! 125 watched process gone; 126 parent gone; 127 cannot start; 2 usage;
//! 128+N when the guard itself got signal N. Whenever the guard decides, the last
//! line on stderr is `agent-guard: <reason>`: the caller tells a decision from a
//! command that happens to exit with the same code by that line.
//!
//! The guard leaves the caller's process group at startup, so that a SIGKILL to that
//! group (what Zed sends to an agent) does not take the guard with it: the guard then
//! sees its parent gone and stops the helper.
//!
//! `--parent-pid PID` (not with `--background`): the guard exits 126, with the same
//! marker, without starting the command when its parent is not PID at startup. Without
//! it only a parent of pid 1 is seen as gone; on Linux an orphan is adopted by the
//! nearest subreaper (`systemd --user` on an Ubuntu desktop), which the guard cannot
//! tell from a legitimate parent. Any later change of parent counts as its death.
//!
//! Known limits: a descendant that calls setsid (a browser opened for a sign-in)
//! leaves the helper's group and is not stopped; a SIGKILL sent to the guard itself
//! leaves the helper running (nothing can react to SIGKILL).

// No `unsafe` in this crate: system calls go through rustix, signals through signal-hook.
#![forbid(unsafe_code)]

#[cfg(unix)]
mod guard;

#[cfg(unix)]
fn main() {
    std::process::exit(guard::run());
}

#[cfg(not(unix))]
fn main() {
    eprintln!("agent-guard: Unix only");
    std::process::exit(2);
}
