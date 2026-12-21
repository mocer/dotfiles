# Entry point of `just test-nono-tmp`: count the temporary directories nono leaves
# behind after each way a run can end (cases L1 to L6: normal exit, SIGTERM and
# SIGKILL to nono or to its process group, a kill that races the child's exit, and
# the frontier profile). It was written to find the leak that agent-run.nu now
# avoids, and it stays as a check to repeat after a nono upgrade. Run it OUTSIDE the
# sandbox: it starts real nono processes, and nono cannot nest.
#
# --via raw       nono is run directly with TMPDIR set to a private scratch directory,
#                 so the real ~/.cache is not touched: this is nono's own behaviour.
# --via launcher  the installed launcher (~/.local/bin/agent-run.nu) is run, with the
#                 real home: this shows the fix (AGENT_RUN_NONO_TMP, default private).
#                 It refuses while any nono runs (the counts would include live
#                 sessions): close Zed first. What it leaves is cleaned by the next
#                 launch, or by `just agent-clean --apply`.
#
# Each row is the number of entries LEFT BEHIND after the case: nono-shim-*,
# nono-url-sock-*, .nono-<hex>.json (agent-tmp or the scratch TMPDIR) and, in the
# launcher mode, new directories in ~/.cache/nono-run. The output explains itself: a
# legend before the cases, a `result` per row (clean, left by SIGKILL: expected, or
# LEAK), and a conclusion in words before the table.
# macOS and Linux.

const ENTRY = '^(nono-shim-|nono-url-sock-|\.nono-[0-9a-f]{16}\.json$)'
const SLEEP_SECONDS = "61.7"

def main [
    --via: string = "raw"       # raw or launcher
    --profile: string = "dev-tools"  # nono profile for the cases (L6 always uses dev-frontier)
    --allow-sandboxed           # only to test this script with a fake nono: run inside a sandbox
]: nothing -> table {
    if $via not-in ["raw" "launcher"] { error make {msg: "--via must be raw or launcher"} }
    if ($env.NONO_CAP_FILE? | is-not-empty) and not $allow_sandboxed {
        error make {msg: "test-nono-tmp: run this outside the sandbox (NONO_CAP_FILE is set): it starts real nono processes"}
    }
    # The stable link, as agent-run.nu uses it: the cases measure the nono that runs the agents.
    let nono = ($nu.home-dir | path join ".local" "bin" "nono")
    if not ($nono | path exists) { error make {msg: $"test-nono-tmp: ($nono) not found: run just refresh-links"} }
    if $via == "launcher" and (running-nono | is-not-empty) {
        error make {msg: "test-nono-tmp: nono is running: close Zed and the agents first (the counts would include live sessions)"}
    }

    let root = ($env.GHR_ROOT? | default "~/Repos" | path expand)
    let scratch = ($root | path join "local" "nono-tmp-test" "scratch")
    # A SHORT directory: nono binds a Unix socket in <TMPDIR>/nono-url-sock-<6>/supervisor.sock
    # and macOS limits that path to 103 bytes. The default mktemp directory
    # (/private/var/folders/xx/<32>/T/tmp.<10>) is too long: the bind fails, nono
    # then creates no shim and no socket at all, and the case proves nothing.
    let tmp = (^mktemp -d /tmp/nono-tmp-test.XXXXXX | str trim | path expand)
    let probe = ($tmp | path join "nono-url-sock-AbCdEf" "supervisor.sock")
    if ($probe | str length) > 100 {
        rm --recursive --force $tmp
        error make {msg: $"test-nono-tmp: the socket path would be ($probe | str length) bytes long (limit 103): ($probe)"}
    }
    mkdir $scratch
    # The version goes first in the report: compare runs before and after a nono upgrade.
    print -e $"test-nono-tmp: via ($via), (^$nono --version | str trim) ($nono), scratch ($scratch)"

    print -e (legend $via)
    let ctx = {via: $via, nono: $nono, profile: $profile, scratch: $scratch, tmp: $tmp, run: ($nu.home-dir | path join ".cache" "nono-run"), agent_tmp: ($nu.home-dir | path join ".cache" "agent-tmp")}
    let rows = (try { cases $ctx } catch {|e| rm --recursive --force $tmp; error make {msg: $e.msg} })
    reap
    rm --recursive --force $tmp
    rm --recursive --force ($scratch | path dirname)
    print -e (conclusion $rows $via)
    $rows
}

# What the table means, printed before the cases run (they take about a minute).
def legend [via: string]: nothing -> string {
    let what = (if $via == "raw" {
        "nono is run directly, with its TMPDIR in a scratch directory: this is nono's own behaviour, nothing of yours is touched."
    } else {
        "the installed launcher is run, with your real home: this is what Zed starts, including the per-launch directory in ~/.cache/nono-run."
    })
    let launcher_columns = (if $via == "raw" { [] } else {
        [
            "  agent_tmp      how many of those are in ~/.cache/agent-tmp (the old place): must be 0."
            "  run_dir        ~/.cache/nono-run/<pid> directories, one per launch (empty after a clean end): the next launch removes them."
        ]
    })
    [
        ""
        $"What this does: ($what)"
        "It ends a run in six ways and counts what nono LEFT BEHIND afterwards:"
        "  L1 exit: the command ends normally.  L2 TERM nono: SIGTERM to the nono process.  L3 KILL nono: SIGKILL to it."
        "  L4a TERM group, L4b KILL group: the same to the whole process group (what Zed does when it closes)."
        "  L5 KILL race x5: SIGKILL just as the command ends, five times.  L6 frontier TERM: profile dev-frontier, SIGTERM."
        "Columns, per case:"
        "  shim           nono-shim-*: the `open` shim and a 24 MB copy of the nono binary."
        "  url_sock       nono-url-sock-*: the socket of that shim."
        "  cap_file       .nono-<hex>.json: the capability file."
    ]
    | append $launcher_columns
    | append [
        "  result         clean (nothing left; N live = entries that existed while L6 ran) | kill: expected (SIGKILL left entries) | LEAK (a bug or a regression)."
        "What to expect: a normal exit and SIGTERM leave nothing; SIGKILL cannot be handled by any program, so it leaves one of each (L5 up to five)."
    ]
    | str join (char nl)
}

# The answer in words, from the rows.
def conclusion [rows: table, via: string]: nothing -> string {
    let leaks = ($rows | where {|r| $r.result | str starts-with "LEAK" })
    let ids = ($leaks | get id | str join ", ")
    let killed = ($rows | where {|r| $r.result | str starts-with "kill: expected" } | get id | str join ", ")
    let after_kill = (if ($killed | is-empty) { "nothing was left in this run" } else { $"in ($killed)" })
    let lines = if ($leaks | is-not-empty) {
        if $via == "launcher" {
            [$"RESULT: PROBLEM in ($ids). Entries are in ~/.cache/agent-tmp, or nono did not clean up after a clean ending. Is the launcher applied \(chezmoi apply\) and AGENT_RUN_NONO_TMP not set to shared?"]
        } else {
            [$"RESULT: PROBLEM in ($ids). nono left entries after an ending it should clean up \(a normal exit or SIGTERM\): its cleanup may have changed, check the release notes of this version."]
        }
    } else if $via == "launcher" {
        [
            "RESULT: ok. ~/.cache/agent-tmp stayed clean in every case."
            $"What SIGKILL left \(($after_kill)\) is inside ~/.cache/nono-run: the next launch removes it, or `just agent-clean --apply` does it now."
        ]
    } else {
        [
            $"RESULT: ok, and it is nono's own behaviour: after a normal exit or SIGTERM it removes what it made; after SIGKILL it leaves a shim, a socket and a capability file \(($after_kill)\)."
            "Zed closes agents with SIGKILL, which is what used to pile up in ~/.cache/agent-tmp. Run this again with --via launcher to see the layout that contains it."
        ]
    }
    $lines | prepend "" | str join (char nl)
}

def running-nono []: nothing -> list<string> {
    ^ps -axo pid=,comm= | lines
    | parse --regex '^\s*(?<pid>\d+)\s+(?<comm>.+)$'
    | where {|p| ($p.comm | path basename) == "nono" }
    | get pid
}

# Where each mode looks. Names are "<place>/<name>":
# - raw: the scratch TMPDIR ("tmp/..."), which stands in for where nono puts them;
# - launcher: ~/.cache/agent-tmp ("agent-tmp/..."), where the old layout left them
#   and where nothing should appear now, and ~/.cache/nono-run: the launch directories
#   ("nono-run/<pid>") and the entries inside them ("nono-run/<pid>/<name>").
def entries [ctx: record]: nothing -> list<string> {
    if $ctx.via == "raw" {
        return (list-matching $ctx.tmp "tmp")
    }
    let old = (list-matching $ctx.agent_tmp "agent-tmp")
    let launches = (if ($ctx.run | path exists) {
        ls --all $ctx.run | where type == dir | get name | each {|d|
            let pid = ($d | path basename)
            [$"nono-run/($pid)"] | append (list-matching $d $"nono-run/($pid)")
        } | flatten
    } else { [] })
    $old | append $launches
}

def list-matching [dir: string, place: string]: nothing -> list<string> {
    if not ($dir | path exists) { return [] }
    ls --all $dir | each {|e| $e.name | path basename } | where {|n| $n =~ $ENTRY } | each {|n| $"($place)/($n)" }
}

# Names whose last component starts with the prefix.
def count [names: list<string>, prefix: string]: nothing -> int {
    $names | where {|n| ($n | path basename) | str starts-with $prefix } | length
}

# One row: what a case left, compared with the entries that existed before it.
# shim, url_sock and cap_file count them wherever they are; agent_tmp is how many
# of all the entries are in ~/.cache/agent-tmp (launcher mode: it must be 0);
# run_dir counts the ~/.cache/nono-run/<pid> directories (the next launch removes
# those of dead pids).
# kind is "clean" for an ending nono can handle (normal exit, SIGTERM) and "kill" for SIGKILL;
# result says whether the row is what that kind should give.
def row [id: string, label: string, ctx: record, before: list<string>, kind: string, --live: int = -1]: nothing -> record {
    let new = (entries $ctx | where {|n| $n not-in $before })
    let shim = (count $new "nono-shim-")
    let sock = (count $new "nono-url-sock-")
    let cap = (count $new ".nono-")
    let in_tmp = (if $ctx.via == "raw" { 0 } else { $new | where {|n| $n | str starts-with "agent-tmp/" } | length })
    let left = ($shim + $sock + $cap)
    let result = (if $in_tmp > 0 {
        "LEAK: agent-tmp"
    } else if $left == 0 {
        "clean"
    } else if $kind == "kill" {
        "kill: expected"
    } else {
        "LEAK: not cleaned"
    })
    {
        id: $id
        case: $label
        shim: $shim
        url_sock: $sock
        cap_file: $cap
        agent_tmp: (if $ctx.via == "raw" { null } else { $in_tmp })
        run_dir: ($new | where {|n| $n =~ '^nono-run/\d+$' } | length)
        result: (if $live >= 0 and $result == "clean" { $"clean, ($live) live" } else { $result })
    }
}

# The command line of a case, as words: nono directly, or the launcher.
def command-line [ctx: record, profile: string, seconds: string]: nothing -> list<string> {
    if $ctx.via == "raw" {
        [$ctx.nono run --profile $profile --allow-cwd -- sleep $seconds]
    } else {
        [$nu.current-exe --no-config-file ($nu.home-dir | path join ".local" "bin" "agent-run.nu") $profile sleep $seconds]
    }
}

# Direct children of a process (pgrep -P), as pids.
def children [pid: int]: nothing -> list<int> {
    let out = (do { ^pgrep -P ($pid | into string) } | complete)
    if $out.exit_code != 0 { return [] }
    $out.stdout | lines | where {|l| $l | is-not-empty } | each {|l| $l | into int }
}

# Start a case in the background and return the pid of nono (or of the launcher, which
# becomes nono through exec), the leader of a process group of its own, whose id is that
# pid. No shell does the process control: `agent-guard --background` starts a Nushell
# script without waiting for it (no new session, no new group), which runs
# `agent-guard -- <command>`; that guard starts the command as the leader of a new
# group. The script is the live parent the guard insists on.
def spawn [ctx: record, profile: string, seconds: string]: nothing -> any {
    let guard = ($nu.home-dir | path join ".local" "bin" "agent-guard")
    if not ($guard | path exists) { error make {msg: $"test-nono-tmp: ($guard) not found: run just agent-guard"} }
    let launcher = ($ctx.scratch | path join "launch.nu")
    "def --wrapped main [guard: string, ...args: string] { ^$guard -- ...$args }\n" | save --force $launcher
    let words = (command-line $ctx $profile $seconds)
    let tmp = (if $ctx.via == "raw" { {TMPDIR: $ctx.tmp} } else { {} })
    let started = (with-env $tmp {
        cd $ctx.scratch
        do { ^$guard --background -- $nu.current-exe --no-config-file $launcher $guard ...$words } | complete
    })
    if $started.exit_code != 0 { error make {msg: $"agent-guard --background failed: ($started.stderr | str trim)"} }
    let script = ($started.stdout | str trim | into int)
    let end = ((date now) + 10sec)
    while (date now) < $end {
        let leader = (children $script | each {|g| children $g } | flatten | get -o 0)
        if $leader != null { return ($leader | into int) }
        sleep 50ms
    }
    error make {msg: "test-nono-tmp: the case did not start"}
}

# Wait for the shim and its socket, not just any entry: the capability file appears
# first, and without a shim the case would measure nothing.
def wait-for-entries [ctx: record, before: list<string>]: nothing -> any {
    let end = ((date now) + 20sec)
    while (date now) < $end {
        let new = (entries $ctx | where {|n| $n not-in $before })
        if (count $new "nono-shim-") > 0 and (count $new "nono-url-sock-") > 0 { return }
        sleep 100ms
    }
    let seen = (entries $ctx | where {|n| $n not-in $before })
    error make {msg: $"no nono-shim-* and nono-url-sock-* appeared within 20 s \(seen: ($seen | str join ', ')\). If the socket path is too long nono silently skips them; otherwise nono did not start."}
}

# The sleepers outlive a killed nono: remove them so cases do not pile up.
def reap []: nothing -> nothing {
    try { do { ^pkill -f $"sleep ($SLEEP_SECONDS)" } | complete | ignore }
    sleep 300ms
}

def signal [sig: string, target: string]: nothing -> nothing {
    do { ^kill $"-($sig)" $target } | complete | ignore
}

def clear [ctx: record]: nothing -> nothing {
    if $ctx.via == "raw" {
        for e in (ls --all $ctx.tmp | get name) { rm --recursive --force $e }
    }
}

def cases [ctx: record]: nothing -> table {
    mut rows = []

    # L1: normal exit.
    mut before = (entries $ctx)
    do { cd $ctx.scratch; with-env (if $ctx.via == "raw" { {TMPDIR: $ctx.tmp} } else { {} }) {
        if $ctx.via == "raw" { ^$ctx.nono run --profile $ctx.profile --allow-cwd -- /usr/bin/true } else { ^$nu.current-exe --no-config-file ($nu.home-dir | path join ".local" "bin" "agent-run.nu") $ctx.profile /usr/bin/true }
    } } | complete | ignore
    $rows = ($rows | append (row "L1" "exit" $ctx $before "clean"))
    clear $ctx

    # L2 and L3: signal to the nono process only.
    for c in [["L2" "TERM nono" "TERM" "clean"] ["L3" "KILL nono" "KILL" "kill"]] {
        $before = (entries $ctx)
        let pid = (spawn $ctx $ctx.profile $SLEEP_SECONDS)
        wait-for-entries $ctx $before
        signal $c.2 ($pid | into string)
        sleep 1500ms
        $rows = ($rows | append (row $c.0 $c.1 $ctx $before $c.3))
        reap
        clear $ctx
    }

    # L4: signal to the whole process group, as Zed does when it closes.
    for c in [["L4a" "TERM group" "TERM" "clean"] ["L4b" "KILL group" "KILL" "kill"]] {
        $before = (entries $ctx)
        let pid = (spawn $ctx $ctx.profile $SLEEP_SECONDS)
        wait-for-entries $ctx $before
        signal $c.2 $"-($pid)"
        sleep 1500ms
        $rows = ($rows | append (row $c.0 $c.1 $ctx $before $c.3))
        reap
        clear $ctx
    }

    # L5: the child ends and nono is killed at the same instant (5 tries, delays
    # around the 1 s the child lives).
    $before = (entries $ctx)
    for delay in [800ms 900ms 1000ms 1100ms 1200ms] {
        let pid = (spawn $ctx $ctx.profile "1")
        sleep $delay
        signal "KILL" ($pid | into string)
        sleep 1500ms
    }
    $rows = ($rows | append (row "L5" "KILL race x5" $ctx $before "kill"))
    clear $ctx

    # L6: the frontier profile. The url socket is created at start, whatever the agent
    # does afterwards: the entries are counted while it runs and after a SIGTERM.
    # Through the launcher dev-frontier would run the real credential helper and a
    # supervisor, which this test has no business with: dev-tools is used there, the
    # shim and the socket do not depend on the profile.
    let l6_profile = (if $ctx.via == "raw" { "dev-frontier" } else { $ctx.profile })
    $before = (entries $ctx)
    let pid = (spawn $ctx $l6_profile $SLEEP_SECONDS)
    wait-for-entries $ctx $before
    sleep 500ms
    let during = (entries $ctx | where {|n| $n not-in $before })
    signal "TERM" ($pid | into string)
    sleep 1500ms
    $rows = ($rows | append (row "L6" "frontier TERM" $ctx $before "clean" --live ($during | length)))
    reap
    clear $ctx
    $rows
}
