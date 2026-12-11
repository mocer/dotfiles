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
# launcher mode, new directories in ~/.cache/nono-run.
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
    if (which nono | is-empty) { error make {msg: "test-nono-tmp: nono not found on PATH"} }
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
    print -e $"test-nono-tmp: via ($via), nono (^nono --version | str trim), scratch ($scratch)"

    let ctx = {via: $via, profile: $profile, scratch: $scratch, tmp: $tmp, run: ($nu.home-dir | path join ".cache" "nono-run"), agent_tmp: ($nu.home-dir | path join ".cache" "agent-tmp")}
    let rows = (try { cases $ctx } catch {|e| rm --recursive --force $tmp; error make {msg: $e.msg} })
    reap
    rm --recursive --force $tmp
    rm --recursive --force ($scratch | path dirname)
    $rows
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
# shim, url_sock and cap_file count them wherever they are; in_agent_tmp is how many
# of all the entries are in ~/.cache/agent-tmp (launcher mode: it must be 0);
# launch_dir counts the ~/.cache/nono-run/<pid> directories (the next launch removes
# those of dead pids).
def row [id: string, label: string, ctx: record, before: list<string>]: nothing -> record {
    let new = (entries $ctx | where {|n| $n not-in $before })
    {
        id: $id
        case: $label
        shim: (count $new "nono-shim-")
        url_sock: (count $new "nono-url-sock-")
        cap_file: (count $new ".nono-")
        in_agent_tmp: (if $ctx.via == "raw" { null } else { $new | where {|n| $n | str starts-with "agent-tmp/" } | length })
        launch_dir: ($new | where {|n| $n =~ '^nono-run/\d+$' } | length)
    }
}

# The command line of a case: nono directly, or the launcher.
def command-line [ctx: record, profile: string, seconds: string]: nothing -> string {
    if $ctx.via == "raw" {
        $"nono run --profile ($profile) --allow-cwd -- sleep ($seconds)"
    } else {
        $"'($nu.current-exe)' --no-config-file '($nu.home-dir | path join ".local" "bin" "agent-run.nu")' ($profile) sleep ($seconds)"
    }
}

def env-prefix [ctx: record]: nothing -> string {
    if $ctx.via == "raw" { $"TMPDIR='($ctx.tmp)' " } else { "" }
}

# Start a case in the background, in its own process group (job control), and
# return the pid of its leader, which is also the group id.
def spawn [ctx: record, profile: string, seconds: string]: nothing -> int {
    let cmd = $"cd '($ctx.scratch)'; set -m; (env-prefix $ctx)(command-line $ctx $profile $seconds) </dev/null >/dev/null 2>&1 & echo $!"
    ^sh -c $cmd | str trim | into int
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
        if $ctx.via == "raw" { ^nono run --profile $ctx.profile --allow-cwd -- /usr/bin/true } else { ^$nu.current-exe --no-config-file ($nu.home-dir | path join ".local" "bin" "agent-run.nu") $ctx.profile /usr/bin/true }
    } } | complete | ignore
    $rows = ($rows | append (row "L1" "normal exit" $ctx $before))
    clear $ctx

    # L2 and L3: signal to the nono process only.
    for c in [["L2" "SIGTERM to nono" "TERM"] ["L3" "SIGKILL to nono" "KILL"]] {
        $before = (entries $ctx)
        let pid = (spawn $ctx $ctx.profile $SLEEP_SECONDS)
        wait-for-entries $ctx $before
        signal $c.2 ($pid | into string)
        sleep 1500ms
        $rows = ($rows | append (row $c.0 $c.1 $ctx $before))
        reap
        clear $ctx
    }

    # L4: signal to the whole process group, as Zed does when it closes.
    for c in [["L4a" "SIGTERM to the process group" "TERM"] ["L4b" "SIGKILL to the process group" "KILL"]] {
        $before = (entries $ctx)
        let pid = (spawn $ctx $ctx.profile $SLEEP_SECONDS)
        wait-for-entries $ctx $before
        signal $c.2 $"-($pid)"
        sleep 1500ms
        $rows = ($rows | append (row $c.0 $c.1 $ctx $before))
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
    $rows = ($rows | append (row "L5" "SIGKILL to nono as the child ends (5 tries)" $ctx $before))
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
    $rows = ($rows | append (row "L6" $"($l6_profile), SIGTERM \(entries while running: ($during | length)\)" $ctx $before))
    reap
    clear $ctx
    $rows
}
