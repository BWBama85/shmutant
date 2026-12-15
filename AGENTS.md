<!-- baseline:start -->
## Baseline

- Check: `shellcheck --severity=warning -e SC1091 shmutant.sh test/run.sh test/mutants.sh test/adapters/check.sh test/adapters/bats/test/mutants.sh test/adapters/bats/lib/parse.sh test/adapters/shellspec/spec/mutants.sh test/adapters/shellspec/lib/parse.sh scripts/release.sh scripts/bump.sh test/release.sh && d="$(bash shmutant.sh checksum)" && printf '%s  shmutant.sh\n' "$d" | cmp - CHECKSUMS && bash test/run.sh && PATH="/bin:$PATH" bash test/release.sh`
- Versions: latest stable
- Merge: auto
- PR review: codex
- Release: see .claude/skills/release/SKILL.md

### Lessons

<!-- One line per lesson, twenty at most. "Review:" lines are for the reviewers. -->
- Owner decisions are numbered D<n> in `docs/decisions.md` and cited by number in the code; a change that settles or reverses one adds an entry there.
- Run the check with the sandbox lifted, and the suite on its own as a bare `bash test/run.sh`: the suite reads the process table through the setuid `/bin/ps`, which the sandbox refuses, and only that bare command is excluded from it (D3).
- Every edit to `shmutant.sh` regenerates `CHECKSUMS` in the same commit, and every changed unit gets a row in `test/mutants.sh` whose literal occurs in the source exactly once.
- A test waits on a recorded process or event, never on a fixed sleep.
- Review: an entry point sourced into a caller shell gives the same result under every caller setting that changes a construct it uses (nocasematch, noclobber, CDPATH, IFS, `set -e`/`-u`, extglob, aliases), and leaves the caller's options, traps and variables, namerefs included, as it found them on every path out, errexit and a shadowed builtin included; test each with the setting turned on, asserting both.
- Review: a file rewritten through a temporary keeps the original's mode bits, final newline and symlink status; test with a file that has each non-default property (mode 0444, no final newline, a symlink).
- Review: a path built as <root>/<caller path> is resolved physically and must stay at or below <root> before it is read or written; test with `..`, an absolute symlink and a symlinked parent.
- Review: every `rm -rf` reaches only paths this run created; a caller-supplied path overlapping the removal is refused or excluded from it; test with a caller file placed inside the removal target.
- Review: every environment variable or option is validated before its first use (numeric range, non-empty, an existing directory, not inside a disposable tree) and exits 2 out of its domain, never reaching a comparison that changes a verdict; test 0, empty, non-numeric and out of range.
- Review: a caller-supplied path is made absolute and physical when received, before any `cd`, `source` or PATH change, and no bare name reaches `source`, `.` or a relative open after that; test with a relative path plus a `cd`, and a bare name plus a decoy on PATH.
- Review: a timeout's kill is tested against what can outlive the first signal: a TERM-ignoring child, a descendant in its own group or session, a cancelled watchdog, each test asserting that a marker the survivor would write never appears.
- Review: every function that creates something it must remove routes each return, exit and trap path through one finish helper; test each early exit by asserting the artifact is gone.
- Review: a result read from a directory is proven written by this run, the directory recreated before use; a failed removal or recreation aborts, never warns; test with a planted stale result the run must not report, and one it cannot delete.
- Review: a file written under a directory the code does not own is a `mktemp` file, never a fixed name; test with a symlink planted at the fixed name, asserting its target is untouched.
- Review: every line of a contract header has a unit that fails if the code did the nearest plausible other thing.
- Review: a setting with two surfaces (flag and environment, caller and callback) is traced through both to the one place that consumes it and tested through each surface separately.
- Review: a documented command that runs the tool carries its exit status to its consumer; no `|` or `&&` that loses it.
- Review: a command whose failure leaves a promise unkept has its status reach the return; a `2>/dev/null` with no `|| rc=1` beside it is the defect; test by making it fail (a read-only target, a closed descriptor) and asserting the caller reports it.
- Review: a value from two clock readings says what a clock step between them does and is made immune to it (bounded per-poll shares, a clamp, or a kernel tick), tested with a frozen, a forward and a backward clock.
- Review: a presence check compares whole values or fully anchored tokens, tested with a longer value that begins with the required one (`x.sig`) and one element holding two; for check-then-act state, every point where another actor can run between the check and the act (a re-entering trap, a leftover process, a remote) either publishes the state before acting or fails closed, tested by injecting the interrupt at that point and requiring the act refused.
<!-- baseline:end -->
