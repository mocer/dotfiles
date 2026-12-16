# Bedrock credentials for the sandboxed Claude (nono profile dev-frontier).
#
# Everything here runs OUTSIDE the sandbox, started by agent-run.nu (never by the
# agent). The company credential helper, its refresh token and ~/.aws stay out of
# the sandbox: only the short-lived credentials it returns cross the boundary, as
# a file the sandbox can read but not write.
#
# Usage (stable nu, no config, like agent-run.nu):
#   nu --no-config-file agent-creds.nu fetch <aws-profile>      credentials as JSON (static mode)
#   nu --no-config-file agent-creds.nu start <aws-profile> <pid> first credentials + session directory
#   nu --no-config-file agent-creds.nu supervise <dir> <pid> <aws-profile> [flags]
#   nu --no-config-file agent-creds.nu status                    sessions, expiry, log tail (no secrets)
#
# How renewal works: `start` runs the helper once (fail closed: no credentials, no
# agent) and publishes them to <state>/agent-creds/<pid>/credentials.json. The
# agent gets that file read-only (nono --read-file) and its AWS config runs
# `cat` on it as credential_process. Claude Code runs credential_process again
# when the credentials are about to expire (about 30 s before), so the file must
# be fresh well before that: `supervise` runs in the background, asks the helper
# again `lead` before the expiry and replaces the file atomically (rename).
# It stops, and removes the directory, as soon as <pid> (the agent) is gone.
#
# Secrets: the helper's output is parsed in memory and written only to the
# credentials file (mode 600, in a mode 700 directory the profile does not grant).
# Logs and errors carry exit codes and the helper's last stderr lines, never its
# stdout.

# Marks the error of a helper stopped because the agent ended (not a failed renewal).
const AGENT_ENDED = "the agent ended while the helper was running"

# Built and installed by chezmoi (scripts/agent-guard.nu). Always this path, never PATH.
def guard-path []: nothing -> string {
    $nu.home-dir | path join ".local" "bin" "agent-guard"
}

# Directory of the sessions: below the state directory, which no profile grants.
def session-base []: nothing -> string {
    $nu.home-dir | path join ".local" "state" "agent-creds"
}

def fail [msg: string]: nothing -> nothing {
    print -e $"agent-creds.nu: ($msg)"
    exit 1
}

# Run the credential_process of an AWS profile and return its credentials and the
# profile's region. Fails (error) when the helper fails or returns anything unusable.
# <timeout> above 0: the helper (its whole process group) is stopped when it has not
# answered by then, a high ceiling for a sign-in nobody completes. <watch_pid> above 0:
# it is stopped when that process (the agent) ends. The supervisor sets both; `start`
# and `fetch` leave them at 0 (no limit: the user is there).
def helper-credentials [aws_profile: string, timeout: duration = 0sec, watch_pid: int = 0]: nothing -> record {
    let config = ($nu.home-dir | path join ".aws" "config")
    if not ($config | path exists) {
        error make {msg: $"($config) not found"}
    }
    # Nushell has no INI parser: read the `key = value` lines of the profile section.
    let lines = (open --raw $config | lines | str trim)
    let start = ($lines | enumerate | where item == $"[profile ($aws_profile)]" | get -o 0.index)
    if $start == null {
        error make {msg: $"no [profile ($aws_profile)] in ($config)"}
    }
    let section = (
        $lines
        | skip ($start + 1)
        | take while {|l| not ($l | str starts-with "[") }
        | parse --regex '^(?<key>[^#;=\s]+)\s*=\s*(?<value>.*)$'
        | reduce --fold {} {|row, acc| $acc | upsert $row.key $row.value }
    )
    if ($section.credential_process? | default "" | is-empty) {
        error make {msg: $"no credential_process for AWS profile ($aws_profile) in ($config)"}
    }

    let region = ($section.region? | default "")
    if ($region | is-empty) {
        error make {msg: $"no region for AWS profile ($aws_profile) in ($config)"}
    }

    # Command words: a double-quoted word may contain spaces.
    let words = (
        $section.credential_process
        | parse --regex '"(?<quoted>[^"]*)"|(?<plain>\S+)'
        | each {|w| if ($w.quoted | is-not-empty) { $w.quoted } else { $w.plain } }
    )
    # With a limit or a watched pid the helper runs through agent-guard: its own
    # process group, stopped on a timeout or when the agent ends. Without the binary
    # it runs directly, as before the guard (the supervisor says so once).
    let guard = (guard-path)
    let guarded = ($timeout > 0sec or $watch_pid > 0) and ($guard | path exists)
    let result = if $guarded {
        let limits = [
            ...(if $timeout > 0sec { ["--timeout-ms" ($timeout / 1ms | math ceil | into int | into string)] } else { [] })
            "--grace-ms" "5000"
            ...(if $watch_pid > 0 { ["--watch-pid" ($watch_pid | into string)] } else { [] })
            # We are the parent: a guard adopted by a subreaper (systemd --user on an
            # Ubuntu desktop) because we are already gone must not start the helper.
            "--parent-pid" ($nu.pid | into string)
        ]
        do { ^$guard ...$limits -- ...$words } | complete
    } else {
        do { ^($words | first) ...($words | skip 1) } | complete
    }
    if $guarded {
        # A decision of the guard is its exit code AND its last stderr line: a helper
        # that exits 124 or 125 by itself is an ordinary failure.
        let marker = ($result.stderr | ansi strip | lines | where {|l| $l | is-not-empty } | last 1 | get -o 0 | default "")
        if $result.exit_code == 124 and ($marker | str starts-with "agent-guard: timeout") {
            error make {msg: $"the credential helper did not answer within ($timeout) \(waiting for a sign-in?\), stopped"}
        }
        if $result.exit_code == 125 and ($marker | str starts-with "agent-guard: ") {
            error make {msg: $AGENT_ENDED}
        }
    }
    if $result.exit_code != 0 {
        let hint = ($result.stderr | ansi strip | lines | where {|l| $l | is-not-empty } | last 3 | str join " / ")
        error make {msg: $"credential helper failed \(exit ($result.exit_code)\). ($hint)"}
    }

    let creds = (try { $result.stdout | from json } catch { null })
    let needed = ["AccessKeyId" "SecretAccessKey" "SessionToken" "Expiration"]
    if $creds == null or ($needed | any {|k| ($creds | get -o $k | default "" | is-empty) }) {
        error make {msg: "the credential helper returned no usable credentials"}
    }
    # The expiry drives the renewal: it must parse.
    try { $creds.Expiration | into datetime | ignore } catch {
        error make {msg: "the credential helper returned an Expiration that is not a date"}
    }
    {creds: ($creds | select ...$needed), region: $region}
}

# Replace the credentials file atomically: the sandbox sees the old or the new
# content, never a partial one (rename within one directory).
def publish-credentials [file: string, creds: record]: nothing -> nothing {
    let tmp = $"($file).tmp"
    {Version: 1, ...$creds} | to json --raw | save --force $tmp
    ^chmod 600 $tmp
    ^mv -f $tmp $file
}

def pid-alive [pid: int]: nothing -> bool {
    (do { ^kill -0 ($pid | into string) } | complete | get exit_code) == 0
}

# Sleep up to <total> in slices, so the end of the agent is noticed. false: it ended.
def nap [total: duration, step: duration, pid: int]: nothing -> bool {
    mut left = $total
    while $left > 0sec {
        if not (pid-alive $pid) { return false }
        let slice = ([$left $step] | math min)
        sleep $slice
        $left -= $slice
    }
    pid-alive $pid
}

# A time for the log: local, short.
def clock [t: datetime]: nothing -> string { $t | date to-timezone local | format date '%H:%M:%S' }

def log-line [dir: string, msg: string]: nothing -> nothing {
    $"((date now) | format date '%Y-%m-%dT%H:%M:%S%z') ($msg)\n" | save --append ($dir | path join "supervisor.log")
}

# Directories of sessions whose agent is gone. Removed before a new session starts,
# so a killed supervisor never leaves credentials behind for long (they also expire).
def remove-stale-sessions []: nothing -> nothing {
    let base = (session-base)
    if not ($base | path exists) { return }
    for d in (ls --full-paths $base | where type == dir | get name) {
        let pid = (try { $d | path basename | into int } catch { null })
        if $pid == null or not (pid-alive $pid) { rm --recursive --force $d }
    }
}

# Fetch the helper once; the next call of the loop decides what to do with it.
def renew-credentials [file: string, aws_profile: string, current: datetime, helper_timeout: duration, watch_pid: int]: nothing -> record {
    let fetched = (helper-credentials $aws_profile $helper_timeout $watch_pid)
    let new = ($fetched.creds.Expiration | into datetime)
    if $new <= (date now) { error make {msg: "the helper returned credentials that are already expired"} }
    # Same (or older) credentials: the helper has nothing newer yet.
    if $new <= $current { return {status: "unchanged", expiry: $current} }
    publish-credentials $file $fetched.creds
    {status: "renewed", expiry: $new}
}

# The loop. Returns why it stopped.
#
# It stops when the agent ended, when the credentials file is unreadable, or when the
# credentials are past expiry + grace AND `attempts` renewals made since they expired
# have failed (an error, or the helper returning credentials that are already expired).
# An expiry in the past is a reason to try, not to stop: after a sleep of the machine
# the first tick finds the credentials expired and renews at once. Failures before the
# expiry never stop it; they are retried with the backoff until the expiry.
# The helper runs through agent-guard, which stops it when the agent ends or after
# `helper_timeout`.
def supervise-loop [
    dir: string, pid: int, aws_profile: string
    lead: duration, step: duration, poll: duration, backoff: duration, attempts: int, grace: duration
    helper_timeout: duration
]: nothing -> string {
    let file = ($dir | path join "credentials.json")
    mut errors = 0
    mut late = 0
    mut last_msg = ""
    mut stale_logged = false
    mut expired_logged = false
    # When the loop expects its next tick. A tick later than that by more than a few
    # seconds means the process did not run: the machine slept (or the process was
    # stopped). A slow helper call is not that: the plan is made after it.
    mut planned = (date now)
    let overdue = ([($step * 3) 3sec] | math max)
    if not (guard-path | path exists) {
        log-line $dir "agent-guard missing: helper runs without a limit, run chezmoi apply"
    }
    loop {
        if not (pid-alive $pid) { return "agent ended" }
        let expiry = (try { open $file | get Expiration | into datetime } catch { null })
        if $expiry == null { return "credentials file unreadable" }
        let now = (date now)
        let slept = (($now - $planned) > $overdue)
        let due = ($expiry - $lead)
        if $due > $now {
            let wait = ([($due - $now) $step] | math min)
            $planned = ($now + $wait)
            sleep $wait
            continue
        }
        if $now > $expiry and not $expired_logged {
            let ago = ((($now - $expiry) / 1sec | math floor) * 1sec)
            let why = (if $slept { " \(machine asleep?\)" } else { "" })
            log-line $dir $"credentials expired ($ago) ago($why), renewing now"
            $expired_logged = true
        }

        let called = (date now)
        let r = (try { renew-credentials $file $aws_profile $expiry $helper_timeout $pid } catch {|e| {status: "error", msg: $e.msg} })
        if $r.status == "error" and $r.msg == $AGENT_ENDED { return "agent ended" }
        # A long call is worth a word in the log: the helper was waiting for something.
        let took = ((date now) - $called)
        let slow = (if $took > 1min { $", the helper took ((($took / 1sec | math floor) * 1sec))" } else { "" })
        if $r.status == "renewed" {
            $errors = 0
            $late = 0
            $stale_logged = false
            $expired_logged = false
            log-line $dir $"renewed, new credentials expire at (clock $r.expiry)($slow)"
            # Credentials that are due again at once (a short validity): do not spin.
            $planned = ((date now) + $step)
            if not (nap $step $step $pid) { return "agent ended" }
        } else if $r.status == "unchanged" {
            if not $stale_logged {
                log-line $dir $"helper returned the credentials it returned before \(expire at (clock $r.expiry)\), polling every ($poll)"
                $stale_logged = true
            }
            # The helper may renew only when the credentials are about to expire (or
            # have): poll fast then, so the gap Claude sees is as short as possible.
            let wait = (if ($r.expiry - (date now)) < 1min { $step } else { $poll })
            $planned = ((date now) + $wait)
            if not (nap $wait $step $pid) { return "agent ended" }
        } else {
            $errors += 1
            $last_msg = $r.msg
            # After the call: one that started before the expiry and ended after it
            # counts as an attempt since the expiry.
            let expired = ((date now) > $expiry)
            if $expired { $late += 1 }
            let count = (if $expired { $"attempt ($late)/($attempts) since the expiry" } else { $"failure ($errors)" })
            log-line $dir $"renewal failed \(($count)): ($r.msg)"
            if $late >= $attempts and (date now) > ($expiry + $grace) {
                return $"gave up after ($late) attempts since the expiry, credentials expired and no newer ones could be obtained. Last helper error: ($last_msg)"
            }
            # The wait grows with the failures up to `attempts` times the backoff: bounded.
            let wait = ($backoff * ([$errors $attempts] | math min))
            $planned = ((date now) + $wait)
            if not (nap $wait $step $pid) { return "agent ended" }
        }
    }
    "unreachable"
}

def main []: nothing -> nothing {
    print -e "usage: agent-creds.nu fetch <aws-profile> | start <aws-profile> <pid> | supervise <dir> <pid> <aws-profile> | status"
    exit 2
}

# Credentials of the helper as JSON, plus the region (static mode of agent-run.nu).
def "main fetch" [aws_profile: string]: nothing -> nothing {
    try {
        let r = (helper-credentials $aws_profile)
        print ({...$r.creds, Region: $r.region} | to json --raw)
    } catch {|e| fail $e.msg }
}

# First credentials and the session directory of agent <pid>. Prints {dir, file,
# region, expiration} as JSON (no secrets); nothing is created when the helper fails.
def "main start" [aws_profile: string, pid: int]: nothing -> nothing {
    try {
        let r = (helper-credentials $aws_profile)
        if ($r.creds.Expiration | into datetime) <= (date now) {
            error make {msg: "the credential helper returned credentials that are already expired"}
        }
        remove-stale-sessions
        let base = (session-base)
        let dir = ($base | path join ($pid | into string))
        mkdir $dir
        ^chmod 700 $base $dir
        let file = ($dir | path join "credentials.json")
        publish-credentials $file $r.creds
        print -e $"agent-creds.nu: AWS credentials expire at ($r.creds.Expiration), renewed in the background"
        print ({dir: $dir, file: $file, region: $r.region, expiration: $r.creds.Expiration} | to json --raw)
    } catch {|e| fail $e.msg }
}

# Keep the credentials of agent <pid> fresh until it ends. Flags exist for tests.
def "main supervise" [
    dir: string
    pid: int
    aws_profile: string
    --lead: duration = 5min       # renew this long before the expiry
    --step: duration = 5sec       # how often the end of the agent is checked
    --poll: duration = 30sec      # wait when the helper returns the same credentials
    --backoff: duration = 15sec   # first wait after a failure, then 2x, 3x ...
    --attempts: int = 6           # failed renewals after the expiry before giving up (also caps the backoff factor)
    --grace: duration = 2min      # no giving up before this long after the expiry; the attempts must be exhausted too
    --helper-timeout: duration = 30min  # ceiling for one helper call (a sign-in nobody completes); the helper is also stopped when the agent ends; 0sec: no ceiling
]: nothing -> nothing {
    log-line $dir $"supervisor started for agent ($pid)"
    let reason = (supervise-loop $dir $pid $aws_profile $lead $step $poll $backoff $attempts $grace $helper_timeout)
    log-line $dir $"stopped: ($reason)"
    # Usable credentials do not outlive the supervisor, so the directory goes. The log
    # has no secret: when the supervisor gave up, it is kept (one file, replaced by
    # the next failure) so `status` can still tell why, after the thread is dead.
    if $reason != "agent ended" {
        cp $"($dir)/supervisor.log" ($dir | path dirname | path join "last-failure.log")
    }
    rm --recursive --force $dir
    if $reason != "agent ended" {
        print -e $"agent-creds.nu: ($reason)"
        exit 1
    }
}

# Sessions, the expiry of their credentials and the end of their log; no secrets.
def "main status" []: nothing -> nothing {
    let base = (session-base)
    if not ($base | path exists) { print -e "no session"; return }
    for d in (ls --full-paths $base | where type == dir | get name) {
        let pid = (try { $d | path basename | into int } catch { 0 })
        let expiry = (try { open ($d | path join "credentials.json") | get Expiration | into datetime } catch { null })
        let agent = (if (pid-alive $pid) { "running" } else { "gone" })
        let expires = (if $expiry == null {
            "unknown"
        } else {
            let left = ((($expiry - (date now)) / 1sec | math floor) * 1sec)
            $"($expiry | date to-timezone local | format date '%H:%M:%S') \(in ($left)\)"
        })
        print -e $"session ($d | path basename): agent ($agent), expires ($expires)"
        let log = ($d | path join "supervisor.log")
        if ($log | path exists) { open --raw $log | lines | last 5 | each {|l| print -e $"  ($l)" } | ignore }
    }
    let failure = ($base | path join "last-failure.log")
    if ($failure | path exists) {
        let when = (ls $failure | get 0.modified | date to-timezone local | format date "%Y-%m-%d %H:%M:%S")
        print -e $"last failure \(a supervisor gave up, ($when)\):"
        open --raw $failure | lines | last 8 | each {|l| print -e $"  ($l)" } | ignore
    }
}
