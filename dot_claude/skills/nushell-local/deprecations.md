# Nushell deprecations

Nushell 0.117.0

One line per finding: do not use X, use Y (version, source file). Add a line
only for something actually met; never copy a list from memory. Review the whole
file when Nushell moves (`just upgrade-nu`).

`nu --ide-check` does not report deprecations on 0.117.0 (checked with the
deprecated `str downcase`): this list is the only protection. Confirm a finding
with `scope commands | get deprecation_info` before adding a line.

| Deprecated | Use instead | Since | Found in |
| ---------- | ----------- | ----- | -------- |
