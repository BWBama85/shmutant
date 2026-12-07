# Integrating shmutant

How a project vendors `shmutant.sh`, wires its own suite to it, and migrates an existing
`check-lib.sh`-style mutation harness.

## 1. Vendor the file

Copy `shmutant.sh` into the project. One file, no submodule, no install step.

```sh
curl -fsSL -o scripts/shmutant.sh https://raw.githubusercontent.com/BWBama85/shmutant/v0.5.1/shmutant.sh
bash scripts/shmutant.sh version      # shmutant 0.5.1
bash scripts/shmutant.sh checksum     # compare against CHECKSUMS at that tag
```

`CHECKSUMS` in this repository carries the SHA-256 of `shmutant.sh` at every tag. Record the
digest you vendored beside the file (a comment in the plan, a line in your own CHECKSUMS) so an
upgrade or a local edit is visible in review. `checksum` prints the digest alone and exits 0; when
the platform's digest tool fails or prints anything but one SHA-256, it prints nothing on stdout
and exits 2.

Upgrading is copying a newer file and re-checking the digest.

shmutant is MIT-licensed. Every release after 0.4.0 carries the license notice in the file's
header, so a copy of one needs no `LICENSE` beside it: keep the header as it is. The 0.4.0 file and
the ones before it carry no notice.

## 2. The adapter contract

`shmutant` does not know your test framework. It calls two functions you write:

```
prepare <dir>          populate <dir> with the tree under test; optionally print the tree root
                       (one line; the newline echo writes is not part of the name)
                       (default <dir>, must lie inside <dir>). Called ONCE per pool.
run <root> <select>    run the tests covering <select> inside <root>. SHMUTANT_SELECT carries
                       the same value. Exit 0 = green; exit 1 = red; anything else = aborted.
                       A red line starts with "FAIL: " and carries the row's witness.
                       With SHMUTANT_COUNTS=1 (section 3), one baseline run gets an empty
                       <select>: run every test.
```

The red status and prefix are configurable: `SHMUTANT_RED_STATUS`, `SHMUTANT_RED_PREFIX`.

What `prepare` copies decides most of the run time. Every row clones the prepared tree, so
copy only what the suite needs. `shmutant_copy_tree <src> <dst>` copies a checkout without its
`.git` directory, which on one measured repository was 14 MB of a 25 MB copy per row.

## 3. Make the suite selectable

This is the core of the design and the one thing a suite has to offer. A row's **witness** is
the text a red line must carry; its **selector** (defaulting to the witness) is what `run`
receives so it can execute only the tests that cover the defect. A suite that cannot select
still works: `run` ignores its second argument and runs everything, which is correct and slow.
Add selection when the pass gets long.

### Hand-rolled suites

`shmutant_selected <unit>` is true when no selection is active or when `SHMUTANT_SELECT`
equals `<unit>`. It counts every selected unit in `SHMUTANT_SELECTED_N`, so a suite can refuse
to pass on zero.

```sh
. scripts/shmutant.sh
if shmutant_selected 'removal keeps operator edits'; then
  ... assertions, each failing with: FAIL: removal keeps operator edits: <detail>
fi
[ "$SHMUTANT_SELECTED_N" -gt 0 ] || { echo "nothing selected"; exit 2; }
```

Prefix every `FAIL:` line inside a unit with the unit name, and witness and selector are the
same string. Where a unit holds several assertions and you want the witness to be one exact
assertion, pass a fifth argument to `shmutant_mut`: the witness is the assertion label, the
selector is the unit. A witness is looked for after the red prefix only (a witness named `FAIL`
is not carried by every `FAIL: ` line, nor `ok` by the TAP prefix `not ok `), and is matched as a
whole token, never as a substring: where a
character precedes or follows it on the red line, that character is ASCII whitespace or
punctuation other than `_`, `-` and `.`; letters, digits and every non-ASCII character extend
the witness, in any locale. So `parse-empty` is carried by `FAIL: t_parse: parse-empty: got []`
and not by `FAIL: t_parse: parse-empty-list: got []`, whose assertion is a different one, and
`foo` is not carried by `FAIL: caféfoo`.

This repository's own suite (`test/run.sh`) is the reference: `t_*` functions selected by
name, a runner that exits 2 when nothing matched.

### Bats

Bats filters by test name with `--filter <regex>` and its `tap` formatter prints
`not ok <n> <name>` for a failure. Use test names as witnesses, escape them, and anchor the
filter:

```sh
SHMUTANT_RED_PREFIX='not ok '
prepare() { shmutant_copy_tree "$SHMUTANT_PLAN_DIR/.." "$1"; }
run() {
  local re
  re="$(printf '%s' "$2" | sed 's/[][\\.^$*+?(){}|]/\\&/g')"
  (cd "$1" && bats --formatter tap --filter "^${re}\$" test)
}
shmutant_target lib/parse.sh
shmutant_mut 'empty input is accepted' 'return 1' 'return 0' 'parse rejects empty input'
```

The plan sits in `test/` beside the `.bats` files, one level below the tree it copies; Bats
loads only the `.bats` files there. `run` changes into the clone because Bats runs the tests
in the directory it starts in: started from your checkout, a test that loads code by a path
relative to it tests the original rather than the mutant. CI runs this block as written
against Bats 1.14.0 on Linux (`test/adapters/check.sh`). A failing test exits 1, the default
`SHMUTANT_RED_STATUS`. The escaped, anchored filter selects exactly the tests of that name, a
name holding `.`, `(`, `[`, `{` or another regex character included, and never one whose name
merely starts or ends with it. Bats refuses a duplicate name only within one file: a test of
the same name in another file runs too, and its failure carries the same witness. Bats
filters on a name as written but prints it expanded as a double-quoted string, so a name
holding `"`, `$`, a backtick or a backslash can print differently: give that test's row the
printed name as its witness and the written name as its selector, the fifth argument. A
filter that selects nothing makes Bats exit 1 with no `not ok` line, so a row whose selector
matches no test is scored `baseline` (`aborted` with `SHMUTANT_BASELINE=0`), never
`survived`.

### ShellSpec

ShellSpec selects with `--example <pattern>`: a shell pattern, in which `*`, `?` and `[` are
pattern characters and `|` separates alternatives, matched against the whole description of
each example and of each group, never against part of one (as 0.28.1 behaves; its `--help`
says names that include the pattern). A group that matches selects every example in it. Its
`tap` formatter prints an example's full name, its groups' descriptions and its own joined by
spaces: `not ok <n> - <full name>`. So a row names both, the full name as its witness and the
example's own description as its selector, the fifth argument (a longer full name that holds
the witness as a whole token carries it too, as the paragraph after the block says):

```sh
SHMUTANT_RED_PREFIX='not ok '
SHMUTANT_RED_STATUS=101
prepare() { shmutant_copy_tree "$SHMUTANT_PLAN_DIR/.." "$1"; }
run() {
  local pat
  pat="$(printf '%s' "$2" | sed 's/[][*?]/[&]/g; s/|/?/g')"
  (cd "$1" && shellspec --format tap --no-color --fail-no-examples --example "$pat")
}
shmutant_target lib/parse.sh
shmutant_mut 'empty input is accepted' 'return 1' 'return 0' 'parse rejects empty input' 'rejects empty input'
```

The plan sits one level below the project root, the directory holding `.shellspec` (in
`spec/`, say, where its name does not match the `*_spec.sh` pattern). `run` changes into the
clone because ShellSpec finds its project root, which `Include` paths are resolved from, by
looking for `.shellspec` from the directory it starts in: started from your checkout, it tests
the original library rather than the mutant. CI runs this block as written against
ShellSpec 0.28.1 on Linux (`test/adapters/check.sh`). A failing example exits 101, hence the
`SHMUTANT_RED_STATUS` above; a fatal error exits 102 and is scored `aborted`. `--no-color`
keeps the TAP lines plain where the environment sets `FORCE_COLOR`, which would otherwise put
a color code before every `not ok`. The bracketed pattern selects the examples whose own
description it names and every example in a group whose description it names, a description
holding `[`, `*`, `?` or `|` included, and never one only because its description starts with
it. ShellSpec has no escape for a `|`, so the block turns each one into `?` after the
bracketing: `keeps a|b` is no longer read as `keeps a` or `b`, so it selects the example of
that description, but also any example or group described `keeps a-b`, the `?` matching any
one byte (ShellSpec matches in the C locale, so never a multibyte character such as `é`).
All of them run, and a failure in any whose full name holds the witness as a whole token
scores the row `killed`: `twin parse prints its input`, an example of the same description
under another group, carries the witness `parse prints its input`. Keep the descriptions a
selector reaches distinct enough that only the intended example's full name holds its
witness.
`--fail-no-examples` makes a selector that matches nothing exit 101 with no `not ok` line, so
its row is scored `baseline` (`aborted` with `SHMUTANT_BASELINE=0`), never `survived`.

### Proving a selection complete

The baseline proves each selection green. It does not prove that the selection runs what its
units run in the full suite. A unit that depends on fixture state an unselected unit sets up,
or a guard that selects too narrowly, can pass while skipping part of its unit. Every row under
it is then scored as if the selection were sound, and a defect that only the skipped
assertions catch reads `survived` when the fault is the selection.

`SHMUTANT_COUNTS=1` checks this for a suite that counts its assertions. Every run gets a
descriptor, `SHMUTANT_COUNTS_FD`, opened by the pool before the run starts, and the suite appends
one line to it for each unit it ran: `<unit><TAB><assertions>`. The pool adds one unselected
baseline run, in which `run` gets an empty `<select>` and runs every test (`shmutant_selected`
already reads an empty selection as everything). Each selected baseline must then report at
least one unit, and for every unit it reports, the count the unselected run reported for that
unit. A selection that does not is `incomplete` in its baseline record, with the unit and both
counts in the detail, and its rows are scored `baseline`.

```sh
if shmutant_selected 'removal keeps operator edits'; then
  n=0
  n=$((n + 1)); ... first assertion, failing with: FAIL: removal keeps operator edits: <detail>
  n=$((n + 1)); ... second assertion
  [ -z "${SHMUTANT_COUNTS_FD:-}" ] || printf '%s\t%s\n' 'removal keeps operator edits' "$n" >&"$SHMUTANT_COUNTS_FD"
fi
```

- A line is a unit, a tab, and a count: the unit is not empty and holds no tab, and the count is
  at most nine digits (leading zeros allowed: `007` is 7). Any other line, an empty one
  included, makes that run's baseline `incomplete`, and so does a NUL byte anywhere. A last line
  without its newline is read like any other.
- A unit reported more than once in one run is summed, and the total may not pass nine digits
  either. Bats runs every test a filter names, in every file, so a name that recurs is counted
  whole by both the selected and the unselected run.
- Units are compared whole and byte for byte: `Add` is not `add`, and `add` is not
  `add-works`. A unit the unselected run never reported does not match.
- When the unselected run is not green, reports no unit, or reports a line it cannot use, no
  selection can be compared with it. Every selection whose own baseline is green is then
  `incomplete` (one that is red, aborted or timed out keeps that verdict), and every row is
  scored `baseline`.
- Write through the descriptor (`>&"$SHMUTANT_COUNTS_FD"`) from the run or anything it starts.
  The file behind it has no name. It is opened for appending, so writers never overwrite one
  another, but a line is whole only when one write carries it. Bash's `printf` writes a short
  line in one call. Units that report from parallel processes keep their lines short or report
  through one process: lines interleaved from parallel writers are corrupt, usually malformed
  (which makes the selection `incomplete`), but not always detectably.
- The runs of rows get a descriptor too, so the suite behaves the same under a row as under its
  baseline, but only the baselines' counts are compared. With the counts off,
  `SHMUTANT_COUNTS_FD` is unset in every run.
- Equal counts show that a selection ran as many assertions per unit as the full suite did, not
  that they were the same assertions.
- It costs one more run of the whole suite per pass, bounded by `SHMUTANT_TIMEOUT` like every
  run, so the bound must cover the whole suite. This repository's own suite took 412 to 451
  seconds in CI at the commit the README times, longer than the 300-second default. That cost is why the
  setting is off by default. It needs the baseline: `SHMUTANT_COUNTS=1` with
  `SHMUTANT_BASELINE=0` or `--no-baseline` is refused (status 2).

The Bats and ShellSpec blocks above report no counts. A `run` for either would also have to read
an empty `<select>` as the whole suite rather than build a filter from it.

## 4. Write the plan

A plan is a bash file. The CLI sources it with `SHMUTANT_PLAN_DIR` set to its directory, then
runs the table, both in a subshell of the CLI: whatever the plan does there (an `exit`, an
`exec`, a trap, an assignment) stays there, and the CLI reports status 2 whenever the pool did
not run to completion. That completion is recorded through a descriptor whose file is unlinked
before the plan loads, so nothing a plan does by path can stand in for a finished pool (a plan
that writes to the descriptor itself is forging on purpose, which no harness sharing its process
can prevent). Anything the plan prints while loading goes to stderr; the CLI's stdout
carries verdict records only. Its `prepare` and `run` must be defined in the plan; functions exported
by the invoking environment are discarded first. `prepare` runs in the pool's own shell, so state it exports is visible to
`run`, and its own `set -e` is honoured: a prepare that aborts ends the run as a harness error.
Rows `prepare` declares with `shmutant_mut` are run too, and a declaration refused inside it is
the same harness error as one refused before it. `run` executes with errexit OFF whatever the
caller had: turn it on inside the callback if you want it. A pool refuses to run in POSIX mode,
or while a function in the shell stands in for `kill`, `wait`, `read`, `trap`, `printf`, `mapfile`,
`exec`, `cd` or `pwd`. Every utility the harness itself runs (`ps`, `awk`, `find`, `cp`, `ls`,
`mktemp`, …) is reached through `command -p`, so neither a function a plan defines under such a
name nor a `PATH` that `prepare` points at the tree's own `bin` is consulted by the harness; the
callbacks still see the shell as they left it.
`shmutant_copy_tree` and the per-row clones keep mode, ownership and timestamps, the root
directory included (a root whose metadata cannot be reproduced is a copy failure); a symlinked
source root is resolved first, a symlink at the destination is refused, and an existing
destination must be empty (the copy never removes or overwrites a caller's entries); a source with a multiply linked regular file outside its top-level `.git`
is refused by `shmutant_copy_tree`, since a copy cannot keep the links joined. A pool that
stops after `prepare` (a target the tree lacks, a setting `prepare` broke) removes the prepared
tree unless `SHMUTANT_KEEP=1`. The prepared tree is proven unmodified before every clone, by a
fingerprint of every entry's metadata and every file's content (POSIX `cksum`) taken after
`prepare` (the root's own mode, owner and timestamp included; timestamps exactly, to the
nanosecond, where the platform's `stat` reports them — GNU and BSD both do — and to the minute
`ls` shows otherwise), and every clone is
checked against that fingerprint after the copy: a callback that writes into pristine (say
through `../../pristine` from its clone), adds to it, removes from it, changes a mode or touches
it — before a clone or while one is being taken — makes the affected rows
`unprepared`, with the reason, rather than running on what it left, whatever the timestamps
say. A prepared tree holding a regular file whose content the pool cannot read is refused
(status 2), since it could not be fingerprinted; so is a tree holding a name with a newline in
it, which the fingerprint's line records could not carry unambiguously. The prepared tree is removed at the pool's end
only while it is, by identity, the tree the pool made; a directory a callback put at its path
stays and is reported (status 2). A `prepare` that moves the workdir away and
puts another directory at its path stops the pool (status 2) and nothing at that path is
removed, by the CLI either; the workdir is checked the same way before every row's directory
is made, so a callback that does the swap between rows stops the pool too. (On a platform
with no `stat` form, a timestamp change within the minute `ls` shows is the one metadata change
the fingerprint does not see.) A `SHMUTANT_STREAM` file is checked at the end not only to be the
file the records went to but to hold, past what was there when it was opened, exactly the
records the pool wrote, and the bytes that were there when the pool opened it are unchanged: a
callback that truncates, overwrites (in place, within old or new records) or appends to it is a
harness error (status 2). Each identity, length and checksum the pool takes of the workdir, a
directory it made or the stream is read whole: one it cannot read refuses the pool (status 2)
or fails the check it was for, and never matches another that could not be read. The rewrite of a row's target is
pinned to the target's directory and re-checked to be inside the tree from there, so a
concurrent callback that swaps a directory component of a sibling's clone for a link cannot
redirect it (that row is `unprepared`). A run that renamed its clone away and put another
directory at the path gets `unprepared` (`swapped`) whether or not `SHMUTANT_KEEP=1` keeps the
tree: only the removal waits on that setting. Both callbacks must be functions or
executables (an executable named by a relative path is resolved to its absolute physical path
when the pool starts, so a `prepare` that changes the working directory does not change which
program runs): an alias, which cannot be called by name, and a builtin (`exit` or `return` would
end or leave the pool's shell) are refused (status 2). A row's target is read again after its
run — content, mode, owner, size and exact mtime — and sampled the same way every half second
by the watchdog while the run is alive (with a timeout set), and must be exactly what the pool
wrote: a callback that rewrites it during the run (a concurrent callback reaching into another
worker's clone, say), even one that puts the mutant back before returning, makes the row a
harness error (status 2), never a verdict on code that was not the mutant. So does a read of it
that fails at any stage (`ls` and its `awk`, `stat`, `cksum`), whatever it printed before
failing: a fingerprint missing a stage would match another missing the same one. That is the whole
of what the pool can do here: callbacks in one pool run as one user and can reach one another's
clones, so they are trusted not to; a suite whose callbacks must be mutually untrusted runs
with `SHMUTANT_JOBS=1`, and a rewrite shorter than a watchdog poll with its timestamps forged
is not seen. A clone that a callback renamed away and replaced is not removed (the pool reports
a tree left behind), and the CLI's completion marker inside a replaced workdir is left alone. A caller's function named
`builtin` is removed when the file is sourced and again, from posix mode where no name can
stand in for the removal, before each shadow check; every other function named after a builtin
the harness relies on (`return` included) is refused, the refusal returning through `builtin`;
the CLI removes every function of a builtin's name planted before it ran (`BASH_ENV`). From the moment
`prepare` returns until the pool is done, the shell's CHLD, DEBUG, RETURN and ERR traps are
held (saved, disarmed, put back at the end — RETURN and DEBUG as the pool's outer function
returns, from its own RETURN trap, once the pool's status is settled): a handler `prepare` left
cannot run inside the pool nor change what it returned. A setting the caller made `readonly` is accepted when it is already canonical (a plain
decimal; for `SHMUTANT_STREAM`, an absolute physical path) and refused with status 2 otherwise,
never assigned. `SHMUTANT_SELECT` is set by the pool for every run, so a readonly one is
refused (status 2) before any worker starts. Inside `shmutant_pool`, `shmutant_copy_tree` and
`shmutant_mutate` the shell's `expand_aliases` is off (bash parses a command substitution when
it runs it, so a caller's alias would otherwise reach the library at run time); callbacks run
there too, with the bodies they were given when defined; the caller's setting is put back on
return. `localvar_inherit` is off there as well, callbacks included, and put back on return:
with it on, every `local` in the library would take the value and the attributes (all but
nameref, which bash does not hand down) of your variable of the same name. A `prepare` that turns it on has it turned off again as it returns,
and the setting the pool hands back is the one it was called with; a `run` that turns it on
keeps it for its own commands only. A callback that needs the option turns it on inside its own
functions. The switch holds against your settings, not against your traps: until `prepare`
returns, and throughout the two helpers, a RETURN or DEBUG trap of yours that `functrace` hands
to functions still runs between the library's commands, and a handler that turns either option
back on has undone the switch. Without the option, an attribute you gave a variable of your own (`declare -i`, an
array, a nameref) does not reach the names the pool and the two helpers assign: each is declared
by the library before it is assigned, so your variable is neither written nor read in its place
(the `SHMUTANT_*` globals are the library's own state). The CLI turns the
option off for its own process, where `BASHOPTS` or a `BASH_ENV` file could have set it, and
declares the scratch names it assigns there, so an integer or nameref attribute a `BASH_ENV` file
gave a writable variable of one of those names does not reach them. It refuses to run (status 2)
when that file made `s`, the name its sampler keeps its state in, readonly; a readonly variable of
another name the CLI declares is not checked. The two helpers also make the pool's shadow check on entry and refuse (status 1) a
shell whose function stands in for a builtin they rely on. All three, the pool included,
refuse first (status 2 for the pool, 1 for the helpers) a shell that made one of the names they
keep their own state in readonly: bash refuses a local over a readonly global, and the assignment
that follows would end a non-interactive caller's shell. The names checked are every name the harness declares local
anywhere the entry point runs, the pool's workers included (a readonly global reaches a
subshell too), and every `SHMUTANT_*` global it keeps its bookkeeping in; the settings you own
are canonicalised instead, as above. `shmutant_reset`, `shmutant_target` and `shmutant_mut`
make the same check on the table's own arrays (status 2), and sourcing the file refuses (status
2) a shell that made one of the names it assigns when sourced, or keeps its bootstrap state in,
readonly. The suite checks the lists against
the source. That check uses no `set`, no
`return` and no local of its own, so a caller's function of those names cannot make it loop or
answer wrong before the shadow check refuses it; and the status `prepare` returns arrives as a positional parameter, so a `prepare` that made the pool's status name
readonly is refused (status 2) rather than ending the shell. A `prepare` that declares one of the
pool's own names readonly (`readonly n=…`, say — dynamic scope reaches the pool's locals) is
reported (status 2), never assigned; one that turns POSIX mode on is refused after it returns,
as the pool refuses it at entry. On Linux the process table is read through a glob over
`/proc`, with the caller's `GLOBIGNORE` cleared around it.

```sh
# test/mutants.sh
prepare() { shmutant_copy_tree "$SHMUTANT_PLAN_DIR/.." "$1"; }
run()     { bash "$1/test/run.sh"; }

shmutant_target lib/common.sh
shmutant_mut 'a leaf already present no longer blocks' \
  '| select( present($p) )' \
  '| select( false )' \
  'must refuse the whole fragment'

shmutant_target install.sh
shmutant_mut 'a below-floor CLI is written to anyway' \
  '[ "$major" -ge 5 ] ||' \
  'true ||' \
  'refuses a below-floor CLI'
```

Rules a row must satisfy, all enforced when the row is appended or the pool starts:

- literals only, never regexes, each matched within a **single** line; the file's mode and
  final-newline shape are preserved so the literal is the only change;
- the old literal starts at **exactly one** position in its target, overlapping starts counted
  (`aa` starts twice in `aaa`). The pool counts it in the prepared tree when it starts, and a
  row whose literal starts at more than one position is refused, every such row named: the
  rewrite takes the first, which may not be the copy the row means. Lengthen the literal until
  it occurs once. One that occurs nowhere is not refused; its row is scored `unapplied`;
- the old literal is non-empty, contains no newline, and differs from the new one;
- the target file is relative to the tree root, carries no `..` component, and exists in the
  prepared tree as a regular file with one hard link (a link count that cannot be read is refused
  too), and no regular file anywhere in the
  prepared tree has more than one (the clone would give each name its own inode; a fixture
  written through one name and read through another would then differ from the tree `prepare`
  built) — a symlink, a path whose physical location
  lies outside the tree because a directory component is a symlink, or a multiply linked file is
  refused, as is a directory component that is an absolute symlink, a chain of links ending in
  one, or a chain that leaves the tree at any point, even to come back; a relative symlinked
  directory that stays inside the tree resolves to the real file);
- the witness is non-empty.

A refused declaration is counted, and a pool whose table carries one exits 2 rather than running
the rows that happened to be valid.

### Checks the plan makes itself

A plan can refuse a row on its own grounds with `shmutant_refuse <reason>`: it reports the
reason, counts as a refused declaration, so the pool exits 2 before anything runs, and returns
2, as a refused `shmutant_mut` does. Every call refuses, one without a single non-empty reason
included. Call it while the plan loads, or from `prepare`, which may declare rows too. The count
lives in the shell that calls it: a call from a subshell, a command substitution or `run` is
reported and then lost.

shmutant cannot read a suite's structure, so a check that needs it belongs in the plan. Here,
a row is refused when its witness does not appear in the source of the unit its selector
selects, in a suite shaped like section 3's, whose assertion labels are written out inside each
`if shmutant_selected '<unit>'; then … fi` block. Selecting that unit could never show such a
witness, and the run would only report it as `survived` or `accidental` after a full clone and
run:

```sh
# test/mutants.sh — rows go through mut_checked; the suite is test/run.sh
suite="$SHMUTANT_PLAN_DIR/run.sh"
# in_unit <unit> <witness> — <witness> appears in the source of <unit>'s block as a whole token:
# what borders it is ASCII whitespace or punctuation other than _ - and ., as a verdict requires
in_unit() {
  SUITE_UNIT="if shmutant_selected '$1'; then" SUITE_WITNESS="$2" command awk '
    function edge(c) { return c == "" || index(SEP, c) > 0 }
    BEGIN { w = ENVIRON["SUITE_WITNESS"]; if (w == "") exit
            SEP = " \t\r\f\v!\"#$%&()*+,/:;<=>?@[\\]^`{|}~" sprintf("%c", 39) }
    $0 == ENVIRON["SUITE_UNIT"] { on = 1; next }
    on && $0 == "fi" { on = 0 }
    on { for (o = 1; (i = index(substr($0, o), w)) > 0; o = i + 1) {
           i += o - 1
           if (edge(i > 1 ? substr($0, i - 1, 1) : "") && edge(substr($0, i + length(w), 1))) found = 1 } }
    END { exit !found }' "$suite"
}
# mut_checked — shmutant_mut's arguments; the selector defaults to the witness, as there
mut_checked() {
  # a wrong argument count goes to shmutant_mut, which refuses it, before $4 is read (set -u)
  [ "$#" -ge 4 ] && [ "$#" -le 5 ] || { shmutant_mut "$@"; return; }
  in_unit "${5:-$4}" "$4" ||
    { shmutant_refuse "row '$1': witness [$4] is not in unit [${5:-$4}] of $suite — selecting it could never show it"; return; }
  shmutant_mut "$@"
}

shmutant_target lib/common.sh
mut_checked 'removal drops operator edits' 'keep=1' 'keep=0' 'removal keeps operator edits'
```

The block it reads opens with the exact line `if shmutant_selected '<unit>'; then` and ends at
the first `fi` alone at the start of a line, so every `fi` nested inside it is indented. In a
block of that shape the check refuses a row only when the block's source holds its witness
nowhere as a whole token, by the rule a verdict applies to a red line: a witness the block holds
only inside a longer label (`parse-empty` in `parse-empty-list`) could never be carried by a
line it prints. A suite that builds its labels at run time (from a variable, say) needs a check
of its own. So does one whose blocks are shaped
otherwise (other quoting, indentation or spacing, an unindented inner `fi`, a unit name holding
an apostrophe): the check finds no block, or too short a one, and refuses the row. A suite file
that cannot be read refuses every row.

```sh
bash scripts/shmutant.sh run test/mutants.sh                # from the repo root
bash scripts/shmutant.sh run test/mutants.sh --jobs 4 --keep --workdir /tmp/mut
```

Or, as a library inside an existing suite:

```sh
. scripts/shmutant.sh
shmutant_target lib/common.sh
shmutant_mut ...
shmutant_pool "common-lib" "$work/mut" prepare run 6; rc=$?
[ "$rc" -eq 0 ] || bad "mutation pool failed ($rc)"
```

Capture the status on its own line, as above. Bash ignores `set -e` everywhere inside a function
that is the left side of `||` or `&&`, or the condition of `if`, so `shmutant_pool … || bad`
would also switch off a `set -e` inside your `prepare`; nothing inside the pool can undo that.
A `prepare` that must not continue past a failure should return non-zero explicitly.

## 5. Consume the verdicts in CI

Everything on stdout is a tab-separated record; prose goes to stderr.

```sh
bash scripts/shmutant.sh run test/mutants.sh > mutants.tsv; rc=$?
awk -F'\t' '$3 == "row" && $4 != "killed" { print $4 ": " $5 " (" $9 ")" }' mutants.tsv
exit "$rc"
```

Capture the status before the `awk`, and never put `shmutant` on the left of a pipe without
`pipefail`: the pipeline's status would be `awk`'s. Exit 0 means every row was killed; 1 means
at least one was not; 3 means a pass filtered by `SHMUTANT_ONLY` (or `--row`) killed every row it
ran, which says nothing about the rows it did not run; 2 means the harness did not run (a refused declaration, by
`shmutant_mut` or by the plan's `shmutant_refuse`, an old literal that occurs more than once in
its target, empty table, prepare failed, a target missing from the tree or a symlink, a root
outside the workdir, a stream write failure, `SHMUTANT_COUNTS=1` without the baseline, a
`SHMUTANT_ONLY` name that no row, or more than one row, declares).
Keep `SHMUTANT_KEEP=1` and `--workdir` on a CI failure to upload `mut-<n>/output` as an
artifact: it is the full output of the run that produced the verdict. A `--workdir` you supply
is never removed; the pool's `base-<n>`, `mut-<n>` and `pristine` entries inside it are recreated
as this run uses them. An entry it does not use is left as an earlier pass made it: the
`mut-<n>` of a row a filtered pass did not run, and every `base-<n>` past this run's baseline
runs (a filtered pass runs fewer). So only a `mut-<n>` whose row has a record in this run's
stream is this run's, and of the `base-<n>` entries only the first, one per baseline record in
it, in the order of those records. Those entries are only ever removed from a workdir shmutant marked as its own on
first use (a `.shmutant` file holding exactly the line `shmutant workdir`, its newline included,
and nothing else): a directory that already holds entries by those names and no marker, or a
`.shmutant` of the caller's own with anything else in it, is refused, not emptied. Each worker reports its verdict on a descriptor the pool opened
before the worker forked, on a file with no name; nothing planted in a worker directory, by that
worker or by a sibling, can stand in for it, and a worker that did not exit normally is `lost`. A relative `TMPDIR` is resolved where the CLI was invoked, before the plan runs (a plan or
`prepare` may change directory). A workdir the CLI created for itself is removed unless `--keep`, read-only trees
included; one that cannot be removed is reported and the run exits 2. What the plan file or a callback
left running (a helper backgrounded from the plan, a service `prepare` started) is ended with
KILL when the run ends, whether the pool completed or the plan left early: the plan runs in a
process group of its own, held until then and ended by a guarded freeze, as a run's group is (a hang-up taken by a substitution of the plan or of `prepare` stays in that group: the plan's shell reads its own group first, as a run's wrapper does), and its descendants are sampled twice a second while
it lives, so one that left the group (a new session) before the subshell ended is still ended,
by the identity it had when seen. The plan reads no terminal (its standard input is `/dev/null`).
A process that detached within half a second of forking is out of reach, as for a timed-out run.

## 6. Tuning

| Variable | Default | Use |
|---|---|---|
| `SHMUTANT_JOBS` | CPU count | Worker budget, a positive integer. The pool's cap (argument 5, default 8, validated the same way) still applies. |
| `SHMUTANT_TIMEOUT` | 300 | Seconds per run before the run is killed. The kill freezes the tree first (SIGSTOP the root, then every descendant found, until a pass finds nothing new), adds every descendant the watchdog saw while the run was alive (snapshotted twice a second), and then sends KILL. There is no TERM and no grace, so a test runner's TERM handler does not run: after a deadline nothing is given time to handle anything. Part of the tree can still run for an instant: a stopped process group whose last parent outside it is killed first is orphaned, and the kernel sends it SIGHUP and SIGCONT before its own KILL lands. A hang-up taken inside a run stays in the run's process group, whoever sends it: bash sends SIGHUP to the group it has recorded for the jobs of a command or process substitution when that substitution is hung up, and the wrapper the run executes in reads its own group first, so the group bash signals is the run's and never the pool's (which is also why `$-` inside `run` does not show `m`: job control is not active there). The run's watchdog reads its own group first as well: a freeze of the worker's tree stops the watchdog's group and KILLs its runner, the kernel then hangs that group up and continues it, and a snapshot the watchdog was taking would otherwise send the hang-up on to the pool's group. Once the run's wrapper and watchdog are started, the shell that ran them turns job control off, so nothing it starts after the run (the freeze of what the run left) leads a group of its own: one that did would carry the pool's group as the one bash recorded, and a freeze of the worker's tree that stopped it, then KILLed that shell, would have the kernel hang it up and its substitution send the hang-up on to the pool's group. A run the hang-up ends returns status 129 and is scored by the usual rules, which is `aborted` unless `SHMUTANT_RED_STATUS` is 129; one that handles the signal and goes on is scored by what it then does. When a run returns normally, whatever it backgrounded is ended the same way before its verdict is accepted: its descendants are recorded on return, on `exit`, and by an EXIT trap of the wrapper the run executes in (a run that removes that trap and leaves through `builtin exit` or a signal to itself has dismantled the wrapper on purpose). The run's process group is kept in being by a holder process until that cleanup is over, so the group is ended by number even where `ps` can identify nothing. A holder that `ps` identified when its run started but cannot identify now is not shown to be the holder, and its group is not killed: a stranger given its number would look the same. A group whose holder has gone by the time of the KILL is not killed, since its number may be someone else's by then: it is continued while a process of the run is still in it, or while the freeze stopped it without recording every member (the holder was then kept stopped, so only a kill from outside ends it), and otherwise sent nothing. The holder ends by itself once nothing of its run is left, so a run killed from outside before that cleanup (a deadline or an interrupt one level up, as when shmutant mutation-tests a suite that itself runs shmutant) does not leave it behind. A run whose runner is killed from outside (a KILL to a pool's tree or group, which leaves nobody to cancel the run's watchdog or release its holder) is ended by that watchdog, with a deadline or without one: on every poll it looks for its runner by pid and start, and once the runner has gone, or `ps` shows it a zombie, it freezes and KILLs the run's tree and group as at a deadline, reports none, and ends, so neither it nor the holder outlives the run. A runner it cannot identify (no start could be read when the run began, or none can be read now) is taken to be still there, and so is one whose wall-clock start has moved exactly as far as the watchdog's own (a clock step); the watchdog then stays for as long as that runner's number is in use. Each read of the process table that look makes is given up on after a second (six, should the read's own helper not answer) and is then one that could not be made, and each read of the watchdog's twice-a-second snapshot after five seconds (ten), that pass then seeing nothing new, so a `ps` that stalls holds neither the look nor the deadline for good. Nor does it hold the freeze that follows, at a deadline as here: each read of the process table that the shell doing a freeze makes is given up on after ten seconds (fifteen, should the read's own helper not answer) and is then a table it could not read, and so are the look at the run's holder just before the freeze and the read behind the listing a deadline prints, which is then left out. So a `ps` that never answers holds a freeze for ten seconds a read (minutes in all, over the two dozen or so reads such a freeze makes), never for good. A run whose freeze gave up on a read, whichever read it was, is scored `unsettled`; one that only gave up on that look or on the listing, which are no read of the freeze, is not. Each give-up is also said on the pool's stderr (the CLI's, where the CLI ends its plan's group). A freeze that cannot record a give-up on its run's own channel says that too and tells the pool, and the pass is then a harness error (exit 2) whose row is scored `unsettled`, whatever verdict its run then reached: the run is not scored without it. Once a freeze has a give-up to report, the record, or the word to the pool, is written before anything is said, so a word that blocks on a stderr with no room left (its reader no longer draining it) holds the freeze there but cannot keep the give-up from being recorded. Writes to stderr are not bounded: a stderr that is already full can hold a run's end before any give-up, at the listing a deadline prints, as it holds every write of shmutant's to stderr. A descriptor that is closed, or a value that is no descriptor number, is a write that failed. Where neither the run's channel nor the pool's can be written, the give-up is only said, with the words that its verdict may be accepted: when both writes delivered nothing and a whole verdict then reaches the pool, that verdict is accepted. That takes a give-up (a `ps` that stalls, or one that ends with status 124), a failed write on the run's channel, and a failed write on the worker's channel that no longer fails when the verdict is written there. What the pool then scores is what whole lines reach it: a write that fails partway can leave part of a line on the worker's channel, which joins the next line the worker writes there (a baseline's count line, or the verdict) and makes that line unreadable, a run with no readable verdict being `lost`; and another give-up of the same run whose word does reach the pool makes the row `unsettled` when a readable verdict reaches it too. A channel closed before a freeze began is one that freeze writes nothing to, so a closed run's channel sends its give-ups to the pool. What the freeze can then show nothing about is treated as it is wherever the process table cannot be read: a run's group is ended by number only where no start of its holder was ever read, and is otherwise continued (above), which can leave what the run started running past its end. Where starts are read from the wall clock, a process at the runner's number that is younger than the watchdog itself, by more than the second elapsed time resolves, is never taken for the runner. The watchdog is started before the callback is let go, so no run starts without one: a runner killed before that leaves a callback that never ran. No `ps` outside a freeze waits for good either, deadline or none. Each `ps` the runner runs for its holder's start and its run's, before the callback is let go, is given up on after five seconds (ten, should the read's own helper not answer); each one behind the run's own snapshots of what it leaves (on return, on `exit` and in the wrapper's EXIT trap), the pool's read of each worker's start as it spawns it, the CLI's reads of its plan subshell's start and of that subshell's holder, and the plan subshell's last snapshot as it leaves, after ten (fifteen); and each one behind the CLI's twice-a-second sample of the plan's descendants after five (ten). These are bounds on one `ps`, not on a whole read. Where starts come from `/proc` a snapshot runs one `ps`, the listing of descendants. Elsewhere, until it is known whether `ps` prints `lstart`, a start can run up to three (the start itself, a look at what `ps` prints, its elapsed time) and a snapshot up to five; a look that is given up on runs nothing behind it, so a snapshot that no `ps` answers runs two. A snapshot holds its shell for as many bounds as it runs `ps` that do not answer, and the CLI's sampler then samples that much less often than twice a second. A start given up on is one that could not be read, and a snapshot or a sample given up on records nothing. None of these is a read of a freeze, so none makes a run `unsettled`, and none says whether `ps` prints `lstart`: that is left for a read that answers to tell. Its watch ends when the run returns: the runner then cancels it and ends what the run left behind itself, and a runner killed in the course of that leaves those processes, and the holder for as long as they last. Every freeze is guarded, so a supervisor's TERM, a grace period, then KILL (`timeout -k`, a CI cancellation, an agent harness) landing on the shell doing it cannot leave the run stopped for good. Before its first stop, that shell starts a guard in a process group of its own and outside the process tree of every shell above it, out of reach, as the holder is, of a kill sent to the tree or the group the supervisor started. That reach does not hold under a Linux supervisor that is itself a subreaper (`PR_SET_CHILD_SUBREAPER`) and kills its own subtree: an orphan goes to the nearest subreaper rather than to init, so the guard and the holder stay inside the tree that supervisor walks, and its kill reaches them with the rest; what the run then leaves stopped is whatever that kill misses. The guard does not detect this case. It tells the guard of each process, and of the run's group, before stopping it, and of each member of the stopped group, with its start, then that it has told every one, before letting the holder go. If the shell is killed before its KILL (seen when its records end, or, while a helper of its own still holds them, at its next look for that shell, once a second plus the process-table reads that look takes, each given up on after ten seconds, or fifteen should the read's own helper not answer), the guard first stops every process it was told of, and the holder, so none can end and give its number away before it is signalled, then KILLs every one still the process recorded, and the group while its holder is shown to be the holder. Anything else it was told of is continued, never killed, since a stop may have reached that number; and a group whose holder is not shown is never killed: it is continued while its number is shown to be the run's (its holder still there, stopped and in the group, but impossible to check, or a process it verified still in it), and also while the guard was not told every member stopped there (the shell went before it could tell them, or could not read them), since such a member is reached through the group alone. A group whose every member it was told, each then killed or continued by its number, is sent nothing unless its number is shown to be the run's as above. Every member is every one the shell's two reads of the group show: a stopped child that its parent, outside the group, moves out of it across both reads and back after them is never told, and stays stopped if its holder is then gone. So once the guard acts no group a freeze stopped is left stopped (when it cannot act, below), but for a member the shell's reads did not show (just above), and the most it sends a group it cannot show to be the run's is a CONT: a holder it cannot identify is never taken for the holder, even one the freeze kept stopped, since a stranger given its number after a kill from outside, stopped by the guard's own stop, would look the same. A holder not shown to be the holder is continued, never killed. Where starts are read from the wall clock (no `/proc` and no `ps -o lstart`), one that no longer matches cannot tell a clock step from a reused pid: a holder still there carrying one is a holder impossible to check, and a freezing shell carrying one is taken to be still there while it is exactly as much older than the guard as it read itself to be when it told the guard its start (the clock's step, which ages neither, and through which neither can have been replaced), so the guard does not act while it may still be freezing; a start that moved alone is another process at that number. Such a start is the clock, read on each side of the `ps` it comes from, less the elapsed time that `ps` printed: it is known to within the seconds between those two readings and the one second elapsed time resolves, so a `ps` that is slow does not make a live process look like another one, and a read the clock moved more than ten seconds across, or stepped back across, gives no start and is taken as a process table that could not be read. Each process-table read the guard makes gives up after ten seconds (fifteen, should the read's own helper not answer) and is then a table it could not read, so a `ps` that stalls cannot keep a guard that is acting from finishing: what it can then verify nothing about is continued, and so is a group it can show nothing about, unless it was told every member of it. Its look for the freezing shell is no exception the other way: a shell it cannot read the state of is taken to be still there, so while a helper of that shell holds its records open and that shell's number is still in use (a zombie not yet reaped, or a number reused), a process table that stays unreadable keeps the guard waiting, and what the freeze stopped stays stopped, for as long as all three last: acting then could let go what that shell, still freezing, goes on to KILL by number. At the KILL that ends a freeze, whatever is signalled on a check (a process the last walk finds, the holder) is first told to the guard and stopped, then checked, so the check cannot go stale before the signal. That KILL names each process once and the group after every process, its holder only through it, so nothing is named by a number a signal before it in the same KILL may have freed. A holder shown not to be in its group (its members read) is let go, and the group is sent nothing, or continued where the freeze could not record its members; where the members cannot be read, the holder is taken to be in its group, as it is by construction. A kill with no guard stops nothing, and checks just before it, which leaves an instant between the check and the signal (the run is scored `unsettled` then). The freeze itself returns only once its guard has gone, killing it through the process group it leads if it has not; a guard still there that cannot be identified (its process table unreadable) is reported instead, never killed by number alone. Outside the wait on a freezing shell it cannot read and a member the shell's reads did not show, both above, nothing is left stopped and no holder is left waiting. Only a kill aimed at the guard itself (a subreaper supervisor's kill of its own subtree among them, above) gets past it, and one that ends every process (a cgroup's, a container's) ends the stopped ones too. Where no guard can be started, nothing is stopped: the tree is killed as it stands, and the run is scored `unsettled`. The holder and each guard are reparented to the system's init (or that subreaper) as they start, which is what keeps them out of the tree, and it reaps them when they end. In a container whose PID 1 does not reap the children it adopts (a bare `tail -f /dev/null`, say), each one stays a zombie, a holder and a guard for every run killed at its end (a row, and its baseline run), so run shmutant there under an init that reaps (`docker run --init`, tini). A clone a run left behind that cannot be removed afterwards is a harness error (exit 2), and so is a `SHMUTANT_STREAM` file that a callback removed or replaced while the pool wrote to it. A run's output is scanned once, streaming, for the red prefix and the witness, so a suite that prints until its deadline costs disk, not memory. Durations in the records are wall-clock spans; a span made negative by a clock set back is recorded as 0.000, never as a malformed number. A process that detached into its own session within half a second of forking is out of reach; that needs cgroups or `setsid`, which this tool does not depend on. Raise the bound for a suite that cannot select; 0 disables the deadline only — the watchdog still snapshots descendants twice a second, so what a run backgrounds is still ended at its return. The deadline is elapsed time as the watchdog sees it, accumulated one poll at a time with each poll's share clamped between its own half-second sleep and five seconds, so a clock set back while a run is alive cannot extend it and one set forward cannot cut it by more than five seconds per poll. |
| `SHMUTANT_BASELINE` | 1 | Run every distinct selector once, uninjected, and require green. Set 0 when the suite was proven green in a previous step. 0 or 1 only. |
| `SHMUTANT_COUNTS` | 0 | Also run the whole suite once, unselected, and require each selection to report, per unit, the assertion count the whole suite reports (section 3). Costs one full suite run per pass, within `SHMUTANT_TIMEOUT`. Needs `SHMUTANT_BASELINE=1`. 0 or 1 only; set and empty is refused rather than read as 0. |
| `SHMUTANT_KEEP` | 0 | Keep every clone and the pristine tree. 0 or 1 only. |
| `SHMUTANT_ONLY` | unset | Run only the rows named, one name per line, each compared whole and case-sensitively with the names the plan declared. `--row <name>`, repeatable, sets it on the command line, replacing a value from the environment. Each name must name exactly one row in the table as it stands before `prepare` runs and again after it returns (`prepare` may change the table or the setting); every name that does not is reported, and the pool exits 2 before `prepare` (or, for a change `prepare` made, before any baseline). Set and empty, an empty name (a blank line, a newline at either end) and a name given twice are refused too. A name holding a newline cannot be given. Only the named rows are cloned, run and recorded, under their declared indices (`mut-<n>`), and only their selectors get a baseline; with `SHMUTANT_COUNTS=1` the unselected reference run is still made, since every selection is compared with it. Every check made on the whole table (targets, hard links, an old literal that occurs more than once) still covers every row. The stream carries a `filter` record, `shmutant 1 filter <label> <selected> <declared>`, before any baseline or row record; the summary's `<rows>` counts the selected rows; the last line carries `— filtered: N of M declared row(s) ran, so this is no verdict on the whole table`; and a pass whose selected rows were all killed exits 3, never 0, even when every row was named. Unset, none of this happens and the stream is what it was before the setting existed. |
| `SHMUTANT_STREAM` | stdout | Append the verdict stream to a file instead. Its directory must exist; it must be a regular file or absent (no symlink, no FIFO), outside the workdir. It is opened once, before any callback runs, and every record goes to that descriptor; a path `prepare` assigns is validated and opened the same way when it returns. A relative path is resolved where the CLI was invoked. |
| `SHMUTANT_DIAG_DIR` | unset | Diagnostics; unset or empty is off. Otherwise an existing directory named by an absolute path with no newline, outside the workdir by its physical name (anything else is refused, status 2); it is replaced by its physical name, its identity is recorded, and it is never made. When a run returns and its process group can no longer be verified as its own (the line "the run's process group could not be verified as its own"), a new directory `holder-gone-<run pid>.XXXXXX` there, private and made by `mktemp`, gets one file, `snapshot`: a UTC timestamp, the run and its directory, its holder, its status, `SHMUTANT_KILL_GROUP` and the whole process table (`ps -A`, each read given up on after ten seconds, or fifteen should the read's own helper not answer). The file is written in that directory, anchored there and checked to sit in the one validated, and renamed into place once written whole: a directory replaced since it was checked gets nothing, and a snapshot that cannot be read or written is removed as far as removing it succeeds. shmutant's own suite, given the same setting (checked the same way), does the same on a HUP, in `suite-hup-<suite pid>.XXXXXX/snapshot`, before it ends the unit it is running, and hides the setting from its units; and on a HUP taken by the shell a unit's pool runs in, in `pool-hup-<pid>.XXXXXX/snapshot`, before that shell ends by it. A directory gone or unwritable by then gets nothing: no snapshot ever changes a verdict, a status or the output. |
| `SHMUTANT_RED_STATUS` | 1 | The exit status that means red, 1 to 255. |
| `SHMUTANT_RED_PREFIX` | `FAIL: ` | The prefix of a red line; must not be empty or contain a newline. |

Every setting is validated before the first run and again after `prepare` returns, since
`prepare` runs in the pool's shell and can assign any of them; the worker count is computed
after that second check, so a `SHMUTANT_JOBS` set by `prepare` is honoured. The pool's own
bookkeeping is protected from a `prepare` that uses ordinary names (`n`, `label`, `wd`) as its
own variables. While workers run, the pool traps INT and TERM to kill every active worker's
process tree, then restores the caller's own traps verbatim and re-delivers the signal. The CLI
does the same around its plan subshell, and removes a workdir it created unless `SHMUTANT_KEEP=1`.
A `SHMUTANT_KEEP=1` assigned inside the plan or `prepare` is honoured by the CLI's cleanup too,
also when the plan leaves while loading (an `exit`, a failure under its own `set -e`): the plan
subshell reports the value in force as it ends, ahead of any EXIT trap the plan installed or
removed while loading, and before an `exec` that would replace the subshell without one (the
pool reports for itself afterwards). A baseline run that exits with a
status that is neither green nor red is recorded as `aborted`, not `red`.

## 7. Migrating a `check-lib.sh`-style harness

The predecessor API and its shmutant equivalent:

| Before | After |
|---|---|
| `check_mut <name> <old> <new> <witness>` | `shmutant_mut <name> <old> <new> <witness> [select]` |
| `check_mutation_pool <label> <workdir> <prepare> <run> <cap>` | `shmutant_pool <label> <workdir> <prepare> <run> [cap]` |
| `check_mutate_literal <file> <old> <new>` | `shmutant_mutate <file> <old> <new>` (same exit codes) |
| `check_mut_reset` | `shmutant_reset` |
| one prepare function per target file | `shmutant_target <file>` before the rows for that file |
| prepare prints the file to mutate, per row | prepare builds the tree once and prints its root (or nothing) |
| `run <copy-dir>` | `run <root> <select>` |
| scores into the caller's pass/fail counters | returns 0/1/2 and emits the verdict stream |

Steps, in the order that keeps the pass green throughout:

1. **Swap the harness, keep the shape.** Replace the four calls, add one `shmutant_target`
   line per group of rows, collapse the per-target prepare functions into one that builds the
   tree and prints its root. Let `run` ignore its second argument. Every row should still be
   killed, at the old speed.
2. **Point `shmutant_pool` at the tree, not at `.git`.** Use `shmutant_copy_tree` or copy only
   the directories the suite reads.
3. **Group assertions into selectable units.** Wrap each group of assertions that a row targets
   in `if shmutant_selected '<unit>'; then … fi`, and prefix that group's `FAIL:` lines with the
   unit name. Fixture setup the group depends on stays outside the guard. Do this one file at a
   time; a unit the suite does not yet guard simply runs on every selector.
4. **Pass the selector through.** `run` exports `SHMUTANT_SELECT` already; the suite only has to
   read it. Rows whose witness is not a unit name get a fifth argument naming the unit.
5. **Watch the `accidental` column.** Narrowing the run makes a witness that used to match a
   different assertion's echo show up as `accidental`. Each one is a row whose claim was never
   true; fix the witness, not the verdict.
6. **Drop the counters.** `shmutant_pool` returns 1 when any row was not killed, so the wrapper
   becomes `shmutant_pool …; rc=$?` followed by `[ "$rc" -eq 0 ] || bad "…"` (never
   `shmutant_pool … || bad`, for the errexit reason in section 4), and the stream carries the
   per-row detail CI used to parse out of prose.

## 8. What shmutant does not do

- It does not generate mutants from operators. Rows are literal and hand-written, which is what
  has been proven in production; an operator model can be layered on top later, deliberately.
- It does not measure line coverage. The coverage map is the table: every row names its
  witness and its selector.
- It does not require `jq`, `bats`, or any framework. It requires bash 5.3.
