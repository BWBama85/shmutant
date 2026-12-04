<!-- baseline:start -->
## Baseline

- Check: `shellcheck --severity=warning -e SC1091 shmutant.sh test/run.sh test/mutants.sh test/adapters/check.sh test/adapters/bats/test/mutants.sh test/adapters/bats/lib/parse.sh test/adapters/shellspec/spec/mutants.sh test/adapters/shellspec/lib/parse.sh scripts/release.sh scripts/bump.sh test/release.sh && sha256sum -c CHECKSUMS && bash test/run.sh && bash test/release.sh`
- Reviewers: codex, gemini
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
- Review: a file rewritten through a temporary keeps the original's mode bits, final newline and symlink status.
- Review: a path built as <root>/<caller path> is resolved physically and must stay under <root>; test with `..`, an absolute symlink and a symlinked parent.
- Review: every `rm -rf` reaches only paths this run created; a caller-supplied path overlapping the removal is refused.
- Review: every environment variable or option is validated before its first use and exits 2 out of its domain; test 0, empty, non-numeric and out of range.
- Review: a caller-supplied path is made absolute and physical when received, before any `cd`, `source` or PATH change.
- Review: a timeout's kill is tested against what can outlive the first signal: a TERM-ignoring child, a descendant in its own group or session, a cancelled watchdog.
- Review: every function that creates something it must remove routes each return, exit and trap path through one finish helper.
- Review: a result read from a directory is proven written by this run; a failed removal or recreation aborts, never warns.
- Review: a file written under a directory the code does not own is a `mktemp` file, never a fixed name.
- Review: every line of a contract header has a unit that fails if the code did the nearest plausible other thing.
- Review: a setting with two surfaces (flag and environment, caller and callback) is tested through each surface separately.
- Review: a documented command that runs the tool carries its exit status to its consumer; no `|` or `&&` that loses it.
- Review: a command whose failure leaves a promise unkept has its status reach the return; a `2>/dev/null` with no `|| rc=1` beside it is the defect.
- Review: a value from two clock readings says what a clock step between them does, and is tested with a frozen, a forward and a backward clock.
- Review: a presence check compares whole values or fully anchored tokens; check-then-act state is published before acting, or the act fails closed when re-entered.
<!-- baseline:end -->
