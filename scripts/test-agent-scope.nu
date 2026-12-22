# Entry point of `just test-agent-scope`: render .chezmoiignore for every OS, with the
# poste profile on and off, and fail when the deployment scope of the agent launcher and
# its credential helper is not the promised one. Needs only chezmoi; writes nothing and
# never applies anything.
#
# Expected (role client):
#   Windows        agent-run.nu and agent-creds.nu ignored, with and without poste
#   macOS, Linux   agent-run.nu managed always; agent-creds.nu managed with poste only
#
# .chezmoiremove is not tested on purpose: chezmoi skips a removal whose target is
# ignored (SourceState.Read), so it cannot delete an ignored script.
#
# The OS and the profiles are switched inside a wrapper template: `set .chezmoi.os` and
# `set $d "profiles"` (the data key that .chezmoiignore reads with `has "poste" .profiles`).
# The role is not a data override: the validation behind `includeTemplate "role"` is
# bypassed by replacing its line with a constant, as test-mcp-render.nu does.

const SOURCE = path self | path dirname | path dirname
const RUN = ".local/bin/agent-run.nu"
const CREDS = ".local/bin/agent-creds.nu"

def main []: nothing -> nothing {
    mut failures = []
    mut cases = 0

    for os in ["windows" "darwin" "linux"] {
        for poste in [true false] {
            let rules = (render-ignore $os "client" (if $poste { ["poste"] } else { [] }))
            let want_run = ($os != "windows")
            let want_creds = ($os != "windows" and $poste)
            let label = $"($os), poste ($poste)"
            if (not (is-ignored $rules $RUN)) != $want_run { $failures = ($failures | append $"($label): agent-run.nu must be (if $want_run { 'managed' } else { 'ignored' })") }
            if (not (is-ignored $rules $CREDS)) != $want_creds { $failures = ($failures | append $"($label): agent-creds.nu must be (if $want_creds { 'managed' } else { 'ignored' })") }
            $cases = $cases + 1
        }
    }

    # A node never gets either script, with or without poste (the role rules are unchanged).
    for poste in [true false] {
        let rules = (render-ignore "linux" "node" (if $poste { ["poste"] } else { [] }))
        for t in [$RUN $CREDS] {
            if not (is-ignored $rules $t) { $failures = ($failures | append $"linux, node, poste ($poste): ($t) must be ignored") }
        }
    }

    if ($failures | is-not-empty) {
        $failures | each {|f| print -e $"test-agent-scope: FAIL ($f)" }
        exit 1
    }
    print -e $"test-agent-scope: ok \(($cases) OS x poste cases, node x 2\)"
}

# Render .chezmoiignore with .chezmoi.os and .profiles replaced; the `with` makes the
# file's own references to `.` see the overridden data.
def render-ignore [os: string, role: string, profiles: list<string>]: nothing -> string {
    let line = '{{- $role := includeTemplate "role" . -}}'
    let source = (open --raw ($SOURCE | path join ".chezmoiignore"))
    if not ($source | str contains $line) { error make {msg: "test-agent-scope: the $role line of .chezmoiignore changed"} }
    let body = ($source | str replace $line $'{{- $role := "($role)" -}}')
    let go_list = (["(list " ($profiles | each {|p| $'"($p)"' } | str join " ") ")"] | str join)
    let wrapper = $'{{ $d := deepCopy . }}{{ $_ := set $d.chezmoi "os" "($os)" }}{{ $_ := set $d "profiles" ($go_list) }}{{ with $d }}($body){{ end }}'
    run-template $wrapper $".chezmoiignore ($os) ($role)"
}


def run-template [wrapper: string, what: string]: nothing -> string {
    let r = ($wrapper | ^chezmoi execute-template --source $SOURCE | complete)
    if $r.exit_code != 0 { error make {msg: $"test-agent-scope: chezmoi failed for ($what): ($r.stderr)"} }
    $r.stdout
}

# Whether a target path is ignored: a rule that is the path itself or one of its parent directories.
def is-ignored [rules: string, path: string]: nothing -> bool {
    $rules | lines | where {|l| $l != "" and not ($l starts-with "#") }
    | any {|rule| $path == $rule or ($path | str starts-with $"($rule)/") }
}
