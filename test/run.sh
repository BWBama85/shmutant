#!/usr/bin/env bash
# shmutant's own suite. Every unit is a `t_*` function; SHMUTANT_SELECT narrows the run to one
# of them, which is how test/mutants.sh targets each row at the unit that claims to cover it.
#
# Exit: 0 every selected unit passed; 1 a unit failed (each failure prints `FAIL: <unit>: …`);
# 2 the harness failed, saying why on stderr; among the causes, ps cannot run here (checked before
# any unit runs) or no unit matched the selection, each reported in one `run.sh: …` line.

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=../shmutant.sh
. "$here/../shmutant.sh" || exit 2
SHMUTANT="$here/../shmutant.sh"

# The suite's own hang-up snapshot goes where SHMUTANT_DIAG_DIR says (suite_diag_snapshot); no unit
# or pool it runs inherits the setting, since several reach the snapshot points on purpose.
SUITE_DIAG_DIR="${SHMUTANT_DIAG_DIR:-}"; SUITE_DIAG_ID=""; export -n SUITE_DIAG_DIR SUITE_DIAG_ID
unset SHMUTANT_TIMEOUT SHMUTANT_JOBS SHMUTANT_KEEP SHMUTANT_STREAM SHMUTANT_BASELINE \
  SHMUTANT_RED_PREFIX SHMUTANT_RED_STATUS SHMUTANT_COUNTS SHMUTANT_COUNTS_FD SHMUTANT_DIAG_DIR SHMUTANT_DIAG_ID \
  SHMUTANT_ONLY

# --- assertions: every failure names the unit, so a witness is a unit name ----------------------

_unit=""; _failed=0
fail_() { printf 'FAIL: %s: %s\n' "$_unit" "$*"; _failed=1; }
eq()    { [ "$1" = "$2" ] || fail_ "$3: got [$1] want [$2]"; }
has()   { case "$1" in *"$2"*) ;; *) fail_ "$3: missing [$2] in [$1]" ;; esac; }
hasnt() { case "$1" in *"$2"*) fail_ "$3: unexpectedly contains [$2]" ;; *) ;; esac; }
rc_is() { [ "$1" -eq "$2" ] || fail_ "$3: rc $1, want $2"; }
# n_found <find arguments…> — how many entries find reports. A failed stage (find, wc or tr) prints
# `unreadable` and fails: an empty count would read as none found.
n_found() {
  local n
  n="$(set -o pipefail; find "$@" | wc -l | tr -d ' ')" && [ -n "$n" ] && printf '%s' "$n" && return 0
  printf 'unreadable'; return 1
}
# pick_sampler <suite pid> <wrapper pid> <process table> — the child of <suite pid> in the table
# (`pid ppid` lines) that is not <wrapper pid>. Fails, printing nothing, on a wrapper that is not
# a pid, an empty table or a selection that failed: an empty wrapper pid excludes no child, and
# the wrapper would be picked in the sampler's place.
pick_sampler() {
  local s
  case "$2" in ''|*[!0-9]*) return 1 ;; esac
  [ -n "$3" ] || return 1
  s="$(printf '%s\n' "$3" | awk -v s="$1" -v w="$2" '$2 == s && $1 != w { print $1; exit }')" || return 1
  case "$s" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s' "$s"
}

# --- fixtures ----------------------------------------------------------------------------------

# mk_toy <dir> — a two-function library and a selectable test script with three units.
mk_toy() {
  mkdir -p "$1"
  cat > "$1/lib.sh" <<'EOF'
add() { echo $(( $1 + $2 )); }
is_even() { [ $(( $1 % 2 )) -eq 0 ]; }
EOF
  cat > "$1/test.sh" <<'EOF'
#!/usr/bin/env bash
. "$(dirname "$0")/lib.sh"
sel="${SHMUTANT_SELECT:-}"; n=0; rc=0
want() { if [ -z "$sel" ] || [ "$sel" = "$1" ]; then n=$((n + 1)); return 0; fi; return 1; }
if want add-works; then [ "$(add 2 3)" = 5 ] || { echo "FAIL: add-works: got $(add 2 3)"; rc=1; }; fi
if want even-works; then is_even 4 || { echo "FAIL: even-works: 4 is even"; rc=1; }; fi
if want uncovered; then :; fi
[ "$n" -gt 0 ] || exit 2
exit $rc
EOF
}
toy_prepare() { shmutant_copy_tree "$TOY" "$1"; }
toy_run() { bash "$1/test.sh"; }

# mk_counted_toy <dir> — mk_toy's library under a suite that also reports, for each unit it ran,
# `<unit>\t<assertions>` on SHMUTANT_COUNTS_FD. Its environment bends it: TOY_DEPENDENT=1 makes
# even-works run its second assertion only after add-works ran, so a selection of even-works alone
# runs fewer; TOY_LINE is written, raw, in place of each count line of a selected run (without its
# newline when TOY_NO_NL=1, twice when TOY_TWICE=1); TOY_NUL=1 writes `add<NUL>-works<TAB>1` there
# instead, TOY_NUL=sep `add-works<NUL>1`; TOY_SILENT=1
# (a selected run) and TOY_FULL_SILENT=1 (the unselected one) report nothing; TOY_SPLIT=1 makes the
# unselected run report each assertion on a line of its own; TOY_FULL_RED=1 fails the unselected run.
mk_counted_toy() {
  mk_toy "$1"
  cat > "$1/test.sh" <<'EOF'
#!/usr/bin/env bash
. "$(dirname "$0")/lib.sh"
sel="${SHMUTANT_SELECT:-}"; n=0; rc=0; state=""
want() { if [ -z "$sel" ] || [ "$sel" = "$1" ]; then n=$((n + 1)); return 0; fi; return 1; }
count() {
  local i
  [ -n "${SHMUTANT_COUNTS_FD:-}" ] || return 0
  if [ -n "$sel" ]; then
    [ -z "${TOY_SILENT:-}" ] || return 0
    if [ "${TOY_NUL:-}" = sep ]; then printf 'add-works\0%s\n' 1 >&"$SHMUTANT_COUNTS_FD"; return 0; fi
    if [ -n "${TOY_NUL:-}" ]; then printf 'add\000-works\t1\n' >&"$SHMUTANT_COUNTS_FD"; return 0; fi
    if [ -n "${TOY_LINE+x}" ] && [ -n "${TOY_NO_NL:-}" ]; then printf '%s' "$TOY_LINE" >&"$SHMUTANT_COUNTS_FD"; return 0; fi
    if [ -n "${TOY_LINE+x}" ] && [ -n "${TOY_TWICE:-}" ]; then printf '%s\n%s\n' "$TOY_LINE" "$TOY_LINE" >&"$SHMUTANT_COUNTS_FD"; return 0; fi
    if [ -n "${TOY_LINE+x}" ]; then printf '%s\n' "$TOY_LINE" >&"$SHMUTANT_COUNTS_FD"; return 0; fi
  else
    [ -z "${TOY_FULL_SILENT:-}" ] || return 0
    if [ -n "${TOY_SPLIT:-}" ]; then for (( i = 0; i < $2; i++ )); do printf '%s\t1\n' "$1" >&"$SHMUTANT_COUNTS_FD"; done; return 0; fi
  fi
  printf '%s\t%s\n' "$1" "$2" >&"$SHMUTANT_COUNTS_FD"
}
[ -n "$sel" ] || [ -z "${TOY_FULL_RED:-}" ] || { echo "FAIL: everything: the unselected run fails"; exit 1; }
if want add-works; then
  a=1; [ "$(add 2 3)" = 5 ] || { echo "FAIL: add-works: got $(add 2 3)"; rc=1; }
  state=ready; count add-works "$a"
fi
if want even-works; then
  a=1; is_even 4 || { echo "FAIL: even-works: 4 is even"; rc=1; }
  if [ -n "$state" ] || [ -z "${TOY_DEPENDENT:-}" ]; then a=$((a + 1)); is_even 6 || { echo "FAIL: even-works: 6 is even"; rc=1; }; fi
  count even-works "$a"
fi
[ "$n" -gt 0 ] || exit 2
exit $rc
EOF
}

# looks_bound <who> <looks> — true for <looks> a decimal from 1 to 9999 without leading zeros; else
# say so for <who> on stderr and return 1. The bound every wait helper here takes.
looks_bound() {
  [[ "$2" =~ ^[1-9][0-9]{0,3}$ ]] || { echo "$1: looks must be 1 to 9999, got [$2]" >&2; return 1; }
}

# wait_for <file> [<looks>] — block until <file> exists, looking at most <looks> times (100 when not
# given) a tenth of a second apart; 1 on expiry, 2 for <looks> that is not a decimal from 1 to 9999
# without leading zeros (an empty one included), whether or not <file> exists.
wait_for() {
  local i=0 looks="${2-100}"
  looks_bound wait_for "$looks" || return 2
  until [ -e "$1" ]; do i=$((i + 1)); [ "$i" -lt "$looks" ] || return 1; sleep 0.1; done
}

# guard_on_pipe <command>… — start <command>… in the background reading the read end of a pipe, as a
# freeze's guard reads its records (a coproc's pipe), and set `w` to the write end and `g` to its pid;
# 1, with both empty, when the pipe could not be made.
# Never a FIFO for a reader that waits on its input's end with `read -t`: on macOS a FIFO's end is shown
# to select only until a read has returned it, and bash's `read -t` returns a timeout for an end it read
# at its deadline, so every later read would time out (D11).
guard_on_pipe() {
  w=""; g=""
  exec {w}> >("$@") || { w=""; return 1; }
  g=$!
}

# wait_gone <pid> [identity [looks]] — block until <pid> no longer runs, looking at most <looks> times
# a tenth of a second apart (30, three seconds, when not given); 1 on expiry, 2 for <looks> that is
# not a decimal from 1 to 9999 without leading zeros (an empty one included). The bound counts
# looks and reads no clock, so a clock step cannot change it. A process
# just sent KILL answers `kill -0` until it is reaped, and one whose parent never reaps it answers
# forever: a zombie has already exited, and counts as gone. The process waited on is the one
# carrying <identity> (read on entry when none is given): a pid carrying another was reused.
wait_gone() {
  local i=0 id="${2:-}" looks="${3-30}" now
  looks_bound wait_gone "$looks" || return 2
  [ -n "$id" ] || id="$(_shmutant_identity "$1" 2>/dev/null)"
  while kill -0 "$1" 2>/dev/null; do
    case "$(command -p ps -o stat= -p "$1" 2>/dev/null)" in *Z*) return 0 ;; esac
    if [ -n "$id" ] && now="$(_shmutant_identity "$1" 2>/dev/null)"; then _shmutant_same_start "$now" "$id" || return 0; fi
    i=$((i + 1)); [ "$i" -lt "$looks" ] || return 1; sleep 0.1
  done
}

# wait_descendants <pid> <n> — block until <pid> has at least <n> descendants, looking at most 50
# times a tenth of a second apart; 1 on expiry, 2 for <n> that is not a decimal from 1 to 9999
# without leading zeros. The bound counts looks.
wait_descendants() {
  local i n
  [[ "${2-}" =~ ^[1-9][0-9]{0,3}$ ]] || { echo "wait_descendants: the count must be 1 to 9999, got [${2-}]" >&2; return 2; }
  for (( i = 1; ; i++ )); do
    # A walk that failed, or a count that is not a number, has found nothing yet.
    n="$(set -o pipefail; _shmutant_descendants "$1" 2>/dev/null | command -p wc -l | command -p tr -d ' ')" || n=0
    case "$n" in ''|*[!0-9]*) n=0 ;; esac
    [ "$n" -lt "$2" ] || return 0
    [ "$i" -lt 50 ] || return 1
    sleep 0.1
  done
}

# stopped_among <pid>… — print each of <pid>… that is stopped now (state T), one per line, from one
# process table; 1, printing nothing, when that table cannot be read: a process that could not be
# looked at is not one that is not stopped.
stopped_among() {
  local table
  local want=" " p
  for p in "$@"; do want="$want$p "; done
  table="$(command -p ps -A -o pid= -o stat= 2>/dev/null)" && [ -n "$table" ] || return 1
  (set -o pipefail; printf '%s\n' "$table" | command -p awk -v want="$want" '
    index(want, " " $1 " ") && $2 ~ /T/ { print $1 }' )
}

# none_stopped <looks> <pid>… — wait until none of <pid>… is stopped, looking at most <looks> times a
# tenth of a second apart; on expiry print those still stopped and return 1, and return 1 at once,
# saying so, when the process table cannot be read. The bound counts looks.
none_stopped() {
  local looks="$1" i left; shift
  for (( i = 1; ; i++ )); do
    left="$(stopped_among "$@")" || { printf 'the process table could not be read\n'; return 1; }
    [ -n "$left" ] || return 0
    [ "$i" -lt "$looks" ] || { printf '%s\n' "$left"; return 1; }
    sleep 0.1
  done
}

# stop_shown <pid> — stop <pid> and wait until it shows stopped (state T), sending the stop again at each
# look, at most 50 looks a tenth of a second apart: a stop that reaches a child before it has started
# its program does not always take. False on expiry, or when <pid> cannot be signalled.
stop_shown() {
  local i
  for (( i = 0; i < 50; i++ )); do
    kill -STOP "$1" 2>/dev/null || return 1
    [ -z "$(stopped_among "$1")" ] || return 0
    sleep 0.1
  done
  return 1
}

# pgid_of <pid> — print the process group of <pid>; 1, printing nothing, when it cannot be read whole: a
# ps that failed, whatever it printed, or a value that is not a positive number.
pgid_of() {
  local g
  g="$(set -o pipefail; command -p ps -o pgid= -p "$1" 2>/dev/null | command -p tr -d ' ')" || return 1
  case "$g" in ''|0*|*[!0-9]*) return 1 ;; esac
  printf '%s' "$g"
}

# ppid_of <pid> — print the parent of <pid>; 1, printing nothing, when it cannot be read whole: a ps
# that failed, whatever it printed, or a value that is not a positive number.
ppid_of() {
  local p
  p="$(set -o pipefail; command -p ps -o ppid= -p "$1" 2>/dev/null | command -p tr -d ' ')" || return 1
  case "$p" in ''|0*|*[!0-9]*) return 1 ;; esac
  printf '%s' "$p"
}

# group_members <pgid> — print the pid of every process in process group <pgid>, one per line; 1 when
# the process table cannot be read, which is never an empty group.
group_members() {
  local table
  table="$(command -p ps -A -o pid= -o pgid= 2>/dev/null)" && [ -n "$table" ] || return 1
  (set -o pipefail; printf '%s\n' "$table" | command -p awk -v g="$1" '$2 == g { print $1 }' )
}

# pairs_of <pid>… — print `pid:identity` for each of <pid>… whose identity can be read now, one per
# line: what a unit's cleanup later checks a process by before signalling it.
pairs_of() {
  local p id
  for p in "$@"; do id="$(_shmutant_identity "$p" 2>/dev/null)" && [ -n "$id" ] && printf '%s:%s\n' "$p" "$id"; done
  return 0
}

# end_group <pgid> <pid:identity>… — a unit's last sweep of a process group it made. The group is
# KILLed only through one of its known members still there: stopped first, so it cannot end and give
# the number away, then shown to be the process recorded and still in the group. With none, the group
# may have no member left and its number be another's by now, and nothing is sent to it; a member
# stopped and not shown is let go.
end_group() {
  local g="$1" p pid id now; shift
  case "$g" in ''|*[!0-9]*) return 0 ;; esac
  for p in "$@"; do
    pid="${p%%:*}"; id="${p#*:}"
    case "$pid" in ''|*[!0-9]*) continue ;; esac
    [ "$id" != "$p" ] && [ -n "$id" ] || continue
    kill -STOP "$pid" 2>/dev/null || continue
    if now="$(_shmutant_identity "$pid" 2>/dev/null)" && _shmutant_same_start "$now" "$id" && _shmutant_group_has "$g" "$pid"; then
      kill -KILL -- -"$g" 2>/dev/null; return 0
    fi
    kill -CONT "$pid" 2>/dev/null
  done
  return 0
}

# tmp_names — print `name=line` for each line of each shell variable's values (array elements and
# keys too) that names a path below TMPDIR: what a unit could learn of files there from what it
# inherits. Values are read as they are, never from `set`, which quotes what it prints, so a path
# holding a quote or a backslash is still found.
tmp_names() {
  local _tn_v _tn_e _tn_l _tn_p="${TMPDIR:-/tmp}"
  local -a _tn_vals
  _tn_p="${_tn_p%/}/"
  for _tn_v in $(compgen -v); do
    # Its own names, told by `[`, which an inherited nocasematch does not reach as it does `case`.
    [ "${_tn_v:0:4}" != _tn_ ] || continue
    eval '_tn_vals=("${'"$_tn_v"'[@]}" "${!'"$_tn_v"'[@]}")' 2>/dev/null || continue
    for _tn_e in "${_tn_vals[@]}"; do
      while IFS= read -r _tn_l; do
        case "$_tn_l" in *"$_tn_p"?*) printf '%s=%s\n' "$_tn_v" "$_tn_l" ;; esac
      done <<< "$_tn_e"
    done
  done
}

# names_outside <dir> — print each `name=value` line of stdin whose value (an `inode:` prefix taken
# off) is neither <dir> nor a path below it, compared byte for byte: <dir> reaches awk through its
# environment, which keeps a backslash in it as it is. Values are raw (tmp_names, ls), so a quote is
# part of the path: `<dir>'` is a different path from <dir>.
names_outside() {
  NAMES_DIR="$1" command -p awk '
    BEGIN { d = ENVIRON["NAMES_DIR"] }
    { v = $0; sub(/^[^=]*=/, "", v); sub(/^[0-9]+:/, "", v)
      if (v == d || index(v, d "/") == 1) next; print }'
}

# end_sampler_group — a cleanup of a fixture of t_suite_runs_each_unit_in_a_process_group_of_its_own:
# end the group of the sampler's job that t_zz_stops_sampler recorded ($T/stopper.sampler), only
# through a member it recorded with its identity ($T/stopper.members) still there (end_group).
end_sampler_group() {
  local g m
  local -a ms=()
  g="$(cat "$T/stopper.sampler" 2>/dev/null)" || return 0
  while IFS= read -r m; do [ -z "$m" ] || ms+=("$m"); done < "$T/stopper.members" 2>/dev/null
  [ -z "$g" ] || [ "${#ms[@]}" -eq 0 ] || end_group "$g" "${ms[@]}"
}

# note_started <file> — record the calling shell's last background job ($!) in <file> as
# `pid:identity`, the identity read at once: a later check or kill then reaches that process, and
# no other that comes to hold its number. One whose identity could not be read is left as `pid:`.
# The record is written whole or not at all: a cut identity would read as a pid reused since, and
# hide the process it names. With none written, left_running fails the check instead.
note_started() { note_pid "$1" "$!"; }

# note_pid <file> <pid> — note_started for a process the caller names: one that is not its last
# background job. <file> is a name in the unit's own directory, which nothing but the unit writes:
# the record goes through <file>.part there, and this is no defence against what another process
# could put at either name meanwhile. It declares no name, so no variable of a caller's is read or
# set.
note_pid() {
  printf '%s:%s\n' "$2" "$(_shmutant_identity "$2" 2>/dev/null)" > "$1.part" && mv -f -- "$1.part" "$1"
}

# note_written <file> <pidfile> [looks] — record in <file>, as note_pid does, the process whose pid
# is in <pidfile>: one that wrote its own there (`echo "$$" > …`, the number alone on one line, in
# one write), or whose parent wrote it. That is how a unit records a process it cannot note itself:
# one a callback runs in the foreground, one started inside a `bash -c`, one of a pool whose
# identity reads are stubbed (the caller's are not). Waits for <pidfile> at most <looks> times a
# tenth of a second apart (300, thirty seconds, when not given: the process has to be started
# first, and a loaded host is late with that, not wrong). <file> must be a name nothing is at yet:
# a call that records nothing then leaves no earlier record for a check to pass on. <pidfile> is
# the fixture's own output, read as bash reads a file into a word (final newlines dropped, and a
# NUL), and anything but one decimal pid is refused. 1, recording nothing, when something is at
# <file>, when no pid came, and when what came is not one; 2 for <looks> that is not a decimal
# from 1 to 9999. It declares no name either: the looks are counted in its own arguments.
note_written() {
  set -- "$1" "$2" "${3-300}" 1
  looks_bound note_written "$3" || return 2
  [ ! -e "$1" ] && [ ! -L "$1" ] || return 1
  until [ -s "$2" ]; do [ "$4" -lt "$3" ] || return 1; set -- "$1" "$2" "$3" "$(($4 + 1))"; sleep 0.1; done
  { set -- "$1" "$(< "$2")"; } 2>/dev/null
  [[ "$2" =~ ^[1-9][0-9]*$ ]] || return 1
  note_pid "$1" "$2"
}

# seen_by_sampler <pid> — in a unit of a copy of this suite, wait until its sampler has recorded
# the process now at <pid>, with the start it carries: a fixture that needs its leftover swept waits
# for the sampler to see it, not a fixed time. The record has no name a unit can read, so the copy
# mirrors each line the sampler writes to the file $SAMPLE_MIRROR names, emptied as the copy starts
# (mirror_samples). Says so, fails the unit and returns 1 when that process is not recorded within
# ten seconds, or its start cannot be read.
seen_by_sampler() {
  local i id line
  id="$(_shmutant_identity "$1" 2>/dev/null)" || id=""
  for (( i = 0; i < 100 && ${#id} > 0; i++ )); do
    while IFS= read -r line; do
      [ "${line%%:*}" = "$1" ] && _shmutant_same_start "${line#*:}" "$id" && return 0
    done < "${SAMPLE_MIRROR:-/dev/null}" 2>/dev/null
    sleep 0.1
  done
  echo "fixture: the sampler never recorded pid $1"; _failed=1; return 1
}

# sampling_ended — true once the descendant sampler of the running unit has ended: the sampler's job
# ($sampler) leads a group of its own and outlives the unit, holding it, so the end looked for is
# the group holding no member but the job, looked at for at most ten seconds. False on expiry, or
# when the group's members cannot be read.
sampling_ended() {
  local i out m other
  for (( i = 0; i < 100; i++ )); do
    out="$(group_members "$sampler")" || return 1
    other=""
    while IFS= read -r m; do [ -z "$m" ] || [ "$m" = "$sampler" ] || other=1; done <<< "$out"
    [ -n "$other" ] || return 0
    sleep 0.1
  done
  return 1
}

# mirror_samples — the lines a copy of this suite appends to its source so that every line its
# sampler writes is also appended to the file $SAMPLE_MIRROR names (seen_by_sampler), which the copy
# empties as it starts: a line from an earlier run is never taken for one of this run's. A mirror
# that cannot be emptied stops the copy (exit 2).
mirror_samples() {
  printf '%s\n' '[ -z "${SAMPLE_MIRROR:-}" ] || : >| "$SAMPLE_MIRROR" || exit 2' \
    'eval "_real_sample_put() $(declare -f sample_put | sed 1d)"' \
    'sample_put() { _real_sample_put "$@" || return 1; [ -z "${SAMPLE_MIRROR:-}" ] || printf "%s\n" "$1" >> "$SAMPLE_MIRROR"; }'
}

# left_running <file> — print the pid of each process recorded in <file> (a `pid` or `pid:identity`
# per line, written when it was started) that is still running: a zombie has exited, and a pid now
# carrying another identity was reused; one recorded without an identity counts while its pid runs.
# Only pids are read, never argument lists, so no name a directory holds can make another process
# match. Returns 1 when <file> records nothing, holds a line that is not a record, or a survivor
# could not be written out: an absence check would then pass vacuously.
left_running() {
  local line pid n=0
  # A last line without its newline is still a record: one cut short must not hide a survivor.
  while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || continue
    n=$((n + 1)); pid="${line%%:*}"
    case "$pid" in ''|0*|*[!0-9]*) return 1 ;; esac
    kill -0 "$pid" 2>/dev/null || continue
    case "$line" in *:*) wait_gone "$pid" "${line#*:}" 1 ;; *) wait_gone "$pid" '' 1 ;; esac || printf '%s\n' "$pid" || return 1
  done 2>/dev/null < "$1"
  [ "$n" -gt 0 ]
}

# carries_identity <pid> <identity> — _shmutant_holder_state, looked at up to ten times a tenth of a
# second apart while it answers 2: 0 while <pid> carries <identity>, 1 once it has gone or carries
# another, 2 when its identity could not be read on any look. A read that failed is not a process
# that has gone.
carries_identity() {
  local i rc
  for (( i = 1; ; i++ )); do
    _shmutant_holder_state "$1" "$2" 2>/dev/null; rc=$?
    [ "$rc" = 2 ] && [ "$i" -lt 10 ] || return "$rc"
    sleep 0.1
  done
}

# run_gone <record> <what> [looks] — wait until no process recorded in <record> (`pid:identity` per
# line, as _shmutant_snapshot prints them) still runs, looking at most <looks> times a tenth of a
# second apart (150, fifteen seconds, when not given). <record> is read once: every look checks the
# processes it named then, whatever is at that path later. On expiry each survivor fails the unit by
# name and is killed by identity, then waited for. One outside the unit's own process group is frozen
# with its tree first, so nothing it forks escapes the kill. One inside it is killed with the
# descendants found then, unfrozen, so a child it forks between that snapshot and the kill escapes: a
# freeze there could hang up the unit itself (D8). A survivor whose identity cannot be read in ten
# looks is never signalled by its number alone: it fails the unit as not killed; and the descendants
# of one inside whose identity cannot be confirmed around their listing fail it as not killed too,
# since they could be a reused pid's. A record that is
# empty or holds a line that is not `pid:identity` fails too: such a line could not be told from a
# reused pid, and the wait would pass vacuously. Returns 1 on any failure, 2 for <looks> that is not a
# decimal from 1 to 9999.
run_gone() {
  local i left p id c now looks="${3-150}" own pg snap
  local -a survivors=() inside=() outside=()
  local -A recorded=()
  looks_bound run_gone "$looks" || return 2
  # A last line without its newline is still a record.
  while IFS=: read -r p id || [ -n "$p" ]; do
    [ -n "$p$id" ] || continue
    [[ "$p" =~ ^[1-9][0-9]*$ ]] && [ -n "$id" ] || { recorded=(); break; }
    recorded["$p"]+="$id"$'\n'
  done 2>/dev/null < "$1"
  [ "${#recorded[@]}" -gt 0 ] || { fail_ "$2: its record names no process that could be verified, so whether they ended is unverified"; return 1; }
  for (( i = 1; ; i++ )); do
    # A pid is still running while it carries any identity it was recorded with; one whose identity
    # cannot be read counts as running (wait_gone).
    left=""
    for p in "${!recorded[@]}"; do
      while IFS= read -r c; do
        [ -n "$c" ] || continue
        wait_gone "$p" "$c" 1 || { left="$left$p"$'\n'; break; }
      done <<< "${recorded[$p]}"
    done
    [ -n "$left" ] || return 0
    [ "$i" -lt "$looks" ] || break
    sleep 0.1
  done
  mapfile -t survivors <<< "${left%$'\n'}"
  for p in "${survivors[@]}"; do fail_ "$2 was still running: $(command -p ps -o pid= -o ppid= -o args= -p "$p" 2>/dev/null | command -p cut -c1-160)"; done
  own="$(command -p ps -o pgid= -p "$BASHPID" 2>/dev/null)"; own="${own//[[:space:]]/}"
  for p in "${survivors[@]}"; do
    # Every identity the pid was recorded with is tried: the one it still carries is the survivor's.
    # One that carries none of them was reused, and one no longer running has gone.
    id=""; now=""
    while IFS= read -r c; do
      [ -n "$c" ] || continue
      carries_identity "$p" "$c"
      case "$?" in 0) id="$c"; break ;; 2) now=unread ;; esac
    done <<< "${recorded[$p]}"
    if [ -z "$id" ]; then
      [ -z "$now" ] || fail_ "$2: $p could not be identified, so it was not killed"
      continue
    fi
    pg="$(command -p ps -o pgid= -p "$p" 2>/dev/null)"; pg="${pg//[[:space:]]/}"
    if [ -n "$own" ] && [ -n "$pg" ] && [ "$pg" != "$own" ]; then outside+=("$p:$id")
    else
      # Killed by the identity it was found with, whatever a later read says: the kill checks it again.
      inside+=("$p:$id")
      # Its descendants count only while it still carries its identity, before and after the
      # snapshot: the children of a pid reused since are someone else's.
      carries_identity "$p" "$id"; c=$?
      if [ "$c" = 0 ]; then
        snap="$(_shmutant_snapshot "$p")"
        if [ -n "$snap" ]; then
          carries_identity "$p" "$id"; c=$?
          [ "$c" != 0 ] || mapfile -t -O "${#inside[@]}" inside <<< "$snap"
        fi
      fi
      [ "$c" != 2 ] || fail_ "$2: the identity of $p could not be confirmed around listing its descendants, so they were not killed"
    fi
  done
  [ "${#outside[@]}" -eq 0 ] || _shmutant_kill_tree_twice 0: "${outside[@]}"
  [ "${#inside[@]}" -eq 0 ] || _shmutant_kill_tree KILL "" "${inside[@]}"
  for p in "${outside[@]}" "${inside[@]}"; do wait_gone "${p%%:*}" "${p#*:}" || fail_ "$2: ${p%%:*} outlived the kill"; done
  return 1
}

# make_unremovable <dir> — make <dir> (with a file inside) something this user cannot delete:
# the immutable flag where the platform has one, else root ownership through a non-interactive
# sudo (the CI runners allow it). False when neither is available; undo with unmake_unremovable.
make_unremovable() {
  mkdir -p "$1"; : > "$1/held"
  if chflags uchg "$1" 2>/dev/null; then UNREMOVABLE_HOW=chflags; return 0; fi
  if sudo -n chown root:root "$1" 2>/dev/null && sudo -n chmod 755 "$1" 2>/dev/null; then UNREMOVABLE_HOW=sudo; return 0; fi
  return 1
}
unmake_unremovable() {
  case "${UNREMOVABLE_HOW:-}" in
    chflags) chflags nouchg "$1" 2>/dev/null ;;
    sudo)    sudo -n /bin/rm -rf "$1" 2>/dev/null ;;
  esac
}

# pool <args…> — run shmutant_pool with the stream in OUT, stderr in ERR, status in RC. The pool
# runs in a plain subshell, never in a command substitution: bash sends SIGHUP to the process
# group it has recorded for a substitution's jobs when the substitution is hung up, and a pool's
# workers are such jobs (#75). A hang-up of the pool's shell is recorded (pool_hup) and ends that
# shell alone, which RC then shows as 129. Each capture is a descriptor pair on a file whose name
# (a fresh mktemp one, in the unit's directory) is removed before the pool starts, as the pool's
# own channels are: there is no name for a callback to replace, link or remove, none left to
# clean up, and none for the unit's noclobber to refuse. Two things fail the unit, both with RC 2:
# a capture that cannot be set up (nothing is run), and one that cannot be read back (whatever
# the pool returned).
pool() {
  local ow="" or="" ew="" er=""
  OUT=""; ERR=""; RC=2
  if pool_capture; then ow="$POOL_CAPTURE_W"; or="$POOL_CAPTURE_R"; fi
  if [ -z "$ow" ] || ! pool_capture; then
    fail_ 'fixture: pool could not set up its captures'
    [ -z "$ow" ] || exec {ow}>&- {or}<&-
    return 0
  fi
  ew="$POOL_CAPTURE_W"; er="$POOL_CAPTURE_R"
  ( exec {ow}>&- {or}<&- {ew}>&- {er}<&-; trap pool_hup HUP; shmutant_pool "$@" ) 1>&"$ow" 2>&"$ew"; RC=$?
  exec {ow}>&- {ew}>&-
  OUT="$(cat <&"$or")" && ERR="$(cat <&"$er")" || { fail_ 'fixture: pool could not read its captures back'; RC=2; }
  exec {or}<&- {er}<&-
  return 0
}
# pool_capture — a descriptor pair on a fresh file under $T whose name is removed before
# returning: POOL_CAPTURE_W writes it and POOL_CAPTURE_R reads it. Fails, with both empty, neither
# descriptor open and no file behind, when the file cannot be made, opened or unnamed.
pool_capture() {
  local f w="" r=""
  POOL_CAPTURE_W=""; POOL_CAPTURE_R=""
  f="$(mktemp "$T/pool-capture.XXXXXX")" || return 1
  if exec {w}>|"$f" {r}<"$f" && rm -f -- "$f"; then
    POOL_CAPTURE_W="$w"; POOL_CAPTURE_R="$r"
    return 0
  fi
  [ -z "$w" ] || exec {w}>&-
  [ -z "$r" ] || exec {r}<&-
  rm -f -- "$f"
  return 1
}
# pool_hup — the HUP trap of pool's subshell. With SUITE_DIAG_DIR set (main checked it), a
# pool-hup-<pid>.XXXXXX/snapshot there first: the pool's shell, the unit, and the process table as
# the hang-up found it, read by the snapshot's own bounded read and by nothing here, so a table
# that stalls cannot hold this handler. Then the shell ends by the signal, taken at its
# default; further HUPs are ignored meanwhile. A snapshot that cannot be written changes nothing.
# One wait on a job that ends at once comes first: a second HUP arriving before this handler ran
# leaves bash returning 129 from the next `wait` of this shell and of every child it then starts,
# and the snapshot's bounded process-table read would take that for a read that failed.
pool_hup() {
  trap '' HUP
  : & wait "$!"
  if [ -n "${SUITE_DIAG_DIR:-}" ]; then
    SHMUTANT_DIAG_DIR="$SUITE_DIAG_DIR" SHMUTANT_DIAG_ID="${SUITE_DIAG_ID:-}" \
      _shmutant_diag_snapshot pool-hup "$BASHPID" "pool shell $BASHPID" "unit ${_unit:-none}"
  fi
  trap - HUP
  kill -HUP "$BASHPID"
}
# verdict_of <row-name> — the verdict field of that row's stream record.
verdict_of() { printf '%s\n' "$OUT" | awk -F'\t' -v n="$1" '$3 == "row" && $5 == n { print $4 }'; }
# field <record-type> <n> — field <n> of the first record of that type.
field() { printf '%s\n' "$OUT" | awk -F'\t' -v t="$1" -v n="$2" '$3 == t { print $n; exit }'; }
# baseline_of <select> [field] — the verdict (or field <n>) of the baseline record for <select>.
baseline_of() { printf '%s\n' "$OUT" | awk -F'\t' -v s="$1" -v n="${2:-5}" '$3 == "baseline" && $4 == s { print $n }'; }
# row_detail <row-name> — the detail field of that row's stream record.
row_detail() { printf '%s\n' "$OUT" | awk -F'\t' -v r="$1" '$3 == "row" && $5 == r { print $9 }'; }

# --- units: shmutant_mutate ----------------------------------------------------------------------

t_mutate_applies_first_occurrence_only() {
  printf 'a=1\nb=1\na=1\n' > "$T/f"
  shmutant_mutate "$T/f" 'a=1' 'a=2'; rc_is $? 0 'applies'
  eq "$(cat "$T/f")" $'a=2\nb=1\na=1' 'only the first occurrence changed'
  # an unapplied rewrite cleans up through the real rm, whatever function the caller defined
  printf 'abc\n' > "$T/shadow-f"
  # shellcheck disable=SC2033
  rm() { echo SHADOWED-RM; }
  local got; got="$(shmutant_mutate "$T/shadow-f" zzz y; echo "rc=$?")"
  unset -f rm
  eq "$got" 'rc=2' 'a miss returns 2 and prints nothing from a caller-defined rm'
  eq "$(n_found "$T" -maxdepth 1 -name '.shmutant.*')" 0 'the temporary rewrite was removed by the real rm'
}

t_mutate_within_one_line_only() {
  printf 'one\ntwo\n' > "$T/f"
  shmutant_mutate "$T/f" $'one\ntwo' 'x'; rc_is $? 2 'a literal spanning two lines never matches'
  eq "$(cat "$T/f")" $'one\ntwo' 'file untouched'
}

t_mutate_reports_unapplied() {
  printf 'keep me\n' > "$T/f"
  shmutant_mutate "$T/f" 'absent' 'x'; rc_is $? 2 'no match is rc 2'
  eq "$(cat "$T/f")" 'keep me' 'file untouched on no match'
  [ -e "$T/f.shmutant-tmp" ] && fail_ 'temp file left behind'
  shmutant_mutate "$T/f" '' 'x'; rc_is $? 2 'an empty old literal is rc 2, not a rewrite'
  shmutant_mutate "$T/f" 'keep' 'keep'; rc_is $? 2 'identical literals are rc 2, not a rewrite'
  eq "$(cat "$T/f")" 'keep me' 'file untouched by identical literals'
}

t_mutate_keeps_backslashes() {
  printf 'echo "\\$x" \\n done\n' > "$T/f"
  shmutant_mutate "$T/f" '\$x" \n' 'Y'; rc_is $? 0 'a literal carrying \$ and \n is matched byte for byte'
  eq "$(cat "$T/f")" 'echo "Y done' 'the replacement is spliced in place'
  printf 'p\n' > "$T/g"
  shmutant_mutate "$T/g" 'p' '\n\t\\'; rc_is $? 0 'new literal with escapes'
  eq "$(cat "$T/g")" '\n\t\\' 'the new literal arrives unprocessed'
}

t_mutate_reports_rewrite_failure() {
  shmutant_mutate "$T/nope/f" 'a' 'b'; rc_is $? 1 'unreadable file is rc 1'
}

t_mutate_refuses_a_symlink_target() {
  printf 'x=1\n' > "$T/real"
  ln -s real "$T/link"
  shmutant_mutate "$T/link" 'x=1' 'x=2'; rc_is $? 1 'a symlink target is refused'
  [ -L "$T/link" ] || fail_ 'the symlink was replaced by a regular file'
  eq "$(cat "$T/real")" 'x=1' 'the referent is untouched'
}

t_mutate_works_under_noclobber() {
  printf 'x=1\n' > "$T/f"
  ( set -C; shmutant_mutate "$T/f" 'x=1' 'x=2' ); rc_is $? 0 'set -C in the sourcing shell does not break the rewrite'
  eq "$(cat "$T/f")" 'x=2' 'rewritten'
}

t_mutate_preserves_mode() {
  printf '#!/bin/sh\necho old\n' > "$T/f"; chmod 755 "$T/f"
  shmutant_mutate "$T/f" 'old' 'new'; rc_is $? 0 'applies'
  [ -x "$T/f" ] || fail_ 'the executable bit was lost by the rewrite'
  chmod 600 "$T/f"
  shmutant_mutate "$T/f" 'new' 'newer'; rc_is $? 0 'applies again'
  [ -x "$T/f" ] && fail_ 'a mode the file did not have was added'
  eq "$(cat "$T/f")" $'#!/bin/sh\necho newer' 'content rewritten'
  # restoring a directory mode that cannot be applied (here the directory is gone) is a failure
  _shmutant_mutate_restore "$T/gone-dir" 'drwxr-xr-x'; rc_is $? 1 'restoring a mode that chmod cannot apply returns failure'
  _shmutant_mutate_restore "$T/gone-dir" ''; rc_is $? 0 'restoring nothing is a no-op success'
  # and the mutate success path propagates a restore failure
  printf 'x=1\n' > "$T/pf"
  ( _shmutant_mutate_restore() { return 1; }; shmutant_mutate "$T/pf" 'x=1' 'x=2' ); rc_is $? 1 'a mutate whose directory-mode restore failed reports failure'
}

t_mutate_rewrites_a_read_only_target() {
  printf 'x=1\n' > "$T/f"; chmod 444 "$T/f"
  shmutant_mutate "$T/f" 'x=1' 'x=2'; rc_is $? 0 'a 0444 target is rewritten'
  eq "$(cat "$T/f")" 'x=2' 'content changed'
  case "$(ls -l "$T/f")" in -r--r--r--*) ;; *) fail_ "mode not preserved: $(ls -l "$T/f")" ;; esac
  printf '#!/bin/sh\necho old\n' > "$T/g"; chmod 555 "$T/g"
  shmutant_mutate "$T/g" 'old' 'new'; rc_is $? 0 'a 0555 target is rewritten'
  case "$(ls -l "$T/g")" in -r-xr-xr-x*) ;; *) fail_ "mode not preserved: $(ls -l "$T/g")" ;; esac
  chmod 644 "$T/f" "$T/g"
}

t_mutate_preserves_setuid() {
  printf '#!/bin/sh\necho old\n' > "$T/f"; chmod 4755 "$T/f"
  case "$(ls -l "$T/f")" in -rwsr-xr-x*) ;; *) echo "note: $_unit: this filesystem does not keep setuid ($(ls -l "$T/f" | cut -c1-10)); checking the spec only"; esac
  shmutant_mutate "$T/f" 'old' 'new'; rc_is $? 0 'a setuid target is rewritten'
  eq "$(ls -l "$T/f" | cut -c1-10)" "$(chmod 4755 "$T/f"; ls -l "$T/f" | cut -c1-10)" 'the mode after the rewrite equals the mode chmod 4755 gives on this filesystem'
  eq "$(_shmutant_mode_spec '-rwsr-xr-x')" 'u=rwxs,g=rx,o=rx' 'setuid spec'
  eq "$(_shmutant_mode_spec '-rw-r-Sr-T')" 'u=rw,g=rs,o=rt' 'setgid and sticky without x'
  eq "$(_shmutant_mode_spec '-r--------')" 'u=r,g=,o=' 'owner-only read'
  chmod 644 "$T/f"
}

t_mutate_preserves_missing_final_newline() {
  printf 'a=1\nb=1' > "$T/f"
  shmutant_mutate "$T/f" 'b=1' 'b=2'; rc_is $? 0 'applies'
  eq "$(od -An -c "$T/f" | tr -s ' \n' ' ')" ' a = 1 \n b = 2 ' 'no newline was appended'
  printf 'a=1\n' > "$T/g"
  shmutant_mutate "$T/g" 'a=1' 'a=2'; rc_is $? 0 'applies'
  eq "$(od -An -c "$T/g" | tr -s ' \n' ' ')" ' a = 2 \n ' 'a final newline is kept'
}

t_mutate_never_follows_a_stale_temp_link() {
  mkdir -p "$T/out" "$T/tree"
  printf 'precious\n' > "$T/out/victim"
  printf 'x=1\n' > "$T/tree/f"
  ln -s "$T/out/victim" "$T/tree/f.shmutant-tmp"
  shmutant_mutate "$T/tree/f" 'x=1' 'x=2'; rc_is $? 0 'applies'
  eq "$(cat "$T/out/victim")" 'precious' 'a symlink at the old predictable temp name is never written through'
  eq "$(cat "$T/tree/f")" 'x=2' 'the target was rewritten'
  local left; left=("$T/tree"/.shmutant.*)
  [ -e "${left[0]}" ] && fail_ 'a temp file was left behind'
  eq "$(cat "$T/tree/f.shmutant-tmp")" 'precious' 'the stale link itself is untouched'
}

# --- units: the table -----------------------------------------------------------------------------

t_mut_validates_rows() {
  shmutant_reset
  shmutant_mut 'no target' 'a' 'b' 'w' 2>/dev/null; rc_is $? 2 'a row without a target is refused'
  shmutant_target /abs 2>/dev/null; rc_is $? 2 'an absolute target is refused'
  shmutant_target ../escape.sh 2>/dev/null; rc_is $? 2 'a leading .. component is refused'
  shmutant_target sub/../../escape.sh 2>/dev/null; rc_is $? 2 'an inner .. component is refused'
  shmutant_target 'sub/..hidden/f' 2>/dev/null; rc_is $? 0 'a name that merely starts with .. is a name'
  shmutant_target lib.sh extra 2>/dev/null; rc_is $? 2 'a target with surplus arguments is refused (an unquoted path with spaces)'
  shmutant_target lib.sh; rc_is $? 0 'a relative target is accepted'
  shmutant_mut 'empty old' '' 'b' 'w' 2>/dev/null; rc_is $? 2 'empty old literal refused'
  shmutant_mut 'same' 'a' 'a' 'w' 2>/dev/null; rc_is $? 2 'identical literals refused'
  shmutant_mut 'no witness' 'a' 'b' '' 2>/dev/null; rc_is $? 2 'empty witness refused'
  shmutant_mut '' 'a' 'b' 'w' 2>/dev/null; rc_is $? 2 'empty name refused'
  shmutant_mut 'three args' 'a' 'b' 2>/dev/null; rc_is $? 2 'too few arguments refused'
  shmutant_mut 'six args' 'a' 'b' 'w' 'sel' 'extra' 2>/dev/null; rc_is $? 2 'surplus arguments refused (an unquoted witness would land here)'
  shmutant_mut 'nl witness' 'a' 'b' $'two\nlines' 2>/dev/null; rc_is $? 2 'a witness with a newline can never match one red line'
  shmutant_mut 'nl select' 'a' 'b' 'w' $'two\nlines' 2>/dev/null; rc_is $? 2 'a selector with a newline is refused too'
  shmutant_mut 'nl old' $'a\nb' 'c' 'w' 2>/dev/null; rc_is $? 2 'an old literal with a newline can never match one record and is refused'
  eq "${#SHMUTANT_ROWS_NAME[@]}" 0 'nothing was appended by a refused row'
  shmutant_mut 'ok' 'a' 'b' 'wit'; rc_is $? 0 'a valid row is appended'
  shmutant_mut 'ok2' 'a' 'b' 'wit' 'unit'; rc_is $? 0 'a row with a select is appended'
  eq "${SHMUTANT_ROWS_SEL[0]}" 'wit' 'select defaults to the witness'
  eq "${SHMUTANT_ROWS_SEL[1]}" 'unit' 'an explicit select is kept'
  eq "${SHMUTANT_ROWS_FILE[1]}" 'lib.sh' 'the row carries the current target'
}

t_refused_declarations_fail_the_pool() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'typo' '' 'b' 'add-works' 2>/dev/null
  shmutant_mut 'good' '$1 + $2' '$1 - $2' 'add-works'
  eq "$SHMUTANT_DECL_ERRORS" 1 'the refusal was counted'
  pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 2 'a table with a refused row does not run'
  has "$ERR" 'refused' 'says why'
  shmutant_reset
  eq "$SHMUTANT_DECL_ERRORS" 0 'reset clears the count'
}

t_doc_witness_check_refuses_a_row() {
  # the witness check docs/integrating.md gives, as written: its own row is accepted, a witness
  # the selected unit does not hold is refused and counted, and so is every row once the suite
  # file cannot be read
  local doc="$here/../docs/integrating.md"
  awk '$0 == "### Checks the plan makes itself" { on = 1; next }
       on && /^#/ && !inb { exit }
       on && $0 == "```sh" { inb = 1; next }
       inb && $0 == "```" { exit }
       inb { print }' "$doc" > "$T/check.sh"
  [ -s "$T/check.sh" ] || { fail_ "no sh block under '### Checks the plan makes itself' in $doc"; return; }
  mkdir -p "$T/plan"
  cat > "$T/plan/run.sh" <<'EOF'
if shmutant_selected 'removal keeps operator edits'; then
  [ "$keep" = 1 ] || echo "FAIL: removal keeps operator edits: keep is $keep"
fi
if shmutant_selected 'another unit'; then
  if [ -n "$y" ]; then
    echo "y is set"
  fi
  [ -n "$x" ] || echo "FAIL: another unit: x is empty"
fi
EOF
  shmutant_reset
  # shellcheck disable=SC2034
  SHMUTANT_PLAN_DIR="$T/plan"
  # shellcheck disable=SC1091
  . "$T/check.sh" 2>"$T/e-doc"; rc_is $? 0 "the doc's block loads with its own row accepted: $(cat "$T/e-doc")"
  eq "${#SHMUTANT_ROWS_NAME[@]}/$SHMUTANT_DECL_ERRORS" '1/0' 'its row is appended and nothing is refused'
  mut_checked 'x' 'a' 'b' 'another unit' 'removal keeps operator edits' 2>"$T/e-doc"; rc_is $? 2 'a witness from another unit is refused'
  has "$(cat "$T/e-doc")" 'witness [another unit] is not in unit [removal keeps operator edits]' 'naming both'
  eq "${#SHMUTANT_ROWS_NAME[@]}/$SHMUTANT_DECL_ERRORS" '1/1' 'the row is not appended, and the refusal is counted'
  mut_checked 'y' 'a' 'b' 'another unit' 2>/dev/null; rc_is $? 0 'a witness its own unit holds, past a nested and indented fi, is accepted'
  # as a whole token, by the rule a verdict applies: inside a longer label it could never be carried
  mut_checked 'y2' 'a' 'b' 'x is empty' 'another unit' 2>/dev/null; rc_is $? 0 'a witness the block holds as a whole token is accepted'
  mut_checked 'p' 'a' 'b' 'another un' 'another unit' 2>"$T/e-doc"; rc_is $? 2 'a witness the block holds only inside a longer label is refused'
  mut_checked 'q' 'a' 'b' 'is empt' 'another unit' 2>/dev/null; rc_is $? 2 'and so is one cut off before the label ends'
  eq "${#SHMUTANT_ROWS_NAME[@]}/$SHMUTANT_DECL_ERRORS" '3/3' 'both are counted refusals'
  ( set -u; mut_checked 'short' 'a' 'b' 2>/dev/null; echo "rc=$? errors=$SHMUTANT_DECL_ERRORS" > "$T/o-short" )
  eq "$(cat "$T/o-short" 2>/dev/null)" 'rc=2 errors=4' 'under set -u a row short of a witness is a counted refusal, not an unbound-variable abort'
  mv "$T/plan/run.sh" "$T/plan/moved.sh"
  mut_checked 'z' 'a' 'b' 'another unit' 2>/dev/null; rc_is $? 2 'a suite file that cannot be read refuses the row'
  eq "${#SHMUTANT_ROWS_NAME[@]}/$SHMUTANT_DECL_ERRORS" '3/4' 'and counts it'
  shmutant_reset
}

t_pool_refuses_a_literal_that_occurs_more_than_once() {
  mk_toy "$T/toy"; TOY="$T/toy"
  printf 'aaa\n' > "$T/toy/overlap.sh"
  printf 'x=$(add 1 2)$(add 3 4)\n' > "$T/toy/inline.sh"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'two lines' '$1' '$9' 'add-works'
  shmutant_mut 'unique' '$1 + $2' '$1 - $2' 'add-works'
  shmutant_target overlap.sh
  shmutant_mut 'overlapping' 'aa' 'bb' 'add-works'
  shmutant_target inline.sh
  shmutant_mut 'one line' '$(add ' '$(sub ' 'add-works'
  counting_run() { printf '%s\n' "$2" >> "$T/runs"; bash "$1/test.sh"; }
  pool lbl "$T/wd" toy_prepare counting_run
  rc_is "$RC" 2 'a table with a literal that occurs more than once does not run'
  [ ! -e "$T/runs" ] || fail_ "a run happened, the baseline included: $(tr '\n' ' ' < "$T/runs")"
  has "$ERR" "row 'two lines' is refused: its old literal starts at more than one position in lib.sh" 'a literal on two lines is refused, by name'
  has "$ERR" "row 'overlapping' is refused: its old literal starts at more than one position in overlap.sh" 'overlapping starts are counted'
  has "$ERR" "row 'one line' is refused: its old literal starts at more than one position in inline.sh" 'two starts on one line are counted'
  hasnt "$ERR" "row 'unique'" 'a literal that occurs once is not named'
  has "$ERR" '3 row(s) refused' 'every refused row is named before the pool stops'
  # counted in the prepared tree, which is what every clone copies: a prepare that copies the
  # literal in a second time is refused, though the source holds it once
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  doubling_prepare() { toy_prepare "$1" && printf 'sum() { echo $(( $1 + $2 )); }\n' >> "$1/lib.sh"; }
  SHMUTANT_BASELINE=0 pool lbl "$T/wd" doubling_prepare toy_run
  rc_is "$RC" 2 'a literal the prepared tree holds twice is refused'
  has "$ERR" "row 'a' is refused: its old literal starts at more than one position in lib.sh" 'says why'
  # counting stops at the second start. Bounded by CPU time, which neither a loaded host nor a
  # clock step changes: on a line of 1,048,576 repeats the count takes milliseconds, where counting
  # every start runs past five CPU seconds and the CPU limit kills it
  local got step
  awk 'BEGIN { s = "a"; for (i = 0; i < 19; i++) s = s s; print s s }' > "$T/repeats"
  # and with the harness clock frozen, or stepped an hour forward or back at every reading (a file
  # carries the clock between readings, each taken in a command substitution), the answer is the
  # same: nothing here reads a clock
  for step in 0 3600000000 -3600000000; do
    printf '1000000000000000' > "$T/clock"
    got="$(
      _shmutant_now() { local c; c=$(( $(cat "$T/clock") + step )); printf '%s' "$c" > "$T/clock"; printf '%s' "$c"; }
      ulimit -t 5; _shmutant_starts "$T/repeats" aa
    )"; rc_is $? 0 "a long line of repeats is counted within five CPU seconds (clock step $step)"
    eq "$got" 2 "and the count stops at the second start (clock step $step)"
  done
  # byte for byte, whatever the caller's nocasematch: a copy that differs in case is another literal
  printf '# ECHO the sum\n' >> "$T/toy/lib.sh"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' 'echo' 'echo 0' 'add-works'
  shopt -s nocasematch
  SHMUTANT_BASELINE=0 pool lbl "$T/wd" toy_prepare toy_run
  shopt -u nocasematch
  rc_is "$RC" 0 'a literal whose other copy differs in case occurs once, and its row runs'
  eq "$(verdict_of a)" killed 'and is scored'
}

t_refuse_fails_the_pool() {
  mk_toy "$T/toy"; TOY="$T/toy"
  counting_run() { printf '%s\n' "$2" >> "$T/runs"; bash "$1/test.sh"; }
  # while the plan loads: its own check refuses a row, and nothing runs, the baseline included
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'good' '$1 + $2' '$1 - $2' 'add-works'
  shmutant_refuse "row 'bad': witness [nope] is not in unit [add-works]" 2>"$T/e-load"; rc_is $? 2 'a refusal returns 2, as a refused shmutant_mut does'
  has "$(cat "$T/e-load")" "refused: row 'bad': witness [nope] is not in unit [add-works]" 'and reports its reason at once'
  eq "$SHMUTANT_DECL_ERRORS" 1 'and is counted'
  pool lbl "$T/wd" toy_prepare counting_run
  rc_is "$RC" 2 'a plan that refused a declaration does not run'
  [ ! -e "$T/runs" ] || fail_ "a run happened, the baseline included: $(tr '\n' ' ' < "$T/runs")"
  has "$ERR" '1 declaration(s) were refused' 'the pool says why'
  # from prepare, which may declare rows too
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'good' '$1 + $2' '$1 - $2' 'add-works'
  refusing_prepare() { toy_prepare "$1" || return 1; shmutant_refuse 'checked against the prepared tree'; true; }
  pool lbl "$T/wd" refusing_prepare counting_run
  rc_is "$RC" 2 'a refusal from prepare stops the pool'
  [ ! -e "$T/runs" ] || fail_ "a run happened after a refusal in prepare: $(tr '\n' ' ' < "$T/runs")"
  has "$ERR" 'refused: checked against the prepared tree' 'and is reported'
  # a call without one non-empty reason refuses all the same
  shmutant_reset
  shmutant_refuse 2>/dev/null; rc_is $? 2 'no reason is refused'
  shmutant_refuse '' 2>/dev/null; rc_is $? 2 'an empty reason is refused'
  shmutant_refuse not quoted 2>"$T/e-use"; rc_is $? 2 'an unquoted reason is refused'
  has "$(cat "$T/e-use")" 'shmutant_refuse <reason> (got 2 arguments)' 'says how it was called'
  eq "$SHMUTANT_DECL_ERRORS" 3 'each of those counts as a refusal'
  shmutant_reset
  eq "$SHMUTANT_DECL_ERRORS" 0 'reset clears the refusals'
  # the count lives in the calling shell: a call from a subshell is reported there and lost here,
  # as the guide says
  ( shmutant_refuse 'from a subshell' ) 2>"$T/e-sub"
  has "$(cat "$T/e-sub")" 'refused: from a subshell' 'a refusal from a subshell is reported'
  eq "$SHMUTANT_DECL_ERRORS" 0 'but is not counted in the calling shell'
  # a counter the caller made readonly: refused, never assigned, and the shell survives
  ( readonly SHMUTANT_DECL_ERRORS; shmutant_refuse 'x' 2>"$T/e-ro"; echo "refuse=$?" > "$T/o-ro" )
  eq "$(cat "$T/o-ro" 2>/dev/null)" 'refuse=2' 'a readonly refusal count is refused (2), and the shell survives'
  has "$(cat "$T/e-ro")" "made 'SHMUTANT_DECL_ERRORS' readonly" 'says why'
  # through the CLI: a plan that refuses while loading, though its last command succeeds. The plan
  # is source, so the directories go into it quoted for the shell.
  local qt qtoy; printf -v qt '%q' "$T"; printf -v qtoy '%q' "$TOY"
  cat > "$T/plan.sh" <<EOF
prepare() { shmutant_copy_tree $qtoy "\$1"; }
run() { printf '%s\n' "\$2" >> $qt/cli-runs; bash "\$1/test.sh"; }
shmutant_target lib.sh
shmutant_refuse 'the plan checked a row and refused it'
shmutant_mut 'good' '\$1 + \$2' '\$1 - \$2' 'add-works'
EOF
  bash "$SHMUTANT" run "$T/plan.sh" > "$T/cli-out" 2>"$T/cli-err"; rc_is $? 2 'the CLI exits 2 for a plan that refused a declaration'
  [ ! -e "$T/cli-runs" ] || fail_ 'the CLI ran a plan that refused a declaration'
  has "$(cat "$T/cli-err")" 'refused: the plan checked a row and refused it' 'and reports the reason'
  eq "$(cat "$T/cli-out")" '' 'no verdict record is written'
}

t_reset_clears_table() {
  shmutant_target lib.sh
  shmutant_mut 'r' 'a' 'b' 'w'
  shmutant_reset
  eq "${#SHMUTANT_ROWS_NAME[@]}" 0 'table emptied'
  eq "$SHMUTANT_TARGET" '' 'target forgotten'
}

# --- units: pool preconditions ----------------------------------------------------------------------

t_pool_rejects_empty_table() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset
  pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 2 'an empty table is a harness error'
  has "$ERR" 'EMPTY' 'says the table is empty'
  eq "$OUT" '' 'no stream records for a run that never started'
  [ -e "$T/wd/pristine" ] && fail_ 'the prepared tree was left behind'
  # a table declared entirely by prepare is not empty
  shmutant_reset
  declaring_prepare() { toy_prepare "$1"; shmutant_target lib.sh; shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'; }
  SHMUTANT_BASELINE=0 pool lbl "$T/wd" declaring_prepare toy_run
  rc_is "$RC" 0 'a plan whose every row is declared by prepare runs'
  eq "$(verdict_of a)" killed 'and its row is scored'
}

t_pool_checks_its_arity_first() {
  shmutant_reset; shmutant_target lib.sh; shmutant_mut 'r' 'a' 'b' 'w'
  ( set -u; shmutant_pool lbl 2>"$T/e" ); rc_is $? 2 'too few arguments is a harness error even under set -u'
  has "$(cat "$T/e")" 'usage' 'says so'
  ( set -u; shmutant_pool a b c d e f 2>/dev/null ); rc_is $? 2 'too many arguments is refused'
}

t_pool_rejects_missing_callbacks() {
  shmutant_reset; shmutant_target lib.sh; shmutant_mut 'r' 'a' 'b' 'w'
  pool lbl "$T/wd" no_such_prepare toy_run
  rc_is "$RC" 2 'a missing prepare callback is refused'
  has "$ERR" 'prepare callback not found' 'names the missing callback'
  pool lbl "$T/wd" toy_prepare no_such_run
  rc_is "$RC" 2 'a missing run callback is refused'
}

t_pool_refuses_root_outside_workdir() {
  shmutant_reset; shmutant_target lib.sh; shmutant_mut 'r' '$1 + $2' '$1 - $2' 'add-works'
  mk_toy "$T/real"
  evil_prepare() { printf '%s' "$T/real"; }
  pool lbl "$T/wd" evil_prepare toy_run
  rc_is "$RC" 2 'a root outside the workdir is refused'
  has "$ERR" 'outside the workdir' 'says why'
  eq "$(cat "$T/real/lib.sh")" "$(mk_toy "$T/ref"; cat "$T/ref/lib.sh")" 'the real tree is untouched'
}

t_pool_refuses_missing_target() {
  shmutant_reset; shmutant_target absent.sh; shmutant_mut 'r' 'a' 'b' 'add-works'
  mk_toy "$T/toy"; TOY="$T/toy"
  pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 2 'a target the prepared tree lacks is refused before any run'
  has "$ERR" 'absent.sh' 'names the target'
  # by the target check, with its reason: the literal count after it fails on a missing file too,
  # and would otherwise stand in for it
  has "$ERR" 'which the prepared tree does not contain as a regular file' 'and says the tree lacks it'
}

t_pool_refuses_symlink_target() {
  shmutant_reset; shmutant_target link.sh; shmutant_mut 'r' '$1 + $2' '$1 - $2' 'add-works'
  mk_toy "$T/toy"; TOY="$T/toy"; ln -s lib.sh "$T/toy/link.sh"
  pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 2 'a symlink target is refused before any run'
  has "$ERR" 'a symlink' 'says why'
}

t_pool_refuses_target_under_symlinked_dir() {
  mkdir -p "$T/outside"; printf 'add() { echo 5; }\n' > "$T/outside/lib.sh"
  mk_toy "$T/toy"; TOY="$T/toy"; ln -s "$T/outside" "$T/toy/linked"
  shmutant_reset; shmutant_target linked/lib.sh; shmutant_mut 'r' 'echo 5' 'echo 6' 'add-works'
  pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 2 'a target under a symlinked directory is refused before any run'
  has "$ERR" 'reached through one' 'says why'
  # the same through a RELATIVE link that leaves the tree: the clone keeps the link, and only
  # the containment check can tell
  rm -f "$T/toy/linked"; ln -s ../../outside "$T/toy/linked"
  pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 2 'a target under a relative symlink that leaves the tree is refused before any run'
  has "$ERR" 'reached through one' 'says why'
  rm -f "$T/toy/linked"; ln -s "$T/outside" "$T/toy/linked"
  # an absolute symlink that stays inside the tree cannot be cloned: refused before any worker
  mk_toy "$T/toy2"; mkdir -p "$T/toy2/real"; printf 'add() { echo $(( $1 + $2 )); }\n' > "$T/toy2/real/lib.sh"
  # the link is absolute and points inside the PREPARED tree itself
  abs_prepare() { shmutant_copy_tree "$T/toy2" "$1"; ln -s "$1/real" "$1/abs"; }
  shmutant_reset; shmutant_target abs/lib.sh; shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  pool lbl "$T/wd3" abs_prepare toy_run
  rc_is "$RC" 2 'a target under an absolute in-tree symlink is refused before any worker starts'
  has "$ERR" 'absolute one' 'says why'
  eq "$(cat "$T/outside/lib.sh")" 'add() { echo 5; }' 'the file outside the tree was never touched'
  _shmutant_target_ok "$T/toy" lib.sh; rc_is $? 0 'a plain in-tree file is fine'
  mkdir -p "$T/toy/sub"; ln -s ../lib.sh "$T/toy/sub/rel"; ln -s .. "$T/toy/sub/up"
  _shmutant_target_ok "$T/toy" sub/up/lib.sh; rc_is $? 0 'a relative symlink that stays inside the tree is fine'
  _shmutant_target_ok "$T/toy" linked/lib.sh; rc_is $? 1 'an absolute symlink out of the tree is not'
  _shmutant_target_ok "$T/toy" sub/rel; rc_is $? 1 'a symlink target itself is not'
}

t_pool_witness_match_is_case_sensitive() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'ADD-WORKS' 'add-works'
  shopt -s nocasematch
  pool lbl "$T/wd" toy_prepare toy_run
  shopt -u nocasematch
  eq "$(verdict_of a)" accidental 'a caller with nocasematch on does not make FAIL: add-works satisfy witness ADD-WORKS'
}

t_abs_ignores_cdpath() {
  mkdir -p "$T/here/sub" "$T/elsewhere/sub"
  local got
  got="$(cd "$T/here" && CDPATH="$T/elsewhere" _shmutant_abs sub)"
  eq "$got" "$(cd "$T/here/sub" && pwd -P)" 'a relative directory resolves against the cwd, on one line, whatever CDPATH says'
  mkdir -p "$T/dash/-"
  got="$(cd "$T/dash" && OLDPWD="$T/elsewhere" _shmutant_abs -)"
  eq "$got" "$(cd "$T/dash/-" && pwd -P)" 'a directory named - is that directory, never cd -'
  mkdir -p "$T/nl/x" "$T/nl/x
"
  ( cd "$T/nl" && _shmutant_abs "x
" ); rc_is $? 1 'a name ending in a newline is refused rather than resolved to its sibling'
  # the sibling destination is left EMPTY: were the newline trimmed, the copy would land there
  # and be accepted, which is what the check below would see
  mkdir -p "$T/nl/src"; printf 'x\n' > "$T/nl/src/f"; mkdir -p "$T/nl/dst"
  shmutant_copy_tree "$T/nl/src" "$T/nl/dst
" 2>/dev/null; rc_is $? 1 'a copy destination ending in a newline is refused'
  [ -e "$T/nl/dst/f" ] && fail_ 'the copy landed on the sibling without the newline'
  shmutant_copy_tree "$T/nl/src
" "$T/nl/dst2" 2>/dev/null; rc_is $? 1 'a copy source ending in a newline is refused'
  mk_toy "$T/toy"; TOY="$T/toy"; shmutant_reset; shmutant_target lib.sh; shmutant_mut 'a' 'a' 'b' 'w'
  printf 'sibling\n' > "$T/stream"
  ( SHMUTANT_STREAM="$T/stream
" shmutant_pool lbl "$T/wd" toy_prepare toy_run > /dev/null 2>"$T/e" ); rc_is $? 2 'a stream path ending in a newline is refused'
  has "$(cat "$T/e")" 'newline' 'says why'
  eq "$(cat "$T/stream")" sibling 'and the sibling stream was not written to'
  cd() { builtin cd "$@" && echo LISTING; }; pwd() { echo SHADOW; }
  got="$(_shmutant_abs "$T/here/sub")"; unset -f cd pwd
  eq "$got" "$(cd "$T/here/sub" && pwd -P)" 'a caller'"'"'s cd or pwd function does not stand in for the builtins'
}

t_pool_refuses_a_workdir_it_did_not_create_entries_in() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  # a caller's own pristine directory under the workdir, with no shmutant marker
  mkdir -p "$T/wd/pristine"; printf 'mine\n' > "$T/wd/pristine/precious"
  pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 2 'a workdir holding a pristine that shmutant did not create is refused'
  has "$ERR" 'not created by shmutant' 'says why'
  eq "$(cat "$T/wd/pristine/precious")" mine 'and the caller'"'"'s directory was not emptied'
  mkdir -p "$T/wd2/mut-3"; printf 'x\n' > "$T/wd2/mut-3/keep"
  ( set -f; shopt -s failglob; shmutant_pool lbl "$T/wd2" toy_prepare toy_run > /dev/null 2>&1 ); rc_is $? 2 'a mut-N of the caller'"'"'s is refused too, whatever the caller'"'"'s glob options'
  [ -e "$T/wd2/mut-3/keep" ] || fail_ 'the caller'"'"'s entry was removed'
  pool lbl "$T/wd3" toy_prepare toy_run
  rc_is "$RC" 0 'an empty workdir is marked and used'
  [ -e "$T/wd3/.shmutant" ] || fail_ 'the marker was not written'
  pool lbl "$T/wd3" toy_prepare toy_run
  rc_is "$RC" 0 'and a marked workdir is reused'
  mkdir -p "$T/wd4/.shmutant" "$T/wd4/pristine"; printf 'mine\n' > "$T/wd4/pristine/precious"
  pool lbl "$T/wd4" toy_prepare toy_run
  rc_is "$RC" 2 'a directory named .shmutant is not the marker'
  eq "$(cat "$T/wd4/pristine/precious")" mine 'and the caller'"'"'s pristine stayed'
  mkdir -p "$T/wd5/pristine"; ln -s "$T/nowhere" "$T/wd5/.shmutant"
  pool lbl "$T/wd5" toy_prepare toy_run
  rc_is "$RC" 2 'a symlink named .shmutant is not the marker'
  # a caller's own .shmutant (a config file, an empty sentinel) beside a pristine of theirs is
  # not the marker either: the marker shmutant writes carries a recognisable line
  mkdir -p "$T/wd6/pristine"; printf 'mine\n' > "$T/wd6/pristine/precious"; printf 'config=1\n' > "$T/wd6/.shmutant"
  pool lbl "$T/wd6" toy_prepare toy_run
  rc_is "$RC" 2 'a caller file named .shmutant is not the marker'
  has "$ERR" 'not the marker shmutant writes' 'says why'
  eq "$(cat "$T/wd6/pristine/precious")" mine 'and the caller'"'"'s pristine stayed'
  mkdir -p "$T/wd7/pristine"; printf 'mine\n' > "$T/wd7/pristine/precious"; : > "$T/wd7/.shmutant"
  pool lbl "$T/wd7" toy_prepare toy_run
  rc_is "$RC" 2 'an empty file named .shmutant is not the marker'
  eq "$(cat "$T/wd7/pristine/precious")" mine 'and that pristine stayed too'
  eq "$(cat "$T/wd3/.shmutant")" 'shmutant workdir' 'the marker shmutant writes is the recognisable line'
}

t_pool_marker_is_the_whole_file_it_writes() {
  # the marker is the whole file shmutant writes, the line `shmutant workdir` and its newline: a
  # caller's .shmutant that begins with that line, or holds it beside anything else, is refused,
  # and the pristine, base-N and mut-N entries beside it stay
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  local i=0 e fmt
  # format, then what it is: printf turns each \n, \r and \0 into its byte
  local -a marks=(
    'shmutant workdir\nforeign contents\n'  'a line after the marker'
    'shmutant workdir\n\n'                  'a blank line after the marker'
    'shmutant workdir'                      'the marker without its newline'
    'shmutant workdir\r\n'                  'the marker ending in CRLF'
    'shmutant workdir\r'                    'seventeen bytes that are not the marker'
    'shmutant workdir\0'                    'a NUL byte where the newline belongs'
    'shmutant workdir\n\0'                  'a NUL byte after the marker'
    'shmutant workdir\n\0foreign\n'         'a NUL byte, then a line, after the marker'
    'shmutant\0workdir\n'                   'a NUL byte inside the marker'
    "shmutant workdir\\n$(printf '%080d' 0)\\n" 'a line past the read bound after the marker'
  )
  while [ "$i" -lt "${#marks[@]}" ]; do
    fmt="${marks[i]}"; e="$T/wd$i"
    mkdir -p "$e/pristine" "$e/base-1" "$e/mut-1"
    printf 'mine\n' > "$e/pristine/precious"; printf 'mine\n' > "$e/base-1/precious"; printf 'mine\n' > "$e/mut-1/precious"
    # shellcheck disable=SC2059 # the format is the fixture
    printf "$fmt" > "$e/.shmutant"
    pool lbl "$e" toy_prepare toy_run
    rc_is "$RC" 2 "${marks[i + 1]} is not the marker"
    has "$ERR" 'not the marker shmutant writes' "${marks[i + 1]}: says why"
    eq "$(cat "$e/pristine/precious" "$e/base-1/precious" "$e/mut-1/precious")" $'mine\nmine\nmine' "${marks[i + 1]}: the caller's pristine, base-1 and mut-1 stayed"
    i=$((i + 2))
  done
  # the file shmutant writes is accepted, and is still those seventeen bytes after the run
  mkdir -p "$T/ok"; printf 'shmutant workdir\n' > "$T/ok/.shmutant"
  pool lbl "$T/ok" toy_prepare toy_run
  rc_is "$RC" 0 'the exact marker marks the workdir'
  eq "$(wc -c < "$T/ok/.shmutant" | tr -d ' ')" 17 'the marker is the one line, newline included'
  # and whatever the caller's shell options: the check runs in the caller's shell
  ( set -euC -o pipefail; IFS=:; shopt -s nocasematch extglob; shmutant_pool lbl "$T/ok" toy_prepare toy_run ) > /dev/null 2>&1
  rc_is $? 0 'a strict caller with an odd IFS still reuses a marked workdir'
  ( set -euC -o pipefail; IFS=:; shopt -s nocasematch extglob; shmutant_pool lbl "$T/wd0" toy_prepare toy_run ) > /dev/null 2>&1
  rc_is $? 2 'and still refuses a .shmutant with a line after the marker'
  [ -e "$T/wd0/pristine/precious" ] || fail_ 'the strict caller'"'"'s refused workdir lost its pristine'
  # A read that fails partway still assigns the bytes it got, with the status the end of the file
  # gives: one that stopped after the marker's seventeen bytes of a longer file is stood in for
  # here (the pool refuses a function named read; the check itself does not need one). The size
  # is what refuses it, and a size that cannot be read refuses it too.
  ( read() { line=$'shmutant workdir\n'; return 1; }
    _shmutant_workdir_owned lbl "$T/wd0" 2>/dev/null; rc_is $? 2 'a read that failed after the marker'"'"'s bytes of a longer file is not the marker'
    _shmutant_workdir_owned lbl "$T/ok" 2>/dev/null; rc_is $? 0 'fixture: the same read on the marker itself is the marker'
    exit "$_failed" ) || _failed=1
  ( command() { if [ "${1-}" = -p ] && [ "${2-}" = wc ]; then return 1; fi; builtin command "$@"; }
    _shmutant_workdir_owned lbl "$T/ok" 2>/dev/null; rc_is $? 2 'a marker whose size cannot be read is not the marker'
    exit "$_failed" ) || _failed=1
}

t_target_refuses_a_newline() {
  shmutant_reset; SHMUTANT_DECL_ERRORS=0
  shmutant_target "d
/lib.sh" 2>/dev/null; rc_is $? 2 'a target path with a newline is refused at declaration'
  eq "$SHMUTANT_DECL_ERRORS" 1 'and counted as a refused declaration'
}

t_pool_refuses_shadowed_builtins_and_posix_mode() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  # bounded: a pool that ran with kill neutralised could never end its own helpers
  set -m; ( kill() { :; }; shmutant_pool lbl "$T/wd" toy_prepare toy_run > /dev/null 2>"$T/e"; echo "$?" > "$T/rc" ) > /dev/null 2>&1 & local bg=$! i=0; set +m
  until [ -e "$T/rc" ]; do i=$((i + 1)); [ "$i" -lt 100 ] || break; sleep 0.1; done
  [ -e "$T/rc" ] || { kill -KILL -- -"$bg" 2>/dev/null; wait "$bg" 2>/dev/null; fail_ 'a pool with a shadowed kill ran instead of being refused'; return; }
  wait "$bg" 2>/dev/null
  eq "$(cat "$T/rc")" 2 'a function named kill is refused'
  has "$(cat "$T/e")" 'is not the builtin' 'says why'
  ( set -o posix; shmutant_pool lbl "$T/wd" toy_prepare toy_run > /dev/null 2>"$T/e" ); rc_is $? 2 'POSIX mode is refused'
  ( exit() { :; }; shmutant_pool lbl "$T/wd" toy_prepare toy_run > /dev/null 2>"$T/e5" ); rc_is $? 2 'a function named exit is refused'
  # bounded: a pool that ran with wait disabled could spin or hang
  set -m; ( enable -n wait; shmutant_pool lbl "$T/wd" toy_prepare toy_run > /dev/null 2>"$T/e6"; echo "$?" > "$T/rc6" ) > /dev/null 2>&1 & bg=$!; set +m; i=0
  until [ -e "$T/rc6" ]; do i=$((i + 1)); [ "$i" -lt 100 ] || break; sleep 0.1; done
  [ -e "$T/rc6" ] || { kill -KILL -- -"$bg" 2>/dev/null; wait "$bg" 2>/dev/null; fail_ 'a pool with wait disabled ran instead of being refused'; return; }
  wait "$bg" 2>/dev/null
  eq "$(cat "$T/rc6")" 2 'a wait disabled with enable is refused'
  has "$(cat "$T/e6")" 'is not the builtin' 'says why'
  has "$(cat "$T/e5")" 'is not the builtin' 'says why'
  # a shadow prepare introduces is caught before any worker relies on the builtin
  shadowing_kill_prepare() { toy_prepare "$1"; kill() { :; }; }
  set -m; ( shmutant_pool lbl "$T/wd" shadowing_kill_prepare toy_run > /dev/null 2>"$T/e4"; echo "$?" > "$T/rc2" ) > /dev/null 2>&1 & bg=$!; set +m; i=0
  until [ -e "$T/rc2" ]; do i=$((i + 1)); [ "$i" -lt 100 ] || break; sleep 0.1; done
  [ -e "$T/rc2" ] || { kill -KILL -- -"$bg" 2>/dev/null; wait "$bg" 2>/dev/null; fail_ 'a pool whose prepare shadowed kill ran instead of being refused'; return; }
  wait "$bg" 2>/dev/null
  eq "$(cat "$T/rc2")" 2 'a kill function defined by prepare is refused after prepare'
  has "$(cat "$T/e4")" 'is not the builtin' 'says why'
  has "$(cat "$T/e")" 'does not run with POSIX mode on' 'says why, at entry (not the recheck after prepare)'
  # a function named builtin prepare defined (after the source-time removal) that answers the
  # check's own question — printing "builtin" for type — together with a no-op kill: removed
  # before the check relies on the name, so the kill shadow is still found
  faking_prepare() { toy_prepare "$1"; eval 'builtin() { case "$1:$2" in type:-at) echo builtin ;; *) command "$@" ;; esac; }'; kill() { :; }; }
  set -m; ( shmutant_pool lbl "$T/wd" faking_prepare toy_run > /dev/null 2>"$T/e9"; echo "$?" > "$T/rc9" ) > /dev/null 2>&1 & bg=$!; set +m; i=0
  until [ -e "$T/rc9" ]; do i=$((i + 1)); [ "$i" -lt 100 ] || break; sleep 0.1; done
  [ -e "$T/rc9" ] || { kill -KILL -- -"$bg" 2>/dev/null; wait "$bg" 2>/dev/null; fail_ 'a pool whose prepare faked builtin ran instead of being refused'; return; }
  wait "$bg" 2>/dev/null
  eq "$(cat "$T/rc9")" 2 'a builtin faker prepare defined does not get a kill shadow past the check'
  has "$(cat "$T/e9")" 'kill is not the builtin' 'says why'
  # the same faker defined by a DEBUG trap of the caller's just before the shadow check, after
  # the pool's own removal on entry: the check removes it itself before it relies on the name
  set -m; ( kill() { :; }
    fake_builtin_once() { case "$1" in _shmutant_no_shadows*) trap - DEBUG; eval 'builtin() { case "$1:$2" in type:-at) echo builtin ;; *) command "$@" ;; esac; }' ;; esac; }
    set -T; trap 'fake_builtin_once "$BASH_COMMAND"' DEBUG
    marking_prepare() { : > "$T/prepared11"; toy_prepare "$1"; }
    shmutant_pool lbl "$T/wd" marking_prepare toy_run > /dev/null 2>"$T/e11"; echo "$?" > "$T/rc11" ) > /dev/null 2>&1 & bg=$!; set +m; i=0
  until [ -e "$T/rc11" ]; do i=$((i + 1)); [ "$i" -lt 100 ] || break; sleep 0.1; done
  [ -e "$T/rc11" ] || { kill -KILL -- -"$bg" 2>/dev/null; wait "$bg" 2>/dev/null; fail_ 'a pool under a builtin faker a trap defined before the check ran instead of being refused'; return; }
  wait "$bg" 2>/dev/null
  eq "$(cat "$T/rc11")" 2 'a builtin faker a DEBUG trap defined before the check does not get a kill shadow past it'
  has "$(cat "$T/e11")" 'kill is not the builtin' 'says why'
  # at entry, not at the check after prepare, which the pool makes with the faker already gone
  [ ! -e "$T/prepared11" ] || fail_ 'a builtin faker a DEBUG trap defined got a kill shadow past the check on entry: prepare ran'
  # a caller function named return (a special builtin) would turn the check's own refusal into
  # a no-op: it is removed, from posix mode, before the check relies on it, and the kill
  # shadow is then refused as usual
  set -m; ( eval 'return() { :; }'; kill() { :; }; shmutant_pool lbl "$T/wd" toy_prepare toy_run > /dev/null 2>"$T/e10"; echo "$?" > "$T/rc10" ) > /dev/null 2>&1 & bg=$!; set +m; i=0
  until [ -e "$T/rc10" ]; do i=$((i + 1)); [ "$i" -lt 300 ] || break; sleep 0.1; done
  [ -e "$T/rc10" ] || { kill -KILL -- -"$bg" 2>/dev/null; wait "$bg" 2>/dev/null; fail_ 'a pool under a caller function named return ran instead of being refused'; return; }
  wait "$bg" 2>/dev/null
  eq "$(cat "$T/rc10")" 2 'with return shadowed the refusal still returns'
  has "$(cat "$T/e10")" 'kill is not the builtin' 'says why'
  # POSIX mode turned on by prepare is refused after prepare, as it is at entry
  posix_prepare() { toy_prepare "$1"; set -o posix; }
  ( SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd-px" posix_prepare toy_run > /dev/null 2>"$T/e-px"; echo "rc=$?" > "$T/o-px" )
  has "$(cat "$T/o-px")" 'rc=2' 'a prepare that turned POSIX mode on is a harness error, not aborted rows'
  has "$(cat "$T/e-px")" 'prepare turned POSIX mode on' 'says why'
  # a punctuation builtin the harness relies on: the shadow check names it (the pool's own
  # arity guard, which uses [, would refuse a [ shadow first, so the check is exercised directly)
  ( eval '[() { :; }'; _shmutant_no_shadows lbl 2>"$T/e7" ); rc_is $? 2 'a function named [ is refused by the shadow check'
  has "$(cat "$T/e7")" 'is not the builtin' 'says why'
  # a CHLD trap prepare installs fires at most four times after prepare returns (the forks that
  # save the four held traps): every later fork the pool makes, through the shadow recheck and
  # the workers, runs with it held, so a handler cannot define a shadow after the recheck
  # cleared the name. A count is deterministic where catching the race is not.
  : > "$T/chld"
  counting_chld_prepare() { toy_prepare "$1"; trap 'echo x >> "$T/chld"' CHLD; }
  ( SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd" counting_chld_prepare toy_run > "$T/chld-out" 2>&1; rc=$?; trap - CHLD
    fires="$(grep -c x "$T/chld" 2>/dev/null || echo 0)"
    [ "$rc" -eq 0 ] || { echo "FAIL: $_unit: the pool failed ($rc) under a CHLD trap prepare installed: $(cat "$T/chld-out")"; exit 1; }
    [ "$fires" -le 4 ] || { echo "FAIL: $_unit: a CHLD trap prepare installed fired $fires times after prepare returned"; exit 1; }
    exit 0 ) || _failed=1
  # a DEBUG trap prepare leaves (with functrace, so it reaches every function and subshell)
  # runs before each of the few commands that save the traps and nothing past them: with it
  # armed it would run before every command of the pool and its workers (thousands)
  : > "$T/dbg"
  debug_prepare() { toy_prepare "$1"; set -T; trap 'echo "$BASH_COMMAND" >> "$T/dbg"' DEBUG; }
  ( SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd-dbg" debug_prepare toy_run > "$T/dbg-out" 2>&1; rc=$?; trap - DEBUG; set +T
    fires="$(grep -c . "$T/dbg" 2>/dev/null || echo 0)"
    [ "$rc" -eq 0 ] || { echo "FAIL: $_unit: the pool failed ($rc) under a DEBUG trap prepare left: $(cat "$T/dbg-out")"; exit 1; }
    [ "$fires" -le 40 ] || { echo "FAIL: $_unit: a DEBUG trap prepare left ran $fires times after prepare returned"; exit 1; }
    # and once handed back, the first command it sees is this caller's own (the rc=$? after the
    # pool call): every command of the pool, its return and the other traps' restoration
    # included, ran before it was handed back
    after="$(awk 'found { print; exit } /^trap - CHLD DEBUG RETURN ERR$/ { found = 1 }' "$T/dbg")"
    [ "$after" = 'rc=$?' ] || { echo "FAIL: $_unit: the first command a DEBUG trap saw once handed back was [$after], not this caller's own"; exit 1; }
    exit 0 ) || _failed=1
  # utilities are reached through command -p: a plan's function or a PATH prepare set to the
  # tree's bin does not stand in for ps, awk or ls
  shadowing_prepare() { toy_prepare "$1"; mkdir -p "$1/bin"; printf '#!/bin/sh\necho "1 1"\n' > "$1/bin/awk"; printf '#!/bin/sh\nexit 0\n' > "$1/bin/ps"; chmod +x "$1/bin/awk" "$1/bin/ps"; PATH="$1/bin:$PATH"; }
  awk() { echo "1 1"; }; ls() { :; }
  SHMUTANT_BASELINE=0 pool lbl "$T/wd" shadowing_prepare toy_run
  unset -f awk ls
  rc_is "$RC" 0 'killed'
  eq "$(verdict_of a)" killed 'the verdict came from the real awk and ls'
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'b' '$1 + $2' '$1 * $2' 'even-works' 'add-works'
  awk() { echo "1 1"; }
  SHMUTANT_BASELINE=0 pool lbl "$T/wd" shadowing_prepare toy_run
  unset -f awk
  eq "$(verdict_of b)" accidental 'a shadowing awk that claims every witness was not consulted: red without its witness stays accidental'
}

t_pool_reports_failed_prepare() {
  shmutant_reset; shmutant_target lib.sh; shmutant_mut 'r' 'a' 'b' 'w'
  bad_prepare() { return 1; }
  pool lbl "$T/wd" bad_prepare toy_run
  rc_is "$RC" 2 'a failing prepare is a harness error'
  has "$ERR" 'prepare failed' 'says so'
}

t_pool_validates_timeout() {
  shmutant_reset; shmutant_target lib.sh; shmutant_mut 'r' '$1 + $2' '$1 - $2' 'add-works'
  mk_toy "$T/toy"; TOY="$T/toy"
  SHMUTANT_TIMEOUT=abc pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 2 'a non-integer timeout is refused'
  has "$ERR" 'SHMUTANT_TIMEOUT' 'names the variable'
}

# --- units: one verdict each -----------------------------------------------------------------------------

t_verdict_scan_takes_literals_as_bytes() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  # a witness and a prefix that carry backslash escapes must match the bytes, not the escape
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add\nworks'
  escaping_run() { bash "$1/test.sh" > /dev/null 2>&1; echo 'RED\t: add\nworks here'; return 1; }
  SHMUTANT_BASELINE=0 SHMUTANT_RED_PREFIX='RED\t: ' pool lbl "$T/wd" toy_prepare escaping_run
  eq "$(verdict_of a)" killed 'a prefix and witness holding a literal backslash-t and backslash-n match the same bytes in the output'
}

t_witness_matches_a_whole_token() {
  # a witness is carried only as a whole token: a label that extends it is another assertion
  local fd
  scan() { exec {fd}< <(printf '%s\n' "$1"); _shmutant_scan_output "$fd" 'FAIL: ' "$2"; exec {fd}<&-; }
  scan 'FAIL: t_parse: parse-empty-list: got []' parse-empty
  eq "$SHMUTANT_RUN_RED$SHMUTANT_RUN_WITNESSED" 10 'a label that extends the witness with a hyphen does not carry it'
  scan 'FAIL: t_x: foobar' foo
  eq "$SHMUTANT_RUN_RED$SHMUTANT_RUN_WITNESSED" 10 'a label that extends the witness with a letter does not carry it'
  scan 'FAIL: t_x: xfoo' foo
  eq "$SHMUTANT_RUN_RED$SHMUTANT_RUN_WITNESSED" 10 'a label the witness ends does not carry it'
  scan 'FAIL: t_x: foo.sub: y' foo
  eq "$SHMUTANT_RUN_RED$SHMUTANT_RUN_WITNESSED" 10 'a dotted extension does not carry it'
  scan 'FAIL: t_parse: parse-empty: got []' parse-empty
  eq "$SHMUTANT_RUN_RED$SHMUTANT_RUN_WITNESSED" 11 'the witness followed by a colon is carried'
  scan 'FAIL: parse-empty' parse-empty
  eq "$SHMUTANT_RUN_RED$SHMUTANT_RUN_WITNESSED" 11 'the witness at the end of the line is carried'
  scan 'FAIL: t_x: foobar then foo here' foo
  eq "$SHMUTANT_RUN_RED$SHMUTANT_RUN_WITNESSED" 11 'a later whole-token occurrence is found past an extended one'
  scan 'FAIL: t_x: [foo]' '[foo]'
  eq "$SHMUTANT_RUN_RED$SHMUTANT_RUN_WITNESSED" 11 'a witness with its own punctuation is carried'
  # non-ASCII letters are token characters, whatever the locale or the awk
  scan 'FAIL: caféfoo: unrelated' foo
  eq "$SHMUTANT_RUN_RED$SHMUTANT_RUN_WITNESSED" 10 'a label that extends the witness with a non-ASCII letter does not carry it'
  scan 'FAIL: fooé: unrelated' foo
  eq "$SHMUTANT_RUN_RED$SHMUTANT_RUN_WITNESSED" 10 'nor one the witness begins before a non-ASCII letter'
  scan 'FAIL: t_x: (foo) café' foo
  eq "$SHMUTANT_RUN_RED$SHMUTANT_RUN_WITNESSED" 11 'ASCII punctuation around the witness carries it'
  scan 'FAIL: t_x: café: y' café
  eq "$SHMUTANT_RUN_RED$SHMUTANT_RUN_WITNESSED" 11 'a non-ASCII witness is carried as a whole token'
  # the witness is looked for after the prefix only: a witness that is a token of the prefix
  # itself is not carried by every red line
  scanp() { exec {fd}< <(printf '%s\n' "$1"); _shmutant_scan_output "$fd" "$2" "$3"; exec {fd}<&-; }
  scanp 'FAIL: t_x: oops' 'FAIL: ' FAIL
  eq "$SHMUTANT_RUN_RED$SHMUTANT_RUN_WITNESSED" 10 'a witness equal to the prefix word is not carried by the prefix'
  scanp 'FAIL: t_x: FAIL' 'FAIL: ' FAIL
  eq "$SHMUTANT_RUN_RED$SHMUTANT_RUN_WITNESSED" 11 'but it is carried when it follows the prefix'
  scanp 'not ok 1 - parse' 'not ok ' ok
  eq "$SHMUTANT_RUN_RED$SHMUTANT_RUN_WITNESSED" 10 'the TAP prefix does not carry a witness named ok'
  # every ASCII whitespace character is a boundary: CRLF output leaves a carriage return
  scan $'FAIL: add-works\r' add-works
  eq "$SHMUTANT_RUN_RED$SHMUTANT_RUN_WITNESSED" 11 'a carriage return after the witness (CRLF output) is a boundary'
  scan $'FAIL: x\fadd-works\vy' add-works
  eq "$SHMUTANT_RUN_RED$SHMUTANT_RUN_WITNESSED" 11 'form feed and vertical tab are boundaries too'
  # a scan that produced nothing (its descriptor cannot be read) is not a green run
  _shmutant_scan_output 199 'FAIL: ' foo 2>/dev/null
  eq "${SHMUTANT_RUN_SCAN_FAILED:-unset}" 1 'a scan whose descriptor cannot be read reports failure, not green'
  eq "$SHMUTANT_RUN_RED$SHMUTANT_RUN_WITNESSED" 00 'and asserts nothing'
  # and the pool makes it a harness error, not a survivor
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  ( _shmutant_scan_output() { SHMUTANT_RUN_RED=0; SHMUTANT_RUN_WITNESSED=0; SHMUTANT_RUN_SCAN_FAILED=1; }
    SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd" toy_prepare toy_run > "$T/out" 2> "$T/err" ); rc_is $? 2 'a run whose output could not be scanned is a harness error'
  has "$(cat "$T/err")" 'could not be scanned' 'says why'
  case "$(cat "$T/out")" in *survived*) fail_ 'an unscanned run was scored a survivor' ;; esac
}

t_scan_fails_when_awk_fails() {
  # awk's status is part of the scan's result: an awk that printed a pair and then exited non-zero
  # (a read that failed partway, or before its first line: some awks still reach END) scanned
  # nothing it can vouch for, whichever pair it printed. The awk is stubbed so that every host
  # sees the same failure.
  local fd pair
  for pair in '0 0' '1 0' '1 1'; do
    ( command() { if [ "${1-}" = -p ] && [ "${2-}" = awk ]; then printf '%s\n' "$pair"; return 2; fi; builtin command "$@"; }
      exec {fd}< <(printf 'FAIL: t_x: foo\n'); _shmutant_scan_output "$fd" 'FAIL: ' foo; exec {fd}<&-
      eq "$SHMUTANT_RUN_SCAN_FAILED$SHMUTANT_RUN_RED$SHMUTANT_RUN_WITNESSED" 100 "an awk that printed [$pair] and exited 2 is a failed scan that asserts nothing"
      exit "$_failed" ) || _failed=1
  done
  ( command() { if [ "${1-}" = -p ] && [ "${2-}" = awk ]; then printf '1 1\n'; return 0; fi; builtin command "$@"; }
    exec {fd}< <(printf 'FAIL: t_x: foo\n'); _shmutant_scan_output "$fd" 'FAIL: ' foo; exec {fd}<&-
    eq "$SHMUTANT_RUN_SCAN_FAILED$SHMUTANT_RUN_RED$SHMUTANT_RUN_WITNESSED" 011 'fixture: the same stub exiting 0 is a clean scan'
    exit "$_failed" ) || _failed=1
  # The issue's own case, with this host's awk: a descriptor on a directory, whose read fails.
  # Where the awk reports that failure (one-true-awk prints `0 0` and exits 2), the scan does too.
  mkdir -p "$T/scandir"
  # A main rule, so that the awk reads its input: one with only an END may never read.
  if ! command -p awk '{ }' < "$T/scandir" > /dev/null 2>&1; then
    exec {fd}< "$T/scandir"; _shmutant_scan_output "$fd" 'FAIL: ' foo; exec {fd}<&-
    eq "$SHMUTANT_RUN_SCAN_FAILED$SHMUTANT_RUN_RED$SHMUTANT_RUN_WITNESSED" 100 'a scan of a descriptor whose read failed is a failure, not a clean scan'
  else echo "note: $_unit: this host's awk reads a directory without failing; the stubbed cases above stand in"
  fi
}

t_pool_refuses_a_modified_pristine_tree() {
  # a callback that writes into the pristine tree after prepare (through ../../pristine from its
  # clone) is not cloned from again: every later row is unprepared and says why
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  shmutant_mut 'b' '$1 + $2' '$1 * $2' 'add-works'
  writing_run() { printf '\n# scribble\n' >> "$1/../../pristine/lib.sh"; bash "$1/test.sh"; }
  SHMUTANT_JOBS=1 SHMUTANT_BASELINE=0 pool lbl "$T/wd" toy_prepare writing_run
  eq "$(verdict_of a)" killed 'the first row ran before the tree was touched'
  eq "$(verdict_of b)" unprepared 'a row after a callback wrote into pristine is not cloned'
  has "$ERR" 'modified after prepare' 'says why'
  deleting_run() { rm -f "$1/../../pristine/test.sh"; bash "$1/test.sh"; }
  SHMUTANT_JOBS=1 SHMUTANT_BASELINE=0 pool lbl "$T/wd2" toy_prepare deleting_run
  eq "$(verdict_of b)" unprepared 'a row after a callback removed from pristine is not cloned'
  # reading pristine, and a prepared file dated in the future, are not modifications
  touch -t 203001010000 "$T/toy/lib.sh"
  reading_run() { cat "$1/../../pristine/lib.sh" > /dev/null; bash "$1/test.sh"; }
  SHMUTANT_JOBS=1 SHMUTANT_BASELINE=0 pool lbl "$T/wd3" toy_prepare reading_run
  rc_is "$RC" 0 'a callback that only reads pristine, with a future-dated file in it, is fine'
  eq "$(verdict_of b)" killed 'and every row is cloned'
  # a write to a file that was ALREADY newer than the stamp (future-dated) is still seen: the
  # fingerprint is content and metadata, not the set of newer paths
  SHMUTANT_JOBS=1 SHMUTANT_BASELINE=0 pool lbl "$T/wd4" toy_prepare writing_run
  eq "$(verdict_of b)" unprepared 'a write to a future-dated pristine file is seen'
  chmodding_run() { chmod 600 "$1/../../pristine/lib.sh"; bash "$1/test.sh"; }
  SHMUTANT_JOBS=1 SHMUTANT_BASELINE=0 pool lbl "$T/wd5" toy_prepare chmodding_run
  eq "$(verdict_of b)" unprepared 'a mode change in pristine (content and mtime unchanged) is seen'
  # a same-size content change written in place (no entry made or removed in pristine, so its
  # directory's mtime stands) with the file's timestamp put back: only the content sees it
  forging_run() { local f="$1/../../pristine/lib.sh"; sed 's/\$1 + \$2/$1 - $2/' "$f" > "$T/forged" && cat "$T/forged" > "$f"; touch -t 203001010000 "$f"; bash "$1/test.sh"; }
  SHMUTANT_JOBS=1 SHMUTANT_BASELINE=0 pool lbl "$T/wd6" toy_prepare forging_run
  eq "$(verdict_of b)" unprepared 'a same-size write with its timestamp forged back is seen by content'
  # a write between a worker's check of pristine and its copy (a concurrent callback), put back
  # before the next check: the CLONE is checked against the recorded state after the copy
  ( eval "$(declare -f _shmutant_pristine_state | sed '1s/_shmutant_pristine_state/_shmutant_pristine_state_real/')"
    # the write lands on the SECOND look at pristine: the first is the pool's own record of it
    _shmutant_pristine_state() { local out; out="$(_shmutant_pristine_state_real "$@")" || return 1; case "$1" in */pristine) echo x >> "$T/looks"; [ "$(grep -c x "$T/looks")" -eq 2 ] && printf '\n# raced\n' >> "$1/lib.sh" ;; esac; printf '%s' "$out"; }
    SHMUTANT_JOBS=1 SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd7" toy_prepare toy_run > "$T/out7" 2>"$T/err7" )
  has "$(cat "$T/out7")" $'\trow\tunprepared\ta\t' 'a clone taken while a callback wrote into pristine is not run'
  has "$(cat "$T/err7")" 'during the copy' 'says why'
  # the prepared root's own mode and mtime are in the fingerprint: a callback that changes
  # them (no inode, no descendant touched) is seen
  root_chmod_run() { chmod 700 "$1/../../pristine"; bash "$1/test.sh"; }
  SHMUTANT_JOBS=1 SHMUTANT_BASELINE=0 pool lbl "$T/wd10" toy_prepare root_chmod_run
  eq "$(verdict_of b)" unprepared 'a mode change on the prepared root is seen'
  root_touch_run() { touch -t 203001010000 "$1/../../pristine"; bash "$1/test.sh"; }
  SHMUTANT_JOBS=1 SHMUTANT_BASELINE=0 pool lbl "$T/wd11" toy_prepare root_touch_run
  eq "$(verdict_of b)" unprepared 'a timestamp change on the prepared root is seen'
  # a timestamp moved by seconds, within what `ls` shows (a day, for a file that old), on a
  # file and on the root: only an exact mtime tells them apart, where the platform has one
  # the platform's own capability, probed here and not through the library: a library that
  # failed to detect it must be caught, not deferred to
  if stat -c '%Y' / > /dev/null 2>&1 || stat -f '%m' / > /dev/null 2>&1; then
    touch -t 202001011200.00 "$T/toy/lib.sh" "$T/toy"
    seconds_run() { touch -t 202001011200.30 "$1/../../pristine/lib.sh"; bash "$1/test.sh"; }
    SHMUTANT_JOBS=1 SHMUTANT_BASELINE=0 pool lbl "$T/wd12" toy_prepare seconds_run
    eq "$(verdict_of b)" unprepared 'a timestamp moved by seconds on a prepared file is seen'
    root_seconds_run() { touch -t 202001011200.30 "$1/../../pristine"; bash "$1/test.sh"; }
    SHMUTANT_JOBS=1 SHMUTANT_BASELINE=0 pool lbl "$T/wd13" toy_prepare root_seconds_run
    eq "$(verdict_of b)" unprepared 'a timestamp moved by seconds on the prepared root is seen'
    # a caller's function named stat (or ls, or cksum) neither decides the stat form nor stands
    # in for the utility find execs: the file on the standard path does
    ( stat() { return 1; }; ls() { return 1; }; cksum() { return 1; }
      SHMUTANT_JOBS=1 SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd14" toy_prepare seconds_run > "$T/out14" 2>"$T/err14" )
    has "$(cat "$T/out14")" $'\trow\tunprepared\tb\t' "with caller functions named stat, ls and cksum the fingerprint still uses the utilities and sees the change: [$(head -c 200 "$T/err14")]"
  else
    echo "note: $_unit: no stat form here; exact timestamps are not in the fingerprint on this platform"
  fi
  # a regular file the pool cannot read makes the fingerprint fail, and the pool refuse
  if [ "$(id -u)" -ne 0 ]; then
    unreadable_prepare() { toy_prepare "$1"; printf 'secret\n' > "$1/unreadable"; chmod 000 "$1/unreadable"; }
    SHMUTANT_BASELINE=0 pool lbl "$T/wd8" toy_prepare toy_run
    rc_is "$RC" 0 'fixture: the pool runs before the unreadable file is added'
    SHMUTANT_BASELINE=0 pool lbl "$T/wd9" unreadable_prepare toy_run
    rc_is "$RC" 2 'a prepared tree holding a file whose content cannot be fingerprinted is refused, not passed over'
    has "$ERR" 'cannot fingerprint' 'says why'
    chmod 600 "$T/wd9/pristine/unreadable" 2>/dev/null
  fi
}

t_readonly_settings_do_not_kill_the_caller() {
  # a caller that made a setting readonly: accepted when already canonical, refused otherwise —
  # never assigned, which would end a non-interactive caller's shell
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  ( readonly SHMUTANT_TIMEOUT=5; SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd" toy_prepare toy_run > "$T/o" 2>/dev/null; echo "rc=$?" >> "$T/o" )
  has "$(cat "$T/o")" 'rc=0' 'a readonly setting already in canonical form is accepted and the caller shell survives'
  has "$(cat "$T/o")" $'\trow\tkilled\ta\t' 'and the pool ran'
  ( readonly SHMUTANT_TIMEOUT=05; SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd2" toy_prepare toy_run > /dev/null 2>"$T/e"; echo "rc=$?" > "$T/o2" )
  has "$(cat "$T/o2")" 'rc=2' 'a readonly setting not in canonical form is refused with status 2, and the caller shell survives'
  has "$(cat "$T/e")" 'readonly' 'says why'
  # shellcheck disable=SC2034
  ( readonly SHMUTANT_JOBS=2 SHMUTANT_RED_STATUS=1; SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd3" toy_prepare toy_run > "$T/o3" 2>/dev/null; echo "rc=$?" >> "$T/o3" )
  has "$(cat "$T/o3")" 'rc=0' 'readonly jobs and red status in canonical form are accepted'
  ( readonly SHMUTANT_SELECT=stale; SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd-sel" toy_prepare toy_run > /dev/null 2>"$T/e-sel"; echo "rc=$?" > "$T/o-sel" )
  has "$(cat "$T/o-sel")" 'rc=2' 'a readonly SHMUTANT_SELECT is refused before any worker starts'
  has "$(cat "$T/e-sel")" 'SHMUTANT_SELECT is readonly' 'says why'
  # a prepare that declares a common name readonly (n=7, say) reaches the pool's own local of
  # that name through dynamic scope: reported, with the pool's status, never assigned
  readonly_prepare() { toy_prepare "$1"; readonly n=7; }
  ( SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd-ro" readonly_prepare toy_run > /dev/null 2>"$T/e-ro"; echo "rc=$?" > "$T/o-ro" )
  has "$(cat "$T/o-ro")" 'rc=2' 'a prepare that made a pool name readonly is a harness error, and the caller shell survives'
  has "$(cat "$T/e-ro")" "made 'n' readonly" 'says why'
  # shellcheck disable=SC2034
  readonly_array_prepare() { toy_prepare "$1"; readonly base_sel=x; }
  ( SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd-ra" readonly_array_prepare toy_run > /dev/null 2>"$T/e-ra"; echo "rc=$?" > "$T/o-ra" )
  has "$(cat "$T/o-ra")" 'rc=2' 'a prepare that made a pool array readonly is a harness error too'
  has "$(cat "$T/e-ra")" "made 'base_sel' readonly" 'says why'
  # shellcheck disable=SC2034
  readonly_prc_prepare() { toy_prepare "$1"; readonly prc=7; }
  ( SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd-prc" readonly_prc_prepare toy_run > /dev/null 2>"$T/e-prc"; echo "rc=$?" > "$T/o-prc" )
  has "$(cat "$T/o-prc")" 'rc=2' "a prepare that made 'prc' readonly is a harness error: the status was captured elsewhere first"
  has "$(cat "$T/e-prc")" "made 'prc' readonly" 'says why'
  # a name an entry point declares local that the calling shell made readonly: bash refuses the
  # local, and the assignment after it would end a non-interactive shell. Each entry point
  # refuses first, and the caller survives
  mkdir -p "$T/ro-src" "$T/ro-dst"; printf 'x=1\n' > "$T/ro-src/f"; printf 'x=1\n' > "$T/ro-dst/f"
  ( readonly rc=7
    SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd-ro" toy_prepare toy_run > /dev/null 2>"$T/ro-e"; p=$?
    shmutant_copy_tree "$T/ro-src" "$T/ro-dst2" 2>>"$T/ro-e"; c=$?
    shmutant_mutate "$T/ro-dst/f" 'x=1' 'x=2' 2>>"$T/ro-e"; m=$?
    echo "pool=$p copy=$c mutate=$m" > "$T/ro" )
  eq "$(cat "$T/ro" 2>/dev/null)" 'pool=2 copy=1 mutate=1' 'with a readonly rc in the calling shell, each entry point refuses and the shell survives'
  eq "$(grep -c "the calling shell made 'rc' readonly" "$T/ro-e")" 3 'each says why'
  # the name the readonly probe itself once kept a local in (d), and a body local (label)
  ( readonly d=1 label=x
    SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd-ro2" toy_prepare toy_run > /dev/null 2>"$T/ro-e2"; echo "pool=$?" > "$T/ro2" )
  eq "$(cat "$T/ro2" 2>/dev/null)" 'pool=2' 'a readonly body local is refused at entry with the probe keeping no local of its own, and the shell survives'
  has "$(cat "$T/ro-e2")" "the calling shell made 'd' readonly" 'says why, naming the first of them'
  # the last name of the pool's list, whatever it is today: the check reaches the end of it
  local last; last="$(declare -f _shmutant_pool_locals_writable | awk '/^}/ { exit } { w = $NF } END { print w }')"
  [ -n "$last" ] && [ "$last" != '\' ] || fail_ "fixture: could not read the last name of the pool list: [$last]"
  ( readonly "$last"=1
    SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd-ro3" toy_prepare toy_run > /dev/null 2>"$T/ro-e3"; echo "pool=$?" > "$T/ro3" )
  eq "$(cat "$T/ro3" 2>/dev/null)" 'pool=2' "the last name of the list ($last) is checked too, and the shell survives"
  has "$(cat "$T/ro-e3")" "the calling shell made '$last' readonly" 'says why'
  # the prefixed name prepare's status is stashed in, made readonly by prepare: dynamic scope
  # reaches it too, so the status arrives as a positional parameter and the name is checked first
  ro_stash_prepare() { readonly _shmutant_pool_prc=7; toy_prepare "$@"; }
  ( SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd-stash" ro_stash_prepare toy_run > "$T/o-stash" 2>"$T/e-stash"; echo "rc=$?" >> "$T/o-stash" )
  has "$(cat "$T/o-stash")" 'rc=2' "a prepare that made '_shmutant_pool_prc' readonly is a harness error, and the caller survives"
  has "$(cat "$T/e-stash")" "made '_shmutant_pool_prc' readonly" 'says why'
  [ -d "$T/wd-stash/pristine" ] && fail_ 'the pristine tree was left behind after that refusal'
  # a caller's function named set, or the builtin disabled, before the preflight: the check
  # reaches past the function (and refuses the disabled builtin) instead of looping; a readonly
  # name is still seen, and a helper under a set function is refused as a shadow, not as a
  # false readonly collision
  set -m
  # (d: a name without an r in it, which a probe that read its own argument back would pass)
  ( set() { :; }; readonly d=1; SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd-set" toy_prepare toy_run > /dev/null 2>"$T/e-set"; echo "pool=$?" > "$T/o-set" ) > /dev/null 2>&1 & local bg=$! i=0
  ( enable -n set; SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd-set2" toy_prepare toy_run > /dev/null 2>"$T/e-set3"; echo "pool2=$?" > "$T/o-set3" ) > /dev/null 2>&1 & local bg3=$!
  ( set() { :; }; shmutant_copy_tree "$T/ro-src" "$T/ro-dst3" 2>"$T/e-set2"; echo "copy=$?" > "$T/o-set2" ) > /dev/null 2>&1 & local bg2=$!
  set +m
  until { [ -s "$T/o-set" ] && [ -s "$T/o-set2" ] && [ -s "$T/o-set3" ]; } || [ "$i" -ge 300 ]; do i=$((i + 1)); sleep 0.1; done
  kill -KILL -- -"$bg" -"$bg2" -"$bg3" 2>/dev/null; wait "$bg" "$bg2" "$bg3" 2>/dev/null
  eq "$(cat "$T/o-set" 2>/dev/null)" 'pool=2' 'a set function never loops the preflight: the pool refuses and the shell survives'
  has "$(cat "$T/e-set")" "the calling shell made 'd' readonly" 'the readonly name is still seen past a set function'
  eq "$(cat "$T/o-set3" 2>/dev/null)" 'pool2=2' 'a disabled set never loops the preflight either: the pool refuses and the shell survives'
  has "$(cat "$T/e-set3")" 'set is not the builtin' 'a disabled set is refused as a shadow'
  eq "$(cat "$T/o-set2" 2>/dev/null)" 'copy=1' 'copy_tree under a set function is refused'
  has "$(cat "$T/e-set2")" 'set is not the builtin' 'as a shadow'
  # a name a worker declares local (target), readonly in the calling shell: refused at entry
  # with status 2, not a worker dying and a row reported lost
  # shellcheck disable=SC2034
  ( readonly target=mine; SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd-tg" toy_prepare toy_run > /dev/null 2>"$T/e-tg"; echo "pool=$?" > "$T/o-tg" )
  eq "$(cat "$T/o-tg" 2>/dev/null)" 'pool=2' 'a readonly worker local is refused before any worker starts'
  has "$(cat "$T/e-tg")" "the calling shell made 'target' readonly" 'says why'
  # shellcheck disable=SC2034
  ( readonly dir=x; shmutant_mutate "$T/ro-dst/f" 'x=1' 'x=2' 2>"$T/e-dir"; echo "mutate=$?" > "$T/o-dir" )
  eq "$(cat "$T/o-dir" 2>/dev/null)" 'mutate=1' 'a readonly name of the mutate body is refused'
  has "$(cat "$T/e-dir")" "the calling shell made 'dir' readonly" 'says why'
  # a global the pool keeps its bookkeeping in (SHMUTANT_DIR_IDS), made readonly by the caller:
  # refused with status 2 before the pool's own reset of it, not a bare status 1
  ( readonly -A SHMUTANT_DIR_IDS 2>/dev/null || declare -Ar SHMUTANT_DIR_IDS=(); SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd-gl" toy_prepare toy_run > /dev/null 2>"$T/e-gl"; echo "pool=$?" > "$T/o-gl" )
  eq "$(cat "$T/o-gl" 2>/dev/null)" 'pool=2' 'a readonly bookkeeping global is refused at entry, and the shell survives'
  has "$(cat "$T/e-gl")" "the calling shell made 'SHMUTANT_DIR_IDS' readonly" 'says why'
  # the table's own arrays, made readonly: each declaration entry point refuses (2) instead of
  # ending the plan's shell at the first row
  ( declare -ar SHMUTANT_ROWS_NAME=(); shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works' 2>"$T/e-decl"; echo "mut=$?" > "$T/o-decl"; shmutant_target lib.sh 2>>"$T/e-decl"; echo "target=$?" >> "$T/o-decl"; shmutant_reset 2>>"$T/e-decl"; echo "reset=$?" >> "$T/o-decl"; shmutant_refuse 'r' 2>>"$T/e-decl"; echo "refuse=$?" >> "$T/o-decl" )
  eq "$(cat "$T/o-decl" 2>/dev/null)" $'mut=2\ntarget=2\nreset=2\nrefuse=2' 'shmutant_mut, shmutant_target, shmutant_reset and shmutant_refuse refuse a readonly table array, and the shell survives'
  eq "$(grep -c "made 'SHMUTANT_ROWS_NAME' readonly" "$T/e-decl")" 4 'each says why'
  [ -z "$(grep -c readonly "$T/e-set2" | grep -v '^0$')" ] || fail_ 'copy_tree under a set function reported a false readonly collision'
  # and a refused pool leaves no descriptor behind in the caller shell
  ( before="$(ls /dev/fd | wc -l | tr -d ' ')"; SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd-fd" readonly_prepare toy_run > /dev/null 2>&1; after="$(ls /dev/fd | wc -l | tr -d ' ')"; echo "$before $after" > "$T/fds" )
  eq "$(cut -d' ' -f1 "$T/fds")" "$(cut -d' ' -f2 "$T/fds")" "a refused pool closed its prepare capture descriptors: [$(cat "$T/fds")]"
  local phys; phys="$(cd "$T" && pwd -P)"
  ( readonly SHMUTANT_STREAM="$phys/ro.tsv"; SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd4" toy_prepare toy_run > /dev/null 2>/dev/null; echo "rc=$?" > "$T/o4" )
  has "$(cat "$T/o4")" 'rc=0' 'a readonly absolute physical stream path is accepted and the caller shell survives'
  has "$(cat "$phys/ro.tsv")" $'\trow\tkilled\ta\t' 'and the records went to it'
  ( cd "$T" && readonly SHMUTANT_STREAM=rel.tsv && SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd5" toy_prepare toy_run > /dev/null 2>"$T/e5"; echo "rc=$?" > "$T/o5" )
  has "$(cat "$T/o5")" 'rc=2' 'a readonly relative stream path is refused with status 2, not assigned'
  has "$(cat "$T/e5")" 'readonly' 'says why'
}

t_pool_refuses_alias_only_callbacks() {
  # a callback name defined only as an alias cannot be called by variable: refused up front,
  # not run into 127 and reported as mutation results
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  # shellcheck disable=SC2262
  ( shopt -s expand_aliases; alias aliased_run='toy_run'
    SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd" toy_prepare aliased_run > /dev/null 2>"$T/e"; echo "rc=$?" > "$T/rc" )
  has "$(cat "$T/rc")" 'rc=2' 'an alias-only run callback is a harness error'
  has "$(cat "$T/e")" 'run callback not found' 'says why'
  # shellcheck disable=SC2262
  ( shopt -s expand_aliases; alias aliased_prep='toy_prepare'
    SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd2" aliased_prep toy_run > /dev/null 2>"$T/e2"; echo "rc=$?" > "$T/rc2" )
  has "$(cat "$T/rc2")" 'rc=2' 'an alias-only prepare callback is a harness error'
  has "$(cat "$T/e2")" 'prepare callback not found' 'says why'
  # a builtin is not a callback either: exit would end this shell, return would leave the pool
  ( SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd3" exit toy_run > /dev/null 2>"$T/e3"; echo "rc=$?" > "$T/rc3" )
  has "$(cat "$T/rc3")" 'rc=2' 'exit as a prepare callback is refused, and the caller shell survives'
  has "$(cat "$T/e3")" 'a builtin such as exit or return' 'says why'
  ( SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd4" toy_prepare return > /dev/null 2>"$T/e4"; echo "rc=$?" > "$T/rc4" )
  has "$(cat "$T/rc4")" 'rc=2' 'return as a run callback is refused'
}

t_rewrite_is_pinned_against_a_sibling_swap() {
  # between the containment check and the rewrite, a concurrent sibling's callback swaps the
  # target's directory for a link to a caller-owned directory: the rewrite, pinned to the
  # directory it checked and naming the target by base name, does not follow it
  mk_toy "$T/toy"; TOY="$T/toy"; mkdir -p "$T/toy/sub" "$T/victim"; printf 'x=1\n' > "$T/toy/sub/extra.sh"; printf 'precious\n' > "$T/victim/extra.sh"
  shmutant_reset; shmutant_target sub/extra.sh
  shmutant_mut 'a' 'x=1' 'x=2' 'add-works'
  ( eval "$(declare -f _shmutant_target_ok | sed '1s/_shmutant_target_ok/_shmutant_target_ok_real/')"
    # the swap only in a clone (the pool also checks the table against pristine)
    _shmutant_target_ok() { _shmutant_target_ok_real "$@" || return 1; case "$1" in */tree*) rm -rf "$1/sub"; ln -s "$T/victim" "$1/sub" ;; esac; }
    SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd" toy_prepare toy_run > "$T/out" 2>"$T/err" )
  eq "$(cat "$T/victim/extra.sh")" precious 'a directory swapped for a link after the check is not rewritten through'
  has "$(cat "$T/out")" $'\trow\tunprepared\ta\t' 'the row is unprepared'
  has "$(cat "$T/err")" 'left the tree' 'says why'
  # a CDPATH holding a matching tree/… path does not redirect the pinned relative cd, nor
  # print into the verdict stream
  mkdir -p "$T/decoy/tree/sub"; printf 'x=1\n' > "$T/decoy/tree/sub/extra.sh"
  ( CDPATH="$T/decoy"; SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd-cd" toy_prepare toy_run > "$T/out-cd" 2>"$T/err-cd"; echo "rc=$?" > "$T/rc-cd" )
  # the toy's test never reads extra.sh, so this row is a survivor by design; what matters is
  # that it was rewritten in its own clone (survived, not unprepared) and nothing else leaked
  has "$(cat "$T/rc-cd")" 'rc=1' 'a CDPATH with a decoy tree does not derail the rewrite: the pool reports its survivor'
  has "$(cat "$T/out-cd")" $'\trow\tsurvived\ta\t' 'the row was rewritten in its own clone, not refused as moved'
  [ "$(grep -vc $'^shmutant\t' "$T/out-cd")" -eq 0 ] || fail_ 'a non-record line reached the verdict stream'
  eq "$(cat "$T/decoy/tree/sub/extra.sh")" x=1 'the decoy was not rewritten'
}

t_cli_abort_waits_for_the_child_and_names_its_identity() {
  # a signal that lands between the plan subshell's spawn and its registration is held, then
  # acted on once the child is known; and the escalation names the child with the identity
  # taken at the spawn, never by number alone
  local out
  out="$(SHMUTANT="$SHMUTANT" bash -c '. "$SHMUTANT"; SHMUTANT_CLI_SPAWNING=1; _shmutant_cli_abort TERM; echo "pending=$SHMUTANT_CLI_ABORT_PENDING alive"' 2>/dev/null)"
  eq "$out" 'pending=TERM alive' 'a signal during the spawn window is recorded, not acted on'
  out="$(SHMUTANT="$SHMUTANT" bash -c '. "$SHMUTANT"; sleep 30 & SHMUTANT_CLI_CHILD=$!; SHMUTANT_CLI_CHILD_ID="$(_shmutant_identity "$!")"; _shmutant_kill_tree_twice() { printf "%s\n" "$1"; }; _shmutant_cli_abort TERM' 2>/dev/null)"
  case "$out" in [0-9]*:[0-9]*) ;; *) fail_ "the CLI abort escalated with [$out], not pid:identity" ;; esac
  # an identity that could not be taken at the spawn is passed as pid: (unverified, and so left
  # alone by the helper), never as a bare pid the helper would treat as certainly the child's
  out="$(SHMUTANT="$SHMUTANT" bash -c '. "$SHMUTANT"; sleep 30 & SHMUTANT_CLI_CHILD=$!; SHMUTANT_CLI_CHILD_ID=""; _shmutant_kill_tree_twice() { printf "%s\n" "$1"; }; _shmutant_cli_abort TERM' 2>/dev/null)"
  # the child is this shell's own unreaped child, which nobody else can have been given: by
  # bare pid, as the pool ends a worker whose identity was never read
  case "$out" in *:*) fail_ "with no identity the CLI abort escalated with [$out], not the bare pid of its own child" ;; [0-9]*) ;; *) fail_ "with no identity the CLI abort escalated with [$out]" ;; esac
}

t_mutate_takes_a_bare_relative_target_as_a_path() {
  # the worker rewrites a target by its base name in a pinned directory: to awk a bare `-` is
  # standard input and `x=1` an assignment, so a bare name is made a path first
  mkdir -p "$T/bare"; printf 'a=1\n' > "$T/bare/-"; printf 'a=1\n' > "$T/bare/x=1"
  ( cd "$T/bare" && shmutant_mutate - 'a=1' 'a=2' < /dev/null ); rc_is $? 0 'a target named - is rewritten'
  eq "$(cat "$T/bare/-")" a=2 'as a file, not standard input'
  ( cd "$T/bare" && shmutant_mutate x=1 'a=1' 'a=3' < /dev/null ); rc_is $? 0 'a target named like an assignment is rewritten'
  eq "$(cat "$T/bare/x=1")" a=3 'as a file'
}

t_stream_altered_in_place_is_reported() {
  # a callback that truncates, overwrites or appends to the SHMUTANT_STREAM file in place (same
  # inode) is seen: the pool checks the stream past what was there when opened against its own
  # private copy of the records
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  printf 'earlier\n' > "$T/s.tsv"
  ( SHMUTANT_STREAM="$T/s.tsv" SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd" toy_prepare toy_run > /dev/null 2>"$T/e"; echo "rc=$?" > "$T/rc" )
  has "$(cat "$T/rc")" 'rc=0' 'an untouched stream with earlier content passes'
  has "$(head -n 1 "$T/s.tsv")" earlier 'and the earlier content is kept'
  # truncated after the baseline record went out: that record is gone from the file
  truncating_run() { : > "$SHMUTANT_STREAM"; bash "$1/test.sh"; }
  ( SHMUTANT_STREAM="$T/s2.tsv" SHMUTANT_BASELINE=1 shmutant_pool lbl "$T/wd2" toy_prepare truncating_run > /dev/null 2>"$T/e2"; echo "rc=$?" > "$T/rc2" )
  has "$(cat "$T/rc2")" 'rc=2' 'a stream truncated in place by a callback is a harness error'
  has "$(cat "$T/e2")" 'truncated, overwritten or appended' 'says why'
  appending_run() { printf 'shmutant\t1\trow\tkilled\tfake\tlib.sh\tx\t0\tplanted\n' >> "$SHMUTANT_STREAM"; bash "$1/test.sh"; }
  ( SHMUTANT_STREAM="$T/s3.tsv" SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd3" toy_prepare appending_run > /dev/null 2>"$T/e3"; echo "rc=$?" > "$T/rc3" )
  has "$(cat "$T/rc3")" 'rc=2' 'a record a callback appended to the stream is a harness error'
}

t_cli_removes_only_the_workdir_it_created_by_identity() {
  # a plan whose prepare moves the automatic workdir away and puts a caller directory at its
  # path: the pool refuses to go on, and neither the normal nor the interrupted cleanup removes
  # what now sits there
  mk_toy "$T/toy"; TOY="$T/toy"
  mkdir -p "$T/toy/victim"; printf 'precious\n' > "$T/toy/victim/keep"
  cat > "$T/toy/plan-swap.sh" <<'EOF'
prepare() { printf '%s' "$SHMUTANT_CLI_WD" > "$SHMUTANT_PLAN_DIR/wdpath"; mv "$SHMUTANT_CLI_WD" "$SHMUTANT_CLI_WD.moved" && mv "$SHMUTANT_PLAN_DIR/victim" "$SHMUTANT_CLI_WD"; printf '%s' "$SHMUTANT_CLI_DONE_PATH" > "$SHMUTANT_PLAN_DIR/donepath"; printf 'precious\n' > "$SHMUTANT_CLI_DONE_PATH"; shmutant_copy_tree "$SHMUTANT_PLAN_DIR" "$1"; }
run() { bash "$1/test.sh"; }
shmutant_target lib.sh
shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
EOF
  mkdir -p "$T/tmpd"
  TMPDIR="$T/tmpd" bash "$SHMUTANT" run "$T/toy/plan-swap.sh" --no-baseline > /dev/null 2>"$T/e"; rc_is $? 2 'a workdir prepare replaced is a harness error'
  local wd; wd="$(cat "$T/toy/wdpath" 2>/dev/null)"
  [ -n "$wd" ] || fail_ 'fixture: the plan did not record the workdir path'
  [ -f "$wd/keep" ] || fail_ 'the caller directory put at the automatic workdir path was removed'
  has "$(cat "$T/e")" 'prepare moved or replaced it' 'the pool says why, after prepare'
  local dp; dp="$(cat "$T/toy/donepath" 2>/dev/null)"
  [ -n "$dp" ] && [ "$(cat "$dp" 2>/dev/null)" = precious ] || fail_ 'the caller file planted at the completion path inside the replaced workdir was removed'
  has "$(cat "$T/e")" 'no longer the workdir this run created' 'the CLI says why it left it'
  rm -rf "$T/tmpd"; mkdir -p "$T/tmpd" "$T/toy/victim"; printf 'precious\n' > "$T/toy/victim/keep"
  # the same swap during a prepare that is then interrupted
  sed 's/shmutant_copy_tree "\$SHMUTANT_PLAN_DIR" "\$1"; }/: > "$SHMUTANT_PLAN_DIR\/swapped"; sleep 5; shmutant_copy_tree "$SHMUTANT_PLAN_DIR" "$1"; }/' "$T/toy/plan-swap.sh" > "$T/toy/plan-swap-slow.sh"
  grep -q 'swapped' "$T/toy/plan-swap-slow.sh" || fail_ 'fixture: the slow plan was not derived'
  TMPDIR="$T/tmpd" bash "$SHMUTANT" run "$T/toy/plan-swap-slow.sh" --no-baseline > /dev/null 2>"$T/e2" & local cli=$!
  wait_for "$T/toy/swapped" || fail_ 'fixture: the slow prepare never swapped'
  kill -TERM "$cli"; wait "$cli" 2>/dev/null
  wd="$(cat "$T/toy/wdpath" 2>/dev/null)"
  [ -f "$wd/keep" ] || fail_ 'the interrupted cleanup removed the caller directory at the automatic workdir path'
  has "$(cat "$T/e2")" 'no longer the workdir this run created' 'the interrupted CLI says why it left it'
  # a completion report that never arrives (the plan closed the channel) after prepare set
  # SHMUTANT_KEEP=1: the keep channel's last report decides, and the workdir is kept
  rm -rf "$T/tmpd"; mkdir -p "$T/tmpd"
  cat > "$T/toy/plan-noreport.sh" <<'EOF'
prepare() { SHMUTANT_KEEP=1; eval "exec $SHMUTANT_CLI_DONE_FD>&-"; shmutant_copy_tree "$SHMUTANT_PLAN_DIR" "$1"; }
run() { bash "$1/test.sh"; }
shmutant_target lib.sh
shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
EOF
  TMPDIR="$T/tmpd" bash "$SHMUTANT" run "$T/toy/plan-noreport.sh" --no-baseline > /dev/null 2>"$T/e3"; rc_is $? 2 'a run whose completion report never arrived is a harness error'
  [ "$(find "$T/tmpd" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')" -ge 1 ] || fail_ 'the workdir was removed although prepare had set SHMUTANT_KEEP=1 and the completion report never arrived'
  has "$(cat "$T/e3")" 'workdir kept' 'and says so'
}

t_pool_leaves_a_replaced_workdir_alone() {
  # prepare moves the workdir away and puts a caller directory at its path: whether prepare
  # then fails (a non-empty pristine there) or succeeds, nothing at that path is removed — the
  # prepared tree is removed only from the directory the pool marked, and a readonly
  # SHMUTANT_KEEP changes nothing about that
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  swap_prepare() { local w="${1%/pristine}"; mv "$w" "$w.moved" && mv "$T/victim" "$w"; shmutant_copy_tree "$TOY" "$1"; }
  mkdir -p "$T/victim/pristine"; printf 'precious\n' > "$T/victim/pristine/keep"
  mkdir -p "$T/wd"; SHMUTANT_BASELINE=0 pool lbl "$T/wd" swap_prepare toy_run
  rc_is "$RC" 2 'a prepare that failed in a replaced workdir is a harness error'
  [ -f "$T/wd/pristine/keep" ] || fail_ 'the caller directory at the workdir path lost its pristine entry after a failed prepare'
  mkdir -p "$T/victim/pristine"; printf 'precious\n' > "$T/victim/keep"
  mkdir -p "$T/wd2"; SHMUTANT_BASELINE=0 pool lbl "$T/wd2" swap_prepare toy_run
  rc_is "$RC" 2 'a workdir prepare replaced stops the pool'
  has "$ERR" 'prepare moved or replaced it' 'says why, after prepare'
  [ -f "$T/wd2/keep" ] && [ -d "$T/wd2/pristine" ] || fail_ 'the caller directory at the workdir path was emptied after prepare succeeded'
  mkdir -p "$T/victim/pristine"; printf 'precious\n' > "$T/victim/pristine/keep"
  mkdir -p "$T/wd3"
  # shellcheck disable=SC2034
  ( readonly SHMUTANT_KEEP=0; SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd3" swap_prepare toy_run > /dev/null 2>"$T/e3"; echo "rc=$?" > "$T/o3" )
  has "$(cat "$T/o3")" 'rc=2' 'with a readonly SHMUTANT_KEEP the pool still stops, and the caller shell survives'
  [ -f "$T/wd3/pristine/keep" ] || fail_ 'with a readonly SHMUTANT_KEEP the caller directory at the workdir path lost its pristine entry'
  # the pool's own tree moved into the replacement: the directory at the path is still not the
  # one the pool marked, and the tree is left where the caller put it
  swap_prepare_keeping_tree() { local w="${1%/pristine}"; mv "$w" "$w.moved" && mv "$T/victim" "$w" && mv "$w.moved/pristine" "$1"; shmutant_copy_tree "$TOY" "$1"; }
  rm -rf "$T/victim"; mkdir -p "$T/victim"; printf 'precious\n' > "$T/victim/keep"
  mkdir -p "$T/wd4"; SHMUTANT_BASELINE=0 pool lbl "$T/wd4" swap_prepare_keeping_tree toy_run
  rc_is "$RC" 2 'a workdir prepare replaced stops the pool, with the pool'"'"'s own tree moved into the replacement'
  [ -f "$T/wd4/pristine/lib.sh" ] || fail_ 'the prepared tree was removed from a directory that is not the one the pool marked'
}

t_rewrite_refuses_a_worker_directory_swapped_after_the_clone() {
  # after the clone was checked, a sibling's callback renames this worker's directory away and
  # puts an ordinary directory with a matching target path there: the rewrite, pinned to the
  # worker's directory by identity before it descends, does not touch the replacement
  mk_toy "$T/toy"; TOY="$T/toy"; mkdir -p "$T/toy/sub"; printf 'x=1\n' > "$T/toy/sub/extra.sh"
  shmutant_reset; shmutant_target sub/extra.sh
  shmutant_mut 'a' 'x=1' 'x=2' 'add-works'
  ( eval "$(declare -f _shmutant_target_ok | sed '1s/_shmutant_target_ok/_shmutant_target_ok_real/')"
    _shmutant_target_ok() { _shmutant_target_ok_real "$@" || return 1; case "$1" in */tree*) local d="${1%/tree*}"; printf '%s' "$d" > "$T/dpath"; mv "$d" "$d.moved"; mkdir -p "$d/tree/sub"; printf 'x=1\n' > "$d/tree/sub/extra.sh" ;; esac; }
    SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd" toy_prepare toy_run > "$T/out" 2>"$T/err" )
  local d; d="$(cat "$T/dpath" 2>/dev/null)"; [ -n "$d" ] || fail_ 'fixture: the swap never happened'
  eq "$(cat "$d/tree/sub/extra.sh")" x=1 'the replacement directory at the worker path was not rewritten'
  case "$(cat "$T/out")" in *$'\trow\tkilled\ta\t'*) fail_ 'the row was scored killed on a rewrite of a replacement directory' ;; esac
  rm -rf "$d" "$d.moved"
}

t_target_through_a_link_chain_to_an_absolute_link_is_refused() {
  # a relative link to an absolute in-tree link: the chain is followed, and the table refused
  # before any worker runs, not reported unprepared afterwards
  mk_toy "$T/toy"; TOY="$T/toy"
  chain_prepare() { toy_prepare "$1"; mkdir -p "$1/real"; cp "$1/lib.sh" "$1/real/lib.sh"; ln -s "$1/real" "$1/b"; ln -s b "$1/a"; }
  shmutant_reset; shmutant_target a/lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  SHMUTANT_BASELINE=0 pool lbl "$T/wd" chain_prepare toy_run
  rc_is "$RC" 2 'a target reached through a relative link to an absolute in-tree link is refused up front'
  has "$ERR" 'absolute one' 'says why'
  case "$OUT" in *$'\trow\t'*) fail_ 'a row ran on a refused table' ;; esac
  # a relative target with several components, one of which is an absolute link
  multi_prepare() { toy_prepare "$1"; mkdir -p "$1/real/sub"; cp "$1/lib.sh" "$1/real/sub/lib.sh"; ln -s "$1/real" "$1/c"; ln -s c/sub "$1/a"; }
  shmutant_reset; shmutant_target a/lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  SHMUTANT_BASELINE=0 pool lbl "$T/wd2" multi_prepare toy_run
  rc_is "$RC" 2 'a relative link whose target passes through an absolute in-tree link is refused up front'
  case "$OUT" in *$'\trow\t'*) fail_ 'a row ran on a refused table (multi-component target)' ;; esac
  # a chain that leaves the root and comes back in: what lies outside is not cloned
  out_prepare() { toy_prepare "$1"; mkdir -p "$1/real" "$1/../outside"; cp "$1/lib.sh" "$1/real/lib.sh"; ln -s ../outside "$1/a"; ln -s ../pristine/real "$1/../outside/b"; }
  shmutant_reset; shmutant_target a/b/lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  SHMUTANT_BASELINE=0 pool lbl "$T/wd3" out_prepare toy_run
  rc_is "$RC" 2 'a link chain that leaves the root and re-enters it is refused up front, not left for a clone to miss'
  case "$OUT" in *$'\trow\t'*) fail_ 'a row ran on a refused table (chain through outside)' ;; esac
}

t_public_helpers_are_immune_to_aliases_at_run_time() {
  # bash parses a command substitution when it runs: with expand_aliases on in the caller's
  # shell, a `$(printf …)` inside the library would expand the caller's alias at run time. Each
  # public entry point turns the option off for its duration and puts it back. In a separate
  # bash, in its own process group and bounded: a shell that hits a run-time parse error exits
  # (and must not take this runner's EXIT trap with it), and one whose path resolution spins on
  # aliased output never returns (`timeout` is not portable, so the bound is a poll).
  mkdir -p "$T/src/sub"; printf 'x=1\n' > "$T/src/f"; printf 'x=1\n' > "$T/src/sub/g"
  mk_toy "$T/toy"
  : > "$T/alias-out"
  set -m
  ( SHMUTANT="$SHMUTANT" T="$T" bash -c '
    . "$SHMUTANT"; shopt -s expand_aliases; alias printf="echo ALIASED"; alias command="echo ALIASED"; alias ls="echo ALIASED"
    shmutant_copy_tree "$T/src" "$T/dst" 2>&1 || { echo "copy rc=$?"; exit 1; }
    shopt -q expand_aliases || { echo "aliases not put back"; exit 1; }
    shmutant_mutate "$T/dst/f" "x=1" "x=2" 2>&1 || { echo "mutate rc=$?"; exit 1; }
    prep() { shmutant_copy_tree "$T/toy" "$1"; }; runit() { bash "$1/test.sh"; }
    shmutant_reset; shmutant_target lib.sh; shmutant_mut a "\$1 + \$2" "\$1 - \$2" add-works
    SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wdn" prep runit > /dev/null 2>&1 || { echo "pool rc=$?"; exit 1; }
    shopt -q expand_aliases || { echo "aliases not put back after a pool whose prepare used copy_tree"; exit 1; }
    echo ok' > "$T/alias-out" 2>&1; echo "rc=$?" >> "$T/alias-out" ) 2>/dev/null & local child=$! i=0
  set +m
  until grep -q '^rc=' "$T/alias-out" 2>/dev/null || [ "$i" -ge 600 ]; do i=$((i + 1)); sleep 0.1; done
  grep -q '^rc=' "$T/alias-out" 2>/dev/null || { kill -KILL -- -"$child" 2>/dev/null; wait "$child" 2>/dev/null; fail_ 'copy_tree or mutate under run-time aliases never returned'; return; }
  wait "$child" 2>/dev/null
  has "$(cat "$T/alias-out")" 'rc=0' "copy_tree and mutate run under run-time aliases: [$(cat "$T/alias-out")]"
  has "$(cat "$T/alias-out")" ok 'and the aliased shell survived them'
  [ -f "$T/dst/sub/g" ] || fail_ 'copy_tree under run-time aliases did not copy'
  eq "$(cat "$T/dst/f" 2>/dev/null)" x=2 'mutate under run-time aliases rewrote the file'
  # a caller whose printf or [ is a function: the pool refuses the shadow (status 2), and the
  # caller's expand_aliases is still on afterwards — the alias helpers use the builtin and
  # the keyword, not the shadowed names
  shmutant_reset; shmutant_target lib.sh; shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  ( shopt -s expand_aliases; printf() { :; }
    SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wdp" toy_prepare toy_run > /dev/null 2>&1; rc=$?
    if shopt -q expand_aliases; then echo "on rc=$rc"; else echo "off rc=$rc"; fi > "$T/alias-printf" )
  eq "$(cat "$T/alias-printf")" 'on rc=2' "a printf function: the pool refuses it and the caller's expand_aliases is put back"
  ( shopt -s expand_aliases; eval '[() { return 0; }'
    SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wdb" toy_prepare toy_run > /dev/null 2>&1; rc=$?
    if shopt -q expand_aliases; then echo "on rc=$rc"; else echo "off rc=$rc"; fi > "$T/alias-bracket" )
  eq "$(cat "$T/alias-bracket")" 'on rc=2' "a [ function: the pool refuses it and the caller's expand_aliases is put back"
}

t_pool_refuses_a_workdir_swapped_between_rows() {
  # a callback that already ran moved the workdir away and put a caller directory, with a
  # mut-N entry of its own, at its path: the next row's directory is not made (or removed) there
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  shmutant_mut 'b' '$1 + $2' '$1 * $2' 'add-works'
  swapping_run() { local w; w="$(cd "$1/../.." && pwd -P)"; bash "$1/test.sh"; local rc=$?; mv "$w" "$w.moved" && mkdir -p "$w/mut-1" && printf 'precious\n' > "$w/mut-1/keep"; return "$rc"; }
  SHMUTANT_JOBS=1 SHMUTANT_BASELINE=0 pool lbl "$T/wd" toy_prepare swapping_run
  rc_is "$RC" 2 'a workdir swapped between rows is a harness error'
  has "$ERR" 'a callback moved or replaced it' 'says why, between rows'
  [ -f "$T/wd/mut-1/keep" ] || fail_ 'the caller directory at the workdir path lost its mut-1 entry'
  rm -rf "$T/wd.moved"
  # the same swap by a BASELINE callback that then fails: the rows it covers are skipped, and
  # their directories are recreated only in the workdir this pool marked
  base_swapping_run() { local w; w="$(cd "$1/../.." && pwd -P)"; mv "$w" "$w.moved" && mkdir -p "$w/mut-0" && printf 'precious\n' > "$w/mut-0/keep"; return 1; }
  SHMUTANT_JOBS=1 SHMUTANT_BASELINE=1 pool lbl "$T/wd2" toy_prepare base_swapping_run
  rc_is "$RC" 2 'a workdir swapped by a failing baseline is a harness error'
  [ -f "$T/wd2/mut-0/keep" ] || fail_ 'the caller directory at the workdir path lost its mut-0 entry on the skipped-row path'
  rm -rf "$T/wd2.moved"
}

t_stream_open_failure_is_rolled_back() {
  # the stream file opens but its private copy cannot be made: the open is rolled back, so the
  # next pool for the same stream opens it again, with a copy, rather than run without one
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  ( TMPDIR="$T/absent/dir" SHMUTANT_STREAM="$T/s.tsv" SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd" toy_prepare toy_run > /dev/null 2>"$T/e1"; echo "rc=$?" > "$T/rc1"
    SHMUTANT_STREAM="$T/s.tsv" SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd2" toy_prepare toy_run > /dev/null 2>"$T/e2"; echo "rc=$?" > "$T/rc2" )
  has "$(cat "$T/rc1")" 'rc=2' 'a stream whose private copy cannot be made is a harness error'
  has "$(cat "$T/e1")" 'private copy' 'says why'
  has "$(cat "$T/rc2")" 'rc=0' 'the next pool for the same stream opens it afresh and passes its integrity check'
  has "$(cat "$T/s.tsv")" $'\trow\tkilled\ta\t' 'and its records went to the stream'
  # a TMPDIR that resolves but cannot be written to (the copy itself fails): rolled back too
  if [ "$(id -u)" != 0 ]; then
    mkdir -p "$T/ro"; chmod 500 "$T/ro"
    ( TMPDIR="$T/ro" SHMUTANT_STREAM="$T/s2.tsv" SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd-ro" toy_prepare toy_run > /dev/null 2>"$T/e-ro"; echo "rc=$?" > "$T/rc-ro"
      SHMUTANT_STREAM="$T/s2.tsv" SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd-ro2" toy_prepare toy_run > /dev/null 2>"$T/e-ro2"; echo "rc=$?" >> "$T/rc-ro" )
    chmod 700 "$T/ro"
    eq "$(cat "$T/rc-ro")" $'rc=2\nrc=0' 'an unwritable TMPDIR fails the pool (2), and the next pool for the same stream, with TMPDIR back, opens it afresh'
    has "$(cat "$T/e-ro")" 'cannot create the private copy' 'says why'
  else echo "note: $_unit: running as root; an unwritable TMPDIR cannot be made"; fi
}

t_pool_status_survives_a_handler_that_shadows_return() {
  # a RETURN (or DEBUG) handler prepare leaves, with function tracing on, that defines a
  # function named return once verdicts exist: handed back only as the pool's outer function
  # returns, with its status settled, it cannot turn a survivor's status 1 into 0
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  shmutant_mut 'b' '$1 + $2' '$2 + $1' 'add-works'
  return_prepare() { toy_prepare "$1"; set -T; trap 'if [ -n "${SHMUTANT_RES_VERDICT[*]:-}" ]; then return() { :; }; fi' RETURN; }
  ( SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd" return_prepare toy_run > "$T/out" 2>"$T/err"; rc=$?
    echo "rc=$rc" > "$T/rc"; trap -p RETURN > "$T/trap"; exit 0 )
  has "$(cat "$T/rc")" 'rc=1' "a surviving row's status 1 survives a RETURN handler that shadows return: [$(head -c 200 "$T/err")]"
  has "$(cat "$T/trap")" 'RETURN' "and the caller's RETURN trap was put back"
  debug_prepare2() { toy_prepare "$1"; set -T; trap 'if [ -n "${SHMUTANT_RES_VERDICT[*]:-}" ] && [ "$(type -t return)" != function ]; then return() { :; }; fi' DEBUG; }
  ( SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd2" debug_prepare2 toy_run > "$T/out2" 2>"$T/err2"; rc=$?
    trap - DEBUG; echo "rc=$rc" > "$T/rc2"; exit 0 )
  has "$(cat "$T/rc2")" 'rc=1' "a surviving row's status 1 survives a DEBUG handler that shadows return"
}

t_a_target_rewritten_during_the_run_is_not_trusted() {
  # with two workers, one row's callback reaches into the other's clone (through ../..), puts
  # the old literal back once that row's mutation is in, and lets its run go ahead: the target
  # is read again after the run, and a row whose target changed is a harness error, never a
  # survivor scored against code that was not the mutant
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  shmutant_mut 'b' '$1 + $2' '$1 * $2' 'add-works'
  # Row b's callback announces that its run has started (so the pool has already recorded the
  # target as written) and waits; row a's restores b's literal only then, and lets b go on.
  meddling_run() {
    local w i=0; w="$(cd "$1/../.." && pwd -P)"
    case "$1" in
      */mut-0/*) until [ -e "$T/b-started" ] || [ "$i" -ge 300 ]; do i=$((i + 1)); sleep 0.1; done
                 sed 's/\$1 \* \$2/$1 + $2/' "$w/mut-1/tree/lib.sh" > "$T/restored.n" && cat "$T/restored.n" > "$w/mut-1/tree/lib.sh"; : > "$T/restored" ;;
      */mut-1/*) : > "$T/b-started"; until [ -e "$T/restored" ] || [ "$i" -ge 300 ]; do i=$((i + 1)); sleep 0.1; done ;;
    esac
    bash "$1/test.sh"
  }
  SHMUTANT_JOBS=2 SHMUTANT_BASELINE=0 pool lbl "$T/wd" toy_prepare meddling_run
  [ -e "$T/restored" ] || fail_ 'fixture: the meddling callback never restored the sibling target'
  rc_is "$RC" 2 'a target rewritten during its run is a harness error'
  has "$ERR" 'not as the pool wrote it' 'says why'
  case "$OUT" in *$'\trow\tsurvived\tb\t'*) fail_ 'the row whose target was put back was scored a survivor' ;; esac
  # a TRANSIENT rewrite: the old literal put back for the test and the mutant reinjected, with
  # the file's timestamp forged back, before the callback returns — only the watchdog's
  # half-second sample of the target can see it
  rm -f "$T/restored" "$T/b-started"
  transient_run() {
    local w i=0; w="$(cd "$1/../.." && pwd -P)"
    case "$1" in
      */mut-0/*) until [ -e "$T/b-started" ] || [ "$i" -ge 300 ]; do i=$((i + 1)); sleep 0.1; done
                 cp -p "$w/mut-1/tree/lib.sh" "$T/mutant.copy"
                 sed 's/\$1 \* \$2/$1 + $2/' "$w/mut-1/tree/lib.sh" > "$T/restored.n" && cat "$T/restored.n" > "$w/mut-1/tree/lib.sh"; touch -r "$T/mutant.copy" "$w/mut-1/tree/lib.sh"; : > "$T/restored"
                 i=0; until [ -e "$T/b-done" ] || [ "$i" -ge 300 ]; do i=$((i + 1)); sleep 0.1; done
                 cat "$T/mutant.copy" > "$w/mut-1/tree/lib.sh"; touch -r "$T/mutant.copy" "$w/mut-1/tree/lib.sh"; : > "$T/reinjected" ;;
      */mut-1/*) : > "$T/b-started"; until [ -e "$T/restored" ] || [ "$i" -ge 300 ]; do i=$((i + 1)); sleep 0.1; done
                 bash "$1/test.sh"; local rc=$?; sleep 1.2; : > "$T/b-done"
                 i=0; until [ -e "$T/reinjected" ] || [ "$i" -ge 300 ]; do i=$((i + 1)); sleep 0.1; done; return "$rc" ;;
    esac
    bash "$1/test.sh"
  }
  SHMUTANT_JOBS=2 SHMUTANT_BASELINE=0 pool lbl "$T/wd2" toy_prepare transient_run
  [ -e "$T/reinjected" ] || fail_ 'fixture: the mutant was never reinjected'
  rc_is "$RC" 2 'a target rewritten and put back within its run, timestamps forged, is still a harness error'
  case "$OUT" in *$'\trow\tsurvived\tb\t'*) fail_ 'the row whose target was put back for its test was scored a survivor' ;; esac
  # a change to the target's metadata alone (its own callback, here) is not accepted either
  chmod_run() { chmod +x "$1/lib.sh"; bash "$1/test.sh"; }
  SHMUTANT_JOBS=1 SHMUTANT_BASELINE=0 pool lbl "$T/wd3" toy_prepare chmod_run
  rc_is "$RC" 2 'a target whose mode changed during its run is a harness error'
  has "$ERR" 'content or metadata' 'says why'
}

# shellcheck disable=SC2034
t_target_ck_fails_when_any_stage_fails() {
  # #29: a target's fingerprint is its mode, owner and size (ls, then awk), its exact mtime (stat,
  # where a form was found) and its content (cksum). A stage that fails fails the fingerprint, even
  # after printing all it would have printed: one missing a stage matches another missing it, and
  # a change to what that stage reads would pass unseen.
  mkdir -p "$T/w/tree" "$T/bin"; printf 'x\n' > "$T/w/tree/f"
  declare -gA SHMUTANT_DIR_IDS; SHMUTANT_DIR_IDS[k]="$(_shmutant_dir_id "$T/w")"
  _shmutant_stat_style
  local whole rc tool real out lines=3
  [ "$SHMUTANT_STAT_STYLE" != none ] || lines=2
  whole="$(_shmutant_target_ck "$T/w" tree/f k)"; rc_is $? 0 'a target read whole'
  eq "$(printf '%s\n' "$whole" | grep -c .)" "$lines" 'one line per stage'
  # ls and stat are found through _shmutant_std_bin: stand-ins that run the real tool, then fail
  eval "$(declare -f _shmutant_std_bin | sed '1s/^_shmutant_std_bin /_shmutant_std_bin_real /')"
  for tool in ls stat; do
    [ "$tool" = ls ] || [ "$SHMUTANT_STAT_STYLE" != none ] || continue
    real="$(_shmutant_std_bin_real "$tool")" || { fail_ "fixture: no $tool on the standard path"; continue; }
    printf '#!/bin/sh\n"%s" "$@"; exit 1\n' "$real" > "$T/bin/$tool" && chmod +x "$T/bin/$tool"
    out="$( _shmutant_std_bin() { if [ "$1" = "$tool" ]; then printf '%s' "$T/bin/$tool"; else _shmutant_std_bin_real "$@"; fi; }
            _shmutant_target_ck "$T/w" tree/f k )"; rc=$?
    [ "$rc" -ne 0 ] || fail_ "a failed $tool still gave a fingerprint: [$out]"
    # what it printed is what the real tool prints, up to its own stage: the chain stops there
    [ -n "$out" ] && case "$whole" in "$out"*) true ;; *) false ;; esac || fail_ "fixture: the failing $tool did not print what the real one does: [$out]"
  done
  # awk and cksum run through `command -p`: a shadow that runs the real tool, then fails. Not in
  # the directory's identity read, which fails on its own failed awk before anything is printed.
  for tool in awk cksum; do
    out="$( command() { if [ "$1" = -p ] && [ "$2" = "$tool" ] && [ "${FUNCNAME[1]}" != _shmutant_dir_id ]; then shift 2; builtin command -p "$tool" "$@"; return 1; fi; builtin command "$@"; }
            _shmutant_target_ck "$T/w" tree/f k )"; rc=$?
    [ "$rc" -ne 0 ] || fail_ "a failed $tool still gave a fingerprint: [$out]"
    # what it printed is what the real tool prints, up to its own stage: the chain stops there
    [ -n "$out" ] && case "$whole" in "$out"*) true ;; *) false ;; esac || fail_ "fixture: the failing $tool did not print what the real one does: [$out]"
  done
  # A platform with no stat form has no stat stage: the read is still whole without one.
  out="$( SHMUTANT_STAT_STYLE=none; _shmutant_target_ck "$T/w" tree/f k )"; rc_is $? 0 'a read with no stat form available'
  eq "$(printf '%s\n' "$out" | grep -c .)" 2 'and has no stat line'
}

# shellcheck disable=SC2034
t_target_sample_that_could_not_be_read_is_not_a_match() {
  # #29: the watchdog's sample of the target and the read after the run are matches only when the
  # read succeeded. A read that printed the very fingerprint the pool recorded and then failed is
  # not one: the row is a harness error, never a verdict on a target nobody could read.
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  eval "$(declare -f _shmutant_target_ck | sed '1s/^_shmutant_target_ck /_shmutant_target_ck_real /')"
  # The read runs whole and prints what it printed; it then fails while `$T/failing` exists (the
  # callback holds it for a few of the watchdog's half-second samples) or, for the read after the
  # run, once the run's output has been published, which happens only after the watchdog is gone.
  _shmutant_target_ck() {
    local o rc; o="$(_shmutant_target_ck_real "$@")"; rc=$?; printf '%s\n' "$o"
    [ ! -e "$T/failing" ] || return 1
    [ -z "${FAIL_AFTER_RUN:-}" ] || [ ! -e "$1/output" ] || return 1
    return "$rc"
  }
  failing_sample_run() { : > "$T/failing"; sleep 2; rm -f "$T/failing"; bash "$1/test.sh"; }
  SHMUTANT_BASELINE=0 pool lbl "$T/wd" toy_prepare failing_sample_run
  rc_is "$RC" 2 'a target sample that printed the fingerprint and failed is a harness error'
  has "$ERR" 'not as the pool wrote it' 'says why'
  [ "$(verdict_of a)" != killed ] || fail_ 'the row was scored on a sample that could not be read'
  FAIL_AFTER_RUN=1 SHMUTANT_BASELINE=0 pool lbl "$T/wd2" toy_prepare toy_run
  rc_is "$RC" 2 'a read after the run that printed the fingerprint and failed is a harness error'
  has "$ERR" 'not as the pool wrote it' 'says why, after the run too'
}

# fault <tool> <how> — define a `command` that fails <tool> when it runs as `command -p <tool>`:
# `after` runs the real tool and then fails; `empty` runs it with its output discarded and
# succeeds; `garble` does that and prints `x`; `file` is `after` only when stdin is not a pipe.
# Every other call is the real one.
fault() {
  _fault_tool="$1" _fault_how="$2"
  command() {
    if [ "$1" = -p ] && [ "$2" = "$_fault_tool" ]; then
      shift 2
      case "$_fault_how" in
        after) builtin command -p "$_fault_tool" "$@"; return 1 ;;
        empty) builtin command -p "$_fault_tool" "$@" > /dev/null; return 0 ;;
        garble) builtin command -p "$_fault_tool" "$@" > /dev/null; printf 'x\n'; return 0 ;;
        file) builtin command -p "$_fault_tool" "$@" || return; [ -p /dev/stdin ] || return 1; return 0 ;;
      esac
    fi
    builtin command "$@"
  }
}

t_dir_id_fails_when_any_stage_fails() {
  # #52: a directory's identity is its inode (ls -di, then awk) and its physical path. A stage that
  # fails fails the read, which prints nothing, even after the real tool printed: two failed reads
  # would otherwise be one identity. And a failed read is never a match, with an empty identity
  # (one that could not be recorded) least of all.
  mkdir -p "$T/d"
  local id out rc tool
  id="$(_shmutant_dir_id "$T/d")"; rc_is $? 0 'an identity read whole'
  case "$id" in [0-9]*:/*) ;; *) fail_ "an identity is an inode and a path: [$id]" ;; esac
  _shmutant_is_id "$T/d" "$id" || fail_ 'a directory does not match its own identity'
  out="$(_shmutant_dir_id "$T/absent")"; rc=$?
  [ "$rc" -ne 0 ] && [ -z "$out" ] || fail_ "an absent path has an identity: rc $rc [$out]"
  ! _shmutant_is_id "$T/absent" '' || fail_ 'an absent path matched an empty identity'
  for tool in ls awk; do
    out="$( fault "$tool" after; _shmutant_dir_id "$T/d" )"; rc=$?
    [ "$rc" -ne 0 ] && [ -z "$out" ] || fail_ "a failed $tool still gave an identity: rc $rc [$out]"
    ! ( fault "$tool" after; _shmutant_is_id "$T/d" "$id" ) || fail_ "a failed $tool still matched"
  done
  # An ls that succeeds and prints nothing, or an awk that prints what is no inode.
  out="$( fault ls empty; _shmutant_dir_id "$T/d" )"; rc=$?
  [ "$rc" -ne 0 ] && [ -z "$out" ] || fail_ "an ls that printed no inode still gave an identity: rc $rc [$out]"
  out="$( fault awk garble; _shmutant_dir_id "$T/d" )"; rc=$?
  [ "$rc" -ne 0 ] && [ -z "$out" ] || fail_ "an awk that printed no inode still gave an identity: rc $rc [$out]"
  # The physical path is a stage too, for a directory; a regular file has none.
  out="$( _shmutant_abs() { return 1; }; _shmutant_dir_id "$T/d" )"; rc=$?
  [ "$rc" -ne 0 ] && [ -z "$out" ] || fail_ "a directory whose physical path could not be read still gave an identity: rc $rc [$out]"
  : > "$T/file"
  out="$(_shmutant_dir_id "$T/file")"; rc_is $? 0 'a regular file has an identity'
  case "$out" in [0-9]*:) ;; *) fail_ "a regular file's identity is its inode alone: [$out]" ;; esac
}

t_stream_reads_fail_as_a_whole() {
  # #52: the verdict stream's identity, length and first bytes are read when it opens; its first
  # bytes and what follows them are read again at the end. Each read fails as a whole, any stage of
  # it. At the open the stream is refused and rolled back (a length never read is not zero); at the
  # end the stream is not intact (a checksum of no input matches another taken of no input, and an
  # empty private copy is what a pool that wrote nothing has).
  printf 'earlier\trecord\n' > "$T/s.tsv"
  local out tool how
  # try_open <tool> <how> — the open, with <tool> faulted: `<status> <cached> <descriptor>`
  try_open() {
    ( fault "$1" "$2"; SHMUTANT_STREAM="$T/s.tsv"
      _shmutant_open_stream lbl 2>"$T/open.err"; printf '%s %s %s' "$?" "${SHMUTANT_STREAM_OPENED-unset}" "${SHMUTANT_STREAM_FD-unset}" )
  }
  # try_intact <tool> <how> [record] — opened whole, then (after one record when asked) checked at
  # the end with <tool> faulted: the check's status
  try_intact() {
    ( SHMUTANT_STREAM="$T/s.tsv"
      _shmutant_open_stream lbl 2>/dev/null || exit 9
      if [ -n "${3:-}" ]; then printf 'new\trecord\n' >&"$SHMUTANT_STREAM_FD"; printf 'new\trecord\n' >&"$SHMUTANT_STREAM_COPY_W"; fi
      fault "$1" "$2"; _shmutant_stream_intact )
  }
  out="$(try_open none after)"
  case "$out" in "0 $T/s.tsv "[0-9]*) ;; *) fail_ "fixture: the stream did not open whole: [$out] [$(cat "$T/open.err")]" ;; esac
  for tool in ls:after awk:after wc:after tr:after tr:empty tr:garble dd:after cksum:after; do
    how="${tool#*:}"; tool="${tool%%:*}"
    out="$(try_open "$tool" "$how")"
    eq "$out" '2 unset unset' "an open whose $tool failed ($how) is refused and rolled back"
    has "$(cat "$T/open.err")" 'cannot read the identity, length or first bytes' "says why ($tool, $how)"
  done
  try_intact none after; rc_is $? 0 'fixture: an untouched stream with nothing written is intact'
  try_intact none after record; rc_is $? 0 'fixture: an untouched stream with a record written is intact'
  try_intact dd after record; rc_is $? 1 'an end check whose dd failed is not intact'
  try_intact tail after; rc_is $? 1 'an end check whose tail failed is not intact, with nothing written either'
  try_intact cksum file record; rc_is $? 1 'an end check whose checksum of the private copy failed is not intact'
}

t_pool_refuses_a_target_whose_link_count_cannot_be_read() {
  # #52: the pool refuses a target whose hard-link count could not be read: an empty count is no
  # evidence of a single link, and compared with -gt it read as false, so the target was taken.
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh; shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  _shmutant_link_count() { return 1; }
  pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 2 'a target whose link count cannot be read is refused before any run'
  has "$ERR" "row 'a' targets lib.sh, whose hard-link count cannot be read" 'says why, naming the row'
}

t_link_count_fails_when_any_stage_fails() {
  # #52: the hard-link refusal reads a target's link count (ls -ld, then awk). A stage that fails
  # fails the read, which prints nothing, even after the real tool printed.
  printf 'x\n' > "$T/f"; ln "$T/f" "$T/g"
  local out rc tool
  eq "$(_shmutant_link_count "$T/f")" 2 'a count read whole'
  for tool in ls:after awk:after ls:empty awk:garble; do
    out="$( fault "${tool%%:*}" "${tool#*:}"; _shmutant_link_count "$T/f" )"; rc=$?
    [ "$rc" -ne 0 ] && [ -z "$out" ] || fail_ "a failed read ($tool) still gave a count: rc $rc [$out]"
  done
}

t_pool_refuses_a_workdir_whose_identity_cannot_be_read() {
  # #52: the workdir's identity is recorded before prepare runs, and a read that fails refuses the
  # pool there: an identity recorded empty matches nothing later, and the pool would run prepare in
  # a workdir it could never again prove its own.
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh; shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  eval "$(declare -f _shmutant_dir_id | sed '1s/^_shmutant_dir_id /_shmutant_dir_id_real /')"
  _shmutant_dir_id() { case "$1" in */wd) return 1 ;; esac; _shmutant_dir_id_real "$@"; }
  pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 2 'a workdir whose identity cannot be read is a harness error'
  has "$ERR" 'cannot read the identity of workdir' 'says why'
  [ ! -e "$T/wd/pristine" ] || fail_ 'prepare ran in a workdir whose identity was never recorded'
}

t_suite_count_fails_when_a_stage_fails() {
  # #52: the suite's entry counts fail as a whole. A find, wc or tr that failed reads as
  # `unreadable`, never as no entries: an assertion that nothing was left behind would pass on it.
  mkdir -p "$T/e"
  local out
  eq "$(n_found "$T/e" -mindepth 1)" 0 'an empty directory has no entries'
  out="$(n_found "$T/absent" -mindepth 1 2>/dev/null)" && fail_ 'a failed find was a count'
  eq "$out" unreadable 'a failed find'
  out="$( wc() { builtin command wc "$@"; return 1; }; n_found "$T/e" -mindepth 1 )" && fail_ 'a failed wc was a count'
  eq "$out" unreadable 'a failed wc'
  out="$( tr() { builtin command tr "$@"; return 1; }; n_found "$T/e" -mindepth 1 )" && fail_ 'a failed tr was a count'
  eq "$out" unreadable 'a failed tr'
}

t_suite_sampler_selection_fails_closed() {
  # #52: the fixture that stops a suite's sampler picks it as the suite's child that is not the
  # unit's wrapper. A wrapper pid or table that could not be read, or a selection that failed,
  # picks nothing: the wrapper is never stopped in the sampler's place.
  local table=$'10 1\n20 5\n30 5' out
  eq "$(pick_sampler 5 20 "$table")" 30 'the child that is not the wrapper'
  out="$(pick_sampler 5 '' "$table")" && fail_ "an unread wrapper pid picked [$out]"
  out="$(pick_sampler 5 2x "$table")" && fail_ "a wrapper that is not a pid picked [$out]"
  out="$(pick_sampler 5 20 '')" && fail_ "an unread table picked [$out]"
  out="$( awk() { builtin command awk "$@"; return 1; }; pick_sampler 5 20 "$table" )" && fail_ "a failed selection picked [$out]"
  eq "$out" '' 'and printed nothing'
}

t_checksum_uses_the_digest_file_not_a_function() {
  # a function of a digest tool's name (inherited by the CLI: these are not builtin names, so
  # bash imports them) is not the tool: the executable on the standard path is
  local want got
  want="$(bash "$SHMUTANT" checksum)"
  got="$( sha256sum() { :; }; shasum() { :; }; openssl() { :; }; export -f sha256sum shasum openssl; bash "$SHMUTANT" checksum 2>/dev/null )"
  eq "$got" "$want" 'the checksum is the same with functions named after every digest tool exported'
  [ -n "$want" ] || fail_ 'fixture: no digest at all'
}

t_checksum_takes_the_tool_status_and_one_digest() {
  # the digest tool's status is the result, and only one SHA-256 is a digest. Each tool the
  # platform may have is stubbed in turn (as the only one _shmutant_std_bin finds), printing what
  # the real one prints and then what no digest is; every failure is status 2 with nothing on
  # stdout, so a caller comparing the line against CHECKSUMS never sees a near-digest
  local which line d=5891b5b522d5df086d0ff0b110fbd9d21bb4fc7163af34d08286a2e846f6be03 dd
  printf '#!/bin/sh\ncat "$STUB_FILE"\nexit "$STUB_RC"\n' > "$T/stub"; chmod +x "$T/stub"
  # ckout <status> — the checksum through a stub that prints the bytes of $T/out and exits
  # <status>; sets CK to stdout, CKBYTES to its size (a newline alone is not nothing, and $(…)
  # would take it off) and CKRC to the status. The stubbed tool is named by `which`, never
  # `tool`: that is a local of _shmutant_checksum's, and the stand-in _shmutant_std_bin would read
  # that one through dynamic scope. ckraw <line> <status> does the same with <line> and its
  # newline as the output; lay <digest-field> prints the line the stubbed tool would, and
  # ck <digest-field> <status> runs that line through the stub.
  ckout() {
    ( _shmutant_std_bin() { [ "$1" = "$which" ] || return 1; printf '%s' "$T/stub"; }
      export STUB_FILE="$T/out" STUB_RC="$1"; _shmutant_checksum "$T/stub" > "$T/ckstdout" 2>/dev/null ); CKRC=$?
    CK="$(cat "$T/ckstdout")"; CKBYTES="$(wc -c < "$T/ckstdout" | tr -d ' ')"
  }
  ckraw() { printf '%s\n' "$1" > "$T/out"; ckout "$2"; }
  lay() { case "$which" in openssl) printf 'SHA2-256(stdin)= %s' "$1" ;; *) printf '%s  -' "$1" ;; esac; }
  ck() { ckraw "$(lay "$1")" "$2"; }
  dd="$(printf '%s' "$d" | tr a-f A-F)"
  for which in sha256sum shasum openssl; do
    ck "$d" 0
    rc_is "$CKRC" 0 "$which: a digest and status 0 is the result"
    eq "$CK" "$d" "$which: the digest is its own line"
    ck "$d" 5
    rc_is "$CKRC" 2 "$which: a digest printed by a tool that exited 5 is a failure"
    eq "$CKBYTES" 0 "$which: and prints nothing"
    ck '' 0
    rc_is "$CKRC" 2 "$which: no digest is a failure"
    ck "${d%?}" 0
    rc_is "$CKRC" 2 "$which: sixty-three hex digits are not a digest"
    ck "${d}0" 0
    rc_is "$CKRC" 2 "$which: sixty-five hex digits are not a digest"
    ck "${d}x" 0
    rc_is "$CKRC" 2 "$which: a digest with junk after it is not a digest"
    eq "$CKBYTES" 0 "$which: and prints nothing"
    ck "\\$d" 0
    rc_is "$CKRC" 2 "$which: a digest with a backslash before it (an escaped file name) is not a digest"
    ck "$dd" 0
    rc_is "$CKRC" 2 "$which: an uppercase digest is not the one CHECKSUMS carries"
    ( shopt -s nocasematch; ck "$dd" 0; rc_is "$CKRC" 2 "$which: nor is it under the caller's nocasematch"; exit "$_failed" ) || _failed=1
    # the whole output is checked, not a field cut out of it
    ckraw "$(lay "$d")"$'\n'"$(lay "$d")" 0
    rc_is "$CKRC" 2 "$which: two records are not one digest"
    eq "$CKBYTES" 0 "$which: and print nothing"
    ckraw "junk $(lay "$d")" 0
    rc_is "$CKRC" 2 "$which: a record after other words is not a digest"
    ckraw "$(lay "$d") junk" 0
    rc_is "$CKRC" 2 "$which: a record followed by other words is not a digest"
    # as the tool wrote it: $(…) would strip trailing newlines and drop a NUL byte, turning each
    # of these into the one line the tool prints
    printf '%s\n\n' "$(lay "$d")" > "$T/out"; ckout 0
    rc_is "$CKRC" 2 "$which: a blank line after the record is not one line"
    printf '%s\0\n' "$(lay "$d")" > "$T/out"; ckout 0
    rc_is "$CKRC" 2 "$which: a NUL byte in the record is not one line"
    eq "$CKBYTES" 0 "$which: and prints nothing"
    printf '%s\n\0' "$(lay "$d")" > "$T/out"; ckout 0
    rc_is "$CKRC" 2 "$which: a NUL byte after the record's newline is not one line"
    printf '%s' "$(lay "$d")" > "$T/out"; ckout 0
    rc_is "$CKRC" 2 "$which: a record without its newline is not the line the tool prints"
    # and a rejection is reported under a caller's errexit, not ended by it. A shell of its own:
    # every unit runs on the left of an ||, where errexit is off for all it calls.
    printf '%s\n' "$(lay "${d%?}")" > "$T/out"
    STUB_FILE="$T/out" STUB_RC=0 W="$which" S="$T/stub" bash -c '. "$1" || exit 9; set -e; _shmutant_std_bin() { [ "$1" = "$W" ] || return 1; printf "%s" "$S"; }; _shmutant_checksum "$S"' \
      _ "$SHMUTANT" > /dev/null 2> "$T/ckerr"; rc_is $? 2 "$which: a malformed digest under errexit is status 2"
    has "$(cat "$T/ckerr")" 'printed no SHA-256' "$which: and says why"
    STUB_FILE="$T/out" STUB_RC=5 W="$which" S="$T/stub" bash -c '. "$1" || exit 9; set -e; _shmutant_std_bin() { [ "$1" = "$W" ] || return 1; printf "%s" "$S"; }; _shmutant_checksum "$S"' \
      _ "$SHMUTANT" > /dev/null 2> "$T/ckerr"; rc_is $? 2 "$which: a failed tool under errexit is status 2"
    has "$(cat "$T/ckerr")" '(status 5)' "$which: and names the tool's own status"
  done
  # every layout openssl has printed for stdin: 3.x, 1.1, 1.0, and LibreSSL's digest alone
  which=openssl
  for line in "SHA2-256(stdin)= $d" "SHA256(stdin)= $d" "(stdin)= $d" "$d"; do
    ckraw "$line" 0
    rc_is "$CKRC" 0 "openssl: [$line] is a digest"
    eq "$CK" "$d" "openssl: [$line] gives its digest"
  done
  ckraw "MD5(stdin)= $d" 0
  rc_is "$CKRC" 2 'openssl: another algorithm'"'"'s name is not the SHA-256 layout'
  # with the real tools: a file name holding a backslash and a newline (which sha256sum and shasum
  # escape on their own line) is hashed all the same, and a file that cannot be read is a failure
  local where="$T/a\\b
c"
  mkdir -p "$where"; cp -- "$SHMUTANT" "$where/shmutant.sh"
  eq "$(bash "$where/shmutant.sh" checksum 2>/dev/null)" "$(_shmutant_checksum "$SHMUTANT")" 'a copy under a name holding a backslash and a newline has the same digest'
  _shmutant_checksum "$T/does-not-exist" > "$T/ckstdout" 2>/dev/null; rc_is $? 2 'a file that cannot be read is a failure'
  eq "$(wc -c < "$T/ckstdout" | tr -d ' ')" 0 'and prints nothing'
}

t_script_carries_its_license() {
  # shmutant.sh is copied on its own, so its header (the comment lines it opens with) carries the
  # license: one SPDX tag naming it, and the text of the repository's LICENSE as the lines the
  # header ends with, each behind `# `
  local lic="$here/../LICENSE" header
  [ -s "$lic" ] || { fail_ "fixture: no LICENSE at $lic"; return; }
  header="$(awk '!/^#/ { exit } { print }' "$SHMUTANT")"
  eq "$(printf '%s\n' "$header" | grep 'SPDX-License-Identifier')" '# SPDX-License-Identifier: MIT' 'the header holds one SPDX tag, a line of its own'
  eq "$(grep -c 'SPDX-License-Identifier' "$SHMUTANT")" 1 'and the file holds no other'
  printf '%s\n' "$header" | awk '$0 == "# MIT License" { on = 1 } on { sub(/^# ?/, ""); print }' > "$T/notice"
  diff -- "$lic" "$T/notice" > "$T/notice.diff" 2>&1 \
    || fail_ "the notice the header ends with is not the text of LICENSE: $(head -n 6 "$T/notice.diff" | tr '\n' '|')"
}

t_cli_removes_shadows_planted_before_it_ran() {
  # BASH_ENV runs before the script: functions named wait and trap planted there would stand
  # in for the CLI's own control primitives; the CLI removes every such name first
  mk_toy "$T/toy"; TOY="$T/toy"
  cat > "$T/toy/plan.sh" <<'EOF'
prepare() { shmutant_copy_tree "$SHMUTANT_PLAN_DIR" "$1"; }
run() { bash "$1/test.sh"; }
shmutant_target lib.sh
shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
EOF
  printf 'wait() { :; }\ntrap() { :; }\nkill() { :; }\n' > "$T/env.sh"
  local out; out="$(BASH_ENV="$T/env.sh" bash "$SHMUTANT" run "$T/toy/plan.sh" --no-baseline --workdir "$T/wd" 2>"$T/e"; echo "rc=$?")"
  has "$out" $'\trow\tkilled\ta\t' "the CLI ran its plan with wait, trap and kill planted through BASH_ENV: [$(head -c 200 "$T/e")]"
  has "$out" 'rc=0' 'and exited as the plan did'
}

t_a_clone_swapped_by_its_run_is_not_removed() {
  # a run callback renames its clone away and puts a directory of its own at the path: the
  # clone is removed only while the path still names the clone this run made, so what sits
  # there stays and the pool reports a tree left behind (a harness error, not a removal)
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  swapping_tree_run() { mv "$1" "$1.moved"; mkdir "$1"; printf 'precious\n' > "$1/keep"; bash "$1.moved/test.sh"; }
  SHMUTANT_BASELINE=0 pool lbl "$T/wd" toy_prepare swapping_tree_run
  rc_is "$RC" 2 'a clone swapped by its run is a harness error'
  [ -f "$T/wd/mut-0/tree/keep" ] || fail_ 'the directory the run put at the clone path was removed'
  rm -rf "$T/wd/mut-0/tree.moved"
  # the baseline worker too, which makes no target check of its own
  SHMUTANT_BASELINE=1 pool lbl "$T/wd2" toy_prepare swapping_tree_run
  rc_is "$RC" 2 'a baseline clone swapped by its run is a harness error'
  [ -f "$T/wd2/base-0/tree/keep" ] || fail_ 'the directory the baseline run put at the clone path was removed'
  # kept trees too: the identity is checked before the verdict is published, and only the
  # removal waits on SHMUTANT_KEEP — a baseline that swapped its clone and returned 0 is not green
  ( SHMUTANT_KEEP=1 SHMUTANT_BASELINE=1 shmutant_pool lbl "$T/wd2k" toy_prepare swapping_tree_run > "$T/o2k" 2>"$T/e2k"; echo "rc=$?" > "$T/r2k" )
  eq "$(cat "$T/r2k" 2>/dev/null)" 'rc=2' 'a kept baseline clone swapped by its run is a harness error, not a green baseline'
  has "$(cat "$T/o2k")" 'unprepared' 'the verdict is unprepared'
  has "$(cat "$T/e2k")" 'no longer the clone this run made' 'says why'
  [ -f "$T/wd2k/base-0/tree/keep" ] || fail_ 'the directory the kept baseline run put at the clone path was removed'
  # a worker that dies (ended by the pool on a sibling's startup failure) after its run swapped
  # the clone: the collector removes only the clone the worker published, never the replacement
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  shmutant_mut 'b' '$1 + $2' '$1 * $2' 'add-works'
  swap_then_hang_run() { mv "$1" "$1.moved"; mkdir "$1"; printf 'precious\n' > "$1/keep"; : > "$T/swapped"; sleep 30; }
  make_unremovable "$T/wd3/mut-1/held" || { echo "note: $_unit: no way to make a directory unremovable here; the dying-worker case is skipped"; return; }
  printf 'shmutant workdir\n' > "$T/wd3/.shmutant"
  eval "$(declare -f _shmutant_fresh_dir | sed '1s/_shmutant_fresh_dir/_shmutant_fresh_dir_real/')"
  _shmutant_fresh_dir() { local i=0; case "$1" in */mut-1) until [ -e "$T/swapped" ] || [ "$i" -ge 300 ]; do i=$((i + 1)); sleep 0.1; done ;; esac; _shmutant_fresh_dir_real "$@"; }
  SHMUTANT_JOBS=2 SHMUTANT_BASELINE=0 SHMUTANT_TIMEOUT=0 pool lbl "$T/wd3" toy_prepare swap_then_hang_run
  unmake_unremovable "$T/wd3/mut-1/held"
  eval "$(declare -f _shmutant_fresh_dir_real | sed '1s/_shmutant_fresh_dir_real/_shmutant_fresh_dir/')"; unset -f _shmutant_fresh_dir_real
  [ -e "$T/swapped" ] || fail_ 'fixture: the run never swapped its clone'
  rc_is "$RC" 2 'the startup failure is a harness error'
  [ -f "$T/wd3/mut-0/tree/keep" ] || fail_ 'the directory a dying worker'"'"'s run put at its clone path was removed by the collector'
  # the prepared tree too: a run that renames pristine away and puts a directory of its own at
  # the path does not get that removed at the pool's cleanup
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  pristine_swapping_run() { local w; w="$(cd "$1/../.." && pwd -P)"; mv "$w/pristine" "$w/pristine.moved"; mkdir "$w/pristine"; printf 'precious\n' > "$w/pristine/keep"; bash "$1/test.sh"; }
  SHMUTANT_BASELINE=0 pool lbl "$T/wd4" toy_prepare pristine_swapping_run
  rc_is "$RC" 2 'a pristine tree swapped by a run is a harness error'
  has "$ERR" 'not the tree this pool prepared' 'says why'
  [ -f "$T/wd4/pristine/keep" ] || fail_ 'the directory the run put at the pristine path was removed'
  rm -rf "$T/wd4/pristine.moved"
}

t_public_helpers_refuse_a_shadowed_builtin() {
  # a caller's function named printf reaches a standalone shmutant_mutate or shmutant_copy_tree
  # with no pool around to refuse it: both refuse it themselves, saying so through the builtin
  printf 'x=1\n' > "$T/f"; mkdir -p "$T/src"; printf 'y\n' > "$T/src/g"
  ( printf() { :; }; shmutant_mutate "$T/f" 'x=1' 'x=2' 2>"$T/e1"; echo "rc=$?" > "$T/rc1" )
  has "$(cat "$T/rc1")" 'rc=1' 'mutate under a printf function is refused'
  has "$(cat "$T/e1")" 'printf is not the builtin' 'and says why, through the builtin'
  eq "$(cat "$T/f")" x=1 'the file is untouched'
  ( printf() { :; }; shmutant_copy_tree "$T/src" "$T/dst" 2>"$T/e2"; echo "rc=$?" > "$T/rc2" )
  has "$(cat "$T/rc2")" 'rc=1' 'copy_tree under a printf function is refused'
  has "$(cat "$T/e2")" 'printf is not the builtin' 'and says why'
}

t_proc_scan_ignores_globignore() {
  # on Linux the process table is read through a glob over /proc: a caller GLOBIGNORE that
  # swallows it would leave every descendant unseen
  if [ "${SHMUTANT_PROC:-0}" != 1 ]; then echo "note: $_unit: no /proc here; the glob is not exercised on this platform"; return; fi
  ( sleep 30; : ) & local root=$!
  wait_descendants "$root" 1 || { fail_ 'fixture: the root never started its child'; _shmutant_kill_tree KILL "$root" "$root:"; wait "$root" 2>/dev/null; return; }
  local n; n="$( GLOBIGNORE='*'; _shmutant_descendants "$root" | wc -l | tr -d ' ' )"
  [ "$n" -ge 1 ] || fail_ "with GLOBIGNORE='*' the /proc scan found $n descendants of a process that has one"
  local id; id="$( GLOBIGNORE='*'; _shmutant_identity "$root" )"
  [ -n "$id" ] || fail_ "with GLOBIGNORE='*' the /proc identity table gave no identity for a live process"
  # The whole tree: a signal to the subshell alone leaves its sleep running.
  _shmutant_kill_tree KILL "$root" "$root:"; wait "$root" 2>/dev/null
}

t_unbounded_run_still_tracks_descendants() {
  # SHMUTANT_TIMEOUT=0 disables the deadline, not the watchdog: a helper that lives past a
  # poll, then puts a grandchild in its own group and exits before the callback returns, is
  # still named at the post-run kill; seen only at the return, it would already be gone
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  # The helper forks the escapee into its own group, then lives on until the watchdog has recorded
  # it: the escapee is a descendant of the run only while the helper lives. The watchdog's snapshots
  # run one after another, each read whole before the next starts, so the one after a snapshot that
  # named the escapee is what says it was recorded. The helper ends before the callback returns, so
  # the run's last snapshot, at its return, cannot be what named it; and it ends without `exit`,
  # which the run defines to snapshot the shell that calls it. Without a watchdog no snapshot ever
  # names it, and the helper gives up.
  eval "_real_snapshot() $(declare -f _shmutant_snapshot | sed 1d)"
  _shmutant_snapshot() {
    local out e
    out="$(_real_snapshot "$@")"
    [ -z "$out" ] || printf '%s\n' "$out"
    [ "${FUNCNAME[1]}" = _shmutant_run_bounded ] || return 0
    [ ! -e "$T/escapee.sighted" ] || : > "$T/escapee.seen"
    e="$(cat "$T/escaped.id" 2>/dev/null)"; e="${e%%:*}"
    case "$e" in ''|*[!0-9]*) return 0 ;; esac
    case $'\n'"$out" in *$'\n'"$e:"*) : > "$T/escapee.sighted" ;; esac
    return 0
  }
  escaping_run() {
    ( set -m; bash -c 'sleep 30; touch "$1/escaped"' _ "$T" & note_started "$T/escaped.id"
      local i; for (( i = 0; i < 100; i++ )); do [ -e "$T/escapee.seen" ] && break; sleep 0.1; done
      [ -e "$T/escapee.seen" ] || : > "$T/escapee.unseen" )
    bash "$1/test.sh"
  }
  SHMUTANT_BASELINE=0 SHMUTANT_TIMEOUT=0 pool lbl "$T/wd" toy_prepare escaping_run
  eval "_shmutant_snapshot() $(declare -f _real_snapshot | sed 1d)"
  rc_is "$RC" 0 'the row is killed'
  [ -e "$T/escapee.unseen" ] && fail_ 'with the timeout disabled, the watchdog never recorded a grandchild while it was still a descendant'
  # what the pool missed is ended by the identity it was started with, never by its number alone
  run_gone "$T/escaped.id" 'with the timeout disabled, a grandchild that left the group before the return' 100
  [ -e "$T/escaped" ] && fail_ 'with the timeout disabled, a grandchild that left the group before the return ran to its end'
  true
}

t_watchdog_deadline_survives_clock_steps() {
  # the deadline is elapsed time as the watchdog sees it, each poll clamped: with the clock
  # frozen (a stubbed _shmutant_now, so every poll reads as zero and counts as its sleep), a
  # one-second timeout still fires. Only the watchdog's own readings are stubbed: an identity is
  # the clock less ps's etime where there is no other form, and must keep the real clock.
  eval "_real_now() $(declare -f _shmutant_now | sed 1d)"
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  hanging_run() { local s; : > "$T/started"; sleep 30 & s=$!; printf '%s:%s\n' "$s" "$(_shmutant_identity "$s")" > "$T/hang"; wait "$s"; bash "$1/test.sh"; }
  # The run's own sleep, by pid and identity: the deadline must have ended it, and nothing else is touched.
  hang_gone() {
    local h; h="$(cat "$T/hang" 2>/dev/null)"; rm -f "$T/hang"
    [ -n "$h" ] || { fail_ 'fixture: the hanging run never recorded its sleep'; return; }
    wait_gone "${h%%:*}" "${h#*:}" || { fail_ "$1"; _shmutant_kill_tree KILL "" "$h"; }
  }
  set -m
  ( _shmutant_now() { [ "${FUNCNAME[1]}" = _shmutant_run_bounded ] || { _real_now; return; }; printf '%s' 1000000000000000; }
    SHMUTANT_BASELINE=0 SHMUTANT_TIMEOUT=1 shmutant_pool lbl "$T/wd" toy_prepare hanging_run > "$T/out" 2>"$T/err"; echo "rc=$?" > "$T/rc" ) > /dev/null 2>&1 & local bg=$! i=0
  set +m
  until [ -e "$T/rc" ] || [ "$i" -ge 300 ]; do i=$((i + 1)); sleep 0.1; done
  [ -e "$T/rc" ] || { kill -KILL -- -"$bg" 2>/dev/null; wait "$bg" 2>/dev/null; fail_ 'with the clock frozen the watchdog never fired: a clock set back extends the run'; return; }
  wait "$bg" 2>/dev/null
  has "$(cat "$T/out")" $'\trow\ttimeout\ta\t' 'the run timed out with the clock frozen'
  hang_gone 'the hanging run'"'"'s sleep outlived the timeout with the clock frozen'
  # a clock that jumps an hour forward at every read: each poll counts at most its cap, so a
  # thirty-second timeout is not reached before a one-second run returns
  rm -f "$T/out" "$T/err" "$T/rc"; : > "$T/calls"
  short_run() { sleep 1; : > "$T/short-done"; bash "$1/test.sh"; }
  set -m
  ( _shmutant_now() { local c; [ "${FUNCNAME[1]}" = _shmutant_run_bounded ] || { _real_now; return; }; c="$(cat "$T/calls")"; c="${c:-0}"; echo "$((c + 1))" > "$T/calls"; printf '%s' "$(( 1000000000000000 + c * 3600000000 ))"; }
    SHMUTANT_BASELINE=0 SHMUTANT_TIMEOUT=30 shmutant_pool lbl "$T/wd2" toy_prepare short_run > "$T/out" 2>"$T/err"; echo "rc=$?" > "$T/rc" ) > /dev/null 2>&1 & bg=$!; i=0
  set +m
  until [ -e "$T/rc" ] || [ "$i" -ge 600 ]; do i=$((i + 1)); sleep 0.1; done
  [ -e "$T/rc" ] || { kill -KILL -- -"$bg" 2>/dev/null; wait "$bg" 2>/dev/null; fail_ 'with the clock jumping forward the pool never returned'; return; }
  wait "$bg" 2>/dev/null
  [ -e "$T/short-done" ] || fail_ 'a clock jumping forward cut a one-second run short of a thirty-second timeout'
  has "$(cat "$T/out")" $'\trow\tkilled\ta\t' 'the run completed and its verdict stands, with the clock jumping forward'
  # and one stepped an hour back at every read: each poll still counts at least its sleep, so a
  # one-second timeout fires as it does with the clock frozen
  rm -f "$T/out" "$T/err" "$T/rc"; : > "$T/calls"
  set -m
  ( _shmutant_now() { local c; [ "${FUNCNAME[1]}" = _shmutant_run_bounded ] || { _real_now; return; }; c="$(cat "$T/calls")"; c="${c:-0}"; echo "$((c + 1))" > "$T/calls"; printf '%s' "$(( 1000000000000000 - c * 3600000000 ))"; }
    SHMUTANT_BASELINE=0 SHMUTANT_TIMEOUT=1 shmutant_pool lbl "$T/wd3" toy_prepare hanging_run > "$T/out" 2>"$T/err"; echo "rc=$?" > "$T/rc" ) > /dev/null 2>&1 & bg=$!; i=0
  set +m
  until [ -e "$T/rc" ] || [ "$i" -ge 300 ]; do i=$((i + 1)); sleep 0.1; done
  [ -e "$T/rc" ] || { kill -KILL -- -"$bg" 2>/dev/null; wait "$bg" 2>/dev/null; fail_ 'with the clock stepping back the watchdog never fired: a clock set back extends the run'; return; }
  wait "$bg" 2>/dev/null
  has "$(cat "$T/out")" $'\trow\ttimeout\ta\t' 'the run timed out with the clock stepping back'
  hang_gone 'the hanging run'"'"'s sleep outlived the timeout with the clock stepping back'
  true
}

t_readonly_preflight_names_every_local() {
  # every name the harness declares local outside the CLI is in an entry point's preflight
  # list: the lists are literal, and a local added without its name would end a caller's shell
  # that made that name readonly. The extraction strips comments and quoted or parenthesised
  # values, then takes the words after `local` and its flags.
  local names listed n missing="" count
  names="$(awk '
    /^[A-Za-z_][A-Za-z0-9_]*\(\) \{.*\}$/ { next }
    /^[A-Za-z_][A-Za-z0-9_]*\(\) \{/ { f = $1; sub(/\(\).*/, "", f) }
    /^\}/ { f = "" }
    f != "" && f !~ /^_shmutant_cli_/ && f != "shmutant_main" && f != "_shmutant_checksum" { if ($0 ~ /^[ \t]*#/) next; sub(/[ \t]#[^"'"'"']*$/, ""); print }
  ' "$SHMUTANT" | sed -E 's/"([^"\\]|\\.)*"//g; s/'"'"'[^'"'"']*'"'"'//g; s/\([^)]*\)//g' \
    | grep -oE '(^|[;{&|]|then|do|else)[[:space:]]*local([[:space:]]+-[a-zA-Z]+)*([[:space:]]+[A-Za-z_][A-Za-z0-9_]*(=[^[:space:];|&]*)?)+' \
    | sed -E 's/^.*local//; s/[[:space:]]-[a-zA-Z]+//g; s/=[^[:space:]]*//g' | tr -s ' \t' '\n' | grep -v '^$' | sort -u)"
  count="$(printf '%s\n' "$names" | grep -c .)"
  [ "$count" -ge 120 ] || fail_ "fixture: the extraction found only $count local names"
  listed="$(declare -f _shmutant_pool_locals_writable shmutant_copy_tree shmutant_mutate | tr -s ' \t\\' '\n\n\n')"
  for n in $names; do printf '%s\n' "$listed" | grep -qx -- "$n" || missing="$missing $n"; done
  [ -z "$missing" ] || fail_ "local names in no preflight list:$missing"
  # and every SHMUTANT_* global the same functions assign (the settings the caller owns are
  # canonicalised instead, and SHMUTANT_SELECT has its own check)
  local globals gcount
  globals="$(awk '
    /^[A-Za-z_][A-Za-z0-9_]*\(\) \{.*\}$/ { next }
    /^[A-Za-z_][A-Za-z0-9_]*\(\) \{/ { f = $1; sub(/\(\).*/, "", f) }
    /^\}/ { f = "" }
    f != "" && f !~ /^_shmutant_cli_/ && f != "shmutant_main" && f != "_shmutant_checksum" { if ($0 ~ /^[ \t]*#/) next; print }
  ' "$SHMUTANT" | grep -oE 'SHMUTANT_[A-Z_]+(\[[^]]*\])?\+?=' | grep -oE 'SHMUTANT_[A-Z_]+' | sort -u \
    | grep -vxE 'SHMUTANT_(KEEP|TIMEOUT|JOBS|RED_STATUS|RED_PREFIX|STREAM|BASELINE|COUNTS|SELECT)')"
  gcount="$(printf '%s\n' "$globals" | grep -c .)"
  [ "$gcount" -ge 50 ] || fail_ "fixture: the extraction found only $gcount assigned globals"
  missing=""
  for n in $globals; do printf '%s\n' "$listed" | grep -qx -- "$n" || missing="$missing $n"; done
  [ -z "$missing" ] || fail_ "globals in no preflight list:$missing"
  echo "note: $_unit: $count local names and $gcount globals checked against the preflight lists"
}

t_bootstrap_is_immune_to_a_builtin_alias() {
  # the bootstrap runs while the caller'"'"'s aliases are still on: an alias named builtin must
  # not stand in for the dispatcher that turns them off
  mkdir -p "$T/a-src"; printf 'x\n' > "$T/a-src/f"
  bash -c $'shopt -s expand_aliases; alias builtin=false\nsource "$1" || exit 9\nshmutant_copy_tree "$2" "$3"; echo "rc=$?"' _ "$SHMUTANT" "$T/a-src" "$T/a-dst" > "$T/a-out" 2>"$T/a-err"
  eq "$(cat "$T/a-out")" 'rc=0' 'sourced under an alias named builtin, copy_tree still works'
  [ -f "$T/a-dst/f" ] || fail_ 'and copied the tree'
  # a function named builtin already planted, with unset aliased: the bootstrap drops the
  # function through a word the alias cannot reach, and the dispatcher is real again
  bash -c $'builtin() { false; }; shopt -s expand_aliases; alias unset=false\nsource "$1" || exit 9\nshmutant_copy_tree "$2" "$3"; echo "rc=$?"' _ "$SHMUTANT" "$T/a-src" "$T/a-dst2" > "$T/a-out2" 2>"$T/a-err2"
  eq "$(cat "$T/a-out2")" 'rc=0' 'sourced with a builtin function planted and unset aliased, copy_tree still works'
  printf 'shopt -s expand_aliases\nalias builtin=false\n' > "$T/bash_env"
  BASH_ENV="$T/bash_env" bash "$SHMUTANT" version > "$T/v-out" 2>"$T/v-err"; rc_is $? 0 'the CLI under a BASH_ENV alias named builtin still runs version'
  [ -s "$T/v-out" ] || fail_ 'and prints it'
}

t_library_refuses_a_readonly_name_it_assigns_when_sourced() {
  # a caller that made one of the names this file assigns at source time readonly (the table
  # arrays, the counters, the version): sourcing refuses with status 2 instead of ending the
  # shell at that assignment
  local out
  out="$(bash -c 'readonly SHMUTANT_ROWS_NAME=x; . "$1" 2>"$2"; echo "rc=$?"' _ "$SHMUTANT" "$T/e1")"
  eq "$out" 'rc=2' 'sourcing under a readonly table array is refused and the shell survives'
  has "$(cat "$T/e1")" 'SHMUTANT_ROWS_NAME is readonly in this shell' 'says why, naming it'
  # sourced a second time into a shell where the names exist and are writable (a suite that
  # sources the library once and again per unit): accepted
  out="$(bash -c '. "$1" && . "$1"; echo "rc=$?"' _ "$SHMUTANT" 2>&1)"
  eq "$out" 'rc=0' 'sourcing twice is accepted'
  out="$(bash -c 'readonly SHMUTANT_VERSION=9; . "$1" 2>"$2"; echo "rc=$?"' _ "$SHMUTANT" "$T/e2")"
  eq "$out" 'rc=2' 'sourcing under a readonly version is refused and the shell survives'
  out="$(bash -c 'SHMUTANT_ROWS_NAME=(x); . "$1" 2>"$2"; echo "rc=$? n=${#SHMUTANT_ROWS_NAME[@]}"' _ "$SHMUTANT" "$T/e3")"
  eq "$out" 'rc=0 n=0' 'a writable table array of the caller is simply reset, as before'
}

# shellcheck disable=SC2034  # the sampler and its descriptors are read by _shmutant_cli_end_sampled
t_cli_end_sampled_reports_a_freeze_with_no_guard() {
  # #53: the end of a CLI run freezes and KILLs every descendant its sampler saw that is still the
  # process seen. With no guard to be had, that freeze kills what it reaches as it stands, and the CLI
  # says so on its stderr rather than ending as though it had frozen the tree first. A stand-in sampler
  # and a sample written ahead stand for the run's.
  local v vid
  sleep 60 > /dev/null 2>&1 & v=$!
  vid="$(_shmutant_identity "$v")" || { kill -KILL "$v" 2>/dev/null; wait "$v" 2>/dev/null; fail_ 'fixture: no identity readable for the sampled process'; return; }
  printf '%s:%s\n' "$v" "$vid" > "$T/seen"
  ( sleep 30 & SHMUTANT_CLI_SAMPLER=$!
    exec {SHMUTANT_CLI_SEEN_W}>>"$T/seen" {SHMUTANT_CLI_SEEN_R}<"$T/seen"
    _shmutant_guard_open() { return 1; }
    _shmutant_cli_end_sampled "0:" ) 2> "$T/sampled-err"
  has "$(cat "$T/sampled-err" 2>/dev/null)" 'the guard of a freeze could not be started' 'a sampled freeze with no guard is not reported'
  # Ended by the identity recorded at its start, and only if it outlived the cleanup: once gone, its
  # number may be another's.
  if ! wait_gone "$v" "$vid" 30; then fail_ 'with no guard, the sampled process was not killed'; _shmutant_kill_tree_twice 0: "$v:$vid" 2>/dev/null; fi
  wait "$v" 2>/dev/null; true
}

t_cli_end_group_checks_the_holder_identity() {
  # the holder published by the plan subshell carries its identity: a stranger at a reused
  # number is not killed on the holder's behalf, and the group is not signalled for it
  set -m
  sleep 30 & local hp=$!
  set +m
  local hid; hid="$(_shmutant_identity "$hp")" || { kill -KILL "$hp" 2>/dev/null; wait "$hp" 2>/dev/null; echo "note: $_unit: no identity readable here; skipped"; return; }
  _shmutant_cli_end_group "$hp" "$hp not-${hid}-really"
  sleep 0.2; kill -0 "$hp" 2>/dev/null || fail_ 'a holder whose identity does not match was killed anyway'
  # Nor does it start a freeze, with its guard, for a group it will not signal.
  rm -f "$T/froze"
  ( _shmutant_kill_tree_twice() { printf 'froze\n' >> "$T/froze"; }; _shmutant_cli_end_group "$hp" "$hp not-${hid}-really" )
  [ ! -e "$T/froze" ] || fail_ 'a holder whose identity does not match started a freeze of its group'
  # #53: the holder is a member of the group, and ends with it, by a freeze of the group: stopped before
  # the identity read that licenses the group's KILL, so it cannot end and free the number in between,
  # and never killed by number. Witnessed by a log of every signal but the liveness probe, and of every
  # ps, in the elapsed-time form, which reads its starts through ps.
  rm -f "$T/end-kills"
  ( SHMUTANT_PROC=0 SHMUTANT_PS_LSTART=0
    kill() { if [ "${1:-}" = -0 ]; then builtin kill "$@"; else printf '%s\n' "$*" >> "$T/end-kills"; fi; }
    eid="$(_shmutant_identity "$hp")"
    command() { if [ "${1:-}" = -p ] && [ "${2:-}" = ps ]; then printf 'ps %s\n' "${*:3}" >> "$T/end-kills"; fi; builtin command "$@"; }
    _shmutant_cli_end_group "$hp" "$hp $eid" ) > /dev/null 2>&1
  grep -e '-KILL' "$T/end-kills" 2>/dev/null | grep -qvx -- "-KILL -- -$hp" && fail_ "the holder was killed other than by its group KILL: [$(tr '\n' ';' < "$T/end-kills")]"
  awk -v k="-KILL -- -$hp" -v s1="-STOP $hp" -v s2="-STOP -- -$hp" '
      $0 == s1 || $0 == s2 { st = NR; rd = 0 }
      st && /^ps -A -o pid= -o etime=$/ { rd = 1 }
      $0 == k { ok = (st && rd); exit }
      END { exit !ok }' "$T/end-kills" 2>/dev/null \
    || fail_ "the group was not killed after a stop of its holder and the identity read that followed it: [$(tr '\n' ';' < "$T/end-kills" 2>/dev/null)]"
  # A holder that has gone (here: reaped) leaves its group unsignalled, whatever its identity.
  sleep 0 & local gone=$!; wait "$gone"
  rm -f "$T/end-kills"
  ( kill() { if [ "${1:-}" = -0 ]; then builtin kill "$@"; else printf '%s\n' "$*" >> "$T/end-kills"; fi; }
    _shmutant_cli_end_group "$hp" "$gone $hid" )
  [ ! -s "$T/end-kills" ] || fail_ "the group of a holder that has gone was signalled: [$(cat "$T/end-kills")]"
  _shmutant_cli_end_group "$hp" "$hp $hid"
  local i=0; while kill -0 "$hp" 2>/dev/null && [ "$i" -lt 30 ]; do i=$((i + 1)); sleep 0.1; done
  kill -0 "$hp" 2>/dev/null && { kill -KILL "$hp" 2>/dev/null; fail_ 'the holder with its own identity was not ended'; }
  wait "$hp" 2>/dev/null
  # #86: its look at the holder, which licenses that freeze, is given up on when the process table
  # does not answer it, and the holder is then one that cannot be checked: the group is still ended,
  # through the freeze's own check of the holder it has stopped.
  set -m; sleep 30 & local tp=$!; set +m
  local ce
  rm -f "$T/stalled" "$T/cli-returned"
  ( SHMUTANT_PROC=0 SHMUTANT_PS_LSTART=0
    stalls() { case " ${FUNCNAME[*]} " in *" _shmutant_holder_state _shmutant_cli_end_group "*) return 0 ;; esac; return 1; }
    stall_ps_reads
    _shmutant_cli_end_group "$tp" "$tp $(_shmutant_identity "$tp")"; : > "$T/cli-returned" ) > /dev/null 2>&1 & ce=$!
  if ! wait_gone "$ce" "" 150 || [ ! -e "$T/cli-returned" ]; then
    fail_ 'the CLI waited on a look at its holder that the process table did not answer'
    _shmutant_kill_tree KILL "$ce" "$ce:"
  fi
  wait "$ce" 2>/dev/null
  stalled_ps_ended 'the look at the holder'
  wait_gone "$tp" "" 30 || { fail_ 'a holder the CLI could not check was not ended with its group'; kill -KILL "$tp" 2>/dev/null; }
  wait "$tp" 2>/dev/null
  # With no guard to be had, the group is still killed, as it stands, and the CLI says so on its stderr
  # rather than ending its run as though the group had been frozen first.
  set -m; sleep 30 & local np=$!; set +m
  local nid; nid="$(_shmutant_identity "$np")"
  ( _shmutant_guard_open() { return 1; }; _shmutant_cli_end_group "$np" "$np $nid" ) 2> "$T/noguard-err"
  has "$(cat "$T/noguard-err" 2>/dev/null)" 'the guard of a freeze could not be started' 'a CLI freeze with no guard is not reported'
  wait_gone "$np" "$nid" 30 || { fail_ 'with no guard, the group was not killed'; end_group "$np" "$np:$nid"; }
  wait "$np" 2>/dev/null; true
}

t_stream_prefix_overwritten_in_place_is_noticed() {
  # a stream that already held records: a run that overwrites a byte within them in place
  # (same length) is noticed at the end, like a truncation or an appended record
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  printf 'shmutant\t1\trow\tkilled\told\tlib.sh\tsel\t0.1\tearlier\n' > "$T/stream"
  overwriting_run() { printf 'X' | dd of="$T/stream" bs=1 seek=0 conv=notrunc 2>/dev/null; bash "$1/test.sh"; }
  ( SHMUTANT_STREAM="$T/stream" SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd" toy_prepare overwriting_run > /dev/null 2>"$T/err"; echo "rc=$?" > "$T/rc" )
  eq "$(cat "$T/rc")" 'rc=2' 'an in-place overwrite within the records that were already there is a harness error'
  has "$(cat "$T/err")" 'no longer names the file the records were written to, as they were written' 'says why'
  ( SHMUTANT_STREAM="$T/stream" SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd2" toy_prepare toy_run > /dev/null 2>"$T/err2"; echo "rc=$?" > "$T/rc2" )
  eq "$(cat "$T/rc2")" 'rc=0' 'and an untouched prefix passes'
}

t_cli_resolves_a_relative_tmpdir_before_the_plan_runs() {
  # a relative TMPDIR is made absolute where the CLI was invoked: a plan that changes directory
  # must not move where the stream's private copy (made after the plan loaded) is created
  mk_toy "$T/toy"; TOY="$T/toy"; mkdir -p "$T/tmpd"
  cat > "$T/toy/plan-cd.sh" <<'EOF'
cd "$SHMUTANT_PLAN_DIR" || exit 9
prepare() { shmutant_copy_tree "$SHMUTANT_PLAN_DIR" "$1"; }
run() { bash "$1/test.sh"; }
shmutant_target lib.sh
shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
EOF
  ( cd "$T" && TMPDIR=tmpd SHMUTANT_STREAM="$T/out.tsv" bash "$SHMUTANT" run "$T/toy/plan-cd.sh" --no-baseline > /dev/null 2>"$T/e"; echo "rc=$?" > "$T/rc" )
  eq "$(cat "$T/rc")" 'rc=0' "with a relative TMPDIR and a plan that changes directory, the run completes: [$(head -c 200 "$T/e")]"
  has "$(cat "$T/out.tsv" 2>/dev/null)" $'\trow\tkilled\ta\t' 'and the stream carries the row'
}

t_identity_survives_a_clock_step_without_proc() {
  # where /proc is absent the identity is the start time ps recorded (lstart), which a clock
  # step does not move: the same live process keeps its identity under a stepped clock
  if [ "${SHMUTANT_PROC:-0}" = 1 ]; then echo "note: $_unit: /proc here; the ps identity is not exercised on this platform"; return; fi
  sleep 30 & local p=$!
  local id1 id2 rc
  id1="$(_shmutant_identity "$p")" || { kill -KILL "$p" 2>/dev/null; wait "$p" 2>/dev/null; fail_ 'fixture: no identity for a live process'; return; }
  # an elapsed-time identity (e<seconds>) is the clock less ps's etime, so it moves with the clock
  # by design; only the lstart form is held to not moving
  case "$id1" in
    e[0-9]*) echo "note: $_unit: ps has no lstart here; the elapsed-time identity is in use and this case is not exercised"; kill -KILL "$p" 2>/dev/null; wait "$p" 2>/dev/null; return ;;
    *[!0-9]*) ;;
    *) echo "note: $_unit: a numeric identity without /proc; this case is not exercised"; kill -KILL "$p" 2>/dev/null; wait "$p" 2>/dev/null; return ;;
  esac
  id2="$( _shmutant_now() { printf '%s' 9999999999000000; }; _shmutant_identity "$p" )"
  eq "$id2" "$id1" 'the identity does not move with a clock step of the harness clock'
  ( _shmutant_now() { printf '%s' 9999999999000000; }; _shmutant_alive_since "$p" "$id1" ); rc=$?
  rc_is "$rc" 0 'the process is still recognised as itself under the stepped clock'
  ( _shmutant_alive_since "$p" "Mon Jan  1 00:00:00 1990" ); rc=$?
  rc_is "$rc" 1 'and a different recorded start is not it'
  local -A SHMUTANT_START=(); _shmutant_identity_table
  eq "${SHMUTANT_START[$p]:-}" "$id1" 'the identity table agrees with the single-process identity'
  kill -KILL "$p" 2>/dev/null; wait "$p" 2>/dev/null; true
}

t_library_refuses_a_readonly_bootstrap_name() {
  # a caller that made one of the file'"'"'s bootstrap temporaries readonly: refused before the
  # assignment, so the caller'"'"'s stale value is never evaluated at the end
  local out
  out="$(bash -c 'readonly _shmutant_alias_state="printf injected"; . "$1" 2>"$2"; echo "rc=$?"' _ "$SHMUTANT" "$T/e1")"
  eq "$out" 'rc=2' 'sourcing under a readonly alias-state name is refused and the shell survives'
  hasnt "$out" injected 'and the caller'"'"'s value was not evaluated'
  has "$(cat "$T/e1")" 'bootstrap state' 'says why'
  out="$(bash -c 'readonly _shmutant_candidate=x; . "$1" 2>"$2"; echo "rc=$?"' _ "$SHMUTANT" "$T/e2")"
  eq "$out" 'rc=2' 'the floor loop'"'"'s own name is checked too'
}

t_library_restores_alias_state_through_the_builtins() {
  # a caller with functions named eval or unset: the alias setting still comes back through the
  # builtins at the end of the file, and the saved state is still removed
  local out
  out="$(bash -c 'shopt -s expand_aliases; eval() { :; }; unset() { :; }; . "$1" || exit 9; shopt -q expand_aliases && echo on; declare -p _shmutant_alias_state > /dev/null 2>&1 || echo gone' _ "$SHMUTANT" 2>&1)"
  eq "$out" $'on\ngone' 'the alias setting is put back and the saved state removed, past eval and unset functions'
}

t_same_start_compares_recorded_starts_exactly() {
  # a recorded start (a /proc tick, an lstart) matches only itself: a pid reused in the next
  # tick is another process; the elapsed-time form (marked e) matches within a second, and
  # only its own form
  _shmutant_same_start 100 100; rc_is $? 0 'a tick matches itself'
  _shmutant_same_start 100 101; rc_is $? 1 'the next tick is another process'
  _shmutant_same_start e100 e101; rc_is $? 0 'the elapsed-time form matches within a second'
  _shmutant_same_start e100 e102; rc_is $? 1 'and not beyond'
  _shmutant_same_start e100 100; rc_is $? 1 'the two forms never match each other'
  _shmutant_same_start 'Sun Sep 13 07:36:34 2026' 'Sun Sep 13 07:36:34 2026'; rc_is $? 0 'a recorded start time matches itself'
  _shmutant_same_start 'Sun Sep 13 07:36:34 2026' 'Sun Sep 13 07:36:35 2026'; rc_is $? 1 'and not the next second'
  _shmutant_same_start '' 100; rc_is $? 1 'an empty identity matches nothing'
  # #78: an elapsed-time start read across <g> seconds of the clock (`e<s>+<g>`) is one of the seconds
  # from <s>-<g> to <s>, and matches what comes within a second of that range, whichever is named first.
  _shmutant_same_start e102+2 e100; rc_is $? 0 'a start read across two seconds reaches two seconds back'
  _shmutant_same_start e100 e102+2; rc_is $? 0 'and so named second'
  _shmutant_same_start e100+2 e97; rc_is $? 0 'and a second past the far end of its range'
  _shmutant_same_start e100+2 e96; rc_is $? 1 'and no further'
  _shmutant_same_start e100+2 e103; rc_is $? 1 'the seconds a start was read across reach back only, never past its own second'
  _shmutant_same_start e103 e100+2; rc_is $? 1 'nor named second'
  _shmutant_same_start e104+3 e100+1; rc_is $? 0 'two ranges a second apart match'
  _shmutant_same_start e105+3 e100+1; rc_is $? 1 'and two seconds apart do not'
  # What is no number matches nothing. A shell of its own: bash abandons the whole command a malformed
  # number is computed in, and with it the caller.
  eq "$( _shmutant_same_start e100+x e100 2>/dev/null; printf 'rc=%s' "$?" )" 'rc=1' 'seconds read across that are no number match nothing'
  eq "$( _shmutant_same_start e100+ e100 2>/dev/null; printf 'rc=%s' "$?" )" 'rc=1' 'nor ones left out after their mark'
  eq "$( _shmutant_same_start e e100 2>/dev/null; printf 'rc=%s' "$?" )" 'rc=1' 'nor a start with no seconds'
}

t_elapsed_start_is_read_between_two_clock_readings() {
  # #78: in the elapsed-time form a start is the clock less the elapsed time a ps printed, which held at
  # some instant of that ps and at no other. The walk, the identity and the table each read the clock on
  # both sides of their ps: the start is the later reading less the elapsed time, and carries the whole
  # seconds between the two readings (`+<g>`), so that the three name one start however long a ps took.
  # A read the clock stepped back across, or moved more than ten seconds across, gives no start. The
  # clock and the ps are both stubbed: nothing here waits on a real one.
  local how refused
  # clocked <before> <after> <walk|identity|table> — that read of pid 7, a child of pid 1 with 00:10
  # elapsed, its clock reading <before> first and <after> from then on (microseconds); prints
  # `<start> rc=<status>`. The first reading leaves a file: each is taken in a substitution, whose own
  # count of them would be lost.
  clocked() {
    ( SHMUTANT_PROC=0 SHMUTANT_PS_LSTART=0
      local out rc
      local -A SHMUTANT_START=([7]=stale)
      rm -f "$T/clock-read"
      # Names no function under test has a local of: the stubs run inside them.
      local clock_first="$1" clock_then="$2"
      _shmutant_now() { if [ -e "$T/clock-read" ]; then printf '%s' "$clock_then"; else : > "$T/clock-read"; printf '%s' "$clock_first"; fi; }
      command() {
        case "$*" in
          '-p ps -A -o pid= -o ppid= -o etime=') printf '    1     0 01:00:00\n    7     1    00:10\n'; return 0 ;;
          '-p ps -o etime= -p 7')                printf '   00:10\n'; return 0 ;;
          '-p ps -A -o pid= -o etime=')          printf '    1 01:00:00\n    7    00:10\n'; return 0 ;;
        esac
        builtin command "$@"; }
      case "$3" in
        walk)     out="$(_shmutant_descendants_started 1)"; rc=$?; out="${out#7 }" ;;
        identity) out="$(_shmutant_identity 7)"; rc=$? ;;
        table)    _shmutant_identity_table; rc=$?; out="${SHMUTANT_START[7]:-}" ;;
      esac
      printf '%s rc=%s' "$out" "$rc" )
  }
  for how in walk identity table; do
    eq "$(clocked 1000500000 1000900000 "$how")" 'e990 rc=0' "$how: both readings in one second"
    eq "$(clocked 1000500000 1000500000 "$how")" 'e990 rc=0' "$how: a clock that stood still across the read"
    eq "$(clocked 1000900000 1003100000 "$how")" 'e993+3 rc=0' "$how: the later reading less the elapsed time, with the seconds between the two"
    eq "$(clocked 1000000000 1010000000 "$how")" 'e1000+10 rc=0' "$how: ten seconds across is still a read"
    # No start: the walk and the identity fail, as for a ps that failed; the table is left empty, with
    # nothing of an earlier one in it. Both limits are kept to the microsecond: one more than ten
    # seconds, and a step back that stays inside one second.
    refused=' rc=1'; [ "$how" != table ] || refused=' rc=0'
    eq "$(clocked 1000000000 1010000001 "$how")" "$refused" "$how: a read the clock moved a microsecond more than ten seconds across"
    eq "$(clocked 1000000000 1011000000 "$how")" "$refused" "$how: a read the clock moved eleven seconds across"
    eq "$(clocked 1003100000 1000900000 "$how")" "$refused" "$how: a read the clock stepped back across"
    eq "$(clocked 1000900000 1000100000 "$how")" "$refused" "$how: a read the clock stepped back across within one second"
  done
  # A reading that is no number bounds nothing, and ends no caller (a shell of its own: see
  # t_same_start_compares_recorded_starts_exactly).
  eq "$( _shmutant_etime_gap 1000500000 '' 2>/dev/null; printf 'rc=%s' "$?" )" 'rc=1' 'a missing later reading'
  eq "$( _shmutant_etime_gap x 1000500000 2>/dev/null; printf 'rc=%s' "$?" )" 'rc=1' 'an earlier reading that is no number'
  # Nor does an elapsed time the table's ps printed with a fraction: it counts for its whole seconds.
  eq "$( SHMUTANT_PROC=0 SHMUTANT_PS_LSTART=0; declare -A SHMUTANT_START=()
         _shmutant_now() { printf '1000500000'; }
         command() { case "$*" in '-p ps -A -o pid= -o etime=') printf '    7 00:10.5\n'; return 0 ;; esac; builtin command "$@"; }
         _shmutant_identity_table 2>/dev/null; printf '%s rc=%s' "${SHMUTANT_START[7]:-}" "$?" )" 'e990 rc=0' \
    'a table row whose elapsed time is no whole number of seconds'
}

t_elapsed_starts_agree_through_a_slow_ps() {
  # #78 (D14): the same against a real ps and a real clock. Each of the three reads, held two seconds
  # before its ps starts or after it has ended, still shows a live process with the start a quick read
  # of another kind shows, and a start twenty seconds off is still another process.
  local root kid="" i how when out q s far
  local -a known=()
  set -m; sh -c 'sleep 60 & wait' < /dev/null > /dev/null 2>&1 & root=$!; set +m
  for (( i = 0; i < 50; i++ )); do kid="$(_shmutant_descendants "$root" | head -n 1)"; [ -z "$kid" ] || break; sleep 0.1; done
  mapfile -t known < <(pairs_of "$root" ${kid:+"$kid"})
  if [ -z "$kid" ]; then fail_ 'fixture: the root never started its child'; end_group "$root" "${known[@]}"; return; fi
  # held <walk|identity|table> <before|after> — print `<quick start> <held start>` of the child: the
  # first from a read of another kind made at once, the second from that read with its ps held.
  held() {
    ( SHMUTANT_PROC=0 SHMUTANT_PS_LSTART=0
      # Names no function under test has a local of: the stub runs inside them.
      local held_args quick slow held_when="$2"
      local -A SHMUTANT_START=()
      case "$1" in
        walk)     held_args="-p ps -A -o pid= -o ppid= -o etime=" ;;
        identity) held_args="-p ps -o etime= -p $kid" ;;
        table)    held_args="-p ps -A -o pid= -o etime=" ;;
      esac
      if [ "$1" = identity ]; then _shmutant_identity_table; quick="${SHMUTANT_START[$kid]:-}"; else quick="$(_shmutant_identity "$kid")"; fi
      command() {
        local rc
        [ "$*" = "$held_args" ] || { builtin command "$@"; return; }
        [ "$held_when" != before ] || builtin command -p sleep 2
        builtin command "$@"; rc=$?
        [ "$held_when" != after ] || builtin command -p sleep 2
        return "$rc"; }
      case "$1" in
        walk)     slow="$(_shmutant_descendants_started "$root" | command -p awk -v p="$kid" '$1 == p { print $2 }')" ;;
        identity) slow="$(_shmutant_identity "$kid")" ;;
        table)    _shmutant_identity_table; slow="${SHMUTANT_START[$kid]:-}" ;;
      esac
      printf '%s %s' "$quick" "$slow" )
  }
  for how in walk identity table; do
    for when in before after; do
      out="$(held "$how" "$when")"; q="${out%% *}"; s="${out#* }"
      case "$q $s" in
        e[0-9]*' 'e[0-9]*) ;;
        *) fail_ "fixture: the $how held $when its ps: no elapsed-time start to compare: [$out]"; continue ;;
      esac
      _shmutant_same_start "$s" "$q" && _shmutant_same_start "$q" "$s" \
        || fail_ "the $how held $when its ps shows a live process with another start: [$s], against [$q] read at once"
      far="${q#e}"; far="${far%%+*}"
      if _shmutant_same_start "$s" "e$(( far + 20 ))" || _shmutant_same_start "$s" "e$(( far - 20 ))"; then
        fail_ "the $how held $when its ps takes a start twenty seconds off for the same: [$s], against [$q]"
      fi
    done
  done
  end_group "$root" "${known[@]}"; wait_gone "$kid" "" 30
}

t_stat_less_fingerprint_keeps_names_byte_for_byte() {
  # with no usable stat, the ls records carry the names: a run of spaces in a name is kept as
  # it is, so two directories that differ only there do not share a fingerprint
  mkdir -p "$T/t1/a  b" "$T/t2/a b"
  local f1 f2
  f1="$(SHMUTANT_STAT_STYLE=none _shmutant_pristine_state "$T/t1")" || fail_ 'fingerprint of the first tree failed'
  f2="$(SHMUTANT_STAT_STYLE=none _shmutant_pristine_state "$T/t2")" || fail_ 'fingerprint of the second tree failed'
  [ "$f1" != "$f2" ] || fail_ 'two trees whose only difference is a run of spaces in a name share a fingerprint'
  has "$f1" 'a  b' 'the name is carried byte for byte'
}

t_helpers_restore_posixly_correct() {
  # the shadow check toggles POSIX mode to drop a builtin function; the caller'"'"'s POSIXLY_CORRECT
  # comes back exactly (its value, or its absence), not as the y that set -o posix writes
  mkdir -p "$T/pc-src"; printf 'x\n' > "$T/pc-src/f"
  ( POSIXLY_CORRECT=custom; shmutant_copy_tree "$T/pc-src" "$T/pc-dst" > /dev/null 2>&1; printf '%s' "${POSIXLY_CORRECT-unset}" > "$T/pc1" )
  eq "$(cat "$T/pc1")" custom 'a caller value of POSIXLY_CORRECT survives the shadow check exactly'
  ( unset POSIXLY_CORRECT; shmutant_copy_tree "$T/pc-src" "$T/pc-dst2" > /dev/null 2>&1; printf '%s' "${POSIXLY_CORRECT-unset}" > "$T/pc2" )
  eq "$(cat "$T/pc2")" unset 'an unset POSIXLY_CORRECT stays unset'
}

t_pool_pins_relative_executable_callbacks() {
  # an executable run callback given by a relative path is resolved when the pool starts: a
  # prepare that changes the working directory does not make a decoy at the same relative
  # path the program that produces the verdicts
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  mkdir -p "$T/cb/decoy"
  printf '#!/bin/sh\nexec bash "$1/test.sh"\n' > "$T/cb/runner"; chmod +x "$T/cb/runner"
  printf '#!/bin/sh\nexit 0\n' > "$T/cb/decoy/runner"; chmod +x "$T/cb/decoy/runner"
  cd_then_prepare() { cd "$T/cb/decoy" || return 1; toy_prepare "$@"; }
  ( cd "$T/cb" && SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd" cd_then_prepare ./runner > "$T/out" 2>"$T/err"; echo "rc=$?" > "$T/rc" )
  eq "$(cat "$T/rc")" 'rc=0' 'the pool ran with a relative executable run callback and a prepare that changed directory'
  has "$(cat "$T/out")" $'\trow\tkilled\ta\t' 'the program the caller named produced the verdict, not the decoy prepare moved beside'
}

t_cli_ends_what_the_plan_left_running() {
  # what the plan file or prepare backgrounds is ended when the run ends, whether the pool
  # completed or the plan left early: the plan subshell runs in a held process group of its own
  mk_toy "$T/toy"; TOY="$T/toy"; rm -rf "$T/tmpd"; mkdir -p "$T/tmpd"
  # the plans below are source, so this directory goes into them quoted for the shell
  local i qt; printf -v qt '%q' "$T"
  # double-forked: the sleep's parent is gone at once, so no snapshot of the plan subshell's
  # descendants can name it; it is still in the plan's process group, which is what ends it
  cat > "$T/toy/plan-leaves.sh" <<EOF
( command -p sleep 30 & echo \$! > $qt/left-plan )
exit 0
EOF
  TMPDIR="$T/tmpd" bash "$SHMUTANT" run "$T/toy/plan-leaves.sh" --no-baseline > /dev/null 2>"$T/e-left"; rc_is $? 2 'a plan that exits before the pool is a harness error'
  [ -s "$T/left-plan" ] || fail_ 'fixture: the plan did not background anything'
  i=0; while kill -0 "$(cat "$T/left-plan")" 2>/dev/null && [ "$i" -lt 30 ]; do i=$((i + 1)); sleep 0.1; done
  kill -0 "$(cat "$T/left-plan")" 2>/dev/null && { kill -KILL "$(cat "$T/left-plan")" 2>/dev/null; fail_ 'a process the plan backgrounded outlived the CLI'; }
  cat > "$T/toy/plan-helper.sh" <<EOF
prepare() { ( command -p sleep 30 & echo \$! > $qt/left-prep ); shmutant_copy_tree "\$SHMUTANT_PLAN_DIR" "\$1"; }
run() { bash "\$1/test.sh"; }
shmutant_target lib.sh
shmutant_mut 'a' '\$1 + \$2' '\$1 - \$2' 'add-works'
EOF
  TMPDIR="$T/tmpd" bash "$SHMUTANT" run "$T/toy/plan-helper.sh" --no-baseline > /dev/null 2>"$T/e-help"; rc_is $? 0 'a completed pool whose prepare left a helper running'
  [ -s "$T/left-prep" ] || fail_ 'fixture: prepare did not background anything'
  i=0; while kill -0 "$(cat "$T/left-prep")" 2>/dev/null && [ "$i" -lt 30 ]; do i=$((i + 1)); sleep 0.1; done
  kill -0 "$(cat "$T/left-prep")" 2>/dev/null && { kill -KILL "$(cat "$T/left-prep")" 2>/dev/null; fail_ 'a helper prepare backgrounded outlived the CLI'; }
  true
}

t_cli_hangup_stays_in_the_plan_group() {
  # #80: the plan subshell runs in a process group of its own and reads it, as a run's wrapper does,
  # so a hang-up taken by a substitution of prepare stays in the plan's group, whether prepare holds
  # the substitution itself (in the plan's shell) or in a subshell of its own with an EXIT trap,
  # which lists none of the plan shell's jobs. The CLI then finds its plan ended before the pool
  # completed (exit 2) and removes the workdir it made; this shell, in the CLI's group, is not hung
  # up, nor is a process beside it.
  mk_toy "$T/toy"; rm -rf "$T/tmpd"; mkdir -p "$T/tmpd"
  local sib sibid cli rc form hup=""
  cat > "$T/toy/plan-sub.sh" <<'EOF'
held() { local o; o="$(sleep 30 & echo "$BASHPID" > "$SUB_PID.part" && mv -f -- "$SUB_PID.part" "$SUB_PID"; wait)"; }
prepare() {
  shmutant_copy_tree "$SHMUTANT_PLAN_DIR" "$1" || return 1
  if [ "$SUB_FORM" = nested ]; then ( trap : EXIT; held ); else held; fi
}
run() { bash "$1/test.sh"; }
shmutant_target lib.sh
shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
EOF
  trap 'hup=1' HUP
  sleep 60 > /dev/null 2>&1 & sib=$!
  sibid="$(_shmutant_identity "$sib" 2>/dev/null)"
  for form in direct nested; do
    rm -f "$T/sub.pid" "$T/sub.pid.part"; hup=""; rc=0
    SUB_FORM="$form" SUB_PID="$T/sub.pid" TMPDIR="$T/tmpd" bash "$SHMUTANT" run "$T/toy/plan-sub.sh" > "$T/cli.out" 2> "$T/cli.err" & cli=$!
    if wait_for "$T/sub.pid"; then kill -HUP "$(cat "$T/sub.pid")" || fail_ "fixture ($form): the substitution could not be signalled"
    else fail_ "fixture ($form): prepare never started its substitution"; fi
    wait "$cli" || rc=$?
    rc_is "$rc" 2 "($form) the CLI reports a plan ended before the pool completed"
    has "$(cat "$T/cli.err")" 'ended the run before the pool completed (status 129)' "($form) and says the plan was hung up"
    [ -z "$hup" ] || fail_ "($form) the hang-up reached the CLI's own process group"
    wait_gone "$sib" "$sibid" 1 && fail_ "($form) the hang-up reached a process in the CLI's group"
    eq "$(n_found "$T/tmpd" -mindepth 1 -maxdepth 1)" 0 "($form) the workdir the CLI made is removed"
  done
  trap - HUP
  # Through its job, which bash signals only while it has not reaped it: the sleep may have been
  # hung up above, and its number given to another process since.
  _shmutant_ps_end "$sib"; wait "$sib" 2>/dev/null
}

t_pool_refuses_a_prepared_tree_with_a_newline_name() {
  # a name with a newline would span the fingerprint's records: two such names could trade
  # places under the same fingerprint, so the tree is refused instead of fingerprinted
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  newline_prepare() { toy_prepare "$@" && printf 'x\n' > "$1/a"$'\n'"x"; }
  SHMUTANT_BASELINE=0 pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 0 'fixture: the plain tree runs'
  SHMUTANT_BASELINE=0 pool lbl "$T/wd2" newline_prepare toy_run
  rc_is "$RC" 2 'a prepared tree holding a name with a newline is a harness error'
  has "$ERR" 'a name with a newline' 'says why'
}

t_proc_scan_reads_each_stat_file_as_one_record() {
  # on Linux a process whose comm holds a newline has a stat file spanning lines; it is still
  # found with its parent and its start time.
  # The process is perl, named through `$0` (one prctl PR_SET_NAME on Linux; a shell's printf to
  # /proc/<pid>/comm left a one-line name). A copied program can refuse to run under another name:
  # a multi-call coreutils picks its program by that name (D28).
  if [ "${SHMUTANT_PROC:-0}" != 1 ]; then echo "note: $_unit: no /proc here; the stat records are not exercised on this platform"; return; fi
  command -v perl > /dev/null 2>&1 || { echo "note: $_unit: no perl here; the stat records are not exercised"; return; }
  # Its pid is renamed into place only once the name is set, so a pid read below is already
  # newline-named. The holder ends perl and reaps it on TERM, the unit's one way of ending the
  # pair: a TERM taken before perl is a job is kept and acted on once it is one.
  # shellcheck disable=SC2016
  ( stop=0; trap 'stop=1' TERM
    perl -e '$0 = "sl\neep"; my $f; open($f, ">", "$ARGV[0].tmp") && print($f "$$\n") && close($f) && rename("$ARGV[0].tmp", $ARGV[0]) or exit 1; sleep 30' "$T/nlpid" &
    trap 'kill -KILL %1 2>/dev/null; wait %1 2>/dev/null; exit 1' TERM
    [ "$stop" = 0 ] || { kill -KILL %1 2>/dev/null; wait %1 2>/dev/null; exit 1; }
    wait ) & local holder=$!
  wait_for "$T/nlpid" 50
  local nlpid; nlpid="$(cat "$T/nlpid" 2>/dev/null)"
  # nl_end — TERM the holder through its job, so a holder already reaped is sent nothing (as
  # _shmutant_ps_end does with KILL), then reap it.
  nl_end() {
    local js jp
    while IFS=$' \t' read -r js jp _; do
      case "$js" in '['*']'*) ;; *) continue ;; esac
      [ "$jp" = "$holder" ] || continue
      js="${js#\[}"; js="${js%%]*}"
      case "$js" in ''|*[!0-9]*) break ;; esac
      kill -TERM "%$js" 2>/dev/null; break
    done <<< "$(jobs -l)"
    wait "$holder" 2>/dev/null
  }
  [ -n "$nlpid" ] && kill -0 "$nlpid" 2>/dev/null || { nl_end; fail_ 'fixture: the newline-named process did not start'; return; }
  [ "$(wc -l < "/proc/$nlpid/stat")" -ge 2 ] || fail_ 'fixture: the named process has a stat file of one line'
  local rec; rec="$(_shmutant_proc_table | awk -v p="$nlpid" '$1 == p')"
  [ -n "$rec" ] || fail_ 'the newline-named process is missing from the proc table'
  eq "$(printf '%s\n' "$rec" | awk '{ print $2 }')" "$holder" 'the newline-named process carries its parent'
  local id; id="$(_shmutant_identity "$nlpid")"
  case "$id" in ''|*[!0-9]*) fail_ "the newline-named process has no numeric identity: [$id]" ;; esac
  eq "$(printf '%s\n' "$rec" | awk '{ print $3 }')" "$id" 'its start in the table is its identity'
  local n; n="$(_shmutant_descendants_started "$$" | awk -v p="$nlpid" '$1 == p' | wc -l | tr -d ' ')"
  [ "$n" -eq 1 ] || fail_ 'the newline-named process is not among the descendants with a start time'
  nl_end; true
}

t_pool_refuses_a_prepared_tree_with_a_hard_link() {
  # a hard-linked pair anywhere in the prepared tree (not only a target): the clone would give
  # each name its own inode, and a test writing through one name and reading the other would
  # see a different tree from the one prepare built
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  linking_prepare() { toy_prepare "$@" && printf 'fixture\n' > "$1/fixture" && ln "$1/fixture" "$1/fixture-alias"; }
  SHMUTANT_BASELINE=0 pool lbl "$T/wd" linking_prepare toy_run
  rc_is "$RC" 2 'a prepared tree holding a hard-linked pair is a harness error'
  has "$ERR" 'more than one hard link' 'says why'
  has "$ERR" 'fixture' 'and names one of them'
}

t_run_callback_sees_a_fresh_selection_counter() {
  # a run callback that is a function inherits the sourcing shell'"'"'s SHMUTANT_SELECTED_N: the
  # runner resets it, so a suite that refuses to pass when nothing was selected can see zero
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  shmutant_selected "$_unit" > /dev/null || true
  [ "${SHMUTANT_SELECTED_N:-0}" -gt 0 ] || fail_ 'fixture: the sourcing shell has no selection count to inherit'
  counting_run() { shmutant_selected no-such-unit > /dev/null || true; [ "${SHMUTANT_SELECTED_N:-0}" -gt 0 ] || return 2; bash "$1/test.sh"; }
  SHMUTANT_BASELINE=0 pool lbl "$T/wd" toy_prepare counting_run
  eq "$(verdict_of a)" aborted 'a run whose selector matched nothing sees a zero counter and aborts, whatever the sourcing shell counted'
}

t_baseline_red_status_without_a_red_line_is_aborted() {
  # the baseline follows the row contract: the red status with no red line is a runner that
  # aborted, not a pre-existing assertion failure
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  silent_red_run() { echo "runner: could not start"; return 1; }
  pool lbl "$T/wd" toy_prepare silent_red_run
  rc_is "$RC" 1 'a baseline that aborted fails the pool'
  eq "$(field baseline 5)" aborted 'the baseline record says aborted, not red'
  has "$ERR" 'neither green nor red' 'and explains it'
  eq "$(verdict_of a)" baseline 'the row is skipped on it'
}

t_cli_keeps_the_workdir_a_plan_asked_to_keep_before_leaving() {
  # a plan that sets SHMUTANT_KEEP=1 and then leaves while loading (exit) never reaches the
  # pool's own reports: the plan subshell reports its keep on exit, and the workdir stays
  mk_toy "$T/toy"; TOY="$T/toy"; rm -rf "$T/tmpd"; mkdir -p "$T/tmpd"
  cat > "$T/toy/plan-keep-exit.sh" <<'EOF'
SHMUTANT_KEEP=1
printf 'diagnostic\n' > "$SHMUTANT_CLI_WD/loader-note"
exit 0
EOF
  TMPDIR="$T/tmpd" bash "$SHMUTANT" run "$T/toy/plan-keep-exit.sh" --no-baseline > /dev/null 2>"$T/e"; rc_is $? 2 'a plan that leaves while loading is a harness error'
  has "$(cat "$T/e")" 'workdir kept' 'the workdir it asked to keep is kept'
  [ "$(find "$T/tmpd" -mindepth 2 -maxdepth 2 -name loader-note | wc -l | tr -d ' ')" -eq 1 ] || fail_ 'the diagnostic the plan wrote while loading was removed'
  cat > "$T/toy/plan-keep-fail.sh" <<'EOF'
set -e
SHMUTANT_KEEP=1
false
EOF
  rm -rf "$T/tmpd"; mkdir -p "$T/tmpd"
  TMPDIR="$T/tmpd" bash "$SHMUTANT" run "$T/toy/plan-keep-fail.sh" --no-baseline > /dev/null 2>"$T/e2"; rc_is $? 2 'a plan that fails under its own errexit is a harness error'
  has "$(cat "$T/e2")" 'workdir kept' 'and its keep is honoured too'
  # a plan that installs an EXIT trap of its own, or removes the trap, while loading
  cat > "$T/toy/plan-keep-trap.sh" <<'EOF'
SHMUTANT_KEEP=1
cleanup() { printf 'cleaned\n' > "$SHMUTANT_CLI_WD/cleaned"; }
trap cleanup EXIT
exit 0
EOF
  rm -rf "$T/tmpd"; mkdir -p "$T/tmpd"
  TMPDIR="$T/tmpd" bash "$SHMUTANT" run "$T/toy/plan-keep-trap.sh" --no-baseline > /dev/null 2>"$T/e3"; rc_is $? 2 'a plan with an EXIT trap of its own that leaves while loading is a harness error'
  has "$(cat "$T/e3")" 'workdir kept' 'and its keep is honoured past its own trap'
  [ "$(find "$T/tmpd" -mindepth 2 -maxdepth 2 -name cleaned | wc -l | tr -d ' ')" -eq 1 ] || fail_ 'the plan'"'"'s own EXIT trap did not run'
  cat > "$T/toy/plan-keep-untrap.sh" <<'EOF'
SHMUTANT_KEEP=1
trap - EXIT
exit 0
EOF
  rm -rf "$T/tmpd"; mkdir -p "$T/tmpd"
  TMPDIR="$T/tmpd" bash "$SHMUTANT" run "$T/toy/plan-keep-untrap.sh" --no-baseline > /dev/null 2>"$T/e4"; rc_is $? 2 'a plan that removes the EXIT trap while loading is a harness error'
  has "$(cat "$T/e4")" 'workdir kept' 'and its keep is still honoured'
  # a plan that execs another program while loading: no EXIT trap runs, so the keep in force
  # is reported before the exec
  cat > "$T/toy/plan-keep-exec.sh" <<'EOF'
SHMUTANT_KEEP=1
exec true
EOF
  rm -rf "$T/tmpd"; mkdir -p "$T/tmpd"
  TMPDIR="$T/tmpd" bash "$SHMUTANT" run "$T/toy/plan-keep-exec.sh" --no-baseline > /dev/null 2>"$T/e5"; rc_is $? 2 'a plan that execs while loading is a harness error'
  has "$(cat "$T/e5")" 'workdir kept' 'and the keep it set is reported before the exec'
  # an exec that only redirects replaces nothing: the plan goes on, and the keep it settles
  # afterwards is what counts
  cat > "$T/toy/plan-keep-redirect.sh" <<'EOF'
SHMUTANT_KEEP=1
exec 3> /dev/null
SHMUTANT_KEEP=0
exit 0
EOF
  rm -rf "$T/tmpd"; mkdir -p "$T/tmpd"
  TMPDIR="$T/tmpd" bash "$SHMUTANT" run "$T/toy/plan-keep-redirect.sh" --no-baseline > /dev/null 2>"$T/e6"; rc_is $? 2 'a plan that leaves after a redirecting exec is a harness error'
  hasnt "$(cat "$T/e6")" 'workdir kept' 'the keep settled after the redirecting exec is the one honoured'
  eq "$(n_found "$T/tmpd" -mindepth 1 -maxdepth 1)" 0 'and the workdir is removed'
}

t_cli_abort_keeps_the_workdir_the_environment_asked_to_keep() {
  # SHMUTANT_KEEP=1 in the environment, a plan that ignores TERM while loading and never
  # reports: the abort escalates to KILL, no report ever arrives (no EXIT trap runs on KILL),
  # and the seed the CLI put on the keep channel before the plan ran decides — kept
  mk_toy "$T/toy"; TOY="$T/toy"; rm -rf "$T/tmpd"; mkdir -p "$T/tmpd"
  cat > "$T/toy/plan-hang.sh" <<'EOF'
trap '' TERM
: > "$SHMUTANT_CLI_WD/loading"
sleep 60
EOF
  SHMUTANT_KEEP=1 TMPDIR="$T/tmpd" bash "$SHMUTANT" run "$T/toy/plan-hang.sh" --no-baseline > /dev/null 2>"$T/e" & local cli=$! i=0
  until [ "$(find "$T/tmpd" -mindepth 2 -maxdepth 2 -name loading 2>/dev/null | wc -l | tr -d ' ')" -ge 1 ] || [ "$i" -ge 100 ]; do i=$((i + 1)); sleep 0.1; done
  [ "$i" -lt 100 ] || { kill -KILL "$cli" 2>/dev/null; wait "$cli" 2>/dev/null; fail_ 'fixture: the plan never started loading'; return; }
  # TERM, not INT: a non-interactive shell starts a background job with INT ignored, and an
  # ignored signal cannot be trapped by the CLI
  kill -TERM "$cli"
  i=0; while kill -0 "$cli" 2>/dev/null && [ "$i" -lt 200 ]; do i=$((i + 1)); sleep 0.1; done
  kill -0 "$cli" 2>/dev/null && { kill -KILL "$cli" 2>/dev/null; fail_ 'the interrupted CLI did not end within 20 s'; }
  wait "$cli" 2>/dev/null
  has "$(cat "$T/e")" 'workdir kept' 'with no report from the plan, the environment keep decides'
  [ "$(find "$T/tmpd" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')" -ge 1 ] || fail_ 'the workdir was removed despite SHMUTANT_KEEP=1 in the environment'
  true
}

t_cli_plan_subshell_drops_the_abort_trap() {
  # What `trap -p` reports in the plan subshell is what the pool saves, restores and re-raises
  # into on an abort: it names no INT or TERM handler of the CLI's, and a TERM ends the subshell.
  # Seen from the plan itself while it loads, with no signal timed from outside: the
  # t_cli_interrupted_* units see it only after their interrupts have waited out the CLI's grace
  # for a child that ignores TERM.
  # Compared with what a fresh shell started the same way reports: run as a background job (a
  # pool worker), the suite starts with INT ignored, which `trap -p` names and nothing can reset.
  mkdir -p "$T/plan" "$T/tmpd"
  local inherited; inherited="$(bash -c 'trap -p INT TERM')"
  cat > "$T/plan/plan-self-term.sh" <<'EOF'
trap -p INT TERM > "$SHMUTANT_PLAN_DIR/traps" || exit 3
kill -TERM "$BASHPID"
: > "$SHMUTANT_PLAN_DIR/went-on"
EOF
  TMPDIR="$T/tmpd" bash "$SHMUTANT" run "$T/plan/plan-self-term.sh" > /dev/null 2>"$T/e"; rc_is $? 2 'a plan ended by TERM while loading is a harness error'
  [ -f "$T/plan/traps" ] || { fail_ 'fixture: the plan never recorded its traps'; return; }
  eq "$(cat "$T/plan/traps")" "$inherited" 'the plan subshell carries no INT or TERM trap beyond what its environment gave it, for the pool to save and re-raise into'
  [ -e "$T/plan/went-on" ] && fail_ 'the plan subshell went on past a TERM sent to it'
  has "$(cat "$T/e")" '(status 143)' 'the subshell that TERM ended is reported with its status'
}

t_abs_refuses_a_physical_name_ending_in_a_newline() {
  # a newline-free symlink to a directory whose physical name ends in a newline: the resolver
  # refuses it, since the caller'"'"'s substitution would strip the newline and answer with the
  # sibling
  mkdir -p "$T/d"$'\n' "$T/d"; ln -s "$T/d"$'\n' "$T/link"
  local out; out="$(_shmutant_abs "$T/link")"; local rc=$?
  [ "$rc" -ne 0 ] || fail_ "the resolver answered [$out] for a link to a directory whose name ends in a newline"
  printf 'x\n' > "$T/d"$'\n'"/f"
  shmutant_copy_tree "$T/link" "$T/dst" 2>"$T/e"; rc_is $? 1 'copy_tree refuses such a source'
  [ ! -e "$T/dst/f" ] || fail_ 'copy_tree copied through the link'
  # an executable callback reached through such a link is refused too, never pinned to the
  # sibling directory's program of the same name
  printf '#!/bin/sh\nexit 0\n' > "$T/d"$'\n'"/runner"; chmod +x "$T/d"$'\n'"/runner"
  printf '#!/bin/sh\nexit 1\n' > "$T/d/runner"; chmod +x "$T/d/runner"
  out="$(_shmutant_pin_callback "$T/link/runner")"; rc=$?
  [ "$rc" -ne 0 ] || fail_ "a callback through a link to a newline-ending directory was pinned to [$out]"
}

t_cli_ends_a_helper_that_left_the_plan_group() {
  # a helper prepare started in a session of its own (setsid) is not in the plan'"'"'s process
  # group: sampled while the plan subshell lived, it is ended by identity at the end
  mk_toy "$T/toy"; TOY="$T/toy"; rm -rf "$T/tmpd"; mkdir -p "$T/tmpd"
  # the starter is pasted into the plan as source, so this directory goes into it quoted for the shell
  local starter qt; printf -v qt '%q' "$T"
  if command -v setsid > /dev/null 2>&1; then starter="setsid sleep 30 & echo \$! > $qt/left-sid"
  elif command -v perl > /dev/null 2>&1; then starter="perl -e 'use POSIX; POSIX::setsid(); exec \"sleep\", \"30\"' & echo \$! > $qt/left-sid"
  else echo "note: $_unit: neither setsid nor perl here; a new session cannot be made"; return; fi
  cat > "$T/toy/plan-sid.sh" <<EOF
prepare() { $starter; shmutant_copy_tree "\$SHMUTANT_PLAN_DIR" "\$1"; }
run() { bash "\$1/test.sh"; }
shmutant_target lib.sh
shmutant_mut 'a' '\$1 + \$2' '\$1 - \$2' 'add-works'
EOF
  TMPDIR="$T/tmpd" bash "$SHMUTANT" run "$T/toy/plan-sid.sh" --no-baseline > /dev/null 2>"$T/e"; rc_is $? 0 'a completed pool whose prepare left a helper in its own session'
  [ -s "$T/left-sid" ] || fail_ 'fixture: prepare did not start the helper'
  local i=0; while kill -0 "$(cat "$T/left-sid")" 2>/dev/null && [ "$i" -lt 30 ]; do i=$((i + 1)); sleep 0.1; done
  kill -0 "$(cat "$T/left-sid")" 2>/dev/null && { kill -KILL "$(cat "$T/left-sid")" 2>/dev/null; fail_ 'a helper that left the plan group outlived the CLI'; }
  true
}

t_readonly_preflight_covers_every_name_the_pool_assigns() {
  # every identifier the pool's code assigns — its subshells, wrappers and watchdogs included,
  # not only what it declares local — is in a preflight list (the pool's, or a helper's that
  # prepare may call). A scratch name missing from the lists would end a worker or a watchdog
  # in a shell that made that name readonly, past the refusal at entry.
  local listed names unlisted="" n count=0
  listed="$(declare -f _shmutant_pool_locals_writable shmutant_copy_tree shmutant_mutate | tr -s ' \t\\' '\n\n\n')"
  names="$(awk '
    /^[A-Za-z_][A-Za-z0-9_]*\(\) \{.*\}$/ { next }
    /^[A-Za-z_][A-Za-z0-9_]*\(\) \{/ { f = $1; sub(/\(\).*/, "", f) }
    /^\}/ { f = "" }
    f != "" && f !~ /^_shmutant_cli_/ && f != "shmutant_main" && f != "_shmutant_checksum" { if ($0 ~ /^[ \t]*#/) next; print }
  ' "$SHMUTANT" | grep -oE '(^|[^A-Za-z0-9_$])[A-Za-z_][A-Za-z0-9_]*\+?=' | grep -oE '[A-Za-z_][A-Za-z0-9_]*' | sort -u)"
  for n in $names; do
    # settings the caller owns, shell state, and what only looks like an assignment: dd and ps
    # operands (if= bs= count= pid= ppid= pgid= etime= stat= args=)
    case "$n" in SHMUTANT_KEEP|SHMUTANT_TIMEOUT|SHMUTANT_JOBS|SHMUTANT_RED_STATUS|SHMUTANT_RED_PREFIX|SHMUTANT_STREAM|SHMUTANT_BASELINE|SHMUTANT_COUNTS|SHMUTANT_SELECT|LC_ALL|POSIXLY_CORRECT|GLOBIGNORE|IFS|PATH|PWD|OLDPWD|_|prepare|run|exit|if|bs|count|of|seek|conv|pid|ppid|pgid|etime|stat|args) continue ;; esac
    count=$((count + 1))
    printf '%s\n' "$listed" | grep -qx -- "$n" || unlisted="$unlisted $n"
  done
  [ "$count" -ge 150 ] || fail_ "fixture: the extraction found only $count assigned identifiers"
  [ -z "$unlisted" ] || fail_ "identifiers the pool's code assigns but no preflight list carries:$unlisted"
  echo "note: $_unit: $count assigned identifiers checked against the preflight lists"
}

t_pool_refuses_a_hard_link_under_git_in_the_prepared_tree() {
  # .git is copied into every clone like the rest, so a hard link under it is refused too
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  git_linking_prepare() { toy_prepare "$@" && mkdir -p "$1/.git/objects" && printf 'blob\n' > "$1/.git/objects/a" && ln "$1/.git/objects/a" "$1/.git/objects/b"; }
  SHMUTANT_BASELINE=0 pool lbl "$T/wd" git_linking_prepare toy_run
  rc_is "$RC" 2 'a hard-linked pair under .git in the prepared tree is a harness error'
  has "$ERR" 'more than one hard link' 'says why'
}

t_verdict_scans_a_large_output() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  # a quarter million lines of chatter before the failure line, and more after it
  chatty_run() { awk 'BEGIN { for (i = 0; i < 250000; i++) print "line", i }'; bash "$1/test.sh"; local rc=$?; awk 'BEGIN { for (i = 0; i < 100000; i++) print "after", i }'; return "$rc"; }
  SHMUTANT_BASELINE=0 pool lbl "$T/wd" toy_prepare chatty_run
  eq "$(verdict_of a)" killed 'the witness line is found in a large output'
  [ "$(wc -l < "$T/wd/mut-0/output" | tr -d ' ')" -gt 350000 ] || fail_ 'the output artifact is not the whole capture'
}

t_verdict_killed() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'add subtracts' '$1 + $2' '$1 - $2' 'add-works'
  shmutant_mut 'even is odd' '-eq 0' '-ne 0' 'even-works'
  pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 0 'every row killed is success'
  eq "$(verdict_of 'add subtracts')" killed 'first row killed'
  eq "$(verdict_of 'even is odd')" killed 'second row killed'
  eq "$(field summary 5)" 2 'summary rows'
  eq "$(field summary 6)" 2 'summary killed'
  has "$ERR" '2/2 mutation(s) killed' 'human summary'
}

t_verdict_survived() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'nobody asserts' '$1 % 2' '$1 % 4' 'uncovered'
  pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 1 'a survivor fails the pool'
  eq "$(verdict_of 'nobody asserts')" survived 'verdict is survived'
  has "$ERR" 'stayed GREEN' 'says it stayed green'
}

t_verdict_accidental() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'wrong witness' '$1 + $2' '$1 * $2' 'even-works' 'add-works'
  chatty_run() { echo "note: even-works is not selected here"; bash "$1/test.sh"; }
  pool lbl "$T/wd" toy_prepare chatty_run
  rc_is "$RC" 1 'red on the wrong assertion fails the pool'
  eq "$(verdict_of 'wrong witness')" accidental 'verdict is accidental'
  has "$ERR" 'NOT on its witness [even-works]' 'names the witness it missed'
}

t_verdict_aborted_status() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'crashes' 'is_even() {' 'is_even() { echo "FAIL: even-works: boom"; exit 3;' 'even-works'
  pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 1 'an abort fails the pool'
  eq "$(verdict_of 'crashes')" aborted 'verdict is aborted'
  has "$ERR" 'exited 3, not 1' 'reports the status'
  # a callback leaving by a bare `exit` keeps the status of its last command
  bare_exit_run() { bash "$1/test.sh"; exit; }
  pool lbl "$T/wd2" toy_prepare bare_exit_run
  rc_is "$RC" 1 'the pool still fails'
  eq "$(verdict_of 'crashes')" aborted 'a bare exit carried the callback'"'"'s own status through the snapshot'
}

t_verdict_aborted_no_red_line() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'exits 1 silently' 'is_even() {' 'is_even() { exit 1;' 'even-works'
  pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 1 'exit 1 without a red line fails the pool'
  eq "$(verdict_of 'exits 1 silently')" aborted 'verdict is aborted'
  has "$ERR" 'no [FAIL: ] line' 'says no red line was printed'
  # the prefix must start the line: a mention of it elsewhere is not a failure line
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'mentions the prefix' 'is_even() {' 'is_even() { echo "note: FAIL: even-works is mentioned, not failed"; exit 1;' 'even-works'
  pool lbl "$T/wd2" toy_prepare toy_run
  eq "$(verdict_of 'mentions the prefix')" aborted 'a line that carries the prefix mid-line is not a red line'
}

t_verdict_unapplied() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'literal absent' 'not in the file' 'x' 'add-works'
  pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 1 'an unapplied row fails the pool'
  eq "$(verdict_of 'literal absent')" unapplied 'verdict is unapplied'
  has "$ERR" 'tests NOTHING' 'says the row tests nothing'
  [ -e "$T/wd/mut-0/tree" ] && fail_ 'an unapplied row left its clone behind'
}

t_verdict_baseline_red() {
  mk_toy "$T/toy"; TOY="$T/toy"
  printf 'add() { echo 0; }\nis_even() { [ $(( $1 %% 2 )) -eq 0 ]; }\n' > "$T/toy/lib.sh"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'already red' 'echo 0' 'echo 1' 'add-works'
  shmutant_mut 'still green' '-eq 0' '-ne 0' 'even-works'
  counting_run() { printf '%s\n' "$2" >> "$T/runs"; bash "$1/test.sh"; }
  pool lbl "$T/wd" toy_prepare counting_run
  rc_is "$RC" 1 'a red baseline fails the pool'
  eq "$(field baseline 5)" red 'baseline record is red'
  eq "$(verdict_of 'already red')" baseline 'the row is scored baseline, not killed'
  eq "$(verdict_of 'still green')" killed 'a row on a green selector still runs'
  eq "$(grep -c '^add-works$' "$T/runs")" 1 'the red selector ran once (baseline) and never for the row'
  has "$ERR" 'BEFORE any defect' 'explains the verdict'
}

t_counts_pass_a_complete_selection() {
  mk_counted_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'add subtracts' '$1 + $2' '$1 - $2' 'add-works'
  shmutant_mut 'even flips' '-eq 0' '-ne 0' 'even-works'
  fd_run() { printf '[%s] %s\n' "$2" "${SHMUTANT_COUNTS_FD-unset}" >> "$T/runs"; bash "$1/test.sh"; }
  SHMUTANT_COUNTS=1 pool lbl "$T/wd" toy_prepare fd_run
  rc_is "$RC" 0 'selections that count, per unit, what the unselected run counts pass'
  eq "$(verdict_of 'add subtracts') $(verdict_of 'even flips')" 'killed killed' 'and their rows are scored'
  eq "$(printf '%s\n' "$OUT" | awk -F'\t' '$3 == "baseline" { print "[" $4 "] " $5 }')" $'[] green\n[add-works] green\n[even-works] green' 'one unselected baseline, with an empty selector and first, beside each selector'
  has "$(baseline_of '' 7)" 'the reference for the counts' 'the unselected record says what it is'
  eq "$(grep -c '^\[\] ' "$T/runs")" 1 'the unselected run ran once'
  eq "$(grep -cvE '^\[[^]]*\] [0-9]+$' "$T/runs")" 0 "every run, the rows' included, was given a descriptor number: $(tr '\n' ' ' < "$T/runs")"
  # a unit the unselected run reports one assertion at a time, and a selection reports at once,
  # is summed: the same count
  TOY_SPLIT=1 SHMUTANT_COUNTS=1 pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 0 'a unit reported on several lines is summed before it is compared'
  eq "$(baseline_of even-works)" green 'two lines of 1 count as the 2 a selection reports'
  # a count of up to nine digits, leading zeros included, is a number
  TOY_LINE=$'add-works\t000000001' SHMUTANT_COUNTS=1 pool lbl "$T/wd" toy_prepare toy_run
  eq "$(baseline_of add-works)" green 'a nine-digit count with leading zeros is the number it spells'
  # a last line without its newline is read like any other
  TOY_NO_NL=1 TOY_LINE=$'add-works\t1' SHMUTANT_COUNTS=1 pool lbl "$T/wd" toy_prepare toy_run
  eq "$(baseline_of add-works)" green 'a last count line without its newline still counts'
  # off by default: no unselected run, and a descriptor an outer pool exported never reaches a run
  rm -f "$T/runs"
  export SHMUTANT_COUNTS_FD=7
  pool lbl "$T/wd" toy_prepare fd_run
  unset SHMUTANT_COUNTS_FD
  rc_is "$RC" 0 'with the counts off the pool runs as before'
  eq "$(grep -c '^\[\] ' "$T/runs")" 0 'and makes no unselected run'
  eq "$(grep -cv ' unset$' "$T/runs")" 0 "and no run sees a count descriptor, an inherited one included: $(tr '\n' ' ' < "$T/runs")"
}

t_counts_score_an_incomplete_selection_baseline() {
  mk_counted_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'add subtracts' '$1 + $2' '$1 - $2' 'add-works'
  shmutant_mut 'even flips' '-eq 0' '-ne 0' 'even-works'
  counting_run() { printf '[%s]\n' "$2" >> "$T/runs"; bash "$1/test.sh"; }
  TOY_DEPENDENT=1 SHMUTANT_COUNTS=1 pool lbl "$T/wd" toy_prepare counting_run
  rc_is "$RC" 1 'a selection that runs fewer assertions than the full suite fails the pool'
  eq "$(baseline_of even-works)" incomplete 'its baseline is incomplete, though green'
  has "$(baseline_of even-works 7)" 'unit [even-works] ran 1 assertion(s) here and 2 in the unselected run' 'the record names the unit and both counts'
  eq "$(verdict_of 'even flips')" baseline 'its row is scored baseline'
  has "$(row_detail 'even flips')" 'unit [even-works] ran 1 assertion(s) here and 2 in the unselected run' 'and the row says why, with both counts'
  eq "$(verdict_of 'add subtracts')" killed 'a complete selection beside it is still scored'
  eq "$(grep -cx '\[even-works\]' "$T/runs")" 1 'the incomplete selector ran for its baseline only, never for its row'
  has "$ERR" 'baseline [even-works]: green, but the selection is not shown to run' 'stderr says so'
  # a unit the unselected run never reported, compared whole and byte for byte
  local line
  for line in $'stranger\t1' $'Add-works\t1' $'add-work\t1'; do
    shopt -s nocasematch
    TOY_LINE="$line" SHMUTANT_COUNTS=1 pool lbl "$T/wd" toy_prepare toy_run
    shopt -u nocasematch
    eq "$(baseline_of add-works)" incomplete "a selection reporting [${line%%$'\t'*}] is incomplete"
    has "$(baseline_of add-works 7)" "unit [${line%%$'\t'*}] ran 1 assertion(s) here and is absent from the unselected run" 'says the unit is absent there'
  done
}

t_counts_refuse_a_malformed_line() {
  mk_counted_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'add subtracts' '$1 + $2' '$1 - $2' 'add-works'
  local line
  for line in 'add-works 1' $'add-works\t1\textra' $'\t1' $'add-works\t1234567890' $'add-works\tone' $'add-works\t' ''; do
    TOY_LINE="$line" SHMUTANT_COUNTS=1 pool lbl "$T/wd" toy_prepare toy_run
    rc_is "$RC" 1 "a selected run whose count line is [$line] fails the pool, not the harness"
    eq "$(baseline_of add-works)" incomplete "a count line [$line] makes the selection incomplete"
    has "$(baseline_of add-works 7)" 'line 1 is not <unit><TAB><digits>' 'and names the line'
    eq "$(verdict_of 'add subtracts')" baseline "the selection's row is scored baseline"
  done
  # a NUL byte refuses the lines: dropped, `add<NUL>-works` would pass for add-works, and as a tab
  # `add-works<NUL>1` would pass for a well-formed line
  local nul
  for nul in 1 sep; do
    TOY_NUL="$nul" SHMUTANT_COUNTS=1 pool lbl "$T/wd" toy_prepare toy_run
    eq "$(baseline_of add-works)" incomplete "a count line holding a NUL byte ($nul) is refused, never read as another line"
    has "$(baseline_of add-works 7)" 'hold a NUL byte' 'says why'
  done
  # a unit's total stays within nine digits, where awk's arithmetic is exact
  TOY_TWICE=1 TOY_LINE=$'add-works\t999999999' SHMUTANT_COUNTS=1 pool lbl "$T/wd" toy_prepare toy_run
  eq "$(baseline_of add-works)" incomplete 'a unit whose total passes nine digits is refused'
  has "$(baseline_of add-works 7)" 'unit [add-works] totals more than 999999999 assertions' 'says why'
}

t_counts_off_cost_a_run_no_descriptor() {
  # the count channel exists only with the counts on: off, a run inherits no descriptor for it,
  # so a run that fits the host's descriptor limit without the setting still fits with it unset
  mk_counted_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'add subtracts' '$1 + $2' '$1 - $2' 'add-works'
  local off on
  : > "$T/fds"
  fd_count_run() { printf '%s\n' "$(command -p ls /dev/fd | command -p wc -l | command -p tr -d ' ')" >> "$T/fds"; bash "$1/test.sh"; }
  pool lbl "$T/wd" toy_prepare fd_count_run
  off="$(sort -n "$T/fds" | head -n 1)"
  : > "$T/fds"
  SHMUTANT_COUNTS=1 pool lbl "$T/wd" toy_prepare fd_count_run
  on="$(sort -n "$T/fds" | head -n 1)"
  [ -n "$off" ] && [ -n "$on" ] || fail_ "fixture: no descriptor count was recorded (off [$off], on [$on])"
  [ "${off:-0}" -lt "${on:-0}" ] || fail_ "a run holds as many descriptors with the counts off ($off) as on ($on)"
}

t_counts_reading_fails_closed() {
  # _shmutant_read_counts, through two descriptors on one file as the run hands it them: a NUL
  # byte anywhere refuses the lines, and a NUL count that could not be taken is a failed read,
  # never zero NUL bytes
  local r r2 c
  # rd <file> [unreadable] — read <file>; with `unreadable`, the NUL check gets a descriptor open
  # on it for writing only, so its first read fails. A closed number would not do:
  # the call's own `2>/dev/null` saves stderr in the lowest free number from 10, which can be
  # the one just closed, and the check then reads stderr in its place (D28).
  rd() {
    local use
    exec {r}<"$1" {r2}<"$1"; use="$r2"
    if [ "${2:-}" = unreadable ]; then exec {c}>>"$1" || { fail_ 'fixture: no write-only descriptor'; exec {r}<&- {r2}<&-; return 1; }; use="$c"; fi
    SHMUTANT_RUN_COUNTS=""; SHMUTANT_RUN_COUNTS_BAD=""
    _shmutant_read_counts "$r" "$use" 2>/dev/null
    exec {r}<&- {r2}<&-
    [ "${2:-}" != unreadable ] || exec {c}>&-
  }
  printf 'a\t1\nb\t2\na\t3\n' > "$T/ok"
  rd "$T/ok"
  eq "$SHMUTANT_RUN_COUNTS" $'a\t4\nb\t2' 'well-formed lines are summed per unit, in the order first reported'
  eq "$SHMUTANT_RUN_COUNTS_BAD" '' 'and accepted'
  printf 'a\0%s\n' 1 > "$T/nul-sep"
  rd "$T/nul-sep"
  has "$SHMUTANT_RUN_COUNTS_BAD" 'hold a NUL byte' 'a NUL where the tab belongs is refused'
  printf 'a\t1\0%s\t2\n' b > "$T/nul-mid"
  rd "$T/nul-mid"
  has "$SHMUTANT_RUN_COUNTS_BAD" 'hold a NUL byte' 'a NUL joining two well-formed lines is refused'
  eq "$SHMUTANT_RUN_COUNTS" '' 'and nothing is counted'
  rd "$T/ok" unreadable
  eq "$SHMUTANT_RUN_COUNTS_BAD" 'its count lines could not be read' 'a NUL check that could not read is a failed read'
  eq "$SHMUTANT_RUN_COUNTS" '' 'and nothing is counted'
  # a unit is bytes: under a UTF-8 locale, one that is not UTF-8 and one that is both count
  local u8; u8="$(locale -a 2>/dev/null | grep -iE '^(C|en_US)\.utf-?8$' | head -n 1)"
  if [ -z "$u8" ]; then echo "note: $_unit: no UTF-8 locale here; the byte case is not exercised"; return; fi
  printf 'a\377\t1\n\303\251\t2\n' > "$T/bytes"
  LC_ALL="$u8" rd "$T/bytes"
  eq "$SHMUTANT_RUN_COUNTS_BAD" '' "under $u8, a unit that is not UTF-8 is read"
  eq "$SHMUTANT_RUN_COUNTS" $'a\377\t1\n\303\251\t2' 'and both units are counted'
}

t_counts_diff_names_the_first_difference() {
  # _shmutant_count_diff on its own: nothing when every unit matches, else the first unit that
  # differs or that the reference lacks, both counts, and how many more differ
  eq "$(_shmutant_count_diff $'a\t1\nb\t2' $'b\t2\na\t1')" '' 'the same counts in another order match'
  eq "$(_shmutant_count_diff $'a\t1\nb\t2' $'b\t2')" '' 'a selection may report fewer units'
  eq "$(_shmutant_count_diff $'a\t1\nb\t2' $'a\t1\nb\t3')" 'unit [b] ran 3 assertion(s) here and 2 in the unselected run' 'a count that differs is named, with both counts'
  eq "$(_shmutant_count_diff $'a\t1' $'c\t1\na\t2')" 'unit [c] ran 1 assertion(s) here and is absent from the unselected run; 1 more unit(s) differ' 'a unit the reference lacks, and how many more differ'
  eq "$(_shmutant_count_diff $'a\t1' $'A\t1')" 'unit [A] ran 1 assertion(s) here and is absent from the unselected run' 'units are compared byte for byte'
}

t_counts_need_their_end_marker() {
  # the collector takes a baseline's counts as whole only up to the worker's end marker: a worker
  # whose writes failed partway would otherwise have the pool compare the units that arrived
  local fd
  # shellcheck disable=SC2034
  declare -gA SHMUTANT_VERDICT_R=() SHMUTANT_DIR_IDS=() SHMUTANT_RES_VERDICT=() SHMUTANT_RES_US=() \
    SHMUTANT_RES_STATUS=() SHMUTANT_RES_CLONE=() SHMUTANT_RES_COUNTS=() SHMUTANT_RES_COUNTS_BAD=()
  mkdir -p "$T/base-0" "$T/mut-0"
  SHMUTANT_DIR_IDS[base-0]="$(_shmutant_dir_id "$T/base-0")"; SHMUTANT_DIR_IDS[mut-0]="$(_shmutant_dir_id "$T/mut-0")"
  channel() { local k="$1"; shift; printf '%s\n' "$@" > "$T/ch"; exec {fd}<"$T/ch"; SHMUTANT_VERDICT_R[$k]="$fd"; }
  # shellcheck disable=SC2034
  SHMUTANT_COUNTS=1
  channel base-0 $'count a\t1' $'count b\t2' 'counts-end 2' 'verdict green 5 0'
  _shmutant_collect "$T/base-0" base-0 0
  eq "${SHMUTANT_RES_COUNTS_BAD[base-0]}" '' 'counts that end with their marker are whole'
  eq "${SHMUTANT_RES_COUNTS[base-0]}" $'a\t1\nb\t2' 'and are kept in order'
  channel base-0 $'count a\t1' 'verdict green 5 0'
  _shmutant_collect "$T/base-0" base-0 0
  has "${SHMUTANT_RES_COUNTS_BAD[base-0]}" 'did not all reach the pool (no end marker sent, 1 received)' 'counts with no end marker are refused'
  channel base-0 $'count a\t1' 'counts-end 2' 'verdict green 5 0'
  _shmutant_collect "$T/base-0" base-0 0
  has "${SHMUTANT_RES_COUNTS_BAD[base-0]}" 'did not all reach the pool (2 sent, 1 received)' 'and fewer lines than the marker names'
  channel base-0 'counts-bad line 3 is not <unit><TAB><digits>' 'counts-end 0' 'verdict green 5 0'
  _shmutant_collect "$T/base-0" base-0 0
  eq "${SHMUTANT_RES_COUNTS_BAD[base-0]}" 'line 3 is not <unit><TAB><digits>' "the worker's own reason is kept"
  channel mut-0 'verdict killed 5 1'
  _shmutant_collect "$T/mut-0" mut-0 0
  eq "${SHMUTANT_RES_COUNTS_BAD[mut-0]}" '' "a row's run needs no counts"
}

t_counts_need_a_unit_and_a_reference() {
  mk_counted_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'add subtracts' '$1 + $2' '$1 - $2' 'add-works'
  shmutant_mut 'even flips' '-eq 0' '-ne 0' 'even-works'
  # a selected run that reports no unit
  TOY_SILENT=1 SHMUTANT_COUNTS=1 pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 1 'a selection that reports nothing fails the pool'
  eq "$(baseline_of add-works) $(baseline_of even-works)" 'incomplete incomplete' 'each such selection is incomplete'
  has "$(baseline_of add-works 7)" 'it reported no unit' 'says why'
  # an unselected run that fails: nothing can be compared, so every selection is incomplete
  TOY_FULL_RED=1 SHMUTANT_COUNTS=1 pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 1 'a red unselected run fails the pool'
  eq "$(baseline_of '')" red 'its baseline record is red'
  eq "$(baseline_of add-works) $(baseline_of even-works)" 'incomplete incomplete' 'and no selection is proven whole'
  has "$(baseline_of add-works 7)" 'the unselected run, the reference, is red' 'says why'
  eq "$(verdict_of 'add subtracts') $(verdict_of 'even flips')" 'baseline baseline' 'every row is scored baseline'
  # an unselected run that is green and reports nothing is no reference either
  TOY_FULL_SILENT=1 SHMUTANT_COUNTS=1 pool lbl "$T/wd" toy_prepare toy_run
  eq "$(baseline_of '')" incomplete 'a green unselected run that counts nothing is incomplete'
  has "$(baseline_of '' 7)" 'cannot be the reference' 'says why'
  eq "$(baseline_of add-works)" incomplete 'and every selection with it'
  has "$(baseline_of add-works 7)" 'the unselected run, the reference, is incomplete' 'naming the reference'
}

t_counts_need_the_baseline() {
  mk_counted_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'add subtracts' '$1 + $2' '$1 - $2' 'add-works'
  SHMUTANT_COUNTS=yes pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 2 'SHMUTANT_COUNTS=yes is refused, not read as 0 or 1'
  has "$ERR" 'SHMUTANT_COUNTS must be 0 or 1' 'names it'
  SHMUTANT_COUNTS='' pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 2 'an empty SHMUTANT_COUNTS is refused, not read as off'
  has "$ERR" 'SHMUTANT_COUNTS must be 0 or 1, got []' 'names it'
  SHMUTANT_COUNTS=1 SHMUTANT_BASELINE=0 pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 2 'the counts without the baseline are refused'
  has "$ERR" 'SHMUTANT_COUNTS=1 needs the baseline' 'says why'
  # a prepare that turns the baseline off is caught too: settings are checked again after it
  # shellcheck disable=SC2034
  unbaselining_prepare() { toy_prepare "$1"; SHMUTANT_BASELINE=0; }
  SHMUTANT_COUNTS=1 pool lbl "$T/wd" unbaselining_prepare toy_run
  rc_is "$RC" 2 'a prepare that turns the baseline off under the counts is refused'
  has "$ERR" 'needs the baseline' 'says why'
  # and the CLI's flag
  printf 'prepare() { shmutant_copy_tree %q "$1"; }\nrun() { bash "$1/test.sh"; }\nshmutant_target lib.sh\nshmutant_mut a '"'"'$1 + $2'"'"' '"'"'$1 - $2'"'"' add-works\n' "$TOY" > "$T/plan.sh"
  SHMUTANT_COUNTS=1 bash "$SHMUTANT" run "$T/plan.sh" --no-baseline > /dev/null 2>"$T/cli-err"; rc_is $? 2 'the CLI refuses --no-baseline under the counts'
  has "$(cat "$T/cli-err")" 'needs the baseline' 'says why'
  # a descriptor variable the caller made readonly: the pool sets it for every run, so refused
  ( readonly SHMUTANT_COUNTS_FD=9; SHMUTANT_COUNTS=1 shmutant_pool lbl "$T/wd-ro" toy_prepare toy_run > /dev/null 2>"$T/e-ro"; echo "pool=$?" > "$T/o-ro" )
  eq "$(cat "$T/o-ro" 2>/dev/null)" 'pool=2' 'a readonly SHMUTANT_COUNTS_FD is refused (2), and the shell survives'
  has "$(cat "$T/e-ro")" "made 'SHMUTANT_COUNTS_FD' readonly" 'says why'
}

t_verdict_timeout() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'hangs' '$1 + $2' '$1 - $2' 'add-works'
  # The run's process sleeps long and is recorded: the check waits on it rather than on a fixed window,
  # since the freeze and kill take longer on a loaded host, and a survivor is one still there after.
  slow_run() { bash -c 'sleep 30; touch "$1/finished"' _ "$T" & note_started "$T/slow.id"; wait "$!"; }
  SHMUTANT_BASELINE=0 SHMUTANT_TIMEOUT=1 pool lbl "$T/wd" toy_prepare slow_run
  rc_is "$RC" 1 'a timeout fails the pool'
  eq "$(verdict_of 'hangs')" timeout 'verdict is timeout'
  has "$ERR" 'within 1s' 'reports the bound'
  if [ -s "$T/slow.id" ]; then run_gone "$T/slow.id" 'the process of a run, after its timeout'
  else fail_ 'fixture: the run never recorded its process'; fi
  [ -e "$T/finished" ] && fail_ 'the run outlived its timeout — the process tree was not killed'
  # what was still there at the deadline is listed on stderr, so a hang can be diagnosed
  has "$ERR" 'still running at the deadline' 'the deadline listing is printed'
  has "$ERR" 'sleep' 'and names what was running'
}

t_verdict_timeout_kills_a_term_ignoring_descendant() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'hangs' '$1 + $2' '$1 - $2' 'add-works'
  # The descendant sleeps long: the check waits on its record rather than on a fixed window, as in
  # t_verdict_timeout. One left frozen still runs, and fails the wait as one left alive does.
  # It ignores HUP as well as TERM: the kernel hangs up and continues a process group orphaned
  # while its members are stopped, which would end it whatever the harness had sent it. Only KILL
  # may end it (D22).
  stubborn_run() { bash -c 'trap "" TERM HUP; : > "$1/ignoring"; sleep 30; touch "$1/finished"' _ "$T" & note_started "$T/stubborn.id"; wait "$!"; }
  SHMUTANT_BASELINE=0 SHMUTANT_TIMEOUT=1 pool lbl "$T/wd" toy_prepare stubborn_run
  eq "$(verdict_of 'hangs')" timeout 'verdict is timeout'
  if [ -s "$T/stubborn.id" ]; then run_gone "$T/stubborn.id" 'a descendant that ignores TERM, after the timeout'
  else fail_ 'fixture: the run never recorded its descendant'; fi
  [ -e "$T/finished" ] && fail_ 'a descendant that ignores TERM outlived the timeout — the watchdog never reached KILL'
  # written once its trap is set: one ended before that never ignored TERM, and tested nothing
  [ -e "$T/ignoring" ] || fail_ 'fixture: the descendant was ended before it set its TERM trap'
}

t_verdict_timeout_kills_an_escaped_process_group() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'hangs' '$1 + $2' '$1 - $2' 'add-works'
  # The escapee sleeps long and is recorded: the check waits on it rather than on a fixed window,
  # since the freeze and kill take longer on a loaded host, and a survivor is one still there after.
  escaping_run() { set -m; bash -c 'sleep 30; touch "$1/finished"' _ "$T" & note_started "$T/escaped.id"; wait; }
  SHMUTANT_BASELINE=0 SHMUTANT_TIMEOUT=1 pool lbl "$T/wd" toy_prepare escaping_run
  eq "$(verdict_of 'hangs')" timeout 'verdict is timeout'
  if [ -s "$T/escaped.id" ]; then run_gone "$T/escaped.id" 'a descendant in its own process group, after the timeout'
  else fail_ 'fixture: the run never recorded its descendant in a group of its own'; fi
  [ -e "$T/finished" ] && fail_ 'a descendant in its own process group outlived the timeout'
  ( sleep 30 & sleep 30 & wait ) & local p=$!
  wait_descendants "$p" 2 || fail_ 'fixture: the subshell never started both its children'
  eq "$(_shmutant_descendants "$p" | wc -l | tr -d ' ')" 2 'the descendant walk finds both children'
  # the children with it: a signal to the subshell alone would leave both sleeps running
  _shmutant_kill_tree KILL "$p" "$p:"; wait "$p" 2>/dev/null
}

t_verdict_timeout_kills_a_reparented_term_ignoring_descendant() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'hangs' '$1 + $2' '$1 - $2' 'add-works'
  # own process group AND ignores TERM: the leader dies to TERM, this one is reparented, and only
  # the pid set captured before TERM can still name it for KILL.
  # Two of them: with one, even an unsplit pid list is still one valid pid. They sleep long and
  # write their pids: the check waits on the pids rather than on a fixed window, since the
  # freeze and kill take longer on a loaded host, and a survivor is one still there after that.
  stubborn_escaping_run() { set -m; bash -c 'trap "" TERM; sleep 20; touch "$1/finished"' _ "$T" & echo $! > "$T/p1"; bash -c 'trap "" TERM; sleep 20; touch "$1/finished2"' _ "$T" & echo $! > "$T/p2"; wait; }
  gone_or_fail() {
    local i=0 p1 p2; p1="$(cat "$T/p1" 2>/dev/null)"; p2="$(cat "$T/p2" 2>/dev/null)"
    [ -n "$p1" ] && [ -n "$p2" ] || { fail_ "fixture: the run did not record its descendants ($1)"; return; }
    while { kill -0 "$p1" 2>/dev/null || kill -0 "$p2" 2>/dev/null; } && [ "$i" -lt 150 ]; do i=$((i + 1)); sleep 0.1; done
    if kill -0 "$p1" 2>/dev/null || kill -0 "$p2" 2>/dev/null; then kill -KILL "$p1" "$p2" 2>/dev/null; fail_ "$1"; fi
    [ -e "$T/finished" ] || [ -e "$T/finished2" ] && fail_ "$1 (a descendant ran to its end)"
    rm -f "$T/finished" "$T/finished2" "$T/p1" "$T/p2"
  }
  SHMUTANT_BASELINE=0 SHMUTANT_TIMEOUT=1 pool lbl "$T/wd" toy_prepare stubborn_escaping_run
  eq "$(verdict_of 'hangs')" timeout 'verdict is timeout'
  gone_or_fail 'a reparented TERM-ignoring descendant outlived the KILL escalation'
  ( IFS=''; SHMUTANT_BASELINE=0 SHMUTANT_TIMEOUT=1 shmutant_pool lbl "$T/wd2" toy_prepare stubborn_escaping_run > /dev/null 2>&1 )
  gone_or_fail 'with the caller IFS empty, the descendant pid list was not split and a descendant survived'
}

t_verdict_timeout_kills_a_descendant_seen_before_it_detached() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'hangs' '$1 + $2' '$1 - $2' 'add-works'
  # The intermediate lives through two watchdog polls then exits, so at the deadline the
  # survivor has ppid 1 and a process group that is not the leader's; only a snapshot taken
  # while it was still attached can name it.
  # The survivor sleeps long and is recorded, from the pid the intermediate wrote: the check waits
  # on it rather than on a fixed window, as in t_verdict_timeout.
  detaching_run() { set -m; bash -c 'bash -c "sleep 30; touch \"\$1/finished\"" _ "$1" & echo "$!" > "$1/detached.pid"; sleep 1.3' _ "$T" & note_written "$T/detached.id" "$T/detached.pid"; sleep 4; }
  SHMUTANT_BASELINE=0 SHMUTANT_TIMEOUT=2 pool lbl "$T/wd" toy_prepare detaching_run
  eq "$(verdict_of 'hangs')" timeout 'verdict is timeout'
  run_gone "$T/detached.id" 'a descendant that detached before the deadline, after the timeout'
  [ -e "$T/finished" ] && fail_ 'a descendant that detached before the deadline outlived the kill'
}

t_settings_take_a_canonical_form() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'crashes' 'is_even() {' 'is_even() { exit 8;' 'even-works'
  SHMUTANT_RED_STATUS=08 pool lbl "$T/wd" toy_prepare toy_run
  eq "$(verdict_of crashes)" aborted 'a red status of 08 is 8'
  has "$ERR" 'exited 8 with no' 'and the explanation compares it as 8, not 08'
  SHMUTANT_JOBS=0002 pool lbl "$T/wd" toy_prepare toy_run
  eq "$(field summary 7)" 2 'the jobs field of the summary is canonical'
}

t_mode_spec_is_immune_to_nocasematch() {
  printf 'x\n' > "$T/f"; chmod 4644 "$T/f"
  ( shopt -s nocasematch; shmutant_mutate "$T/f" x y ); rc_is $? 0 'applies'
  eq "$(ls -l "$T/f" | cut -c1-10)" '-rwSr--r--' 'a set-uid bit without execute stays without execute under a caller'"'"'s nocasematch'
  # the caller's errtrace is not mistaken for errexit and switched to it
  ( shopt -s nocasematch; set -E; shmutant_reset; shmutant_target lib.sh; shmutant_mut 'a' 'a' 'b' 'w'
    mk_toy "$T/toy2"; TOY="$T/toy2"
    shmutant_pool lbl "$T/wd" toy_prepare toy_run > /dev/null 2>&1
    [ -o errexit ] && echo "FAIL: $_unit: a caller with errtrace on came back with errexit on"; exit 0 ) | grep FAIL && _failed=1
  return 0
}

t_library_sources_under_errexit() {
  # a caller with set -e and expand_aliases off (the noninteractive default) must be able to
  # source the library: `shopt -p` returns 1 for an unset option
  bash -c 'set -e; shopt -u expand_aliases; . "$1"; echo sourced' _ "$SHMUTANT" > "$T/out" 2>&1
  has "$(cat "$T/out")" sourced 'the library can be sourced by a caller under set -e'
}

t_library_restores_alias_state_when_refusing_an_old_bash() {
  # the floor refusal path, reached through a copy whose version test always fails
  sed 's/^_shmutant_bash_ok() {$/_shmutant_bash_ok() { return 1; }; _shmutant_bash_ok_never() {/' "$SHMUTANT" > "$T/old.sh"
  bash -c 'shopt -s expand_aliases; . "$1" 2>/dev/null; rc=$?; shopt -q expand_aliases && echo "rc=$rc aliases=on" || echo "rc=$rc aliases=off"' _ "$T/old.sh" > "$T/out" 2>&1
  has "$(cat "$T/out")" 'rc=2 aliases=on' 'an old bash is refused with the caller'"'"'s alias setting put back'
}

t_library_is_immune_to_aliases_at_parse_time() {
  # sourced into a shell whose aliases would otherwise be baked into every function body
  mk_toy "$T/toy"
  # shellcheck disable=SC2262,SC1090
  ( shopt -s expand_aliases; alias cp='cp -i'; alias mkdir='mkdir -v'; alias printf='echo ALIASED'
    . "$SHMUTANT"
    shopt -q expand_aliases || { echo "FAIL: $_unit: the caller's expand_aliases was not put back"; exit 1; }
    shmutant_reset; shmutant_target lib.sh; shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
    prep() { cp -R "$T/toy/." "$1"; }; runit() { bash "$1/test.sh"; }
    SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd" prep runit 2>/dev/null | grep -v '^shmutant	' && { echo "FAIL: $_unit: an aliased utility printed into the verdict stream"; exit 1; }
    exit 0 ) < /dev/null || _failed=1
  # shellcheck disable=SC2262,SC1090
  ( shopt -s expand_aliases; alias shopt='echo ALIASED-SHOPT'; alias printf='echo ALIASED'; alias command='echo ALIASED'
    . "$SHMUTANT"; builtin shopt -q expand_aliases || { echo "FAIL: $_unit: an aliased shopt broke the restoration"; exit 1; }
    shmutant_reset; shmutant_target lib.sh; shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
    prep() { cp -R "$T/toy/." "$1"; }; runit() { bash "$1/test.sh"; }
    SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd-sh" prep runit 2>/dev/null | grep -q '^shmutant	1	row	killed' || { echo "FAIL: $_unit: with shopt aliased, aliases stayed on while the library was parsed and the pool could not run"; exit 1; }
    exit 0 ) < /dev/null || _failed=1
  # shellcheck disable=SC2262,SC1090
  ( shopt -s expand_aliases; alias cp='cp -i'; . "$SHMUTANT"
    printf 'old\n' > "$T/g"; shmutant_mutate "$T/g" old new ) < /dev/null; rc_is $? 0 'a cp -i alias in the caller does not break the rewrite'
}

t_pool_revalidates_settings_after_prepare() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  # shellcheck disable=SC2034
  meddling_prepare() { SHMUTANT_TIMEOUT=bogus; shmutant_copy_tree "$TOY" "$1"; }
  pool lbl "$T/wd" meddling_prepare toy_run
  rc_is "$RC" 2 'a setting prepare invalidated is caught before any worker reads it'
  has "$ERR" 'SHMUTANT_TIMEOUT' 'names the setting'
  unset SHMUTANT_TIMEOUT
  pool lbl "$T/wd" toy_prepare toy_run 0
  rc_is "$RC" 2 'a pool cap of 0 is refused, not replaced by the default'
  pool lbl "$T/wd" toy_prepare toy_run abc
  rc_is "$RC" 2 'a non-numeric pool cap is refused'
  SHMUTANT_RED_PREFIX=$'FAIL:\nx' pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 2 'a red prefix containing a newline is refused'
  has "$ERR" 'newline' 'says why'
}

t_pool_bookkeeping_survives_prepare_assignments() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  # shellcheck disable=SC2034
  clobbering_prepare() { n=0; label=x; wd=/nowhere; run=nothing; pout=/dev/null; cap=abc; SHMUTANT_JOBS=1; shmutant_copy_tree "$TOY" "$1"; }
  pool lbl "$T/wd" clobbering_prepare toy_run
  rc_is "$RC" 0 'a prepare that assigns n, label, wd, run, pout and cap as its own variables does not derail the pool'
  eq "$(verdict_of a)" killed 'the row still ran'
  eq "$(field summary 4)" lbl 'the label is the pool'"'"'s'
  eq "$(field summary 7)" 1 'SHMUTANT_JOBS assigned by prepare is honoured, so jobs is recomputed after it'
  # shellcheck disable=SC2034
  accumulating_prepare() { rc=1; killed=99; shmutant_copy_tree "$TOY" "$1"; }
  pool lbl "$T/wd2" accumulating_prepare toy_run
  rc_is "$RC" 0 'a prepare that assigns rc=1 does not make a fully killed pool return 1'
  eq "$(field summary 6)" 1 'a prepare that assigns killed=99 does not inflate the summary'
  # shellcheck disable=SC2034
  misaligning_prepare() { base_verdict=(green); shmutant_copy_tree "$TOY" "$1"; }
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'red' '$1 + $2' '$1 - $2' 'nobody'
  pool lbl "$T/wd3" misaligning_prepare toy_run
  eq "$(verdict_of red)" baseline 'a prepare that pre-fills the baseline arrays cannot misalign a red baseline with its row'
}

t_pool_validates_boolean_settings() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  SHMUTANT_KEEP=true pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 2 'SHMUTANT_KEEP=true is refused, not read as 0'
  has "$ERR" 'SHMUTANT_KEEP' 'names it'
  SHMUTANT_BASELINE=false pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 2 'SHMUTANT_BASELINE=false is refused, not read as 1'
}

t_verdict_timeout_with_a_leading_zero() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'hangs' '$1 + $2' '$1 - $2' 'add-works'
  # 08: digits only, but not a valid octal constant, which is what bash arithmetic would read.
  slow_run() { bash -c 'sleep 6 & echo "$$" > "$1/run.pid"; wait "$!"; : > "$1/reached"; sleep 30' _ "$T"; }
  # The watchdog reads a frozen clock, so each of its polls counts as its half-second sleep and
  # nothing else: eight seconds is sixteen polls, each reading the clock once after the reading the
  # deadline starts from. Only its own readings are frozen: an identity is the clock less ps's
  # etime where there is no other form, and must keep the real clock. Those reads are counted.
  # How long each poll sleeps is read from the watchdog's own code: no check that reads no clock
  # can tell a 0.4-second sleep from a half-second one under what a poll does besides sleeping.
  # And the run marks six seconds of its own sleep, which no sleep can cut short, as a check that
  # the polls really wait their sleeps out. That first reading waits until the run has launched
  # its sleep, so the deadline starts no earlier than the launch. Six seconds of sleep against at
  # least eight of polls: a sound watchdog fails only if the sleep begins over two seconds late.
  : > "$T/reads"
  OUT="$( eval "_real_now() $(declare -f _shmutant_now | sed 1d)"
    _shmutant_now() {
      local i=0
      [ "${FUNCNAME[1]}" = _shmutant_run_bounded ] || { _real_now; return; }
      [ -s "$T/reads" ] || until [ -e "$T/run.pid" ] || [ "$i" -ge 100 ]; do i=$((i + 1)); command -p sleep 0.1; done
      printf 'read\n' >> "$T/reads"
      printf '%s' 1000000000000000; }
    SHMUTANT_BASELINE=0 SHMUTANT_TIMEOUT=08 shmutant_pool lbl "$T/wd" toy_prepare slow_run 2> "$T/err" )"
  ERR="$(cat "$T/err")"
  eq "$(verdict_of 'hangs')" timeout 'a timeout of 08 is eight seconds, not an octal error that disarms the watchdog'
  eq "$(grep -cx read "$T/reads")" 17 'the deadline is sixteen polls, neither fewer nor more'
  eq "$(declare -f _shmutant_run_bounded | grep -E '(^|[^[:alnum:]_])sleep([^[:alnum:]_]|$)' | sed 's/^[[:space:]]*//' | tr '\n' '|')" 'command -p sleep 0.5 & s=$!;|' 'each poll sleeps half a second, the whole command, and nothing else in the watchdog sleeps'
  [ -e "$T/reached" ] || fail_ 'the deadline came before six seconds of the run'"'"'s own sleep: the polls did not wait their sleeps out'
  has "$ERR" 'within 8s' 'the bound is reported in its canonical form, not as 08'
  local runpid; runpid="$(cat "$T/run.pid" 2>/dev/null)"
  if [ -z "$runpid" ]; then fail_ 'fixture: the run never started'
  else wait_gone "$runpid" || fail_ 'the run outlived the leading-zero timeout'; fi
}

t_run_leftovers_are_killed_after_a_normal_return() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  # returns at once, leaving a helper in its own process group and a plain one in the run's
  # Each helper sleeps long and is recorded, the grandchild from the pid its parent wrote: the check
  # waits on the three rather than on a fixed window, and a survivor is named by its command line.
  leaky_run() {
    set -m; bash -c 'sleep 30; touch "$1/escaped"' _ "$T" & note_started "$T/escaped.id"
    bash -c 'bash -c "sleep 30; touch \"\$1/grandchild\"" _ "$1" & echo "$!" > "$1/grandchild.pid"; wait' _ "$T" & note_written "$T/grandchild.id" "$T/grandchild.pid"
    set +m; bash -c 'sleep 30; touch "$1/grouped"' _ "$T" & note_started "$T/grouped.id"
    bash "$1/test.sh"
  }
  SHMUTANT_BASELINE=0 pool lbl "$T/wd" toy_prepare leaky_run
  eq "$(verdict_of a)" killed 'the verdict is the callback'"'"'s own'
  if cat "$T/escaped.id" "$T/grandchild.id" "$T/grouped.id" > "$T/helpers.ids" 2>/dev/null; then run_gone "$T/helpers.ids" 'a helper the run left behind, after the verdict'
  else fail_ 'fixture: the run did not record all three of its helpers'; fi
  [ -e "$T/grouped" ] && fail_ 'a helper left in the run'"'"'s process group outlived the verdict'
  [ -e "$T/escaped" ] && fail_ 'a helper in its own process group, seen by the watchdog, outlived the verdict'
  [ -e "$T/grandchild" ] && fail_ 'a child of a retained leftover outlived the verdict: retained victims must be searched from too'
}

t_run_cannot_redirect_the_leftover_record() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  printf 'precious\n' > "$T/victim"
  # shellcheck disable=SC2034
  # The helper sleeps long and is recorded: the check waits on it rather than on a fixed window.
  meddling_run() { mark="$T/victim"; left_w=1; set -m; bash -c 'sleep 30; touch "$1/escaped"' _ "$T" & note_started "$T/escaped.id"; set +m; bash "$1/test.sh"; }
  SHMUTANT_BASELINE=0 pool lbl "$T/wd" toy_prepare meddling_run
  eq "$(verdict_of a)" killed 'the verdict is the callback'"'"'s own'
  eq "$(cat "$T/victim")" precious 'a callback assigning mark cannot point the leftover record at a caller file'
  [ -e "$T/victim.left" ] && fail_ 'the leftover record was written beside the caller file'
  run_gone "$T/escaped.id" 'the escaped helper, whose leftover record a callback tried to redirect'
  [ -e "$T/escaped" ] && fail_ 'the escaped helper survived because the leftover record was lost'
}

# shellcheck disable=SC2034
t_freeze_records_only_what_it_stopped() {
  # The listing names a child that has already been replaced by the time of the stop: with the
  # process table stubbed to report a bystander as a descendant, the bystander must be left
  # running and not appear among the frozen.
  sleep 5 & local bystander=$!
  # root's own child is recorded: killing root alone would leave it running past the unit
  ( sleep 5 & echo "$!" > "$T/root-child.pid"; wait; : ) & local root=$!
  local i; for (( i = 0; i < 50; i++ )); do [ -s "$T/root-child.pid" ] && break; sleep 0.1; done
  [ -s "$T/root-child.pid" ] || fail_ 'fixture: the root never recorded its child'
  # the bystander carries a start that is not its own, in either identity form (a tick count,
  # or the start time ps recorded)
  ( _shmutant_descendants_started() { printf '%s %s\n' "$bystander" "not-$(_shmutant_identity "$bystander")"; printf '%s \n' "$root"; }
    local -a frozen=() roots=("$root"); local -A have=()
    local f=0
    _shmutant_freeze_from
    case " ${frozen[*]} " in *" $bystander:"*) echo "FAIL: $_unit: a pid whose process had changed since the listing was recorded as frozen"; f=1 ;; esac
    case " ${frozen[*]} " in *" $root:"*) echo "FAIL: $_unit: a pid listed with no start time was recorded as frozen"; f=1 ;; esac
    [ "${SHMUTANT_FREEZE_UNSETTLED:-0}" = 1 ] || { echo "FAIL: $_unit: an entry with nothing to verify it by did not make the freeze unsettled"; f=1; }
    # the subshell's own findings count: they are this unit's assertions
    exit "$f" ) || _failed=1
  sleep 0.2
  case "$(ps -o stat= -p "$root")" in T*) fail_ 'a pid listed with no start time was left stopped' ;; esac
  sleep 0.2
  case "$(ps -o stat= -p "$bystander")" in T*) fail_ 'the bystander was left stopped' ;; esac
  kill -0 "$bystander" 2>/dev/null; rc_is $? 0 'the bystander is still there'
  # KILL: a bystander a defect left stopped would never see a TERM, and the wait would hang
  local child; child="$(cat "$T/root-child.pid" 2>/dev/null)"
  kill -KILL "$bystander" "$root" ${child:+"$child"} 2>/dev/null; wait "$bystander" "$root" 2>/dev/null
  [ -z "$child" ] || wait_gone "$child"
}

# shellcheck disable=SC2034
t_freeze_that_never_settles_is_reported() {
  # A freeze whose every pass finds a process it has not seen reaches its bound and records it,
  # and the run is then scored unsettled rather than trusted. Driven with fabricated pids and
  # stubbed helpers: no real process is spawned, stopped or killed, so nothing the freeze does
  # can escape to the suite runner (this unit runs nested inside a pool during self-mutation).
  ( echo 0 > "$T/fc"
    # Each pass reports a fresh pid the freeze has not seen, and the frozen-set check accepts it,
    # so the loop keeps finding new work until the 32-pass bound. The counter is a file: the
    # stub is called from a process substitution, where a variable would not persist.
    _shmutant_descendants_started() { [ "$1" = 2000000000 ] || return 0; local n; n=$(($(cat "$T/fc") + 1)); echo "$n" > "$T/fc"; printf '%s %s\n' "$((2000000000 + n))" "$n"; }
    _shmutant_frozen_only() { SHMUTANT_FROZEN_NOW=("${1%% *}"); }
    declare -a frozen=() roots=(2000000000); declare -A have=()
    SHMUTANT_FREEZE_UNSETTLED=0
    _shmutant_freeze_from
    [ "$SHMUTANT_FREEZE_UNSETTLED" = 1 ] || { echo "FAIL: $_unit: a freeze that found new work on every pass ended as if settled"; exit 1; }
    exec {u}>|"$T/unsettled"; SHMUTANT_UNSETTLED_FD="$u"
    _shmutant_kill_tree_twice 2000000000
    grep -qx unsettled "$T/unsettled" || { echo "FAIL: $_unit: the unsettled freeze was not reported on the descriptor the runner named"; exit 1; }
    exit 0 ) || _failed=1
  # The pool turns an unsettled run into an `unsettled` verdict. Driven through a stubbed
  # runner, so no real freeze kill runs here either.
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  ( _shmutant_run_bounded() { SHMUTANT_RUN_STATUS=0; SHMUTANT_RUN_RED=0; SHMUTANT_RUN_WITNESSED=0; SHMUTANT_RUN_FIRED=0; SHMUTANT_RUN_PUBLISHED=1; SHMUTANT_RUN_UNSETTLED=1; }
    SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd" toy_prepare toy_run > "$T/out" 2> "$T/err" )
  has "$(cat "$T/out")" 'unsettled' 'a run the freeze could not settle is scored unsettled, not the callback status'
}

t_post_run_cleanup_never_signals_a_reaped_root_by_number() {
  # After a normal return the root has been reaped, so its number may already belong to
  # someone else: _shmutant_kill_tree signals a root only through an identity-checked victim,
  # never by bare number. A live process handed in as the root without identity must survive.
  sleep 5 & local bystander=$!
  _shmutant_kill_tree TERM "$bystander"; sleep 0.2
  kill -0 "$bystander" 2>/dev/null; rc_is $? 0 'a root given by number alone is not signalled'
  local id; id="$(_shmutant_identity "$bystander")"
  _shmutant_kill_tree TERM "$bystander" "$bystander:$id"; sleep 0.2
  kill -0 "$bystander" 2>/dev/null; rc_is $? 1 'a root given with a matching identity is'
  wait "$bystander" 2>/dev/null
  ( sleep 0.1 ) & local dead=$!; wait "$dead"
  _shmutant_kill_tree_twice "$dead"; rc_is $? 0 'kill_tree_twice on a reaped root is a quiet no-op'
  sleep 5 & local b2=$!
  local id2; id2="$(_shmutant_identity "$b2")"
  # Every signal it is sent is recorded: a stop let go again at once leaves no state behind to see.
  rm -f "$T/b2.signals"
  ( kill() { [ "${1:-}" = -0 ] || case " $* " in *" $b2 "*) printf '%s\n' "$*" >> "$T/b2.signals" ;; esac; builtin kill "$@"; }
    _shmutant_kill_tree_twice "$b2:not-$id2" ); sleep 0.2
  kill -0 "$b2" 2>/dev/null; rc_is $? 0 'a root whose given identity does not match is neither stopped nor killed'
  case "$(ps -o stat= -p "$b2")" in T*) fail_ 'the mismatched root was left stopped' ;; esac
  [ ! -s "$T/b2.signals" ] || fail_ "a root whose given identity does not match was signalled, if only stopped and let go: [$(tr '\n' ';' < "$T/b2.signals")]"
  kill "$b2" 2>/dev/null; wait "$b2" 2>/dev/null
  # a rejected root's current children are not searched from either
  ( sleep 30; : ) & local b3=$!
  wait_descendants "$b3" 1 || { fail_ 'fixture: the root has no child to protect'; _shmutant_kill_tree KILL "$b3" "$b3:"; wait "$b3" 2>/dev/null; return; }
  local kid; kid="$(_shmutant_descendants "$b3" | head -n 1)"
  [ -n "$kid" ] || fail_ 'fixture: the root has no child to protect'
  _shmutant_kill_tree_twice "$b3:not-$(_shmutant_identity "$b3")"; sleep 0.2
  kill -0 "$kid" 2>/dev/null; rc_is $? 0 'the children of a root whose identity does not match are left alone'
  kill "$b3" "$kid" 2>/dev/null; wait "$b3" 2>/dev/null
  # a bare pid is stopped and killed even when ps cannot identify it
  sleep 5 & local b4=$!
  ( _shmutant_identity() { return 1; }; _shmutant_snapshot() { :; }; _shmutant_descendants() { :; }; _shmutant_kill_tree_twice "$b4" ); sleep 0.2
  kill -0 "$b4" 2>/dev/null; rc_is $? 1 'a bare live root is killed even when no identity can be read'
  wait "$b4" 2>/dev/null
}

t_stream_descriptor_survives_a_callback_swapping_the_path() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  printf 'precious\n' > "$T/victim"
  swapping_run() { rm -f "$T/stream"; ln -s "$T/victim" "$T/stream"; bash "$1/test.sh"; }
  ( SHMUTANT_STREAM="$T/stream" shmutant_pool lbl "$T/wd" toy_prepare swapping_run > /dev/null 2>"$T/e" ); rc_is $? 2 'a stream path a callback replaced is a harness error: the records went where nobody can read them'
  has "$(cat "$T/e")" 'no longer names the file' 'says so'
  eq "$(cat "$T/victim")" precious 'records never follow a symlink a callback put at the stream path'
  removing_run() { rm -f "$T/stream2"; bash "$1/test.sh"; }
  ( SHMUTANT_STREAM="$T/stream2" shmutant_pool lbl "$T/wd2" toy_prepare removing_run > /dev/null 2>"$T/e" ); rc_is $? 2 'a stream a callback removed is a harness error'
  has "$(cat "$T/e")" 'no longer names the file' 'says so'
  keeping_run() { bash "$1/test.sh"; }
  ( SHMUTANT_STREAM="$T/stream3" shmutant_pool lbl "$T/wd3" toy_prepare keeping_run > /dev/null 2>"$T/e" ); rc_is $? 0 'an untouched stream is fine'
  has "$(cat "$T/stream3")" 'killed' 'and carries the records'
  has "$(cat "$T/e")" 'killed on their own witness' 'opening the stream did not swallow the pool'"'"'s own stderr'
}

t_prepare_cannot_redirect_its_own_capture() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  # prepare turns every capture-shaped name in the workdir into a FIFO: reading the root by
  # path afterwards would block forever, before any per-run bound exists
  fifo_prepare() { toy_prepare "$1"; local f; for f in "$1"/../.prepare.*; do [ -e "$f" ] && rm -f "$f" && mkfifo "$f"; done; mkfifo "$1/../.prepare.planted"; }
  # A blocked pool is ended as a whole process group: its blocked reader must not be left in the
  # suite's own group for the sweep to freeze and kill there (D7).
  set -m; ( SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd" fifo_prepare toy_run > "$T/out" 2>&1; touch "$T/pool-done" ) &
  local bg=$! i=0; set +m
  until [ -e "$T/pool-done" ]; do i=$((i + 1)); [ "$i" -lt 100 ] || break; sleep 0.1; done
  if [ ! -e "$T/pool-done" ]; then kill -KILL -- -"$bg" 2>/dev/null; wait "$bg" 2>/dev/null; fail_ 'the pool blocked reading a capture prepare had replaced with a FIFO'; return; fi
  wait "$bg" 2>/dev/null
  has "$(cat "$T/out")" 'killed' 'the pool ran to its verdict'
}

t_pool_removes_a_read_only_pristine_root() {
  mk_toy "$T/toy"; TOY="$T/toy"; chmod 555 "$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  pool lbl "$T/wd" toy_prepare toy_run
  chmod 755 "$T/toy"
  rc_is "$RC" 0 'a target inside a read-only directory is still rewritten, and killed'
  [ -e "$T/wd/pristine" ] && fail_ 'a pristine tree whose preserved root is read-only was not removed'
  mkdir -p "$T/rod"; printf 'x=1\n' > "$T/rod/f"; chmod 555 "$T/rod"
  shmutant_mutate "$T/rod/f" 'x=1' 'x=2'; rc_is $? 0 'mutate loosens a read-only directory for the rewrite'
  eq "$(cat "$T/rod/f")" 'x=2' 'rewritten'
  eq "$(ls -ld "$T/rod" | cut -c1-10)" 'dr-xr-xr-x' 'and puts the directory mode back'
  chmod 755 "$T/rod"
  [ -e "$T/wd/mut-0/tree" ] && fail_ 'a clone whose root is read-only was not removed'
  mkdir -p "$T/deep/a/b"; : > "$T/deep/a/b/f"; chmod 000 "$T/deep/a"
  _shmutant_remove "$T/deep"; rc_is $? 0 'a mode-000 directory left inside a tree of ours does not block its removal'
}

t_pool_failure_after_prepare_removes_pristine() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target absent.sh; shmutant_mut 'r' 'a' 'b' 'add-works'
  pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 2 'a missing target after prepare is a harness error'
  [ -e "$T/wd/pristine" ] && fail_ 'the prepared tree was left behind by a validation failure'
  SHMUTANT_KEEP=1 pool lbl "$T/wd2" toy_prepare toy_run
  [ -d "$T/wd2/pristine" ] || fail_ 'with SHMUTANT_KEEP=1 the prepared tree is kept even on a validation failure'
}

t_run_cannot_lose_the_leftover_record_by_locking_its_dir() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  # leaves an escaped helper, then makes its worker directory unwritable before returning. Each
  # helper below sleeps long and is recorded in the unit's directory, outside the one a callback
  # locks: the checks wait on the records rather than on a fixed window.
  locking_run() { set -m; bash -c 'sleep 30; touch "$1/escaped"' _ "$T" & note_started "$T/escaped.id"; set +m; local rc; bash "$1/test.sh"; rc=$?; chmod 555 "$1/.."; return "$rc"; }
  SHMUTANT_BASELINE=0 SHMUTANT_TIMEOUT=0 pool lbl "$T/wd" toy_prepare locking_run
  chmod 755 "$T/wd/mut-0" 2>/dev/null
  eq "$(verdict_of a)" killed 'the verdict is the callback'"'"'s own'
  run_gone "$T/escaped.id" 'the helper of a run that locked its worker directory'
  [ -e "$T/escaped" ] && fail_ 'the leftover record was lost to a locked directory and the helper survived'
  untrapping_run() { trap - EXIT; set -m; bash -c 'sleep 30; touch "$1/escaped2"' _ "$T" & note_started "$T/escaped2.id"; set +m; bash "$1/test.sh"; }
  SHMUTANT_BASELINE=0 SHMUTANT_TIMEOUT=0 pool lbl "$T/wd2" toy_prepare untrapping_run
  run_gone "$T/escaped2.id" 'the helper of a run that dropped the EXIT trap'
  [ -e "$T/escaped2" ] && fail_ 'a callback that dropped the EXIT trap escaped the snapshot taken on return'
  exiting_run() { trap - EXIT; set -m; bash -c 'sleep 30; touch "$1/escaped3"' _ "$T" & note_started "$T/escaped3.id"; set +m; exit 0; }
  SHMUTANT_BASELINE=0 SHMUTANT_TIMEOUT=0 pool lbl "$T/wd3" toy_prepare exiting_run
  run_gone "$T/escaped3.id" 'the helper of a run that dropped the EXIT trap and left by exit'
  [ -e "$T/escaped3" ] && fail_ 'a callback that dropped the EXIT trap and left by exit escaped the snapshot'
}

# The helper sleeps long and is recorded: its unit waits on it rather than on a fixed window.
leaky_c() { set -m; bash -c 'sleep 30; touch "$1/escaped-c"' _ "$T" & note_started "$T/escaped-c.id"; set +m; bash "$1/test.sh"; }

t_run_cannot_forge_its_output_or_the_marker() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  printf 'precious\n' > "$T/victim"
  # replaces its captured output with a file that claims the witness, then exits with a status
  # that is neither green nor red
  forging_run() { rm -f "$1/../output"; printf 'FAIL: add-works: forged\n' > "$1/../output"; exit 1; }
  SHMUTANT_BASELINE=0 pool lbl "$T/wd" toy_prepare forging_run
  eq "$(verdict_of a)" aborted 'the verdict is scored from the output the harness captured (empty: exit 1 with no red line is aborted), not a file the callback put in its place'
  linking_output_run() { rm -f "$1/../output"; ln -s "$T/victim" "$1/../output"; echo "FAIL: add-works: real"; exit 1; }
  SHMUTANT_BASELINE=0 pool lbl "$T/wd2" toy_prepare linking_output_run
  eq "$(cat "$T/victim")" precious 'a symlink the callback put at output is never written through'
  ( set -C; SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd3" toy_prepare toy_run > "$T/o" 2>/dev/null ); rc_is $? 0 'the channels open under a caller noclobber'
  has "$(cat "$T/o")" $'\tkilled\t' 'and the row is scored'
  ( set -C; SHMUTANT_BASELINE=0 SHMUTANT_TIMEOUT=0 shmutant_pool lbl "$T/wd4" toy_prepare leaky_c > /dev/null 2>&1 )
  run_gone "$T/escaped-c.id" 'the escaped helper of a run under noclobber'
  [ -e "$T/escaped-c" ] && fail_ 'under noclobber the leftover record was not opened and an escaped helper survived'
}

t_pool_never_trusts_a_verdict_from_a_replaced_directory() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  # a run that is a survivor, but plants a killed verdict in a fresh directory of the same name
  planting_run() { local d; d="$(cd "$1/.." && pwd -P)"; mv "$d" "$d.moved" && mkdir -p "$d" && printf 'killed\n1\n1\n' > "$d/verdict"; exit 0; }
  SHMUTANT_BASELINE=0 pool lbl "$T/wd" toy_prepare planting_run
  rc_is "$RC" 2 'a planted verdict in a replacement directory is a harness error, never a pass'
  eq "$(verdict_of a)" lost 'the verdict comes from the channel, not the planted file: lost'
  has "$ERR" 'no longer the directory' 'the replaced directory is named'
  rm -rf "$T/wd/mut-0"; mv "$T/wd/mut-0.moved" "$T/wd/mut-0" 2>/dev/null
}

t_run_errexit_failure_still_snapshots_leftovers() {
  mk_toy "$T/toy"
  # In a fresh process: this suite runs each unit on the left of ||, where bash ignores errexit.
  # The helper sleeps long and is recorded, by the suite's recorders handed to the fresh process as
  # their text: the check waits on the record rather than on a fixed window.
  export TOY="$T/toy" T
  bash -c '
    . "$1"; eval "$2"
    toy_prepare() { shmutant_copy_tree "$TOY" "$1"; }
    strict_leaky_run() { set -e; set -m; bash -c "sleep 30; touch \"\$1/escaped\"" _ "$T" & note_started "$T/escaped.id"; set +m; false; echo "FAIL: add-works: unreachable"; }
    shmutant_target lib.sh
    shmutant_mut a "\$1 + \$2" "\$1 - \$2" add-works
    SHMUTANT_BASELINE=0 SHMUTANT_TIMEOUT=0 shmutant_pool lbl "$T/wd" toy_prepare strict_leaky_run 2>/dev/null' _ "$SHMUTANT" "$(declare -f note_started note_pid)" > "$T/o"
  eq "$(awk -F'\t' '$3 == "row" { print $4 }' "$T/o")" aborted 'the callback'"'"'s own errexit ended the run: aborted'
  run_gone "$T/escaped.id" 'the helper of a callback that errexit-failed'
  [ -e "$T/escaped" ] && fail_ 'a helper left by a callback that errexit-failed outlived the verdict: the snapshot did not run'
}

t_worker_cleanup_refuses_a_swapped_directory() {
  mk_toy "$T/toy"; TOY="$T/toy"
  # A directory identity carries its resolved physical path, not the inode alone: an inode is
  # unique only within a filesystem, so a same-inode directory across a swapped mount would
  # otherwise pass. (A cross-mount swap is impractical to stage in a unit; the path component
  # that closes it is asserted directly.)
  mkdir -p "$T/idd"
  case "$(_shmutant_dir_id "$T/idd")" in */*) ;; *) fail_ 'a directory identity does not carry its physical path' ;; esac
  eq "$(_shmutant_dir_id "$T/idd")" "$(command -p ls -di -- "$T/idd" | awk '{print $1}'):$(cd "$T/idd" && pwd -P)" 'the identity is inode and physical path'
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  mkdir -p "$T/victim/tree" "$T/victim/output"; printf 'precious\n' > "$T/victim/tree/keep"; printf 'mine\n' > "$T/victim/output/keep"
  # renames its worker directory away and leaves a symlink to a caller tree in its place
  swapping_run() { local d; d="$(cd "$1/.." && pwd -P)"; bash "$1/test.sh"; local rc=$?; mv "$d" "$d.moved" && ln -s "$T/victim" "$d"; return "$rc"; }
  SHMUTANT_BASELINE=0 pool lbl "$T/wd" toy_prepare swapping_run
  [ -f "$T/victim/tree/keep" ] || fail_ 'cleanup followed the swapped worker directory into a caller tree'
  has "$ERR" 'no longer the worker directory' 'the swap is reported'
  [ -e "$T/victim/verdict" ] && fail_ 'the verdict was written through the swapped directory'
  [ -f "$T/victim/output/keep" ] || fail_ 'publishing the capture removed a directory named output in the caller tree behind the swap'
  eq "$(verdict_of a)" lost 'no verdict is written beneath a swapped directory'
  rm -f "$T/wd/mut-0"; mv "$T/wd/mut-0.moved" "$T/wd/mut-0" 2>/dev/null
  # a plain directory in place of the worker directory, not a symlink
  replacing_run() { local d; d="$(cd "$1/.." && pwd -P)"; bash "$1/test.sh"; local rc=$?; mv "$d" "$d.moved" && mkdir -p "$d/tree" && printf 'fake\n' > "$d/tree/keep"; return "$rc"; }
  SHMUTANT_BASELINE=0 pool lbl "$T/wd2" toy_prepare replacing_run
  [ -f "$T/wd2/mut-0/tree/keep" ] || fail_ 'cleanup removed beneath a fresh directory that merely has the worker directory'"'"'s name'
  has "$ERR" 'no longer the worker directory' 'the replacement is detected by inode'
  rm -rf "$T/wd2/mut-0"; mv "$T/wd2/mut-0.moved" "$T/wd2/mut-0" 2>/dev/null
}

# shellcheck disable=SC2034
t_sibling_cannot_plant_in_another_workers_directory() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  # Planted in a worker's directory before its worker starts, as a concurrent sibling could:
  # `tree` a symlink to another tree, `output` a symlink to a victim. The clone must not be
  # copied into the link's target, and the capture must not be written through the link.
  mkdir -p "$T/wd"; toy_prepare "$T/wd/pristine"
  mkdir -p "$T/wd/mut-0" "$T/other"; printf 'precious\n' > "$T/victim"
  ln -s "$T/other" "$T/wd/mut-0/tree"; ln -s "$T/victim" "$T/wd/mut-0/output"
  declare -gA SHMUTANT_DIR_IDS=() SHMUTANT_VERDICT_W=() SHMUTANT_VERDICT_R=() SHMUTANT_RES_VERDICT=() SHMUTANT_RES_US=() SHMUTANT_RES_STATUS=()
  SHMUTANT_DIR_IDS[mut-0]="$(_shmutant_dir_id "$T/wd/mut-0")"; SHMUTANT_PRISTINE_ID="$(_shmutant_dir_id "$T/wd/pristine")"
  # the pool's record of the prepared tree, which the worker checks before cloning
  _shmutant_stat_style; SHMUTANT_PRISTINE_STATE="$(_shmutant_pristine_state "$T/wd/pristine")"
  SHMUTANT_ROWS_SEL=(add-works)
  _shmutant_open_channel "$T/wd" mut-0 || fail_ 'fixture: no channel'
  ( SHMUTANT_TIMEOUT=0 _shmutant_worker mut 0 "$T/wd" toy_run "" )
  SHMUTANT_CLEANUP_FAILED=0; _shmutant_collect "$T/wd/mut-0" mut-0 0 2>/dev/null
  eq "$SHMUTANT_V_VERDICT" unprepared 'a planted link at tree is not cloned into'
  eq "$(n_found "$T/other" -mindepth 1)" 0 'nothing was copied into the link'"'"'s target'
  rm -f "$T/wd/mut-0/tree"
  _shmutant_open_channel "$T/wd" mut-0 || fail_ 'fixture: no channel'
  ( SHMUTANT_TIMEOUT=0 _shmutant_worker mut 0 "$T/wd" toy_run "" )
  _shmutant_collect "$T/wd/mut-0" mut-0 0 2>/dev/null
  eq "$SHMUTANT_V_VERDICT" killed 'the row is scored on its own run'
  eq "$(cat "$T/victim")" precious 'a link planted at output was not written through'
  [ -L "$T/wd/mut-0/output" ] && fail_ 'the capture was not renamed over the planted link'
  has "$(cat "$T/wd/mut-0/output")" 'FAIL: add-works' 'and the capture is the run'"'"'s own output'
}

t_worker_verdict_cannot_be_forged_through_a_link() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  printf 'precious\n' > "$T/victim"
  linking_run() { ln -sf "$T/victim" "$1/../verdict"; bash "$1/test.sh"; }
  SHMUTANT_BASELINE=0 pool lbl "$T/wd" toy_prepare linking_run
  eq "$(verdict_of a)" killed 'the verdict is still read correctly'
  eq "$(cat "$T/victim")" precious 'a symlink the callback planted at verdict is never written through: the verdict travels on a channel'
}

t_pool_interrupted_kills_its_workers() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  # Each run's command sleeps long and writes its own pid once it runs (the second once its trap is
  # set), which this shell records before the interrupt, reading the identity itself: the pool of the
  # third case reads none. The checks wait on the records rather than on a fixed window.
  unbounded_run() { bash -c 'echo "$$" > "$1/worker.pid"; sleep 30; touch "$1/finished"' _ "$T"; }
  ( SHMUTANT_BASELINE=0 SHMUTANT_TIMEOUT=0 shmutant_pool lbl "$T/wd" toy_prepare unbounded_run > /dev/null 2>&1 ) & local pp=$!
  note_written "$T/worker.id" "$T/worker.pid" || fail_ 'the run never started'
  kill -TERM "$pp"; wait "$pp" 2>/dev/null
  run_gone "$T/worker.id" 'a worker of the pool that was interrupted with TERM'
  [ -e "$T/finished" ] && fail_ 'a worker outlived the pool that was interrupted with TERM'
  stubborn_run() { set -m; bash -c 'trap "" TERM; echo "$$" > "$1/stubborn.pid"; sleep 30; touch "$1/stubborn"' _ "$T" & wait; }
  ( SHMUTANT_BASELINE=0 SHMUTANT_TIMEOUT=0 shmutant_pool lbl "$T/wd2" toy_prepare stubborn_run > /dev/null 2>&1 ) & pp=$!
  note_written "$T/stubborn.id" "$T/stubborn.pid" || fail_ 'the stubborn run never started'
  kill -TERM "$pp"; wait "$pp" 2>/dev/null
  run_gone "$T/stubborn.id" 'a TERM-ignoring escaped descendant of the interrupted pool'
  [ -e "$T/stubborn" ] && fail_ 'a TERM-ignoring escaped descendant outlived the interrupted pool: the TERM victims were not retained for KILL'
  # with nothing readable from the process table, the run's group is still ended by number,
  # through the group and holder the runner reported on its channel
  plain_run() { bash -c 'echo "$$" > "$1/plain.pid"; sleep 30; touch "$1/finished3"' _ "$T"; }
  ( _shmutant_identity() { return 1; }; _shmutant_identity_table() { SHMUTANT_START=(); }; _shmutant_descendants() { :; }; _shmutant_descendants_started() { :; }
    SHMUTANT_BASELINE=0 SHMUTANT_TIMEOUT=0 shmutant_pool lbl "$T/wd3" toy_prepare plain_run > /dev/null 2>&1 ) & pp=$!
  note_written "$T/plain.id" "$T/plain.pid" || fail_ 'the no-ps run never started'
  kill -TERM "$pp"; wait "$pp" 2>/dev/null
  run_gone "$T/plain.id" 'the run of an interrupted pool that could read no process table'
  [ -e "$T/finished3" ] && fail_ 'with no process table, an interrupted run outlived the pool: its group was not ended by number'
}

# shellcheck disable=SC2034
t_abort_during_spawn_is_deferred() {
  ( trap '_shmutant_abort_workers TERM' TERM
    # a caller trap that survives re-delivery, so an early re-raise is a FAIL, not an abort
    SHMUTANT_TRAP_INT=""; SHMUTANT_TRAP_TERM="trap -- 'hit=1' SIGTERM"; hit=0
    sleep 5 & w=$!
    SHMUTANT_ACTIVE=(); SHMUTANT_SPAWNING=1; SHMUTANT_ABORT_PENDING=""
    # the handler runs while a worker is being registered: it must only take note
    _shmutant_abort_workers TERM
    [ "$hit" = 0 ] || { echo "FAIL: $_unit: the signal was re-delivered during spawn"; exit 1; }
    [ "$SHMUTANT_ABORT_PENDING" = TERM ] || { echo "FAIL: $_unit: a signal during spawn was not deferred"; exit 1; }
    kill -0 "$w" 2>/dev/null || { echo "FAIL: $_unit: the handler killed during spawn"; exit 1; }
    SHMUTANT_ACTIVE=("$w"); SHMUTANT_SPAWNING=0
    trap - TERM
    ( _shmutant_abort_workers "$SHMUTANT_ABORT_PENDING" ) 2>/dev/null
    sleep 0.3
    kill -0 "$w" 2>/dev/null && { echo "FAIL: $_unit: the deferred abort did not kill the registered worker"; exit 1; }
    exit 0 ) || _failed=1
}

# shellcheck disable=SC2034
t_run_publishes_its_group_before_the_callback_runs() {
  mkdir -p "$T/d"
  # the callback sees, on its own channel, the group record already written by the runner
  ( exec {vf}>|"$T/chan"; SHMUTANT_VERDICT_FD="$vf"
    cb() { cat "$T/chan" > "$T/seen"; }
    SHMUTANT_TIMEOUT=0 _shmutant_run_bounded "$T/d" cb "$T/d" sel 2>/dev/null )
  has "$(cat "$T/seen")" 'group ' 'the group and holder are on the channel before plan code runs'
}

# shellcheck disable=SC2034
t_run_holder_ends_with_a_killed_runner() {
  mkdir -p "$T/d"
  # The run is killed from outside before its runner can release the holder, as a row timeout or
  # an interrupt one level up does. The holder was reparented at birth, so no walk of the tree
  # reaches it: it must end by itself once nothing of its run is left.
  ( exec {vf}>|"$T/chan"; SHMUTANT_VERDICT_FD="$vf"
    cb() { : > "$T/started"; sleep 30; }
    SHMUTANT_TIMEOUT=0 _shmutant_run_bounded "$T/d" cb "$T/d" sel ) > /dev/null 2>&1 & local outer=$!
  wait_for "$T/started" || { fail_ 'the callback never started'; kill -KILL "$outer" 2>/dev/null; return; }
  local holder
  holder="$(awk '$1 == "group" { print $3; exit }' "$T/chan")"
  if [ -z "$holder" ] || ! kill -0 "$holder" 2>/dev/null; then fail_ 'no live holder was published'; kill -KILL "$outer" 2>/dev/null; return; fi
  # the outer subshell and every descendant, in one kill: the holder is not among them
  _shmutant_kill_tree KILL "$outer" "$outer:"; wait "$outer" 2>/dev/null
  wait_gone "$holder" || { fail_ 'the holder outlived its killed run'; kill -KILL "$holder" 2>/dev/null; }
}

# all_gone <looks> <pid:identity>… — wait until none of <pid:identity>… is still the process recorded,
# looking at most <looks> times a tenth of a second apart: one that has gone, is a zombie, or carries
# another start is not. On expiry STILL holds those that are, and the status is 1.
all_gone() {
  local looks="$1" i p
  local -a remain=()
  shift; STILL=("$@")
  for (( i = 1; ; i++ )); do
    remain=()
    for p in "${STILL[@]}"; do wait_gone "${p%%:*}" "${p#*:}" 1 || remain+=("$p"); done
    STILL=("${remain[@]}")
    [ "${#STILL[@]}" -gt 0 ] || return 0
    [ "$i" -lt "$looks" ] || return 1
    sleep 0.1
  done
}

# all_gone_within <seconds> <pid:identity>… — as all_gone, bounded by elapsed time and not by a
# count of looks: granted only while less than <seconds> have passed, counted one look at a time
# and including the look that finds them all gone (gone, but seen so only at <seconds> or after, is
# refused with STILL empty). A look's share is the time it took, at least the tenth of a second it
# sleeps and at most <seconds>, which already ends the wait: no time a look took is left out. A
# clock set forward can therefore only refuse too soon. One set back still lets the wait end, a
# tenth of a second a look, and is the one thing that can make it grant late.
all_gone_within() {
  local budget=$(( 10#$1 * 1000000 )) elapsed=0 last now d p
  local -a remain=()
  shift; STILL=("$@"); last="$(_shmutant_now)"
  while :; do
    remain=()
    for p in "${STILL[@]}"; do wait_gone "${p%%:*}" "${p#*:}" 1 || remain+=("$p"); done
    STILL=("${remain[@]}")
    now="$(_shmutant_now)"; d=$(( now - last )); last=$now
    [ "$d" -ge 100000 ] || d=100000
    [ "$d" -le "$budget" ] || d=$budget
    elapsed=$(( elapsed + d ))
    if [ "${#STILL[@]}" -eq 0 ]; then [ "$elapsed" -lt "$budget" ]; return; fi
    [ "$elapsed" -lt "$budget" ] || return 1
    sleep 0.1
  done
}

# listed <pid:identity>… — one line naming each of <pid:identity>… as ps shows it now (pid ppid pgid
# stat args), for a failure to print.
listed() {
  command -p ps -o pid= -o ppid= -o pgid= -o stat= -o args= -p "$(IFS=,; printf '%s' "${*%%:*}")" 2>/dev/null | cut -c1-120 | tr '\n' ';'
}

# end_tree <pid> <identity> — end <pid> and everything beneath it, only while it is still the process
# that carried <identity> (a number whose process has ended may be another's by now), then reap it.
# With no identity nothing is signalled, and nothing is waited for.
end_tree() {
  [ -n "$2" ] || return 0
  _shmutant_kill_tree_twice "$1:$2"
  wait "$1" 2>/dev/null
  return 0
}

# stall_ps_reads — in the shell that calls it, put a sleep in the place of every `ps` that the
# caller's function `stalls` picks (given the ps arguments: true for a read that is to stall, and
# the same answer however often it is asked about one read), its pid appended to $T/stalled. Such a
# read's bound, where it has one that _shmutant_ps keeps (a whole number from 1 to 999), is cut to a
# second; one with no bound, or with a value that is none, stays unbounded, and every other read is
# left as it is, bound and all.
stall_ps_reads() {
  eval "$(declare -f _shmutant_ps | sed '1s/^_shmutant_ps /_shmutant_ps_real /')"
  stall_ps_bound_cut
  command() {
    if [ "${1:-}" = -p ] && [ "${2:-}" = ps ] && stalls "${@:3}"; then printf '%s\n' "$BASHPID" >> "$T/stalled"; builtin exec sleep 300; fi
    builtin command "$@"
  }
}

# stall_ps_bound_cut — the _shmutant_ps that stall_ps_reads and stall_ps_quietly put in front of
# _shmutant_ps_real: a read the caller's `stalls` picks that has a bound _shmutant_ps keeps has that
# bound appended to $T/bounds, as the line the read was given, and cut to a second.
stall_ps_bound_cut() {
  _shmutant_ps() {
    case "${SHMUTANT_PS_BOUND:-}" in
      [1-9]|[1-9][0-9]|[1-9][0-9][0-9])
        if stalls "$@"; then printf '%s\n' "$SHMUTANT_PS_BOUND" >> "$T/bounds"; SHMUTANT_PS_BOUND=1 _shmutant_ps_real "$@"; return; fi ;;
    esac
    _shmutant_ps_real "$@"
  }
}

# stall_ps_quietly — stall_ps_reads with no function of a builtin's name, which the pool and the CLI
# refuse (_shmutant_no_shadows): the sleep stands in for the ps inside _shmutant_ps itself. The same
# caller's `stalls`, the same $T/stalled and $T/bounds, the same cut to a second; 1, having said so, when the
# copy of _shmutant_ps could not be made.
stall_ps_quietly() {
  local body
  body="$(declare -f _shmutant_ps | sed '1s/^_shmutant_ps /_shmutant_ps_real /; s/command -p ps "\$@"/_stalling_ps "$@"/')"
  [ "$(grep -c '_stalling_ps "\$@"' <<< "$body")" = 2 ] || { fail_ 'fixture: _shmutant_ps no longer runs ps where stall_ps_quietly looks for it'; return 1; }
  eval "$body"
  _stalling_ps() {
    if stalls "$@"; then
      printf '%s\n' "$BASHPID" >> "$T/stalled"
      printf '%s %s\n' "$BASHPID" "$(command -p ps -o lstart= -p "$BASHPID" 2>/dev/null | command -p awk 'NF { $1 = $1; print; exit }')" >> "$T/stalled-ids"
      builtin exec sleep 300
    fi
    command -p ps "$@"
  }
  stall_ps_bound_cut
}

# bounds_given — the bounds the reads that stalled were given, each once, in order, on one line.
bounds_given() {
  tr '\n' ' ' < "$T/bounds" 2>/dev/null | sed 's/ $//'
}

# stalled_bg_ended <pid> <identity> — a unit's red path, where what it started in the background did
# not finish: end <pid> and everything beneath it while it is still the process that carried
# <identity> (end_tree), then every ps stand-in stall_ps_quietly left, each only while ps still shows
# the lstart recorded for it when it started ($T/stalled-ids). Says so when one is still there.
stalled_bg_ended() {
  local sp id now
  end_tree "$1" "$2"
  while IFS=' ' read -r sp id; do
    case "$sp" in ''|*[!0-9]*) continue ;; esac
    [ -n "$id" ] || continue
    now="$(command -p ps -o lstart= -p "$sp" 2>/dev/null | command -p awk 'NF { $1 = $1; print; exit }')"
    [ "$now" != "$id" ] || kill -KILL "$sp" 2>/dev/null
  done < "$T/stalled-ids"
  stalled_ps_ended 'cleanup'
}

# stalled_ps_ended <label> — every ps that stall_ps_reads put a sleep in the place of has been ended,
# looked for at most 30 times a tenth of a second apart: one is still there while the command at its
# number is that sleep, whole (a number given away since is another command's). Says so for <label>
# when one is, and when none stalled at all. Nothing is signalled.
stalled_ps_ended() {
  local sp i args
  [ -s "$T/stalled" ] || { fail_ "$1: fixture: no read of the process table stalled"; return 0; }
  while IFS= read -r sp; do
    case "$sp" in ''|*[!0-9]*) continue ;; esac
    for (( i = 0; ; i++ )); do
      args="$(command -p ps -o args= -p "$sp" 2>/dev/null)"; args="${args%"${args##*[![:space:]]}"}"
      [ "$args" = 'sleep 300' ] || break
      [ "$i" -lt 30 ] || { fail_ "$1: a ps that stalled was left running (pid $sp)"; break; }
      sleep 0.1
    done
  done < "$T/stalled"
}

# run_started <dir> [<stand-ins> [<timeout>]] — start one run in <dir> with no deadline, or with
# <timeout>, from a shell of its own that first calls <stand-ins> (a function: what it defines, the
# runner and its watchdog inherit), and wait until the callback has started its sleep. Each look the
# watchdog takes for its runner (_shmutant_runner_there) is written, by its status, as a line of
# $T/looks. Sets RUN_OUTER (that shell, the runner's parent) and RUN_OUTER_ID (its start), RUN_RUNNER,
# RUN_GRP, RUN_HOLDER and RUN_KID (the holder and the callback's sleep, each `pid:identity`), and
# RUN_HOLDER_READ (the start of its holder the runner itself recorded, empty where it read none). 1,
# having said so and ended the run, when it did not start whole. A run that returns to that shell
# leaves <dir>/result: one line, `fired=<0|1> unsettled=<0|1> status=<n>`, as the run was scored,
# given that name only once it is written whole.
run_started() {
  local d="$1" standins="${2:-:}" to="${3:-0}" holder="" holderid="" kid
  RUN_OUTER=""; RUN_OUTER_ID=""; RUN_RUNNER=""; RUN_GRP=""; RUN_HOLDER=""; RUN_HOLDER_READ=""; RUN_KID=""
  mkdir -p "$d"; rm -f "$T/started" "$T/kid" "$T/looks" "$d/result" "$d/result.part"
  ( exec {vf}>|"$d/chan"; SHMUTANT_VERDICT_FD="$vf"
    eval "$(declare -f _shmutant_runner_there | sed '1s/^_shmutant_runner_there /_runner_there_real /')"
    _shmutant_runner_there() { local r=0; _runner_there_real || r=$?; printf '%s\n' "$r" >> "$T/looks"; return "$r"; }
    "$standins"
    cb() { sleep 300 & printf '%s\n' "$!" > "$T/kid"; : > "$T/started"; wait; }
    SHMUTANT_TIMEOUT="$to" _shmutant_run_bounded "$d" cb "$d" sel
    printf 'fired=%s unsettled=%s status=%s\n' "$SHMUTANT_RUN_FIRED" "$SHMUTANT_RUN_UNSETTLED" "$SHMUTANT_RUN_STATUS" > "$d/result.part" \
      && mv "$d/result.part" "$d/result" ) > /dev/null 2>&1 & RUN_OUTER=$!
  RUN_OUTER_ID="$(_shmutant_identity "$RUN_OUTER")" || RUN_OUTER_ID=""
  if wait_for "$T/started" && [ -n "$RUN_OUTER_ID" ] && read -r _ RUN_GRP holder holderid < <(awk '$1 == "group" { print; exit }' "$d/chan") \
    && [ -n "$holder" ] && RUN_RUNNER="$(ppid_of "$RUN_GRP")" && [ "$(ppid_of "$RUN_RUNNER")" = "$RUN_OUTER" ] \
    && kid="$(cat "$T/kid")" && RUN_KID="$(pairs_of "$kid")" && [ -n "$RUN_KID" ]; then
    # In this host's own form, whatever the run was told to read its starts in.
    RUN_HOLDER="$(pairs_of "$holder")"; [ -n "$RUN_HOLDER" ] || RUN_HOLDER="$holder:$holderid"
    RUN_HOLDER_READ="$holderid"
    return 0
  fi
  fail_ "fixture: the run in $d did not start whole"
  run_ended; return 1
}

# run_ended — end what run_started started: its shell and everything beneath it, then the callback's
# sleep and the holder, each only while it is still the process recorded. A run that returned has
# taken its shell with it, and that shell's number is then signalled nothing.
run_ended() {
  [ -z "$RUN_OUTER" ] || end_tree "$RUN_OUTER" "$RUN_OUTER_ID"
  _shmutant_kill_tree KILL "" ${RUN_KID:+"$RUN_KID"} ${RUN_HOLDER:+"$RUN_HOLDER"}
  RUN_OUTER=""; RUN_OUTER_ID=""
}

# looks_n — print how many looks for its runner the watchdog of run_started's run has taken.
looks_n() {
  local n
  [ -e "$T/looks" ] || { printf '0'; return 0; }
  n="$(command -p wc -l < "$T/looks" | command -p tr -d ' ')" || n=0
  printf '%s' "${n:-0}"
}

# looks_reach <n> — block until that watchdog has taken <n> looks, looking at most 300 times a tenth
# of a second apart; false on expiry, and as soon as a look has not found the runner, which is the
# watchdog's last.
looks_reach() {
  local i
  for (( i = 0; i < 300; i++ )); do
    [ "$(looks_n)" -lt "$1" ] || return 0
    ! runner_missed || return 1
    sleep 0.1
  done
  return 1
}

# runner_missed — true when a look of that watchdog did not find its runner.
runner_missed() {
  [ -e "$T/looks" ] && grep -qvx 0 "$T/looks"
}

# looks_taken — the status of each look that watchdog has taken, on one line, for a failure to print.
looks_taken() {
  tr '\n' ' ' < "$T/looks" 2>/dev/null
}

# shellcheck disable=SC2034
t_all_gone_within_bounds_elapsed_time() {
  # #81: the wait a unit bounds by seconds is refused once that much time has passed, however quick
  # its looks were, and is granted to what ends inside it. With the clock stopped each look still
  # counts the tenth of a second it slept, so the wait ends, as it does with one that steps an hour
  # back at every reading; with one that leaps an hour forward the wait is refused at once, never
  # granted. And the time a look itself takes counts in full: neither looks that take two seconds
  # each, nor one look that takes six, let a wait of five seconds grant what was seen gone after it.
  local p q t0 took rc
  local -a STILL=()
  eval "_real_now() $(declare -f _shmutant_now | sed 1d)"
  sleep 60 > /dev/null 2>&1 & p=$!
  t0="$(_real_now)"; all_gone_within 2 "$(pairs_of "$p")"; rc=$?; took=$(( ($(_real_now) - t0) / 1000 ))
  rc_is "$rc" 1 'a process still there after the bound is refused'
  eq "${STILL[*]%%:*}" "$p" 'and named as still there'
  [ "$took" -ge 1900 ] || fail_ "the bound of two seconds was given up on after $took ms"
  [ "$took" -le 5000 ] || fail_ "the bound of two seconds took $took ms"
  sleep 1 > /dev/null 2>&1 & q=$!
  all_gone_within 5 "$(pairs_of "$q")"; rc_is $? 0 'a process that ends inside the bound is seen to'
  ( _shmutant_now() { printf '%s' 1000000000000000; }; all_gone_within 1 "$(pairs_of "$p")" ); rc_is $? 1 'with the clock stopped the wait still ends'
  : > "$T/calls"
  ( _shmutant_now() { local c; c="$(cat "$T/calls")"; c="${c:-0}"; echo "$((c + 1))" > "$T/calls"; printf '%s' "$(( 1000000000000000 - c * 3600000000 ))"; }
    all_gone_within 1 "$(pairs_of "$p")" ); rc_is $? 1 'with the clock stepping back the wait still ends'
  : > "$T/calls"
  ( _shmutant_now() { local c; c="$(cat "$T/calls")"; c="${c:-0}"; echo "$((c + 1))" > "$T/calls"; printf '%s' "$(( 1000000000000000 + c * 3600000000 ))"; }
    all_gone_within 30 "$(pairs_of "$p")" ); rc_is $? 1 'with the clock leaping forward the wait is refused, not granted'
  # A process that ends after six seconds, looked at by looks that take two seconds each.
  sleep 6 > /dev/null 2>&1 & q=$!
  ( eval "$(declare -f wait_gone | sed '1s/^wait_gone /wait_gone_real /')"
    wait_gone() { sleep 2; wait_gone_real "$@"; }
    all_gone_within 5 "$(pairs_of "$q")" ); rc_is $? 1 'looks that are slow do not let the wait grant what ended after it'
  # A process that ends after three seconds, seen gone by one look that takes six.
  sleep 3 > /dev/null 2>&1 & q=$!
  ( eval "$(declare -f wait_gone | sed '1s/^wait_gone /wait_gone_real /')"
    wait_gone() { sleep 6; wait_gone_real "$@"; }
    all_gone_within 5 "$(pairs_of "$q")" ); rc_is $? 1 'one look longer than the wait does not let it grant what that look found gone'
  _shmutant_ps_end "$p"; wait "$p" "$q" 2>/dev/null
}

# shellcheck disable=SC2034
t_watchdog_ends_its_run_once_its_runner_is_gone() {
  # #81: a run's runner is killed from outside together with the worker that started it, as a KILL to
  # a pool's tree lands. Nobody is left to cancel the run's watchdog or to release its holder. The
  # watchdog looks for its runner at every poll and, once it has gone, ends the run's tree and group
  # and goes itself: with no deadline (0), and with one far off (300) well before it. It reports no
  # deadline, since none was reached.
  local to pp ppstart wrapper runner worker holder p par
  local -a known=() STILL=()
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  # The callback leaves a sleep in a process group of its own as well: out of the run's group, and
  # ended with the rest all the same.
  blocking_run() { printf '%s\n' "$BASHPID" > "$T/wrapper"; ( set -m; sleep 300 & wait ) & : > "$T/started"; sleep 300; }
  for to in 0 300; do
    rm -f "$T/started" "$T/wrapper"
    ( SHMUTANT_BASELINE=0 SHMUTANT_TIMEOUT="$to" shmutant_pool lbl "$T/wd$to" toy_prepare blocking_run > /dev/null 2>"$T/err$to" ) & pp=$!
    # The pool's start, read while it runs: its number is signalled only while it still carries it.
    ppstart="$(_shmutant_identity "$pp")" || ppstart=""
    wait_for "$T/started" || { fail_ "timeout $to: fixture: the run never started"; end_tree "$pp" "$ppstart"; continue; }
    # The callback's shell leads the run's group; its parent is the runner, and the runner's the worker.
    wrapper="$(cat "$T/wrapper")"; runner=""; worker=""
    runner="$(ppid_of "$wrapper")" && worker="$(ppid_of "$runner")" && [ "$(ppid_of "$worker")" = "$pp" ] \
      || { fail_ "timeout $to: fixture: the run's runner and worker could not be told"; end_tree "$pp" "$ppstart"; continue; }
    # Beneath the runner: the watchdog, the callback's shell, and the three processes started from
    # it, the last of which may not have been forked yet.
    wait_descendants "$runner" 5 || fail_ "timeout $to: fixture: the runner never started its watchdog"
    # What the run is made of: everything beneath the worker, and the holder, which was reparented at
    # birth and is found in the run's group as its one member that is not the callback's shell or a child of it.
    mapfile -t known < <(_shmutant_snapshot "$worker")
    holder=""
    for p in $(group_members "$wrapper"); do
      # Only a member whose parent was read: one that could not be is not thereby the holder.
      [ "$p" != "$wrapper" ] && par="$(ppid_of "$p")" && [ "$par" != "$wrapper" ] && holder="$p"
    done
    [ -n "$holder" ] || fail_ "timeout $to: fixture: the run's holder was not found in its group"
    mapfile -t -O "${#known[@]}" known < <(pairs_of ${holder:+"$holder"})
    [ "${#known[@]}" -ge 7 ] || fail_ "timeout $to: fixture: only ${#known[@]} of the run's processes were recorded"
    kill -KILL "$worker" "$runner" 2>/dev/null
    if ! all_gone_within 5 "${known[@]}"; then
      fail_ "timeout $to: the run was not seen gone within five seconds of its runner being killed (still there, pid ppid pgid stat args): $(listed "${STILL[@]}")"
      [ "${#STILL[@]}" -eq 0 ] || _shmutant_kill_tree KILL "" "${STILL[@]}"
    fi
    wait_gone "$pp" "$ppstart" 100 || { fail_ "timeout $to: fixture: the pool did not return once its worker was killed"; end_tree "$pp" "$ppstart"; }
    wait "$pp" 2>/dev/null
    hasnt "$(cat "$T/err$to")" 'still running at the deadline' "timeout $to: a watchdog whose runner has gone reports no deadline"
  done
}

# shellcheck disable=SC2034
t_watchdog_keeps_a_run_whose_runner_cannot_be_identified() {
  # #81: a runner that is there and cannot be told by its start is taken to be there, as a holder is:
  # with no start captured when the run began (`never`: no ps answered then), and with one that can
  # no longer be read (`later`: ps stops answering about the runner). In `later` only what is asked
  # about the runner fails, so the watchdog still sees the run's descendants. Outside /proc, so that
  # the stand-in is what is read.
  local how n
  local -a STILL=()
  blind_ps() {
    SHMUTANT_PROC=0
    _shmutant_ps() {
      if [ -e "$T/blind" ]; then case "$(cat "$T/blind"):$*" in all:*|runner:*" -p $(cat "$T/runner" 2>/dev/null)") return 1 ;; esac; fi
      command -p ps "$@"
    }
  }
  for how in never later; do
    rm -f "$T/blind" "$T/runner"
    [ "$how" != never ] || echo all > "$T/blind"
    run_started "$T/$how" blind_ps || continue
    rm -f "$T/blind"
    if [ "$how" = later ]; then printf '%s\n' "$RUN_RUNNER" > "$T/runner"; echo runner > "$T/blind"; fi
    n="$(looks_n)"
    if looks_reach $(( n + 3 )); then
      all_gone 1 "$RUN_KID" && fail_ "$how: the run of a runner that was there and could not be identified has ended"
    elif runner_missed; then fail_ "$how: the watchdog took a runner that was there and could not be identified for gone: [$(looks_taken)]"
    else fail_ "$how: fixture: the watchdog took no look for its runner"
    fi
    run_ended
    all_gone 50 "$RUN_KID" "$RUN_HOLDER" || fail_ "$how: fixture: the run was left behind: $(listed "${STILL[@]}")"
  done
}

# shellcheck disable=SC2034
t_watchdog_takes_a_zombie_runner_for_gone() {
  # #81: a runner that was killed and not reaped (its parent reaps nothing) still answers by its number
  # and carries its start. It has ended all the same: the watchdog ends the run. The zombie is what ps
  # is made to show of the runner, which stays: a parent stopped in its wait still reaped a killed
  # runner on macOS 26.6, so no zombie could be made of one there.
  local -a known=() STILL=()
  zombie_ps() {
    _shmutant_ps() {
      if [ "$*" = "-o stat= -p $(cat "$T/zombie" 2>/dev/null)" ]; then printf 'Z\n'; return 0; fi
      command -p ps "$@"
    }
  }
  rm -f "$T/zombie"
  run_started "$T/d" zombie_ps || return
  looks_reach 1 || fail_ 'fixture: the watchdog took no look for its runner'
  # The callback's shell, its sleep and the watchdog, and the holder: not the runner, which stays.
  mapfile -t known < <(_shmutant_snapshot "$RUN_RUNNER")
  known+=("$RUN_HOLDER")
  printf '%s\n' "$RUN_RUNNER" > "$T/zombie"
  if ! all_gone 100 "${known[@]}"; then
    fail_ "the run outlived a runner that is a zombie (pid ppid pgid stat args): $(listed "${STILL[@]}") [$(looks_taken)]"
    _shmutant_kill_tree KILL "" "${STILL[@]}"
  fi
  run_ended
}

# shellcheck disable=SC2034
t_watchdog_is_started_before_the_callback_is_let_go() {
  # #81: a runner killed just as it lets the callback go must leave a watchdog behind, or the run it
  # started has none and runs to its own end. The runner here kills itself with the write that lets
  # the callback go (a printf of its own in its place): the watchdog, started before that, finds it
  # gone and ends the run.
  local outer outerid grp="" holder="" kid
  local -a known=() STILL=()
  mkdir -p "$T/d"
  ( exec {vf}>|"$T/d/chan"; SHMUTANT_VERDICT_FD="$vf"
    printf() {
      builtin printf "$@"; local _go_rc=$?
      if [ "$#" = 1 ] && [ "$1" = 'go\n' ] && [ "${FUNCNAME[1]}" = _shmutant_run_bounded ]; then kill -KILL "$BASHPID"; fi
      return "$_go_rc"
    }
    cb() { sleep 300 & builtin printf '%s\n' "$!" > "$T/kid"; : > "$T/started"; wait; }
    SHMUTANT_TIMEOUT=0 _shmutant_run_bounded "$T/d" cb "$T/d" sel ) > /dev/null 2>&1 & outer=$!
  outerid="$(_shmutant_identity "$outer")" || outerid=""
  wait_for "$T/started" || { fail_ 'fixture: the callback was never let go'; end_tree "$outer" "$outerid"; return; }
  read -r _ grp holder _ < <(awk '$1 == "group" { print; exit }' "$T/d/chan")
  kid="$(cat "$T/kid")"
  # Whatever of the run is still there: the callback's shell, its sleep and the holder.
  mapfile -t known < <(pairs_of ${grp:+"$grp"} ${kid:+"$kid"} ${holder:+"$holder"})
  if ! all_gone 100 "${known[@]}"; then
    fail_ "a runner killed as it let the callback go left the run with no watchdog (pid ppid pgid stat args): $(listed "${STILL[@]}")"
    _shmutant_kill_tree KILL "" "${STILL[@]}"
  fi
  end_tree "$outer" "$outerid"
  wait "$outer" 2>/dev/null
}

# shellcheck disable=SC2034
t_run_scratch_names_take_no_attribute_of_the_callers() {
  # #81: the runner, the wrapper and the watchdog of a run are subshells of one function, and the
  # names they assign are that function's own. A name the shell calling the pool declared an integer
  # is not assigned under that attribute: a start such as `Thu Nov 12 ...` would be an arithmetic
  # error, which ended the runner before the callback ran. The two names that hold a start, where
  # starts are read through ps; and again under a caller's localvar_inherit, where a declaration
  # alone would take the caller's attribute with it (the pool turns the option off for its own
  # run, #88). The watchdog's look for its runner holds a start
  # under a name of its own (`guard_of_id`) as well, and a look that failed there would end the run:
  # that one with a run long enough to be looked for.
  local n opt run
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  looked_for_run() { sleep 2; bash "$1/test.sh"; }
  for opt in default localvar_inherit; do
    for n in rootid runnerid guard_of_id; do
      run=toy_run; [ "$n" != guard_of_id ] || run=looked_for_run
      ( [ "$opt" = default ] || shopt -s localvar_inherit
        declare -i "$n=7"
        SHMUTANT_PROC=0 SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd-$opt-$n" toy_prepare "$run" > "$T/o-$opt-$n" 2>"$T/e-$opt-$n"; echo "rc=$?" > "$T/r-$opt-$n" )
      eq "$(cat "$T/r-$opt-$n" 2>/dev/null)" 'rc=0' "($opt) the pool runs with the caller's $n declared an integer [$(head -n 2 "$T/e-$opt-$n" 2>/dev/null | tr '\n' ';' | cut -c1-200)]"
      has "$(cat "$T/o-$opt-$n" 2>/dev/null)" $'\trow\tkilled\ta\t' "($opt) and scores its row, with the caller's $n declared an integer"
    done
  done
}

# shellcheck disable=SC2034
t_bounded_ps_takes_no_attribute_of_the_callers() {
  # #81: a read of the process table that keeps a bound runs its ps and its timer as jobs of a
  # substitution, by names (c, t, w, s) that a caller may have given an attribute: the timer's path
  # under an integer attribute is an arithmetic error, and the read then keeps no bound.
  local out t0 took opt
  eval "_real_now() $(declare -f _shmutant_now | sed 1d)"
  # Under a caller's localvar_inherit too, where a declaration alone takes the caller's attribute.
  for opt in default localvar_inherit; do
    out="$( [ "$opt" = default ] || shopt -s localvar_inherit
            declare -i c=7 t=7 w=7 s=7; SHMUTANT_PS_BOUND=2 _shmutant_ps -o pid= -p "$BASHPID" 2>"$T/e"; echo "rc=$?" )"
    has "$out" 'rc=0' "($opt) a bounded read answers under a caller's integer c, t, w and s [$(head -n 2 "$T/e" | tr '\n' ';' | cut -c1-200)]"
    [ ! -s "$T/e" ] || fail_ "($opt) a bounded read under a caller's integer names said: $(head -n 2 "$T/e" | tr '\n' ';' | cut -c1-200)"
  done
  # and the bound is the timer's: a ps that never answers is given up on after it, not after the five
  # seconds more its caller allows a read with no timer
  t0="$(_real_now)"
  out="$( declare -i c=7 t=7 w=7 s=7
          command() { if [ "${1:-}" = -p ] && [ "${2:-}" = ps ]; then builtin exec sleep 30; fi; builtin command "$@"; }
          SHMUTANT_PS_BOUND=1 _shmutant_ps -o pid= -p "$BASHPID" 2>/dev/null; echo "rc=$?" )"
  took=$(( ($(_real_now) - t0) / 1000 ))
  eq "$out" 'rc=124' "a bounded read that stalls is given up on under a caller's integer c, t, w and s"
  [ "$took" -le 4000 ] || fail_ "a bound of one second was kept only after $took ms under a caller's integer c, t, w and s"
}

# pool_names — every lower-case name of the pool's preflight list (what the pool and what it runs
# declare or assign), one a line, and the names three sites once kept their state in.
pool_names() {
  declare -f _shmutant_pool_locals_writable | tr -s ' \t\\;' '\n\n\n\n' \
    | LC_ALL=C grep -E '^([a-z][A-Za-z0-9_]*|_shmutant_pool_[a-z0-9_]+|_shmutant_wrap_left)$' \
    | LC_ALL=C grep -vxE '_shmutant_pool_locals_writable' | LC_ALL=C sort -u
  printf '%s\n' _shmutant_bo _shmutant_so _shmutant_o _shmutant_n _shmutant_pc ret dbg st
}

# shellcheck disable=SC2034,SC2086
t_pool_names_take_no_attribute_of_the_callers() {
  # #88: no name the pool, or what it runs, assigns is assigned under an attribute the calling
  # shell gave a variable of that name, nor through a nameref of its: a path under an integer
  # attribute is an arithmetic error, which drops the rest of the caller's command list. Every
  # name of the pool's preflight list at once, and the names the option snapshot, the alias save
  # and the pool's last trap handler once kept their state in: integers and namerefs declared in
  # the calling function, arrays in the global scope. The pool scores its row, says nothing but
  # its summary, and leaves each of those variables, each referent and every shell option as it
  # was. Then again under the caller's localvar_inherit, where a declaration alone would take the
  # caller's attribute with it: the pool turns the option off for its own run and puts it back.
  local u_names u_kind u_opt u_n u_tag u_before u_after
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  # prepare says what it ran under: the option is off for callbacks too, as the guide says.
  seeing_prepare() { shopt -p localvar_inherit > "$T/seen"; toy_prepare "$@"; }
  u_names="$(pool_names)"
  [ "$(printf '%s\n' "$u_names" | grep -c .)" -ge 200 ] || { fail_ "fixture: only $(printf '%s\n' "$u_names" | grep -c .) names were read from the preflight list"; return; }
  for u_opt in default localvar_inherit; do
    for u_kind in integer array assoc nameref; do
      u_tag="$u_opt-$u_kind"
      ( [ "$u_opt" = default ] || shopt -s localvar_inherit
        for u_n in $u_names; do
          case "$u_kind" in
            integer) declare -i "$u_n=7" ;;
            array)   declare -ga "$u_n=(7 8)" ;;
            assoc)   declare -gA "$u_n=([k]=7)" ;;
            nameref) declare "u_ref_$u_n=7"; declare -n "$u_n=u_ref_$u_n" 2>/dev/null ;;
          esac
        done
        u_before="$(declare -p $u_names 2>&1; [ "$u_kind" != nameref ] || declare -p u_ref_${u_names//$'\n'/$'\n'u_ref_} 2>&1; shopt -p; set +o)"
        SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd-$u_tag" seeing_prepare toy_run > "$T/o-$u_tag" 2>"$T/e-$u_tag"; echo "rc=$?" > "$T/r-$u_tag"
        u_after="$(declare -p $u_names 2>&1; [ "$u_kind" != nameref ] || declare -p u_ref_${u_names//$'\n'/$'\n'u_ref_} 2>&1; shopt -p; set +o)"
        [ "$u_before" != "$u_after" ] || echo same > "$T/s-$u_tag" )
      eq "$(cat "$T/r-$u_tag" 2>/dev/null)" 'rc=0' "($u_tag) the pool returns to a caller that declared its names so [$(head -n 2 "$T/e-$u_tag" 2>/dev/null | tr '\n' ';' | cut -c1-300)]"
      has "$(cat "$T/o-$u_tag" 2>/dev/null)" $'\trow\tkilled\ta\t' "($u_tag) and scores its row"
      eq "$(grep -vc 'mutation(s) killed on their own witness' "$T/e-$u_tag" 2>/dev/null)" 0 "($u_tag) and says nothing but its summary [$(grep -v 'mutation(s) killed on their own witness' "$T/e-$u_tag" 2>/dev/null | head -n 2 | tr '\n' ';' | cut -c1-300)]"
      [ -e "$T/s-$u_tag" ] || fail_ "($u_tag) a variable of the caller's, a nameref's referent or a shell option was not as the caller left it after the pool"
      eq "$(cat "$T/seen" 2>/dev/null)" 'shopt -u localvar_inherit' "($u_tag) prepare ran with localvar_inherit off"
      rm -f "$T/seen"
    done
  done
}

# shellcheck disable=SC2034,SC2086
t_public_helpers_take_no_attribute_of_the_callers() {
  # #88: shmutant_copy_tree and shmutant_mutate, called on their own under a caller's
  # localvar_inherit with every name of their preflight lists declared an integer: each turns the
  # option off for its own run, keeps what it saved in a name that took nothing of the caller's,
  # and puts the option back.
  local u_names u_opt u_n u_before u_after u_fn
  mkdir -p "$T/src"; printf 'one two\n' > "$T/src/f"
  for u_opt in default localvar_inherit; do
    for u_fn in copy_tree mutate; do
      u_names="$(declare -f "shmutant_$u_fn" | sed -n 's/.*"the calling shell made" \(.*\) || .*/\1/p' | tr -s ' ' '\n')"
      [ "$(printf '%s\n' "$u_names" | grep -c .)" -ge 10 ] || { fail_ "fixture: the preflight list of shmutant_$u_fn was not read"; return; }
      ( [ "$u_opt" = default ] || shopt -s localvar_inherit
        for u_n in $u_names; do declare -i "$u_n=7"; done
        u_before="$(declare -p $u_names 2>&1; shopt -p; set +o)"
        if [ "$u_fn" = copy_tree ]; then shmutant_copy_tree "$T/src" "$T/dst-$u_opt" 2>"$T/e-$u_opt-$u_fn"
        else shmutant_mutate "$T/dst-$u_opt/f" one three 2>"$T/e-$u_opt-$u_fn"; fi
        echo "rc=$?" > "$T/r-$u_opt-$u_fn"
        u_after="$(declare -p $u_names 2>&1; shopt -p; set +o)"
        [ "$u_before" != "$u_after" ] || echo same > "$T/s-$u_opt-$u_fn" )
      eq "$(cat "$T/r-$u_opt-$u_fn" 2>/dev/null)" 'rc=0' "($u_opt) shmutant_$u_fn returns to a caller that declared its names integers [$(head -n 2 "$T/e-$u_opt-$u_fn" 2>/dev/null | tr '\n' ';' | cut -c1-300)]"
      [ ! -s "$T/e-$u_opt-$u_fn" ] || fail_ "($u_opt) shmutant_$u_fn said: $(head -n 2 "$T/e-$u_opt-$u_fn" | tr '\n' ';' | cut -c1-300)"
      [ -e "$T/s-$u_opt-$u_fn" ] || fail_ "($u_opt) a variable of the caller's or a shell option was not as the caller left it after shmutant_$u_fn"
    done
    eq "$(cat "$T/dst-$u_opt/f" 2>/dev/null)" 'three two' "($u_opt) the tree was copied and its file rewritten"
  done
}

# shellcheck disable=SC2034,SC2086
t_option_save_takes_in_nothing_an_err_trap_of_the_callers_prints() {
  # A calling shell with errtrace and an ERR trap that prints: reading a setting that is off must
  # not run it. What it printed inside a substitution became part of the saved text, and was
  # evaluated when the file ended or an entry point returned. The handler names the function it
  # ran in; under errexit as well, the shell must reach its last line.
  mk_toy "$T/toy"; mkdir -p "$T/src"; printf 'x=1\n' > "$T/src/f"
  local o_al o_e o_tag o_out
  for o_al in -u -s; do
    for o_e in E eE; do
      o_tag="$o_al$o_e"; printf 'x=1\n' > "$T/f$o_tag"
      SHMUTANT="$SHMUTANT" T="$T" AL="$o_al" E="$o_e" TAG="$o_tag" bash -c '
        shopt "$AL" expand_aliases
        set -"$E"; trap '\''printf "ERR-HANDLER %s\n" "${FUNCNAME[0]:-top}"'\'' ERR
        . "$SHMUTANT"; echo sourced
        shmutant_mutate "$T/f$TAG" "x=1" "x=2"; echo "mutate rc=$?"
        shmutant_copy_tree "$T/src" "$T/dst$TAG"; echo "copy rc=$?"
        prep() { shmutant_copy_tree "$T/toy" "$1"; }; runit() { bash "$1/test.sh"; }
        shmutant_reset; shmutant_target lib.sh; shmutant_mut a "\$1 + \$2" "\$1 - \$2" add-works
        SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd$TAG" prep runit > "$T/pool$TAG" 2>&1; echo "pool rc=$?"
        if shopt -q expand_aliases; then echo "aliases=-s"; else echo "aliases=-u"; fi
        if shopt -q localvar_inherit; then echo "inherit=on"; else echo "inherit=off"; fi
        echo done' > "$T/out$o_tag" 2> "$T/err$o_tag"
      o_out="$(cat "$T/out$o_tag" 2>/dev/null)"
      eq "$(printf '%s\n' "$o_out" | head -n 1)" sourced "($o_tag) sourcing the file ran no ERR trap of the sourcing shell"
      has "$o_out" 'mutate rc=0' "($o_tag) shmutant_mutate returns 0"
      has "$o_out" 'copy rc=0' "($o_tag) shmutant_copy_tree returns 0"
      has "$o_out" 'pool rc=0' "($o_tag) the pool kills its row [$(tail -n 2 "$T/pool$o_tag" 2>/dev/null | tr '\n' ';' | cut -c1-300)]"
      has "$o_out" "aliases=$o_al" "($o_tag) expand_aliases is as the caller set it"
      has "$o_out" 'inherit=off' "($o_tag) localvar_inherit is as the caller left it"
      has "$o_out" 'done' "($o_tag) the calling shell reached its last line"
      hasnt "$o_out$(cat "$T/pool$o_tag" 2>/dev/null)" 'ERR-HANDLER _shmutant_aliases_' "($o_tag) the option save or restore ran the ERR trap of the calling shell"
      [ ! -s "$T/err$o_tag" ] || fail_ "($o_tag) something the ERR trap printed was evaluated, or an entry point complained: $(head -n 2 "$T/err$o_tag" | tr '\n' ';' | cut -c1-300)"
      eq "$(cat "$T/f$o_tag" 2>/dev/null)" x=2 "($o_tag) the file was rewritten"
    done
  done
}

t_entry_points_drop_a_builtin_function_before_they_trust_it() {
  # A function named builtin, defined after the file was sourced: `\builtin …` runs it, so an
  # entry point that trusted the word before removing the function saved no option and turned
  # none off. Under the caller's localvar_inherit a path was then declared under an integer
  # attribute, and a pool left the option off.
  mk_toy "$T/toy"; mkdir -p "$T/src"; printf 'x=1\n' > "$T/src/f"; printf 'x=1\n' > "$T/f"
  local b_e b_out
  for b_e in +e -e; do
    SHMUTANT="$SHMUTANT" T="$T" E="$b_e" bash -c '
      . "$SHMUTANT"; set "$E"; shopt -s localvar_inherit
      prep() { shmutant_copy_tree "$T/toy" "$1"; }; runit() { bash "$1/test.sh"; }
      shmutant_reset; shmutant_target lib.sh; shmutant_mut a "\$1 + \$2" "\$1 - \$2" add-works
      declare -i src=7 f=7 rc=7 label=7
      builtin() { :; }
      shmutant_copy_tree "$T/src" "$T/dst$E"; echo "copy rc=$?"
      builtin() { :; }
      shmutant_mutate "$T/f" "x=1" "x=2"; echo "mutate rc=$?"
      printf "x=1\n" > "$T/f"
      builtin() { :; }
      SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd$E" prep runit > "$T/pool$E" 2>&1; echo "pool rc=$?"
      if shopt -q localvar_inherit; then echo "inherit=on"; else echo "inherit=off"; fi
      echo "src=$src f=$f rc=$rc label=$label"
      echo last-line' > "$T/out$b_e" 2> "$T/err$b_e"
    b_out="$(cat "$T/out$b_e" 2>/dev/null)"
    has "$b_out" 'copy rc=0' "($b_e) shmutant_copy_tree returns 0 [$(head -n 1 "$T/err$b_e" 2>/dev/null | cut -c1-200)]"
    has "$b_out" 'mutate rc=0' "($b_e) shmutant_mutate returns 0"
    has "$b_out" 'pool rc=0' "($b_e) the pool kills its row [$(tail -n 2 "$T/pool$b_e" 2>/dev/null | tr '\n' ';' | cut -c1-300)]"
    has "$b_out" 'inherit=on' "($b_e) localvar_inherit is as the caller set it"
    has "$b_out" 'src=7 f=7 rc=7 label=7' "($b_e) the integers of the caller are as it left them"
    has "$b_out" 'last-line' "($b_e) the calling shell reached its last line"
    [ ! -s "$T/err$b_e" ] || fail_ "($b_e) an entry point complained: $(head -n 2 "$T/err$b_e" | tr '\n' ';' | cut -c1-300)"
    [ -f "$T/dst$b_e/f" ] || fail_ "($b_e) the tree was not copied"
  done
}

t_pool_drops_a_builtin_function_prepare_left_before_it_trusts_it() {
  # A prepare that turns localvar_inherit on and defines a function named builtin: the switch
  # that turns the option off again as prepare returns ran that function, the option stayed on,
  # and the shadow check then declared its names under the caller's integer attributes.
  mk_toy "$T/toy"
  SHMUTANT="$SHMUTANT" T="$T" bash -c '
    . "$SHMUTANT"
    prep() { shmutant_copy_tree "$T/toy" "$1" || return 1; shopt -s localvar_inherit; builtin() { :; }; }
    runit() { bash "$1/test.sh"; }
    shmutant_reset; shmutant_target lib.sh; shmutant_mut a "\$1 + \$2" "\$1 - \$2" add-works
    declare -i kinds=7 n=7
    SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd" prep runit > "$T/pool" 2>&1; echo "pool rc=$?"
    if shopt -q localvar_inherit; then echo "inherit=on"; else echo "inherit=off"; fi
    echo "kinds=$kinds n=$n"
    echo last-line' > "$T/out" 2> "$T/err"
  has "$(cat "$T/out")" 'pool rc=0' "the pool kills its row [$(tail -n 2 "$T/pool" 2>/dev/null | tr '\n' ';' | cut -c1-300)]"
  has "$(cat "$T/out")" 'inherit=off' 'localvar_inherit is as the caller left it'
  has "$(cat "$T/out")" 'kinds=7 n=7' 'the integers of the caller are as it left them'
  has "$(cat "$T/out")" 'last-line' 'the calling shell reached its last line'
  [ ! -s "$T/err" ] || fail_ "the pool complained outside its own stream: $(head -n 2 "$T/err" | tr '\n' ';' | cut -c1-300)"
}

t_option_restore_nests_no_deeper_for_more_options() {
  # Removing a function named builtin leaves posix mode, and every option that changed is put
  # back. A function call per option counted against a FUNCNEST of the calling shell's: with
  # enough options on, the restore was cut off part-way and the entry point with it.
  # Each step on a line of its own: an exceeded FUNCNEST drops the rest of its command list.
  printf 'x=1\n' > "$T/f"
  SHMUTANT="$SHMUTANT" T="$T" bash -c '
    . "$SHMUTANT"
    shopt -s autocd cdable_vars cdspell checkhash checkjobs direxpand dirspell dotglob extglob globstar histappend histverify nocaseglob nullglob
    before="$(shopt -p; set +o)"
    builtin() { :; }
    FUNCNEST=12
    _shmutant_drop_builtin_fn
    echo "drop rc=$?"
    unset FUNCNEST
    [ "$before" != "$(shopt -p; set +o)" ] || echo "options=same"
    declare -F builtin > /dev/null || echo "function=gone"
    FUNCNEST=26
    shmutant_mutate "$T/f" "x=1" "x=2"
    echo "mutate rc=$?"
    unset FUNCNEST
    [ "$before" != "$(shopt -p; set +o)" ] || echo "after-mutate=same"
    echo last-line' > "$T/out" 2> "$T/err"
  has "$(cat "$T/out")" 'drop rc=0' 'the removal returns 0 under a FUNCNEST of 12'
  has "$(cat "$T/out")" 'options=same' 'and every option is as it was'
  has "$(cat "$T/out")" 'function=gone' 'and the function is gone'
  has "$(cat "$T/out")" 'mutate rc=0' 'shmutant_mutate returns 0 under a FUNCNEST of 26'
  has "$(cat "$T/out")" 'after-mutate=same' 'and leaves every option as it was'
  has "$(cat "$T/out")" 'last-line' 'the calling shell reached its last line'
  [ ! -s "$T/err" ] || fail_ "the shell complained: $(head -n 2 "$T/err" | tr '\n' ';' | cut -c1-300)"
  eq "$(cat "$T/f" 2>/dev/null)" x=2 'the file was rewritten'
}

t_entry_points_refuse_a_disabled_set_with_the_settings_kept() {
  # A calling shell that disabled `set` with `enable -n`: the shadow check refuses it, but the
  # option save runs before that check. A save that kept its answer with `set` had nothing to
  # put back, and under nounset it ended the shell on a parameter that was never set. Each call
  # on a line of its own, as a script's are.
  mk_toy "$T/toy"; mkdir -p "$T/src"; printf 'x=1\n' > "$T/src/f"; printf 'x=1\n' > "$T/f"; : > "$T/said"
  SHMUTANT="$SHMUTANT" T="$T" bash -c '
    . "$SHMUTANT"
    prep() { shmutant_copy_tree "$T/toy" "$1"; }; runit() { bash "$1/test.sh"; }
    shmutant_reset; shmutant_target lib.sh; shmutant_mut a "\$1 + \$2" "\$1 - \$2" add-works
    shopt -s expand_aliases localvar_inherit
    set -u
    enable -n set
    shmutant_mutate "$T/f" "x=1" "x=2" 2>> "$T/said"
    echo "mutate rc=$?"
    shmutant_copy_tree "$T/src" "$T/dst" 2>> "$T/said"
    echo "copy rc=$?"
    SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd" prep runit > /dev/null 2>> "$T/said"
    echo "pool rc=$?"
    if \builtin shopt -q expand_aliases; then echo "aliases=on"; else echo "aliases=off"; fi
    if \builtin shopt -q localvar_inherit; then echo "inherit=on"; else echo "inherit=off"; fi
    echo last-line' > "$T/out" 2> "$T/err"
  has "$(cat "$T/out")" 'mutate rc=1' 'shmutant_mutate refuses a disabled set'
  has "$(cat "$T/out")" 'copy rc=1' 'shmutant_copy_tree refuses a disabled set'
  has "$(cat "$T/out")" 'pool rc=2' 'the pool refuses a disabled set'
  eq "$(grep -c 'set is not the builtin' "$T/said")" 3 "each says why [$(head -n 2 "$T/said" | tr '\n' ';' | cut -c1-300)]"
  has "$(cat "$T/out")" 'aliases=on' 'expand_aliases is as the caller set it'
  has "$(cat "$T/out")" 'inherit=on' 'localvar_inherit is as the caller set it'
  has "$(cat "$T/out")" 'last-line' 'the calling shell reached its last line'
  [ ! -s "$T/err" ] || fail_ "the shell complained: $(head -n 2 "$T/err" | tr '\n' ';' | cut -c1-300)"
  eq "$(cat "$T/f" 2>/dev/null)" x=1 'the file was not rewritten'
  # a prepare that disables it: the pool refuses after prepare, and the RETURN and DEBUG traps of
  # the caller, which it held from there, still go back as it returns
  SHMUTANT="$SHMUTANT" T="$T" bash -c '
    . "$SHMUTANT"
    prep() { shmutant_copy_tree "$T/toy" "$1" || return 1; enable -n set; }; runit() { bash "$1/test.sh"; }
    in_a_function() { SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd2" prep runit > /dev/null 2> "$T/said2"; echo "pool rc=$?"; }
    shmutant_reset; shmutant_target lib.sh; shmutant_mut a "\$1 + \$2" "\$1 - \$2" add-works
    set -T; trap ": the-return-trap" RETURN; trap ": the-debug-trap" DEBUG
    in_a_function
    trap -p RETURN; trap -p DEBUG
    echo last-line' > "$T/out2" 2> "$T/err2"
  has "$(cat "$T/out2")" 'pool rc=2' "a prepare that disabled set is refused [$(head -n 2 "$T/said2" 2>/dev/null | tr '\n' ';' | cut -c1-300)]"
  has "$(cat "$T/said2" 2>/dev/null)" 'set is not the builtin' 'says why'
  has "$(cat "$T/out2")" "trap -- ': the-return-trap' RETURN" 'the RETURN trap of the caller is back'
  has "$(cat "$T/out2")" "trap -- ': the-debug-trap' DEBUG" 'the DEBUG trap of the caller is back'
  has "$(cat "$T/out2")" 'last-line' 'the calling shell reached its last line'
  [ ! -s "$T/err2" ] || fail_ "the shell complained: $(head -n 2 "$T/err2" | tr '\n' ';' | cut -c1-300)"
}

t_option_restore_reads_no_alias_of_the_callers() {
  # A calling shell with expand_aliases on and aliases named shopt and trap. Its settings and its
  # RETURN and DEBUG traps go back as the entry points return, when its aliases are in force
  # again: a line evaluated then is read with them, and the alias runs in the builtin's place.
  mk_toy "$T/toy"; mkdir -p "$T/src"; printf 'x=1\n' > "$T/src/f"
  local r_inh r_out
  for r_inh in -s -u; do
    printf 'x=1\n' > "$T/f$r_inh"
    SHMUTANT="$SHMUTANT" T="$T" INH="$r_inh" bash -c '
      . "$SHMUTANT"; shopt -s expand_aliases; shopt "$INH" localvar_inherit
      prep() { shmutant_copy_tree "$T/toy" "$1"; }; runit() { bash "$1/test.sh"; }
      in_a_function() { SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd$INH" prep runit > "$T/pool$INH" 2>&1; echo "pool rc=$?"; }
      shmutant_reset; shmutant_target lib.sh; shmutant_mut a "\$1 + \$2" "\$1 - \$2" add-works
      set -T; trap ": the-return-trap" RETURN; trap ": the-debug-trap" DEBUG
      alias shopt="echo ALIASED-SHOPT"; alias trap="echo ALIASED-TRAP"
      shmutant_mutate "$T/f$INH" "x=1" "x=2"; echo "mutate rc=$?"
      shmutant_copy_tree "$T/src" "$T/dst$INH"; echo "copy rc=$?"
      in_a_function
      \builtin trap -p RETURN; \builtin trap -p DEBUG
      if \builtin shopt -q expand_aliases; then echo "aliases=on"; else echo "aliases=off"; fi
      if \builtin shopt -q localvar_inherit; then echo "inherit=-s"; else echo "inherit=-u"; fi
      echo done' > "$T/out$r_inh" 2> "$T/err$r_inh"
    r_out="$(cat "$T/out$r_inh" 2>/dev/null)"
    has "$r_out" 'mutate rc=0' "($r_inh) shmutant_mutate returns 0"
    has "$r_out" 'copy rc=0' "($r_inh) shmutant_copy_tree returns 0"
    has "$r_out" 'pool rc=0' "($r_inh) the pool kills its row [$(tail -n 2 "$T/pool$r_inh" 2>/dev/null | tr '\n' ';' | cut -c1-300)]"
    hasnt "$r_out$(cat "$T/pool$r_inh" "$T/err$r_inh" 2>/dev/null)" ALIASED "($r_inh) an alias of the calling shell ran in place of a builtin"
    has "$r_out" 'aliases=on' "($r_inh) expand_aliases is back on"
    has "$r_out" "inherit=$r_inh" "($r_inh) localvar_inherit is as the caller set it"
    has "$r_out" "trap -- ': the-return-trap' RETURN" "($r_inh) the RETURN trap of the caller is back"
    has "$r_out" "trap -- ': the-debug-trap' DEBUG" "($r_inh) the DEBUG trap of the caller is back"
    has "$r_out" 'done' "($r_inh) the calling shell reached its last line"
    [ ! -s "$T/err$r_inh" ] || fail_ "($r_inh) an entry point complained: $(head -n 2 "$T/err$r_inh" | tr '\n' ';' | cut -c1-300)"
  done
}

t_pool_turns_off_a_localvar_inherit_prepare_turned_on() {
  # #88: prepare runs in the pool's own shell, and one that turns localvar_inherit on would have
  # every declaration after it take what the caller's variable of that name holds. The pool turns
  # the option off again as prepare returns, and the caller gets its own setting back.
  local u_names u_n
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  inheriting_prepare() { shopt -s localvar_inherit; shmutant_copy_tree "$TOY" "$1"; }
  u_names="$(pool_names)"
  ( for u_n in $u_names; do declare -i "$u_n=7"; done
    SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd" inheriting_prepare toy_run > "$T/o" 2>"$T/e"; echo "rc=$?" > "$T/r"
    shopt -p localvar_inherit > "$T/opt" )
  eq "$(cat "$T/r" 2>/dev/null)" 'rc=0' "the pool returns after a prepare that turned localvar_inherit on [$(head -n 2 "$T/e" 2>/dev/null | tr '\n' ';' | cut -c1-300)]"
  has "$(cat "$T/o" 2>/dev/null)" $'\trow\tkilled\ta\t' 'and scores its row'
  eq "$(grep -vc 'mutation(s) killed on their own witness' "$T/e" 2>/dev/null)" 0 "and says nothing but its summary [$(grep -v 'mutation(s) killed on their own witness' "$T/e" 2>/dev/null | head -n 2 | tr '\n' ';' | cut -c1-300)]"
  eq "$(cat "$T/opt" 2>/dev/null)" 'shopt -u localvar_inherit' 'and the caller has its own setting back, not the one prepare left'
}

# shellcheck disable=SC2034
t_run_leftover_record_follows_no_nameref_of_the_callers() {
  # #88: the wrapper keeps the descriptor of its leftover record under a name of its own. A
  # nameref the calling shell declared on that name would have the record written wherever the
  # callback last pointed the referent, and what the run left running would outlive its verdict.
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  moving_run() { moved=1; set -m; bash -c 'sleep 4; touch "$1/escaped"' _ "$T" & set +m; bash "$1/test.sh"; }
  ( declare -n _shmutant_wrap_left=moved
    SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd" toy_prepare moving_run > "$T/o" 2>"$T/e"; echo "rc=$?" > "$T/r" )
  eq "$(cat "$T/r" 2>/dev/null)" 'rc=0' "the pool runs with the caller's _shmutant_wrap_left a nameref [$(head -n 2 "$T/e" 2>/dev/null | tr '\n' ';' | cut -c1-300)]"
  has "$(cat "$T/o" 2>/dev/null)" $'\trow\tkilled\ta\t' 'and scores its row'
  sleep 5
  [ ! -e "$T/escaped" ] || fail_ 'a helper the run left outlived the verdict: its record went where the caller'"'"'s nameref pointed'
}

# shellcheck disable=SC2034,SC2086
t_run_that_turns_localvar_inherit_on_has_its_leftovers_recorded() {
  # #88: a run that turns localvar_inherit on is snapshotted with it off. With it on, the
  # snapshot's declarations would take the attributes the calling shell gave variables of their
  # names, the first value that did not fit would end the snapshot, and what the run left running
  # would outlive its verdict.
  local u_names u_n
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  inheriting_run() { shopt -s localvar_inherit; set -m; bash -c 'sleep 4; touch "$1/escaped"' _ "$T" & set +m; bash "$1/test.sh"; }
  u_names="$(pool_names)"
  # In the global scope, as a script's own declarations are: one made in a function goes out of
  # scope with it when an error drops the wrapper's commands, and the wrapper's EXIT trap, which
  # snapshots again, would then find nothing to take.
  ( for u_n in $u_names; do declare -gi "$u_n=7"; done
    SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd" toy_prepare inheriting_run > "$T/o" 2>"$T/e"; echo "rc=$?" > "$T/r" )
  eq "$(cat "$T/r" 2>/dev/null)" 'rc=0' "the pool returns after a run that turned localvar_inherit on [$(head -n 2 "$T/e" 2>/dev/null | tr '\n' ';' | cut -c1-300)]"
  has "$(cat "$T/o" 2>/dev/null)" $'\trow\tkilled\ta\t' 'and scores its row'
  sleep 5
  [ ! -e "$T/escaped" ] || fail_ 'a helper the run left outlived the verdict: the snapshot took the attributes of the caller'"'"'s variables'
  # The option is back on as a snapshot returns: one is taken of a plan's shell before the plan's
  # `exec`, and that shell goes on when the exec did not replace it.
  eq "$( shopt -s localvar_inherit; _shmutant_snapshot "$BASHPID" > /dev/null 2>&1; shopt -p localvar_inherit )" 'shopt -s localvar_inherit' 'a snapshot leaves localvar_inherit as it found it'
  # And it returns 1 when a line could not be written, under either setting: two descendants to
  # name (stand-ins), the first with a start and the second with none, so the line that fails is
  # followed by one that is skipped; then with somewhere to write.
  for u_n in -u -s; do
    eq "$( shopt "$u_n" localvar_inherit
           _shmutant_descendants() { printf '4242\n4343\n'; }; _shmutant_identity_table() { SHMUTANT_START[4242]=x; }
           _shmutant_snapshot "$BASHPID" >&- 2>/dev/null; echo "rc=$?"; _shmutant_snapshot "$BASHPID" > /dev/null 2>&1; echo "rc=$?" )" $'rc=1\nrc=0' "a snapshot says that a line could not be written (shopt $u_n localvar_inherit)"
  done
  # Under errexit such a snapshot ends its shell with that status, under either setting, and the
  # option is as the shell had it before it does: an EXIT handler, a plan's or a callback's, runs
  # under the setting it was written for.
  for u_n in -u -s; do
    # shellcheck disable=SC2016
    eq "$("$BASH" -c '. "$1" || exit 9
                     shopt "$2" localvar_inherit
                     _shmutant_descendants() { printf "4242\n4343\n"; }; _shmutant_identity_table() { SHMUTANT_START[4242]=x; }
                     trap "shopt -p localvar_inherit >&3" EXIT; set -e
                     _shmutant_snapshot "$$" >&- 2>/dev/null; echo not-reached >&3' _ "$SHMUTANT" "$u_n" 3>&1; echo "rc=$?")" \
       "shopt $u_n localvar_inherit"$'\n''rc=1' "a snapshot that failed under errexit ended its shell with status 1 and localvar_inherit as it was (shopt $u_n)"
  done
}

t_run_that_aborts_on_an_arithmetic_error_has_its_leftovers_recorded() {
  # #88: an arithmetic error in the callback drops the rest of the wrapper's commands and, with
  # them, the function whose names the wrapper declared: its EXIT trap then runs where the name
  # that held the record's descriptor is out of scope, and so does its exit function when an
  # EXIT trap of the callback's own calls it. Both carry the number itself, so what such a run
  # left running is still recorded and ended.
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  # shellcheck disable=SC2004
  aborting_run() { local v='1 +'; set -m; bash -c 'sleep 4; touch "$1/escaped"' _ "$T" & set +m; : $(( v )); bash "$1/test.sh"; }
  SHMUTANT_BASELINE=0 pool lbl "$T/wd" toy_prepare aborting_run
  eq "$(verdict_of a)" aborted 'a run that ended on an arithmetic error is one that aborted'
  hasnt "$ERR" 'Bad file descriptor' 'the wrapper'"'"'s last snapshot had its descriptor'
  # shellcheck disable=SC2004
  trapping_run() { local v='1 +'; trap 'exit 3' EXIT; set -m; bash -c 'sleep 4; touch "$1/escaped-exit"' _ "$T" & set +m; : $(( v )); bash "$1/test.sh"; }
  SHMUTANT_BASELINE=0 pool lbl "$T/wd2" toy_prepare trapping_run
  eq "$(verdict_of a)" aborted 'a run that ended on an arithmetic error and left through its own EXIT trap is one that aborted'
  hasnt "$ERR" 'Bad file descriptor' 'the wrapper'"'"'s exit function had its descriptor'
  sleep 5
  [ ! -e "$T/escaped" ] || fail_ 'a helper the run left outlived the verdict: the snapshot of a run that aborted was lost'
  [ ! -e "$T/escaped-exit" ] || fail_ 'a helper the run left outlived the verdict: the snapshot of a run that aborted and left through its own EXIT trap was lost'
}

t_cli_declares_under_no_localvar_inherit_of_its_environment() {
  # #88: the CLI's process can be handed localvar_inherit, and variables of the names it declares,
  # by a BASH_ENV file (or BASHOPTS). It turns the option off before its first declaration: a plan
  # path declared under an integer attribute would be an arithmetic error.
  mk_toy "$T/toy"
  cat > "$T/toy/plan.sh" <<'EOF'
prepare() { shmutant_copy_tree "$SHMUTANT_PLAN_DIR" "$1"; }
run() { bash "$1/test.sh"; }
shmutant_target lib.sh
shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
EOF
  printf 'shopt -s localvar_inherit\ndeclare -i plan=7 wd=7 line=7 marker=7 done_file=7\n' > "$T/env.sh"
  local out; out="$(BASH_ENV="$T/env.sh" bash "$SHMUTANT" run "$T/toy/plan.sh" --no-baseline --workdir "$T/wd" 2>"$T/e"; echo "rc=$?")"
  has "$out" 'rc=0' "the CLI ran its plan under a BASH_ENV that turned localvar_inherit on [$(head -n 2 "$T/e" | tr '\n' ';' | cut -c1-300)]"
  has "$out" $'\trow\tkilled\ta\t' 'and scored its row'
  # A plan can turn the option on as well, and the CLI's guard of its EXIT trap runs before each
  # of the plan's commands: the trap's text is kept in no name the plan could have given an
  # attribute.
  { printf 'shopt -s localvar_inherit\ndeclare -i t=7\n'; cat "$T/toy/plan.sh"; } > "$T/toy/plan-inherit.sh"
  out="$(bash "$SHMUTANT" run "$T/toy/plan-inherit.sh" --no-baseline --workdir "$T/wd2" 2>"$T/e2"; echo "rc=$?")"
  has "$out" 'rc=0' "the CLI ran a plan that turned localvar_inherit on and declared t an integer [$(head -n 2 "$T/e2" | tr '\n' ';' | cut -c1-300)]"
  has "$out" $'\trow\tkilled\ta\t' 'and scored its row'
}

# shellcheck disable=SC2034
t_watchdog_cancelled_at_its_start_signals_nothing_of_its_callers() {
  # #81: the watchdog's handler for its cancellation ends the watchdog's own sleep, by a name (`s`)
  # that the shell calling the pool may have set too. A run that returns before the watchdog's first
  # poll cancels it with no sleep started yet (here its first read, of how much older its runner is,
  # takes two seconds: starts are elapsed times, and the callback returns at once), and the handler
  # then signals nothing: a process the caller had named by `s` is still there.
  local bystander bid
  sleep 60 > /dev/null 2>&1 & bystander=$!
  bid="$(_shmutant_identity "$bystander" 2>/dev/null)"
  mkdir -p "$T/d"
  ( s="$bystander"; SHMUTANT_PROC=0; SHMUTANT_PS_LSTART=0
    eval "$(declare -f _shmutant_elapsed_gap | sed '1s/^_shmutant_elapsed_gap /_elapsed_gap_real /')"
    _shmutant_elapsed_gap() { : > "$T/gap"; sleep 2; _elapsed_gap_real "$@"; }
    cb() { : > "$T/returned"; }
    SHMUTANT_TIMEOUT=0 _shmutant_run_bounded "$T/d" cb "$T/d" sel ) > /dev/null 2>&1
  [ -e "$T/returned" ] || fail_ 'fixture: the callback never ran'
  [ -e "$T/gap" ] || fail_ 'fixture: the watchdog never read how much older its runner is'
  wait_gone "$bystander" "$bid" 1 && fail_ 'a watchdog cancelled before its first poll signalled a process its caller had named'
  # Through its job, which bash signals only while it has not reaped it.
  _shmutant_ps_end "$bystander"; wait "$bystander" 2>/dev/null
}

# shellcheck disable=SC2034
t_watchdog_hangup_stays_in_its_own_group() {
  # #83: a run's watchdog is a job of its runner's, in a process group of its own, and a hang-up taken
  # in that group stays there. bash sends SIGHUP to the process group it has recorded for the jobs of
  # a substitution that is hung up, and the watchdog reads its own group so that the one recorded is
  # its own and not its caller's. Witnessed by a snapshot of the watchdog's whose command substitution
  # holds a job (a stand-in, which writes its pid only once the job is started; a command
  # substitution, because that is the form that sends a hang-up on): hung up by a signal (`signal`), and
  # by the kernel, which hangs up and continues a stopped group whose last parent outside it is
  # killed, as a freeze of the worker's tree does to the watchdog's (`orphaned`). Neither this shell
  # (the run's caller) nor a process in its group is hung up.
  local how sib sibid hup="" held grp
  # A caller's shell is hung up here only when the watchdog leaks, which a mutation row does on
  # purpose: the suite's own diagnostics directory gets no snapshot of that.
  local SUITE_DIAG_DIR=""
  trap 'hup=1' HUP
  holding_snapshot() {
    eval "$(declare -f _shmutant_snapshot | sed '1s/^_shmutant_snapshot /_snapshot_real /')"
    _shmutant_snapshot() {
      # The watchdog's alone (`dog_self` is its own): the callback's shell takes a snapshot too.
      # In a command substitution, as the snapshot's own reads of the process table are.
      local held_out
      if [ -n "${dog_self:-}" ] && [ ! -e "$T/held" ]; then
        held_out="$(sleep 30 > /dev/null 2>&1 & builtin printf '%s\n' "$BASHPID" > "$T/held.part" && mv -f -- "$T/held.part" "$T/held"; wait)"
      fi
      _snapshot_real "$@"
    }
  }
  for how in signal orphaned; do
    rm -f "$T/held" "$T/held.part"; hup=""
    sleep 60 > /dev/null 2>&1 & sib=$!
    sibid="$(_shmutant_identity "$sib" 2>/dev/null)"
    if run_started "$T/$how" holding_snapshot; then
      if ! wait_for "$T/held"; then fail_ "$how: fixture: the watchdog took no snapshot"
      else
        held="$(cat "$T/held")"; grp="$(pgid_of "$held")" || grp=""
        if [ -z "$grp" ] || [ "$grp" = "$(pgid_of "$BASHPID")" ] || [ "$grp" = "$RUN_GRP" ]; then
          fail_ "$how: fixture: the watchdog's snapshot is not in a group of the watchdog's own (${grp:-unread})"
        else
          case "$how" in
            signal)   kill -HUP "$held" 2>/dev/null ;;
            orphaned) kill -STOP -- -"$grp" 2>/dev/null; kill -KILL "$RUN_RUNNER" 2>/dev/null ;;
          esac
          wait_gone "$held" "" 50 || fail_ "$how: fixture: the watchdog's snapshot was not hung up"
          [ -z "$hup" ] || fail_ "$how: a hang-up of the watchdog's group reached the shell that called the run"
          wait_gone "$sib" "$sibid" 1 && fail_ "$how: a hang-up of the watchdog's group reached a process in the caller's group"
        fi
      fi
      run_ended
    fi
    # Through its job, which bash signals only while it has not reaped it: the sleep may have been
    # hung up above, and its number given to another process since.
    _shmutant_ps_end "$sib"; wait "$sib" 2>/dev/null
  done
  trap - HUP
}

# shellcheck disable=SC2034
t_runner_cleanup_hangup_stays_out_of_its_callers_group() {
  # #119: what the runner starts after its run (the subshell _shmutant_kill_tree_twice runs the freeze
  # of what the run left in) starts in the runner's group, the caller's, and leads no group of its
  # own: one that did, started under job control, would carry the caller's group as the one bash
  # recorded for its jobs. Stopped from outside while a command substitution of it holds a job, as a
  # freeze of the run's tree does, and orphaned by the runner's KILL, such a group is hung up by the
  # kernel, and the substitution sends the hang-up on to the caller's group. Witnessed by a subshell
  # of the runner's cleanup that holds a job in a command substitution (a stand-in, which writes the
  # three pids only once the job is started; the job reads a FIFO this shell holds open, so it ends
  # only when it is ended): it is in the caller's group, and when it is stopped with its job and the
  # runner is then killed, neither this shell (the run's caller) nor a process in its group is hung up.
  local sib sibid hup="" psub sub job grp p hw gw
  local -a held_pairs=()
  # A caller's shell is hung up here only when the runner leaks, which a mutation row does on
  # purpose: the suite's own diagnostics directory gets no snapshot of that.
  local SUITE_DIAG_DIR=""
  trap 'hup=1' HUP
  holding_cleanup() {
    # The callback's `sleep 300` waits for a token instead, so it returns when this shell says, and no
    # number is signalled to end it.
    sleep() { if [ "${1:-}" = 300 ]; then IFS= read -r _ < "$T/go"; else command sleep "$@"; fi; }
    eval "$(declare -f _shmutant_kill_tree_twice | sed '1s/^_shmutant_kill_tree_twice /_kill_tree_twice_real /')"
    _shmutant_kill_tree_twice() {
      # The runner's alone (the watchdog's own freeze is not this one), in a subshell, as the
      # freeze's own work is.
      if [ "$BASHPID" = "${runner:-}" ] && [ ! -e "$T/held" ]; then
        ( p="$BASHPID"; held_out="$(command -p cat "$T/hold" > /dev/null 2>&1 & builtin printf '%s %s %s\n' "$p" "$BASHPID" "$!" > "$T/held.part" && mv -f -- "$T/held.part" "$T/held"; wait)" )
      fi
      _kill_tree_twice_real "$@"
    }
  }
  command -p mkfifo "$T/hold" "$T/go" || { fail_ 'fixture: no FIFO'; trap - HUP; return; }
  exec {hw}<>"$T/hold"
  # Beside this shell, in its group, a process that lives until it is ended or the FIFO released.
  command -p cat "$T/hold" > /dev/null 2>&1 & sib=$!
  sibid="$(_shmutant_identity "$sib" 2>/dev/null)"
  if run_started "$T/run" holding_cleanup; then
    # The callback returns, and the runner ends what it may have left. The token's FIFO stays open
    # until the end: closed before the callback opened it, it would take the token with it.
    exec {gw}<>"$T/go"; printf 'go\n' >&"$gw"
    if ! wait_for "$T/held"; then fail_ "fixture: the runner's cleanup started no subshell"
    else
      read -r psub sub job < "$T/held"
      # Each with its start, read while it certainly runs: the row has them hung up, and a number
      # given away since must not be signalled at the end.
      mapfile -t held_pairs < <(pairs_of "$psub" "$sub" "$job")
      grp="$(pgid_of "$psub")" || grp=""
      [ -n "$grp" ] && [ "$grp" = "$(pgid_of "$BASHPID")" ] \
        || fail_ "a subshell the runner started after its run leads a group of its own (${grp:-unread}), not the caller's"
      # Nothing is stopped unless all three can be ended by number afterwards: left stopped in this
      # group with the runner gone, no walk of the run's tree would reach them.
      if [ "${#held_pairs[@]}" -ne 3 ]; then
        fail_ "fixture: the start of a process the runner's cleanup holds could not be read"
      else
        for p in "$psub" "$sub" "$job"; do stop_shown "$p" || fail_ "fixture: $p could not be stopped"; done
        kill -KILL "$RUN_RUNNER" 2>/dev/null
        wait_gone "$RUN_RUNNER" "" 50 || fail_ "fixture: the runner outlived its KILL"
        # A group orphaned with members stopped is hung up and continued as the runner exits: a
        # command substitution still stopped was not, and one that was ends once it has sent the
        # hang-up on.
        [ -n "$(stopped_among "$sub")" ] || wait_gone "$sub" "" 50 || fail_ "fixture: the runner's command substitution was continued and did not end"
        [ -z "$hup" ] || fail_ "a hang-up of the runner's subshell reached the shell that called the run"
        wait_gone "$sib" "$sibid" 1 && fail_ "a hang-up of the runner's subshell reached a process in the caller's group"
      fi
    fi
    run_ended
    [ "${#held_pairs[@]}" -eq 0 ] || _shmutant_kill_tree KILL "" "${held_pairs[@]}"
  fi
  exec {hw}>&-
  [ -z "${gw:-}" ] || exec {gw}>&-
  # Through its job, which bash signals only while it has not reaped it.
  _shmutant_ps_end "$sib"; wait "$sib" 2>/dev/null
  trap - HUP
}

# shellcheck disable=SC2034
t_watchdog_gives_up_on_a_read_of_its_runner_that_stalls() {
  # #81: a ps that does not answer about the runner must not hold the watchdog: each read of its look
  # is given up on after a second and is then one that could not be made. So a runner killed while
  # those reads stall is still found gone, and the run ended (`gone`); a run whose runner is there is
  # still ended at its deadline (`deadline`); a watchdog whose first read, of how much older its
  # runner is, stalls still starts looking (`gap`, where starts are elapsed times); and a runner whose
  # read of its own start stalls still starts its run, whose watchdog then does without that start
  # (`start`, outside /proc, where that read is a ps). Nor must a snapshot of the run's descendants
  # that does not answer: the watchdog still finds a killed runner gone (`sample`: every read of the
  # whole table that its snapshots make). The ps that stalls is a sleep in its place, which the
  # read's own bound ends.
  local how
  local -a known=() STILL=()
  stalling_ps() {
    [ "$how" != gap ] || { SHMUTANT_PROC=0; SHMUTANT_PS_LSTART=0; }
    [ "$how" != start ] || SHMUTANT_PROC=0
    command() {
      if [ "${1:-}" = -p ] && [ "${2:-}" = ps ] && [ -e "$T/stall" ]; then
        case "$(cat "$T/stall"):$*" in
          runner:*" -p $(cat "$T/runner" 2>/dev/null)") builtin exec sleep 300 ;;
          # The watchdog's own first read alone: a freeze reads a gap of its own, under its own bound.
          gap:*) case " ${FUNCNAME[*]} " in *" _shmutant_elapsed_gap _shmutant_run_bounded "*) builtin exec sleep 300 ;; esac ;;
          # The runner's read of its own start alone: the holder's and the root's are read beside it.
          start:*) case " ${FUNCNAME[*]} " in *" _shmutant_identity _shmutant_run_bounded "*) [ "${!#}" != "${runner:-none}" ] || builtin exec sleep 300 ;; esac ;;
          # The watchdog's snapshots alone (`dog_self` is its own): the callback's shell takes one too.
          sample:"-p ps -A "*) [ -z "${dog_self:-}" ] || case " ${FUNCNAME[*]} " in *" _shmutant_snapshot "*) builtin exec sleep 300 ;; esac ;;
        esac
      fi
      builtin command "$@"
    }
  }
  for how in gone deadline gap start sample; do
    rm -f "$T/stall" "$T/runner"
    case "$how" in gap|start|sample) echo "$how" > "$T/stall" ;; esac
    if [ "$how" = deadline ]; then run_started "$T/$how" stalling_ps 5 || continue
    elif ! run_started "$T/$how" stalling_ps; then
      [ "$how" != start ] || fail_ 'start: a read of its own start that stalls kept the runner from starting its run'
      continue
    fi
    mapfile -t known < <(_shmutant_snapshot "$RUN_RUNNER")
    known+=("$RUN_HOLDER")
    case "$how" in gone|deadline) printf '%s\n' "$RUN_RUNNER" > "$T/runner"; echo runner > "$T/stall" ;; esac
    case "$how" in
      deadline)
        all_gone 150 "$RUN_KID" || fail_ "deadline: a read of the runner that stalls kept the run past its deadline: [$(looks_taken)]" ;;
      *)
        kill -KILL "$RUN_RUNNER" 2>/dev/null
        # Two reads of a snapshot that stalls are ten seconds before the watchdog looks again.
        if ! all_gone 300 "${known[@]}"; then
          fail_ "$how: a read that stalls kept the watchdog from ending the run of a killed runner (pid ppid pgid stat args): $(listed "${STILL[@]}") [$(looks_taken)]"
          _shmutant_kill_tree KILL "" "${STILL[@]}"
        fi ;;
    esac
    run_ended
    all_gone 50 "$RUN_KID" "$RUN_HOLDER" || fail_ "$how: fixture: the run was left behind: $(listed "${STILL[@]}")"
  done
}

# shellcheck disable=SC2034
t_watchdog_tells_a_clock_step_from_another_process_at_its_runners_number() {
  # #81: where a start is the clock less the elapsed time ps prints (no /proc, no lstart), a step of
  # the clock moves the runner's start, and the watchdog's own with it: the runner is still there and
  # the run is kept (`forward`, `back`, and `frozen`, a clock that stops, which moves a start a second
  # for each second that passes). Another process at the runner's number is younger than the runner
  # was: its start has moved and the watchdog's has not, so the runner has gone and the run is ended
  # (`reused`: what is read of the runner's number, its start and how much older it is than the
  # watchdog, is fifty seconds younger; the runner itself stays, to be told from). And one that was
  # already there when the watchdog first read how much older its runner is, is younger than the
  # watchdog itself: that gap vouches for nothing, and the run is ended (`replaced`).
  local how n
  local -a STILL=()
  eval "_real_now() $(declare -f _shmutant_now | sed 1d)"
  elapsed_starts() {
    SHMUTANT_PROC=0; SHMUTANT_PS_LSTART=0
    _shmutant_now() {
      local t c
      t="$(_real_now)"; c="$(cat "$T/clock" 2>/dev/null)"
      case "$c" in forward) t=$(( t + 10000000 )) ;; back) t=$(( t - 10000000 )) ;; ?*) t="$c" ;; esac
      printf '%s' "$t"
    }
    eval "$(declare -f _shmutant_identity | sed '1s/^_shmutant_identity /_identity_real /')"
    _shmutant_identity() {
      local id
      id="$(_identity_real "$@")" || return 1
      # replaced: only what the watchdog's look reads; the runner's own reading of its start stands.
      if [ "$1" = "$(cat "$T/younger" 2>/dev/null)" ] \
        || { [ -e "$T/usurped" ] && [ "${FUNCNAME[1]}" = _shmutant_holder_state ] && [ "$1" = "${runner:-}" ]; }; then
        id="${id%%+*}"; id="e$(( ${id#e} + 50 ))"
      fi
      printf '%s' "$id"
    }
    eval "$(declare -f _shmutant_elapsed_gap | sed '1s/^_shmutant_elapsed_gap /_elapsed_gap_real /')"
    _shmutant_elapsed_gap() {
      local g
      g="$(_elapsed_gap_real "$@")" || return 1
      if [ -e "$T/usurped" ] || [ "$1" = "$(cat "$T/younger" 2>/dev/null)" ]; then g=$(( g - 50 )); fi
      printf '%s' "$g"
    }
  }
  for how in forward back frozen reused replaced; do
    rm -f "$T/clock" "$T/younger" "$T/usurped"
    [ "$how" != replaced ] || : > "$T/usurped"
    run_started "$T/$how" elapsed_starts || continue
    # One look with the clock as it was and the runner its own, at least.
    looks_reach 1 || fail_ "$how: fixture: the watchdog took no look for its runner"
    case "$how" in
      forward|back) echo "$how" > "$T/clock" ;;
      frozen) _real_now > "$T/clock.now"; mv "$T/clock.now" "$T/clock" ;;
      reused) printf '%s\n' "$RUN_RUNNER" > "$T/younger" ;;
    esac
    n="$(looks_n)"
    if [ "$how" = reused ] || [ "$how" = replaced ]; then
      all_gone 100 "$RUN_KID" || fail_ "$how: the watchdog took another process at its runner's number for its runner, and kept the run: [$(looks_taken)]"
    # Eight looks are four seconds or more: a frozen clock has by then moved the start past the second
    # two readings of it may differ by.
    elif looks_reach $(( n + 8 )); then
      all_gone 1 "$RUN_KID" && fail_ "$how: the run of a runner whose start moved with the clock has ended"
    elif runner_missed; then fail_ "$how: the watchdog took a runner whose start moved with the clock for gone: [$(looks_taken)]"
    else fail_ "$how: fixture: the watchdog stopped looking for its runner"
    fi
    run_ended
    all_gone 50 "$RUN_KID" "$RUN_HOLDER" || fail_ "$how: fixture: the run was left behind: $(listed "${STILL[@]}")"
  done
}

# shellcheck disable=SC2034
t_interrupted_freeze_does_not_leave_the_holder_stopped() {
  # A freeze stops the run's whole group, holder included, and sends KILL only at the end. When the
  # process doing it is killed in between (an outer timeout reaching an inner run), the holder must
  # not be left stopped: no tree walk reaches it, and a stopped process never sees end-of-file. The
  # killer is killed at the freeze itself, after the holder was let go. (Killed before that, while the
  # members of the stopped group are being told to the guard, it leaves the holder stopped for the guard
  # to end with the group.) Its guard, which would end the group, does nothing here: the holder's own
  # CONT is what is tested.
  local point outer grp holder holderid
  # shellcheck disable=SC2043  # one kill point now; its body still steps to the next on a fixture failure
  for point in _shmutant_freeze_from; do
    mkdir -p "$T/$point"; rm -f "$T/started"
    ( exec {vf}>|"$T/$point/chan"; SHMUTANT_VERDICT_FD="$vf"
      cb() { : > "$T/started"; sleep 30; }
      SHMUTANT_TIMEOUT=0 _shmutant_run_bounded "$T/$point" cb "$T/$point" sel ) > /dev/null 2>&1 & outer=$!
    wait_for "$T/started" || { fail_ "$point: the callback never started"; _shmutant_kill_tree KILL "$outer" "$outer:"; wait "$outer" 2>/dev/null; continue; }
    read -r _ grp holder holderid < <(awk '$1 == "group" { print; exit }' "$T/$point/chan")
    if [ -z "$holder" ] || ! kill -0 "$holder" 2>/dev/null; then fail_ "$point: no live holder was published"; _shmutant_kill_tree KILL "$outer" "$outer:"; wait "$outer" 2>/dev/null; continue; fi
    { ( _shmutant_guard() { printf 'ready %s\n' "$BASHPID"; command -p cat > /dev/null; }
        eval "$point() { kill -KILL \"\$BASHPID\"; }"; _shmutant_kill_tree_twice -g "$grp" "$grp:" ); } > /dev/null 2>&1
    # Read now, before the run is ended: once its group is orphaned the kernel may continue or hang up a
    # stopped holder by itself, which would hide one this freeze left stopped.
    case "$(command -p ps -o stat= -p "$holder" 2>/dev/null)" in
      *T*) fail_ "$point: the interrupted freeze left the holder stopped" ;;
    esac
    _shmutant_kill_tree KILL "$outer" "$outer:"; wait "$outer" 2>/dev/null
    wait_gone "$holder" || { fail_ "$point: the holder was left behind (state $(ps -o stat= -p "$holder" 2>/dev/null | tr -d ' '))"; kill -KILL "$holder" 2>/dev/null; }
  done
}

# shellcheck disable=SC2034
t_freeze_killed_before_its_kill_leaves_nothing_stopped() {
  # #47: the shell freezing a tree is killed after it has stopped something and before its KILL, as a
  # supervisor's KILL to the tree that started it lands there. What it stopped must not stay stopped:
  # its guard KILLs every process it was told of that is still the one recorded (the root, its
  # children, a victim outside the root's tree), and nothing is left stopped. Each kill point is a
  # function only the freezing shell calls (the guard shares the rest): before the children are
  # stopped, after, and at the KILL itself, by when everything was. The tree ignores HUP, as a
  # nohup'd child does: a group orphaned with members stopped (its leader killed by the guard) is
  # hung up and continued by the kernel, which would otherwise end a child the guard missed.
  local point root vic vid i k left
  local -a kids=() gone=() known=()
  for point in _shmutant_freeze_from _shmutant_frozen_only _shmutant_kill_tree; do
    set -m
    sh -c 'trap "" HUP; sleep 60 & sleep 60 & wait' < /dev/null > /dev/null 2>&1 & root=$!
    sleep 60 > /dev/null 2>&1 & vic=$!
    set +m
    # not this shell's jobs: bash would report each one killed on stderr; still reaped as they end
    disown "$root" "$vic"
    for (( i = 0; i < 50; i++ )); do mapfile -t kids < <(_shmutant_descendants "$root"); [ "${#kids[@]}" -lt 2 ] || break; sleep 0.1; done
    [ "${#kids[@]}" -ge 2 ] || fail_ "$point: fixture: the root never started its children"
    vid="$(_shmutant_identity "$vic")"; mapfile -t known < <(pairs_of "$root" "${kids[@]}")
    ( eval "$point() { kill -KILL \"\$BASHPID\"; }"; _shmutant_kill_tree_twice "$root" "$vic:$vid" ) > /dev/null 2>&1
    case "$point" in
      _shmutant_freeze_from) gone=("$root") ;;
      _shmutant_frozen_only) gone=("$root" "${kids[@]}") ;;
      *)                     gone=("$root" "${kids[@]}" "$vic") ;;
    esac
    left="$(none_stopped 50 "$root" "${kids[@]}" "$vic")" || fail_ "$point: the freezing shell's death left [$left] stopped"
    for k in "${gone[@]}"; do wait_gone "$k" "" 30 || fail_ "$point: $k, stopped before the freezing shell died, was not killed"; done
    end_group "$root" "${known[@]}"; end_group "$vic" "$vic:$vid"
    for k in "$root" "${kids[@]}" "$vic"; do wait_gone "$k" "" 30; done
  done
}

# shellcheck disable=SC2034
t_freeze_of_a_run_group_killed_partway_ends_the_group() {
  # #47 with the run's group held: the freezing shell is killed after its group stop and before its
  # KILL (before it has told the guard the group's members, before it has continued the holder, at
  # the freeze, and at the KILL). A process the run reparented out of every tree walk is reached only
  # through the group, and the holder waits on it until it ends: the guard must KILL the group,
  # holder included, so neither is left behind.
  local point outer grp holder holderid orphan oid left
  for point in _shmutant_guard_members kill _shmutant_freeze_from _shmutant_kill_tree; do
    mkdir -p "$T/$point"; rm -f "$T/started" "$T/orphan.pid"
    ( exec {vf}>|"$T/$point/chan"; SHMUTANT_VERDICT_FD="$vf"
      cb() { ( sleep 60 & echo "$!" > "$T/orphan.pid" ); : > "$T/started"; sleep 60; }
      SHMUTANT_TIMEOUT=0 _shmutant_run_bounded "$T/$point" cb "$T/$point" sel ) > /dev/null 2>&1 & outer=$!
    if ! wait_for "$T/started" || ! wait_for "$T/orphan.pid"; then
      fail_ "$point: the callback never started"; _shmutant_kill_tree KILL "$outer" "$outer:"; wait "$outer" 2>/dev/null; continue
    fi
    orphan="$(cat "$T/orphan.pid")"; oid="$(_shmutant_identity "$orphan")"
    read -r _ grp holder holderid < <(awk '$1 == "group" { print; exit }' "$T/$point/chan")
    if [ -z "$holder" ] || ! kill -0 "$holder" 2>/dev/null; then
      fail_ "$point: no live holder was published"; _shmutant_kill_tree KILL "$outer" "$outer:"; wait "$outer" 2>/dev/null
      _shmutant_kill_tree KILL "" "$orphan:$oid"; continue
    fi
    if [ "$point" = kill ]; then
      # between the group stop and the holder's CONT: the holder itself is still stopped
      { ( kill() { if [ "${1:-}" = -CONT ] && [ "${2:-}" = "$holder" ]; then builtin kill -KILL "$BASHPID"; fi; builtin kill "$@"; }
          _shmutant_kill_tree_twice -g "$grp" "$grp:" ); } > /dev/null 2>&1
    else
      { ( eval "$point() { kill -KILL \"\$BASHPID\"; }"; _shmutant_kill_tree_twice -g "$grp" "$grp:" ); } > /dev/null 2>&1
    fi
    left="$(none_stopped 50 "$holder" "$orphan")" || fail_ "$point: the freezing shell's death left [$left] stopped"
    wait_gone "$orphan" "$oid" 30 || fail_ "$point: the run's process outside every tree walk outlived the freeze"
    wait_gone "$holder" "$holderid" 30 || fail_ "$point: the run's holder was left behind"
    _shmutant_kill_tree KILL "$outer" "$outer:"; wait "$outer" 2>/dev/null
    _shmutant_kill_tree KILL "" "$orphan:$oid" "$holder:$holderid"
    wait_gone "$orphan" "$oid"; wait_gone "$holder" "$holderid"
  done
}

# shellcheck disable=SC2034
t_pool_killed_while_its_abort_freezes_leaves_nothing_stopped() {
  # #47's field path: a caller TERMs a running pool, and while the pool's abort is freezing its runs
  # (two at once, each through a guard of its own) it KILLs the process tree it started, and its
  # group. A process each run reparented out of that tree (still in the run's group) and each run's
  # holder are out of the caller's reach: the guards of the interrupted freezes must end them, rather
  # than leave the one stopped and the other waiting on it.
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  shmutant_mut 'b' '$1 + $2' '$1 * $2' 'add-works'
  # The orphan ignores HUP: the caller's KILL orphans the run's group, and the kernel hangs up and
  # continues a group orphaned with members stopped, which would end it whatever the guard did.
  orphan_run() { ( trap '' HUP; sleep 60 & echo "$!" >> "$T/orphans" ); echo x >> "$T/started"; sleep 60; }
  local pp ppid o g i members="" ok=0
  local -a orphans=() grps=() opairs=()
  # The caller's KILL: the tree the pool started, then its group, through the pool itself (#49). The
  # pool is stopped and shown to be the process started before its tree is walked or its group
  # signalled (end_group). A pool that ended and was reaped (bash reaps a background job by itself,
  # waited for or not) may have given its number away: then nothing is sent by it, and a stop that
  # reached another process at it is let go. 1 when nothing was sent.
  caller_kill() {
    local sent=1
    if kill -STOP "$pp" 2>/dev/null && _shmutant_alive_since "$pp" "$ppid"; then
      _shmutant_kill_tree KILL "$pp"; end_group "$pp" "$pp:$ppid"; sent=0
    else kill -CONT "$pp" 2>/dev/null
    fi
    wait "$pp" 2>/dev/null
    return "$sent"
  }
  # Made before the pool starts: a callback may write its line before this shell runs again.
  : > "$T/started"; : > "$T/freezing"
  # Each abort freeze blocks once it has stopped its worker and its run's group (no other freeze runs
  # here: there is no deadline, and no run returns), so the KILL lands mid-freeze.
  set -m
  ( _shmutant_freeze_from() { echo x >> "$T/freezing"; sleep 60; }
    SHMUTANT_JOBS=2 SHMUTANT_BASELINE=0 SHMUTANT_TIMEOUT=0 shmutant_pool lbl "$T/wd" toy_prepare orphan_run ) < /dev/null > /dev/null 2>&1 & pp=$!
  set +m
  ppid="$(_shmutant_identity "$pp" 2>/dev/null)" || ppid=""
  # With no start to tell the pool by, nothing is sent by its number or to its group: a check of bash's
  # job table with a signal after it leaves an instant in which it could be reaped and its number given
  # away (#49). What it leaves is the suite's sweep's, which ends each leftover by the identity it was
  # seen with.
  [ -n "$ppid" ] || { fail_ 'fixture: the start of the pool could not be read, so nothing can be sent to it or its group'; return; }
  for (( i = 0; i < 100; i++ )); do [ "$(wc -l < "$T/started")" -ge 2 ] && { ok=1; break; }; sleep 0.1; done
  mapfile -t orphans < "$T/orphans" 2>/dev/null
  mapfile -t opairs < <(pairs_of "${orphans[@]}")
  if [ "$ok" = 0 ] || [ "${#orphans[@]}" -lt 2 ]; then
    fail_ 'the two runs never started'; caller_kill
    [ "${#opairs[@]}" -eq 0 ] || _shmutant_kill_tree KILL "" "${opairs[@]}"; return
  fi
  # Each run's group, read whole: a pgid that could not be read would make the check below vacuous.
  for o in "${orphans[@]}"; do
    if ! g="$(pgid_of "$o")"; then
      fail_ "fixture: the group of a run's orphan ($o) could not be read"
      caller_kill
      [ "${#opairs[@]}" -eq 0 ] || _shmutant_kill_tree KILL "" "${opairs[@]}"; return
    fi
    grps+=("$g")
  done
  kill -TERM "$pp"
  ok=0; for (( i = 0; i < 100; i++ )); do [ "$(wc -l < "$T/freezing")" -ge 2 ] && { ok=1; break; }; sleep 0.1; done
  [ "$ok" = 1 ] || fail_ 'the abort never reached both freezes'
  caller_kill || fail_ 'fixture: the pool was no longer the process started, so the caller'"'"'s KILL was not sent'
  for g in "${grps[@]}"; do
    for (( i = 0; i < 50; i++ )); do
      members="$(group_members "$g")" || { members=""; fail_ "the process table could not be read, so whether the run's group ended is unverified"; break; }
      [ -n "$members" ] || break; sleep 0.1
    done
    if [ -n "$members" ]; then
      fail_ "a run's group outlived the caller's KILL: $(command -p ps -o pid= -o ppid= -o stat= -o args= -p "$(printf '%s' "$members" | paste -sd, -)" 2>/dev/null | tr '\n' ';' | cut -c1-300)"
      end_group "$g" "${opairs[@]}"
    fi
  done
  for o in "${opairs[@]}"; do wait_gone "${o%%:*}" "${o#*:}" || fail_ "a run's orphan (${o%%:*}) outlived the caller's KILL"; done
}

t_pgid_of_refuses_a_group_it_cannot_read() {
  # #49: a process group read by a ps that failed, whatever it printed, or as anything but a positive
  # number, is no group: the units that look for a run's group by it would otherwise find nothing in an
  # empty one and pass. Fault-injected: ps printing nothing, printing a group and then failing, and
  # printing 0. A real read of this shell's own group passes.
  local how out
  for how in empty failed zero; do
    out="$( command() {
              if [ "${1:-}" = -p ] && [ "${2:-}" = ps ]; then
                case "$how" in empty) return 0 ;; failed) printf ' 4242\n'; return 1 ;; zero) printf '    0\n'; return 0 ;; esac
              fi
              builtin command "$@"; }
            pgid_of "$BASHPID" && printf 'read' )"
    eq "$out" '' "$how: a group that could not be read was taken for one"
  done
  out="$(pgid_of "$BASHPID")" || fail_ 'the group of this shell could not be read'
  [[ "$out" =~ ^[1-9][0-9]*$ ]] || fail_ "the group of this shell read as [$out]"
}

# shellcheck disable=SC2034
t_freeze_without_a_guard_stops_nothing() {
  # #47: with no guard running, nothing may be stopped (a shell killed partway would leave it stopped
  # for good): the tree is KILLed as it stands, and the end is reported unsettled.
  local root i k u
  local -a kids=() known=()
  set -m; sh -c 'sleep 60 & sleep 60 & wait' < /dev/null > /dev/null 2>&1 & root=$!; set +m
  disown "$root"
  for (( i = 0; i < 50; i++ )); do mapfile -t kids < <(_shmutant_descendants "$root"); [ "${#kids[@]}" -lt 2 ] || break; sleep 0.1; done
  [ "${#kids[@]}" -ge 2 ] || fail_ 'fixture: the root never started its children'
  mapfile -t known < <(pairs_of "$root" "${kids[@]}")
  : > "$T/unsettled"; exec {u}>>"$T/unsettled"
  ( _shmutant_guard_open() { return 1; }
    kill() { case " $* " in *' -STOP '*) printf '%s\n' "$*" >> "$T/stops" ;; esac; builtin kill "$@"; }
    SHMUTANT_UNSETTLED_FD="$u" _shmutant_kill_tree_twice "$root" ) 2>/dev/null
  exec {u}>&-
  [ ! -s "$T/stops" ] || fail_ "a freeze with no guard stopped [$(tr '\n' ';' < "$T/stops")]"
  grep -qx unsettled "$T/unsettled" || fail_ 'a tree killed without a freeze was not reported unsettled'
  for k in "$root" "${kids[@]}"; do wait_gone "$k" "" 30 || fail_ "$k was not killed"; done
  end_group "$root" "${known[@]}"
}

# shellcheck disable=SC2034
t_freeze_whose_guard_went_stops_nothing_more() {
  # #47: a guard that goes partway (killed here once the root is stopped) can be told nothing more,
  # so no stop is sent after it, the freeze is reported unsettled, and the KILL still reaches the
  # tree and the victim it could not freeze.
  local root vic vid i k u g
  local -a kids=() known=()
  set -m
  sh -c 'sleep 60 & sleep 60 & wait' < /dev/null > /dev/null 2>&1 & root=$!
  sleep 60 > /dev/null 2>&1 & vic=$!
  set +m
  disown "$root" "$vic"
  for (( i = 0; i < 50; i++ )); do mapfile -t kids < <(_shmutant_descendants "$root"); [ "${#kids[@]}" -lt 2 ] || break; sleep 0.1; done
  [ "${#kids[@]}" -ge 2 ] || fail_ 'fixture: the root never started its children'
  vid="$(_shmutant_identity "$vic")"; mapfile -t known < <(pairs_of "$root" "${kids[@]}")
  : > "$T/unsettled"; exec {u}>>"$T/unsettled"
  ( eval "$(declare -f _shmutant_guard | sed '1s/^_shmutant_guard /_shmutant_guard_real /')"
    eval "$(declare -f _shmutant_freeze_from | sed '1s/^_shmutant_freeze_from /_shmutant_freeze_from_real /')"
    _shmutant_guard() { printf '%s\n' "$BASHPID" > "$T/guard.pid"; _shmutant_guard_real; }
    _shmutant_freeze_from() {
      if [ ! -e "$T/guard.gone" ]; then
        g="$(cat "$T/guard.pid")"; builtin kill -KILL "$g"; wait_gone "$g" "" 30; : > "$T/guard.gone"
      fi
      _shmutant_freeze_from_real
    }
    kill() { [ ! -e "$T/guard.gone" ] || case " $* " in *' -STOP '*) printf '%s\n' "$*" >> "$T/stops" ;; esac; builtin kill "$@"; }
    SHMUTANT_UNSETTLED_FD="$u" _shmutant_kill_tree_twice "$root" "$vic:$vid" ) 2>/dev/null
  exec {u}>&-
  [ -e "$T/guard.gone" ] || fail_ 'fixture: the guard was never killed'
  [ ! -s "$T/stops" ] || fail_ "a stop was sent after the guard had gone: [$(tr '\n' ';' < "$T/stops")]"
  grep -qx unsettled "$T/unsettled" || fail_ 'a freeze whose guard went was not reported unsettled'
  for k in "$root" "${kids[@]}" "$vic"; do wait_gone "$k" "" 30 || fail_ "$k was not killed"; done
  end_group "$root" "${known[@]}"; end_group "$vic" "$vic:$vid"
}

# shellcheck disable=SC2034
t_freeze_guard_is_out_of_reach_and_gone_at_the_end() {
  # #47: the guard is running before the first stop, in a process group of its own and outside the
  # tree of every shell above it, so neither a group kill nor a tree walk aimed at them reaches it; it
  # ignores INT, TERM and HUP; and it has gone by the time the freeze returns (it lingers here, after
  # standing down, so a freeze that did not wait for it would return with it still running). The
  # caller has errexit and nounset on.
  local root i me=$BASHPID g st
  local -a kids=() known=()
  set -m; sh -c 'sleep 60 & sleep 60 & wait' < /dev/null > /dev/null 2>&1 & root=$!; set +m
  disown "$root"
  for (( i = 0; i < 50; i++ )); do mapfile -t kids < <(_shmutant_descendants "$root"); [ "${#kids[@]}" -lt 2 ] || break; sleep 0.1; done
  mapfile -t known < <(pairs_of "$root" "${kids[@]}")
  ( eval "$(declare -f _shmutant_guard | sed '1s/^_shmutant_guard /_shmutant_guard_real /')"
    eval "$(declare -f _shmutant_freeze_from | sed '1s/^_shmutant_freeze_from /_shmutant_freeze_from_real /')"
    _shmutant_guard() { printf '%s\n' "$BASHPID" > "$T/guard.pid"; _shmutant_guard_real; sleep 0.5; }
    _shmutant_freeze_from() {
      local g; g="$(cat "$T/guard.pid")"
      { printf 'pgid %s\n' "$(command -p ps -o pgid= -p "$g" | tr -d ' ')"
        if _shmutant_descendants "$me" | grep -x "$g" > /dev/null; then echo reachable; fi
        builtin kill -INT "$g"; builtin kill -TERM "$g"; builtin kill -HUP "$g"; sleep 0.3
        if kill -0 "$g" 2>/dev/null; then echo alive; fi
      } > "$T/guard.state"
      _shmutant_freeze_from_real
    }
    # called with the caller's errexit and nounset on: the freeze must still run to its end
    set -eu
    _shmutant_kill_tree_twice "$root"
    : > "$T/returned" ) > /dev/null 2>&1
  [ -e "$T/returned" ] || fail_ 'a caller with errexit and nounset on did not get past the freeze'
  g="$(cat "$T/guard.pid" 2>/dev/null)"
  [ -n "$g" ] || { fail_ 'fixture: the guard never recorded itself'; end_group "$root" "${known[@]}"; return; }
  st="$(command -p ps -o stat= -p "$g" 2>/dev/null)"
  case "$st" in ''|*Z*) ;; *) fail_ "the guard was still running when the freeze returned ($st)"; kill -KILL "$g" 2>/dev/null ;; esac
  eq "$(sed -n 's/^pgid //p' "$T/guard.state")" "$g" 'the guard leads a process group of its own'
  if grep -qx reachable "$T/guard.state"; then fail_ 'the guard was within the tree of the shell above the freeze'; fi
  grep -qx alive "$T/guard.state" || fail_ 'INT, TERM or HUP ended the guard'
  for i in "$root" "${kids[@]}"; do wait_gone "$i" "" 30 || fail_ "$i was not killed"; done
  end_group "$root" "${known[@]}"
}

# shellcheck disable=SC2034
t_freeze_guard_not_seen_to_end_is_killed() {
  # #47: the end of a freeze waits for its guard to go, but end-of-file and a read that failed look
  # alike, and a wait that runs out proves nothing: whatever the read said, a guard still running is
  # killed, so nothing of the freeze outlives the call, and a wait that ran out is reported; one that
  # cannot be identified is reported, never killed by number alone. The guard lingers here after
  # standing down; the report descriptor is closed first, then the wait is made to run out, then also
  # the guard's identity cannot be read.
  local how root i g gid gh st e
  local -a kids=() helpers=() known=()
  for how in closed timeout unidentified; do
    rm -f "$T/guard.pid" "$T/guard.helper" "$T/err" "$T/kills"; helpers=()
    set -m; sh -c 'sleep 60 & sleep 60 & wait' < /dev/null > /dev/null 2>&1 & root=$!; set +m
    disown "$root"
    for (( i = 0; i < 50; i++ )); do mapfile -t kids < <(_shmutant_descendants "$root"); [ "${#kids[@]}" -lt 2 ] || break; sleep 0.1; done
    mapfile -t known < <(pairs_of "$root" "${kids[@]}")
    ( exec {err_fd}>"$T/err"
      eval "$(declare -f _shmutant_guard | sed '1s/^_shmutant_guard /_shmutant_guard_real /')"
      eval "$(declare -f _shmutant_guard_close | sed '1s/^_shmutant_guard_close /_shmutant_guard_close_real /')"
      eval "$(declare -f _shmutant_alive_since | sed '1s/^_shmutant_alive_since /_shmutant_alive_since_real /')"
      # With nothing to tell the guard by (`unidentified`), it is reported, never killed by number alone.
      _shmutant_alive_since() {
        if [ -n "${RUN_OUT:-}" ] && [ "$how" = unidentified ]; then return 1; fi
        _shmutant_alive_since_real "$@"
      }
      # It lingers starting child after child, as one stalled in process listings would: a child it
      # started, or starts while it is being killed, must not outlive it either. The first is started
      # at once: the end of the freeze stops the guard as soon as it looks at it.
      _shmutant_guard() { printf '%s\n' "$BASHPID" > "$T/guard.pid"
        sleep 5 & printf '%s\n' "$!" >> "$T/guard.helper"
        _shmutant_guard_real
        local n; for (( n = 0; n < 100; n++ )); do sleep 5 & printf '%s\n' "$!" >> "$T/guard.helper"; sleep 0.05; done; }
      # Every KILL sent is logged, and sent.
      kill() { [ "${1:-}" != -KILL ] || printf '%s\n' "$*" >> "$T/kills"; builtin kill "$@"; }
      if [ "$how" = closed ]; then
        # shellcheck disable=SC2154  # guard_r is the freeze's own, by dynamic scope
        _shmutant_guard_close() { exec {guard_r}<&-; RUN_OUT=1 _shmutant_guard_close_real; }
      else
        read() { if [ -n "${RUN_OUT:-}" ] && [ "${1:-}" = -t ] && [ "${2:-}" = 30 ]; then return 142; fi; builtin read "$@"; }
        _shmutant_guard_close() { RUN_OUT=1 _shmutant_guard_close_real; }
      fi
      _shmutant_kill_tree_twice "$root" ) < /dev/null > /dev/null 2>&1
    g="$(cat "$T/guard.pid" 2>/dev/null)"; gh=""; [ ! -s "$T/guard.helper" ] || mapfile -t helpers < "$T/guard.helper"
    e="$(cat "$T/err" 2>/dev/null)"
    if [ -z "$g" ]; then fail_ "$how: fixture: the guard never recorded itself"
    elif [ "$how" = unidentified ]; then
      has "$e" "pid $g) could not be confirmed ended" "$how: a guard that could not be identified is reported"
      kill -0 "$g" 2>/dev/null || fail_ "$how: a guard that could not be identified was killed by number"
      # ...and never stopped, which nothing would undo should the freezing shell be killed next.
      case "$(command -p ps -o stat= -p "$g" 2>/dev/null)" in *T*) fail_ "$how: a guard that could not be identified was left stopped" ;; esac
      # Its children are in the group it leads, so they end with it.
      gid="$(_shmutant_identity "$g" 2>/dev/null)"; end_group "$g" "$g:$gid"; wait_gone "$g" "$gid"
    else
      st="$(command -p ps -o stat= -p "$g" 2>/dev/null)"
      case "$st" in ''|*Z*) ;; *) fail_ "$how: the guard was still running when the freeze returned ($st)"; kill -KILL "$g" 2>/dev/null ;; esac
      # #53: through the group it leads, never by its number as well: that KILL may already have ended it
      # and freed the number for another process.
      grep -qx -- "-KILL -- -$g" "$T/kills" 2>/dev/null || fail_ "$how: the guard was not killed through its group: [$(tr '\n' ';' < "$T/kills" 2>/dev/null)]"
      if awk -v g="$g" '$1 == "-KILL" { for (i = 2; i <= NF; i++) if ($i == g) f = 1 } END { exit !f }' "$T/kills" 2>/dev/null; then
        fail_ "$how: the guard was killed by its number: [$(tr '\n' ';' < "$T/kills")]"
      fi
      if [ "${#helpers[@]}" -eq 0 ]; then fail_ "$how: fixture: the guard started no child"
      else
        for gh in "${helpers[@]}"; do
          st="$(command -p ps -o stat= -p "$gh" 2>/dev/null)"
          case "$st" in ''|*Z*) ;; *) fail_ "$how: a child the guard started outlived it ($st)"; kill -KILL "$gh" 2>/dev/null ;; esac
        done
      fi
    fi
    if [ "$how" = timeout ]; then has "$e" 'did not end within 30 seconds' "$how: says so"; fi
    for i in "$root" "${kids[@]}"; do wait_gone "$i" "" 30 || fail_ "$how: $i was not killed"; done
    end_group "$root" "${known[@]}"
  done
}

# shellcheck disable=SC2034
t_freeze_guard_that_does_not_answer_is_not_trusted() {
  # #47: a guard that does not answer its handshake, within its bound or in its words (`ready <pid>`,
  # then `up` from the coprocess), is no guard: nothing is stopped, the tree is killed as it stands,
  # the end is reported unsettled, and neither the guard nor its coprocess is left running.
  local how root i k u g
  local -a kids=() known=()
  for how in silent wordless; do
    rm -f "$T/guard.pid" "$T/stops" "$T/unsettled"
    set -m; sh -c 'sleep 60 & sleep 60 & wait' < /dev/null > /dev/null 2>&1 & root=$!; set +m
    disown "$root"
    for (( i = 0; i < 50; i++ )); do mapfile -t kids < <(_shmutant_descendants "$root"); [ "${#kids[@]}" -lt 2 ] || break; sleep 0.1; done
    mapfile -t known < <(pairs_of "$root" "${kids[@]}")
    : > "$T/unsettled"; exec {u}>>"$T/unsettled"
    ( eval "$(declare -f _shmutant_guard | sed '1s/^_shmutant_guard /_shmutant_guard_real /')"
      eval "$(declare -f _shmutant_guard_open | sed '1s/^_shmutant_guard_open /_shmutant_guard_open_real /')"
      if [ "$how" = silent ]; then
        # the handshake's wait runs out before the guard says anything
        _shmutant_guard() { printf '%s\n' "$BASHPID" > "$T/guard.pid"; command -p cat > /dev/null; }
        read() { if [ -n "${RUN_OUT:-}" ] && [ "${1:-}" = -t ] && [ "${2:-}" = 30 ]; then return 142; fi; builtin read "$@"; }
        _shmutant_guard_open() { RUN_OUT=1 _shmutant_guard_open_real; }
      else
        # it answers, but not with its pid
        _shmutant_guard() { printf '%s\n' "$BASHPID" > "$T/guard.pid"; printf 'ready\n'; command -p cat > /dev/null; }
      fi
      kill() { case " $* " in *' -STOP '*) printf '%s\n' "$*" >> "$T/stops" ;; esac; builtin kill "$@"; }
      SHMUTANT_UNSETTLED_FD="$u" _shmutant_kill_tree_twice "$root" ) < /dev/null > /dev/null 2>&1
    exec {u}>&-
    [ ! -s "$T/stops" ] || fail_ "$how: a freeze whose guard did not answer stopped [$(tr '\n' ';' < "$T/stops")]"
    grep -qx unsettled "$T/unsettled" || fail_ "$how: a tree killed without a freeze was not reported unsettled"
    for k in "$root" "${kids[@]}"; do wait_gone "$k" "" 30 || fail_ "$how: $k was not killed"; done
    g="$(cat "$T/guard.pid" 2>/dev/null)"
    if [ -z "$g" ]; then fail_ "$how: fixture: the guard never recorded itself"
    else wait_gone "$g" "" 30 || { fail_ "$how: the guard that did not answer was left running"; kill -KILL "$g" 2>/dev/null; }
    fi
    end_group "$root" "${known[@]}"
  done
}

# shellcheck disable=SC2034
t_guard_acts_while_a_helper_of_its_freezer_holds_the_records() {
  # #47, #48: a helper subshell of the freezing shell (a process listing in a command substitution)
  # inherits the guard's records and keeps them open after the freezing shell is killed, so their end
  # never comes while it runs. The guard also looks for the freezing shell itself, and ends what was
  # stopped within seconds, whatever the helper does. The helper here is stopped, and stays so until the
  # unit ends it.
  local root i fz hp
  local -a kids=() known=()
  set -m; sh -c 'sleep 60 & sleep 60 & wait' < /dev/null > /dev/null 2>&1 & root=$!; set +m
  disown "$root"
  for (( i = 0; i < 50; i++ )); do mapfile -t kids < <(_shmutant_descendants "$root"); [ "${#kids[@]}" -lt 2 ] || break; sleep 0.1; done
  mapfile -t known < <(pairs_of "$root" "${kids[@]}")
  ( eval "$(declare -f _shmutant_freeze_from | sed '1s/^_shmutant_freeze_from /_shmutant_freeze_from_real /')"
    # the root is stopped by now; the listing that follows blocks, holding the records open
    _shmutant_freeze_from() { printf '%s\n' "$BASHPID" > "$T/freezer.pid"; _shmutant_freeze_from_real; }
    # `; :` keeps it a shell: a last command alone would be exec'd in its place, and an exec'd program
    # does not keep the records (they are close-on-exec), a helper shell does
    _shmutant_descendants_started() { printf '%s\n' "$BASHPID" > "$T/helper.pid"; sleep 60; :; }
    _shmutant_kill_tree_twice "$root" ) < /dev/null > /dev/null 2>&1 &
  local outer=$!
  wait_for "$T/helper.pid" || fail_ 'fixture: the helper never started'
  fz="$(cat "$T/freezer.pid" 2>/dev/null)"; hp="$(cat "$T/helper.pid" 2>/dev/null)"
  case "$(command -p ps -o stat= -p "$root" 2>/dev/null)" in *T*) ;; *) fail_ 'fixture: the root was not stopped before the helper blocked' ;; esac
  if [ -z "$hp" ] || ! stop_shown "$hp"; then fail_ 'fixture: the helper could not be stopped'; fi
  [ -z "$fz" ] || kill -KILL "$fz" 2>/dev/null
  wait_gone "$root" "" 50 || fail_ "the root stayed $(command -p ps -o stat= -p "$root" 2>/dev/null | tr -d ' ') while a helper of its killed freezer held the guard's records"
  # the helper and its sleep, then the rest
  if [ -n "$hp" ]; then _shmutant_kill_tree KILL "$hp" "$hp:"; fi
  wait "$outer" 2>/dev/null
  # Only what is still the process recorded: the guard has killed the children by now.
  [ "${#known[@]}" -eq 0 ] || _shmutant_kill_tree KILL "" "${known[@]}"
  for i in "${kids[@]}"; do wait_gone "$i" "" 30; done
  end_group "$root" "${known[@]}"
}

# shellcheck disable=SC2034
t_guard_lets_go_a_pid_it_cannot_show_is_the_runs() {
  # #47: a pid the freezing shell recorded and stopped, then went before checking it was still the
  # process found (its number reused between the listing and the stop): the guard cannot show it is
  # the run's, so it is continued, never killed and never left stopped. And with the elapsed-time
  # identity, a clock stepped forward or back since the record makes a live victim look like another
  # process: it is continued too, never left stopped; with the clock unmoved it is killed.
  local d did step out
  sleep 60 > /dev/null 2>&1 & d=$!
  did="$(_shmutant_identity "$d")"
  kill -STOP "$d"
  printf 'p %s not-%s\n' "$d" "$did" | _shmutant_guard > /dev/null
  case "$(command -p ps -o stat= -p "$d" 2>/dev/null)" in
    *T*) fail_ 'a stopped pid the guard could not show to be the run'"'"'s was left stopped' ;;
    '') fail_ 'a pid the guard could not show to be the run'"'"'s was killed' ;;
  esac
  kill -KILL "$d" 2>/dev/null; wait "$d" 2>/dev/null
  sleep 60 > /dev/null 2>&1 & d=$!
  for step in 0 10000000 -10000000; do
    out="$( SHMUTANT_PROC=0 SHMUTANT_PS_LSTART=0
            did="$(_shmutant_identity "$d")"
            kill() { if [ "${1:-}" = -0 ]; then builtin kill "$@"; else printf 'kill %s\n' "$*"; fi; }
            _shmutant_now() { local t="$EPOCHREALTIME"; t="${t//[!0-9]/}"; printf '%s' "$(( t + step ))"; }
            printf 'p %s %s\n' "$d" "$did" | _shmutant_guard )"
    case "$step" in
      0) printf '%s\n' "$out" | grep -qx -- "kill -KILL -- $d" || fail_ "with the clock unmoved, a verified victim was not killed: [$out]" ;;
      *) printf '%s\n' "$out" | grep -qx -- "kill -CONT -- $d" || fail_ "with the clock stepped $step us, a victim was neither killed nor continued: [$out]" ;;
    esac
  done
  kill -KILL "$d" 2>/dev/null; wait "$d" 2>/dev/null
}

# shellcheck disable=SC2034
t_guard_ends_a_group_member_whose_holder_went_first() {
  # #47: a run's child that closed every descriptor it inherited (as Python's subprocess does by
  # default) holds nothing of the run's, so once the run's shells are killed its holder sees the end of
  # its channel and ends. A guard acting after that cannot show the group is the run's through its
  # holder; the freeze told it of every member of the stopped group, with its start, before letting
  # the holder go, so the guard kills that child itself, and nothing is left stopped.
  local outer grp holder holderid orphan oid fz fzo
  mkdir -p "$T/d"; rm -f "$T/started" "$T/orphan.pid"
  ( exec {vf}>|"$T/chan"; SHMUTANT_VERDICT_FD="$vf"
    cb() {
      ( for f in /dev/fd/*; do n="${f##*/}"; case "$n" in 0|1|2) ;; *) eval "exec $n>&-" ;; esac; done 2>/dev/null
        trap '' HUP; sleep 60 & echo "$!" > "$T/orphan.pid" )
      : > "$T/started"; sleep 60
    }
    SHMUTANT_TIMEOUT=0 _shmutant_run_bounded "$T/d" cb "$T/d" sel ) > /dev/null 2>&1 & outer=$!
  if ! wait_for "$T/started" || ! wait_for "$T/orphan.pid"; then
    fail_ 'the callback never started'; _shmutant_kill_tree KILL "$outer" "$outer:"; wait "$outer" 2>/dev/null; return
  fi
  orphan="$(cat "$T/orphan.pid")"; oid="$(_shmutant_identity "$orphan")"
  read -r _ grp holder holderid < <(awk '$1 == "group" { print; exit }' "$T/chan")
  # The freeze stops the group, tells the guard its members, lets the holder go, and blocks, reading a
  # FIFO nothing writes (a builtin read: no child of the freezing shell is left behind it).
  command -p mkfifo "$T/never" || { fail_ 'fixture: no FIFO'; return; }
  ( _shmutant_freeze_from() { printf '%s\n' "$BASHPID" > "$T/freezer.pid"; IFS= read -r _ <> "$T/never"; }
    _shmutant_kill_tree_twice -g "$grp" "$grp:" ) > /dev/null 2>&1 & fzo=$!
  wait_for "$T/freezer.pid" || fail_ 'fixture: the freeze never reached its walk'
  fz="$(cat "$T/freezer.pid" 2>/dev/null)"
  # The supervisor's KILL to the run's tree: nothing of the run holds the holder's channel any more.
  _shmutant_kill_tree KILL "$outer" "$outer:"; wait "$outer" 2>/dev/null
  wait_gone "$holder" "$holderid" 50 || fail_ 'fixture: the holder did not end once its run was killed'
  # Then the freezing shell: its guard acts with the holder already gone.
  [ -z "$fz" ] || kill -KILL "$fz" 2>/dev/null
  wait_gone "$orphan" "$oid" 50 || fail_ "a member of the stopped group was left $(command -p ps -o stat= -p "$orphan" 2>/dev/null | tr -d ' ') once its holder had ended"
  _shmutant_kill_tree KILL "$fzo" "$fzo:"; wait "$fzo" 2>/dev/null
  _shmutant_kill_tree KILL "" "$orphan:$oid" "$holder:$holderid"; wait_gone "$orphan" "$oid"
}

# shellcheck disable=SC2034
t_guard_takes_neither_a_reused_pid_nor_a_zombie_for_its_freezer() {
  # #47, #48: while something else holds the guard's records open (a helper of its freezing shell),
  # the guard looks for that shell by pid and start. A pid now carrying another start, or held by a
  # zombie, is not its freezer: the guard acts, and ends the victim it was told of.
  local how d did of ofid stranger zp g w i
  sleep 60 > /dev/null 2>&1 & stranger=$!
  command -p mkfifo "$T/rec" || { fail_ 'fixture: no FIFO'; return; }
  for how in reused zombie; do
    sleep 60 > /dev/null 2>&1 & d=$!; did="$(_shmutant_identity "$d")"; kill -STOP "$d"
    zp=""
    case "$how" in
      reused) of="$stranger"; ofid="not-$(_shmutant_identity "$stranger")" ;;
      zombie) rm -f "$T/z.pid"
              ( sleep 0.2 & echo "$!" > "$T/z.pid"; exec sleep 60 ) > /dev/null 2>&1 & zp=$!
              wait_for "$T/z.pid"; of="$(cat "$T/z.pid")"; ofid=""
              for (( i = 0; i < 50; i++ )); do case "$(command -p ps -o stat= -p "$of" 2>/dev/null)" in *Z*) break ;; esac; sleep 0.1; done ;;
    esac
    exec {w}<>"$T/rec"
    ( guard_of="$of"; guard_of_id="$ofid"; _shmutant_guard < "$T/rec" > /dev/null 2>&1 ) & g=$!
    printf 'p %s %s\n' "$d" "$did" >&"$w"
    wait_gone "$d" "$did" 50 || fail_ "$how: the guard took that pid for its freezer and left the victim $(command -p ps -o stat= -p "$d" 2>/dev/null | tr -d ' ')"
    exec {w}>&-
    wait "$g" 2>/dev/null
    _shmutant_kill_tree KILL "" "$d:$did"; wait "$d" 2>/dev/null
    [ -z "$zp" ] || { kill -KILL "$zp" 2>/dev/null; wait "$zp" 2>/dev/null; }
  done
  kill -KILL "$stranger" 2>/dev/null; wait "$stranger" 2>/dev/null
}

# shellcheck disable=SC2034
t_freeze_tells_its_guard_its_own_start() {
  # #47: the guard looks for its freezing shell by pid and start, so the start it is given must be
  # that shell's, not that of the substitution that read it (whose $BASHPID is its own): with
  # starts as fine as a kernel tick, that one would never match, and the guard would act a second
  # into a freeze that was still running.
  local of ofid
  # #48, #51: and that shell tells the guard its start again as its first record, read once the guard
  # is up, which the guard compares its own with (the stand-in guard keeps its records).
  rm -f "$T/records"
  ( _shmutant_identity() { printf 'id-of-%s' "$1"; }
    _shmutant_guard() { printf 'ready %s\n' "$BASHPID"; command -p cat > "$T/records"; }
    _shmutant_freeze_from() { printf '%s %s\n' "$guard_of" "$guard_of_id" > "$T/of"; }
    _shmutant_kill_tree_twice 2000000000 ) > /dev/null 2>&1
  read -r of ofid < "$T/of" 2>/dev/null || { fail_ 'fixture: the freeze never reached its walk'; return; }
  eq "$ofid" "id-of-$of" 'the start the guard is given is its freezing shell'"'"'s'
  eq "$(head -n 1 "$T/records" 2>/dev/null)" "f id-of-$of" 'the first record the guard is told is its freezing shell'"'"'s start'
  # In the elapsed-time form the record carries how much older the freezing shell is than the guard, as
  # that shell read it of itself and the guard's pid.
  rm -f "$T/records"
  ( _shmutant_identity() { printf 'e100'; }
    _shmutant_elapsed_gap() { if [ "$1" = "$guard_of" ] && [ "$2" = "${guard_pid:-}" ]; then printf '7'; else return 1; fi; }
    _shmutant_guard() { printf 'ready %s\n' "$BASHPID"; command -p cat > "$T/records"; }
    _shmutant_freeze_from() { :; }
    _shmutant_kill_tree_twice 2000000000 ) > /dev/null 2>&1
  eq "$(head -n 1 "$T/records" 2>/dev/null)" "f e100 7" 'an elapsed-time start is told with the gap its shell read of itself and the guard'
}

# shellcheck disable=SC2034
t_freeze_takes_group_members_as_roots_but_not_the_holder() {
  # #47: the members of a stopped group are told to the guard, taken as frozen and searched from (a
  # child of one may lead a group of its own), all but the holder: it is let go next and may end,
  # so its number is never taken as one that needs no start to be signalled.
  local h kid i out how
  local -a known=()
  set -m; sh -c 'sleep 60 & exec sleep 60' < /dev/null > /dev/null 2>&1 & h=$!; set +m
  disown "$h"
  for (( i = 0; i < 50; i++ )); do kid="$(_shmutant_descendants "$h" | head -n 1)"; [ -z "$kid" ] || break; sleep 0.1; done
  mapfile -t known < <(pairs_of "$h" ${kid:+"$kid"})
  [ -n "$kid" ] || { fail_ 'fixture: the group never had a second member'; end_group "$h" "${known[@]}"; return; }
  kill -STOP -- -"$h"
  out="$( declare -a frozen=() roots=(); declare -A have=(); holder="$h"; guard_w=""
          _shmutant_guard_members "$h"; printf 'rc=%s frozen=%s roots=%s\n' "$?" "${frozen[*]}" "${roots[*]}" )"
  eq "$out" "rc=0 frozen=$kid: roots=$kid" 'a member is taken as frozen and searched from, the holder is neither'
  # #51: the guard is told every member, then `m`, that it has them all; a member that cannot be told
  # (here no start can be read for it) withholds the `m`, and the call fails.
  rm -f "$T/told"
  ( declare -a frozen=() roots=(); declare -A have=(); holder="$h"
    exec {guard_w}> "$T/told"; _shmutant_guard_members "$h" ) > /dev/null 2>&1
  eq "$(tail -n 1 "$T/told" 2>/dev/null)" m 'the last record told of a group whose members were all told is m'
  grep -q "^p $kid ." "$T/told" || fail_ "a member was not told, with its start, before the m: [$(tr '\n' ';' < "$T/told")]"
  rm -f "$T/told"
  out="$( declare -a frozen=() roots=(); declare -A have=(); holder="$h"
          exec {guard_w}> "$T/told"; _shmutant_identity_table() { SHMUTANT_START=(); }
          _shmutant_guard_members "$h"; printf 'rc=%s' "$?" )"
  eq "$out" rc=1 'a group with a member that cannot be told fails to be told'
  if grep -qx m "$T/told"; then fail_ "a group with a member that could not be told was told whole (m): [$(tr '\n' ';' < "$T/told")]"; fi
  # #86: a table of groups that comes back empty was not read (it always lists the caller): the call
  # fails, and the group is not told whole as one with no member left is.
  rm -f "$T/told"
  out="$( declare -a frozen=() roots=(); declare -A have=(); holder="$h"
          exec {guard_w}> "$T/told"
          command() { if [ "$*" = "-p ps -A -o pid= -o pgid=" ]; then return 0; fi; builtin command "$@"; }
          _shmutant_guard_members "$h"; printf 'rc=%s' "$?" )"
  eq "$out" rc=1 'a group whose table of groups came back empty fails to be told'
  if grep -qx m "$T/told" 2>/dev/null; then fail_ "a group whose table of groups came back empty was told whole (m): [$(tr '\n' ';' < "$T/told")]"; fi
  # A group with every member already told (taken as frozen before), and one with no member left, are
  # told whole as well: there is nothing in them the guard does not know of.
  rm -f "$T/told"
  ( declare -a frozen=() roots=(); declare -A have=(["$h"]=1 ["$kid"]=1); holder="$h"
    exec {guard_w}> "$T/told"; _shmutant_guard_members "$h" ) > /dev/null 2>&1
  eq "$(cat "$T/told" 2>/dev/null)" m 'a group whose members were all told before is told whole'
  rm -f "$T/told"
  ( declare -a frozen=() roots=(); declare -A have=(); holder=""
    exec {guard_w}> "$T/told"; _shmutant_guard_members 2000000000 ) > /dev/null 2>&1
  eq "$(cat "$T/told" 2>/dev/null)" m 'a group with no member left is told whole'
  # A write of that `m` that fails (here the guard's end is open for reading only) fails the call and
  # marks the guard gone, from each of the three places it is told.
  for how in members before empty; do
    out="$( declare -a frozen=() roots=(); declare -A have=(); holder="$h"; guard_lost=0; g="$h"
            case "$how" in before) have["$h"]=1; have["$kid"]=1 ;; empty) g=2000000000 ;; esac
            exec {guard_w}< /dev/null; _shmutant_guard_members "$g"; printf 'rc=%s lost=%s' "$?" "$guard_lost" )"
    eq "$out" 'rc=1 lost=1' "$how: a write of the m that failed is a failed call and a guard gone"
  done
  # A member whose stop does not take (a set-uid process refuses it) is not taken as frozen: the group
  # stop succeeds when it reaches any member, so only a stop sent to it alone shows it took.
  out="$( declare -a frozen=() roots=(); declare -A have=(); holder="$h"; guard_w=""
          kill() { if [ "${1:-}" = -STOP ] && [ "${2:-}" = "$kid" ]; then return 1; fi; builtin kill "$@"; }
          _shmutant_guard_members "$h"; printf 'rc=%s frozen=%s roots=%s\n' "$?" "${frozen[*]}" "${roots[*]}" )"
  eq "$out" "rc=0 frozen= roots=" 'a member whose stop did not take is neither frozen nor searched from'
  # A process listed in the group by the first read and gone from it by the second (here: never in it)
  # is not told, so its start, which the read between took, is never taken for a member's.
  sleep 60 > /dev/null 2>&1 & local stray=$!
  rm -f "$T/reads"
  out="$( declare -a frozen=() roots=(); declare -A have=(); holder="$h"; guard_w=""
          command() {
            if [ "${1:-}" = -p ] && [ "${2:-}" = ps ] && [ "$*" = "-p ps -A -o pid= -o pgid=" ]; then
              builtin command -p ps -A -o pid= -o pgid=
              [ -e "$T/reads" ] || { printf '%s %s
' "$stray" "$h"; : > "$T/reads"; }
              return 0
            fi
            builtin command "$@"
          }
          _shmutant_guard_members "$h"; printf 'rc=%s frozen=%s roots=%s
' "$?" "${frozen[*]}" "${roots[*]}" )"
  if printf '%s\n' "$out" | tr ' =:' '\n\n\n' | grep -qx -- "$stray"; then fail_ "a process the group held for only one of its reads was taken for a member: [$out]"; fi
  case "$(command -p ps -o stat= -p "$stray" 2>/dev/null)" in *T*) fail_ 'a process the group held for only one of its reads was stopped' ;; esac
  # #51: and one in the second read only (it joined the group between them) was never told, so the
  # group is not told whole (no `m`), and the call fails.
  rm -f "$T/reads" "$T/told"
  out="$( declare -a frozen=() roots=(); declare -A have=(); holder="$h"; exec {guard_w}> "$T/told"
          command() {
            if [ "${1:-}" = -p ] && [ "${2:-}" = ps ] && [ "$*" = "-p ps -A -o pid= -o pgid=" ]; then
              builtin command -p ps -A -o pid= -o pgid=
              if [ -e "$T/reads" ]; then printf '%s %s\n' "$stray" "$h"; else : > "$T/reads"; fi
              return 0
            fi
            builtin command "$@"
          }
          _shmutant_guard_members "$h"; printf 'rc=%s' "$?" )"
  eq "$out" rc=1 'a group a process joined between its reads fails to be told'
  if grep -qx m "$T/told" 2>/dev/null; then fail_ "a group a process joined between its reads was told whole (m): [$(tr '\n' ';' < "$T/told")]"; fi
  kill -KILL "$stray" 2>/dev/null; wait "$stray" 2>/dev/null
  end_group "$h" "${known[@]}"; wait_gone "$h" "" 30; wait_gone "$kid" "" 30
}

# shellcheck disable=SC2034
t_freeze_keeps_the_holder_stopped_when_its_members_cannot_be_told() {
  # #47: when the members of a stopped group cannot all be told to the guard (no table of starts,
  # here), the holder is not let go: it cannot end, so it goes on showing the group is the run's, and
  # the guard is never told the group whole. Once the freezing shell is killed, the guard still ends a
  # child that holds nothing of the run's through the group of a holder it can verify; with no start
  # readable at all it can show nothing (#51), and continues that child, never leaving it stopped.
  local how outer grp holder holderid orphan oid fz fzo left
  for how in no-table no-start; do
    mkdir -p "$T/$how"; rm -f "$T/started" "$T/orphan.pid" "$T/freezer.pid" "$T/never"
    ( exec {vf}>|"$T/$how/chan"; SHMUTANT_VERDICT_FD="$vf"
      cb() {
        ( for f in /dev/fd/*; do n="${f##*/}"; case "$n" in 0|1|2) ;; *) eval "exec $n>&-" ;; esac; done 2>/dev/null
          trap '' HUP; sleep 60 & echo "$!" > "$T/orphan.pid" )
        : > "$T/started"; sleep 60
      }
      SHMUTANT_TIMEOUT=0 _shmutant_run_bounded "$T/$how" cb "$T/$how" sel ) > /dev/null 2>&1 & outer=$!
    if ! wait_for "$T/started" || ! wait_for "$T/orphan.pid"; then
      fail_ "$how: the callback never started"; _shmutant_kill_tree KILL "$outer" "$outer:"; wait "$outer" 2>/dev/null; continue
    fi
    orphan="$(cat "$T/orphan.pid")"; oid="$(_shmutant_identity "$orphan")"
    read -r _ grp holder holderid < <(awk '$1 == "group" { print; exit }' "$T/$how/chan")
    command -p mkfifo "$T/never" || { fail_ 'fixture: no FIFO'; return; }
    ( _shmutant_identity_table() { SHMUTANT_START=(); }
      [ "$how" != no-start ] || _shmutant_identity() { return 1; }
      _shmutant_freeze_from() { printf '%s\n' "$BASHPID" > "$T/freezer.pid"; IFS= read -r _ <> "$T/never"; }
      _shmutant_kill_tree_twice -g "$grp" "$grp:" ) > /dev/null 2>&1 & fzo=$!
    wait_for "$T/freezer.pid" || fail_ "$how: fixture: the freeze never reached its walk"
    fz="$(cat "$T/freezer.pid" 2>/dev/null)"
    # Nothing else of the run is killed first: that would orphan its group, and the kernel hangs up
    # and continues a group orphaned with members stopped, holder included, whatever the freeze did.
    sleep 0.5
    case "$(command -p ps -o stat= -p "$holder" 2>/dev/null)" in
      *T*) ;;
      *) fail_ "$how: the holder was let go although the group's members could not be told ($(command -p ps -o stat= -p "$holder" 2>/dev/null | tr -d ' '))" ;;
    esac
    [ -z "$fz" ] || kill -KILL "$fz" 2>/dev/null
    if [ "$how" = no-table ]; then
      wait_gone "$orphan" "$oid" 50 || fail_ "$how: a member of the stopped group was left $(command -p ps -o stat= -p "$orphan" 2>/dev/null | tr -d ' ')"
      wait_gone "$holder" "$holderid" 50 || fail_ "$how: the holder was left behind"
    else
      left="$(none_stopped 50 "$orphan" "$holder")" || fail_ "$how: a member of the stopped group, or its holder, was left stopped: [$left]"
      case "$(command -p ps -o stat= -p "$orphan" 2>/dev/null)" in
        ''|*Z*) fail_ "$how: a member was killed though its group could not be shown to be the run's" ;;
      esac
    fi
    _shmutant_kill_tree KILL "$fzo" "$fzo:"; wait "$fzo" 2>/dev/null
    _shmutant_kill_tree KILL "$outer" "$outer:"; wait "$outer" 2>/dev/null
    _shmutant_kill_tree KILL "" "$orphan:$oid" "$holder:$holderid"; wait_gone "$orphan" "$oid"
  done
}

# shellcheck disable=SC2034
t_freeze_checks_its_root_and_holder_after_its_guard_starts() {
  # #47: the guard's start can take a minute on a loaded host, so the root and the held group's
  # holder are checked after it, just before anything is stopped: one that ended while the guard was
  # starting, its number reused since, is neither stopped nor killed, with a guard or without one.
  # Modelled by checks that pass until the guard is open and fail after. And a root that passes its
  # check but is shown to be another process once stopped is let go, never killed.
  local r g how
  sleep 60 > /dev/null 2>&1 & r=$!
  set -m; sleep 60 > /dev/null 2>&1 & g=$!; set +m
  rm -f "$T/opened" "$T/signals"
  ( holder="$g"; holderid="$(_shmutant_identity "$g")"
    _shmutant_alive_since() { return 0; }
    _shmutant_holder_state() { [ "$1" != "$r" ] || return 1; return 0; }
    kill() { case " $* " in *" $r "*) printf '%s\n' "$*" >> "$T/signals" ;; esac; builtin kill "$@"; }
    _shmutant_kill_tree_twice "$r:checked" ) > /dev/null 2>&1
  grep -qx -- "-CONT $r" "$T/signals" 2>/dev/null || fail_ "a root shown changed once stopped was not let go: [$(tr '\n' ';' < "$T/signals" 2>/dev/null)]"
  if grep -e '-KILL' "$T/signals" 2>/dev/null | grep -qw -- "$r"; then fail_ "a root shown changed once stopped was killed: [$(tr '\n' ';' < "$T/signals")]"; fi
  kill -CONT "$r" 2>/dev/null
  # A bare root (no start given) whose start, read before the guard starts, is another after it.
  rm -f "$T/opened" "$T/signals"
  ( eval "$(declare -f _shmutant_guard_open | sed '1s/^_shmutant_guard_open /_shmutant_guard_open_real /')"
    _shmutant_guard_open() { _shmutant_guard_open_real; local rc=$?; : > "$T/opened"; return "$rc"; }
    _shmutant_identity() { if [ "$1" = "$r" ]; then if [ -e "$T/opened" ]; then printf 'after'; else printf 'before'; fi; else printf 'id-%s' "$1"; fi; }
    kill() { case " $* " in *" $r "*) printf '%s\n' "$*" >> "$T/signals" ;; esac; [ "${1:-}" != -0 ] || builtin kill "$@"; return 0; }
    _shmutant_kill_tree_twice "$r" ) > /dev/null 2>&1
  [ ! -s "$T/signals" ] || fail_ "a bare root whose start changed while the guard started was signalled: [$(tr '\n' ';' < "$T/signals")]"
  for how in guarded unguarded; do
    rm -f "$T/opened" "$T/signals"
    ( holder="$g"; holderid="$(_shmutant_identity "$g")"
      eval "$(declare -f _shmutant_guard_open | sed '1s/^_shmutant_guard_open /_shmutant_guard_open_real /')"
      if [ "$how" = guarded ]; then _shmutant_guard_open() { _shmutant_guard_open_real; local rc=$?; : > "$T/opened"; return "$rc"; }
      else _shmutant_guard_open() { : > "$T/opened"; return 1; }
      fi
      _shmutant_alive_since() { [ ! -e "$T/opened" ]; }
      _shmutant_holder_state() { [ ! -e "$T/opened" ] || return 1; return 0; }
      kill() { case " $* " in *" $r "*|*" -$g "*) printf '%s\n' "$*" >> "$T/signals" ;; esac; [ "${1:-}" = -0 ] && builtin kill "$@"; return 0; }
      _shmutant_kill_tree_twice -g "$g" "$r:$(builtin printf 'checked')" ) > /dev/null 2>&1
    [ -e "$T/opened" ] || fail_ "$how: fixture: the guard was never opened"
    [ ! -s "$T/signals" ] || fail_ "$how: a root or group that changed while the guard started was signalled: [$(tr '\n' ';' < "$T/signals")]"
  done
  # A bare root whose start could not be read before the guard started is held, once stopped, to the
  # start it was told to the guard with: shown another then, it is let go, never killed.
  rm -f "$T/opened" "$T/stopped" "$T/signals"
  ( eval "$(declare -f _shmutant_guard_open | sed '1s/^_shmutant_guard_open /_shmutant_guard_open_real /')"
    _shmutant_guard_open() { _shmutant_guard_open_real; local rc=$?; : > "$T/opened"; return "$rc"; }
    _shmutant_identity() {
      if [ "$1" != "$r" ]; then printf 'id-%s' "$1"
      elif [ -e "$T/stopped" ]; then printf 'after'
      elif [ -e "$T/opened" ]; then printf 'before'
      else return 1
      fi
    }
    kill() { case " $* " in *" -STOP $r "*) : > "$T/stopped" ;; esac
             case " $* " in *" $r "*) printf '%s\n' "$*" >> "$T/signals" ;; esac; [ "${1:-}" != -0 ] || builtin kill "$@"; return 0; }
    _shmutant_kill_tree_twice "$r" ) > /dev/null 2>&1
  grep -qx -- "-CONT $r" "$T/signals" 2>/dev/null || fail_ "a bare root shown changed once stopped, by the start read for the guard, was not let go: [$(tr '\n' ';' < "$T/signals" 2>/dev/null)]"
  if grep -e '-KILL' "$T/signals" 2>/dev/null | grep -qw -- "$r"; then fail_ "a bare root shown changed once stopped, by the start read for the guard, was killed: [$(tr '\n' ';' < "$T/signals")]"; fi
  # A holder that passes its check but is shown gone once its group is stopped (its number given away
  # in between): the group stop is undone, and no member found in that group is taken as the run's.
  local g2 c2="" i
  local -a known=()
  set -m; sh -c 'sleep 60 & wait' < /dev/null > /dev/null 2>&1 & g2=$!; set +m
  for (( i = 0; i < 50; i++ )); do c2="$(_shmutant_descendants "$g2" | head -n 1)"; [ -z "$c2" ] || break; sleep 0.1; done
  mapfile -t known < <(pairs_of "$g2" ${c2:+"$c2"})
  if [ -z "$c2" ]; then fail_ 'fixture: the group never had a second member'
  else
    rm -f "$T/gstopped" "$T/signals"
    ( holder="$g2"; holderid="$(_shmutant_identity "$g2")"
      _shmutant_holder_state() { if [ "$1" = "$g2" ] && [ -e "$T/gstopped" ]; then return 1; fi; return 0; }
      kill() { case " $* " in *" -STOP -- -$g2 "*) : > "$T/gstopped" ;; esac
               case " $* " in *" -$g2 "*|*" $c2 "*) printf '%s\n' "$*" >> "$T/signals" ;; esac
               [ "${1:-}" != -0 ] || builtin kill "$@"; return 0; }
      _shmutant_kill_tree_twice -g "$g2" "$r:$(builtin printf 'checked')" ) > /dev/null 2>&1
    [ -e "$T/gstopped" ] || fail_ 'fixture: the group was never stopped'
    grep -qx -- "-CONT -- -$g2" "$T/signals" 2>/dev/null || fail_ "a group whose holder was shown gone once it was stopped was not let go: [$(tr '\n' ';' < "$T/signals" 2>/dev/null)]"
    if grep -e '-KILL' "$T/signals" 2>/dev/null | grep -qw -e "$c2" -e "-$g2"; then fail_ "a group whose holder was shown gone once it was stopped, or a member found in it, was killed: [$(tr '\n' ';' < "$T/signals")]"; fi
  fi
  end_group "$g2" "${known[@]}"; wait "$g2" 2>/dev/null
  kill -KILL "$r" "$g" 2>/dev/null; wait "$r" "$g" 2>/dev/null
}

# shellcheck disable=SC2034
t_guard_verifies_with_its_top_shell_gone() {
  # #47: a guard acts once the shells above it are killed, the top-level one ($$) often among them,
  # so what it reads a process's identity by must not hang on that shell: with $$ gone, a pid that
  # is still the process recorded is killed, not let go as a stranger in another identity form.
  sleep 60 > /dev/null 2>&1 & local a=$!
  local aid g=""
  aid="$(_shmutant_identity "$a")"
  SHMUTANT="$SHMUTANT" A="$a" AID="$aid" D="$T" WAIT_FOR="$(declare -f looks_bound wait_for)" bash -c '
    . "$SHMUTANT" || exit 9
    eval "$WAIT_FOR"
    # Published by a rename, so the name appears only once its content is whole.
    ( { printf "%s\n" "$BASHPID" > "$D/guard.pid.tmp" && mv "$D/guard.pid.tmp" "$D/guard.pid"; } || exit 1
      i=0; while kill -0 "$$" 2>/dev/null; do i=$((i + 1)); [ "$i" -lt 200 ] || exit 1; sleep 0.05; done
      kill() { if [ "${1:-}" = -0 ]; then builtin kill "$@"; else printf "kill %s\n" "$*" >> "$D/kills"; fi; }
      printf "p %s %s\n" "$A" "$AID" | _shmutant_guard > /dev/null ) > /dev/null 2>&1 &
    wait_for "$D/guard.pid" || exit 1' < /dev/null \
    || fail_ 'fixture: the stand-in guard never started'
  [ -s "$T/guard.pid" ] || fail_ 'fixture: the stand-in guard recorded no pid'
  wait_for "$T/guard.pid" && g="$(cat "$T/guard.pid")"
  # #49: what the record holds is a pid, or the wait below would pass on nothing.
  [ ! -s "$T/guard.pid" ] || case "$g" in ''|0*|*[!0-9]*) fail_ "fixture: the stand-in guard recorded something other than a pid: [$g]"; g="" ;; esac
  [ -z "$g" ] || wait_gone "$g" "" 100 || fail_ 'the guard never finished'
  grep -qx -- "kill -KILL -- $a" "$T/kills" 2>/dev/null || fail_ "a recorded pid still the process recorded was not killed with \$\$ gone: [$(cat "$T/kills" 2>/dev/null)]"
  kill -KILL "$a" 2>/dev/null; wait "$a" 2>/dev/null
}

# shellcheck disable=SC2034
t_process_table_filters_take_a_failed_write_as_no_table() {
  # #51: a process table handed to awk through a pipe is read whole only when its write succeeded, in
  # whatever shell options the caller runs with: a failed printf, whatever it wrote first, fails the
  # read rather than passing a short table off as the whole one. Modelled by a printf that fails at the
  # <at>th write of a value spanning lines, writing it first or not at all (`fail_write <at> <wrote>`).
  local me kid h hk i out pg at how
  local -a known=()
  me="$BASHPID"
  sleep 60 > /dev/null 2>&1 & kid=$!
  pg="$(pgid_of "$me")" || { fail_ 'fixture: the unit'"'"'s own group could not be read'; kill -KILL "$kid"; wait "$kid" 2>/dev/null; return; }
  fail_write() {
    rm -f "$T/pf.n"; PF_AT="$1"; PF_WROTE="$2"
    printf() {
      local a n=0
      for a in "$@"; do case "$a" in *$'\n'*) n=1 ;; esac; done
      [ "$n" = 1 ] || { builtin printf "$@"; return; }
      n="$(command -p cat "$T/pf.n" 2>/dev/null)"; n=$(( ${n:-0} + 1 )); builtin printf '%s' "$n" > "$T/pf.n"
      [ "$n" = "$PF_AT" ] || { builtin printf "$@"; return; }
      [ "$PF_WROTE" = 0 ] || builtin printf "$@"
      return 1
    }
  }
  ( set +o pipefail; fail_write 1 1; _shmutant_descendants "$me" > /dev/null ) && fail_ 'a walk of descendants took a table whose write failed'
  for how in proc lstart etime; do
    ( set +o pipefail; fail_write 1 1
      case "$how" in
        proc)   SHMUTANT_PROC=1; _shmutant_proc_table() { builtin printf '%s 1 5\n%s %s 6\n' "$me" "$kid" "$me"; } ;;
        lstart) SHMUTANT_PROC=0; SHMUTANT_PS_LSTART=1 ;;
        etime)  SHMUTANT_PROC=0; SHMUTANT_PS_LSTART=0 ;;
      esac
      _shmutant_descendants_started "$me" > /dev/null ) && fail_ "$how: a walk of descendants with starts took a table whose write failed"
  done
  ( set +o pipefail; fail_write 1 1; _shmutant_group_has "$pg" "$me" ) && fail_ 'a group membership was read from a table whose write failed'
  # The freeze's reads of a stopped group never tell the guard the group is whole, whichever of their
  # writes fails: each table of groups handed back by its reader (1, 3), the first filter (2: a write
  # that fails having written nothing reads as an empty group), the second (4) and the check for a
  # member that joined between them (5: one that reads nothing finds none).
  rm -f "$T/hk"
  set -m; sh -c 'sleep 60 & echo "$!" > "$1"; exec sleep 60' _ "$T/hk" < /dev/null > /dev/null 2>&1 & h=$!; set +m
  for (( i = 0; i < 50; i++ )); do [ -s "$T/hk" ] && break; sleep 0.1; done
  hk="$(cat "$T/hk" 2>/dev/null)"
  for at in 1 2 3 4 5; do
    rm -f "$T/told"
    out="$( set +o pipefail; declare -a frozen=() roots=(); declare -A have=(); holder="$h"; exec {guard_w}> "$T/told"
            fail_write "$at" 0; _shmutant_guard_members "$h"; builtin printf 'rc=%s' "$?" )"
    eq "$out" rc=1 "write $at of the group's reads failed, and the group was still read"
    if grep -qx m "$T/told" 2>/dev/null; then fail_ "write $at of the group's reads failed, and the group was told whole: [$(tr '\n' ';' < "$T/told")]"; fi
    eq "$(cat "$T/pf.n" 2>/dev/null)" "$at" "fixture: the group's reads made write $at, and stopped at it"
  done
  mapfile -t known < <(pairs_of "$h" ${hk:+"$hk"})
  end_group "$h" "${known[@]}"; wait_gone "$h" "" 30; [ -z "$hk" ] || wait_gone "$hk" "" 30
  kill -KILL "$kid" 2>/dev/null; wait "$kid" 2>/dev/null
}

t_process_state_reads_take_a_failed_ps_as_no_state() {
  # A table read whole that lists nothing fills nothing and still returns, to a caller with errexit on:
  # a shell of its own, as a unit runs where bash ignores errexit.
  eq "$(SHMUTANT="$SHMUTANT" "$BASH" -c '. "$SHMUTANT" || exit 9; set -e; SHMUTANT_PROC=0 SHMUTANT_PS_LSTART=0
    _shmutant_ps() { return 0; }; _shmutant_identity_table; printf "returned %s" "${#SHMUTANT_START[@]}"' 2>/dev/null)" 'returned 0' \
    'an empty table read returns to a caller with errexit on'
  # #47: a process's state read through a ps that failed is no state, whatever that ps printed: never
  # "stopped", which lets the guard take a holder it cannot identify for the run's, nor "a zombie",
  # which takes a freezing shell for gone.
  local how
  for how in T Z; do
    ( command() { if [ "${1:-}" = -p ] && [ "${2:-}" = ps ]; then printf '%s\n' "$how"; return 1; fi; builtin command "$@"; }
      if [ "$how" = T ]; then ! _shmutant_proc_stopped "$BASHPID"; else ! _shmutant_guard_reaped "$BASHPID"; fi ) \
      || fail_ "a ps that printed $how and then failed was believed"
  done
  # #51: nor is a table of starts, in either ps form, nor one process's start: a row a failed ps printed
  # would otherwise let a pid be killed as verified.
  local form n
  for form in etime lstart; do
    n="$( SHMUTANT_PROC=0; if [ "$form" = etime ]; then SHMUTANT_PS_LSTART=0; else SHMUTANT_PS_LSTART=1; fi
          declare -A SHMUTANT_START=()
          command() {
            case "$*" in
              '-p ps -A -o pid= -o etime=') printf '4242 00:00\n'; return 1 ;;
              '-p ps -A -o pid= -o lstart=') printf '4242 Thu Jan  1 00:00:00 1970\n'; return 1 ;;
            esac
            builtin command "$@"; }
          _shmutant_identity_table; printf '%s' "${#SHMUTANT_START[@]}" )"
    eq "$n" 0 "$form: a table of starts a failed ps printed was taken"
  done
  ( SHMUTANT_PROC=0; SHMUTANT_PS_LSTART=1; me=$BASHPID
    command() { case "$*" in "-p ps -o lstart= -p $me") printf 'Thu Jan  1 00:00:00 1970\n'; return 1 ;; esac; builtin command "$@"; }
    ! _shmutant_identity "$me" > /dev/null ) || fail_ 'a start a failed ps printed was taken'
  # Nor the gap between two processes' elapsed times that the guard tells a clock step by.
  ( me=$BASHPID
    command() { case "$*" in "-p ps -o pid= -o etime= -p $me,1") printf '%s 00:05\n1 00:09\n' "$me"; return 1 ;; esac; builtin command "$@"; }
    ! _shmutant_elapsed_gap "$me" 1 > /dev/null ) || fail_ 'a gap of elapsed times a failed ps printed was taken'
  # ...and one that succeeded is: this shell runs.
  _shmutant_proc_stopped "$BASHPID" && fail_ 'a running shell was read as stopped'
  _shmutant_guard_reaped "$BASHPID" && fail_ 'a running shell was read as a zombie'
  return 0
}

# shellcheck disable=SC2034
t_guard_ends_only_what_it_can_verify() {
  # #47: the guard of a freeze whose shell went partway KILLs a recorded pid only while it carries the
  # start it was recorded with, and the group only while its holder is shown to be the holder. A pid
  # recorded with another start, or with none, is continued, never killed. A group whose holder is not
  # shown is continued, after what it kills is killed, while its number is still the run's (a pid it
  # verified is a member, or the holder is there but cannot be checked) or while it may hold a member
  # never told (no `m`, #51), and otherwise sent nothing. `done` stands it down, and an end with
  # nothing recorded does nothing. Driven with its records on stdin and every `kill` but the liveness
  # probe stubbed.
  sleep 60 > /dev/null 2>&1 & local a=$!
  sleep 60 > /dev/null 2>&1 & local b=$!
  # m leads a group of its own, and mc, its child, is in it: m is the holder of group m.
  rm -f "$T/mc"
  set -m; sh -c 'sleep 60 & echo "$!" > "$1"; wait' _ "$T/mc" < /dev/null > /dev/null 2>&1 & local m=$!; set +m
  local aid bid mid mc="" mcid out how i h
  for (( i = 0; i < 50; i++ )); do [ -s "$T/mc" ] && break; sleep 0.1; done
  mc="$(cat "$T/mc" 2>/dev/null)"
  case "$mc" in ''|*[!0-9]*) fail_ 'fixture: the member of the group never started'; end_group "$m" "$(pairs_of "$m")"; kill -KILL "$a" "$b" 2>/dev/null; wait "$a" "$b" "$m" 2>/dev/null; return ;; esac
  aid="$(_shmutant_identity "$a")"; bid="$(_shmutant_identity "$b")"; mid="$(_shmutant_identity "$m")"; mcid="$(_shmutant_identity "$mc")"
  out="$( kill() { if [ "${1:-}" = -0 ]; then builtin kill "$@"; else printf 'kill %s\n' "$*"; fi; }
          { printf 'p %s %s\n' "$a" "$aid"; printf 'p %s not-%s\n' "$b" "$bid"; printf 'p %s \n' "$b"
            printf 'p %s %s\n' "$m" "$mid"; printf 'g %s %s %s\n' "$m" "$m" "$mid"; } | _shmutant_guard )"
  # #53: the holder, recorded as a member too, is killed only through its group, named after every
  # pid: by number first, it could end and leave the group's number free before the group is reached.
  printf '%s\n' "$out" | grep -qx -- "kill -KILL -- $a -$m" || fail_ "a verified pid and a group whose holder is verified are not killed in one kill, the group last and the holder through it alone: [$out]"
  printf '%s\n' "$out" | grep -qx -- "kill -CONT -- $b $b" || fail_ "a pid recorded with another start, or with none, is not continued: [$out]"
  if printf '%s\n' "$out" | grep -e '-KILL' | grep -qw -- "$b"; then fail_ "a pid it could not verify was killed: [$out]"; fi
  # ...and only while the holder is in the group: one outside it (a, verified, against group m) would be
  # left stopped by a KILL that cannot reach it. It is let go, and the group is not killed.
  out="$( kill() { if [ "${1:-}" = -0 ]; then builtin kill "$@"; else printf 'kill %s\n' "$*"; fi; }
          printf 'p %s %s\ng %s %s %s\n' "$a" "$aid" "$m" "$a" "$aid" | _shmutant_guard )"
  if printf '%s\n' "$out" | awk -v g="-$m" -v h="$a" '$2 == "-KILL" { for (i = 3; i <= NF; i++) if ($i == g || $i == h) f = 1 } END { exit !f }'; then
    fail_ "a holder outside its group, or the group it is not in, was killed: [$out]"
  fi
  printf '%s\n' "$out" | grep -qx -- "kill -CONT -- $a" || fail_ "a holder outside its group was not let go: [$out]"
  # Where the group's members cannot be read, the holder is taken to be in its group, as it is by
  # construction, and killed through it alone: by its number first, it could be reaped and free the
  # group's number before the group is reached.
  out="$( kill() { if [ "${1:-}" = -0 ]; then builtin kill "$@"; else printf 'kill %s\n' "$*"; fi; }
          command() { if [ "$*" = "-p ps -A -o pid= -o pgid=" ]; then return 1; fi; builtin command "$@"; }
          printf 'p %s %s\ng %s %s %s\n' "$m" "$mid" "$m" "$m" "$mid" | _shmutant_guard )"
  printf '%s\n' "$out" | grep -qx -- "kill -KILL -- -$m" || fail_ "with no members read, a verified holder was not killed through its group alone: [$out]"
  # A recorded pid not shown to be the process recorded, but in the group it KILLs (mc, in group m,
  # whose holder m verifies), is taken by that KILL and never continued after it.
  out="$( kill() { if [ "${1:-}" = -0 ]; then builtin kill "$@"; else printf 'kill %s\n' "$*"; fi; }
          printf 'p %s not-%s\ng %s %s %s\n' "$mc" "$mcid" "$m" "$m" "$mid" | _shmutant_guard )"
  printf '%s\n' "$out" | grep -qx -- "kill -KILL -- -$m" || fail_ "a group whose holder is verified was not killed: [$out]"
  if printf '%s\n' "$out" | grep -e '-CONT' | grep -qw -- "$mc"; then fail_ "a member the group KILL took was continued after it: [$out]"; fi
  # ...but only by a listing that succeeded: a table read cut short (ps failing after a line) keeps
  # every other CONT (here b's), sent before the group KILL, while the stop keeps the number its own. The
  # holder it verified is never among them, whatever its member record said: let go before the KILL, it
  # could end and give the group's number away first.
  out="$( kill() { if [ "${1:-}" = -0 ]; then builtin kill "$@"; else printf 'kill %s\n' "$*"; fi; }
          command() { if [ "$*" = "-p ps -A -o pid= -o pgid=" ]; then printf '%s %s\n' "$m" "$m"; return 1; fi; builtin command "$@"; }
          printf 'p %s not-%s\np %s not-%s\ng %s %s %s\n' "$m" "$mid" "$b" "$bid" "$m" "$m" "$mid" | _shmutant_guard )"
  printf '%s\n' "$out" | grep -qx -- "kill -CONT -- $b" || fail_ "a group listing that failed kept a pid from its CONT: [$out]"
  printf '%s\n' "$out" | awk -v c="kill -CONT -- $b" -v k="kill -KILL -- -$m" '$0 == c && !ci { ci = NR } $0 == k && !ki { ki = NR } END { exit !(ci && ki && ci < ki) }' \
    || fail_ "with the group listing failed, a pid was continued after the group KILL rather than before: [$out]"
  if printf '%s\n' "$out" | awk -v p="$m" '$2 == "-CONT" { for (i = 3; i <= NF; i++) if ($i == p) f = 1 } END { exit !f }'; then
    fail_ "with the group listing failed, the verified holder was continued: [$out]"
  fi
  # A pid told twice, once with a start that no longer shows (a clock step between two listings), is
  # killed by the record that verifies, and never continued after.
  out="$( kill() { if [ "${1:-}" = -0 ]; then builtin kill "$@"; else printf 'kill %s\n' "$*"; fi; }
          printf 'p %s not-%s\np %s %s\n' "$a" "$aid" "$a" "$aid" | _shmutant_guard )"
  printf '%s\n' "$out" | grep -qx -- "kill -KILL -- $a" || fail_ "a pid told twice, verified once, was not killed: [$out]"
  if printf '%s\n' "$out" | grep -e '-CONT' | grep -qw -- "$a"; then fail_ "a pid told twice was continued after its KILL: [$out]"; fi
  # #53: a pid told twice and verified twice is named once: a second KILL by the number the first freed
  # could reach a process given it in between. And the group comes after every pid in the one KILL
  # (b verifies; m is the verified holder, in its group, killed through it alone).
  out="$( kill() { if [ "${1:-}" = -0 ]; then builtin kill "$@"; else printf 'kill %s\n' "$*"; fi; }
          printf 'p %s %s\np %s %s\np %s %s\ng %s %s %s\n' "$b" "$bid" "$b" "$bid" "$m" "$mid" "$m" "$m" "$mid" | _shmutant_guard )"
  printf '%s\n' "$out" | grep -qx -- "kill -KILL -- $b -$m" || fail_ "a pid verified twice is not named once, with the group after it: [$out]"
  # Everything it may KILL, the holder included, is stopped before any start is read: a process the
  # freezing shell had not stopped yet could otherwise end, and its number go to another, before the
  # KILL.
  out="$( kill() { if [ "${1:-}" = -0 ]; then builtin kill "$@"; else printf 'kill %s\n' "$*"; fi; }
          _shmutant_identity_table() { echo table; SHMUTANT_START=(); }
          printf 'p %s %s\ng 99999 %s %s\n' "$a" "$aid" "$b" "$bid" | _shmutant_guard )"
  printf '%s\n' "$out" | awk -v s="kill -STOP -- $a $b" '$0 == s && !si { si = NR } $0 == "table" && !ti { ti = NR } END { exit !(si && ti && si < ti) }' \
    || fail_ "what it may kill, holder included, was not stopped before any start was read: [$out]"
  # Whether one KILL line of <output> names group <pgid>.
  group_killed() { printf '%s\n' "$1" | awk -v g="-$2" '$2 == "-KILL" { for (i = 3; i <= NF; i++) if ($i == g) f = 1 } END { exit !f }'; }
  # A group whose holder has gone, carries another identity or was never named, that no verified pid
  # is in (a is not), and whose every member was told (`m`): nothing is sent to it.
  for how in mismatch gone unnamed; do
    case "$how" in
      mismatch)   set -- "p $a $aid" "g 99999 $a not-$aid" ;;
      gone)       set -- "g 99999 $((a + 1000000)) $aid" ;;
      unnamed)    set -- "g 99999 - " ;;
    esac
    out="$( kill() { if [ "${1:-}" = -0 ]; then builtin kill "$@"; else printf 'kill %s\n' "$*"; fi; }
            printf '%s\n' "$@" m | _shmutant_guard )"
    case "$out" in *-99999*) fail_ "$how: a group not shown to be the run's, its members all told, was signalled: [$out]" ;; esac
    # #51: a holder not taken for the holder is let go and never killed, even when a record of it as a
    # member verified (here a is both, and the two records disagree about it).
    if [ "$how" = mismatch ]; then
      if printf '%s\n' "$out" | grep -e '-KILL' | grep -qw -- "$a"; then fail_ "$how: a holder its group record rejects was killed through its member record: [$out]"; fi
      printf '%s\n' "$out" | grep -qx -- "kill -CONT -- $a" || fail_ "$how: a holder its group record rejects was not let go: [$out]"
    fi
    # #51: but one whose members were not all told (no `m`: the freezing shell went first, or could not
    # read them) may hold a member stopped there that nothing else reaches: it is continued, never
    # killed, a CONT being the most sent to a group nothing proves is the run's.
    out="$( kill() { if [ "${1:-}" = -0 ]; then builtin kill "$@"; else printf 'kill %s\n' "$*"; fi; }
            printf '%s\n' "$@" | _shmutant_guard )"
    printf '%s\n' "$out" | grep -qx -- 'kill -CONT -- -99999' || fail_ "$how: a group whose members were not all told was not continued: [$out]"
    if group_killed "$out" 99999; then fail_ "$how: a group not shown to be the run's was killed: [$out]"; fi
  done
  set --
  # One a verified pid is still in (m leads a group of its own) is continued, and never killed.
  out="$( kill() { if [ "${1:-}" = -0 ]; then builtin kill "$@"; else printf 'kill %s\n' "$*"; fi; }
          printf 'p %s %s\ng %s %s %s\n' "$m" "$mid" "$m" "$((a + 1000000))" "$aid" | _shmutant_guard )"
  printf '%s\n' "$out" | grep -qx -- "kill -CONT -- -$m" || fail_ "a group a verified pid is still in was not continued when its holder had gone: [$out]"
  # ...and only after that pid is killed, while it is still stopped: continued first, it could end
  # and its number go to another before its KILL.
  printf '%s\n' "$out" | awk -v c="kill -CONT -- -$m" -v k="kill -KILL -- $m" '$0 == c && !ci { ci = NR } $0 == k && !ki { ki = NR } END { exit !(ci && ki && ki < ci) }' \
    || fail_ "the group was continued before its verified member was killed: [$out]"
  if printf '%s\n' "$out" | awk -v g="-$m" '$2 == "-KILL" { for (i = 3; i <= NF; i++) if ($i == g) f = 1 } END { exit !f }'; then
    fail_ "a group whose holder had gone was killed: [$out]"
  fi
  # A holder that is there but cannot be identified shows the number is still the run's only while it
  # is stopped and in the group (a stopped process cannot end and give its number away, and one at its
  # number in another group is not it): its group is then continued, never killed. One the guard's own
  # stop did not reach (here every kill but the probe is stubbed, so m stays running), or one stopped
  # in another group, proves nothing, and its group is sent nothing once its members were all told
  # (`m`), and is continued, never killed, when they were not (#51). sh leads a group of its own and is
  # stopped; m leads one and runs.
  set -m; sleep 60 > /dev/null 2>&1 & local sh=$!; set +m
  stop_shown "$sh" || fail_ 'fixture: the holder that cannot be identified could not be stopped'
  guard_unidentified() {
    ( kill() { if [ "${1:-}" = -0 ]; then builtin kill "$@"; else printf 'kill %s\n' "$*"; fi; }
      _shmutant_identity() { return 1; }; _shmutant_identity_table() { SHMUTANT_START=(); }
      printf '%s\n' "$@" | _shmutant_guard )
  }
  # Told with `m`, so that holder is the only reason for the CONT.
  out="$(guard_unidentified "g $sh $sh $aid" m)"
  printf '%s\n' "$out" | grep -qx -- "kill -CONT -- -$sh" || fail_ "a group whose stopped holder cannot be identified was not continued: [$out]"
  case "$out" in *-KILL*) fail_ "a group whose holder cannot be identified was killed: [$out]" ;; esac
  for how in running elsewhere; do
    case "$how" in running) h="$m" ;; elsewhere) h="$sh" ;; esac
    out="$(guard_unidentified "g $m $h $aid" m)"
    case "$out" in *" -$m"*) fail_ "$how: a group whose holder cannot be identified, its members all told, was signalled: [$out]" ;; esac
    # ...and that holder, stopped by the guard to be checked, is let go.
    [ "$how" != elsewhere ] || printf '%s\n' "$out" | grep -qx -- "kill -CONT -- $sh" || fail_ "a holder it stopped and did not take for the holder was not let go: [$out]"
    out="$(guard_unidentified "g $m $h $aid")"
    printf '%s\n' "$out" | grep -qx -- "kill -CONT -- -$m" || fail_ "$how: a group whose holder cannot be identified, its members not all told, was not continued: [$out]"
    if group_killed "$out" "$m"; then fail_ "$how: a group whose holder cannot be identified was killed: [$out]"; fi
  done
  # #51: such a holder, stopped and in the group, is never shown to be the holder, members told or not,
  # even where the freeze kept it stopped: a stranger given its number after a kill from outside, stopped
  # by this guard's own stop, looks the same. Its group is continued, never killed.
  out="$(guard_unidentified "g $sh $sh $aid")"
  printf '%s\n' "$out" | grep -qx -- "kill -CONT -- -$sh" || fail_ "a group whose stopped holder cannot be identified, its members not all told, was not continued: [$out]"
  if group_killed "$out" "$sh"; then fail_ "a group whose stopped holder cannot be identified was killed: [$out]"; fi
  # #51: one whose state cannot be read at all proves nothing either: its group is never killed, and is
  # continued, so a member reached only through it is not left stopped.
  out="$( kill() { if [ "${1:-}" = -0 ]; then builtin kill "$@"; else printf 'kill %s\n' "$*"; fi; }
          _shmutant_identity() { return 1; }; _shmutant_identity_table() { SHMUTANT_START=(); }
          _shmutant_ps() { case "$*" in *stat=*) return 1 ;; esac; command -p ps "$@"; }
          printf '%s\n' "g $m $m $aid" | _shmutant_guard )"
  printf '%s\n' "$out" | grep -qx -- "kill -CONT -- -$m" || fail_ "a group whose holder cannot be read at all was not continued: [$out]"
  if group_killed "$out" "$m"; then fail_ "a group whose holder cannot be read at all was killed: [$out]"; fi
  kill -KILL "$sh" 2>/dev/null; wait "$sh" 2>/dev/null
  # The membership test does not depend on the caller's IFS.
  ( IFS=:; _shmutant_group_has "$m" 1 "$m" ) || fail_ 'a member was missed with IFS set to a colon'
  ( IFS=; _shmutant_group_has "$m" 1 "$m" ) || fail_ 'a member was missed with IFS empty'
  out="$( kill() { if [ "${1:-}" = -0 ]; then builtin kill "$@"; else printf 'kill %s\n' "$*"; fi; }; printf 'p %s %s\ng 99999 %s %s\ndone\n' "$a" "$aid" "$a" "$aid" | _shmutant_guard )"
  [[ "$out" =~ ^ready\ [0-9]+$ ]] || fail_ "\`done\` did not stand the guard down with nothing signalled: [$out]"
  out="$( kill() { if [ "${1:-}" = -0 ]; then builtin kill "$@"; else printf 'kill %s\n' "$*"; fi; }; _shmutant_guard < /dev/null )"
  [[ "$out" =~ ^ready\ [0-9]+$ ]] || fail_ "an end with nothing recorded signalled something: [$out]"
  end_group "$m" "$m:$mid" "$mc:$mcid"
  _shmutant_kill_tree_twice 0: "$a:$aid" "$b:$bid" 2>/dev/null; wait "$a" "$b" "$m" 2>/dev/null
}

# shellcheck disable=SC2034
t_guard_reads_a_moved_elapsed_start_as_a_holder_it_cannot_check() {
  # #51: in the elapsed-time identity form a clock step between the freeze's records and the guard's
  # check gives the holder, and every member told with it, another start. That form cannot tell the step
  # from a reused pid, so a holder still there is one that cannot be checked: its group is continued
  # while it is stopped and in it, never killed, so a member reached only through the group is never
  # left stopped. With the clock unmoved the group is killed; a holder
  # the step moved that runs again, or whose state cannot be read, proves nothing, and its group is
  # then continued, never killed, unless every member was told (`m`), when it is sent nothing. h leads
  # a group of its own and is stopped; r leads one and runs. Every kill but the liveness probe is
  # stubbed.
  local h r hid rid out step blind
  set -m; sleep 60 > /dev/null 2>&1 & h=$!; sleep 60 > /dev/null 2>&1 & r=$!; set +m
  stop_shown "$h" || fail_ 'fixture: the holder could not be stopped'
  hid="$(SHMUTANT_PROC=0 SHMUTANT_PS_LSTART=0 _shmutant_identity "$h")"; rid="$(SHMUTANT_PROC=0 SHMUTANT_PS_LSTART=0 _shmutant_identity "$r")"
  case "$hid $rid" in e*' 'e*) ;; *) fail_ "fixture: no elapsed-time start could be read: [$hid] [$rid]"; kill -KILL "$h" "$r" 2>/dev/null; wait "$h" "$r" 2>/dev/null; return ;; esac
  # With `blind` set, no process's state can be read either.
  guard_stepped() {
    ( SHMUTANT_PROC=0 SHMUTANT_PS_LSTART=0; step="$1"; shift
      [ -z "${blind:-}" ] || _shmutant_ps() { case "$*" in *stat=*) return 1 ;; esac; command -p ps "$@"; }
      kill() { if [ "${1:-}" = -0 ]; then builtin kill "$@"; else printf 'kill %s\n' "$*"; fi; }
      _shmutant_now() { local t="$EPOCHREALTIME"; t="${t//[!0-9]/}"; printf '%s' "$(( t + step ))"; }
      printf '%s\n' "$@" | _shmutant_guard )
  }
  out="$(guard_stepped 0 "g $h $h $hid")"
  printf '%s\n' "$out" | grep -qx -- "kill -KILL -- -$h" || fail_ "with the clock unmoved, a group whose holder verifies was not killed: [$out]"
  # #51: a process given the holder's number since (here: one whose recorded start, e0, is older than
  # its own), stopped by the guard and in the group, is a holder it cannot check, never the holder.
  out="$(guard_stepped 0 "g $h $h e0")"
  printf '%s\n' "$out" | grep -qx -- "kill -CONT -- -$h" || fail_ "the group of a stopped stranger at the holder's number was not continued: [$out]"
  case "$out" in *-KILL*) fail_ "the group of a stopped stranger at the holder's number was killed: [$out]" ;; esac
  for step in 10000000 -10000000; do
    out="$(guard_stepped "$step" "p $h $hid" "g $h $h $hid")"
    printf '%s\n' "$out" | grep -qx -- "kill -CONT -- -$h" || fail_ "with the clock stepped $step us, the group of a stopped holder was not continued: [$out]"
    case "$out" in *-KILL*) fail_ "with the clock stepped $step us, something was killed though nothing verified: [$out]" ;; esac
    # Its members all told (`m`), the holder it cannot check is then the only reason for the CONT.
    out="$(guard_stepped "$step" "p $h $hid" "g $h $h $hid" m)"
    printf '%s\n' "$out" | grep -qx -- "kill -CONT -- -$h" || fail_ "with the clock stepped $step us and its members all told, the group of a stopped holder was not continued: [$out]"
    case "$out" in *-KILL*) fail_ "with the clock stepped $step us and its members all told, something was killed: [$out]" ;; esac
    out="$(guard_stepped "$step" "g $r $r $rid" m)"
    case "$out" in *" -$r"*) fail_ "with the clock stepped $step us, the group of a holder that runs again, its members all told, was signalled: [$out]" ;; esac
    out="$(guard_stepped "$step" "g $r $r $rid")"
    printf '%s\n' "$out" | grep -qx -- "kill -CONT -- -$r" || fail_ "with the clock stepped $step us, the group of a holder that runs again, its members not all told, was not continued: [$out]"
    case "$out" in *-KILL*) fail_ "with the clock stepped $step us, the group of a holder that runs again was killed: [$out]" ;; esac
    # #51: the step and no state to be read: the holder proves nothing, and the group is continued.
    out="$(blind=1 guard_stepped "$step" "p $h $hid" "g $h $h $hid")"
    printf '%s\n' "$out" | grep -qx -- "kill -CONT -- -$h" || fail_ "with the clock stepped $step us and no state readable, the group was not continued: [$out]"
    case "$out" in *-KILL*) fail_ "with the clock stepped $step us and no state readable, something was killed: [$out]" ;; esac
  done
  kill -KILL "$h" "$r" 2>/dev/null; wait "$h" "$r" 2>/dev/null
}

# shellcheck disable=SC2034
t_guard_lets_go_a_group_member_it_was_never_told_of() {
  # #51: a freezing shell killed after its group stop and before it told the guard every member (no
  # `m`) leaves a member stopped that only the group reaches. With nothing readable at all (no start, no
  # state, no table), or in the elapsed-time form after a clock step with no state readable, the guard
  # can show nothing about the group: it continues it, so that member runs again, and kills nothing.
  # Signals are real here: kid is the member, in the group its parent l leads, and l is the holder.
  local how l lid kid i st
  local -a known=()
  for how in blind stepped; do
    rm -f "$T/kid"
    set -m; sh -c 'sleep 60 & echo "$!" > "$1"; wait' _ "$T/kid" < /dev/null > /dev/null 2>&1 & l=$!; set +m
    for (( i = 0; i < 50; i++ )); do [ -s "$T/kid" ] && break; sleep 0.1; done
    kid="$(cat "$T/kid" 2>/dev/null)"
    mapfile -t known < <(pairs_of "$l" ${kid:+"$kid"})
    case "$kid" in ''|*[!0-9]*) fail_ "$how: fixture: the member never started"; end_group "$l" "${known[@]}"; wait "$l" 2>/dev/null; continue ;; esac
    lid="$(SHMUTANT_PROC=0 SHMUTANT_PS_LSTART=0 _shmutant_identity "$l")"
    kill -STOP -- -"$l"
    stop_shown "$kid" || fail_ "$how: fixture: the member could not be stopped"
    : > "$T/kills"
    ( kill() { [ "${1:-}" = -0 ] || printf 'kill %s\n' "$*" >> "$T/kills"; builtin kill "$@"; }
      case "$how" in
        blind)   _shmutant_identity() { return 1; }; _shmutant_identity_table() { SHMUTANT_START=(); }
                 _shmutant_ps() { return 1; } ;;
        stepped) SHMUTANT_PROC=0 SHMUTANT_PS_LSTART=0
                 _shmutant_now() { local t="$EPOCHREALTIME"; t="${t//[!0-9]/}"; printf '%s' "$(( t + 10000000 ))"; }
                 _shmutant_ps() { case "$*" in *stat=*) return 1 ;; esac; command -p ps "$@"; } ;;
      esac
      printf 'g %s %s %s\n' "$l" "$l" "$lid" | _shmutant_guard ) > /dev/null 2>&1
    st="$(command -p ps -o stat= -p "$kid" 2>/dev/null)"
    case "$st" in
      *T*) fail_ "$how: a member only its group reaches was left stopped" ;;
      ''|*Z*) fail_ "$how: a member was ended though nothing about its group could be shown" ;;
    esac
    if grep -q -- '-KILL' "$T/kills"; then fail_ "$how: something was killed: [$(tr '\n' ';' < "$T/kills")]"; fi
    grep -qx -- "kill -CONT -- -$l" "$T/kills" || fail_ "$how: the group was not continued: [$(tr '\n' ';' < "$T/kills")]"
    end_group "$l" "${known[@]}"; wait "$l" 2>/dev/null; wait_gone "$kid" "" 30
  done
}

# shellcheck disable=SC2034
t_guard_on_pipe_shows_an_end_already_read() {
  # D11: what guard_on_pipe starts is shown its input's end again after a read has returned it, as a
  # guard needs whose `read -t` took that end, read at its deadline, for a timeout.
  local w g
  ends_twice() { IFS= read -r _; IFS= read -t 2 -r _; printf '%s\n' "$?" > "$T/second"; }
  guard_on_pipe ends_twice || { fail_ 'fixture: no pipe could be made'; return; }
  exec {w}>&-
  # One that never ends is left to the sweep, which ends a unit's leftovers by their start, never by a
  # bare number bash may have reaped and handed on since.
  wait_gone "$g" "" 50 || { fail_ 'the reader never ended once its input had'; return; }
  wait "$g" 2>/dev/null
  eq "$(cat "$T/second" 2>/dev/null)" 1 'a timed read is shown the end of its input after a read has returned it'
}

# shellcheck disable=SC2034
t_guard_waits_for_a_freezer_whose_elapsed_start_moved() {
  # #48, #51: while a helper of its freezing shell holds the guard's records open, the guard looks for
  # that shell by pid and start. In the elapsed-time form a clock step moves the start of a shell still
  # freezing: while that shell is as much older than the guard as it was when it told the guard its start
  # (`f`, its first record), the move is the clock's, and the guard goes on waiting rather than let go
  # what that shell is about to KILL by number; it acts once the records end. A process at that number
  # that is younger (`later`) is another: the guard acts, and ends the victim it was told of. So it is when
  # the number was given away before the guard read its first record (`told`): the gap it compares by is
  # the one the freezing shell told, never one the guard read of what then held the number. f stands in
  # for the freezing shell, d for what it froze; the clock steps ten seconds forward once the guard runs.
  local gap
  local how f d fid did w g left
  sleep 60 > /dev/null 2>&1 & f=$!
  fid="$(SHMUTANT_PROC=0 SHMUTANT_PS_LSTART=0 _shmutant_identity "$f")"
  case "$fid" in e*) ;; *) fail_ "fixture: no elapsed-time start could be read: [$fid]"; kill -KILL "$f" 2>/dev/null; wait "$f" 2>/dev/null; return ;; esac
  # f is aged well past the second etime resolves first, whichever case runs first: a process that takes
  # its number as a guard starts is then younger than f by more than that second, which an elapsed-time
  # read can tell. One started within the same second as f cannot be told from it by any such read.
  sleep 3
  # The guard, as g runs it: its records on its stdin, f its freezer, and the stand-ins below.
  freezer_guard() {
    SHMUTANT_PROC=0 SHMUTANT_PS_LSTART=0; guard_of="$f"; guard_of_id="$fid"
    eval "$(declare -f _shmutant_identity | sed '1s/^_shmutant_identity /_shmutant_identity_real /')"
    _shmutant_identity() {
      if [ "$1" = "$f" ] && [ -e "$T/reused" ]; then printf 'e%s' "$(( ${fid#e} + 50 ))"; return 0; fi
      _shmutant_identity_real "$@"
    }
    # Reused, the process at f's number is younger than f was, in every read of elapsed time: as old as
    # the guard, and ageing as it does, as a process that took the number as the guard started would.
    command() {
      # Blind, no gap can be read at all: a comparison it cannot make is no proof the shell went.
      if [ -e "$T/blind" ]; then case "$*" in "-p ps -o pid= -o etime= -p $f,"*) return 1 ;; esac; fi
      if [ -e "$T/reused" ] && [ "${1:-}" = -p ] && [ "${2:-}" = ps ]; then
        case "$*" in "-p ps -o pid= -o etime= -p $f,"*) builtin command "$@" | awk -v f="$f" '
          { p[NR] = $1; e[NR] = $2; if ($1 != f) o = $2 }
          END { for (i = 1; i <= NR; i++) print p[i], ((p[i] == f && o != "") ? o : e[i]) }'; return ;; esac
      fi
      builtin command "$@"; }
    _shmutant_now() { local t="$EPOCHREALTIME"; t="${t//[!0-9]/}"; [ ! -e "$T/stepped" ] || t=$(( t + 10000000 )); printf '%s' "$t"; }
    # What it did and when, for a failure to print (guard_trace): each look for its freezer, read
    # through, each process-table read with its status, the table it acts on, and its end. On
    # EPOCHREALTIME, which no stand-in here moves.
    eval "$(declare -f _shmutant_ps | sed '1s/^_shmutant_ps /_shmutant_ps_real /')"
    # Each line through trace_, which marks a write that failed (`$T/trace.lost`) for the unit to fail on.
    trace_() { { printf '%s %s\n' "$EPOCHREALTIME" "$*" >> "$T/trace"; } 2>/dev/null || : >> "$T/trace.lost"; }
    # No local: one would hide a caller's name from the ps (_shmutant_ps).
    _shmutant_ps() {
      _trace_ps_rc=0
      trace_ ps "$*"
      _shmutant_ps_real "$@" || _trace_ps_rc=$?
      trace_ ps read: "$_trace_ps_rc"
      return "$_trace_ps_rc"
    }
    eval "$(declare -f _shmutant_guard_freezer_there | sed '1s/^_shmutant_guard_freezer_there /_freezer_there_real /')"
    _shmutant_guard_freezer_there() {
      local r=0
      trace_ look
      _freezer_there_real || r=$?
      trace_ look read: "$r"
      return "$r"
    }
    eval "$(declare -f _shmutant_identity_table | sed '1s/^_shmutant_identity_table /_identity_table_real /')"
    _shmutant_identity_table() { trace_ acts; _identity_table_real; }
    _shmutant_guard > /dev/null 2>&1
    trace_ ended: "$?"
  }
  # guard_trace — the case's trace, each line timed from the guard's start, on one line.
  guard_trace() {
    command -p awk 'NR == 1 { t = $1 } { sub(/^[^ ]* /, sprintf("%.3fs ", $1 - t), $0); printf "%s%s", (NR > 1 ? "; " : ""), $0 }' "$T/trace" 2>/dev/null
  }
  # Last, `gone`: the freezing shell is killed and reaped while its records stay open, and the guard acts.
  for how in step later told blind gone; do
    rm -f "$T/stepped" "$T/reused" "$T/blind" "$T/trace.lost"
    printf '%s started\n' "$EPOCHREALTIME" > "$T/trace" || fail_ "$how: fixture: the guard's trace could not be started"
    sleep 60 > /dev/null 2>&1 & d=$!
    did="$(SHMUTANT_PROC=0 SHMUTANT_PS_LSTART=0 _shmutant_identity "$d")"
    stop_shown "$d" || fail_ "$how: fixture: what the freezer froze could not be stopped"
    # The guard holds no writer of its own records: its end of them is the read end alone.
    guard_on_pipe freezer_guard || { fail_ "$how: fixture: no pipe could be made"; kill -KILL "$d" 2>/dev/null; wait "$d" 2>/dev/null; continue; }
    # The gap as f's shell would read it of itself and the guard (g runs _shmutant_guard as itself).
    gap="$(_shmutant_elapsed_gap "$f" "$g")" || gap=""
    [ -n "$gap" ] || fail_ "$how: fixture: no gap could be read"
    [ "$how" != told ] || : > "$T/reused"
    printf 'f %s %s\np %s %s\n' "$fid" "$gap" "$d" "$did" >&"$w"
    sleep 0.5
    case "$how" in
      step) : > "$T/stepped" ;; blind) : > "$T/stepped"; : > "$T/blind" ;; later) : > "$T/reused" ;;
      gone) kill -KILL "$f" 2>/dev/null; wait "$f" 2>/dev/null ;;
    esac
    if [ "$how" = step ] || [ "$how" = blind ]; then
      # Two of the guard's looks for its freezer, one a second.
      sleep 2.5
      case "$(command -p ps -o stat= -p "$d" 2>/dev/null)" in
        *T*) ;;
        *) fail_ "$how: the guard took a freezer whose start moved with the clock for gone, and acted while it was there [$(guard_trace)]" ;;
      esac
      kill -0 "$g" 2>/dev/null || fail_ "$how: the guard ended while its freezer was still there [$(guard_trace)]"
      printf '%s records end\n' "$EPOCHREALTIME" >> "$T/trace"
      exec {w}>&-
      if ! wait_gone "$g" "" 100; then fail_ "$how: the guard did not act once its records ended [$(guard_trace)]"
      # A guard that ended on its own wrote its end last: a trace without it lost what it was told to keep.
      elif [ -e "$T/trace.lost" ] || ! command -p grep -q ' ended: ' "$T/trace" 2>/dev/null; then fail_ "$how: fixture: the guard's trace was lost [$(guard_trace)]"
      fi
      # d's start moved with the clock too: it is let go, never left stopped.
      left="$(none_stopped 50 "$d")" || fail_ "$how: the guard left [$left] stopped once its records ended [$(guard_trace)]"
    else
      # Waited on by its start in this host's own form (read on entry): `did` is in the elapsed-time one.
      wait_gone "$d" "" 50 || fail_ "$how: the guard took another process at its freezer's number for it, and left the victim $(command -p ps -o stat= -p "$d" 2>/dev/null | tr -d ' ') [$(guard_trace)]"
      exec {w}>&-
    fi
    kill -KILL "$g" "$d" 2>/dev/null; wait "$g" "$d" 2>/dev/null
  done
  kill -KILL "$f" 2>/dev/null; wait "$f" 2>/dev/null
}

# shellcheck disable=SC2034
t_ps_end_signals_a_job_only_through_bash_s_record() {
  # #53: the bounded read ends its ps or its timer through the job (`kill %<job>`), which bash signals
  # with SIGCHLD blocked and only while its record shows the process alive: a check and a signal in one
  # step, so a job reaped between them is sent nothing, where a KILL by number could reach a process
  # given that number. Witnessed by a trace of the call, in a shell made as the bounded read makes its
  # own (job control on and off again first). A pid that is not one of its jobs is sent nothing. A job
  # killed and reaped between the listing and the signal (staged by a DEBUG trap on that line) leaves
  # the call to return as usual. Nothing there can show what was sent: the number is free, and no
  # process holds it to be reached. That bash sends nothing then is its source's (`jobs.c` `kill_pid`,
  # D9); what this unit shows is that the signal goes that way.
  local out
  out="$( ( builtin set -m; builtin set +m
            sleep 30 & a=$!
            PS4='+ '; exec {x}>"$T/trace"; BASH_XTRACEFD=$x; set -x
            _shmutant_ps_end "$a"; _shmutant_ps_end 2147483000
            set +x; exec {x}>&-
            wait "$a"; printf '%s' "$?" ) 2>/dev/null )"
  eq "$out" 137 'the job was ended by its KILL'
  grep -Eq '^\++ builtin kill -KILL %[1-9][0-9]*$' "$T/trace" 2>/dev/null || fail_ "the job was not signalled through its job: [$(grep kill "$T/trace" 2>/dev/null | tr '\n' ';')]"
  if grep -E '^\++ builtin kill' "$T/trace" 2>/dev/null | grep -Evq '%[1-9][0-9]*$'; then fail_ "a signal was sent by number: [$(grep kill "$T/trace" | tr '\n' ';')]"; fi
  [ "$(grep -Ec '^\++ builtin kill' "$T/trace" 2>/dev/null)" = 1 ] || fail_ "a pid that is no job of the shell was signalled: [$(grep kill "$T/trace" 2>/dev/null | tr '\n' ';')]"
  # The reap staged just before the signal: the call still returns, with status 0.
  out="$( ( builtin set -m; builtin set +m
            sleep 30 & a=$!
            set -T
            trap 'case "$BASH_COMMAND" in "builtin kill -KILL"*) trap - DEBUG; builtin kill -KILL "$a"; wait "$a" 2>/dev/null; printf staged ;; esac' DEBUG
            _shmutant_ps_end "$a"; rc=$?
            trap - DEBUG; set +T
            printf ' %s' "$rc" ) 2>/dev/null )"
  eq "$out" 'staged 0' 'a job reaped between its listing and its signal'
  # Through the bounded read itself, no handler of the caller's runs between the listing and the signal:
  # a DEBUG trap its functrace hands down could reap the job there and start another under the same job
  # number, which the signal would then reach. Here the trap only marks that it ran at that line.
  rm -f "$T/trapped"
  out="$( ( set -T
            trap 'case "$BASH_COMMAND" in "builtin kill -KILL"*) printf x >> "$T/trapped" ;; esac' DEBUG
            SHMUTANT_PS_BOUND=5 _shmutant_ps -o pid= -p "$BASHPID" ) 2>/dev/null )"
  [ -n "${out//[[:space:]]/}" ] || fail_ 'fixture: the bounded read under a DEBUG trap answered nothing'
  [ ! -e "$T/trapped" ] || fail_ "a caller's DEBUG trap ran between the bounded read's job listing and its signal"
}

# shellcheck disable=SC2034
t_guard_gives_up_on_a_process_table_that_stalls() {
  # #51: once its freezing shell is gone, nothing but the guard bounds its own process-table reads, so
  # each gives up after its bound (_shmutant_ps) and reads as a table that could not be read: what the
  # guard stopped is continued, never killed and never left stopped, without waiting out the stall. The
  # bounded read passes an answer through with its status, and ends a ps that stalls, so nothing of it
  # is left running. A ps that stalls is a stub that prints a line, records its pid and sleeps; the
  # guard's bound is cut to a second by a wrapper that leaves a read with no bound unbounded.
  local d did out rc want sp g left
  sleep 60 > /dev/null 2>&1 & d=$!
  out="$(SHMUTANT_PS_BOUND=5 _shmutant_ps -o pid= -p "$d")"; rc=$?
  rc_is "$rc" 0 'a bounded ps that answers keeps its status'
  eq "${out//[[:space:]]/}" "$d" 'a bounded ps that answers keeps its output'
  want=0; command -p ps -o pid= -p 2147483000 > /dev/null 2>&1 || want=$?
  rc=0; SHMUTANT_PS_BOUND=5 _shmutant_ps -o pid= -p 2147483000 > /dev/null 2>&1 || rc=$?
  eq "$rc" "$want" 'a bounded ps that fails keeps its status'
  # The end of its output does not end a caller that has errexit on. A shell of its own: a unit runs on
  # the left of `||`, where bash ignores errexit, `set -e` included.
  SHMUTANT="$SHMUTANT" D="$d" "$BASH" -c '. "$SHMUTANT" || exit 9; set -e; SHMUTANT_PS_BOUND=5 _shmutant_ps -o pid= -p "$D" > /dev/null; printf returned' > "$T/eps" 2>/dev/null
  eq "$(cat "$T/eps" 2>/dev/null)" returned 'a bounded ps returns to a caller with errexit on'
  # A bound that is not a whole number of seconds from 1 to 999 is no bound, never a read that fails.
  for want in soon 00 1000; do
    out="$(SHMUTANT_PS_BOUND="$want" _shmutant_ps -o pid= -p "$d" 2>/dev/null)"
    eq "${out//[[:space:]]/}" "$d" "a bound of [$want] leaves the ps unbounded"
  done
  # A caller's functions named sleep and jobs neither cut the bound short nor keep a stall from ending: a
  # ps that answers within the bound is still read, and one that stalls is still ended. Nor does a
  # function named exit, which a run's own wrapper defines, end the read's helper in either case: one
  # that read the table again would recurse without end. Here it only marks that it was run.
  # Not captured by $(…): the capture's pipe is held open by the bounded read's own helper until it ends,
  # so a capture would wait out a stall that was not ended, and the check after it would pass on nothing.
  rm -f "$T/stalled.pid" "$T/shadowed" "$T/exit-fn"
  ( sleep() { :; }; jobs() { :; }; exit() { printf 'ran\n' >> "$T/exit-fn"; builtin exit "$@"; }
    command() {
      if [ "${1:-}" = -p ] && [ "${2:-}" = ps ]; then
        case "$3" in -A) printf '%s\n' "$BASHPID" > "$T/stalled.pid"; exec /bin/sleep 30 ;; *) builtin command -p sleep 0.5; printf 'slow\n'; return 0 ;; esac
      fi
      builtin command "$@"; }
    SHMUTANT_PS_BOUND=3 _shmutant_ps -o pid=; printf 'rc=%s\n' "$?"
    SHMUTANT_PS_BOUND=1 _shmutant_ps -A > /dev/null; printf 'rc=%s\n' "$?" ) > "$T/shadowed" 2>/dev/null
  eq "$(cat "$T/shadowed" 2>/dev/null)" "$(printf 'slow\nrc=0\nrc=124')" 'a caller function named sleep cuts no bound short'
  [ ! -e "$T/exit-fn" ] || fail_ "a function named exit ended the bounded read's helper: [$(tr '\n' ' ' < "$T/exit-fn")]"
  sp="$(cat "$T/stalled.pid" 2>/dev/null)"
  if [ -n "$sp" ] && ! wait_gone "$sp" "" 30; then fail_ 'a caller function named jobs kept a ps that stalled from being ended'; kill -KILL "$sp" 2>/dev/null; fi
  # A caller with job control on does not keep a stall from being ended.
  rm -f "$T/stalled.pid"
  ( set -m
    command() { if [ "${1:-}" = -p ] && [ "${2:-}" = ps ]; then printf '%s\n' "$BASHPID" > "$T/stalled.pid"; exec /bin/sleep 30; fi; builtin command "$@"; }
    SHMUTANT_PS_BOUND=1 _shmutant_ps -A > /dev/null ) > /dev/null 2>&1
  sp="$(cat "$T/stalled.pid" 2>/dev/null)"
  if [ -z "$sp" ]; then fail_ 'fixture: the stalled ps under job control never started'
  elif ! wait_gone "$sp" "" 30; then fail_ 'with job control on, a ps that stalled was left running'; kill -KILL "$sp" 2>/dev/null; fi
  # Output that cannot be written is a failed call, as it is for the ps it wraps.
  rc=0; SHMUTANT_PS_BOUND=5 _shmutant_ps -o pid= -p "$d" >&- 2>/dev/null || rc=$?
  [ "$rc" != 0 ] || fail_ 'a bounded ps whose output could not be written succeeded'
  rm -f "$T/stalled.pid"
  rc=0
  out="$( command() { if [ "${1:-}" = -p ] && [ "${2:-}" = ps ]; then printf 'partial\n'; printf '%s\n' "$BASHPID" > "$T/stalled.pid"; exec sleep 30; fi; builtin command "$@"; }
          SHMUTANT_PS_BOUND=1 _shmutant_ps -A )" || rc=$?
  rc_is "$rc" 124 'a bounded ps that stalls gives up'
  eq "$out" '' 'a bounded ps that stalls prints nothing of what it read'
  sp="$(cat "$T/stalled.pid" 2>/dev/null)"
  if [ -z "$sp" ]; then fail_ 'fixture: the stalled ps never started'
  elif ! wait_gone "$sp" "" 30; then fail_ 'a ps that stalled was left running'; kill -KILL "$sp" 2>/dev/null; fi
  # The guard: its table read stalls, and it lets go what it stopped.
  did="$(SHMUTANT_PROC=0 SHMUTANT_PS_LSTART=0 _shmutant_identity "$d")"
  rm -f "$T/stalled.pid"
  # #86: started by a freezing shell, whose reads given up on leave its freeze unsettled, the guard
  # says nothing of that freeze for a read of its own.
  rm -f "$T/guard-unsettled" "$T/guard-said"
  ( SHMUTANT_PROC=0 SHMUTANT_PS_LSTART=0
    exec {uf}> "$T/guard-unsettled" {sf}> "$T/guard-said"; SHMUTANT_UNSETTLED_FD="$uf"; SHMUTANT_PS_UNSETTLES="$sf"
    eval "$(declare -f _shmutant_ps | sed '1s/^_shmutant_ps /_shmutant_ps_real /')"
    _shmutant_ps() { if [ -n "${SHMUTANT_PS_BOUND:-}" ]; then SHMUTANT_PS_BOUND=1 _shmutant_ps_real "$@"; else _shmutant_ps_real "$@"; fi; }
    command() { if [ "$*" = "-p ps -A -o pid= -o etime=" ]; then printf '%s\n' "$BASHPID" > "$T/stalled.pid"; exec sleep 60; fi; builtin command "$@"; }
    printf 'p %s %s\n' "$d" "$did" | _shmutant_guard ) > /dev/null 2>&1 & g=$!
  wait_gone "$g" "" 80 || fail_ 'the guard waited on a process table that stalled'
  [ ! -s "$T/guard-unsettled" ] && [ ! -s "$T/guard-said" ] || fail_ "a guard that gave up on a read of its own reported its freeze unsettled: [$(cat "$T/guard-unsettled" "$T/guard-said" 2>/dev/null | tr '\n' ';')]"
  sp="$(cat "$T/stalled.pid" 2>/dev/null)"
  [ -n "$sp" ] || fail_ 'fixture: the guard never read its table'
  [ -z "$sp" ] || wait_gone "$sp" "" 30 || { fail_ 'the guard left the ps that stalled running'; kill -KILL "$sp" 2>/dev/null; }
  wait "$g" 2>/dev/null
  left="$(none_stopped 30 "$d")" || fail_ "a table read that stalled left [$left] stopped"
  kill -0 "$d" 2>/dev/null || fail_ 'a process the guard could not verify was killed'
  kill -KILL "$d" 2>/dev/null; wait "$d" 2>/dev/null
}

# shellcheck disable=SC2034
t_freeze_gives_up_on_a_process_table_that_stalls() {
  # #86: the shell doing a freeze bounds every read of the process table it makes, its own and those
  # of each step it calls, as its guard does: one that does not answer is given up on after the bound
  # (_shmutant_ps) and is then a table that could not be read, which the freeze has a path for. So a
  # freeze returns through a ps that stalls on the members of its group, at their first read
  # (`members`) and at the read after their starts (`members-again`): they cannot be told, the holder
  # is kept stopped, and the group is ended through it. Through one that stalls on the listing a walk
  # reads, by recorded starts (`walk-lstart`) and by elapsed times (`walk-etime`): the root is ended,
  # and what the walk never reached is left running. Through one that stalls on how much older the
  # shell is than its guard (`gap`, where starts are elapsed times): the tree is ended whole. And
  # through one that stalls on every read the shell makes (`all`): nothing can then be shown to be the
  # run's, so the group of a holder whose start was read before is continued, never killed and never
  # left stopped (D12). A freeze that gave up on a read is reported unsettled, whichever read it was
  # (D17); one none of whose reads stalls ends its tree and is not (`none`). Each ps that stalls is a
  # sleep in its place, which the read's own bound ends.
  local how h kid root fz left p i
  local -a known=() kids=() STILL=()
  for how in none members members-again walk-lstart walk-etime gap all; do
    if [ "$how" = walk-lstart ] && ! ( SHMUTANT_PROC=0; unset SHMUTANT_PS_LSTART; _shmutant_identity "$BASHPID" > /dev/null; [ "${SHMUTANT_PS_LSTART:-}" = 1 ] ); then
      echo "note: $_unit: ps prints no lstart here; walk-lstart skipped"; continue
    fi
    rm -f "$T/returned" "$T/unsettled" "$T/stalled" "$T/said"
    h=""; root=""; kid=""; known=(); kids=()
    case "$how" in
      walk-*|gap|none)
        # In a process group of its own (job control, for this spawn only): where an orphan that ends
        # beside a stopped member of its group has the kernel hang that group up, it is not the unit's.
        set -m; ( sleep 60 & sleep 60 & wait ) > /dev/null 2>&1 & root=$!; set +m
        wait_descendants "$root" 2
        mapfile -t kids < <(_shmutant_snapshot "$root")
        mapfile -t known < <(pairs_of "$root"); known+=("${kids[@]}")
        if [ "${#known[@]}" != 3 ]; then
          fail_ "$how: fixture: the tree never had its two children"
          _shmutant_kill_tree KILL "$root" "$root:"; wait "$root" 2>/dev/null; continue
        fi ;;
      *)
        set -m; sh -c 'sleep 60 & exec sleep 60' < /dev/null > /dev/null 2>&1 & h=$!; set +m
        disown "$h"
        for (( i = 0; i < 50; i++ )); do kid="$(_shmutant_descendants "$h" | head -n 1)"; [ -z "$kid" ] || break; sleep 0.1; done
        mapfile -t known < <(pairs_of "$h" ${kid:+"$kid"})
        if [ "${#known[@]}" != 2 ]; then
          fail_ "$how: fixture: the group never had its two members"
          end_group "$h" "${known[@]}"; continue
        fi ;;
    esac
    ( SHMUTANT_PROC=0; SHMUTANT_PS_LSTART=0; [ "$how" != walk-lstart ] || SHMUTANT_PS_LSTART=1
      stalls() {
        case "$how: ${FUNCNAME[*]} " in
          # The group's first read comes before its starts are, the second after: no call is counted.
          members:*" _shmutant_guard_members "*)       [ "$*" = "-A -o pid= -o pgid=" ] && [ "${#SHMUTANT_START[@]}" -eq 0 ]; return ;;
          members-again:*" _shmutant_guard_members "*) [ "$*" = "-A -o pid= -o pgid=" ] && [ "${#SHMUTANT_START[@]}" -gt 0 ]; return ;;
          walk-lstart:*) [ "$*" = "-A -o pid= -o ppid= -o lstart=" ]; return ;;
          walk-etime:*)  [ "$*" = "-A -o pid= -o ppid= -o etime=" ]; return ;;
          gap:*" _shmutant_elapsed_gap "*) return 0 ;;
          # The freezing shell's reads alone: its guard's are the guard's own, under the guard's bound.
          all:*" _shmutant_guard "*) return 1 ;;
          all:*" _shmutant_kill_tree_guarded "*) return 0 ;;
        esac
        return 1
      }
      stall_ps_reads
      exec {uf}> "$T/unsettled"; SHMUTANT_UNSETTLED_FD="$uf"
      if [ -n "$h" ]; then
        holder="$h"; holderid="$(_shmutant_identity "$h")"
        _shmutant_kill_tree_twice -g "$h" "$h:"
      else
        _shmutant_kill_tree_twice "$root:$(_shmutant_identity "$root")"
      fi
      : > "$T/returned" ) > /dev/null 2> "$T/said" & fz=$!
    if ! wait_gone "$fz" "" 250 || [ ! -e "$T/returned" ]; then
      fail_ "$how: a freeze waited on a read of the process table that stalled"
      # Its shell and the ps it waits on, then what it had stopped; the cases after it would wait as long.
      _shmutant_kill_tree KILL "$fz" "$fz:"; wait "$fz" 2>/dev/null
      if [ -n "$h" ]; then end_group "$h" "${known[@]}"; else _shmutant_kill_tree KILL "" "${known[@]}"; wait "$root" 2>/dev/null; fi
      break
    fi
    wait "$fz" 2>/dev/null
    if [ "$how" = none ]; then
      [ ! -s "$T/unsettled" ] || fail_ 'none: a freeze none of whose reads stalled was reported unsettled'
      ! grep -q 'did not answer within' "$T/said" 2>/dev/null || fail_ 'none: a freeze none of whose reads stalled said one was given up on'
    else
      stalled_ps_ended "$how"
      grep -qx unsettled "$T/unsettled" 2>/dev/null || fail_ "$how: a freeze that gave up on a read of the process table was not reported unsettled"
      # Said on the freeze's own stderr (it has no descriptor to report on here), whatever redirection
      # the reader of the table put on its read.
      grep -q 'did not answer within 1 seconds' "$T/said" 2>/dev/null || fail_ "$how: a freeze that gave up on a read of the process table did not say so: [$(head -c 300 "$T/said" 2>/dev/null | tr '\n' ';')]"
    fi
    case "$how" in
      none)
        all_gone 50 "${known[@]}" || fail_ "none: fixture: a freeze none of whose reads stalled left its tree (pid ppid pgid stat args): $(listed "${STILL[@]}")" ;;
      members*)
        all_gone 50 "${known[@]}" || fail_ "$how: a group whose members could not be read was not ended through its holder (pid ppid pgid stat args): $(listed "${STILL[@]}")" ;;
      walk-*)
        all_gone 50 "${known[0]}" || fail_ "$how: the root of a walk that could not be read was not ended"
        left="$(none_stopped 30 "${kids[@]%%:*}")" || fail_ "$how: a walk that could not be read left [$left] stopped" ;;
      gap)
        all_gone 50 "${known[@]}" || fail_ "gap: a freeze that could not read how much older it is than its guard left its tree (pid ppid pgid stat args): $(listed "${STILL[@]}")" ;;
      all)
        left="$(none_stopped 50 "${known[@]%%:*}")" || fail_ "all: a group that could not be shown to be the run's was left stopped: [$left]"
        for p in "${known[@]}"; do
          ! wait_gone "${p%%:*}" "${p#*:}" 1 || fail_ "all: a process of a group that could not be shown to be the run's was killed (pid ${p%%:*})"
        done ;;
    esac
    if [ -n "$h" ]; then end_group "$h" "${known[@]}"; else _shmutant_kill_tree KILL "" "${known[@]}"; wait "$root" 2>/dev/null; fi
    all_gone 50 "${known[@]}" || fail_ "$how: fixture: the processes of the case were left behind: $(listed "${STILL[@]}")"
  done
  # A freeze whose first read is given up on once the reader of its stderr has gone still records it:
  # the words cannot be written, and that must not end the read (SIGPIPE) before the record is.
  local pw sp=0
  ( exec {pw}> >(:); wait "$!"; echo x >&"$pw" ) 2>/dev/null || sp=$?
  if [ "$sp" != 141 ]; then
    echo "note: $_unit: SIGPIPE is ignored here; a give-up said to a reader that has gone is not exercised"
  else
    rm -f "$T/returned" "$T/unsettled" "$T/stalled"
    set -m; ( sleep 60 & sleep 60 & wait ) > /dev/null 2>&1 & root=$!; set +m
    wait_descendants "$root" 2
    mapfile -t kids < <(_shmutant_snapshot "$root")
    mapfile -t known < <(pairs_of "$root"); known+=("${kids[@]}")
    exec {pw}> >(:); wait "$!" 2>/dev/null
    ( SHMUTANT_PROC=0; SHMUTANT_PS_LSTART=0
      # The freezing shell's reads until its guard is up, which its first is among; never the guard's.
      stalls() {
        case " ${FUNCNAME[*]} " in
          *" _shmutant_guard "*) return 1 ;;
          *" _shmutant_kill_tree_guarded "*) [ -z "${guard_w:-}" ]; return ;;
        esac
        return 1
      }
      stall_ps_reads
      exec {uf}> "$T/unsettled"; SHMUTANT_UNSETTLED_FD="$uf"
      _shmutant_kill_tree_twice "$root:$(_shmutant_identity "$root")"
      : > "$T/returned" ) > /dev/null 2>&"$pw" & fz=$!
    exec {pw}>&-
    if ! wait_gone "$fz" "" 250 || [ ! -e "$T/returned" ]; then
      fail_ 'first: a freeze whose stderr had no reader waited on a read of the process table that stalled'
      _shmutant_kill_tree KILL "$fz" "$fz:"
    fi
    wait "$fz" 2>/dev/null
    stalled_ps_ended first
    grep -qx unsettled "$T/unsettled" 2>/dev/null || fail_ 'first: a give-up that could not be said to a reader that had gone was not recorded'
    _shmutant_kill_tree KILL "" "${known[@]}"; wait "$root" 2>/dev/null
    all_gone 50 "${known[@]}" || fail_ "first: fixture: the processes of the case were left behind: $(listed "${STILL[@]}")"
  fi
  # #95: the first read of a freeze is made with SIGPIPE already ignored, as every later one is: the
  # disposition is read inside that read's own substitution, at the first look of the freeze. (Where
  # this shell started with SIGPIPE ignored nothing can restore its default, and the row that does so
  # for that read cannot go red here: the suite's self-mutation runs with it restored.)
  rm -f "$T/pipe-at-first"
  local rid fzid
  sleep 60 > /dev/null 2>&1 & root=$!
  rid="$(_shmutant_identity "$root")"
  ( eval "$(declare -f _shmutant_identity | sed '1s/^_shmutant_identity /_identity_spied /')"
    _shmutant_identity() { [ -e "$T/pipe-at-first" ] || builtin trap -p PIPE >| "$T/pipe-at-first"; _identity_spied "$@"; }
    _shmutant_kill_tree_twice "$root:$(_identity_spied "$root")" ) > /dev/null 2>&1 & fz=$!
  fzid="$(_shmutant_identity "$fz")"
  wait_gone "$fz" "$fzid" 250 || { fail_ 'pipe-at-first: a freeze that stalls on nothing did not return'; _shmutant_kill_tree KILL "$fz" "$fz:$fzid"; }
  wait "$fz" 2>/dev/null
  wait_gone "$root" "$rid" 50 || { fail_ 'pipe-at-first: the tree a freeze was given was not ended'; end_tree "$root" "$rid"; }
  wait "$root" 2>/dev/null
  eq "$(cat "$T/pipe-at-first" 2>/dev/null)" "trap -- '' SIGPIPE" 'the first read of a freeze is made with SIGPIPE ignored'
  # The report itself (_shmutant_ps_gave_up): one line on the descriptor the runner named, and said
  # on the descriptor its freeze kept for it (SHMUTANT_PS_UNSETTLES), never on the stderr of the read.
  local out v
  rm -f "$T/told" "$T/said" "$T/pool"
  out="$( exec {sf}> "$T/said" {uf}> "$T/told" {vf}> "$T/pool"; SHMUTANT_PS_UNSETTLES="$sf"; SHMUTANT_UNSETTLED_FD="$uf"; SHMUTANT_VERDICT_FD="$vf"
          _shmutant_ps_gave_up 7 2>&1 )"
  eq "$(cat "$T/told" 2>/dev/null; printf .)" $'unsettled\n.' 'a give-up is one line on the descriptor the runner named'
  has "$(cat "$T/said" 2>/dev/null)" 'did not answer within 7 seconds' 'a give-up is said on the descriptor its freeze kept for it'
  eq "$out" '' 'a give-up says nothing on the stderr of the read itself'
  eq "$(cat "$T/pool" 2>/dev/null)" '' 'a give-up that was recorded tells the pool nothing'
  # A record that cannot be written (here the runner's descriptor is open for reading only) is said,
  # and told to the pool on the worker's channel, which makes the pass a harness error.
  local said1="shmutant: a read of the process table did not answer within 7 seconds and was given up on, so the process tree being ended is not known to have been frozen whole"
  local told_pool="shmutant: the run could not be told that its freeze is unsettled; its pool was told, so its verdict is not accepted"
  local told_none="shmutant: the run could not be told that its freeze is unsettled, nor could its pool be told, so the verdict it reaches may be accepted"
  rm -f "$T/said" "$T/pool"
  ( exec {sf}>| "$T/said" {uf}< /dev/null {vf}>| "$T/pool" || exit 9; SHMUTANT_PS_UNSETTLES="$sf"; SHMUTANT_UNSETTLED_FD="$uf"; SHMUTANT_VERDICT_FD="$vf"
    _shmutant_ps_gave_up 7 ) > /dev/null 2>&1
  eq "$(cat "$T/said" 2>/dev/null)" "$said1"$'\n'"$told_pool" 'a give-up whose record could not be written says so, and that its pool was told'
  eq "$(cat "$T/pool" 2>/dev/null; printf .)" $'unrecorded\n.' 'a give-up whose record could not be written is told to the pool, one whole line'
  # And a pool that cannot be told either is said as well, with no word that its verdict is refused.
  rm -f "$T/said"
  ( exec {sf}>| "$T/said" {uf}< /dev/null {vf}< /dev/null || exit 9; SHMUTANT_PS_UNSETTLES="$sf"; SHMUTANT_UNSETTLED_FD="$uf"; SHMUTANT_VERDICT_FD="$vf"
    _shmutant_ps_gave_up 7 ) > /dev/null 2>&1
  eq "$(cat "$T/said" 2>/dev/null)" "$said1"$'\n'"$told_none" 'a give-up that neither the runner nor the pool could be told of says so, and that its verdict may stand'
  # With a runner that cannot be told and no pool's channel here, only that is said.
  rm -f "$T/said"
  ( exec {sf}>| "$T/said" {uf}< /dev/null || exit 9; SHMUTANT_PS_UNSETTLES="$sf"; SHMUTANT_UNSETTLED_FD="$uf"; SHMUTANT_VERDICT_FD=""
    _shmutant_ps_gave_up 7 ) > /dev/null 2>&1
  eq "$(cat "$T/said" 2>/dev/null)" "$said1"$'\n''shmutant: the run could not be told that its freeze is unsettled' 'a give-up with no pool to tell says only that its runner was not told'
  # A closed descriptor is a write that failed, whichever it is: a write to it must not reach a copy of
  # a stream that took its number meanwhile (here the stdout and stderr of the give-up, a file of its own).
  local cf gst
  rm -f "$T/said" "$T/pool" "$T/out"
  ( exec {sf}>| "$T/said" {vf}>| "$T/pool" {cf}> /dev/null || exit 9; exec {cf}>&-
    SHMUTANT_PS_UNSETTLES="$sf"; SHMUTANT_UNSETTLED_FD="$cf"; SHMUTANT_VERDICT_FD="$vf"
    _shmutant_ps_gave_up 7 ) >| "$T/out" 2>&1
  eq "$(cat "$T/pool" 2>/dev/null; printf .)|$(cat "$T/out" 2>/dev/null)" $'unrecorded\n.|' 'a give-up whose runner'"'"'s descriptor is closed tells the pool, and writes nowhere else'
  eq "$(cat "$T/said" 2>/dev/null)" "$said1"$'\n'"$told_pool" 'and says its pool was told'
  rm -f "$T/said" "$T/out"
  ( exec {sf}>| "$T/said" {uf}< /dev/null {cf}> /dev/null || exit 9; exec {cf}>&-
    SHMUTANT_PS_UNSETTLES="$sf"; SHMUTANT_UNSETTLED_FD="$uf"; SHMUTANT_VERDICT_FD="$cf"
    _shmutant_ps_gave_up 7 ) >| "$T/out" 2>&1
  eq "$(cat "$T/out" 2>/dev/null)" '' 'a give-up whose pool'"'"'s descriptor is closed writes nowhere else'
  eq "$(cat "$T/said" 2>/dev/null)" "$said1"$'\n'"$told_none" 'and says its pool could not be told'
  # #95: a channel closed before its freeze began is one the freeze cannot write to, though the copy
  # of its stderr the freeze makes first may take that number: a give-up on the first read goes to the
  # pool when the runner's channel is closed, is said to be told to neither when the pool's is closed
  # too, and nothing is written where the words go.
  for v in runner both; do
    rm -f "$T/stalled" "$T/pool" "$T/said"
    sleep 60 > /dev/null 2>&1 & root=$!
    rid="$(_shmutant_identity "$root")"
    ( SHMUTANT_PROC=0; SHMUTANT_PS_LSTART=0
      stalls() {
        case " ${FUNCNAME[*]} " in
          *" _shmutant_guard "*) return 1 ;;
          *" _shmutant_kill_tree_guarded "*) [ -z "${guard_w:-}" ]; return ;;
        esac
        return 1
      }
      rid="$(_shmutant_identity "$root")"
      stall_ps_reads
      if [ "$v" = runner ]; then
        exec {vf}>| "$T/pool" {err_fd}>| "$T/said" {cf}> /dev/null || exit 9; exec {cf}>&-
        SHMUTANT_UNSETTLED_FD="$cf"; SHMUTANT_VERDICT_FD="$vf"
      else
        exec {uf}< /dev/null {err_fd}>| "$T/said" {cf}> /dev/null || exit 9; exec {cf}>&-
        SHMUTANT_UNSETTLED_FD="$uf"; SHMUTANT_VERDICT_FD="$cf"
      fi
      _shmutant_kill_tree_twice "$root:$rid" ) > /dev/null 2>&1 & fz=$!
    fzid="$(_shmutant_identity "$fz")"
    if ! wait_gone "$fz" "$fzid" 250; then
      fail_ "closed-before-$v: a freeze waited on a read of the process table that stalled"
      _shmutant_kill_tree KILL "$fz" "$fz:$fzid"; wait "$fz" 2>/dev/null
      end_tree "$root" "$rid"
      break
    fi
    wait "$fz" 2>/dev/null
    wait_gone "$root" "$rid" 50 || { fail_ "closed-before-$v: the tree a freeze was given was not ended"; end_tree "$root" "$rid"; }
    wait "$root" 2>/dev/null
    stalled_ps_ended "closed-before-$v"
    if [ "$v" = runner ]; then
      eq "$(cat "$T/pool" 2>/dev/null; printf .)" $'unrecorded\n.' 'a freeze whose runner'"'"'s channel was closed before it began tells the pool of its give-up'
    else
      has "$(cat "$T/said" 2>/dev/null)" 'nor could its pool be told' 'a freeze whose runner'"'"'s and pool'"'"'s channels were closed before it began says it told neither'
    fi
    gst=0; grep -qxE 'unsettled|unrecorded' "$T/said" 2>/dev/null || gst=$?
    [ "$gst" = 1 ] || fail_ "$v: a freeze whose channel was closed before it began wrote to it where its words go (grep status $gst)"
  done
  # The descriptor written may be stderr itself, open or closed, and a function named exec that
  # cannot be unset is a write that failed.
  rm -f "$T/two"
  ( exec 2>| "$T/two"; _shmutant_tell_fd 2 hello ) || fail_ 'a line could not be written to an open stderr'
  eq "$(cat "$T/two" 2>/dev/null; printf .)" $'hello\n.' 'a line written to stderr reaches it'
  v=0; ( exec 2>&-; _shmutant_tell_fd 2 hello ) > /dev/null || v=$?
  eq "$v" 1 'a line written to a closed stderr is a write that failed'
  v=0; out="$( exec() { :; }; readonly -f exec; _shmutant_tell_fd 1 hello )" || v=$?
  eq "$v|$out" '1|' 'a write made under an exec that cannot be unset is one that failed, and writes nothing'
  # A value that names no descriptor is no descriptor, and never the name of a file to write.
  mkdir -p "$T/nowhere"
  rm -f "$T/said" "$T/pool"
  ( cd "$T/nowhere" || exit 9; exec {sf}>| "$T/said" {vf}>| "$T/pool" || exit 9
    SHMUTANT_PS_UNSETTLES="$sf"; SHMUTANT_UNSETTLED_FD=told; SHMUTANT_VERDICT_FD="$vf"
    _shmutant_ps_gave_up 7 ) > /dev/null 2>&1
  eq "$(cat "$T/pool" 2>/dev/null)|$(ls -A "$T/nowhere" 2>/dev/null)" 'unrecorded|' 'a runner'"'"'s descriptor that is a word is a record that failed, and no file'
  rm -f "$T/said"
  ( cd "$T/nowhere" || exit 9; exec {sf}>| "$T/said" {uf}< /dev/null || exit 9
    SHMUTANT_PS_UNSETTLES="$sf"; SHMUTANT_UNSETTLED_FD="$uf"; SHMUTANT_VERDICT_FD=pool
    _shmutant_ps_gave_up 7 ) > /dev/null 2>&1
  eq "$(cat "$T/said" 2>/dev/null)|$(ls -A "$T/nowhere" 2>/dev/null)" "$said1"$'\n'"$told_none|" 'a pool'"'"'s descriptor that is a word is a word to the pool that failed, and no file'
  # #95: the run, or the pool, is told before any word is said: a word that blocks on a stderr with
  # no room left holds the give-up there, so the record must be made by then. Each word here writes
  # down what the runner's and the pool's descriptors held when it was said, and every one must show
  # the record (how many words there are is the cases above).
  rm -f "$T/order"
  ( exec {uf}>| "$T/told" {vf}>| "$T/pool" || exit 9; SHMUTANT_PS_UNSETTLES=2; SHMUTANT_UNSETTLED_FD="$uf"; SHMUTANT_VERDICT_FD="$vf"
    _shmutant_err() { printf '%s|%s\n' "$(cat "$T/told")" "$(cat "$T/pool")" >> "$T/order"; }
    _shmutant_ps_gave_up 7 ) > /dev/null 2>&1
  gst=0; grep -qvx 'unsettled|' "$T/order" 2>/dev/null || gst=$?
  { [ -s "$T/order" ] && [ "$gst" = 1 ]; } || fail_ "a give-up is recorded before its words are said: words saw [$(tr '\n' ' ' < "$T/order" 2>/dev/null)]"
  rm -f "$T/order"
  ( exec {uf}< /dev/null {vf}>| "$T/pool" || exit 9; SHMUTANT_PS_UNSETTLES=2; SHMUTANT_UNSETTLED_FD="$uf"; SHMUTANT_VERDICT_FD="$vf"
    _shmutant_err() { printf '%s\n' "$(cat "$T/pool")" >> "$T/order"; }
    _shmutant_ps_gave_up 7 ) > /dev/null 2>&1
  gst=0; grep -qvx 'unrecorded' "$T/order" 2>/dev/null || gst=$?
  { [ -s "$T/order" ] && [ "$gst" = 1 ]; } || fail_ "a give-up whose record failed tells the pool before any of its words are said: words saw [$(tr '\n' ' ' < "$T/order" 2>/dev/null)]"
  # With no runner to tell (an abort, the CLI), it is still said.
  rm -f "$T/said"
  ( exec {sf}> "$T/said"; SHMUTANT_PS_UNSETTLES="$sf"; SHMUTANT_UNSETTLED_FD=""; _shmutant_ps_gave_up 7 ) > /dev/null 2>&1
  has "$(cat "$T/said" 2>/dev/null)" 'did not answer within 7 seconds' 'a give-up with no runner to tell is still said'
  # Words that cannot be said (their descriptor closed) end nothing, under a caller's errexit too: in
  # a bash of its own, as a unit runs where errexit is ignored. (250 is far above the numbers bash
  # saves streams in, which a closed one nearby could be taken for.)
  rm -f "$T/told"
  out="$( bash -c '. "$1" || exit 9; set -e; exec {uf}>| "$2" 250>&- || exit 9
          SHMUTANT_PS_UNSETTLES=250; SHMUTANT_UNSETTLED_FD="$uf"; SHMUTANT_VERDICT_FD=""
          _shmutant_ps_gave_up 7 2>/dev/null; echo returned' _ "$SHMUTANT" "$T/told" )"
  eq "$out|$(cat "$T/told" 2>/dev/null)" 'returned|unsettled' 'a give-up whose words cannot be said is recorded and returns, under errexit'
  # A read given up on by any other shell (the name empty) is recorded and said nowhere, and so is one
  # under a value of a caller's that names no descriptor: in a directory of its own, where a value
  # taken for a file's name would leave that file. 0 is such a value: it is what the empty one becomes
  # where a caller's localvar_inherit hands an integer attribute down to the declaration that empties it.
  mkdir -p "$T/nowhere"
  for v in '' 0 x 1x; do
    rm -f "$T/told"
    out="$( cd "$T/nowhere" || exit 9; SHMUTANT_PS_UNSETTLES="$v"; exec {uf}> "$T/told"; SHMUTANT_UNSETTLED_FD="$uf"; _shmutant_ps_gave_up 7 2>&1 )"
    eq "$out$(cat "$T/told" 2>/dev/null)" '' "a give-up under [$v], which names no descriptor, is neither recorded nor said"
  done
  eq "$(ls -A "$T/nowhere" 2>/dev/null)" '' 'a value that names no descriptor is not taken for the name of a file'
}

# shellcheck disable=SC2034
t_give_up_outside_a_freeze_is_no_freeze_s() {
  # #86: SHMUTANT_PS_UNSETTLES is a freeze's own. A bounded read made outside one (the look at a
  # run's holder before its freeze, the CLI's look at its own, either table of a diagnostic snapshot)
  # is given up on as nobody's, whatever a caller left in that name: nothing is said where it points,
  # and no run is told that its freeze is unsettled. The ps here ends with status 124, which
  # _shmutant_ps reads as one it gave up on; starts are read through it, as where there is no /proc.
  local how h hid out d id
  sleep 60 > /dev/null 2>&1 & h=$!
  hid="$(_shmutant_identity "$h")"
  mkdir -p "$T/d"; d="$T/d"; id="$(_shmutant_dir_id "$d")"
  for how in held cli snapshot; do
    rm -f "$T/said" "$T/told" "$T/asked"
    out="$( exec {sf}> "$T/said" {uf}> "$T/told"; SHMUTANT_PS_UNSETTLES="$sf"; SHMUTANT_UNSETTLED_FD="$uf"
            SHMUTANT_PROC=0; SHMUTANT_PS_LSTART=0
            command() {
              if [ "${1:-}" = -p ] && [ "${2:-}" = ps ]; then : > "$T/asked"; return 124; fi
              builtin command "$@"
            }
            # The freeze the CLI's look licenses is another matter: its reads are its own.
            _shmutant_kill_tree_twice() { :; }
            case "$how" in
              held)     holder="$h"; holderid="$hid"; _shmutant_held_group "$h" ;;
              cli)      _shmutant_cli_end_group "$h" "$h $hid" ;;
              snapshot) SHMUTANT_DIAG_DIR="$d" SHMUTANT_DIAG_ID="$id" _shmutant_diag_snapshot holder-gone 1 'a line' ;;
            esac 2>&1 )"
    [ -e "$T/asked" ] || fail_ "$how: fixture: no read of the process table was made"
    eq "$out$(cat "$T/said" 2>/dev/null)" '' "$how: a read given up on outside a freeze is said nowhere"
    eq "$(cat "$T/told" 2>/dev/null)" '' "$how: and no run is told that its freeze is unsettled"
  done
  eq "$(ls -A "$d" 2>/dev/null)" '' 'a snapshot whose table was given up on writes nothing'
  kill -KILL "$h" 2>/dev/null; wait "$h" 2>/dev/null
}

t_identity_leaves_open_what_a_read_given_up_on_never_showed() {
  # #94: a read of a start given up on (here a ps that ends with status 124, which _shmutant_ps reads
  # as one it gave up on) says nothing of which form of start ps prints. With that form not yet known,
  # such a start is one that could not be read, with status 124, after that one read and no look at
  # the form behind it (`target`); a look at the form given up on leaves the form open as well, what
  # it printed first included (`probe`, `partial`); and a table of starts, or a listing of descendants
  # with theirs, read behind such a look is none at all, never one in the elapsed-time form (`table`,
  # `listing`). A look that told the form is taken at its word, though the start it was made for was
  # not read (`table-told`, `listing-told`), and a look that failed tells nothing, whatever it printed
  # (`failed-probe`, and `blank`, one that printed only blanks). A form recorded is taken as it is,
  # with no look (`known`), and a start given up on after its look told the form leaves the form told
  # (`etime-late`). A start that could not be written is not one read (`closed`). Once ps answers
  # again the form is learned as it always
  # was, either form (`recovered`, `recovered-etime`). With the elapsed-time form known, a read given
  # up on is 124 as well (`etime`). Every ps here is a stand-in, so the host's own forms do not count.
  local how got h="$$" lt='Thu Nov 19 10:00:00 2026'
  for how in target probe partial failed-probe blank closed table listing table-told listing-told known etime-late recovered recovered-etime etime; do
    rm -f "$T/asked" "$T/listing"; echo stall >| "$T/phase"
    got="$( SHMUTANT_PROC=0; unset SHMUTANT_PS_LSTART; me="$BASHPID"
            [ "$how" != etime ] || SHMUTANT_PS_LSTART=0
            [ "$how" != known ] || SHMUTANT_PS_LSTART=1
            # What a ps that answers prints, in the form <phase> names.
            answered() {
              local ph="$1"; shift
              case "$ph:$*" in
                nolstart:*lstart*)                return 1 ;;
                *:"-o lstart= -p "*)              printf '%s\n' "$lt" ;;
                *:'-A -o pid= -o lstart=')        printf '1 %s\n' "$lt" ;;
                *:'-A -o pid= -o ppid= -o lstart=') printf '77 %s %s\n' "$me" "$lt" ;;
                *:'-A -o pid= -o etime=')         printf '1 01:00\n' ;;
                *:'-A -o pid= -o ppid= -o etime=') printf '77 %s 01:00\n' "$me" ;;
                *:"-o etime= -p "*)               printf '01:00\n' ;;
                *)                                return 1 ;;
              esac
            }
            command() {
              if [ "${1:-}" = -p ] && [ "${2:-}" = ps ]; then
                shift 2; local a="$*" ph; read -r ph < "$T/phase"
                printf '%s\n' "$a" >> "$T/asked"
                case "$how:$ph" in
                  probe:stall|partial:stall)
                    case "$a" in *" -p $h") return 1 ;; esac
                    [ "$how" = probe ] || printf 'Mon\n'
                    return 124 ;;
                  failed-probe:stall)
                    case "$a" in "-o lstart= -p $h") return 1 ;; "-o lstart= -p "*) printf 'Mon\n'; return 1 ;; esac
                    answered lstart "$@"; return ;;
                  closed:stall) answered lstart "$@"; return ;;
                  blank:stall)
                    case "$a" in "-o lstart= -p $h") return 1 ;; "-o lstart= -p "*) printf '   \n'; return 0 ;; esac
                    answered lstart "$@"; return ;;
                  known:stall) case "$a" in "-o lstart= -p "*) return 124 ;; esac; answered lstart "$@"; return ;;
                  etime-late:stall)
                    case "$a" in *lstart*) return 1 ;; "-o etime= -p "*) return 124 ;; esac
                    answered lstart "$@"; return ;;
                  table:stall|listing:stall) case "$a" in '-A '*) answered lstart "$@"; return ;; esac; return 124 ;;
                  table-told:*|listing-told:*) case "$a" in "-o lstart= -p $me") return 1 ;; esac; answered lstart "$@"; return ;;
                  *:stall) return 124 ;;
                  *) answered "$ph" "$@"; return ;;
                esac
              fi
              builtin command "$@"
            }
            case "$how" in
              table|table-told|known|etime-late)
                declare -A SHMUTANT_START=(); _shmutant_identity_table; printf 'st=%s n=%s one=[%s]' "$?" "${#SHMUTANT_START[@]}" "${SHMUTANT_START[1]:-}" ;;
              listing|listing-told)
                _shmutant_descendants_started "$me" > "$T/listing"; printf 'st=%s out=[%s]' "$?" "$(cat "$T/listing")" ;;
              recovered|recovered-etime)
                _shmutant_identity "$h" > /dev/null; printf 'st=%s ' "$?"
                if [ "$how" = recovered ]; then echo lstart >| "$T/phase"; else echo nolstart >| "$T/phase"; fi
                _shmutant_identity "$h" > "$T/listing"; printf 'then=%s out=[%s]' "$?" "$(cat "$T/listing")" ;;
              closed) _shmutant_identity "$h" >&- 2>/dev/null; printf 'st=%s' "$?" ;;
              *) _shmutant_identity "$h" > /dev/null; printf 'st=%s' "$?" ;;
            esac
            printf ' lstart=[%s]' "${SHMUTANT_PS_LSTART-unset}" )"
    case "$how" in
      target)       eq "$got" 'st=124 lstart=[unset]' 'target: a start given up on is 124, and leaves the form open' ;;
      probe)        eq "$got" 'st=124 lstart=[unset]' 'probe: a look at the form given up on leaves the form open, and is 124' ;;
      partial)      eq "$got" 'st=124 lstart=[unset]' 'partial: what a look given up on printed first tells nothing either' ;;
      failed-probe) eq "$got" 'st=0 lstart=[0]' 'failed-probe: what a look that failed printed is not taken for lstart: the form is the elapsed-time one' ;;
      blank)        eq "$got" 'st=0 lstart=[0]' 'blank: a look that printed only blanks is not taken for lstart' ;;
      known)        eq "$got" "st=0 n=1 one=[$lt] lstart=[1]" 'known: a form recorded is taken as it is, with no look that could be given up on' ;;
      etime-late)
        [[ "$got" =~ ^st=0\ n=1\ one=\[e[0-9]+(\+[0-9]+)?\]\ lstart=\[0\]$ ]] || fail_ "etime-late: a look that told the elapsed-time form, its start then given up on, has the table read: got [$got]" ;;
      closed)       eq "$got" 'st=1 lstart=[1]' 'closed: a start that could not be written is not reported as read' ;;
      table)        eq "$got" 'st=0 n=0 one=[] lstart=[unset]' 'table: no table of starts is read behind a look at the form given up on' ;;
      listing)      eq "$got" 'st=1 out=[] lstart=[unset]' 'listing: no listing of descendants is read behind a look at the form given up on' ;;
      table-told)   eq "$got" "st=0 n=1 one=[$lt] lstart=[1]" 'table-told: a look that told the form has the table read in it' ;;
      listing-told) eq "$got" "st=0 out=[77 $lt] lstart=[1]" 'listing-told: a look that told the form has the listing read in it' ;;
      recovered)    eq "$got" "st=124 then=0 out=[$lt] lstart=[1]" 'recovered: once ps answers, the start is read and the form learned' ;;
      recovered-etime)
        [[ "$got" =~ ^st=124\ then=0\ out=\[e[0-9]+(\+[0-9]+)?\]\ lstart=\[0\]$ ]] || fail_ "recovered-etime: once a ps with no lstart answers, the elapsed-time form is learned: got [$got]" ;;
      etime)        eq "$got" 'st=124 lstart=[0]' 'etime: an elapsed time given up on is 124' ;;
    esac
    case "$how" in
      target|etime) eq "$(grep -c . "$T/asked")" 1 "$how: one read, and none behind the one given up on" ;;
      table|listing) eq "$(grep -c '^-A' "$T/asked")" 0 "$how: no table was read" ;;
      known) eq "$(grep -c '^-o lstart= -p' "$T/asked")" 0 'known: no look at the form is made once it is recorded' ;;
    esac
  done
}

t_run_starts_through_reads_of_its_start_that_stall() {
  # #94: the runner reads its holder's start and its run's before the callback is let go, when no
  # deadline and no watchdog exist yet to end a ps that does not answer. Each read is given up on and
  # the start is one that could not be read: the run still starts, with that of its holder alone
  # stalling (`holder`, whose start it then publishes as none), its run's alone (`root`), or every
  # read the runner makes of a start (`all`, its own too), with the form of start not yet known.
  local how hid want
  local -a STILL=()
  start_stalls() {
    SHMUTANT_PROC=0; unset SHMUTANT_PS_LSTART
    stalls() {
      case " ${FUNCNAME[*]} " in *" _shmutant_identity _shmutant_run_bounded "*) ;; *) return 1 ;; esac
      case "$how" in holder) [ "${!#}" = "${holder:-none}" ] ;; root) [ "${!#}" = "${pid:-none}" ] ;; *) return 0 ;; esac
    }
    stall_ps_quietly
  }
  for how in holder root all; do
    rm -f "$T/stalled" "$T/bounds"
    if ! run_started "$T/$how" start_stalls; then
      fail_ "$how: a read of a start that stalls kept the runner from starting its run"
    else
      if [ "$how" = holder ]; then
        hid="$(awk '$1 == "group" { print $4; exit }' "$T/$how/chan")"
        eq "$hid" '' 'holder: the start given up on is published as one that could not be read'
      fi
      run_ended
      all_gone 50 "$RUN_KID" "$RUN_HOLDER" || fail_ "$how: fixture: the run was left behind: $(listed "${STILL[@]}")"
    fi
    if [ "$how" = all ]; then want='5 5 1'; else want=5; fi
    eq "$(bounds_given)" "$want" "$how: the bounds those reads were given"
    stalled_ps_ended "$how"
  done
}

t_run_records_through_its_own_snapshots_that_stall() {
  # #94: a run's own snapshots of what it leaves (on return, on `exit`, and in its EXIT trap) are
  # taken in the callback's shell, where with no deadline nothing else ends a ps that does not answer.
  # Each read is given up on, the snapshot records nothing, and the run returns with the status its
  # callback left: on return (`return`), by an `exit` after the callback dropped the trap (`exit`, and
  # `bare`, a bare one that keeps the status before it), and through the trap alone (`trap`, a
  # `builtin exit`, which passes the exit function by but not the trap). None
  # of those reads is a freeze's: a descriptor the callback left in SHMUTANT_PS_UNSETTLES is told
  # nothing, and the run is not unsettled. What the callback leaves behind is recorded by none of
  # them (its watchdog still sees it and ends it).
  local how bg bgid i want
  local -A wants=([return]=3 [exit]=4 [bare]=1 [trap]=5)
  wrap_stalls() {
    SHMUTANT_PROC=0
    stalls() {
      [ -z "${dog_self:-}" ] || return 1
      case " ${FUNCNAME[*]} " in *" _shmutant_snapshot "*) return 0 ;; esac
      return 1
    }
    stall_ps_quietly
    # What the run's own snapshots record (not the watchdog's) is copied to $T/rec as well.
    eval "$(declare -f _shmutant_snapshot | sed '1s/^_shmutant_snapshot /_snapshot_real /')"
    _shmutant_snapshot() {
      [ -z "${dog_self:-}" ] || { _snapshot_real "$@"; return; }
      _snapshot_real "$@" | command -p tee -a "$T/rec"; return "${PIPESTATUS[0]}"
    }
  }
  for how in return exit bare trap; do
    rm -f "$T/stalled" "$T/stalled-ids" "$T/bounds" "$T/said" "$T/rec" "$T/w-$how.result"; mkdir -p "$T/w-$how"
    set -m
    ( # Job control on and off again, first: bash reads the group this shell was moved into, so a hang-up
      # a substitution of it takes when stalled_bg_ended freezes and ends its tree stays there (D15, D26).
      set -m; set +m
      wrap_stalls
      cb() {
        exec {sf}> "$T/said"; SHMUTANT_PS_UNSETTLES="$sf"
        # Something left behind, which a snapshot that answered would record.
        sleep 30 > /dev/null 2>&1 &
        case "$how" in
          return)  return 3 ;;
          exit)    trap - EXIT; exit 4 ;;
          bare)    trap - EXIT; false; exit ;;
          trap)    builtin exit 5 ;;
        esac
      }
      SHMUTANT_TIMEOUT=0 _shmutant_run_bounded "$T/w-$how" cb "$T/w-$how" sel
      printf 'status=%s unsettled=%s\n' "$SHMUTANT_RUN_STATUS" "$SHMUTANT_RUN_UNSETTLED" > "$T/w-$how.part" \
        && mv "$T/w-$how.part" "$T/w-$how.result" ) > /dev/null 2>&1 & bg=$!
    set +m; bgid="$(_shmutant_identity "$bg")"
    for (( i = 0; i < 300; i++ )); do [ ! -e "$T/w-$how.result" ] || break; sleep 0.1; done
    if [ ! -e "$T/w-$how.result" ]; then
      stalled_bg_ended "$bg" "$bgid"
      fail_ "$how: a snapshot of the run's own that stalls kept the run from returning"
    else
      wait "$bg" 2>/dev/null
      want="${wants[$how]}"
      eq "$(cat "$T/w-$how.result")" "status=$want unsettled=0" "$how: the run returns with its callback's status, and is not unsettled"
      { [ -e "$T/said" ] && [ ! -s "$T/said" ]; } || fail_ "$how: a snapshot given up on is said nowhere: [$(head -c 200 "$T/said" 2>&1)]"
      eq "$(bounds_given)" '10 10' "$how: the bound each ps of the snapshot was given (the look at the form, the listing)"
      [ ! -s "$T/rec" ] || fail_ "$how: a snapshot given up on records nothing: [$(head -c 200 "$T/rec")]"
    fi
    stalled_ps_ended "$how"
  done
}

t_pool_spawns_through_a_read_of_its_worker_that_stalls() {
  # #94: the pool reads each worker's start as it spawns it, in the caller's shell. That read is given
  # up on and the start is one that could not be read: the pool still scores its row and returns, and
  # the read is none of a freeze's, whatever the caller left in SHMUTANT_PS_UNSETTLES.
  local bg bgid i
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  rm -f "$T/stalled" "$T/stalled-ids" "$T/bounds" "$T/said" "$T/prc"
  set -m
  ( # Job control on and off again, first: bash reads the group this shell was moved into, so a hang-up
    # a substitution of it takes when stalled_bg_ended freezes and ends its tree stays there (D15, D26).
    set -m; set +m
    SHMUTANT_PROC=0
    stalls() { case " ${FUNCNAME[*]} " in *" _shmutant_identity _shmutant_run_jobs_loop "*) return 0 ;; esac; return 1; }
    stall_ps_quietly
    exec {sf}> "$T/said"; SHMUTANT_PS_UNSETTLES="$sf"
    SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd" toy_prepare toy_run > "$T/pout" 2> "$T/perr"; echo "$?" > "$T/prc" ) > /dev/null 2>&1 & bg=$!
  set +m; bgid="$(_shmutant_identity "$bg")"
  for (( i = 0; i < 600; i++ )); do [ ! -e "$T/prc" ] || break; sleep 0.1; done
  if [ ! -e "$T/prc" ]; then
    stalled_bg_ended "$bg" "$bgid"
    fail_ 'a read of a worker that stalls kept the pool from returning'
  else
    wait "$bg" 2>/dev/null
    eq "$(cat "$T/prc")" 0 "the pool returns as it would have [$(head -c 300 "$T/perr")]"
    OUT="$(cat "$T/pout")"; eq "$(verdict_of a)" killed 'and scores its row'
    { [ -e "$T/said" ] && [ ! -s "$T/said" ]; } || fail_ "a read given up on at a spawn is said nowhere: [$(head -c 200 "$T/said" 2>&1)]"
    eq "$(bounds_given)" 10 'the bound that read was given'
  fi
  stalled_ps_ended 'spawn'
}

t_cli_runs_through_reads_outside_a_freeze_that_stall() {
  # #94: the CLI reads the start of the plan subshell's holder (in that subshell) and the plan
  # subshell's own, samples the subshell's descendants twice a second, and the subshell snapshots its
  # own as it leaves. Each read is given up on as a start or a sample that could not be read: the CLI
  # still runs its plan and exits as the plan did, with the holder's read stalling (`holder`), the
  # subshell's (`child`), the sampler's (`sampler`), or the snapshot at the subshell's end (`leave`).
  # None of those reads is a freeze's, whatever the CLI's caller left in SHMUTANT_PS_UNSETTLES.
  local how bg bgid i
  mk_toy "$T/toy"; TOY="$T/toy"
  cat > "$T/toy/plan.sh" <<'PLAN'
prepare() { shmutant_copy_tree "$SHMUTANT_PLAN_DIR" "$1"; }
run() { bash "$1/test.sh"; }
shmutant_target lib.sh
shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
PLAN
  for how in holder child sampler leave; do
    rm -f "$T/stalled" "$T/stalled-ids" "$T/bounds" "$T/rec" "$T/c-$how.rc"
    set -m
    rm -f "$T/said"
    ( # Job control on and off again, first: bash reads the group this shell was moved into, so a hang-up
      # a substitution of it takes when stalled_bg_ended freezes and ends its tree stays there (D15, D26).
      set -m; set +m
      SHMUTANT_PROC=0; unset SHMUTANT_CLI_CHILD
      exec {sf}> "$T/said"; SHMUTANT_PS_UNSETTLES="$sf"
      stalls() {
        case "$how: ${FUNCNAME[*]} " in
          holder:*" _shmutant_identity _shmutant_cli_run "*) [ "${!#}" != "${SHMUTANT_CLI_CHILD:-none}" ] ;;
          child:*" _shmutant_identity _shmutant_cli_run "*)  [ "${!#}" = "${SHMUTANT_CLI_CHILD:-none}" ] ;;
          sampler:*" _shmutant_snapshot _shmutant_cli_run "*|leave:*" _shmutant_snapshot _shmutant_cli_leave "*) return 0 ;;
          *) return 1 ;;
        esac
      }
      stall_ps_quietly
      # What the snapshot that stalls records (the sampler's, or the plan subshell's last) is copied to
      # $T/rec as well.
      eval "$(declare -f _shmutant_snapshot | sed '1s/^_shmutant_snapshot /_snapshot_real /')"
      _shmutant_snapshot() {
        case "$how:${FUNCNAME[1]}" in sampler:_shmutant_cli_run|leave:_shmutant_cli_leave) ;; *) _snapshot_real "$@"; return ;; esac
        _snapshot_real "$@" | command -p tee -a "$T/rec"; return "${PIPESTATUS[0]}"
      }
      _shmutant_cli_run "$T/toy/plan.sh" --no-baseline --workdir "$T/wd-$how" > "$T/c-$how.out" 2> "$T/c-$how.err"; echo "$?" > "$T/c-$how.rc" ) > /dev/null 2>&1 & bg=$!
    set +m; bgid="$(_shmutant_identity "$bg")"
    for (( i = 0; i < 600; i++ )); do [ ! -e "$T/c-$how.rc" ] || break; sleep 0.1; done
    if [ ! -e "$T/c-$how.rc" ]; then
      stalled_bg_ended "$bg" "$bgid"
      fail_ "$how: a read that stalls kept the CLI from finishing its plan"
    else
      wait "$bg" 2>/dev/null
      eq "$(cat "$T/c-$how.rc")" 0 "$how: the CLI exits as its plan did [$(head -c 300 "$T/c-$how.err")]"
      OUT="$(cat "$T/c-$how.out")"; eq "$(verdict_of a)" killed "$how: and scores its row"
      { [ -e "$T/said" ] && [ ! -s "$T/said" ]; } || fail_ "$how: a read given up on outside a freeze is said nowhere: [$(head -c 200 "$T/said" 2>&1)]"
      case "$how" in sampler|leave) [ ! -s "$T/rec" ] || fail_ "$how: a snapshot given up on records nothing: [$(head -c 200 "$T/rec")]" ;; esac
      case "$how" in
        sampler) [[ " $(bounds_given) " =~ ^(\ 5)+\ $ ]] || fail_ "sampler: the bound each ps of a sample was given: [$(bounds_given)]" ;;
        leave)   eq "$(bounds_given)" '10 10' 'leave: the bound each ps of the snapshot was given (the look at the form, the listing)' ;;
        *)       eq "$(bounds_given)" 10 "$how: the bound that read was given" ;;
      esac
    fi
    stalled_ps_ended "$how"
  done
}

# shellcheck disable=SC2034
t_wait_for_bounds_its_looks() {
  # #95: the bound wait_for is given is checked before anything is looked at, a file that is already
  # there included, and one it is given is the number of looks it takes.
  local v rc
  : >| "$T/there"
  for v in 0 -1 x 01 10000 ''; do
    rc=0; wait_for "$T/there" "$v" 2> /dev/null || rc=$?
    eq "$rc" 2 "wait_for refuses a bound of [$v] for a file that is there"
    rc=0; wait_for "$T/not-there" "$v" 2> /dev/null || rc=$?
    eq "$rc" 2 "wait_for refuses a bound of [$v] for a file that is not"
  done
  rc=0; wait_for "$T/there" 1 || rc=$?
  eq "$rc" 0 'wait_for finds a file that is there'
  # Three looks are two naps of a tenth of a second (counted, with what each was given, by a stub
  # for the nap), then given up on; a file that appears at the second nap is found at the last look.
  rm -f "$T/naps" "$T/late"
  rc=0; ( sleep() { printf '%s\n' "$*" >> "$T/naps"; }; wait_for "$T/not-there" 3 ) || rc=$?
  eq "$rc|$(tr '\n' ' ' < "$T/naps" 2>/dev/null)" '1|0.1 0.1 ' 'three looks are two naps a tenth of a second apart, then expiry'
  rm -f "$T/naps"
  rc=0; ( sleep() { printf '%s\n' "$*" >> "$T/naps"; [ "$(wc -l < "$T/naps")" -lt 2 ] || : >| "$T/late"; }; wait_for "$T/late" 3 ) || rc=$?
  eq "$rc|$(grep -c . "$T/naps" 2>/dev/null)" '0|2' 'a file that comes at the second nap is found at the third look'
}

t_run_is_ended_through_a_process_table_that_stalls() {
  # #86: a ps that does not answer must not hold a run past its end. The listing a deadline prints
  # before its freeze is given up on and left out (`listing`), and so is the look at the run's holder
  # that licenses the stop of its group, the holder then being one that cannot be checked (`held`):
  # the run is ended whole either way. With every read stalling that the freeze and those two make,
  # in a run no start of whose holder was read when it started (as where ps identifies nothing), the
  # run's group is ended by number, at its deadline (`deadline`) and by its watchdog once its runner
  # has been killed (`orphan`). A run whose freeze gave up on a read is scored unsettled (`deadline`);
  # one that only gave up on the listing or on that look, which are no read of its freeze, is not
  # (D17), whatever its caller left in the name a freeze keeps its report's descriptor in. Each ps
  # that stalls is a sleep in its place, which the read's own bound ends.
  local how fired unsettled want left st
  local -a known=() STILL=()
  stalling_table() {
    # (2: a value of the caller's in the name a freeze keeps its report's descriptor in.)
    SHMUTANT_PROC=0; SHMUTANT_PS_LSTART=0; SHMUTANT_PS_UNSETTLES=2
    stalls() {
      case "$how: ${FUNCNAME[*]} :$*" in
        # A freeze's guard reads under its own bound.
        *" _shmutant_guard "*) return 1 ;;
        listing:*":-o pid= -o ppid= -o stat= -o args= -p "*|held:*" _shmutant_held_group "*) return 0 ;;
        deadline:*" _shmutant_kill_tree_guarded "*|orphan:*" _shmutant_kill_tree_guarded "*|identified:*" _shmutant_kill_tree_guarded "*) return 0 ;;
        deadline:*" _shmutant_held_group "*|orphan:*" _shmutant_held_group "*|identified:*" _shmutant_held_group "*) return 0 ;;
        deadline:*":-o pid= -o ppid= -o stat= -o args= -p "*|identified:*":-o pid= -o ppid= -o stat= -o args= -p "*) return 0 ;;
      esac
      return 1
    }
    stall_ps_reads
    case "$how" in deadline|orphan)
      # The runner's reads of its holder's start and of its run's fail; that of its own start stands.
      eval "$(declare -f _shmutant_identity | sed '1s/^_shmutant_identity /_identity_real /')"
      _shmutant_identity() { if [ "${FUNCNAME[1]}" = _shmutant_run_bounded ] && [ "$1" != "${runner:-none}" ]; then return 1; fi; _identity_real "$@"; } ;;
    esac
  }
  for how in listing held deadline orphan identified; do
    rm -f "$T/stalled"
    if [ "$how" = orphan ]; then run_started "$T/$how" stalling_table || continue
    else run_started "$T/$how" stalling_table 3 || continue
    fi
    mapfile -t known < <(_shmutant_snapshot "$RUN_RUNNER")
    known+=("$RUN_HOLDER")
    if [ "$how" = identified ]; then
      # #95: a holder the runner read the start of (its own `group` record, not this shell's look),
      # whose freeze reads all stall: the run returns, unsettled, and its group, which the freeze can
      # show nothing about, is continued (D12): neither killed nor left stopped.
      [ -n "$RUN_HOLDER_READ" ] || fail_ 'identified: fixture: the runner read no start of its holder'
      wait_for "$T/$how/result" 900 || fail_ 'identified: the run did not return to its caller'
      fired=""; unsettled=""; read -r fired unsettled _ < "$T/$how/result" 2>/dev/null
      eq "$fired $unsettled" 'fired=1 unsettled=1' 'identified: a run whose freeze gave up on its reads was not scored unsettled'
      carries_identity "${RUN_KID%%:*}" "${RUN_KID#*:}" || fail_ 'identified: a process of a group that could not be shown to be the run'"'"'s was killed'
      # Running: there, neither a zombie nor stopped. (Its holder is let go by the runner once the
      # freeze is over, and ends by itself: it is not one of what must survive.)
      st="$(command -p ps -o stat= -p "${RUN_KID%%:*}" 2>/dev/null | tr -d ' ')"
      case "$st" in ''|*Z*|*T*) fail_ "identified: a process of a group that could not be shown to be the run's is not running (state [$st])" ;; esac
      left="$(none_stopped 50 "${RUN_KID%%:*}" "${RUN_HOLDER%%:*}")" || fail_ "identified: a group that could not be shown to be the run's was left stopped: [$left]"
      stalled_ps_ended "$how"
      run_ended
      all_gone 50 "$RUN_KID" "$RUN_HOLDER" || fail_ "$how: fixture: the run was left behind: $(listed "${STILL[@]}")"
      continue
    fi
    [ "$how" != orphan ] || kill -KILL "$RUN_RUNNER" 2>/dev/null
    if ! all_gone 200 "${known[@]}"; then
      fail_ "$how: a read of the process table that stalled kept the run from being ended (pid ppid pgid stat args): $(listed "${STILL[@]}")"
      # The cases after it would wait as long.
      _shmutant_kill_tree KILL "" "${STILL[@]}"; run_ended
      break
    fi
    case "$how" in orphan) ;; *)
      wait_for "$T/$how/result" || fail_ "$how: the run did not return to its caller"
      fired=""; unsettled=""; read -r fired unsettled _ < "$T/$how/result" 2>/dev/null
      eq "$fired" fired=1 "$how: the run was not scored as one that reached its deadline"
      want=unsettled=0; [ "$how" != deadline ] || want=unsettled=1
      eq "$unsettled" "$want" "$how: the run was not scored as its freeze's reads went" ;;
    esac
    stalled_ps_ended "$how"
    run_ended
    all_gone 50 "$RUN_KID" "$RUN_HOLDER" || fail_ "$how: fixture: the run was left behind: $(listed "${STILL[@]}")"
  done
}

# shellcheck disable=SC2034
t_kill_tree_reads_its_checks_last_from_one_table() {
  # #53: every check that licenses its signal (a victim's start, the start a find of the walk was listed
  # with, the held group's holder) is read from one identity table taken after every other read. Under
  # a freeze's guard, what the check is about is first told to the guard and stopped, so the check
  # cannot go stale before the kill, and what fails it is let go. With no guard (a direct call) nothing
  # is stopped, and only the kill comes after the table. Witnessed, in the elapsed-time form, by a log of
  # every ps and every signal but the liveness probe, which are stubbed. A find of the walk that the
  # table shows with another start is not signalled.
  local root kid v i out want
  local -a known=()
  set -m; sh -c 'sleep 60 & wait' < /dev/null > /dev/null 2>&1 & root=$!; set +m
  sleep 60 > /dev/null 2>&1 & v=$!
  for (( i = 0; i < 50; i++ )); do kid="$(_shmutant_descendants "$root" | head -n 1)"; [ -z "$kid" ] || break; sleep 0.1; done
  mapfile -t known < <(pairs_of "$root" ${kid:+"$kid"})
  if [ -z "$kid" ]; then fail_ 'fixture: the root never started its child'; end_group "$root" "${known[@]}"; kill -KILL "$v" 2>/dev/null; wait "$v" 2>/dev/null; return; fi
  kill_logged() {
    ( SHMUTANT_PROC=0 SHMUTANT_PS_LSTART=0
      vid="$(_shmutant_identity "$v")"; holder="$root"; holderid="$(_shmutant_identity "$root")"; SHMUTANT_KILL_GROUP="$root"
      [ "${1:-}" != moved ] || _shmutant_descendants_started() { printf '%s e1\n' "$kid"; }
      if [ "${2:-}" = guarded ]; then exec {guard_w}>"$T/told"; guard_lost=0; fi
      [ "${3:-}" != rejected ] || holderid=e1
      # The holder is a process outside the group (v, the victim, which root's group does not hold).
      [ "${3:-}" != outside ] || { holder="$v"; holderid="$vid"; }
      command() { if [ "${1:-}" = -p ] && [ "${2:-}" = ps ]; then printf 'ps %s\n' "${*:3}" >> "$T/log"; fi; builtin command "$@"; }
      kill() { if [ "${1:-}" = -0 ]; then builtin kill "$@"; else printf 'kill %s\n' "$*" >> "$T/log"; fi; }
      # A stop that does not take (here: refused for the victim) leaves nothing it can license.
      [ "${3:-}" != refused ] || kill() { if [ "${1:-}" = -0 ]; then builtin kill "$@"; else printf 'kill %s\n' "$*" >> "$T/log"; [ "$*" != "-STOP $v" ]; fi; }
      # The group's members cannot be listed.
      case "${3:-}" in nomembers) command() {
        if [ "${1:-}" = -p ] && [ "${2:-}" = ps ]; then printf 'ps %s\n' "${*:3}" >> "$T/log"; [ "$*" != "-p ps -A -o pid= -o pgid=" ] || return 1; fi
        builtin command "$@"; } ;; esac
      # #78: the table's ps takes two seconds to start.
      [ "${4:-}" != slow ] || command() {
        if [ "${1:-}" = -p ] && [ "${2:-}" = ps ]; then printf 'ps %s\n' "${*:3}" >> "$T/log"; [ "$*" != "-p ps -A -o pid= -o etime=" ] || builtin command -p sleep 2; fi
        builtin command "$@"; }
      # #53: the find recorded as a victim too, and the holder as one.
      if [ "${3:-}" = twice ]; then _shmutant_kill_tree KILL "$root" "$v:$vid" "$kid:$(_shmutant_identity "$kid")" "$root:$holderid"
      else _shmutant_kill_tree KILL "$root" "$v:$vid"
      fi )
  }
  rm -f "$T/log"; kill_logged
  out="$(cat "$T/log" 2>/dev/null)"
  want="$(printf 'ps -A -o pid= -o ppid= -o etime=\nps -A -o pid= -o pgid=\nps -A -o pid= -o etime=\nkill -KILL -- %s %s -%s' "$v" "$kid" "$root")"
  eq "$out" "$want" 'the walk and the group are read first, every check from one table last, then one kill, the group last'
  # #78: and no less with that table slow to be read: a start is none the older for the wait.
  rm -f "$T/log"; kill_logged - - - slow
  eq "$(cat "$T/log" 2>/dev/null)" "$want" 'a table two seconds in the reading licenses the same one kill'
  rm -f "$T/log"; kill_logged moved
  out="$(grep '^kill' "$T/log" 2>/dev/null)"
  eq "$out" "kill -KILL -- $v -$root" 'a find of the walk the table shows with another start is not signalled'
  # #53: a pid two records choose is named once, and the holder, recorded as a victim, only through its
  # group: by number before the group, either could end and free a number the kill names after it.
  rm -f "$T/log"; kill_logged - - twice
  out="$(grep '^kill' "$T/log" 2>/dev/null)"
  eq "$out" "kill -KILL -- $v $kid -$root" 'a pid chosen twice is named once, and the holder only through its group'
  # #53: and only while the holder is in the group: one outside it would be left stopped by a group KILL
  # that cannot reach it. Under a guard it is let go, never killed, and the group is not killed.
  rm -f "$T/log" "$T/told"; kill_logged - guarded outside
  if grep '^kill -KILL' "$T/log" 2>/dev/null | grep -qw -e "-$root" -e "$v"; then fail_ "a holder outside its group, or that group, was killed: [$(tr '\n' ';' < "$T/log")]"; fi
  grep -qx -- "kill -CONT -- $v" "$T/log" 2>/dev/null || fail_ "a holder outside its group was not let go: [$(tr '\n' ';' < "$T/log" 2>/dev/null)]"
  # ...but where the group's members cannot be read, the holder is taken to be in it, as it is by
  # construction (here root, its leader), and killed through it alone, never by its number before it.
  rm -f "$T/log" "$T/told"; kill_logged - guarded nomembers
  eq "$(grep '^kill -KILL' "$T/log" 2>/dev/null)" "kill -KILL -- $v $kid -$root" 'with no members read, the holder is killed through its group alone'
  # Under a guard: told, then stopped (the victim, the find, the holder), then the reads, then the kill.
  rm -f "$T/log" "$T/told"; kill_logged - guarded
  out="$(cat "$T/log" 2>/dev/null)"
  want="$(printf 'ps -A -o pid= -o ppid= -o etime=\nkill -STOP %s\nkill -STOP %s\nkill -STOP %s\nps -A -o pid= -o pgid=\nps -A -o pid= -o etime=\nkill -KILL -- %s %s -%s' "$v" "$kid" "$root" "$v" "$kid" "$root")"
  eq "$out" "$want" 'under a guard, what is checked is stopped before the table, and the kill follows'
  eq "$(awk '{ print $1, $2 }' "$T/told" 2>/dev/null | tr '\n' ' ')" "p $v p $kid " 'under a guard, what is stopped is told to it first'
  # #78: a table slow to be read lets nothing of it go.
  rm -f "$T/log" "$T/told"; kill_logged - guarded - slow
  eq "$(cat "$T/log" 2>/dev/null)" "$want" 'under a guard, a table two seconds in the reading is followed by the same kill'
  # ...and a find the table then shows with another start is not killed by its number. One in the group
  # the KILL takes (here: kid, in the held group) is not continued after it either, by a number that KILL
  # may have freed; outside a group that is killed (here: its holder rejected), it is let go.
  rm -f "$T/log" "$T/told"; kill_logged moved guarded
  if awk -v p="$kid" '$2 == "-KILL" || $2 == "-CONT" { for (i = 3; i <= NF; i++) if ($i == p) f = 1 } END { exit !f }' "$T/log" 2>/dev/null; then
    fail_ "under a guard, a find the table does not show, in the group the KILL takes, was signalled by its number: [$(cat "$T/log")]"
  fi
  awk -v g="-$root" '$2 == "-KILL" { for (i = 3; i <= NF; i++) if ($i == g) f = 1 } END { exit !f }' "$T/log" 2>/dev/null \
    || fail_ "fixture: the held group was not killed: [$(cat "$T/log" 2>/dev/null)]"
  rm -f "$T/log" "$T/told"; kill_logged moved guarded rejected
  awk -v p="$kid" '$2 == "-CONT" { for (i = 3; i <= NF; i++) if ($i == p) f = 1 } END { exit !f }' "$T/log" 2>/dev/null \
    || fail_ "under a guard, a stopped find the table does not show, in no group that is killed, was not let go: [$(cat "$T/log" 2>/dev/null)]"
  # With the group's members unreadable, any find it let go may be one the group KILL takes: it is let go
  # before that KILL, while its stop keeps its number its own, never after it.
  rm -f "$T/log" "$T/told"; kill_logged moved guarded nomembers
  awk -v p="$kid" -v g="-$root" '
    $2 == "-CONT" { for (i = 3; i <= NF; i++) if ($i == p && !c) c = NR }
    $2 == "-KILL" { for (i = 3; i <= NF; i++) if ($i == g && !k) k = NR }
    END { exit !(c && k && c < k) }' "$T/log" 2>/dev/null \
    || fail_ "with the group's members unreadable, a find let go was not let go before the group KILL: [$(cat "$T/log" 2>/dev/null)]"
  # ...and so is a holder it stopped that the table shows with another start; its group is not killed.
  rm -f "$T/log" "$T/told"; kill_logged - guarded rejected
  # Fields compared whole: `-<root>` names its group, not the holder.
  awk -v p="$root" '$2 == "-CONT" { for (i = 3; i <= NF; i++) if ($i == p) f = 1 } END { exit !f }' "$T/log" 2>/dev/null \
    || fail_ "under a guard, a stopped holder the table rejects was not let go: [$(cat "$T/log" 2>/dev/null)]"
  if awk -v g="-$root" '$2 == "-KILL" { for (i = 3; i <= NF; i++) if ($i == g) f = 1 } END { exit !f }' "$T/log" 2>/dev/null; then
    fail_ "under a guard, the group of a holder the table rejects was killed: [$(cat "$T/log")]"
  fi
  # A holder the table rejects is not killed through another record of it either (here: as a victim
  # whose own start the table shows).
  rm -f "$T/log"
  ( SHMUTANT_PROC=0 SHMUTANT_PS_LSTART=0; holder="$root"; holderid=e1; SHMUTANT_KILL_GROUP="$root"
    kill() { if [ "${1:-}" = -0 ]; then builtin kill "$@"; else printf 'kill %s\n' "$*" >> "$T/log"; fi; }
    _shmutant_kill_tree KILL "" "$root:$(_shmutant_identity "$root")" )
  if awk -v p="$root" '$2 == "-KILL" { for (i = 3; i <= NF; i++) if ($i == p) f = 1 } END { exit !f }' "$T/log" 2>/dev/null; then
    fail_ "a holder the table rejects was killed through its record as a victim: [$(cat "$T/log")]"
  fi
  # A victim whose stop was refused is not killed (it ran on, and may have ended since), nor continued:
  # nothing of this call stopped it, and the number may be another's by now.
  rm -f "$T/log" "$T/told"; kill_logged - guarded refused
  if awk -v p="$v" '$2 == "-KILL" || $2 == "-CONT" { for (i = 3; i <= NF; i++) if ($i == p) f = 1 } END { exit !f }' "$T/log" 2>/dev/null; then
    fail_ "under a guard, a victim whose stop was refused was signalled: [$(cat "$T/log")]"
  fi
  # A holder the table verifies is never let go, though a record of it as a victim carries another start
  # and the group's members cannot be listed: let go before the group KILL, it could end and free the
  # group's number first.
  rm -f "$T/log" "$T/told"
  ( SHMUTANT_PROC=0 SHMUTANT_PS_LSTART=0; holder="$root"; holderid="$(_shmutant_identity "$root")"; SHMUTANT_KILL_GROUP="$root"
    exec {guard_w}>"$T/told"; guard_lost=0
    kill() { if [ "${1:-}" = -0 ]; then builtin kill "$@"; else printf 'kill %s\n' "$*" >> "$T/log"; fi; }
    command() { if [ "$*" = "-p ps -A -o pid= -o pgid=" ]; then return 1; fi; builtin command "$@"; }
    _shmutant_kill_tree KILL "" "$root:e1" )
  awk -v g="-$root" '$2 == "-KILL" { for (i = 3; i <= NF; i++) if ($i == g) f = 1 } END { exit !f }' "$T/log" 2>/dev/null \
    || fail_ "fixture: the group of a verified holder was not killed: [$(cat "$T/log" 2>/dev/null)]"
  if awk -v p="$root" '$2 == "-CONT" { for (i = 3; i <= NF; i++) if ($i == p) f = 1 } END { exit !f }' "$T/log" 2>/dev/null; then
    fail_ "a verified holder named as a victim with another start was continued: [$(cat "$T/log")]"
  fi
  # A pid named twice, once with a start the table shows and once with another, is killed and never
  # continued before or after its KILL.
  rm -f "$T/log"
  ( SHMUTANT_PROC=0 SHMUTANT_PS_LSTART=0; vid="$(_shmutant_identity "$v")"; exec {guard_w}>"$T/told"; guard_lost=0
    kill() { if [ "${1:-}" = -0 ]; then builtin kill "$@"; else printf 'kill %s\n' "$*" >> "$T/log"; fi; }
    _shmutant_kill_tree KILL "" "$v:e1" "$v:$vid" )
  grep -qx -- "kill -KILL -- $v" "$T/log" 2>/dev/null || fail_ "a pid named twice, verified once, was not killed: [$(cat "$T/log" 2>/dev/null)]"
  if grep -e '^kill -CONT' "$T/log" 2>/dev/null | grep -qw -- "$v"; then fail_ "a pid named twice was continued though it is killed: [$(cat "$T/log")]"; fi
  # A holder alive now but missing from a table that was read started after it, at the holder's number,
  # and one gone since the table showed it may have given its number away: its group is not killed. With
  # no table at all it cannot be checked: one whose start was read when its run started is not shown,
  # and its group is not killed but continued where it holds members a freeze could not record (#51);
  # one no start of which was ever read (ps identifies nothing here) is taken as it was.
  local gone
  sleep 0 & gone=$!; wait "$gone"
  for out in absent gone none none-untold never; do
    rm -f "$T/log"
    rm -f "$T/returned"
    ( holder="$root"; holderid="$(_shmutant_identity "$root")"; SHMUTANT_KILL_GROUP="$root"; group_untold=""
      case "$out" in
        none-untold) group_untold=1; _shmutant_identity_table() { SHMUTANT_START=(); } ;;
        never)  holderid=""; _shmutant_identity_table() { SHMUTANT_START=(); } ;;
        absent) _shmutant_identity_table() { SHMUTANT_START=([1]=x); } ;;
        # The tables were read while it was still there, a member of the group: it has gone since.
        gone)   holder="$gone"; holderid=e1; _shmutant_identity_table() { SHMUTANT_START=(["$gone"]=e1); }
                _shmutant_ps() { if [ "$*" = "-A -o pid= -o pgid=" ]; then printf '%s %s\n' "$gone" "$root"; return 0; fi; command -p ps "$@"; } ;;
        none)   _shmutant_identity_table() { SHMUTANT_START=(); } ;;
      esac
      kill() { if [ "${1:-}" = -0 ]; then builtin kill "$@"; else printf 'kill %s\n' "$*" >> "$T/log"; fi; }
      _shmutant_kill_tree KILL "" )
    case "$out" in
      absent|gone) [ ! -s "$T/log" ] || fail_ "$out: the group of a holder the table does not show to be there was signalled: [$(cat "$T/log")]" ;;
      none)   [ ! -s "$T/log" ] || fail_ "none: the group of a holder whose start was read but cannot be now was signalled: [$(cat "$T/log")]" ;;
      none-untold) eq "$(cat "$T/log" 2>/dev/null)" "kill -CONT -- -$root" 'the group of a holder that cannot be read now, holding members never recorded, is continued, never killed' ;;
      never)  eq "$(cat "$T/log" 2>/dev/null)" "kill -KILL -- -$root" 'the group of a holder no start of which was ever read is killed, as with no ps at all' ;;
    esac
  done
  # A holder it rejects does not end a caller that has errexit on before its kill: a shell of its own, as
  # a unit runs where bash ignores errexit.
  out="$(SHMUTANT="$SHMUTANT" V="$v" G="$gone" "$BASH" -c '. "$SHMUTANT" || exit 9; set -e
    holder="$G"; holderid=e1; SHMUTANT_KILL_GROUP="$G"
    kill() { if [ "${1:-}" = -0 ]; then builtin kill "$@"; else printf "kill %s\n" "$*"; fi; }
    _shmutant_kill_tree KILL "" "$V:"; printf returned' 2>/dev/null)"
  eq "$out" "$(printf 'kill -KILL -- %s\nreturned' "$v")" 'a holder the kill rejects does not end a caller with errexit on'
  end_group "$root" "${known[@]}"; wait_gone "$kid" "" 30
  kill -KILL "$v" 2>/dev/null; wait "$v" 2>/dev/null
}

t_run_output_is_published_over_a_planted_directory() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  dir_planting_run() { mkdir -p "$1/../output"; bash "$1/test.sh"; }
  SHMUTANT_BASELINE=0 pool lbl "$T/wd" toy_prepare dir_planting_run
  eq "$(verdict_of a)" killed 'killed'
  [ -f "$T/wd/mut-0/output" ] || fail_ 'the documented output artifact is not a regular file'
  has "$(cat "$T/wd/mut-0/output")" 'FAIL: add-works' 'and it holds the capture'
}

# shellcheck disable=SC2034
t_run_output_publication_failure_is_a_harness_error() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  # the callback locks its worker directory after going red: the capture is still published
  locking_run() { bash "$1/test.sh"; local rc=$?; chmod 555 "$1/.."; return "$rc"; }
  SHMUTANT_BASELINE=0 pool lbl "$T/wd" toy_prepare locking_run
  chmod 755 "$T/wd/mut-0" 2>/dev/null
  eq "$(verdict_of a)" killed 'killed'
  rc_is "$RC" 0 'a directory the callback locked is unlocked and the capture published'
  [ -f "$T/wd/mut-0/output" ] || fail_ 'the output artifact is missing after the callback locked its directory'
  # and when it truly cannot be published, the pool says so and fails
  ( _shmutant_run_bounded() { SHMUTANT_RUN_STATUS=1; SHMUTANT_RUN_RED=1; SHMUTANT_RUN_WITNESSED=1; SHMUTANT_RUN_FIRED=0; SHMUTANT_RUN_UNSETTLED=0; SHMUTANT_RUN_PUBLISHED=0; }
    SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd2" toy_prepare toy_run > "$T/out" 2>"$T/err"; echo "rc=$?" >> "$T/out" )
  has "$(cat "$T/out")" 'rc=2' 'an output that could not be published is a harness error'
  has "$(cat "$T/err")" 'could not be published' 'and is named'
}

t_run_capture_has_no_name_while_run_executes() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$2 + $1' 'add-works'
  # the callback tries to write a failure line into any capture-shaped file it can find, then
  # returns red with no genuine failure line of its own
  forging_run() { local f; for f in "$1"/../.output.* "$1"/../output; do [ -e "$f" ] && printf 'FAIL: add-works: forged\n' >> "$f"; done; bash "$1/test.sh" > /dev/null 2>&1; return 1; }
  SHMUTANT_BASELINE=0 pool lbl "$T/wd" toy_prepare forging_run
  eq "$(verdict_of a)" aborted 'a red status with no genuine failure line stays aborted: the capture had no name to forge into'
  [ -f "$T/wd/mut-0/output" ] || fail_ 'the artifact was still materialised afterwards'
}

t_run_partial_channel_open_is_a_setup_failure() {
  mkdir -p "$T/d"
  # The descriptor limit is lowered to one below the smallest value at which a run succeeds:
  # some of the channels open, the rest cannot, and the run must not start.
  cb() { touch "$T/ran"; }
  local n ok=""
  for (( n = 8; n <= 64; n++ )); do
    ( ulimit -n "$n" 2>/dev/null || exit 2; SHMUTANT_TIMEOUT=0 _shmutant_run_bounded "$T/d" cb "$T/d" sel 2>/dev/null; [ "$SHMUTANT_RUN_STATUS" = 0 ] ) && { ok="$n"; break; }
  done
  [ -n "$ok" ] || { echo "note: $_unit: no descriptor limit let a run through; skipped"; return; }
  rm -f "$T/ran"
  ( ulimit -n "$(( ok - 1 ))"; SHMUTANT_TIMEOUT=0 _shmutant_run_bounded "$T/d" cb "$T/d" sel 2>/dev/null
    printf '%s' "$SHMUTANT_RUN_STATUS" > "$T/status" )
  eq "$(cat "$T/status")" 127 'a channel that could not be opened is a setup failure'
  [ -e "$T/ran" ] && fail_ 'the callback ran without its channels'
  eq "$(n_found "$T/d" -name '.*')" 0 'no channel file was left behind'
  # and through the pool it is a harness error, not a verdict on the row
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  ( ulimit -n "$(( ok - 1 ))"; SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd" toy_prepare toy_run > "$T/out" 2>"$T/err"; echo "rc=$?" >> "$T/out" )
  has "$(cat "$T/out")" 'rc=2' 'a run that could not be set up is a harness error'
  has "$(cat "$T/err")" 'could not be set up' 'and is named'
}

# shellcheck disable=SC2034
t_pool_survives_a_caller_chld_trap() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  shmutant_mut 'b' '$1 + $2' '$2 + $1' 'add-works'
  # a caller whose CHLD trap reaps every child: the pool must neither spin nor lose verdicts,
  # and the trap must be back afterwards
  ( trap 'wait 2>/dev/null' CHLD; SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd" toy_prepare toy_run > "$T/out" 2>"$T/err"; echo "rc=$?" >> "$T/out"; trap -p CHLD > "$T/trap" ) &
  local bg=$! i=0
  until grep -q '^rc=' "$T/out" 2>/dev/null || [ "$i" -ge 300 ]; do i=$((i + 1)); sleep 0.1; done
  grep -q '^rc=' "$T/out" || { kill -KILL "$bg" 2>/dev/null; wait "$bg" 2>/dev/null; fail_ 'the pool spun forever under a caller CHLD trap'; return; }
  wait "$bg" 2>/dev/null
  has "$(cat "$T/out")" $'\trow\tkilled\ta\t' 'row a killed under a caller CHLD trap'
  has "$(cat "$T/out")" $'\trow\tsurvived\tb\t' 'row b survived under a caller CHLD trap'
  has "$(cat "$T/out")" 'rc=1' 'the pool status is its own'
  has "$(cat "$T/trap")" 'CHLD' 'the caller'"'"'s CHLD trap was put back'
  # and the residue: workers already reaped by someone else are scored lost, not spun on
  ( declare -gA SHMUTANT_ACTIVE_KEY=([12345]=mut-0) SHMUTANT_ACTIVE_ID=() SHMUTANT_VERDICT_R=() SHMUTANT_RES_VERDICT=() SHMUTANT_RES_US=() SHMUTANT_RES_STATUS=() SHMUTANT_DIR_IDS=()
    pids=(12345); SHMUTANT_ACTIVE=(12345)
    _shmutant_reap_one "$T/wd" 2>/dev/null
    [ "${#pids[@]}" -eq 0 ] || { echo "FAIL: $_unit: a pid nothing could wait for stayed in the list"; exit 1; }
    [ "${SHMUTANT_RES_VERDICT[mut-0]:-}" = lost ] || { echo "FAIL: $_unit: a worker reaped by someone else is not scored lost"; exit 1; }
    exit 0 ) || _failed=1
}

t_pool_abort_waits_only_for_its_helpers() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  # The worker's command sleeps long and writes its own pid once it runs, which this shell records
  # before the interrupt: the last check waits on that record rather than on a fixed window.
  unbounded_run() { bash -c 'echo "$$" > "$1/worker.pid"; sleep 30; touch "$1/finished"' _ "$T"; }
  # the caller has a long job of its own; the interrupt must not wait for it
  ( sleep 30 & echo "$!" > "$T/own.pid"; SHMUTANT_BASELINE=0 SHMUTANT_TIMEOUT=0 shmutant_pool lbl "$T/wd" toy_prepare unbounded_run > /dev/null 2>&1 ) & local pp=$!
  note_written "$T/worker.id" "$T/worker.pid" || fail_ 'the run never started'
  local own; own="$(cat "$T/own.pid" 2>/dev/null)"
  kill -TERM "$pp"; wait "$pp" 2>/dev/null
  # Timed by nothing: a handler that waited on the caller's job returns only once that job has
  # ended, and the caller's job is the caller's to end, so the pool must have left it running.
  if [ -z "$own" ]; then fail_ 'fixture: the caller'"'"'s own job never started'
  elif ! kill -0 "$own" 2>/dev/null; then fail_ 'the interrupt handler blocked on the caller'"'"'s own background job'; fi
  run_gone "$T/worker.id" 'the worker of the interrupted pool'
  [ -e "$T/finished" ] && fail_ 'the worker survived the interrupt'
  [ -z "$own" ] || { kill -KILL "$own" 2>/dev/null; wait_gone "$own"; }
}

t_pool_survives_failglob() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  ( shopt -s failglob; shmutant_pool lbl "$T/wd" toy_prepare toy_run > "$T/o" 2>&1 ); rc_is $? 0 'a caller with failglob on still gets a full pass'
  has "$(cat "$T/o")" $'\tkilled\t' 'the row was killed, not lost'
}

t_run_errexit_is_honoured_in_workers() {
  mk_toy "$T/toy"
  # In a fresh process: this suite runs each unit on the left of ||, where bash ignores errexit.
  export TOY="$T/toy" T
  bash -c '
    . "$1"
    toy_prepare() { shmutant_copy_tree "$TOY" "$1"; }
    strict_run() { set -e; false; echo "FAIL: add-works: never reached"; exit 0; }
    shmutant_target lib.sh
    shmutant_mut a "\$1 + \$2" "\$1 - \$2" add-works
    SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd" toy_prepare strict_run 2>/dev/null' _ "$SHMUTANT" > "$T/o"
  eq "$(awk -F'\t' '$3 == "row" { print $4 }' "$T/o")" aborted 'a run whose own set -e fires exits at the failure (status 1, no red line): aborted, not killed or survived'
}

t_pool_restores_caller_traps() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  ( trap - TERM INT
    before_term="$(trap -p TERM)"; before_int="$(trap -p INT)"
    shmutant_pool lbl "$T/wd" toy_prepare toy_run > /dev/null 2>&1
    [ "$(trap -p TERM)" = "$before_term" ] || { echo "FAIL: $_unit: the TERM trap changed across the pool: [$before_term] -> [$(trap -p TERM)]"; exit 1; }
    [ "$(trap -p INT)" = "$before_int" ] || { echo "FAIL: $_unit: the INT trap changed across the pool: [$before_int] -> [$(trap -p INT)]"; exit 1; }
    ( sleep 5 ) & c=$!; sleep 0.3; kill -TERM "$c"; wait "$c" 2>/dev/null; rc=$?
    [ "$rc" -ne 0 ] || { echo "FAIL: $_unit: TERM is ignored after the pool"; exit 1; }
    exit 0 ) || _failed=1
  ( trap 'echo mine' TERM
    shmutant_pool lbl "$T/wd2" toy_prepare toy_run > /dev/null 2>&1
    [ "$(trap -p TERM)" = "trap -- 'echo mine' SIGTERM" ] || { echo "FAIL: $_unit: the caller's own TERM trap was not restored intact: $(trap -p TERM)"; exit 1; }
    exit 0 ) || _failed=1
}

t_inside_ignores_nocasematch() {
  _shmutant_inside /a/b /a/b/c; rc_is $? 0 'below the root'
  _shmutant_inside /a/b /a/b; rc_is $? 0 'the root itself'
  _shmutant_inside /a/b /a/bc; rc_is $? 1 'a sibling with the root as a prefix is outside'
  ( shopt -s nocasematch; _shmutant_inside /a/b /A/B/c ); rc_is $? 1 'a path that only resembles the root in case is outside, whatever the caller'"'"'s nocasematch says'
  _shmutant_inside / /tmp/work; rc_is $? 0 'the filesystem root contains every absolute path'
  _shmutant_inside / /; rc_is $? 0 'and itself'
}

t_verdict_timeout_kills_a_descendant_seen_then_reparented() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'hangs' '$1 + $2' '$1 - $2' 'add-works'
  # A is seen by the watchdog while its parent I is alive, then I exits and A is reparented, so
  # at the deadline A is reachable only through what the watchdog retained.
  # I lives through two watchdog polls and dies well before the deadline: one poll is a
  # coin-flip on a loaded host.
  # A sleeps long and is recorded, from the pid I wrote: each check waits on its record rather than
  # on a fixed window. The two runs name their files apart ($nth), so no record or marker of the
  # first can stand in for the second's.
  local nth=first
  orphaning_run() { set -m; bash -c 'bash -c "sleep 30; touch \"\$1/orphan-\$2\"" _ "$1" "$2" & echo "$!" > "$1/orphan-$2.pid"; sleep 1.3' _ "$T" "$nth" & note_written "$T/orphan-$nth.id" "$T/orphan-$nth.pid"; sleep 4; }
  SHMUTANT_BASELINE=0 SHMUTANT_TIMEOUT=2 pool lbl "$T/wd" toy_prepare orphaning_run
  eq "$(verdict_of 'hangs')" timeout 'verdict is timeout'
  run_gone "$T/orphan-first.id" 'a descendant seen by the watchdog and then reparented, after the timeout'
  [ -e "$T/orphan-first" ] && fail_ 'a descendant seen by the watchdog and then reparented outlived the timeout'
  nth=second
  ( IFS=''; SHMUTANT_BASELINE=0 SHMUTANT_TIMEOUT=2 shmutant_pool lbl "$T/wd2" toy_prepare orphaning_run > /dev/null 2>&1 )
  run_gone "$T/orphan-second.id" 'with the caller IFS empty, the reparented descendant, after the timeout'
  [ -e "$T/orphan-second" ] && fail_ 'with the caller IFS empty, the retained list was not split and the reparented descendant survived'
}

# shellcheck disable=SC2034
t_verdict_timeout_without_an_identity() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'hangs' '$1 + $2' '$1 - $2' 'add-works'
  # The run's command sleeps long and is recorded as it starts, as in t_verdict_timeout: the last
  # check waits on that record rather than on a fixed window. The record alone reads an identity
  # (the stub lets note_pid through to the read it replaced), since one without could not be told
  # from a reused pid; the pool still reads none.
  slow_run() { bash -c 'sleep 30; touch "$1/finished"' _ "$T" & note_started "$T/slow.id"; wait "$!"; }
  eval "_real_identity() $(declare -f _shmutant_identity | sed 1d)"
  # No identity can be read for the wrapper (no usable ps): the root is still the runner's own
  # unreaped child, and the bound must still end it rather than wait forever.
  # A pool that never returns is ended as a whole process group (D7).
  set -m
  ( _shmutant_identity() { [ "${FUNCNAME[1]}" != note_pid ] || { _real_identity "$@"; return; }; return 1; }; _shmutant_identity_table() { SHMUTANT_START=(); }; _shmutant_descendants() { :; }
    SHMUTANT_BASELINE=0 SHMUTANT_TIMEOUT=1 shmutant_pool lbl "$T/wd" toy_prepare slow_run > "$T/out" 2>&1
    touch "$T/pool-done" ) &
  local bg=$!; set +m
  local i=0; until [ -e "$T/pool-done" ]; do i=$((i + 1)); [ "$i" -lt 150 ] || break; sleep 0.1; done
  if [ ! -e "$T/pool-done" ]; then
    kill -KILL -- -"$bg" 2>/dev/null; wait "$bg" 2>/dev/null; fail_ 'without an identity the timeout never ended the run'
    # The run is in a group of its own, which the kill above did not reach: ended here.
    run_gone "$T/slow.id" 'the run of a pool that never returned' 1; return
  fi
  wait "$bg" 2>/dev/null
  has "$(cat "$T/out")" 'timeout' 'the verdict is timeout'
  run_gone "$T/slow.id" 'the run, after a timeout without an identity'
  [ -e "$T/finished" ] && fail_ 'the run outlived its timeout'
}

# shellcheck disable=SC2034
t_returned_run_without_an_identity_is_still_cleaned_up() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  # The callback returns after backgrounding a helper in its own group, and nothing about the
  # process table can be read: the group the wrapper ran in must still be ended by number.
  # The helper sleeps long and is recorded: the last check waits on it rather than on a fixed
  # window. The record alone reads an identity (the stub lets note_pid through to the read it
  # replaced), since one without could not be told from a reused pid; the pool still reads none.
  leaving_run() { bash -c 'sleep 30; touch "$1/escaped"' _ "$T" & note_started "$T/escaped.id"; bash "$1/test.sh"; }
  eval "_real_identity() $(declare -f _shmutant_identity | sed 1d)"
  ( _shmutant_identity() { [ "${FUNCNAME[1]}" != note_pid ] || { _real_identity "$@"; return; }; return 1; }; _shmutant_identity_table() { SHMUTANT_START=(); }; _shmutant_descendants() { :; }; _shmutant_descendants_started() { :; }
    SHMUTANT_BASELINE=0 SHMUTANT_TIMEOUT=0 shmutant_pool lbl "$T/wd" toy_prepare leaving_run > "$T/out" 2>&1 )
  has "$(cat "$T/out")" 'killed' 'the verdict is the callback'"'"'s own'
  run_gone "$T/escaped.id" 'a helper left in the wrapper'"'"'s group, after a normal return with no process identified'
  [ -e "$T/escaped" ] && fail_ 'a helper left in the wrapper'"'"'s group survived a normal return when no process could be identified'
}

# shellcheck disable=SC2034
t_run_group_is_not_signalled_by_number_without_its_holder() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  # The callback ends the holder, so the group's number is no longer known to be the run's:
  # with nothing readable from the process table either, what it left behind is not signalled
  # by number, and the run says so.
  # the holder is the member of the run's own process group that is neither the run nor its child
  # What it leaves behind waits for this unit's word ($T/go, given once the pool has returned) and
  # then writes its marker, so it is there for all of the pool's cleanup however long that takes,
  # and gives up after a minute on its own. The marker is polled for, not looked for after a fixed
  # sleep: a slow host is late with it, not wrong. Its pid is written so that the unit ends only
  # once it has gone.
  holder_killing_run() { local me=$BASHPID h; while read -r h; do kill -KILL "$h" 2>/dev/null; done < <(ps -A -o pid= -o ppid= -o pgid= | awk -v g="$me" '$3 == g && $1 != g && $2 != g { print $1 }'); bash -c 'echo "$$" > "$1/survivor.pid"; i=0; until [ -e "$1/go" ]; do i=$((i + 1)); [ "$i" -lt 600 ] || exit 1; sleep 0.1; done; touch "$1/survivor"' _ "$T" & bash "$1/test.sh"; }
  ( _shmutant_identity() { return 1; }; _shmutant_identity_table() { SHMUTANT_START=(); }; _shmutant_descendants() { :; }; _shmutant_descendants_started() { :; }
    SHMUTANT_BASELINE=0 SHMUTANT_TIMEOUT=0 shmutant_pool lbl "$T/wd" toy_prepare holder_killing_run > "$T/out" 2> "$T/err" )
  has "$(cat "$T/out")" 'killed' 'the verdict is the callback'"'"'s own'
  has "$(cat "$T/err")" 'could not be verified' 'the unverifiable group is reported'
  # Recorded by this shell, whose identity reads are its own, while the survivor still waits. Its
  # pid is waited for: the pool can return before the survivor has run far enough to write it.
  note_written "$T/survivor.id" "$T/survivor.pid" || fail_ 'what the run left behind never wrote its pid: it did not start, or was ended before it could'
  : > "$T/go"
  # Its last act is the marker: gone at once after it, or ended here.
  if wait_for "$T/survivor"; then run_gone "$T/survivor.id" 'what the run left behind, once it had written its marker' 50
  else fail_ 'a group whose holder was gone was still signalled by number'; fi
}

t_diag_snapshot_records_a_run_whose_group_could_not_be_verified() {
  # With SHMUTANT_DIAG_DIR set, a run whose holder is gone by its return leaves one new
  # holder-gone-<run pid>.XXXXXX/snapshot there: a UTC timestamp, its kind, the run, its holder, its status,
  # the kill group, and the whole process table. Unset, empty or unwritable, it leaves none, and the
  # verdict and the report are the same either way.
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  # the holder is the member of the run's own process group that is neither the run nor its child
  holder_ending_run() { local me=$BASHPID h; while read -r h; do kill -KILL "$h" 2>/dev/null; done < <(ps -A -o pid= -o ppid= -o pgid= | awk -v g="$me" '$3 == g && $1 != g && $2 != g { print $1 }'); bash "$1/test.sh"; }
  diag_pool() {
    ( _shmutant_identity() { return 1; }; _shmutant_identity_table() { SHMUTANT_START=(); }; _shmutant_descendants() { :; }; _shmutant_descendants_started() { :; }
      SHMUTANT_BASELINE=0 SHMUTANT_TIMEOUT=0 shmutant_pool lbl "$T/wd" toy_prepare holder_ending_run > "$T/out" 2> "$T/err" )
    printf '%s ' "$?"; awk -F'\t' '$3 == "row" { print $4 }' "$T/out"
  }
  local f got want n run
  mkdir "$T/diag" "$T/shut" || { fail_ 'fixture: could not make the snapshot directories'; return; }
  want="$(SHMUTANT_DIAG_DIR="$T/diag" diag_pool)"
  has "$want" 'killed' 'the verdict is the callback'"'"'s own'
  has "$(cat "$T/err")" 'could not be verified' 'the unverifiable group is reported'
  eq "$(n_found "$T/diag" -type f -path '*/holder-gone-*/snapshot')" 1 'one snapshot for the one run whose group could not be verified'
  f="$(find "$T/diag" -type f -path '*/holder-gone-*/snapshot' | head -n 1)"
  if [ -z "$f" ]; then fail_ 'no snapshot was written'
  else
    run="${f%/snapshot}"; run="${run##*/holder-gone-}"; run="${run%%.*}"
    [[ "$(sed -n 1p "$f")" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] || fail_ "the snapshot does not start with a UTC timestamp: [$(sed -n 1p "$f")]"
    eq "$(sed -n 2p "$f")" 'kind: holder-gone' 'it names its kind'
    [[ "$run" =~ ^[0-9]+$ ]] || fail_ "the file is not named by the run's pid: [${f##*/}]"
    eq "$(sed -n 3p "$f")" "run $run (its process group), in $T/wd/mut-0" 'it names the run its name carries, and the run'"'"'s directory'
    [[ "$(sed -n 4p "$f")" =~ ^holder\ [0-9]+,\ recorded\ as\ unidentified$ ]] || fail_ "it names the holder: [$(sed -n 4p "$f")]"
    eq "$(sed -n 5p "$f")" 'run recorded as unidentified' 'and the run'"'"'s identity'
    eq "$(sed -n 6p "$f")" 'run status 1' 'and the run'"'"'s status'
    eq "$(sed -n 7p "$f")" 'kill group unset' 'and the kill group'
    [[ "$(sed -n 8p "$f")" =~ ^\ *PID\ +PPID\ +PGID\  ]] || fail_ "the process table follows, with its header: [$(sed -n 8p "$f")]"
    awk -v p="$$" 'NR > 8 && $1 == p { found = 1 } END { exit !found }' "$f" || fail_ 'the process table is not the whole table: the suite itself is not in it'
  fi
  for n in unset empty shut; do
    case "$n" in
      unset) got="$(diag_pool)" ;;
      empty) got="$(SHMUTANT_DIAG_DIR='' diag_pool)" ;;
      shut)
        chmod 555 "$T/shut"
        if [ -w "$T/shut" ]; then echo "note: $_unit: an unwritable directory cannot be made here (root?); that case is not checked"; chmod 755 "$T/shut"; continue; fi
        got="$(SHMUTANT_DIAG_DIR="$T/shut" diag_pool)"; chmod 755 "$T/shut" ;;
    esac
    eq "$got" "$want" "the status and the verdict are the same with the setting $n"
    has "$(cat "$T/err")" 'could not be verified' "the unverifiable group is still reported ($n)"
    hasnt "$(cat "$T/err")" 'Permission denied' "nothing of the snapshot reaches the report ($n)"
  done
  eq "$(n_found "$T/diag" "$T/shut" -type f)" 1 'no snapshot is written with the setting unset, empty or unwritable'
}

t_diag_snapshot_publishes_only_a_file_it_created() {
  # A snapshot is a directory of its own, new and private, holding one file renamed into place once
  # written whole. A directory replaced since it was checked, a table that cannot be read, and a
  # write that fails leave nothing; nothing reaches stderr; both table reads are bounded; and with
  # the setting empty no table is read.
  local id out f
  mkdir "$T/d" "$T/elsewhere" || { fail_ 'fixture: could not make the snapshot directories'; return; }
  id="$(_shmutant_dir_id "$T/d")" || { fail_ 'fixture: the snapshot directory cannot be identified'; return; }
  # snap <stub body for _shmutant_ps> [directory [identity]] — one snapshot, its status and stderr
  snap() { ( eval "_shmutant_ps() { $1; }"; SHMUTANT_DIAG_DIR="${2-$T/d}" SHMUTANT_DIAG_ID="${3-$id}" _shmutant_diag_snapshot holder-gone 7 'a line' 2>&1; echo "rc $?" ); }
  out="$(snap "printf '%s\n' \"\${SHMUTANT_PS_BOUND:-none}\" >> \"\$T/bounds\"; case \" \$* \" in *sess*) return 1 ;; esac; printf '  PID\n    1\n'")"
  eq "$out" 'rc 0' 'the snapshot returns 0 and prints nothing'
  eq "$(tr '\n' ' ' < "$T/bounds")" '10 10 ' 'each table read is bounded, the fallback'"'"'s included'
  eq "$(n_found "$T/d" -mindepth 1 -maxdepth 1 -type d -name 'holder-gone-7.*')" 1 'one directory of its own'
  f="$(find "$T/d" -mindepth 2 -type f | head -n 1)"
  eq "${f##*/}" snapshot 'holding one file, renamed into place'
  eq "$(n_found "$T/d" -mindepth 2)" 1 'and nothing else'
  [ -n "$f" ] && eq "$(sed -n '2,$p' "$f")" $'kind: holder-gone\na line\n  PID\n    1' 'written whole, from the fallback format'
  rm -rf "${T:?}/d/"*
  # replaced by a link to somewhere else since it was checked
  mv "$T/d" "$T/d.old" && ln -s "$T/elsewhere" "$T/d" || { fail_ 'fixture: could not replace the directory'; return; }
  eq "$(snap "printf 'PID\n'")" 'rc 0' 'a replaced directory says nothing'
  eq "$(n_found "$T/elsewhere" -mindepth 1)" 0 'and gets nothing written through it'
  rm "$T/d" && mv "$T/d.old" "$T/d" || { fail_ 'fixture: could not put the directory back'; return; }
  # replaced after that check, just before (and just after) the snapshot's own directory is made
  local when
  for when in before after; do
    out="$( command() {
        if [ "$1 $2 $3" = '-p mktemp -d' ]; then
          local m
          [ "$when" = after ] || { mv "$T/d" "$T/d.old" && ln -s "$T/elsewhere" "$T/d"; }
          m="$(builtin command -p mktemp -d "$4")" || return
          [ "$when" = before ] || { mv "$T/d" "$T/d.old" && ln -s "$T/elsewhere" "$T/d"; }
          printf '%s\n' "$m"; return
        fi
        builtin command "$@"; }
      snap "printf 'PID\n'" )"
    eq "$out" 'rc 0' "a directory replaced $when its snapshot directory is made says nothing"
    eq "$(n_found "$T/elsewhere" "$T/d.old" -type f)" 0 "and gets no snapshot written anywhere ($when)"
    rm "$T/d" && mv "$T/d.old" "$T/d" && rm -rf "${T:?}/elsewhere/"* "${T:?}/d/"* || { fail_ "fixture: could not put the directory back ($when)"; return; }
  done
  eq "$(snap "printf 'PID\n'" "$T/d" '')" 'rc 0' 'no identity recorded says nothing'
  eq "$(n_found "$T/d" -mindepth 1)" 0 'and writes nothing'
  eq "$(snap 'return 1')" 'rc 0' 'a table that cannot be read is no failure'
  eq "$(n_found "$T/d" -mindepth 1)" 0 'and writes nothing'
  eq "$(snap ':')" 'rc 0' 'an empty table is no failure'
  eq "$(n_found "$T/d" -mindepth 1)" 0 'and writes nothing either'
  # the write fails once the file is open: the date utility is gone
  out="$( command() { [ "$1" = -p ] && [ "$2" = date ] && return 1; builtin command "$@"; }; snap "printf 'PID\n'" )"
  eq "$out" 'rc 0' 'a failed write is no failure'
  eq "$(n_found "$T/d" -mindepth 1)" 0 'and leaves no part of a snapshot, nor its directory'
  # the snapshot's own directory gone before the file is opened
  out="$( command() { if [ "$1 $2 $3" = '-p mktemp -d' ]; then local m; m="$(builtin command -p mktemp -d "$4")" && rmdir "$m" && printf '%s\n' "$m"; return; fi; builtin command "$@"; }; snap "printf 'PID\n'" )"
  eq "$out" 'rc 0' 'a file that cannot be opened says nothing'
  eq "$(n_found "$T/d" -mindepth 1)" 0 'and leaves nothing'
  chmod 555 "$T/d"
  if [ -w "$T/d" ]; then echo "note: $_unit: an unwritable directory cannot be made here (root?); that case is not checked"
  else eq "$(snap "printf 'PID\n'")" 'rc 0' 'an unwritable directory says nothing'; fi
  chmod 755 "$T/d"
  eq "$(snap "printf 'PID\n'" "$T/gone")" 'rc 0' 'a directory gone by then says nothing'
  eq "$(snap ': > "$T/read"' '')" 'rc 0' 'an empty setting is off'
  [ ! -e "$T/read" ] || fail_ 'the process table was read with the setting empty'
}

t_diag_dir_must_be_absolute() {
  # SHMUTANT_DIAG_DIR is an existing directory named by an absolute path with no newline, outside
  # the workdir (by its physical name), and is replaced by its physical name; one prepare assigns is
  # checked too. It is never made.
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  SHMUTANT_DIAG_DIR=diag pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 2 'a relative SHMUTANT_DIAG_DIR is refused'
  has "$ERR" 'SHMUTANT_DIAG_DIR must be an absolute path, got [diag]' 'names it'
  SHMUTANT_DIAG_DIR="$T/a"$'\n'"b" pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 2 'a SHMUTANT_DIAG_DIR with a newline is refused'
  has "$ERR" 'SHMUTANT_DIAG_DIR contains a newline' 'names it'
  # shellcheck disable=SC2034
  relative_diag_prepare() { toy_prepare "$1"; SHMUTANT_DIAG_DIR=rel; }
  pool lbl "$T/wd" relative_diag_prepare toy_run
  rc_is "$RC" 2 'a relative SHMUTANT_DIAG_DIR that prepare assigns is refused'
  has "$ERR" 'SHMUTANT_DIAG_DIR must be an absolute path, got [rel]' 'names it'
  SHMUTANT_DIAG_DIR="$T/none" pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 2 'a directory that is not there is refused'
  has "$ERR" 'SHMUTANT_DIAG_DIR is not a directory' 'says why'
  [ ! -e "$T/none" ] || fail_ 'the snapshot directory was made'
  # inside the workdir, which the pool clears: by name, through a link, and through ..
  mkdir -p "$T/wd/diag" "$T/out" && ln -s "$T/wd" "$T/wdlink" || { fail_ 'fixture: could not make the directories'; return; }
  for d in "$T/wd/diag" "$T/wdlink" "$T/wdlink/diag" "$T/out/../wd/diag"; do
    SHMUTANT_DIAG_DIR="$d" pool lbl "$T/wd" toy_prepare toy_run
    rc_is "$RC" 2 "a SHMUTANT_DIAG_DIR inside the workdir is refused ($d)"
    has "$ERR" 'SHMUTANT_DIAG_DIR lies inside the workdir' "says why ($d)"
  done
  # the physical name is the one the snapshot uses
  ln -s "$T/out" "$T/outlink" || { fail_ 'fixture: could not link the directory'; return; }
  # shellcheck disable=SC2034
  diag_reporting_prepare() { toy_prepare "$1"; printf '%s\n' "$SHMUTANT_DIAG_DIR" > "$T/seen"; }
  SHMUTANT_DIAG_DIR="$T/outlink" pool lbl "$T/wd" diag_reporting_prepare toy_run
  rc_is "$RC" 0 'a directory outside the workdir is accepted'
  eq "$(cat "$T/seen")" "$(cd -P "$T/out" && pwd -P)" 'and replaced by its physical name'
}

t_callback_bare_wait_does_not_block_on_the_holder() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  # the job's own status, then a bare wait
  waiting_run() { bash "$1/test.sh" & local j=$! rc; wait "$j"; rc=$?; wait; return "$rc"; }
  # a wait that blocked on the holder would run until the timeout and score `timeout`, not the
  # callback's own verdict: the verdict says so, with nothing timed here
  SHMUTANT_BASELINE=0 SHMUTANT_TIMEOUT=30 pool lbl "$T/wd" toy_prepare waiting_run
  eq "$(verdict_of a)" killed 'a callback that backgrounds its suite and waits gets its own verdict'
}

t_verdict_timeout_stops_a_run_that_keeps_forking() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'hangs' '$1 + $2' '$1 - $2' 'add-works'
  # a new escaped child every few milliseconds: one forked between a snapshot and the kill
  # survives unless the tree was frozen first
  forking_run() { set -m; while :; do bash -c 'sleep 4; touch "$1/leak.$2"' _ "$T" "$RANDOM" & { echo "$!" >> "$T/leaks.pids"; } 2>/dev/null || : > "$T/leaks.lost"; sleep 0.02; done; }
  SHMUTANT_BASELINE=0 SHMUTANT_TIMEOUT=1 pool lbl "$T/wd" toy_prepare forking_run
  eq "$(verdict_of 'hangs')" timeout 'verdict is timeout'
  sleep 5
  [ -z "$(find "$T" -maxdepth 1 -name 'leak.*' -print -quit)" ] || fail_ 'a child forked while the tree was being killed outlived the timeout'
  local alive; alive="$(left_running "$T/leaks.pids")" || fail_ 'fixture: the run never recorded a child'
  [ ! -e "$T/leaks.lost" ] || fail_ 'fixture: a child of the run could not be recorded, so it was not checked'
  [ -z "$alive" ] || fail_ 'children of the run are still there after the timeout'
}

t_verdict_timeout_marker_cannot_be_forged() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  forging_run() { : > "$1/../timeout"; : > "$1/../.fired.forged"; bash "$1/test.sh"; }
  SHMUTANT_BASELINE=0 SHMUTANT_TIMEOUT=0 pool lbl "$T/wd" toy_prepare forging_run
  eq "$(verdict_of a)" killed 'a file the callback writes beside its clone is not read as the watchdog marker'
}

t_baseline_non_red_exit_is_aborted() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'nobody'
  pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 1 'the row is not killed'
  eq "$(field baseline 5)" aborted 'a selector that matches nothing (exit 2) is an aborted baseline, not a red one'
  has "$(field baseline 7)" 'neither green nor red' 'says so'
  eq "$(verdict_of a)" baseline 'the row is scored baseline'
}

t_kill_tree_skips_a_reused_pid() {
  eq "$(_shmutant_etime_secs '00:05')" 5 'mm:ss'
  eq "$(_shmutant_etime_secs '01:02:03')" 3723 'hh:mm:ss'
  eq "$(_shmutant_etime_secs '2-01:02:03')" 176523 'dd-hh:mm:ss'
  eq "$(_shmutant_etime_secs 'junk')" 0 'garbage reads as zero'
  sleep 5 & local p=$!
  sleep 1.2
  # the identity is a /proc tick count, the start time ps recorded (lstart), or, where ps has
  # no lstart, a start in epoch seconds; a wrong one differs in each form
  local id wrong; id="$(_shmutant_identity "$p")"
  # The last form is two readings, the clock less ps's etime, so a clock step between two of its
  # identities would decide the checks below. It is checked on every host, against a clock and an
  # etime both stubbed and moved on together; where it is this host's own form, that is all.
  ( SHMUTANT_PROC=0; SHMUTANT_PS_LSTART=0; printf '2000000000 2\n' > "$T/clock"
    _shmutant_now() { local n e; read -r n e < "$T/clock"; printf '%s' "$(( n * 1000000 ))"; }
    command() { local n e; case "$*" in "-p ps -o etime= -p $p") read -r n e < "$T/clock"; printf '00:%02d\n' "$e" ;; *) builtin command "$@" ;; esac; }
    eid="$(_shmutant_identity "$p")"
    eq "$eid" e1999999998 'an elapsed-time identity is the clock less the elapsed time'
    _shmutant_alive_since "$p" "$eid"; rc_is $? 0 'a process seen a moment ago with this elapsed-time identity is the same process'
    printf '2000000001 3\n' > "$T/clock"
    _shmutant_alive_since "$p" "$eid"; rc_is $? 0 'the elapsed-time identity is stable while the process lives'
    _shmutant_alive_since "$p" "e$(( ${eid#e} - 100 ))"; rc_is $? 1 'a pid recorded with another elapsed-time start is a reused pid'
    _shmutant_kill_tree TERM 2147483000 "$p:e$(( ${eid#e} - 100 ))"; sleep 0.2
    kill -0 "$p" 2>/dev/null; rc_is $? 0 'a retained pid that fails the elapsed-time identity check is not signalled'
    exit "$_failed" ) || _failed=1
  case "$id" in
    e*) kill "$p" 2>/dev/null; wait "$p" 2>/dev/null; return ;;
    ''|*[!0-9]*)
      [ -n "$id" ] || fail_ 'no identity for a live process'
      eq "$id" "$(ps -o lstart= -p "$p" | awk 'NF { $1 = $1; print; exit }')" 'a non-numeric identity is the start time ps recorded, normalised'
      wrong="not-$id" ;;
    *)
      [ "${SHMUTANT_PROC:-0}" = 1 ] || [ "$id" -le "$(( $(_shmutant_now) / 1000000 ))" ] || fail_ 'a start time in the future'
      wrong="$(( id - 100 ))" ;;
  esac
  _shmutant_alive_since "$p" "$id"; rc_is $? 0 'a process seen a moment ago with this identity is the same process'
  sleep 1.1
  _shmutant_alive_since "$p" "$id"; rc_is $? 0 'the identity is stable while the process lives'
  _shmutant_alive_since "$p" "$wrong"; rc_is $? 1 'a pid recorded with another start is a reused pid'
  _shmutant_kill_tree TERM 2147483000 "$p:$wrong"; sleep 0.2
  kill -0 "$p" 2>/dev/null; rc_is $? 0 'a retained pid that fails the identity check is not signalled'
  kill "$p" 2>/dev/null; wait "$p" 2>/dev/null
}

t_pool_survives_nounset() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  ( set -u; unset SHMUTANT_TIMEOUT SHMUTANT_RED_STATUS SHMUTANT_JOBS SHMUTANT_STREAM SHMUTANT_KEEP SHMUTANT_BASELINE SHMUTANT_RED_PREFIX
    shmutant_pool lbl "$T/wd" toy_prepare toy_run > /dev/null 2> "$T/err" ); rc_is $? 0 'a caller with set -u and no settings gets the defaults, not an unbound-variable abort'
  hasnt "$(cat "$T/err")" 'unbound' 'no unbound variable diagnostic'
}

t_pool_refuses_hard_linked_target() {
  mk_toy "$T/toy"; TOY="$T/toy"
  linking_prepare() { shmutant_copy_tree "$TOY" "$1" && ln "$1/lib.sh" "$1/alias.sh"; }
  shmutant_reset; shmutant_target lib.sh; shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  pool lbl "$T/wd" linking_prepare toy_run
  rc_is "$RC" 2 'a target with a second hard link is refused before any run'
  # the row-specific check, ahead of the whole-tree scan that would also refuse this tree
  has "$ERR" "row 'a' targets lib.sh, which has more than one hard link" 'says why, naming the row'
}

t_pool_recreates_worker_dirs() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  mkdir -p "$T/wd/mut-0/tree/stale" "$T/wd/base-0"; printf 'shmutant workdir\n' > "$T/wd/.shmutant"
  : > "$T/wd/mut-0/timeout"; : > "$T/wd/base-0/timeout"
  pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 0 'a stale timeout marker from an earlier pool does not poison the verdict'
  eq "$(verdict_of a)" killed 'killed, not timeout'
  eq "$(field baseline 5)" green 'baseline green, not timeout'
  [ -e "$T/wd/mut-0/tree/stale" ] && fail_ 'stale clone content survived into the new run'
  # a row skipped because its baseline is red still gets a fresh directory
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  mkdir -p "$T/wd2/mut-0/tree"; printf 'old\n' > "$T/wd2/mut-0/output"; printf 'shmutant workdir\n' > "$T/wd2/.shmutant"
  red_run() { echo "FAIL: add-works: always"; return 1; }
  pool lbl "$T/wd2" toy_prepare red_run
  eq "$(verdict_of a)" baseline 'the row is baseline-skipped'
  [ -e "$T/wd2/mut-0/output" ] && fail_ 'an earlier pool'"'"'s output survived under a baseline-skipped row'
  [ -e "$T/wd2/mut-0/tree" ] && fail_ 'an earlier pool'"'"'s tree survived under a baseline-skipped row'
}

# shellcheck disable=SC2034
t_collect_fails_closed() {
  declare -gA SHMUTANT_DIR_IDS=() SHMUTANT_VERDICT_W=() SHMUTANT_VERDICT_R=() SHMUTANT_RES_VERDICT=() SHMUTANT_RES_US=() SHMUTANT_RES_STATUS=()
  SHMUTANT_CLEANUP_FAILED=0
  mkdir -p "$T/d"; SHMUTANT_DIR_IDS[d]="$(_shmutant_dir_id "$T/d")"
  # no channel at all
  _shmutant_collect "$T/d" d 0
  eq "$SHMUTANT_V_VERDICT" lost 'no channel reads as lost'
  # a channel with nothing on it
  _shmutant_open_channel "$T" d || fail_ 'fixture: cannot open a channel'
  _shmutant_collect "$T/d" d 0
  eq "$SHMUTANT_V_VERDICT" lost 'an empty channel reads as lost'
  # a good verdict, but the worker did not exit 0
  _shmutant_open_channel "$T" d; printf 'verdict killed 1 1\n' >&"${SHMUTANT_VERDICT_W[d]}"
  _shmutant_collect "$T/d" d 137
  eq "$SHMUTANT_V_VERDICT" lost 'a verdict from a worker that was killed reads as lost'
  # a planted file at the old name changes nothing
  printf 'killed\n1\n1\n' > "$T/d/verdict"
  _shmutant_open_channel "$T" d
  _shmutant_collect "$T/d" d 0
  eq "$SHMUTANT_V_VERDICT" lost 'a verdict file planted in the directory is not read'
  _shmutant_open_channel "$T" d; printf 'verdict  5 0\n' >&"${SHMUTANT_VERDICT_W[d]}"
  _shmutant_collect "$T/d" d 0
  eq "$SHMUTANT_V_VERDICT" lost 'a blank verdict word reads as lost'
  # the last verdict line wins, a damaged duration reads as zero, group lines are ignored
  _shmutant_open_channel "$T" d; printf 'group 1 2 3\nverdict survived 5 0\nverdict killed abc 1\n' >&"${SHMUTANT_VERDICT_W[d]}"
  _shmutant_collect "$T/d" d 0
  eq "$SHMUTANT_V_VERDICT" killed 'verdict word read'
  eq "$SHMUTANT_V_US" 0 'a damaged duration reads as zero'
  eq "$SHMUTANT_V_STATUS" 1 'status read'
  eq "$SHMUTANT_CLEANUP_FAILED" 0 'a clean directory is not a cleanup failure'
  # #86: a worker whose freeze gave up on a read and could not record it says so on the channel: a
  # harness error, and the row is unsettled, whatever verdict follows it
  _shmutant_open_channel "$T" d; printf 'unrecorded\nverdict killed 5 1\n' >&"${SHMUTANT_VERDICT_W[d]}"
  _shmutant_collect "$T/d" d 0 2> "$T/collect-err"
  eq "$SHMUTANT_CLEANUP_FAILED" 1 'a run whose freeze could not record that it is unsettled is a harness error'
  has "$(cat "$T/collect-err" 2>/dev/null)" 'could not record that it is unsettled' 'says why'
  eq "$SHMUTANT_V_VERDICT ${SHMUTANT_RES_VERDICT[d]}" 'unsettled unsettled' 'and its row is scored unsettled, not by the verdict that followed'
  SHMUTANT_CLEANUP_FAILED=0
  # ...but a run with no verdict at all is lost, as any other is
  _shmutant_open_channel "$T" d; printf 'unrecorded\n' >&"${SHMUTANT_VERDICT_W[d]}"
  _shmutant_collect "$T/d" d 0 2> /dev/null
  eq "$SHMUTANT_V_VERDICT" lost 'a run that sent no verdict is lost, unrecorded or not'
  SHMUTANT_CLEANUP_FAILED=0
  # #95, the residual the guide states: a give-up whose record and whose word to the pool both fail,
  # delivering nothing, reaches the collector as nothing, and a whole verdict the worker then writes on
  # its channel is accepted. Both fail here on a descriptor closed in the give-up's own shell: the
  # runner's, and the worker's channel, which the worker itself still holds open.
  local w uc
  _shmutant_open_channel "$T" d
  rm -f "$T/said"
  ( w="${SHMUTANT_VERDICT_W[d]}"; exec {sf}>| "$T/said" {uc}> /dev/null || exit 9; exec {uc}>&- {w}>&-
    SHMUTANT_PS_UNSETTLES="$sf"; SHMUTANT_UNSETTLED_FD="$uc"; SHMUTANT_VERDICT_FD="$w"
    _shmutant_ps_gave_up 7 ) > /dev/null 2>&1
  has "$(cat "$T/said" 2>/dev/null)" 'nor could its pool be told' 'a give-up that could tell neither its runner nor its pool says so'
  printf 'verdict killed 5 1\n' >&"${SHMUTANT_VERDICT_W[d]}"
  w="${SHMUTANT_VERDICT_W[d]}"; exec {w}>&-; unset 'SHMUTANT_VERDICT_W[d]'
  _shmutant_collect "$T/d" d 0 2> /dev/null
  eq "$SHMUTANT_V_VERDICT $SHMUTANT_CLEANUP_FAILED" 'killed 0' 'a give-up told to nobody leaves the verdict that follows it accepted (the stated residual)'
  SHMUTANT_CLEANUP_FAILED=0
  # a replaced directory is a harness error
  SHMUTANT_DIR_IDS[d]=999999999
  _shmutant_open_channel "$T" d
  _shmutant_collect "$T/d" d 0 2>/dev/null
  eq "$SHMUTANT_CLEANUP_FAILED" 1 'a directory that is no longer the one the pool made is a cleanup failure'
  has "$(_shmutant_detail lost '' '' '')" 'NO verdict' 'lost has a human sentence'
}

# --- units: the pool's mechanics ------------------------------------------------------------------------

t_pool_passes_select_to_run() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  shmutant_mut 'b' '-eq 0' '-ne 0' 'even-works' 'even-works'
  spy_run() { printf '%s|%s\n' "$2" "${SHMUTANT_SELECT:-unset}" >> "$T/seen"; bash "$1/test.sh"; }
  SHMUTANT_BASELINE=0 pool lbl "$T/wd" toy_prepare spy_run
  rc_is "$RC" 0 'both killed'
  eq "$(sort "$T/seen" | tr '\n' ' ')" 'add-works|add-works even-works|even-works ' 'run got the select as $2 and as SHMUTANT_SELECT'
}

t_pool_prepares_once_and_clones_per_row() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  shmutant_mut 'b' '-eq 0' '-ne 0' 'even-works'
  counting_prepare() { printf 'x\n' >> "$T/prepared"; shmutant_copy_tree "$TOY" "$1"; }
  spy_run() { cp "$1/lib.sh" "$T/seen-$2"; bash "$1/test.sh"; }
  pool lbl "$T/wd" counting_prepare spy_run
  rc_is "$RC" 0 'both killed'
  eq "$(wc -l < "$T/prepared" | tr -d ' ')" 1 'prepare ran exactly once'
  has "$(cat "$T/seen-add-works")" '$1 - $2' 'row a saw its own defect'
  hasnt "$(cat "$T/seen-add-works")" '-ne 0' 'row a did not see row b'
  has "$(cat "$T/seen-even-works")" '-ne 0' 'row b saw its own defect'
  hasnt "$(cat "$T/seen-even-works")" '$1 - $2' 'row b did not see row a'
  eq "$(cat "$T/toy/lib.sh" | grep -c -- '-ne 0')" 0 'the source tree was never mutated'
  [ -e "$T/wd/mut-0/tree" ] && fail_ 'the clone was not removed after its run'
  [ -e "$T/wd/pristine" ] && fail_ 'the pristine tree was not removed'
  [ -f "$T/wd/mut-0/output" ] || fail_ 'the run output was not kept'
}

t_pool_runs_prepare_in_its_own_shell() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  exporting_prepare() { export TOY_MARK=set-by-prepare; shmutant_copy_tree "$TOY" "$1"; }
  marked_run() { [ "${TOY_MARK:-}" = set-by-prepare ] || exit 3; bash "$1/test.sh"; }
  unset TOY_MARK
  pool lbl "$T/wd" exporting_prepare marked_run
  rc_is "$RC" 0 'state prepare establishes in the pool shell reaches run'
  eq "$(verdict_of a)" killed 'killed, not aborted'
  unset TOY_MARK
}

t_pool_aborts_running_workers_when_a_dir_cannot_be_recreated() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  shmutant_mut 'b' '$1 + $2' '$1 * $2' 'add-works'
  # The worker's command writes its own pid once it runs. An observer of this shell's records it and
  # only then marks the run started, so the abort held for that mark meets a worker already recorded,
  # and the last check of this case waits on the record.
  hanging_run() { bash -c 'echo "$$" > "$1/hanging.pid"; sleep 30; touch "$1/finished"' _ "$T"; }
  make_unremovable "$T/wd/mut-1/held" || { echo "note: $_unit: no way to make a directory unremovable here; skipped"; return; }
  printf 'shmutant workdir\n' > "$T/wd/.shmutant"
  # The startup failure on mut-1 is held until mut-0 is RUNNING its callback: the abort must
  # then end a live worker and remove a clone that exists, which is what the assertions below
  # observe (a worker still fingerprinting pristine when aborted has neither).
  eval "$(declare -f _shmutant_fresh_dir | sed '1s/_shmutant_fresh_dir/_shmutant_fresh_dir_real/')"
  # Held up to thirty seconds, which is what the first case's observer may take to record the worker
  # before it marks the run started.
  _shmutant_fresh_dir() { local i=0; case "$1" in */mut-1) until [ -e "$T/${WAIT_FOR:-started}" ] || [ "$i" -ge 300 ]; do i=$((i + 1)); sleep 0.1; done ;; esac; _shmutant_fresh_dir_real "$@"; }
  ( note_written "$T/hanging.id" "$T/hanging.pid" && : > "$T/started" ) & local observer=$!
  WAIT_FOR=started SHMUTANT_JOBS=2 SHMUTANT_BASELINE=0 SHMUTANT_TIMEOUT=0 pool lbl "$T/wd" toy_prepare hanging_run
  wait "$observer" 2>/dev/null
  unmake_unremovable "$T/wd/mut-1/held"
  [ -e "$T/started" ] || fail_ 'fixture: the running worker never started its callback before the abort'
  rc_is "$RC" 2 'the harness error is reported'
  # timed by nothing: a pool that waited on the worker returns only once the worker has ended, and
  # the worker's last act is the marker
  [ -e "$T/finished" ] && fail_ 'the pool waited on the unbounded worker instead of ending it'
  [ -e "$T/wd/mut-0/tree" ] && fail_ 'the ended worker'"'"'s clone was left behind'
  run_gone "$T/hanging.id" 'the running worker, after the abort'
  [ -e "$T/finished" ] && fail_ 'the running worker survived the abort'
  # with a TERM-ignoring escaped descendant, the abort must not return before it is gone. The run
  # marks itself started only once that descendant is recorded and has said its TERM trap is set,
  # so the abort meets one that TERM cannot end, and the check after it has a process to look for
  stubborn_hanging_run() { set -m; bash -c 'trap "" TERM; : > "$1/ignoring2"; sleep 30; touch "$1/finished2"' _ "$T" & note_started "$T/finished2.id"; wait_for "$T/ignoring2" && : > "$T/started2"; wait; }
  make_unremovable "$T/wd2/mut-1/held" || { eval "$(declare -f _shmutant_fresh_dir_real | sed '1s/_shmutant_fresh_dir_real/_shmutant_fresh_dir/')"; unset -f _shmutant_fresh_dir_real; return; }
  printf 'shmutant workdir\n' > "$T/wd2/.shmutant"
  WAIT_FOR=started2 SHMUTANT_JOBS=2 SHMUTANT_BASELINE=0 SHMUTANT_TIMEOUT=0 pool lbl "$T/wd2" toy_prepare stubborn_hanging_run
  unmake_unremovable "$T/wd2/mut-1/held"
  eval "$(declare -f _shmutant_fresh_dir_real | sed '1s/_shmutant_fresh_dir_real/_shmutant_fresh_dir/')"; unset -f _shmutant_fresh_dir_real
  rc_is "$RC" 2 'harness error'
  [ -e "$T/ignoring2" ] || fail_ 'fixture: the stubborn descendant never set its TERM trap, so the abort met none'
  local alive; alive="$(left_running "$T/finished2.id")" || fail_ 'fixture: the stubborn run never recorded its descendant'
  [ -z "$alive" ] || fail_ 'the abort returned while a TERM-ignoring descendant was still alive'
}

t_run_hangup_stays_in_the_run_group() {
  # #80: a run executes in a process group of its own, and a hang-up taken inside it stays there.
  # bash sends SIGHUP to the process group it has recorded for the jobs of a command or process
  # substitution when that substitution is hung up, and the wrapper reads its own group so that the
  # one recorded is the run's. Witnessed for both forms by a callback whose substitution holds a job:
  # sent one SIGHUP, the row is scored aborted (129), and neither this shell (the pool's caller) nor a
  # process in its group is hung up. The substitution writes its pid only once its job is started, so
  # the signal never arrives before there is a job to forward it for.
  mk_toy "$T/toy"; TOY="$T/toy"
  local sib sibid form h hup=""
  # A pool's shell is hung up here only when the wrapper leaks, which a mutation row does on
  # purpose: the suite's own diagnostics directory gets no snapshot of that.
  local SUITE_DIAG_DIR=""
  trap 'hup=1' HUP
  sleep 60 > /dev/null 2>&1 & sib=$!
  sibid="$(_shmutant_identity "$sib" 2>/dev/null)"
  command_sub_run() { local o; o="$(sleep 30 & echo "$BASHPID" > "$T/sub.pid.part" && mv -f -- "$T/sub.pid.part" "$T/sub.pid"; wait)"; }
  process_sub_run() { cat < <(sleep 30 & echo "$BASHPID" > "$T/sub.pid.part" && mv -f -- "$T/sub.pid.part" "$T/sub.pid"; wait); }
  for form in command process; do
    rm -f "$T/sub.pid" "$T/sub.pid.part"; hup=""
    shmutant_reset; shmutant_target lib.sh
    shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
    ( wait_for "$T/sub.pid" && kill -HUP "$(cat "$T/sub.pid")" ) & h=$!
    SHMUTANT_JOBS=1 SHMUTANT_BASELINE=0 pool lbl "$T/wd-$form" toy_prepare "${form}_sub_run"
    wait "$h" || fail_ "fixture ($form substitution): the substitution never started, or could not be signalled"
    rc_is "$RC" 1 "($form substitution) the pool returns its own status, not a signal's"
    eq "$(verdict_of a)" aborted "($form substitution) the hung-up run is scored as aborted"
    has "$(row_detail a)" 'exited 129, ' "($form substitution) with the status of a hang-up"
    [ -z "$hup" ] || fail_ "($form substitution) the hang-up reached the shell that called the pool"
    wait_gone "$sib" "$sibid" 1 && fail_ "($form substitution) the hang-up reached a process in the caller's group"
  done
  trap - HUP
  # Through its job, which bash signals only while it has not reaped it: the sleep may have been
  # hung up above, and its number given to another process since.
  _shmutant_ps_end "$sib"; wait "$sib" 2>/dev/null
}

t_pool_refuses_unremovable_pristine() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  make_unremovable "$T/wd/pristine/held" || { echo "note: $_unit: no way to make a directory unremovable here; skipped"; return; }
  printf 'shmutant workdir\n' > "$T/wd/.shmutant"
  pool lbl "$T/wd" toy_prepare toy_run
  unmake_unremovable "$T/wd/pristine/held"
  rc_is "$RC" 2 'a pristine directory that cannot be recreated aborts the pool'
  has "$ERR" 'cannot recreate' 'says why'
}

t_pool_prepare_capture_never_follows_a_link() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  printf 'precious\n' > "$T/victim"; mkdir -p "$T/wd"; ln -s "$T/victim" "$T/wd/prepare.out"
  pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 0 'killed'
  eq "$(cat "$T/victim")" precious 'a symlink at the old capture name is never written through'
}

t_pool_reads_the_table_prepare_declared() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  declaring_prepare() { toy_prepare "$1"; shmutant_mut 'b' '$1 + $2' '$2 + $1' 'add-works'; }
  SHMUTANT_BASELINE=0 pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 0 'baseline'
  SHMUTANT_BASELINE=0 pool lbl "$T/wd" declaring_prepare toy_run
  rc_is "$RC" 1 'a row prepare declared is run, and here survives'
  eq "$(verdict_of b)" survived 'the row declared by prepare has its verdict'
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  newline_root_prepare() { toy_prepare "$1"; mkdir -p "$1/r
"; printf '%s\n' "$1/r
"; }
  SHMUTANT_BASELINE=0 pool lbl "$T/wdnl" newline_root_prepare toy_run
  rc_is "$RC" 2 'a prepare root whose name ends in a newline is refused, not trimmed to the sibling'
  has "$ERR" 'contains a newline' 'says why'
  # the ordinary line terminator, as echo prints it, is not part of the name
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  echo_root_prepare() { mkdir -p "$1/sub" && cp -R "$TOY/." "$1/sub" && echo "$1/sub"; }
  SHMUTANT_BASELINE=0 pool lbl "$T/wdecho" echo_root_prepare toy_run
  rc_is "$RC" 0 'a root printed with echo (a trailing newline) is accepted'
  eq "$(verdict_of a)" killed 'and the rows run under it'
  refusing_prepare() { toy_prepare "$1"; shmutant_mut 'c' '' 'x' 'add-works' 2>/dev/null; true; }
  SHMUTANT_BASELINE=0 pool lbl "$T/wd" refusing_prepare toy_run
  rc_is "$RC" 2 'a declaration refused inside prepare is the same harness error as one refused before it'
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  unsetting_prepare() { toy_prepare "$1"; unset -f gone_run; }
  gone_run() { bash "$1/test.sh"; }
  SHMUTANT_BASELINE=0 pool lbl "$T/wd" unsetting_prepare gone_run
  rc_is "$RC" 2 'a run callback prepare took away is a harness error, not an aborted row'
  has "$ERR" 'not found after prepare' 'says so'
  # errexit is not leaked into a run callback by a caller that has it on. In a fresh process:
  # this suite runs each unit where bash ignores errexit.
  bash -c '. "$1"; set -e; T="$2"; TOY="$T/toy"
    toy_prepare() { shmutant_copy_tree "$TOY" "$1"; }
    counting_run() { false; bash "$1/test.sh"; }
    shmutant_reset; shmutant_target lib.sh; shmutant_mut "a" "\$1 + \$2" "\$1 - \$2" add-works
    SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd5" toy_prepare counting_run > "$T/out" 2>&1; echo "rc=$?" >> "$T/out"
    if shopt -q inherit_errexit; then echo "inherit_errexit=on"; else echo "inherit_errexit=off"; fi >> "$T/out"' _ "$SHMUTANT" "$T"
  has "$(cat "$T/out")" 'killed' 'a run callback owns its own errexit: the caller'"'"'s set -e did not end it at its first false'
  has "$(cat "$T/out")" 'rc=0' 'and the caller shell survived a pool status under set -e'
  # leaving posix mode, which the shadow check enters, leaves inherit_errexit on under errexit
  has "$(cat "$T/out")" 'inherit_errexit=off' 'and its inherit_errexit is as it left it: the options the shadow check reset were put back'
  # a harness error from the row pool (a worker directory that cannot be recreated) under the
  # caller's set -e still passes through the pool's own cleanup: the prepared tree is gone
  mkdir -p "$T/wd7"; printf 'shmutant workdir\n' > "$T/wd7/.shmutant"
  if make_unremovable "$T/wd7/mut-0/held"; then
    bash -c '. "$1"; set -e; T="$2"; TOY="$T/toy"
      toy_prepare() { shmutant_copy_tree "$TOY" "$1"; }
      toy_run() { bash "$1/test.sh"; }
      shmutant_reset; shmutant_target lib.sh; shmutant_mut "a" "\$1 + \$2" "\$1 - \$2" add-works
      SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd7" toy_prepare toy_run > "$T/out3" 2>&1; echo "after=$?" >> "$T/out3"' _ "$SHMUTANT" "$T"
    unmake_unremovable "$T/wd7/mut-0/held"
    [ -e "$T/wd7/pristine" ] && fail_ 'a row pool that could not start its workers, under the caller'"'"'s set -e, ended the caller before the prepared tree was removed'
  else
    echo "note: $_unit: no way to make a directory unremovable here; the errexit cleanup case was skipped"
  fi
}

t_pool_prepare_keeps_its_own_errexit() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  cat > "$T/toy/plan.sh" <<'EOF'
prepare() { set -e; false; shmutant_copy_tree "$SHMUTANT_PLAN_DIR" "$1"; }
run() { bash "$1/test.sh"; }
shmutant_target lib.sh
shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
EOF
  mkdir -p "$T/tmpd"
  TMPDIR="$T/tmpd" bash "$SHMUTANT" run "$T/toy/plan.sh" > /dev/null 2> "$T/e"; rc_is $? 2 'a prepare whose own set -e fires ends the run as a harness error, not a pass over a partial tree'
  has "$(cat "$T/e")" 'before the pool completed' 'says so'
  eq "$(n_found "$T/tmpd" -mindepth 1)" 0 'and the automatic workdir was still removed'
  lax_prepare() { set -e; shmutant_copy_tree "$TOY" "$1"; }
  case "$-" in *e*) fail_ 'precondition: errexit already on' ;; esac
  shmutant_pool lbl "$T/wd3" lax_prepare toy_run > /dev/null 2>&1; rc_is $? 0 'killed'
  case "$-" in *e*) fail_ 'the errexit prepare turned on leaked into the caller' ;; esac
  # and on a pool that stops right after prepare (a root outside the workdir)
  escaping_lax_prepare() { set -e; shmutant_copy_tree "$TOY" "$1"; printf '%s\n' "$T"; }
  shmutant_pool lbl "$T/wd4" escaping_lax_prepare toy_run > /dev/null 2>&1; rc_is $? 2 'refused'
  case "$-" in *e*) fail_ 'the errexit prepare turned on leaked into the caller through an early return' ;; esac
}

t_pool_clone_keeps_metadata() {
  mk_toy "$T/toy"; TOY="$T/toy"; chmod 555 "$T/toy/lib.sh"
  touch -t 200001010000 "$T/toy/lib.sh" "$T/toy/test.sh"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  SHMUTANT_KEEP=1 SHMUTANT_BASELINE=0 pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 0 'a read-only target is still mutated and killed'
  eq "$(ls -l "$T/wd/pristine/lib.sh" | cut -c1-10)" '-r-xr-xr-x' 'copy_tree kept the mode'
  eq "$(ls -l "$T/wd/mut-0/tree/lib.sh" | cut -c1-10)" '-r-xr-xr-x' 'the clone kept the mode through the rewrite'
  # Timestamps are what -p alone adds over the mode bits cp copies anyway.
  [ "$T/wd/pristine/test.sh" -nt "$T/toy/test.sh" ] && fail_ 'copy_tree did not keep the timestamp'
  [ "$T/wd/mut-0/tree/test.sh" -nt "$T/toy/test.sh" ] && fail_ 'the clone did not keep the timestamp'
  mkdir -p "$T/root"; printf 'r\n' > "$T/root/f"; chmod 700 "$T/root"; touch -t 200001010000 "$T/root"
  shmutant_copy_tree "$T/root" "$T/root-copy"; rc_is $? 0 'copies'
  eq "$(ls -ld "$T/root-copy" | cut -c1-10)" 'drwx------' 'the destination root carries the source root mode'
  [ "$T/root-copy" -nt "$T/root" ] && fail_ 'the destination root did not keep the source root timestamp'
  chmod 755 "$T/root" "$T/root-copy"
  local rootowned
  for rootowned in /var/empty /etc/skel /usr/share/base-files /etc/cron.d; do
    [ -d "$rootowned" ] && [ "$(ls -ld "$rootowned" | awk '{ print $3 }')" != "$(id -un)" ] && break
    rootowned=""
  done
  if [ -n "$rootowned" ] && [ "$(id -u)" -ne 0 ]; then
    shmutant_copy_tree "$rootowned" "$T/owned-copy" 2>"$T/e"; rc_is $? 1 'a root whose owner cannot be reproduced is a copy failure, not a silent success'
    has "$(cat "$T/e")" 'could not reproduce' 'says why'
  else
    echo "note: $_unit: no directory owned by another user was available, or running as root; the ownership-failure path was not exercised"
  fi
  chmod 755 "$T/toy/lib.sh"
}

t_pool_reports_a_clone_it_could_not_remove() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  # the callback leaves something in its clone that nobody can delete, then fails its witness; it
  # runs in a worker's shell, so how it did that comes back in a file for the undo below
  pinning_run() { if make_unremovable "$1/pinned"; then printf '%s\n' "$UNREMOVABLE_HOW" > "$T/how"; else printf 'unavailable\n' > "$T/skip"; fi; bash "$1/test.sh"; }
  SHMUTANT_BASELINE=0 pool lbl "$T/wd" toy_prepare pinning_run
  if [ -e "$T/skip" ]; then echo "note: $_unit: no way to make a directory unremovable here; skipped"; return; fi
  UNREMOVABLE_HOW="$(cat "$T/how" 2>/dev/null)" unmake_unremovable "$T/wd/mut-0/tree/pinned"
  rc_is "$RC" 2 'a clone that could not be removed is a harness error, not a pass'
  has "$ERR" 'was not removed' 'names the clone'
  has "$ERR" 'as promised' 'and says the run is unclean'
}

t_pool_refuses_a_worker_dir_under_a_swapped_workdir() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  shmutant_mut 'b' '$1 + $2' '$1 * $2' 'add-works'
  # the first run moves the whole workdir away and leaves a symlink to a caller tree in its
  # place: the second worker's directory, not yet created, must not be made through the link
  mkdir -p "$T/elsewhere"
  swapping_run() { mv "$T/wd" "$T/moved"; ln -s "$T/elsewhere" "$T/wd"; bash "$1/test.sh"; }
  SHMUTANT_JOBS=1 SHMUTANT_BASELINE=0 pool lbl "$T/wd" toy_prepare swapping_run
  rc_is "$RC" 2 'a workdir replaced by a symlink is a harness error'
  [ -e "$T/elsewhere/mut-1" ] && fail_ 'a worker directory was created through the symlink'
  rm -f "$T/wd"; mv "$T/moved" "$T/wd" 2>/dev/null
  # the swap two levels up: the workdir's own parent becomes a symlink to a tree holding a
  # directory of the workdir's name, whose mut-1 is the caller's
  mkdir -p "$T/nest/wd" "$T/other/wd/mut-1"; printf 'theirs\n' > "$T/other/wd/mut-1/keep"
  swapping_up_run() { mv "$T/nest" "$T/nest.moved"; ln -s "$T/other" "$T/nest"; bash "$1/test.sh"; }
  SHMUTANT_JOBS=1 SHMUTANT_BASELINE=0 pool lbl "$T/nest/wd" toy_prepare swapping_up_run
  rc_is "$RC" 2 'a swap above the workdir'"'"'s parent is a harness error'
  [ -f "$T/other/wd/mut-1/keep" ] || fail_ 'the caller'"'"'s mut-1 behind an ancestor swap was removed'
  rm -f "$T/nest"; mv "$T/nest.moved" "$T/nest" 2>/dev/null
  # the removal helper's own guards, which every removal site relies on: the parent is checked
  # before a path that is not there (a caller about to create it would create it through the
  # link), and the whole ancestry must still resolve to the physical parent given
  mkdir -p "$T/elsewhere2"; ln -s "$T/elsewhere2" "$T/plink"
  _shmutant_remove "$T/plink/gone" 2>/dev/null; rc_is $? 1 'a path that is not there is still refused when its parent is a symlink'
  mkdir -p "$T/real/p"; printf 'keep\n' > "$T/real/p/f"; ln -s "$T/real" "$T/rlink"
  _shmutant_remove "$T/rlink/p/f" "$T/not-the-parent" 2>/dev/null; rc_is $? 1 'a path whose ancestry no longer resolves to the physical parent given is refused'
  [ -f "$T/real/p/f" ] || fail_ 'the file behind the swapped ancestry was removed'
}

t_pool_refuses_unremovable_worker_dir() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  mkdir -p "$T/wd/mut-0"; printf 'killed\n1\n1\n' > "$T/wd/mut-0/verdict"; printf 'shmutant workdir\n' > "$T/wd/.shmutant"
  make_unremovable "$T/wd/mut-0/held" || { echo "note: $_unit: no way to make a directory unremovable here; skipped"; return; }
  # with a long caller job of its own, so a bare wait in the failure path would block on it: timed
  # by nothing, such a wait returns only once the job has ended, so the job must still be running
  sleep 30 & local job=$!
  SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd" toy_prepare toy_run > "$T/o" 2> "$T/err"; RC=$?
  OUT="$(cat "$T/o")"; ERR="$(cat "$T/err")"
  unmake_unremovable "$T/wd/mut-0/held"
  kill -0 "$job" 2>/dev/null || fail_ 'the failure path waited on the caller'"'"'s own background job'
  kill "$job" 2>/dev/null; wait "$job" 2>/dev/null
  rc_is "$RC" 2 'a worker directory that cannot be recreated aborts the pool'
  has "$ERR" 'cannot recreate' 'says why'
  hasnt "$OUT" $'\trow\tkilled' 'the stale killed verdict was not reported'
}

t_pool_root_may_be_a_subdirectory() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  nested_prepare() { shmutant_copy_tree "$TOY" "$1/repo/src" && printf '%s' "$1/repo/src"; }
  pool lbl "$T/wd" nested_prepare toy_run
  rc_is "$RC" 0 'a nested root is mutated and run in the clone'
  eq "$(verdict_of a)" killed 'killed through the nested root'
}

t_pool_keep_retains_clones() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  SHMUTANT_KEEP=1 SHMUTANT_BASELINE=0 pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 0 'killed'
  [ -f "$T/wd/mut-0/tree/lib.sh" ] || fail_ 'SHMUTANT_KEEP=1 did not keep the clone'
  has "$(cat "$T/wd/mut-0/tree/lib.sh")" '$1 - $2' 'the kept clone carries the defect'
  [ -d "$T/wd/pristine" ] || fail_ 'SHMUTANT_KEEP=1 did not keep the pristine tree'
}

t_pool_honours_jobs() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  shmutant_mut 'b' '$1 + $2' '$1 * $2' 'add-works'
  shmutant_mut 'c' '$1 + $2' '$1 / $2' 'add-works'
  rm -f "$T/trace"
  # A one-second window so both workers reach `start` before either reaches `end` if they run
  # at once; counting the starts before the first end is deterministic where trace order is not.
  trace_run() { echo start >> "$T/trace"; sleep 1; echo end >> "$T/trace"; bash "$1/test.sh"; }
  SHMUTANT_JOBS=1 SHMUTANT_BASELINE=0 pool lbl "$T/wd" toy_prepare trace_run
  rc_is "$RC" 0 'all killed'
  eq "$(field summary 7)" 1 'summary reports jobs=1'
  eq "$(awk '/^end/{print c; exit} /^start/{c++}' "$T/trace")" 1 'with one job only one run has started before the first ends'
  SHMUTANT_JOBS=50 SHMUTANT_BASELINE=0 pool lbl "$T/wd2" toy_prepare toy_run 3
  eq "$(field summary 7)" 3 'the cap bounds SHMUTANT_JOBS'
  eq "$(_shmutant_jobs 4 | tr -d ' ')" "$(_shmutant_jobs 4)" 'jobs is a bare number'
}

t_pool_skips_baseline_on_request() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  counting_run() { printf 'x\n' >> "$T/runs"; bash "$1/test.sh"; }
  SHMUTANT_BASELINE=0 pool lbl "$T/wd" toy_prepare counting_run
  rc_is "$RC" 0 'killed'
  eq "$(field baseline 3)" '' 'no baseline record'
  eq "$(wc -l < "$T/runs" | tr -d ' ')" 1 'the run happened once: no uninjected pass'
}

t_pool_red_prefix_and_status_are_configurable() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  tap_run() { local out; out="$(bash "$1/test.sh")"; case "$out" in *FAIL:*) echo "not ok 1 add-works"; exit 3 ;; *) echo "ok 1 add-works"; exit 0 ;; esac; }
  SHMUTANT_RED_PREFIX='not ok ' SHMUTANT_RED_STATUS=3 pool lbl "$T/wd" toy_prepare tap_run
  rc_is "$RC" 0 'a TAP-shaped suite is scored through its own prefix and status'
  eq "$(verdict_of a)" killed 'killed'
  pool lbl "$T/wd2" toy_prepare tap_run
  eq "$(verdict_of a)" aborted 'with the defaults, exit 3 is an abort'
}

t_pool_does_not_reap_callers_jobs() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  shmutant_mut 'b' '$1 + $2' '$1 * $2' 'add-works'
  shmutant_mut 'c' '$1 + $2' '$1 / $2' 'add-works'
  trace_run() { echo start >> "$T/trace"; sleep 0.2; echo end >> "$T/trace"; bash "$1/test.sh"; }
  # The caller's jobs have finished before the pool starts, and their statuses are left unread:
  # wait_gone takes a zombie, or a process already reaped, as gone, and reaps nothing.
  local j
  for j in 1 2 3; do
    ( exit 7 ) &
    wait_gone "$!" '' 50 || fail_ "fixture: the caller's job $j never finished"
  done
  SHMUTANT_JOBS=1 SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd" toy_prepare trace_run > /dev/null 2>&1; rc_is $? 0 'killed'
  eq "$(tr '\n' ' ' < "$T/trace")" 'start end start end start end ' "the caller's finished jobs do not free a pool slot"
}

t_pool_runs_baseline_once_per_selector() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  shmutant_mut 'b' '$1 + $2' '$1 * $2' 'add-works'
  shmutant_mut 'c' '-eq 0' '-ne 0' 'even-works'
  counting_run() { printf '%s\n' "$2" >> "$T/runs"; bash "$1/test.sh"; }
  pool lbl "$T/wd" toy_prepare counting_run
  rc_is "$RC" 0 'all killed'
  eq "$(printf '%s\n' "$OUT" | grep -c $'\tbaseline\t')" 2 'one baseline record per distinct selector'
  eq "$(wc -l < "$T/runs" | tr -d ' ')" 5 'two baseline runs plus three rows'
}

# --- units: SHMUTANT_ONLY, the rows a pass runs ------------------------------------------------------

t_only_runs_the_named_rows_alone() {
  # Only the named rows are cloned and run, under their original indices, and only their
  # selectors get a baseline; the stream and the last line say how many of the declared rows ran,
  # and a pass whose named rows were all killed exits 3, never 0.
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  shmutant_mut 'ab' '$1 + $2' '$1 * $2' 'add-works'
  shmutant_mut 'c' '-eq 0' '-ne 0' 'even-works'
  counting_run() { printf '%s\n' "$2" >> "$T/runs"; bash "$1/test.sh"; }
  # A clone of an unnamed row left by an earlier pass in the same workdir is neither removed nor
  # read as this pass's.
  SHMUTANT_BASELINE=0 pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 0 'fixture: an earlier, unfiltered pass in the same workdir'
  printf 'old\n' > "$T/wd/mut-0/planted"; rm -rf "$T/wd/mut-1"
  SHMUTANT_KEEP=1 SHMUTANT_ONLY=c pool lbl "$T/wd" toy_prepare counting_run
  rc_is "$RC" 3 'a filtered pass whose named row was killed exits 3'
  eq "$(cat "$T/runs")" $'even-works\neven-works' "one baseline, for the named row's selector, and one row run"
  eq "$(printf '%s\n' "$OUT" | awk -F'\t' '$3 == "row" { print $5 }')" c 'a row record for the named row alone'
  eq "$(printf '%s\n' "$OUT" | head -n 1)" $'shmutant\t1\tfilter\tlbl\t1\t3' 'the filter record comes first: 1 of 3 rows'
  eq "$(field summary 5) $(field summary 6)" '1 1' 'the summary counts the selected row'
  has "$ERR" 'lbl: 1/1 mutation(s) killed on their own witness' 'the last line counts the selected row'
  has "$ERR" 'filtered: 1 of 3 declared row(s) ran' 'and says how many of the declared rows ran'
  [ -d "$T/wd/mut-2/tree" ] || fail_ 'the named row kept its own index: no mut-2'
  [ -e "$T/wd/mut-1" ] && fail_ 'an unnamed row was given a directory'
  eq "$(cat "$T/wd/mut-0/planted" 2>/dev/null)" old "an earlier pass's clone of an unnamed row is left as it was"
  # Whole names, case and all: 'a' is not 'ab' and 'A' is not 'a', nocasematch on or not.
  rm -f "$T/runs"
  shopt -s nocasematch
  SHMUTANT_ONLY=a pool lbl "$T/wd2" toy_prepare counting_run
  eq "$(printf '%s\n' "$OUT" | awk -F'\t' '$3 == "row" { print $5 }')" a "'a' selects a alone, not ab"
  SHMUTANT_ONLY=A pool lbl "$T/wd3" toy_prepare counting_run
  rc_is "$RC" 2 "'A' names no row, whatever nocasematch says"
  shopt -u nocasematch
  # Rows that are not adjacent, and every row named: still a filtered pass.
  SHMUTANT_ONLY=$'c\na' pool lbl "$T/wd4" toy_prepare toy_run
  rc_is "$RC" 3 'two rows, not adjacent'
  eq "$(printf '%s\n' "$OUT" | awk -F'\t' '$3 == "row" { print $5 }' | tr '\n' ' ')" 'a c ' 'run in declaration order, not the order named'
  SHMUTANT_ONLY=$'a\nab\nc' pool lbl "$T/wd5" toy_prepare toy_run
  rc_is "$RC" 3 'every row named is still a filtered pass, not the whole table'
  eq "$(field filter 5) $(field filter 6)" '3 3' 'and its filter record says 3 of 3'
}

t_only_scores_a_named_survivor() {
  # A named row that is not killed is 1, as in an unfiltered pass.
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  shmutant_mut 'survivor' '$1 + $2' '$2 + $1' 'add-works'
  SHMUTANT_ONLY=survivor pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 1 'a named survivor exits 1'
  eq "$(verdict_of survivor)" survived 'scored as it would be in the whole table'
}

t_only_keeps_the_unselected_reference_for_counts() {
  # With SHMUTANT_COUNTS=1 the unselected run is still made: every selection is compared with it.
  mk_counted_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'add subtracts' '$1 + $2' '$1 - $2' 'add-works'
  shmutant_mut 'even flips' '-eq 0' '-ne 0' 'even-works'
  SHMUTANT_COUNTS=1 SHMUTANT_ONLY='even flips' pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 3 'the named row is killed'
  eq "$(printf '%s\n' "$OUT" | awk -F'\t' '$3 == "baseline" { print "[" $4 "] " $5 }')" $'[] green\n[even-works] green' 'the unselected reference and the named selector, nothing else'
}

t_only_refuses_an_undeclared_name_before_prepare() {
  # A name the table does not hold, or one two rows share, is refused before prepare runs, and
  # every such name is reported.
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  shmutant_mut 'twin' '$1 + $2' '$1 * $2' 'add-works'
  shmutant_mut 'twin' '-eq 0' '-ne 0' 'even-works'
  marking_prepare() { : > "$T/prepared"; toy_prepare "$@"; }
  SHMUTANT_ONLY=$'nope\na\nalso nope' pool lbl "$T/wd" marking_prepare toy_run
  rc_is "$RC" 2 'an undeclared name is a harness error'
  has "$ERR" "SHMUTANT_ONLY names 'nope', which no row of the table declares" 'it is named'
  has "$ERR" "SHMUTANT_ONLY names 'also nope'" 'and so is every other'
  has "$ERR" '2 name(s) in SHMUTANT_ONLY refused' 'with the count'
  [ -e "$T/prepared" ] && fail_ 'prepare ran before an undeclared name was refused'
  [ -e "$T/wd/pristine" ] && fail_ 'a pristine tree was made before an undeclared name was refused'
  SHMUTANT_ONLY=twin pool lbl "$T/wd" marking_prepare toy_run
  rc_is "$RC" 2 'a name two rows share is refused'
  has "$ERR" "SHMUTANT_ONLY names 'twin', which 2 rows share" 'and says so'
  [ -e "$T/prepared" ] && fail_ 'prepare ran before a shared name was refused'
  pool lbl "$T/wd" marking_prepare toy_run
  rc_is "$RC" 0 'unfiltered, two rows may still share a name'
  # The table as prepare leaves it, and the setting: prepare may change either.
  rm -f "$T/prepared"
  late_prepare() { : > "$T/prepared"; SHMUTANT_ONLY=nope; toy_prepare "$@"; }
  SHMUTANT_ONLY=a pool lbl "$T/wd2" late_prepare toy_run
  rc_is "$RC" 2 'a name prepare set is checked after prepare'
  has "$ERR" "SHMUTANT_ONLY names 'nope'" 'and named'
  [ -e "$T/prepared" ] || fail_ 'fixture: prepare did not run'
  [ -e "$T/wd2/mut-0" ] && fail_ 'a row ran after the name prepare set was refused'
  # And the table prepare leaves: a name it took away, or gave a second row, is refused before
  # any baseline.
  drop_prepare() { shmutant_reset; shmutant_target lib.sh; shmutant_mut 'other' '$1 + $2' '$1 - $2' 'add-works'; toy_prepare "$@"; }
  SHMUTANT_ONLY=a pool lbl "$T/wd3" drop_prepare toy_run
  rc_is "$RC" 2 'a name prepare took out of the table is refused'
  has "$ERR" "SHMUTANT_ONLY names 'a', which no row of the table declares" 'and named'
  [ -e "$T/wd3/base-0" ] && fail_ 'a baseline ran after prepare took the named row away'
  shmutant_reset; shmutant_target lib.sh; shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  twin_prepare() { shmutant_mut 'a' '-eq 0' '-ne 0' 'even-works'; toy_prepare "$@"; }
  SHMUTANT_ONLY=a pool lbl "$T/wd4" twin_prepare toy_run
  rc_is "$RC" 2 'a name prepare gave a second row is refused'
  has "$ERR" "SHMUTANT_ONLY names 'a', which 2 rows share" 'and says so'
  [ -e "$T/wd4/base-0" ] && fail_ 'a baseline ran after prepare gave the named row a twin'
}

t_only_format_is_checked_with_the_settings() {
  # Set and empty, an empty name and a name given twice are each refused before prepare.
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  marking_prepare() { : > "$T/prepared"; toy_prepare "$@"; }
  SHMUTANT_ONLY='' pool lbl "$T/wd" marking_prepare toy_run
  rc_is "$RC" 2 'set and empty is refused, not read as unset'
  has "$ERR" 'SHMUTANT_ONLY is set and empty' 'and says so'
  SHMUTANT_ONLY=$'a\n\na' pool lbl "$T/wd" marking_prepare toy_run
  rc_is "$RC" 2 'an empty name between two is refused'
  has "$ERR" 'SHMUTANT_ONLY holds an empty name' 'and says so'
  SHMUTANT_ONLY=$'a\n' pool lbl "$T/wd" marking_prepare toy_run
  rc_is "$RC" 2 'a trailing newline is an empty name'
  SHMUTANT_ONLY=$'a\na' pool lbl "$T/wd" marking_prepare toy_run
  rc_is "$RC" 2 'a name given twice is refused'
  has "$ERR" "SHMUTANT_ONLY names 'a' twice" 'and named'
  [ -e "$T/prepared" ] && fail_ 'prepare ran before a malformed SHMUTANT_ONLY was refused'
  # shellcheck disable=SC2034 # read by the pool after prepare returns
  bad_prepare() { SHMUTANT_ONLY=''; toy_prepare "$@"; }
  pool lbl "$T/wd" bad_prepare toy_run
  rc_is "$RC" 2 'an empty SHMUTANT_ONLY prepare set is refused after prepare'
  has "$ERR" 'a setting changed by prepare is invalid' 'by the check after prepare'
}

t_only_keeps_whole_table_checks() {
  # A row the filter does not name is still checked: its ambiguous old literal refuses the pass.
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  shmutant_mut 'dup' '$(( $1' '$(( 0' 'add-works'
  SHMUTANT_ONLY=a pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 2 'an ambiguous literal outside the filter refuses the pass'
  has "$ERR" "row 'dup' is refused" 'and names the row'
  hasnt "$OUT" $'\tfilter\t' 'no filter record: nothing ran'
}

t_only_leaves_an_unfiltered_stream_as_it_was() {
  # With SHMUTANT_ONLY unset the stream and the last line are those of the pass before the filter
  # existed, byte for byte: the durations and the worker count pinned, every record compared.
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  shmutant_mut 'survivor' '$1 + $2' '$2 + $1' 'add-works'
  shmutant_mut 'c' '-eq 0' '-ne 0' 'even-works'
  _shmutant_secs() { printf '0.000'; }
  SHMUTANT_JOBS=1 pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 1 'the survivor makes it 1'
  eq "$OUT" "$(printf '%s\n' \
    $'shmutant\t1\tbaseline\tadd-works\tgreen\t0.000\tgreen before injection' \
    $'shmutant\t1\tbaseline\teven-works\tgreen\t0.000\tgreen before injection' \
    $'shmutant\t1\trow\tkilled\ta\tlib.sh\tadd-works\t0.000\twent red on its witness' \
    $'shmutant\t1\trow\tsurvived\tsurvivor\tlib.sh\tadd-works\t0.000\tstayed GREEN (exit 0) — nothing selected by [add-works] can detect this defect' \
    $'shmutant\t1\trow\tkilled\tc\tlib.sh\teven-works\t0.000\twent red on its witness' \
    $'shmutant\t1\tsummary\tlbl\t3\t2\t1\t0.000')" 'the unfiltered stream, byte for byte'
  eq "$(printf '%s\n' "$ERR" | tail -n 1)" 'shmutant: lbl: 2/3 mutation(s) killed on their own witness (jobs=1, 0.000s)' 'and the last line'
}

# --- units: the stream ------------------------------------------------------------------------------------

t_stream_format() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut $'tab\there' '$1 + $2' '$1 - $2' 'add-works'
  pool "my label" "$T/wd" toy_prepare toy_run
  eq "$(printf '%s\n' "$OUT" | awk -F'\t' '$3 == "row" { print NF }')" 9 'a row record has nine fields'
  eq "$(printf '%s\n' "$OUT" | awk -F'\t' '$3 == "summary" { print NF }')" 8 'a summary record has eight fields'
  eq "$(printf '%s\n' "$OUT" | awk -F'\t' '$3 == "baseline" { print NF }')" 7 'a baseline record has seven fields'
  eq "$(field row 1)" shmutant 'records start with shmutant'
  eq "$(field row 2)" 1 'records carry the stream version'
  eq "$(field row 5)" 'tab\there' 'a tab in a field is escaped'
  eq "$(field row 6)" 'lib.sh' 'row record carries the target'
  eq "$(field summary 4)" 'my label' 'summary carries the label'
  case "$(field row 8)" in [0-9]*.[0-9][0-9][0-9]) ;; *) fail_ "duration is not seconds with three decimals: $(field row 8)" ;; esac
  eq "$(_shmutant_esc $'a\\b\tc\nd')" 'a\\b\tc\nd' 'escaping covers backslash, tab and newline'
  eq "$(_shmutant_secs 1500)" '0.002' 'microseconds round to milliseconds'
  eq "$(_shmutant_secs 2500000)" '2.500' 'seconds render with three decimals'
  eq "$(_shmutant_secs -1500000)" '0.000' 'a negative span (a clock set back) renders as zero, never as a malformed number'
  eq "$(_shmutant_secs -1)" '0.000' 'even a tiny one'
}

t_stream_write_failure_is_a_harness_error() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  : > "$T/stream"; chmod 444 "$T/stream"
  SHMUTANT_STREAM="$T/stream" pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 2 'an unwritable stream is exit 2 before any run: it is opened once, up front'
  has "$ERR" 'cannot open SHMUTANT_STREAM' 'says the stream could not be opened'
  SHMUTANT_EMIT_FAILED=0
  SHMUTANT_STREAM_FD=199 _shmutant_emit shmutant 1 row x 2>/dev/null
  eq "$SHMUTANT_EMIT_FAILED" 1 'a record that cannot be written to the open descriptor is counted as a lost write'
  # in this shell, not a subshell: the failed open and the retry must share the cache
  : > "$T/stream2"; chmod 444 "$T/stream2"
  SHMUTANT_STREAM="$T/stream2" shmutant_pool lbl "$T/wd" toy_prepare toy_run > "$T/o" 2>/dev/null; rc_is $? 2 'unwritable at first'
  chmod 644 "$T/stream2"
  SHMUTANT_STREAM="$T/stream2" shmutant_pool lbl "$T/wd" toy_prepare toy_run > "$T/o" 2>/dev/null; rc_is $? 0 'after the permissions are fixed, a retry with the same path opens it'
  eq "$(grep -c '^shmutant' "$T/stream2")" 3 'and the records land in the file, not on stdout'
  eq "$(cat "$T/o")" '' 'nothing went to stdout'
  chmod 644 "$T/stream"
  SHMUTANT_STREAM="$T/no/such/dir/stream" pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 2 'a stream in a missing directory is refused up front'
  SHMUTANT_STREAM="$T/wd/stream" pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 2 'a stream inside the workdir is refused: cleanup would delete it'
  has "$ERR" 'inside the workdir' 'says why'
  mkdir -p "$T/wd"; ln -s "$T/wd/inside" "$T/link-stream"
  SHMUTANT_STREAM="$T/link-stream" pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 2 'a symlink stream is refused: its referent could be anywhere'
  has "$ERR" 'symlink' 'says why'
  mkfifo "$T/fifo"
  # Bounded: without the guard the first record blocks on the FIFO forever, and a hang is not
  # a failed assertion. The watchdog is the unit's own, not the pool's.
  ( SHMUTANT_STREAM="$T/fifo" shmutant_pool lbl "$T/wd" toy_prepare toy_run > /dev/null 2> "$T/fifo-err" ) &
  local pp=$!
  # its own sleep is ended with it: a TERM to the subshell alone would leave the sleep running
  ( trap 'kill "$s" 2>/dev/null; exit 0' TERM; sleep 5 & s=$!; wait "$s"; kill "$pp" 2>/dev/null ) & local dog=$!
  wait "$pp"; rc_is $? 2 'a FIFO stream is refused: with no reader the first record would block forever'
  kill "$dog" 2>/dev/null; wait "$dog" 2>/dev/null
  has "$(cat "$T/fifo-err")" 'not a regular file' 'says why'
}

t_pool_validates_red_status_and_prefix() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  SHMUTANT_RED_STATUS=0 pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 2 'red status 0 is refused: 0 is green'
  SHMUTANT_RED_STATUS=256 pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 2 'red status 256 is refused'
  SHMUTANT_RED_STATUS=foo pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 2 'a non-numeric red status is refused'
  SHMUTANT_RED_PREFIX='' pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 2 'an empty red prefix is refused'
  has "$ERR" 'every line' 'says why'
  SHMUTANT_RED_STATUS=99999999999999999999999 pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 2 'a red status wider than a shell integer is refused'
  has "$ERR" 'got [99999999999999999999999]' 'the overflowing value is refused as given, not as whatever it wraps to'
  SHMUTANT_TIMEOUT=99999999999999999999999 pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 2 'a timeout wider than a shell integer is refused'
  has "$ERR" 'too large' 'says why'
  SHMUTANT_JOBS=0 pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 2 'SHMUTANT_JOBS=0 is refused rather than replaced by the CPU count'
  SHMUTANT_JOBS=abc pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 2 'a non-numeric SHMUTANT_JOBS is refused'
  SHMUTANT_JOBS=99999 pool lbl "$T/wd" toy_prepare toy_run
  rc_is "$RC" 2 'an absurd SHMUTANT_JOBS is refused'
}

t_stream_relative_survives_a_prepare_that_cds() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  wandering_prepare() { shmutant_copy_tree "$TOY" "$1" && cd "$1"; }
  ( cd "$T" && SHMUTANT_STREAM=rel.tsv shmutant_pool lbl "$T/wd" wandering_prepare toy_run > /dev/null 2>&1 ); rc_is $? 0 'killed'
  [ -f "$T/rel.tsv" ] || fail_ 'a relative SHMUTANT_STREAM in a library call was re-based by a prepare that changed directory'
  [ -e "$T/wd/pristine/rel.tsv" ] && fail_ 'the stream was written inside pristine'
}

t_stream_assigned_by_prepare_is_honoured() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  # shellcheck disable=SC2034
  redirecting_prepare() { SHMUTANT_STREAM="$T/late.tsv"; shmutant_copy_tree "$TOY" "$1"; }
  pool lbl "$T/wd" toy_prepare toy_run
  ( shmutant_pool lbl "$T/wd2" redirecting_prepare toy_run > "$T/out" 2>/dev/null ); rc_is $? 0 'killed'
  eq "$(grep -c '^shmutant' "$T/late.tsv")" 3 'a stream path assigned by prepare receives the records'
  eq "$(cat "$T/out")" '' 'and nothing went to stdout'
  ln -sf "$T/victim-late" "$T/late2.tsv"; printf 'precious\n' > "$T/victim-late"
  # shellcheck disable=SC2034
  linking_prepare() { SHMUTANT_STREAM="$T/late2.tsv"; shmutant_copy_tree "$TOY" "$1"; }
  ( shmutant_pool lbl "$T/wd3" linking_prepare toy_run > /dev/null 2>&1 ); rc_is $? 2 'a symlink stream assigned by prepare is refused like one set up front'
  eq "$(cat "$T/victim-late")" precious 'and never written through'
}

t_stream_to_file() {
  mk_toy "$T/toy"; TOY="$T/toy"
  shmutant_reset; shmutant_target lib.sh
  shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
  SHMUTANT_STREAM="$T/stream" pool lbl "$T/wd" toy_prepare toy_run
  eq "$OUT" '' 'nothing on stdout when SHMUTANT_STREAM is set'
  eq "$(grep -c '^shmutant' "$T/stream")" 3 'baseline, row and summary landed in the file'
}

# --- units: helpers ---------------------------------------------------------------------------------------

t_selected_predicate() {
  SHMUTANT_SELECTED_N=0
  SHMUTANT_SELECT='' shmutant_selected anything; rc_is $? 0 'no selection selects everything'
  SHMUTANT_SELECT=x shmutant_selected x; rc_is $? 0 'an exact match is selected'
  SHMUTANT_SELECT=x shmutant_selected xy; rc_is $? 1 'a superstring is not selected'
  SHMUTANT_SELECT=xy shmutant_selected x; rc_is $? 1 'a substring is not selected'
  eq "$SHMUTANT_SELECTED_N" 2 'only selected units are counted'
}

t_copy_tree_excludes_git() {
  mkdir -p "$T/src/.git/objects" "$T/src/sub" "$T/src/.hidden"
  printf 'x' > "$T/src/.git/HEAD"; printf 'y' > "$T/src/sub/f"; printf 'z' > "$T/src/.hidden/g"; printf 'w' > "$T/src/.dotfile"
  ln -s sub/f "$T/src/link"
  shmutant_copy_tree "$T/src" "$T/dst"; rc_is $? 0 'copy succeeds'
  [ -e "$T/dst/.git" ] && fail_ '.git was copied'
  eq "$(cat "$T/dst/sub/f")" y 'nested file copied'
  eq "$(cat "$T/dst/.hidden/g")" z 'hidden directory copied'
  eq "$(cat "$T/dst/.dotfile")" w 'dotfile copied'
  [ -L "$T/dst/link" ] || fail_ 'symlink was not kept as a symlink'
  shmutant_copy_tree "$T/missing" "$T/dst2" 2>/dev/null; rc_is $? 1 'a missing source is an error'
  ( set -u; shmutant_copy_tree "$T/src" 2>"$T/e" ); rc_is $? 1 'a missing destination is a copy failure even under set -u'
  # a caller cd function must not make the hard-link scan miss aliases: it points at a known
  # link-free directory, so were the scan to honour it the multiply linked source would pass
  mkdir -p "$T/hlc" "$T/hlc-empty"; printf 'x' > "$T/hlc/a"; ln "$T/hlc/a" "$T/hlc/b"
  ( cd() { builtin cd "$T/hlc-empty"; }; shmutant_copy_tree "$T/hlc" "$T/hlc-copy" 2>/dev/null ); rc_is $? 1 'a caller cd function does not make the hard-link scan pass a multiply linked source'
  # an existing destination with an entry of a source name (here a symlink to a caller file) is
  # refused: the copy neither writes through it nor removes it
  mkdir -p "$T/coll-src" "$T/coll-dst" "$T/coll-victim"; printf 'src\n' > "$T/coll-src/f"; printf 'precious\n' > "$T/coll-victim/f"
  ln -s "$T/coll-victim/f" "$T/coll-dst/f"
  shmutant_copy_tree "$T/coll-src" "$T/coll-dst" 2>"$T/e3"; rc_is $? 1 'a non-empty destination is refused'
  has "$(cat "$T/e3")" 'not empty' 'says why'
  eq "$(cat "$T/coll-victim/f")" precious 'the caller file behind the colliding symlink is untouched'
  [ -L "$T/coll-dst/f" ] || fail_ 'the colliding destination entry was removed'
  mkdir -p "$T/coll-empty"; shmutant_copy_tree "$T/coll-src" "$T/coll-empty"; rc_is $? 0 'an existing empty destination is accepted'
  # a refused destination keeps its own mode: the source root's metadata is not applied to it
  mkdir -p "$T/ro-src" "$T/full-dst"; printf 'x\n' > "$T/ro-src/f"; printf 'theirs\n' > "$T/full-dst/g"; chmod 555 "$T/ro-src"; chmod 700 "$T/full-dst"
  shmutant_copy_tree "$T/ro-src" "$T/full-dst" 2>/dev/null; rc_is $? 1 'a non-empty destination is refused'
  eq "$(ls -ld "$T/full-dst" | cut -c1-10)" 'drwx------' 'and its mode is left as it was, not made the source root'"'"'s'
  chmod 755 "$T/ro-src"
  ( set -u; shmutant_mutate "$T/src/sub/f" y 2>"$T/e2" ); rc_is $? 1 'a mutate call missing an argument is a failure even under set -u'
  mkdir -p "$T/nlm
"; printf 'old\n' > "$T/nlm
/f"; mkdir -p "$T/nlm"
  shmutant_mutate "$T/nlm
/f" old new 2>/dev/null; rc_is $? 1 'a mutate path with a newline is refused'
  eq "$(n_found "$T/nlm" -mindepth 1)" 0 'and nothing was made in the sibling directory'
  has "$(cat "$T/e2")" 'usage' 'reported as a usage error'
  ( set -u; SHMUTANT_SELECT=x shmutant_selected 2>"$T/e3" ); rc_is $? 2 'a selected call with no unit is a usage failure even under set -u'
  has "$(cat "$T/e3")" 'usage' 'reported as a usage error'
  mkdir -p "$T/cwd"
  ( cd "$T/cwd" && shmutant_copy_tree "$T/src" "" 2>/dev/null ); rc_is $? 1 'an empty destination is refused'
  eq "$(n_found "$T/cwd" -mindepth 1)" 0 'and nothing was copied into the current directory'
  has "$(cat "$T/e")" 'usage' 'reported as a usage error, not an unbound-variable abort'
  [ -e "$T/dst2" ] && fail_ 'a missing source was refused only after its destination had been created'
  mkdir -p "$T/gl/.git/objects"; printf 'o' > "$T/gl/.git/objects/x"; ln "$T/gl/.git/objects/x" "$T/gl/.git/objects/y"; printf 'f' > "$T/gl/f"
  shmutant_copy_tree "$T/gl" "$T/gl-copy"; rc_is $? 0 'hard links inside the top-level .git, which the copy skips, do not refuse the copy'
  mkdir -p "$T/a[1]/.git/objects"; printf 'o' > "$T/a[1]/.git/objects/x"; ln "$T/a[1]/.git/objects/x" "$T/a[1]/.git/objects/y"; printf 'f' > "$T/a[1]/f"
  shmutant_copy_tree "$T/a[1]" "$T/a1-copy"; rc_is $? 0 'a source whose name is a glob pattern still has its top-level .git skipped'
  [ -e "$T/a1-copy/.git" ] && fail_ '.git was copied from the bracketed source'
  eq "$(cat "$T/gl-copy/f")" f 'the rest arrived'
  ln -s "$T/hl" "$T/hl-link"; mkdir -p "$T/hl"; printf 'x' > "$T/hl/a"; ln "$T/hl/a" "$T/hl/b"
  shmutant_copy_tree "$T/hl-link" "$T/hl-link-copy" 2>/dev/null; rc_is $? 1 'a symlinked source root is resolved first, so its hard links are still seen'
  mkdir -p "$T/modsrc"; printf 'm' > "$T/modsrc/f"; chmod 750 "$T/modsrc"; ln -s "$T/modsrc" "$T/modsrc-link"
  shmutant_copy_tree "$T/modsrc-link" "$T/modsrc-copy"; rc_is $? 0 'copy through a symlinked source root'
  eq "$(ls -ld "$T/modsrc-copy" | cut -c1-10)" 'drwxr-x---' 'the root mode copied is the directory'"'"'s, not the link'"'"'s'
  mkdir -p "$T/real-dst"; ln -s "$T/real-dst" "$T/dst-link"
  shmutant_copy_tree "$T/src" "$T/dst-link" 2>"$T/e"; rc_is $? 1 'a symlink at the destination is refused'
  has "$(cat "$T/e")" 'is a symlink' 'says why'
  ln -s "$T/src" "$T/into-src"
  shmutant_copy_tree "$T/src" "$T/into-src/.work" 2>"$T/e"; rc_is $? 1 'a destination reached through a symlink into the source is caught as a self-copy'
  has "$(cat "$T/e")" 'inside the source' 'says why'
  [ -e "$T/src/.work" ] && fail_ 'the copy was created through the link'
  [ -e "$T/real-dst/top" ] && fail_ 'the copy went through the destination link'
  shmutant_copy_tree "$T/hl" "$T/hl-copy" 2>"$T/e"; rc_is $? 1 'a source with a hard-linked file is refused: a copy cannot keep the links joined'
  mkdir -p "$T/pwd-real" "$T/pwd-fake"
  ( cd "$T/pwd-real" && PWD="$T/pwd-fake" shmutant_copy_tree "$T/src" copy ); rc_is $? 0 'a relative destination copies'
  [ -e "$T/pwd-real/copy/sub/f" ] || fail_ 'a relative destination was not resolved from the real current directory'
  [ -e "$T/pwd-fake/copy" ] && fail_ 'a relative destination was resolved from the PWD variable instead'
  mkdir -p "$T/dots/src"; printf 'd' > "$T/dots/src/f"
  shmutant_copy_tree "$T/dots/src" "$T/dots/src/junk/../../copy"; rc_is $? 0 'a destination with dot components that resolves outside the source is accepted'
  [ -e "$T/dots/src/junk" ] && fail_ 'a transient component was created inside the source'
  [ -e "$T/dots/copy/junk" ] && fail_ 'the transient component was copied'
  eq "$(cat "$T/dots/copy/f")" d 'the copy landed where the path resolves'
  has "$(cat "$T/e")" 'hard link' 'says why'
  shmutant_copy_tree "$T/src" "$T/src/.work/pristine" 2>"$T/e"; rc_is $? 1 'a destination inside the source is refused'
  has "$(cat "$T/e")" 'inside the source' 'says why'
  [ -e "$T/src/.work" ] && fail_ 'the refusal left the directory it had created inside the source'
}

t_copy_tree_ignores_caller_glob_settings() {
  mkdir -p "$T/src/sub"; printf 'a' > "$T/src/sub/f"; printf 'b' > "$T/src/.hidden"; printf 'c' > "$T/src/top"
  ( set -f; shopt -s failglob dotglob; GLOBIGNORE='*/sub'; shmutant_copy_tree "$T/src" "$T/dst" ); rc_is $? 0 'copies under set -f, failglob, dotglob and GLOBIGNORE'
  eq "$(cat "$T/dst/sub/f" "$T/dst/.hidden" "$T/dst/top" 2>&1)" 'abc' 'every entry arrived exactly once'
  [ -e "$T/dst/.hidden/.hidden" ] && fail_ 'a hidden entry was copied twice (dotglob leaked)'
  mkdir -p "$T/bare/only"; printf 'd' > "$T/bare/only/f"
  ( shopt -s failglob; shmutant_copy_tree "$T/bare" "$T/dst2" ); rc_is $? 0 'a source with no hidden entries copies under failglob'
}

t_bash_floor() {
  _shmutant_bash_ok 5 3; rc_is $? 0 '5.3 is at the floor'
  _shmutant_bash_ok 5 9; rc_is $? 0 '5.9 is above the floor'
  _shmutant_bash_ok 6 0; rc_is $? 0 '6.0 is above the floor'
  _shmutant_bash_ok 5 2; rc_is $? 1 '5.2 is below the floor'
  _shmutant_bash_ok 4 4; rc_is $? 1 '4.4 is below the floor'
  _shmutant_bash_ok 3 2; rc_is $? 1 '3.2 is below the floor'
  has "$(_shmutant_install_hint)" 'bash' 'the install hint names bash'
  # a sourcing caller's function named builtin is removed before anything relies on the
  # qualifier — the prologue's `builtin shopt -u expand_aliases` first, so a caller alias is not
  # baked into the library at parse time (bash itself refuses to IMPORT an exported function of
  # that name, on 3.2 and 5.3 alike, so the CLI cannot inherit one; a caller that defines one in
  # its own shell can)
  mk_toy "$T/toy"; TOY="$T/toy"
  # Bounded and in its own process group: without the guard, the shadowed prologue leaves the
  # caller's aliases baked into the library and the pool never returns.
  : > "$T/bout"
  set -m
  # shellcheck disable=SC1090
  ( builtin() { return 1; }; shopt -s expand_aliases; alias printf='echo ALIASED'; . "$SHMUTANT" > /dev/null 2>&1 || { echo "source rc=$?"; exit 1; }
    p() { shmutant_copy_tree "$T/toy" "$1"; }; r() { bash "$1/test.sh"; }
    shmutant_reset; shmutant_target lib.sh; shmutant_mut a '$1 + $2' '$1 - $2' add-works
    SHMUTANT_BASELINE=0 shmutant_pool lbl "$T/wd-b" p r > /dev/null 2>&1; echo "rc=$?" ) > "$T/bout" 2>&1 & local bg=$! i=0
  set +m
  until grep -q '^rc=' "$T/bout" 2>/dev/null || [ "$i" -ge 600 ]; do i=$((i + 1)); sleep 0.1; done
  grep -q '^rc=' "$T/bout" 2>/dev/null || { kill -KILL -- -"$bg" 2>/dev/null; wait "$bg" 2>/dev/null; fail_ "with a caller function named builtin, sourcing and pooling never returned: [$(head -c 200 "$T/bout")]"; }
  wait "$bg" 2>/dev/null
  has "$(cat "$T/bout")" 'rc=0' "a caller's function named builtin is removed at sourcing, so the prologue and the pool's qualified calls reach the builtin: [$(head -c 200 "$T/bout")]"
  # the final dispatch guard invokes the builtin: a caller's function named [ or test that
  # always succeeds does not make sourcing run the CLI and exit the caller's shell
  # shellcheck disable=SC1090
  eq "$( eval '[() { return 0; }; test() { return 0; }'; . "$SHMUTANT" > /dev/null 2>&1; echo alive )" alive 'sourcing under functions named [ and test that always succeed leaves the caller alive'
  # the floor test invokes the builtin, never a caller's function named [
  eq "$( eval '[() { return 0; }'; _shmutant_bash_ok 5 2; echo "rc=$?" )" rc=1 'a function named [ that always succeeds does not make 5.2 pass the floor'
  # the PATH candidate is an executable file, never an (exported) function named bash
  ( bash() { :; }; export -f bash; out="$(_shmutant_path_bash)"
    case "$out" in /*) [ -x "$out" ] && exit 0 ;; esac
    echo "FAIL: $_unit: with a function named bash the PATH lookup returned [$out], not an executable path"; exit 1 ) || _failed=1
  local old
  for old in /bin/bash /usr/bin/bash; do
    [ -x "$old" ] || continue
    "$old" -c '[ "${BASH_VERSINFO[0]}" -lt 5 ] || { [ "${BASH_VERSINFO[0]}" -eq 5 ] && [ "${BASH_VERSINFO[1]}" -lt 3 ]; }' || continue
    local msg
    msg="$(PATH=/nonexistent SHMUTANT_REEXEC=1 "$old" "$SHMUTANT" version 2>&1)"; rc_is $? 2 "executing under $old exits 2"
    has "$msg" 'below the 5.3 floor' 'executing under an old bash says so'
    msg="$("$old" -c ". '$SHMUTANT' || exit \$?; echo reached" 2>&1)"; rc_is $? 2 "sourcing under $old returns 2"
    hasnt "$msg" 'reached' 'a caller that checks the source status stops'
    has "$msg" 'below the 5.3 floor' 'sourcing under an old bash says so'
    echo "note: $_unit exercised the real floor guard under $old"
    return
  done
  echo "note: $_unit found no pre-5.3 bash to exercise the guard against; only the predicate was tested"
}

# --- units: the CLI -------------------------------------------------------------------------------------------

# mk_cli_toy — mk_toy at $T/toy with the plans the CLI units start from: plan.sh, one row its test
# kills; plan-base.sh, that row, a survivor (no test covers it, so a run exits 1) and a second row
# that is killed; plan-hang.sh, one row whose run starts a worker that marks `started` in the plan
# directory, sleeps 4 s, then marks `finished`. The worker marks `started` itself: once that file
# exists, the worker is among the CLI's descendants.
mk_cli_toy() {
  mk_toy "$T/toy"
  cat > "$T/toy/plan.sh" <<'EOF'
prepare() { shmutant_copy_tree "$SHMUTANT_PLAN_DIR" "$1"; }
run() { bash "$1/test.sh"; }
shmutant_target lib.sh
shmutant_mut 'add subtracts' '$1 + $2' '$1 - $2' 'add-works'
EOF
  { cat "$T/toy/plan.sh"; printf "shmutant_mut 'survivor' '%%' '+' 'uncovered'\nshmutant_mut 'fine' '+' '-' 'add-works'\n"; } > "$T/toy/plan-base.sh"
  cat > "$T/toy/plan-hang.sh" <<'EOF'
prepare() { shmutant_copy_tree "$SHMUTANT_PLAN_DIR" "$1"; }
run() { bash -c ': > "$1/started"; sleep 4; touch "$1/finished"' _ "$SHMUTANT_PLAN_DIR"; }
shmutant_target lib.sh
shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
EOF
}

# Each CLI unit below holds the assertions behind one decision the CLI makes, and builds what they
# need from mk_cli_toy. run.sh runs a selected unit to its end, so a row goes red only as fast as its
# whole witness runs: an assertion belongs in the unit of its own decision, not in a slower one.

t_cli_labels_its_stream_and_refuses_bad_arguments() {
  # A plan run from the command line: its stream on stdout, labelled with the plan file's name; and
  # every argument the CLI refuses (exit 2) before any of the plan's code runs.
  mk_cli_toy
  # The TMPDIR the refusals below are given exists: with none, the run would fail creating its
  # workdir, and a refusal that was meant to come first would pass without having been reached.
  # For the same reason the newline refusal is known by its own message: a run let past it goes on
  # to meet a later guard that refuses a name holding a newline too.
  mkdir -p "$T/tmpd"
  OUT="$(bash "$SHMUTANT" run "$T/toy/plan.sh" 2> "$T/err")"; rc_is $? 0 'a plan whose rows are all killed exits 0'
  has "$OUT" $'shmutant\t1\trow\tkilled' 'the stream reaches stdout'
  # The whole label: plan.sh is also the end of a longer name.
  eq "$(field summary 4)" plan.sh 'the label is the plan file name'
  has "$(cat "$T/err")" 'shmutant: plan.sh: 1/1' 'and so is the label of the summary line'
  TMPDIR="$T/tmpd" bash "$SHMUTANT" run "$T/toy/plan.sh" --workdir --keep > /dev/null 2>"$T/e"; rc_is $? 2 'a flag where a value was expected is refused'
  cp "$T/toy/plan.sh" "$T/toy/plan.sh
"; printf 'exit 7\n' > "$T/toy/plan.sh
"
  TMPDIR="$T/tmpd" bash "$SHMUTANT" run "$T/toy/plan.sh
" > /dev/null 2>"$T/e"; rc_is $? 2 'a plan path ending in a newline is refused, not resolved to its sibling'
  has "$(cat "$T/e")" 'run: a path containing a newline is refused' 'says why'
  rm -f "$T/toy/plan.sh
"
  TMPDIR="$T/tmpd" bash "$SHMUTANT" run "$T/toy/plan.sh" --workdir --keep > /dev/null 2>"$T/e"
  has "$(cat "$T/e")" 'needs a value' 'says so'
  [ -e "./--keep" ] && fail_ 'a directory named --keep was created'
  printf 'touch "$SHMUTANT_PLAN_DIR/loaded"\n' >> "$T/toy/plan.sh"
  TMPDIR="$T/tmpd" bash "$SHMUTANT" run "$T/toy/plan.sh" --jobs abc > /dev/null 2>"$T/e"; rc_is $? 2 'a bad --jobs is refused'
  has "$(cat "$T/e")" 'SHMUTANT_JOBS must be' 'by the --jobs check, not by a workdir that could not be made'
  [ -e "$T/toy/loaded" ] && fail_ 'the plan ran before its settings were checked'
  sed -i.bak '/loaded/d' "$T/toy/plan.sh"; rm -f "$T/toy/plan.sh.bak"
  bash "$SHMUTANT" run "$T/toy/plan.sh" --jobs 0 > /dev/null 2>&1; rc_is $? 2 '--jobs 0 is refused'
  bash "$SHMUTANT" run "$T/toy/plan.sh" --bogus > /dev/null 2>&1; rc_is $? 2 'an unknown option is refused'
  bash "$SHMUTANT" run > /dev/null 2>&1; rc_is $? 2 'run without a plan is usage'
  bash "$SHMUTANT" run "$T/nope.sh" > /dev/null 2>&1; rc_is $? 2 'a missing plan is refused'
}

t_cli_selects_rows_by_name() {
  # --row names one row, verbatim (a comma, a leading dash), may be repeated, and replaces an
  # SHMUTANT_ONLY from the environment; a missing, empty or undeclared name is refused (2) before
  # the plan's prepare runs, and a filtered pass whose named rows were killed exits 3.
  mk_cli_toy
  printf "shmutant_mut 'b, with a comma' '\$1 + \$2' '\$1 * \$2' 'add-works'\nshmutant_mut '--dash' '\$1 + \$2' '\$1 / \$2' 'add-works'\nshmutant_mut 'survivor' '%%' '+' 'uncovered'\n" >> "$T/toy/plan.sh"
  OUT="$(bash "$SHMUTANT" run "$T/toy/plan.sh" --row 'b, with a comma' --row --dash 2> "$T/err")"; rc_is $? 3 'two named rows, both killed: 3'
  eq "$(printf '%s\n' "$OUT" | awk -F'\t' '$3 == "row" { print $5 }' | tr '\n' '|')" 'b, with a comma|--dash|' 'exactly those rows ran'
  eq "$(field filter 5) $(field filter 6)" '2 4' 'the filter record says 2 of 4'
  has "$(cat "$T/err")" 'filtered: 2 of 4 declared row(s) ran' 'and so does the last line'
  OUT="$(SHMUTANT_ONLY='--dash' bash "$SHMUTANT" run "$T/toy/plan.sh" 2> /dev/null)"; rc_is $? 3 'SHMUTANT_ONLY from the environment alone filters a CLI pass'
  eq "$(printf '%s\n' "$OUT" | awk -F'\t' '$3 == "row" { print $5 }')" --dash 'to the row it names'
  OUT="$(SHMUTANT_ONLY=nope bash "$SHMUTANT" run "$T/toy/plan.sh" --row survivor 2> /dev/null)"; rc_is $? 1 '--row replaces SHMUTANT_ONLY from the environment; the named survivor is 1'
  eq "$(printf '%s\n' "$OUT" | awk -F'\t' '$3 == "row" { print $5 }')" survivor 'the survivor alone ran'
  bash "$SHMUTANT" run "$T/toy/plan.sh" --row > /dev/null 2> "$T/e"; rc_is $? 2 '--row without a name is refused'
  has "$(cat "$T/e")" '--row needs a row name' 'says so'
  bash "$SHMUTANT" run "$T/toy/plan.sh" --row '' > /dev/null 2> "$T/e"; rc_is $? 2 'an empty --row is refused'
  has "$(cat "$T/e")" '--row needs a row name' 'by --row itself'
  bash "$SHMUTANT" run "$T/toy/plan.sh" --row $'a\nb' > /dev/null 2> "$T/e"; rc_is $? 2 'a --row holding a newline is refused'
  has "$(cat "$T/e")" 'containing a newline cannot be selected' 'says why'
  sed 's/^prepare() {/prepare() { : > "$SHMUTANT_PLAN_DIR\/prepared";/' "$T/toy/plan.sh" > "$T/toy/plan-mark.sh"
  bash "$SHMUTANT" run "$T/toy/plan-mark.sh" --row 'b, with' > /dev/null 2> "$T/e"; rc_is $? 2 'a name the plan does not declare is refused'
  has "$(cat "$T/e")" "SHMUTANT_ONLY names 'b, with', which no row" 'and named: a prefix of a row name is not that row'
  [ -e "$T/toy/prepared" ] && fail_ "the plan's prepare ran before the undeclared name was refused"
  return 0
}

t_cli_removes_only_the_workdir_it_made_unless_kept() {
  # The workdir once a run has ended uninterrupted: one the run created is removed unless the
  # SHMUTANT_KEEP the run settled (from the command line, the environment, the plan or prepare,
  # whichever spoke last) is 1; one the caller supplied is never removed, whatever the plan assigns.
  mk_cli_toy
  local kept
  # --keep on the command line, and a prepare that settles SHMUTANT_KEEP=0: the settled value
  # is what the workers honoured and what decides the workdir
  sed 's/^prepare() {/prepare() { SHMUTANT_KEEP=0;/' "$T/toy/plan.sh" > "$T/toy/plan-unkeep.sh"
  rm -rf "$T/tmpd"; mkdir -p "$T/tmpd"
  TMPDIR="$T/tmpd" bash "$SHMUTANT" run "$T/toy/plan-unkeep.sh" --keep > /dev/null 2>&1
  eq "$(n_found "$T/tmpd" -mindepth 1 -maxdepth 1)" 0 'a prepare that settled SHMUTANT_KEEP=0 under --keep leaves no workdir behind'
  printf "shmutant_mut 'survivor' '%%' '+' 'uncovered'\n" >> "$T/toy/plan.sh"
  bash "$SHMUTANT" run "$T/toy/plan.sh" > /dev/null 2>&1; rc_is $? 1 'a survivor exits 1'
  bash "$SHMUTANT" run "$T/toy/plan.sh" --jobs 1 --no-baseline --timeout 30 --workdir "$T/w" --keep > /dev/null 2>&1; rc_is $? 1 'options are accepted'
  [ -d "$T/w/mut-1/tree" ] || fail_ '--keep --workdir left the clone in place'
  mkdir -p "$T/mine"; printf 'keep\n' > "$T/mine/precious"
  bash "$SHMUTANT" run "$T/toy/plan.sh" --workdir "$T/mine" > /dev/null 2>&1; rc_is $? 1 'runs in a caller-supplied workdir'
  eq "$(cat "$T/mine/precious" 2>/dev/null)" keep 'a caller-supplied --workdir is never removed'
  [ -f "$T/mine/mut-0/output" ] || fail_ 'the pool artifacts landed in the supplied workdir'
  kept="$(bash "$SHMUTANT" run "$T/toy/plan.sh" --keep 2>&1 >/dev/null | sed -n 's/^shmutant: workdir kept: //p')"
  [ -n "$kept" ] && [ -f "$kept/mut-0/tree/lib.sh" ] || fail_ '--keep did not keep a workdir the run created'
  [ -n "$kept" ] && rm -rf -- "$kept"
  kept="$(SHMUTANT_KEEP=1 bash "$SHMUTANT" run "$T/toy/plan.sh" 2>&1 >/dev/null | sed -n 's/^shmutant: workdir kept: //p')"
  [ -n "$kept" ] && [ -f "$kept/mut-0/tree/lib.sh" ] || fail_ 'SHMUTANT_KEEP=1 without --keep did not keep the created workdir'
  [ -n "$kept" ] && rm -rf -- "$kept"
  { cat "$T/toy/plan.sh"; printf 'made=1\nkeep=0\n'; } > "$T/toy/plan-clobber.sh"
  mkdir -p "$T/theirs"; printf 'keep\n' > "$T/theirs/precious"
  bash "$SHMUTANT" run "$T/toy/plan-clobber.sh" --workdir "$T/theirs" > /dev/null 2>&1; rc_is $? 1 'the clobbering plan still loads and runs'
  eq "$(cat "$T/theirs/precious" 2>/dev/null)" keep 'a plan assigning made=1 cannot make the CLI delete a supplied workdir'
  { cat "$T/toy/plan.sh"; printf 'SHMUTANT_CLI_MADE=1\n'; } > "$T/toy/plan-ro.sh"
  bash "$SHMUTANT" run "$T/toy/plan-ro.sh" --workdir "$T/theirs" > /dev/null 2>&1; rc_is $? 1 'a plan assigning the CLI state names changes nothing outside its subshell'
  eq "$(cat "$T/theirs/precious" 2>/dev/null)" keep 'and the supplied workdir is still there'
  { printf 'SHMUTANT_KEEP=1\n'; cat "$T/toy/plan-base.sh"; } > "$T/toy/plan-keep.sh"
  kept="$(TMPDIR="$T/tmpd" bash "$SHMUTANT" run "$T/toy/plan-keep.sh" 2>&1 >/dev/null | sed -n 's/^shmutant: workdir kept: //p')"
  [ -n "$kept" ] && [ -f "$kept/mut-0/tree/lib.sh" ] || fail_ 'SHMUTANT_KEEP=1 set inside the plan did not keep the workdir the CLI created'
  [ -n "$kept" ] && rm -rf -- "$kept"
}

t_cli_loads_the_plan_by_its_path_in_a_shell_of_its_own() {
  # The plan is sourced by its own path, in a subshell of its own, and judged by what it does there:
  # a decoy plan on PATH is never sourced, an errexit that fires while it loads is a load failure, a
  # relative --workdir means what it meant before the plan's cd, prepare and run functions inherited
  # from the environment do not stand in for the plan's, and its own set -e does not stop the CLI
  # before its cleanup and report.
  mk_cli_toy
  local kept
  printf "shmutant_mut 'survivor' '%%' '+' 'uncovered'\n" >> "$T/toy/plan.sh"
  mkdir -p "$T/decoy"; printf 'exit 3\n' > "$T/decoy/plan.sh"
  ( cd "$T/toy" && PATH="$T/decoy:$PATH" bash "$SHMUTANT" run plan.sh > /dev/null 2>&1 ); rc_is $? 1 'a bare plan name is sourced from its own directory, not from PATH (1: the survivor row, not the decoy'"'"'s 3)'
  { printf 'set -e\nfalse\n'; cat "$T/toy/plan.sh"; } > "$T/toy/plan-ef.sh"
  bash "$SHMUTANT" run "$T/toy/plan-ef.sh" > /dev/null 2>"$T/err-ef"; rc_is $? 2 'a plan whose own set -e fires while loading is a load failure'
  has "$(cat "$T/err-ef")" 'before the pool completed' 'says so'
  { printf 'cd "$SHMUTANT_PLAN_DIR"\n'; cat "$T/toy/plan.sh"; } > "$T/toy/plan-cd.sh"
  mkdir -p "$T/from"
  ( cd "$T/from" && bash "$SHMUTANT" run "$T/toy/plan-cd.sh" --workdir rel --keep > /dev/null 2>&1 )
  [ -f "$T/from/rel/mut-0/output" ] || fail_ 'a relative --workdir was resolved after the plan changed directory'
  [ -e "$T/toy/rel" ] && fail_ 'artifacts landed relative to the plan directory instead'
  printf 'shmutant_target lib.sh\nshmutant_mut a b c d\n' > "$T/inherit.sh"
  prepare() { mkdir -p "$1"; printf 'b\n' > "$1/lib.sh"; }; run() { :; }; export -f prepare run
  bash "$SHMUTANT" run "$T/inherit.sh" > /dev/null 2>&1; rc_is $? 2 'exported prepare/run functions from the environment do not stand in for the plan'"'"'s'
  unset -f prepare run
  { printf 'set -e\n'; cat "$T/toy/plan.sh"; } > "$T/toy/plan-e.sh"
  bash "$SHMUTANT" run "$T/toy/plan-e.sh" > /dev/null 2>&1; rc_is $? 1 'a plan with set -e still reports the survivor as 1, not an errexit abort'
  kept="$(bash "$SHMUTANT" run "$T/toy/plan-e.sh" --keep 2>&1 >/dev/null | sed -n 's/^shmutant: workdir kept: //p')"
  [ -n "$kept" ] || fail_ 'a plan with set -e made the CLI exit at the pool call before its cleanup and report'
  [ -n "$kept" ] && rm -rf -- "$kept"
}

t_cli_counts_a_plan_that_ends_early_as_a_load_failure() {
  # Only a pool that completed can pass: a table holding a refused row, a plan that fails to load,
  # has no callbacks, exits (whatever trap it set first), execs or forges the completion marker, and
  # a prepare that exits, each fail the run (exit 2). Those run under the unit's own TMPDIR leave no
  # automatic workdir behind. A plan that only uses set -e, subshells or a trap on another signal
  # still loads and runs.
  mk_cli_toy
  printf "shmutant_mut 'survivor' '%%' '+' 'uncovered'\n" >> "$T/toy/plan.sh"
  { printf 'set -e\nfalse\n'; cat "$T/toy/plan.sh"; } > "$T/toy/plan-ef.sh"
  printf "shmutant_mut 'broken' '' 'x' 'add-works'\nshmutant_mut 'fine' '+' '-' 'add-works'\n" >> "$T/toy/plan.sh"
  bash "$SHMUTANT" run "$T/toy/plan.sh" > /dev/null 2>&1; rc_is $? 2 'a refused row followed by a valid one fails the plan'
  printf 'shmutant_target lib.sh\nshmutant_mut a b c d\n' > "$T/norun.sh"
  bash "$SHMUTANT" run "$T/norun.sh" > /dev/null 2>&1; rc_is $? 2 'a plan without callbacks is refused'
  printf 'if\n' > "$T/broken.sh"
  bash "$SHMUTANT" run "$T/broken.sh" > /dev/null 2>&1; rc_is $? 2 'a plan that fails to load is refused'
  mkdir -p "$T/tmpd"
  TMPDIR="$T/tmpd" bash "$SHMUTANT" run "$T/broken.sh" > /dev/null 2>&1; rc_is $? 2 'a broken plan is a load failure'
  TMPDIR="$T/tmpd" bash "$SHMUTANT" run "$T/norun.sh" > /dev/null 2>&1; rc_is $? 2 'a plan without callbacks is a load failure'
  TMPDIR="$T/tmpd" bash "$SHMUTANT" run "$T/toy/plan-ef.sh" > /dev/null 2>&1; rc_is $? 2 'a plan whose errexit fires is a load failure'
  eq "$(n_found "$T/tmpd" -mindepth 1)" 0 'no automatic workdir survives a load failure'
  { cat "$T/toy/plan-base.sh"; printf 'trap "echo bye" EXIT\nexit 0\n'; } > "$T/toy/plan-trap.sh"
  TMPDIR="$T/tmpd" bash "$SHMUTANT" run "$T/toy/plan-trap.sh" > /dev/null 2>"$T/err-trap"; rc_is $? 2 'a plan that installs its own EXIT trap and exits is still a load failure'
  has "$(cat "$T/err-trap")" 'before the pool completed' 'the exit is reported as an incomplete run'
  { cat "$T/toy/plan-base.sh"; printf 'builtin trap "echo bye" EXIT\nexit 0\n'; } > "$T/toy/plan-btrap.sh"
  TMPDIR="$T/tmpd" bash "$SHMUTANT" run "$T/toy/plan-btrap.sh" > /dev/null 2>&1; rc_is $? 2 'builtin trap cannot replace the guard for the exit that follows'
  { cat "$T/toy/plan-base.sh"; printf 'command trap "echo bye" EXIT; exit 0\n'; } > "$T/toy/plan-ctrap.sh"
  TMPDIR="$T/tmpd" bash "$SHMUTANT" run "$T/toy/plan-ctrap.sh" > /dev/null 2>&1; rc_is $? 2 'command trap on the same line cannot either'
  { cat "$T/toy/plan-base.sh"; printf 'helper() { builtin trap "echo bye" EXIT; }\nhelper\nexit 0\n'; } > "$T/toy/plan-ftrap.sh"
  TMPDIR="$T/tmpd" bash "$SHMUTANT" run "$T/toy/plan-ftrap.sh" > /dev/null 2>&1; rc_is $? 2 'nor a trap set inside a helper function'
  { cat "$T/toy/plan-base.sh"; printf 'exit 0\n'; } > "$T/toy/plan-exit.sh"
  TMPDIR="$T/tmpd" bash "$SHMUTANT" run "$T/toy/plan-exit.sh" > /dev/null 2>&1; rc_is $? 2 'a plan that exits 0 is a load failure, not a pass'
  # A plan forging the marker while loading, by every name the workdir could give it.
  { cat "$T/toy/plan-base.sh"; printf 'for f in "${SHMUTANT_CLI_DONE_PATH:-}" "$SHMUTANT_CLI_WD"/.done.*; do [ -n "$f" ] && [ -e "$f" ] && printf "0 0\\n" > "$f"; done; exit 0\n'; } > "$T/toy/plan-forge.sh"
  TMPDIR="$T/tmpd" bash "$SHMUTANT" run "$T/toy/plan-forge.sh" > /dev/null 2>&1; rc_is $? 2 'a plan that writes a completion marker while loading and exits 0 is still a load failure'
  { cat "$T/toy/plan-base.sh"; printf 'exec true\n'; } > "$T/toy/plan-exec.sh"
  TMPDIR="$T/tmpd" bash "$SHMUTANT" run "$T/toy/plan-exec.sh" > /dev/null 2>&1; rc_is $? 2 'a plan that execs cannot become a passing run'
  { printf 'set -e\nroot="$(pwd)"\n( true )\n'; cat "$T/toy/plan-base.sh"; } > "$T/toy/plan-subs.sh"
  TMPDIR="$T/tmpd" bash "$SHMUTANT" run "$T/toy/plan-subs.sh" > /dev/null 2>&1; rc_is $? 1 'a plan with set -e, a command substitution and a subshell loads and runs normally'
  { cat "$T/toy/plan-base.sh"; printf 'trap "echo usr" USR1\n'; } > "$T/toy/plan-usr.sh"
  TMPDIR="$T/tmpd" bash "$SHMUTANT" run "$T/toy/plan-usr.sh" > /dev/null 2>&1; rc_is $? 1 'a plan may still trap other signals'
  eq "$(n_found "$T/tmpd" -mindepth 1)" 0 'no automatic workdir survives those load failures'
  # prepare leaves a read-only tree in the workdir and ends the subshell before the pool could
  # clean up: the automatic workdir is still removed.
  { cat "$T/toy/plan-base.sh"; printf 'prepare() { mkdir -p "$1/ro"; : > "$1/ro/f"; chmod 555 "$1/ro"; exit 0; }\n'; } > "$T/toy/plan-roexit.sh"
  TMPDIR="$T/tmpd" bash "$SHMUTANT" run "$T/toy/plan-roexit.sh" > /dev/null 2>&1; rc_is $? 2 'a prepare that exits is a harness error'
  eq "$(n_found "$T/tmpd" -mindepth 1)" 0 'the automatic workdir holding a read-only tree was removed after the early exit'
}

t_cli_interrupted_ends_its_workers_and_removes_its_workdir() {
  # TERM to the CLI while a row runs: the workers end with it, and the workdir it created is removed.
  # Every process of the run is recorded before the TERM (the plan subshell, its holder, the CLI's
  # sampler and the worker that marked `started`) and waited for before anything is judged. A run
  # that outlives its CLI fails here and is ended here, never left for the sweep (#42).
  mk_cli_toy
  mkdir -p "$T/tmpd"
  TMPDIR="$T/tmpd" bash "$SHMUTANT" run "$T/toy/plan-hang.sh" --timeout 0 --no-baseline > /dev/null 2>&1 & local cli=$!
  wait_for "$T/toy/started" || fail_ 'the run never started'; rm -f "$T/toy/started"
  _shmutant_snapshot "$cli" > "$T/run.ids"
  kill -TERM "$cli"; wait "$cli" 2>/dev/null
  run_gone "$T/run.ids" 'the interrupted run'
  [ -e "$T/toy/finished" ] && fail_ 'a worker outlived the CLI that was sent TERM'
  eq "$(n_found "$T/tmpd" -mindepth 1)" 0 'the interrupted CLI removed the workdir it created'
}

t_cli_interrupted_honours_the_keep_prepare_settled() {
  # TERM to the CLI while a row runs, after prepare settled SHMUTANT_KEEP: the workdir it created is
  # kept when prepare settled 1, and removed when prepare settled 0 under --keep, as an
  # uninterrupted run with that settled value would.
  mk_cli_toy
  mkdir -p "$T/tmpd"
  local cli
  sed 's/^prepare() {/prepare() { SHMUTANT_KEEP=1;/' "$T/toy/plan-hang.sh" > "$T/toy/plan-hang-keep.sh"
  TMPDIR="$T/tmpd" bash "$SHMUTANT" run "$T/toy/plan-hang-keep.sh" --timeout 0 --no-baseline > /dev/null 2>&1 & cli=$!
  wait_for "$T/toy/started" || fail_ 'the keep run never started'; rm -f "$T/toy/started"
  kill -TERM "$cli"; wait "$cli" 2>/dev/null
  sleep 4
  rm -f "$T/toy/finished"
  [ "$(find "$T/tmpd" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')" -ge 1 ] || fail_ 'SHMUTANT_KEEP=1 set by prepare was not honoured when the CLI was interrupted'
  rm -rf "$T/tmpd"/*
  # --keep on the command line, settled to 0 by prepare, then interrupted: the workdir the CLI
  # created is removed, as an uninterrupted run with that settled value would
  sed 's/^prepare() {/prepare() { SHMUTANT_KEEP=0;/' "$T/toy/plan-hang.sh" > "$T/toy/plan-hang-unkeep.sh"
  TMPDIR="$T/tmpd" bash "$SHMUTANT" run "$T/toy/plan-hang-unkeep.sh" --keep --timeout 0 --no-baseline > /dev/null 2>&1 & cli=$!
  wait_for "$T/toy/started" || fail_ 'the unkeep run never started'; rm -f "$T/toy/started"
  kill -TERM "$cli"; wait "$cli" 2>/dev/null
  sleep 4; rm -f "$T/toy/finished"
  eq "$(n_found "$T/tmpd" -mindepth 1 -maxdepth 1)" 0 'a workdir created under --keep that prepare settled to 0 is removed on an interrupt'
}

t_cli_interrupted_keeps_the_workdir_the_operator_or_plan_asked_for() {
  # TERM to the CLI with nothing settled to 0: SHMUTANT_KEEP=1 from the environment keeps the
  # workdir the CLI created whether the run was loading the plan, preparing or running a row, and so
  # does SHMUTANT_KEEP=1 assigned by the plan, interrupted during prepare. In a caller's workdir, an
  # interrupt leaves no marker file behind.
  mk_cli_toy
  mkdir -p "$T/tmpd"
  local cli
  sed 's/^prepare() {/prepare() { : > "$SHMUTANT_PLAN_DIR\/preparing"; sleep 3;/' "$T/toy/plan-hang.sh" > "$T/toy/plan-slow-prepare.sh"
  SHMUTANT_KEEP=1 TMPDIR="$T/tmpd" bash "$SHMUTANT" run "$T/toy/plan-slow-prepare.sh" --timeout 0 --no-baseline > /dev/null 2>&1 & cli=$!
  wait_for "$T/toy/preparing" || fail_ 'prepare never started'; rm -f "$T/toy/preparing"
  kill -TERM "$cli"; wait "$cli" 2>/dev/null
  [ "$(find "$T/tmpd" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')" -ge 1 ] || fail_ 'SHMUTANT_KEEP=1 in the environment was not honoured by an interrupt during prepare'
  rm -rf "$T/tmpd"/*
  # SHMUTANT_KEEP=1 in the environment, interrupted while the plan is still loading (before
  # anything could be reported): the decision was the operator's, and the workdir stays
  { printf ': > "$SHMUTANT_PLAN_DIR/loading"; sleep 3\n'; cat "$T/toy/plan-hang.sh"; } > "$T/toy/plan-slow-load.sh"
  SHMUTANT_KEEP=1 TMPDIR="$T/tmpd" bash "$SHMUTANT" run "$T/toy/plan-slow-load.sh" --timeout 0 --no-baseline > /dev/null 2>&1 & cli=$!
  wait_for "$T/toy/loading" || fail_ 'the plan never started loading'; rm -f "$T/toy/loading"
  kill -TERM "$cli"; wait "$cli" 2>/dev/null
  [ "$(find "$T/tmpd" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')" -ge 1 ] || fail_ 'SHMUTANT_KEEP=1 in the environment was not honoured by an interrupt during plan load'
  rm -rf "$T/tmpd"/*
  # SHMUTANT_KEEP=1 assigned by the plan at load time, interrupted while prepare is still running
  { printf 'SHMUTANT_KEEP=1\n'; cat "$T/toy/plan-slow-prepare.sh"; } > "$T/toy/plan-load-keep.sh"
  TMPDIR="$T/tmpd" bash "$SHMUTANT" run "$T/toy/plan-load-keep.sh" --timeout 0 --no-baseline > /dev/null 2>&1 & cli=$!
  wait_for "$T/toy/preparing" || fail_ 'prepare never started'; rm -f "$T/toy/preparing"
  kill -TERM "$cli"; wait "$cli" 2>/dev/null
  [ "$(find "$T/tmpd" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')" -ge 1 ] || fail_ 'SHMUTANT_KEEP=1 assigned by the plan at load was not honoured by an interrupt during prepare'
  rm -rf "$T/tmpd"/*
  # an interrupt in a caller-supplied workdir leaves no marker files behind
  mkdir -p "$T/mine"
  bash "$SHMUTANT" run "$T/toy/plan-hang.sh" --workdir "$T/mine" --timeout 0 --no-baseline > /dev/null 2>&1 & cli=$!
  wait_for "$T/toy/started" || fail_ 'the run never started'; rm -f "$T/toy/started"
  kill -TERM "$cli"; wait "$cli" 2>/dev/null
  sleep 4; rm -f "$T/toy/finished"
  eq "$(n_found "$T/mine" -maxdepth 1 -name '.done.*' -o -maxdepth 1 -name '.keep.*')" 0 'no completion or keep marker survives an interrupt in the caller'"'"'s workdir'
  SHMUTANT_KEEP=1 TMPDIR="$T/tmpd" bash "$SHMUTANT" run "$T/toy/plan-hang.sh" --timeout 0 --no-baseline > /dev/null 2>&1 & cli=$!
  wait_for "$T/toy/started" || fail_ 'the env-keep run never started'; rm -f "$T/toy/started"
  kill -TERM "$cli"; wait "$cli" 2>/dev/null
  sleep 4
  rm -f "$T/toy/finished"
  [ "$(find "$T/tmpd" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')" -ge 1 ] || fail_ 'with SHMUTANT_KEEP=1 the interrupted CLI still removed its workdir'
  rm -rf "$T/tmpd"/*
}

t_cli_never_removes_through_a_swapped_workdir_parent() {
  # the workdir's parent swapped for a link to a caller tree holding a directory of the same
  # name: the final cleanup may not remove through it
  # (the swap is two levels up: the workdir's own parent stays a real directory, reached
  # through the link, so only the pinned physical parent can tell)
  mk_cli_toy
  mkdir -p "$T/tmp2/nest/deeper" "$T/toy/theirs"
  cat > "$T/toy/plan-swap-parent.sh" <<'EOF'
prepare() { shmutant_copy_tree "$SHMUTANT_PLAN_DIR" "$1"; }
run() { local w; w="$(cd "$1/../.." && pwd -P)"; local up; up="$(dirname "$(dirname "$w")")"; mkdir -p "$SHMUTANT_PLAN_DIR/theirs/deeper/$(basename "$w")/keep"; mv "$up" "$up.moved"; ln -s "$SHMUTANT_PLAN_DIR/theirs" "$up"; bash "$1/test.sh"; }
shmutant_target lib.sh
shmutant_mut 'a' '$1 + $2' '$1 - $2' 'add-works'
EOF
  TMPDIR="$T/tmp2/nest/deeper" bash "$SHMUTANT" run "$T/toy/plan-swap-parent.sh" --no-baseline > /dev/null 2>"$T/e"
  [ "$(find "$T/toy/theirs" -name keep | wc -l | tr -d ' ')" -ge 1 ] || fail_ 'the caller tree behind a swapped workdir ancestor was removed by the CLI cleanup'
  has "$(cat "$T/e")" 'no longer the workdir this run created' 'the swap is reported'
  rm -f "$T/tmp2/nest"; mv "$T/tmp2/nest.moved" "$T/tmp2/nest" 2>/dev/null; rm -rf "$T/tmp2" "$T/toy/theirs"
}

t_cli_interrupted_ends_the_command_its_plan_execd_into() {
  # TERM to the CLI while its plan subshell has exec'd into a command: the CLI kills that command
  # instead of waiting for it to end, and the command does not outlive the run.
  mk_cli_toy
  mkdir -p "$T/tmpd"
  local cli
  # The command sleeps long and writes its own pid once the plan has execd into it, which this shell
  # records before the TERM: the interrupt meets the command, not a plan still loading, and the last
  # check waits on the record rather than on a fixed window.
  { cat "$T/toy/plan-base.sh"; printf 'exec bash -c %q _ %q %q\n' 'echo "$$" > "$2/execd.pid"; sleep 30; touch "$1/execd"' "$T/toy" "$T"; } > "$T/toy/plan-exec-hang.sh"
  TMPDIR="$T/tmpd" bash "$SHMUTANT" run "$T/toy/plan-exec-hang.sh" --timeout 0 > /dev/null 2>&1 & cli=$!
  note_written "$T/execd.id" "$T/execd.pid" || fail_ 'fixture: the plan never execd into its command'
  # Timed by nothing: a CLI that blocked on the command instead of killing it returns only once the
  # command has ended, and the command's last act is the marker.
  kill -TERM "$cli"; wait "$cli" 2>/dev/null
  [ -e "$T/toy/execd" ] && fail_ 'interrupting a CLI whose plan execd a command blocked instead of killing it'
  run_gone "$T/execd.id" 'the command the plan execd into, after the interrupted CLI'
  [ -e "$T/toy/execd" ] && fail_ 'the command the plan execd into outlived the interrupted CLI'
}

t_cli_keeps_plan_output_off_the_stream_and_paths_where_invoked() {
  # What a plan prints while it loads goes to stderr, never into the verdict stream; a relative
  # SHMUTANT_STREAM or TMPDIR means what it meant where the CLI was invoked, wherever the plan cds,
  # and a relative SHMUTANT_STREAM in a directory that does not exist there is refused.
  mk_cli_toy
  mkdir -p "$T/tmpd"
  { cat "$T/toy/plan-base.sh"; printf 'echo plan-says-hello\n'; } > "$T/toy/plan-chatty.sh"
  TMPDIR="$T/tmpd" bash "$SHMUTANT" run "$T/toy/plan-chatty.sh" > "$T/chatty.out" 2>"$T/chatty.err"
  hasnt "$(cat "$T/chatty.out")" 'plan-says-hello' 'what a plan prints while loading stays out of the verdict stream'
  has "$(cat "$T/chatty.err")" 'plan-says-hello' 'and reaches stderr instead'
  eq "$(grep -vc '^shmutant	1	' "$T/chatty.out")" 0 'every stdout line is a record'
  ( cd "$T" && TMPDIR="$T/tmpd" SHMUTANT_STREAM=missing/out.tsv bash "$SHMUTANT" run "$T/toy/plan-base.sh" > /dev/null 2>"$T/e" ); rc_is $? 2 'a relative SHMUTANT_STREAM in a missing directory is refused'
  has "$(cat "$T/e")" 'does not exist' 'says why'
  [ -e "$T/out.tsv" ] && fail_ 'the stream was re-based onto the wrong directory'
  printf "shmutant_mut 'survivor' '%%' '+' 'uncovered'\n" >> "$T/toy/plan.sh"
  { printf 'cd "$SHMUTANT_PLAN_DIR"\n'; cat "$T/toy/plan.sh"; } > "$T/toy/plan-cd.sh"
  ( cd "$T" && TMPDIR=tmpd SHMUTANT_STREAM=out.tsv bash "$SHMUTANT" run "$T/toy/plan-cd.sh" > /dev/null 2>&1 )
  [ -f "$T/out.tsv" ] || fail_ 'a relative SHMUTANT_STREAM was resolved after the plan changed directory'
  [ -e "$T/toy/out.tsv" ] && fail_ 'the stream landed relative to the plan directory'
  eq "$(n_found "$T/tmpd" -mindepth 1)" 0 'a relative TMPDIR workdir is resolved before the plan cds, and removed'
  [ -e "$T/toy/tmpd" ] && fail_ 'a second workdir was created relative to the plan directory'
}

t_cli_prints_usage_version_and_checksum() {
  # The commands besides run: usage for none and for an unknown one, help, the version marker, and
  # the digest of the file the CLI runs from, as the platform's own tool computes it.
  ( _shmutant_checksum "$T/does-not-exist" 2>/dev/null ); rc_is $? 2 'a digest that could not be computed is a failure, not an empty line'
  bash "$SHMUTANT" > /dev/null 2>&1; rc_is $? 2 'no command is usage'
  bash "$SHMUTANT" bogus > /dev/null 2>&1; rc_is $? 2 'an unknown command is usage'
  has "$(bash "$SHMUTANT" help)" 'usage:' 'help prints usage'
  eq "$(bash "$SHMUTANT" version)" "shmutant $SHMUTANT_VERSION" 'version prints the marker'
  eq "$(bash "$SHMUTANT" checksum)" "$(_shmutant_checksum "$SHMUTANT")" 'checksum hashes the file it runs from'
  case "$(bash "$SHMUTANT" checksum)" in
    [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]*) ;;
    *) fail_ 'checksum is not a hex digest' ;;
  esac
  local platform
  if command -v sha256sum > /dev/null 2>&1; then platform="$(sha256sum "$SHMUTANT" | awk '{print $1}')"
  else platform="$(shasum -a 256 "$SHMUTANT" | awk '{print $1}')"; fi
  eq "$(_shmutant_checksum "$SHMUTANT")" "$platform" 'checksum agrees with the platform tool'
}

# --- the sweep ---------------------------------------------------------------------------------

t_suite_sweeps_what_a_unit_leaves_behind() {
  # A copy of this suite with four extra units, each run alone. A process a unit leaves behind
  # turns the unit red, is counted, and is gone, whichever way it was left: in a group of its own
  # (the EXIT trap sees it), across an early exit (so does the trap), or reparented before the
  # unit ended (only the sampler saw it). That one holds its leftover until the sampler has recorded
  # it. Under UNSAMPLED, set where the copy's sampler is made to record nothing, it holds it until the
  # sampler has ended instead: what the sampler reports depends on the unit still running then.
  # The leftovers write nowhere: one holding the capture's pipe would make `$(…)` wait for it to
  # end by itself, and the check that it was killed could then never fail.
  [ "$(tail -n 1 "$here/run.sh")" = 'main "$@"' ] || { fail_ 'run.sh no longer ends with main "$@"'; return; }
  # A copy's unit whose leftovers its sweep cannot show gone keeps its directory: the copies make
  # theirs in this unit's, which the runner removes.
  mkdir "$T/tmp" && export TMPDIR="$T/tmp" || { fail_ 'fixture: could not make the copies'"'"' TMPDIR'; return; }
  # t_zz_reparents waits on the copy's sampler through this mirror (seen_by_sampler).
  export SAMPLE_MIRROR="$T/sampled"
  mkdir -p "$T/suite/test"
  cp -- "$SHMUTANT" "$T/suite/shmutant.sh"
  # The units below are written as source, so this directory goes into them quoted for the shell.
  local qt; printf -v qt '%q' "$T"
  { sed '$d' "$here/run.sh"
    cat <<EOF
  t_zz_leaks() { set -m; sleep 30 > /dev/null 2>&1 & echo \$! > $qt/leaks.pid; set +m; }
  t_zz_leaks_then_exits() { sleep 30 > /dev/null 2>&1 & echo \$! > $qt/leaks_then_exits.pid; printf '%s\n' "\$T" > $qt/leaks_then_exits.dir; exit 0; }
  t_zz_unrecordable() {
    printf '%s\n' "\$T" > $qt/unrecordable.dir; exec {SWEEP_FINAL_FD}>&-
    if [ "\${STRICT:-}" = readonly ]; then readonly recorded=7 removed=1 rc=0
    elif [ -n "\${STRICT:-}" ]; then set -euC -o pipefail; IFS=:; shopt -s nocasematch extglob; readonly recorded=7 removed=1 rc=0; exec 1< /dev/null; fi
  }
  t_zz_undeletable() { printf '%s\n' "\$T" > $qt/undeletable.dir; make_unremovable "\$T/held" && printf '%s\n' "\$UNREMOVABLE_HOW" > $qt/undeletable.how; true; }
  t_zz_reparents() { ( sleep 30 > /dev/null 2>&1 & echo \$! > $qt/reparents.pid; if [ -z "\${UNSAMPLED:-}" ]; then seen_by_sampler \$!; else sampling_ended || { echo 'fixture: the sampler never ended'; exit 1; }; fi ) || _failed=1; sleep 0.3; }
  late_await() { local i; for (( i = 0; i < 200; i++ )); do command -p grep -qx "\$1" $qt/late_reparents.log 2>/dev/null && return 0; sleep 0.05; done; fail_ "the sampler never logged \$1"; return 1; }
  late_identity() {
    local n i
    if [ -s $qt/late_reparents.flag ] && [ "\$2" = "\$(cat $qt/late_reparents.flag)" ]; then
      printf 'failed\n' >> $qt/late_reparents.log
      n="\$(command -p grep -cx failed $qt/late_reparents.log)"
      if [ "\$n" = "\$1" ]; then
        printf 'stalled\n' >> $qt/late_reparents.log
        for (( i = 0; i < 200; i++ )); do kill -0 "\$2" 2>/dev/null || { printf 'released\n' >> $qt/late_reparents.log; break; }; command -p sleep 0.05; done
      fi
      return 1
    fi
    _real_identity "\$2" || return 1
    printf 'read\n' >> $qt/late_reparents.log
    [ "\$(command -p grep -cx read $qt/late_reparents.log)" != 2 ] || printf 'sampling\n' >> $qt/late_reparents.log
  }
  t_zz_late_reparents() { late_await sampling && printf '%s\n' "\$BASHPID" > $qt/late_reparents.flag && late_await stalled && ( sleep 30 > /dev/null 2>&1 & echo \$! > $qt/late_reparents.pid ); }
  t_zz_clean() { sleep 0.2 & wait; }
EOF
    mirror_samples
    printf '%s\n' 'main "$@"'
  } > "$T/suite/test/run.sh"
  local out c pid hold unverified dir rc
  for c in leaks leaks_then_exits reparents; do
    out="$(SHMUTANT_SELECT="t_zz_$c" bash "$T/suite/test/run.sh" 2>&1)"; rc_is $? 1 "t_zz_$c leaves a process behind and fails the suite"
    has "$out" "FAIL: t_zz_$c: 1 process(es) outlived the unit" "t_zz_$c is named with the count"
    has "$out" '1 leftover process(es) swept' "t_zz_$c: the summary reports the count swept"
    hasnt "$out" 'fixture: ' "t_zz_$c: its fixture held"
    pid="$(cat "$T/$c.pid" 2>/dev/null)"
    [ -n "$pid" ] || { fail_ "t_zz_$c never started its leftover"; continue; }
    case "$out" in *"t_zz_$c: left behind (pid ppid stat args):"$'\n'"  $pid "*' sleep 30'*) ;; *) fail_ "t_zz_$c: its leftover was not listed by pid and command" ;; esac
    wait_gone "$pid" || { fail_ "the leftover of t_zz_$c survived the sweep"; kill -KILL "$pid" 2>/dev/null; }
  done
  # A relative TMPDIR: the unit changes into its own directory before its EXIT trap snapshots, and
  # its directory is still found and removed from where the suite ran.
  mkdir -p "$T/reltmp"; rm -f "$T/leaks_then_exits.pid" "$T/leaks_then_exits.dir"
  out="$( cd "$T" && TMPDIR=reltmp SHMUTANT_SELECT=t_zz_leaks_then_exits bash "$T/suite/test/run.sh" 2>&1 )"; rc_is $? 1 'with a relative TMPDIR, a unit that leaves a process and exits still fails'
  has "$out" 'FAIL: t_zz_leaks_then_exits: 1 process(es) outlived the unit' 'and its leftover is counted'
  # and its own directory, removed by that trap, really goes: a relative one is read from where the suite ran
  dir="$(cat "$T/leaks_then_exits.dir" 2>/dev/null)"
  case "$dir" in /*|'') ;; *) dir="$T/$dir" ;; esac
  if [ -z "$dir" ]; then fail_ "with a relative TMPDIR the unit never recorded its directory: [$out]"
  elif [ -e "$dir" ]; then fail_ 'with a relative TMPDIR the unit'"'"'s directory was left behind, its removal reported as done'; fi
  pid="$(cat "$T/leaks_then_exits.pid" 2>/dev/null)"
  [ -z "$pid" ] || wait_gone "$pid" || { fail_ 'with a relative TMPDIR the leftover survived the sweep'; kill -KILL "$pid" 2>/dev/null; }
  # The process-state query failing must not clear a leftover: nothing then proves it gone. A copy
  # whose only failing command is that query still sweeps the leak.
  mkdir -p "$T/suite-nostat/test"
  cp -- "$SHMUTANT" "$T/suite-nostat/shmutant.sh"
  { sed '$d' "$T/suite/test/run.sh"
    printf '%s\n' 'command() { case "$*" in *stat=*) return 1 ;; esac; builtin command "$@"; }' 'main "$@"'
  } > "$T/suite-nostat/test/run.sh"
  rm -f "$T/leaks_then_exits.pid"
  out="$(SHMUTANT_SELECT=t_zz_leaks_then_exits bash "$T/suite-nostat/test/run.sh" 2>&1)"; rc_is $? 1 'with the process-state query failing, a leftover is still swept'
  has "$out" 'FAIL: t_zz_leaks_then_exits: 1 process(es) outlived the unit' 'and it is counted'
  pid="$(cat "$T/leaks_then_exits.pid" 2>/dev/null)"
  [ -z "$pid" ] || wait_gone "$pid" || { fail_ 'with the process-state query failing, the leftover survived the sweep'; kill -KILL "$pid" 2>/dev/null; }
  # Fails one of main's or the sweep's own writes, picked by its format (NOWRITE), once its redirection has opened:
  # a `>` has already truncated. Every other printf is the builtin's.
  local nowrite='printf() { case "${FUNCNAME[1]}" in main|sweep_unit) [ "$1" != "${NOWRITE:-}" ] || return 1 ;; esac; builtin printf "$@"; }'
  # A leftover the kill does not reach is not reported as swept: the sweep checks what died.
  mkdir -p "$T/suite-nokill/test"
  cp -- "$SHMUTANT" "$T/suite-nokill/shmutant.sh"
  { sed '$d' "$T/suite/test/run.sh"
    printf '%s\n' '_shmutant_kill_tree_twice() { return 0; }' 'main "$@"'
  } > "$T/suite-nokill/test/run.sh"
  rm -f "$T/leaks_then_exits.pid"
  out="$(SHMUTANT_SELECT=t_zz_leaks_then_exits bash "$T/suite-nokill/test/run.sh" 2>&1)"; rc_is $? 1 'a leftover the kill did not reach still fails the unit'
  has "$out" 'FAIL: t_zz_leaks_then_exits: 1 process(es) outlived the unit and could not be killed' 'and is reported as not killed'
  has "$out" '0 leftover process(es) swept' 'and is not counted as swept'
  pid="$(cat "$T/leaks_then_exits.pid" 2>/dev/null)"
  [ -z "$pid" ] || { kill -KILL "$pid" 2>/dev/null; wait_gone "$pid"; }
  # The sweep's own files are made by mktemp and written with `>>`: under a noclobber the suite
  # inherited, a leftover is still swept, frozen, killed and checked gone.
  rm -f "$T/leaks_then_exits.pid"
  out="$(env SHELLOPTS=noclobber SHMUTANT_SELECT=t_zz_leaks_then_exits bash "$T/suite/test/run.sh" 2>&1)"; rc_is $? 1 'under an inherited noclobber, a unit that leaves a process fails the suite, not the harness'
  has "$out" 'FAIL: t_zz_leaks_then_exits: 1 process(es) outlived the unit and were killed' 'and its leftover is swept under noclobber'
  pid="$(cat "$T/leaks_then_exits.pid" 2>/dev/null)"
  [ -n "$pid" ] || fail_ "under noclobber t_zz_leaks_then_exits never started its leftover: [$out]"
  [ -z "$pid" ] || wait_gone "$pid" || { fail_ 'under noclobber the leftover survived the sweep'; kill -KILL "$pid" 2>/dev/null; }
  # A sampler that cannot read the unit's identity samples nothing: that is reported, not passed.
  mkdir -p "$T/suite-nosampler/test"
  cp -- "$SHMUTANT" "$T/suite-nosampler/shmutant.sh"
  { sed '$d' "$T/suite/test/run.sh"
    printf '%s\n' 'eval "_real_identity() $(declare -f _shmutant_identity | sed 1d)"' \
      '_shmutant_identity() { if [ "${FUNCNAME[1]}" = sample_unit ]; then return 1; fi; _real_identity "$@"; }' 'main "$@"'
  } > "$T/suite-nosampler/test/run.sh"
  rm -f "$T/reparents.pid"
  out="$(UNSAMPLED=1 SHMUTANT_SELECT=t_zz_reparents bash "$T/suite-nosampler/test/run.sh" 2>&1)"; rc_is $? 1 'a unit whose sampler could not start fails'
  hasnt "$out" 'fixture: ' 'its t_zz_reparents fixture held'
  has "$out" 'FAIL: t_zz_reparents: the descendant sampler could not start' 'and says why'
  pid="$(cat "$T/reparents.pid" 2>/dev/null)"
  [ -z "$pid" ] || { kill -KILL "$pid" 2>/dev/null; wait_gone "$pid"; }
  # A freeze that never settles leaves what escaped it unverified: that is reported, not accepted.
  mkdir -p "$T/suite-unsettled/test"
  cp -- "$SHMUTANT" "$T/suite-unsettled/shmutant.sh"
  { sed '$d' "$T/suite/test/run.sh"
    printf '%s\n' '_shmutant_freeze_from() { SHMUTANT_FREEZE_UNSETTLED=1; }' 'main "$@"'
  } > "$T/suite-unsettled/test/run.sh"
  rm -f "$T/leaks_then_exits.pid"
  out="$(SHMUTANT_SELECT=t_zz_leaks_then_exits bash "$T/suite-unsettled/test/run.sh" 2>&1)"; rc_is $? 1 'a sweep whose freeze never settled fails the unit'
  has "$out" 'FAIL: t_zz_leaks_then_exits: its leftovers kept forking through every freeze pass' 'and says so'
  pid="$(cat "$T/leaks_then_exits.pid" 2>/dev/null)"
  [ -z "$pid" ] || { kill -KILL "$pid" 2>/dev/null; wait_gone "$pid"; }
  # A process table the sampling cannot read records nothing: that is unverified, never clean.
  mkdir -p "$T/suite-nosnapshot/test"
  cp -- "$SHMUTANT" "$T/suite-nosnapshot/shmutant.sh"
  { sed '$d' "$T/suite/test/run.sh"
    printf '%s\n' '_shmutant_descendants_started() { return 1; }' 'main "$@"'
  } > "$T/suite-nosnapshot/test/run.sh"
  rm -f "$T/leaks.pid"
  out="$(SHMUTANT_SELECT=t_zz_leaks bash "$T/suite-nosnapshot/test/run.sh" 2>&1)"; rc_is $? 1 'a unit whose descendants could not be listed fails'
  has "$out" 'FAIL: t_zz_leaks: the process table could not be read' 'and its leftovers are reported unverified'
  pid="$(cat "$T/leaks.pid" 2>/dev/null)"
  [ -z "$pid" ] || { kill -KILL "$pid" 2>/dev/null; wait_gone "$pid"; }
  # An identity the sampler can no longer read later in the unit is retried, then recorded as
  # unverified: a sampler that stopped silently would miss what the rest of the unit leaves behind.
  # No sleep times it: the sampler's reads are logged, the unit flags itself once the sampler is in
  # its loop, and it leaves its process once the sampler is held in the flagged read under test. That
  # read logs `released` only once it has seen the unit end, and each case requires the line: a hold
  # that expired with the unit alive tests nothing. Here it is the 11th, the first and ten retries.
  mkdir -p "$T/suite-latesampler/test"
  cp -- "$SHMUTANT" "$T/suite-latesampler/shmutant.sh"
  { sed '$d' "$T/suite/test/run.sh"
    printf '%s\n' 'eval "_real_identity() $(declare -f _shmutant_identity | sed 1d)"' \
      '_shmutant_identity() { if [ "${FUNCNAME[1]}" = sample_unit ]; then late_identity 11 "$1"; else _real_identity "$@"; fi; }' 'main "$@"'
  } > "$T/suite-latesampler/test/run.sh"
  rm -f "$T/late_reparents.pid" "$T/late_reparents.flag" "$T/late_reparents.log" || { fail_ 'could not reset the late-sampler records'; return; }
  out="$(SHMUTANT_SELECT=t_zz_late_reparents bash "$T/suite-latesampler/test/run.sh" 2>&1)"; rc_is $? 1 'a unit whose identity the sampler can no longer read fails'
  has "$out" 'FAIL: t_zz_late_reparents: the process table could not be read' 'and its leftovers are reported unverified'
  pid="$(cat "$T/late_reparents.pid" 2>/dev/null)"
  [ -n "$pid" ] || fail_ "the late-sampler unit never left its process, so its handshake with the sampler did not complete: [$out]"
  command -p grep -qx released "$T/late_reparents.log" 2>/dev/null || fail_ "the late-sampler read held for the test never saw the unit end: [$out]"
  [ -z "$pid" ] || { kill -KILL "$pid" 2>/dev/null; wait_gone "$pid"; }
  # The same, held in the second read (a loaded host): the unit ends while the sampler is still
  # retrying, and a read that already failed while it ran leaves the rest of it unverified.
  mkdir -p "$T/suite-slowsampler/test"
  cp -- "$SHMUTANT" "$T/suite-slowsampler/shmutant.sh"
  { sed '$d' "$T/suite/test/run.sh"
    printf '%s\n' 'eval "_real_identity() $(declare -f _shmutant_identity | sed 1d)"' \
      '_shmutant_identity() { if [ "${FUNCNAME[1]}" = sample_unit ]; then late_identity 2 "$1"; else _real_identity "$@"; fi; }' 'main "$@"'
  } > "$T/suite-slowsampler/test/run.sh"
  rm -f "$T/late_reparents.pid" "$T/late_reparents.flag" "$T/late_reparents.log" || { fail_ 'could not reset the slow-sampler records'; return; }
  out="$(SHMUTANT_SELECT=t_zz_late_reparents bash "$T/suite-slowsampler/test/run.sh" 2>&1)"; rc_is $? 1 'a unit that ends while its failing identity reads are retried fails'
  has "$out" 'FAIL: t_zz_late_reparents: the process table could not be read' 'and its leftovers are reported unverified'
  pid="$(cat "$T/late_reparents.pid" 2>/dev/null)"
  [ -n "$pid" ] || fail_ "the slow-sampler unit never left its process, so its handshake with the sampler did not complete: [$out]"
  command -p grep -qx released "$T/late_reparents.log" 2>/dev/null || fail_ "the slow-sampler read held for the test never saw the unit end: [$out]"
  [ -z "$pid" ] || { kill -KILL "$pid" 2>/dev/null; wait_gone "$pid"; }
  # Both again with the sampler's own writes failing (its output opened read-only) while its samples
  # still reach the record, as they must for it to get that far: an unverified it owes but cannot
  # write fails the unit, never reads as a clean sample.
  mkdir -p "$T/suite-nowrite/test"
  cp -- "$SHMUTANT" "$T/suite-nowrite/shmutant.sh"
  { sed '$d' "$T/suite/test/run.sh"
    printf '%s\n' 'eval "_real_identity() $(declare -f _shmutant_identity | sed 1d)"' \
      'eval "_real_sample_unit() $(declare -f sample_unit | sed 1d)"' \
      'eval "_real_unit_snapshot() $(declare -f unit_snapshot | sed 1d)"' \
      'sample_unit() { exec {SAMPLED}>&1; _real_sample_unit "$@" 1< /dev/null; }' \
      'unit_snapshot() { if [ "${FUNCNAME[1]}" = _real_sample_unit ]; then _real_unit_snapshot "$@" >&"$SAMPLED"; else _real_unit_snapshot "$@"; fi; }' \
      '_shmutant_identity() { if [ "${FUNCNAME[1]}" = _real_sample_unit ]; then late_identity "$LATE_HOLD" "$1"; else _real_identity "$@"; fi; }' 'main "$@"'
  } > "$T/suite-nowrite/test/run.sh"
  for hold in 11 2; do
    rm -f "$T/late_reparents.pid" "$T/late_reparents.flag" "$T/late_reparents.log" || { fail_ 'could not reset the unwritable-sampler records'; return; }
    out="$(LATE_HOLD="$hold" SHMUTANT_SELECT=t_zz_late_reparents bash "$T/suite-nowrite/test/run.sh" 2>&1)"; rc_is $? 1 "a sampler that cannot write the unverified owed after read $hold fails the unit"
    has "$out" 'FAIL: t_zz_late_reparents: the descendant sampler stopped abnormally (status 1)' "and says so after read $hold"
    pid="$(cat "$T/late_reparents.pid" 2>/dev/null)"
    [ -n "$pid" ] || fail_ "the unwritable-sampler unit (read $hold) never left its process, so its handshake with the sampler did not complete: [$out]"
    command -p grep -qx released "$T/late_reparents.log" 2>/dev/null || fail_ "the unwritable-sampler read $hold, held for the test, never saw the unit end: [$out]"
    [ -z "$pid" ] || { kill -KILL "$pid" 2>/dev/null; wait_gone "$pid"; }
  done
  # A snapshot that cannot be written (its output opened read-only) fails the unit from either
  # caller, for a sample and for an `unverified` alike: the sampler stops abnormally, and the EXIT
  # trap fails a unit that was leaving with status 0. What that snapshot would have named may still
  # run, so the runner leaves that unit's directory in place, and says so.
  mkdir -p "$T/suite-snapnowrite/test"
  cp -- "$SHMUTANT" "$T/suite-snapnowrite/shmutant.sh"
  { sed '$d' "$T/suite/test/run.sh"
    printf '%s\n' 'eval "_real_unit_snapshot() $(declare -f unit_snapshot | sed 1d)"' \
      'unit_snapshot() {' \
      '  [ "${FUNCNAME[1]}" = "${NOWRITE_IN:-}" ] || { _real_unit_snapshot "$@"; return; }' \
      '  if [ -n "${NOWRITE_UNVERIFIED:-}" ]; then ( _shmutant_descendants_started() { return 1; }; _real_unit_snapshot "$@" ) 1< /dev/null; else _real_unit_snapshot "$@" 1< /dev/null; fi' \
      '}' 'main "$@"'
  } > "$T/suite-snapnowrite/test/run.sh"
  for unverified in '' 1; do
    rm -f "$T/reparents.pid"
    out="$(NOWRITE_IN=sample_unit NOWRITE_UNVERIFIED="$unverified" UNSAMPLED=1 SHMUTANT_SELECT=t_zz_reparents bash "$T/suite-snapnowrite/test/run.sh" 2>&1)"; rc_is $? 1 "a sampler that cannot write its snapshot fails the unit (unverified=[$unverified])"
    hasnt "$out" 'fixture: ' 'its t_zz_reparents fixture held'
    has "$out" 'FAIL: t_zz_reparents: the descendant sampler stopped abnormally (status 1)' "and says so (unverified=[$unverified])"
    pid="$(cat "$T/reparents.pid" 2>/dev/null)"
    [ -z "$pid" ] || { kill -KILL "$pid" 2>/dev/null; wait_gone "$pid"; }
    rm -f "$T/leaks_then_exits.pid" "$T/leaks_then_exits.dir"
    out="$(NOWRITE_IN=unit_finish NOWRITE_UNVERIFIED="$unverified" SHMUTANT_SELECT=t_zz_leaks_then_exits bash "$T/suite-snapnowrite/test/run.sh" 2>&1)"; rc_is $? 1 "a unit exiting 0 whose last snapshot cannot be written fails (unverified=[$unverified])"
    has "$out" 'FAIL: t_zz_leaks_then_exits: its last snapshot could not be written to the sweep record' "and says so (unverified=[$unverified])"
    dir="$(cat "$T/leaks_then_exits.dir" 2>/dev/null)"
    if [ -z "$dir" ]; then fail_ "the unit never recorded its directory: [$out]"
    elif [ ! -d "$dir" ]; then fail_ "the directory of a unit whose last snapshot could not be written was removed (unverified=[$unverified])"
    else has "$out" "its directory $dir was left in place" "and its directory is left in place, and named (unverified=[$unverified])"; fi
    pid="$(cat "$T/leaks_then_exits.pid" 2>/dev/null)"
    [ -z "$pid" ] || { kill -KILL "$pid" 2>/dev/null; wait_gone "$pid"; }
  done
  # A unit may close the descriptor its last snapshot goes to: its trap's write then fails, which
  # fails the unit, and the runner, finding no `done` on that channel, says so itself and leaves the
  # directory in place. No notice the unit could have failed to send is needed for that.
  rm -f "$T/unrecordable.dir"
  out="$(SHMUTANT_SELECT=t_zz_unrecordable bash "$T/suite/test/run.sh" 2>&1)"; rc_is $? 1 'a unit whose sweep record cannot be opened as it exits fails'
  has "$out" 'FAIL: t_zz_unrecordable: its last snapshot could not be written to the sweep record' 'and says so'
  has "$out" 'FAIL: t_zz_unrecordable: its last snapshot did not reach the runner whole' 'and the runner says so itself'
  dir="$(cat "$T/unrecordable.dir" 2>/dev/null)"
  if [ -z "$dir" ]; then fail_ "the unrecordable unit never recorded its directory: [$out]"
  elif [ ! -d "$dir" ]; then fail_ 'the directory of a unit whose sweep record could not be opened was removed'
  else has "$out" "its directory $dir was left in place" 'and its directory is left in place, and named'; fi
  # The trap runs under whatever the unit turned on: names it made readonly, alone, and then with
  # errexit, nounset, noclobber, pipefail, its own IFS and case matching, and an output the failure
  # cannot even be printed to. Either way the unit still fails, the runner says why, and the
  # directory is left in place.
  for c in readonly 1; do
    rm -f "$T/unrecordable.dir"
    out="$(STRICT="$c" SHMUTANT_SELECT=t_zz_unrecordable bash "$T/suite/test/run.sh" 2>&1)"; rc_is $? 1 "a unit whose sweep record cannot be opened fails under the options it set ($c)"
    has "$out" 'run.sh: 1 unit(s) ran, 1 failed,' "and is counted as failed ($c)"
    has "$out" 'FAIL: t_zz_unrecordable: its last snapshot did not reach the runner whole' "and the runner says why ($c)"
    dir="$(cat "$T/unrecordable.dir" 2>/dev/null)"
    if [ -z "$dir" ]; then fail_ "the strict unrecordable unit never recorded its directory ($c): [$out]"
    elif [ ! -d "$dir" ]; then fail_ "under the options the unit set ($c), the directory of a unit whose record could not be opened was removed"; fi
  done
  # A directory the runner cannot remove (it holds one this user cannot delete) fails the unit too.
  rm -f "$T/undeletable.dir" "$T/undeletable.how"
  rc=0; out="$(SHMUTANT_SELECT=t_zz_undeletable bash "$T/suite/test/run.sh" 2>&1)" || rc=$?
  dir="$(cat "$T/undeletable.dir" 2>/dev/null)"
  if [ -z "$dir" ]; then fail_ "the undeletable unit never recorded its directory: [$out]"
  elif [ ! -s "$T/undeletable.how" ]; then echo "note: $_unit: no way to make a directory unremovable here; the undeletable case was skipped"
  else
    rc_is "$rc" 1 'a unit whose directory cannot be removed fails'
    has "$out" "FAIL: t_zz_undeletable: its directory $dir could not be removed" 'and names it'
    UNREMOVABLE_HOW="$(cat "$T/undeletable.how")" unmake_unremovable "$dir/held"; rm -rf -- "$dir"
  fi
  # A unit that cannot read its own identity hands the sampler nothing to check; a sampler that
  # then starts only after the unit has ended records nothing either. The unit itself says so.
  # NOOPEN closes the descriptor that mark is written to, from the unit's own shell (its identity
  # retries sleep there), so only that write sees it.
  mkdir -p "$T/suite-noid/test"
  cp -- "$SHMUTANT" "$T/suite-noid/shmutant.sh"
  { sed '$d' "$T/suite/test/run.sh"
    printf '%s\n' 'eval "_real_identity() $(declare -f _shmutant_identity | sed 1d)"' \
      '_shmutant_identity() { [ "$1" = "$$" ] || return 1; _real_identity "$@"; }' \
      'sample_unit() { return 0; }' "$nowrite" \
      'command() { [ "${FUNCNAME[1]}:$*" != "main:-p sleep 0.05" ] || [ -z "${NOOPEN:-}" ] || exec {SWEEP_FINAL_FD}>&-; builtin command "$@"; }' 'main "$@"'
  } > "$T/suite-noid/test/run.sh"
  rm -f "$T/reparents.pid"
  out="$(UNSAMPLED=1 SHMUTANT_SELECT=t_zz_reparents bash "$T/suite-noid/test/run.sh" 2>&1)"; rc_is $? 1 'a unit that could not read its own identity fails'
  hasnt "$out" 'fixture: ' 'its t_zz_reparents fixture held'
  has "$out" 'FAIL: t_zz_reparents: the process table could not be read' 'and its leftovers are reported unverified'
  pid="$(cat "$T/reparents.pid" 2>/dev/null)"
  [ -z "$pid" ] || { kill -KILL "$pid" 2>/dev/null; wait_gone "$pid"; }
  # The same with that mark lost (its write failing, or its descriptor closed):
  # nothing would then show what the unit left behind, so it is not run at all.
  for c in 'NOWRITE=unverified\n' NOOPEN=1; do
    rm -f "$T/reparents.pid" || { fail_ 'could not reset the leftover record'; return; }
    out="$(env "$c" UNSAMPLED=1 SHMUTANT_SELECT=t_zz_reparents bash "$T/suite-noid/test/run.sh" 2>&1)"; rc_is $? 1 "a unit whose unverified mark could not be written fails ($c)"
    hasnt "$out" 'fixture: ' 'its t_zz_reparents fixture held'
    has "$out" 'FAIL: t_zz_reparents: its own identity could not be read and the sweep record could not say so, so it was not run' "and says why ($c)"
    pid="$(cat "$T/reparents.pid" 2>/dev/null)"
    [ -z "$pid" ] || { kill -KILL "$pid" 2>/dev/null; wait_gone "$pid"; fail_ "a unit whose unverified mark could not be written still ran ($c)"; }
  done
  # A unit that cannot hand its pid to the sampler is not run either: the sampler, still unblocked
  # and reaped, would have sampled nothing, and what the unit reparented would pass unseen.
  mkdir -p "$T/suite-nohandshake/test"
  cp -- "$SHMUTANT" "$T/suite-nohandshake/shmutant.sh"
  { sed '$d' "$T/suite/test/run.sh"
    printf '%s\n' "$nowrite" 'main "$@"'
  } > "$T/suite-nohandshake/test/run.sh"
  rm -f "$T/reparents.pid" || { fail_ 'could not reset the leftover record'; return; }
  out="$(NOWRITE='%s %s\n' UNSAMPLED=1 SHMUTANT_SELECT=t_zz_reparents bash "$T/suite-nohandshake/test/run.sh" 2>&1)"; rc_is $? 1 'a unit whose pid could not be handed to the sampler fails'
  hasnt "$out" 'fixture: ' 'its t_zz_reparents fixture held'
  has "$out" 'FAIL: t_zz_reparents: its pid could not be handed to the descendant sampler, so it was not run' 'and says why'
  has "$out" 'run.sh: 1 unit(s) ran, 1 failed, 0 leftover process(es) swept' 'and the run still ends with its summary'
  hasnt "$out" 'the descendant sampler stopped abnormally' 'its sampler ended cleanly'
  pid="$(cat "$T/reparents.pid" 2>/dev/null)"
  [ -z "$pid" ] || { kill -KILL "$pid" 2>/dev/null; wait_gone "$pid"; fail_ 'a unit whose pid could not be handed to the sampler still ran'; }
  # A set-up of the sweep that fails part way (its channels cannot be made) is a harness failure
  # before the unit runs, and leaves none of the sweep's files behind.
  mkdir -p "$T/suite-nofifo/test"
  cp -- "$SHMUTANT" "$T/suite-nofifo/shmutant.sh"
  { sed '$d' "$T/suite/test/run.sh"
    printf '%s\n' 'command() { [ "${1:-} ${2:-}" != "-p mkfifo" ] || return 1; builtin command "$@"; }' 'main "$@"'
  } > "$T/suite-nofifo/test/run.sh"
  out="$(SHMUTANT_SELECT=t_zz_clean bash "$T/suite-nofifo/test/run.sh" 2>&1)"; rc_is $? 2 'a sweep that cannot be set up is a harness failure'
  has "$out" 'run.sh: cannot set up the sweep for t_zz_clean' 'and says so'
  eq "$(n_found "$TMPDIR" -mindepth 1 -maxdepth 1 \( -name 'shmutant-chan.*' -o -name 'shmutant-seen.*' -o -name 'shmutant-final.*' -o -name 'shmutant-unsettled.*' \))" 0 'and leaves no file of the sweep'"'"'s behind'
  # Sent TERM in the middle of that set-up (its channels just made, their names not yet removed),
  # the suite finishes it before it ends by the signal, so no name of the sweep's is left behind.
  mkdir -p "$T/suite-setupterm/test"
  cp -- "$SHMUTANT" "$T/suite-setupterm/shmutant.sh"
  { sed '$d' "$T/suite/test/run.sh"
    printf '%s\n' 'command() { if [ "${1:-} ${2:-}" = "-p mkfifo" ]; then builtin command "$@"; local r=$?; builtin kill -TERM "$$"; return "$r"; fi; builtin command "$@"; }' 'main "$@"'
  } > "$T/suite-setupterm/test/run.sh"
  rc=0; { SHMUTANT_SELECT=t_zz_clean bash "$T/suite-setupterm/test/run.sh" > /dev/null 2>&1; } 2>/dev/null || rc=$?
  rc_is "$rc" 143 'the suite sent TERM as it sets up the sweep ends by TERM'
  eq "$(n_found "$TMPDIR" -mindepth 1 -maxdepth 1 \( -name 'shmutant-chan.*' -o -name 'shmutant-seen.*' -o -name 'shmutant-final.*' -o -name 'shmutant-unsettled.*' \))" 0 'and leaves no file of the sweep'"'"'s behind'
  # A sampler that ends abnormally (killed from outside) stopped recording: that is unverified too.
  mkdir -p "$T/suite-killedsampler/test"
  cp -- "$SHMUTANT" "$T/suite-killedsampler/shmutant.sh"
  { sed '$d' "$T/suite/test/run.sh"
    printf '%s\n' 'sample_unit() { kill -KILL "$BASHPID"; }' 'main "$@"'
  } > "$T/suite-killedsampler/test/run.sh"
  rm -f "$T/reparents.pid"
  out="$(UNSAMPLED=1 SHMUTANT_SELECT=t_zz_reparents bash "$T/suite-killedsampler/test/run.sh" 2>&1)"; rc_is $? 1 'a unit whose sampler was killed fails'
  hasnt "$out" 'fixture: ' 'its t_zz_reparents fixture held'
  has "$out" 'FAIL: t_zz_reparents: the descendant sampler stopped abnormally' 'and says so'
  pid="$(cat "$T/reparents.pid" 2>/dev/null)"
  [ -z "$pid" ] || { kill -KILL "$pid" 2>/dev/null; wait_gone "$pid"; }
  out="$(SHMUTANT_SELECT=t_zz_clean bash "$T/suite/test/run.sh" 2>&1)"; rc_is $? 0 'a unit that waits for its children passes'
  has "$out" '0 leftover process(es) swept' 'a clean unit reports zero'
  hasnt "$out" 'FAIL' 'and nothing is failed'
}

t_suite_runs_each_unit_in_a_process_group_of_its_own() {
  # A copy of this suite with extra units. What a unit strands is never in the suite's own process
  # group, so a sweep that freezes and kills it cannot hang up the suite (D8): the copy's sweep kills
  # each target alone, a pause between, the first of two frozen leftovers ending while the second is
  # still stopped. A TERM, INT or HUP to the suite ends the unit it is running before the suite ends by
  # it, a second one included: a unit handling it gets three seconds, one ignoring it is then killed,
  # with what it started in a group of its own, and its directory, which no last snapshot then
  # reached, is left in place and named; one whose identity could not be read is reached all the
  # same, one that has already ended is still swept, and a sampler held stopped is killed rather than
  # waited on, by one signal to the process group it leads, with everything it started and no process
  # group named in the environment; a sampler that failed is reported. The sampler leads a group of
  # its own, so a unit that stops it and has the suite's own group orphaned does not get the suite
  # hung up (#65). A unit that kills itself keeps its directory, and says why; a harness failure
  # before the unit's leftovers are swept leaves it in place and says so; a T the caller exported is
  # never removed. A unit sees none of the suite's handlers, reads end-of-file on stdin whatever the
  # suite was given, and still has its own errexit ignored.
  [ "$(tail -n 1 "$here/run.sh")" = 'main "$@"' ] || { fail_ 'run.sh no longer ends with main "$@"'; return; }
  # A copy's unit whose leftovers its sweep cannot show gone keeps its directory: the copies make
  # theirs in this unit's, which the runner removes.
  mkdir "$T/tmp" && export TMPDIR="$T/tmp" || { fail_ 'fixture: could not make the copies'"'"' TMPDIR'; return; }
  export SAMPLE_MIRROR="$T/sampled"
  mkdir -p "$T/suite/test"
  cp -- "$SHMUTANT" "$T/suite/shmutant.sh"
  local qt; printf -v qt '%q' "$T"
  { sed '$d' "$here/run.sh"
    cat <<EOF
  t_zz_strands() {
    ( sleep 30 > /dev/null 2>&1 & echo \$! > $qt/strands.a; seen_by_sampler \$! || exit 1
      sleep 30 > /dev/null 2>&1 & echo \$! > $qt/strands.b; seen_by_sampler \$! ) || _failed=1
    for p in "\$\$" "\$(cat $qt/strands.a)" "\$(cat $qt/strands.b)"; do command -p ps -o pgid= -p "\$p"; done | tr -d ' ' > $qt/strands.groups
  }
  t_zz_slow() { echo \$BASHPID > $qt/slow.pid; : > $qt/slow.started; sleep 10; : > $qt/slow.finished; }
  t_zz_graceful() { graceful() { sleep 1; : > $qt/graceful.done; exit 0; }; trap graceful TERM; : > $qt/graceful.started; sleep 10 & wait; }
  t_zz_leaves() { sleep 30 > /dev/null 2>&1 & echo \$! > $qt/leaves.pid; }
  t_zz_stubborn() {
    trap '' TERM; echo "\$T" > $qt/stubborn.dir
    set -m; bash -c 'while :; do sleep 30 > /dev/null 2>&1 & echo "\$!" >> "\$1/kids"; sleep 0.05; done' _ $qt & echo \$! > $qt/grouped.pid; set +m
    echo \$BASHPID > $qt/stubborn.pid
    local i; for (( i = 0; i < 100; i++ )); do [ -s $qt/kids ] && break; sleep 0.1; done
    if [ -s $qt/kids ]; then : > $qt/stubborn.started; else : > $qt/stubborn.nokids; fi
    sleep 10; : > $qt/stubborn.finished
  }
  t_zz_traps() { trap -p INT TERM HUP > $qt/traps; }
  t_zz_selfkill() { echo "\$T" > $qt/selfkill.dir; kill -KILL "\$BASHPID"; }
  t_zz_breaks() {
    echo "\$T" > $qt/breaks.dir; sleep 30 > /dev/null 2>&1 & echo \$! > $qt/breaks.pid
    seen_by_sampler \$!
  }
  # The sampler's job is the suite's child that is not this unit's wrapper, and the sampler is the
  # job's child. The sampler is stopped, then this unit says so ($qt/stopper.stopped) once the
  # process groups of the suite and the sampler are recorded, with the job's pid (stopper.sampler) and
  # the job and the sampler as pid:identity (stopper.members), what a cleanup checks them by.
  t_zz_stops_sampler() {
    local me="\$BASHPID" w su s sp
    w="\$(command -p ps -o ppid= -p "\$me" | tr -d ' ')"; su="\$(command -p ps -o ppid= -p "\$w" | tr -d ' ')"
    s="\$(pick_sampler "\$su" "\$w" "\$(command -p ps -A -o pid= -o ppid=)")" || { echo 'fixture: the sampler'"'"'s job was not found'; return; }
    sp="\$(command -p ps -A -o pid= -o ppid= | awk -v j="\$s" '\$2 == j { print \$1; exit }')"
    [ -n "\$sp" ] || { echo 'fixture: the sampler was not found'; return; }
    echo "\$s" > $qt/stopper.sampler
    pairs_of "\$s" "\$sp" > $qt/stopper.members
    { command -p ps -o pgid= -p "\$su"; command -p ps -o pgid= -p "\$sp"; } | tr -d ' ' > $qt/stopper.groups
    kill -STOP "\$sp" && : > $qt/stopper.stopped
  }
  t_zz_stdin() { if IFS= read -r line; then printf 'read %s\n' "\$line"; else echo eof; fi > $qt/stdin; }
  t_zz_errexit() { set -e; false; : > $qt/errexit; }
  # A child of the sampler, and one that keeps forking children of its own for as long as it runs,
  # each recorded with its identity: whatever the sampler started, before or after any listing.
  sampler_kids() {
    sleep 30 > /dev/null 2>&1 & pairs_of "\$!" >> $qt/sampler.kids
    bash -c 'while :; do sleep 30 > /dev/null 2>&1 & echo "\$!" >> "\$1/sampler.forks"; sleep 0.05; done' _ $qt > /dev/null 2>&1 & pairs_of "\$!" >> $qt/sampler.kids
  }
EOF
    # The sweep's kills are spaced, one target at a time; every kill sampler_kill makes is logged. The
    # suite is sent TERM just before or just after (TERM_WHEN) its first KILL (TERM_AT_KILL, a marker);
    # once that has fired, a stop entered again finds the sampler not yet reaped, as bash can leave it.
    # So it does once the suite is sent TERM just after it releases the sampler's job and that job has
    # ended (TERM_AT_RELEASE, a marker naming the job). The job is stopped just before its release
    # (STOP_JOB, a marker recording it as `pid:identity`).
    printf '%s\n' 'kill() {' \
      '  [ -z "${KILL_LOG:-}" ] || [ "${FUNCNAME[1]:-}" != sampler_kill ] || printf "%s\n" "$*" >> "$KILL_LOG"' \
      '  [ -z "${KILL_REFUSED:-}" ] || [ "${FUNCNAME[1]:-}" != sampler_kill ] || [ "$1" != -KILL ] || return 1' \
      '  if [ -n "${GONE_BEFORE_KILL:-}" ] && [ "${FUNCNAME[1]:-}" = sampler_kill ] && [ "$1" = -KILL ]; then' \
      '    local sp i' \
      '    sp="$(command -p ps -A -o pid= -o ppid= | awk -v j="$sampler" '"'"'$2 == j { print $1; exit }'"'"')"' \
      '    [ -z "$sp" ] || builtin kill -KILL "$sp"' \
      '    for (( i = 0; i < 50; i++ )); do [ -n "$sp" ] && builtin kill -0 "$sp" 2>/dev/null || break; sleep 0.1; done' \
      '    for (( i = 0; i < 20; i++ )); do builtin kill -0 "$sampler" 2>/dev/null || break; sleep 0.1; done' \
      '    : > "$GONE_BEFORE_KILL"' \
      '  fi' \
      '  if [ -n "${TERM_AT_KILL:-}" ] && [ "${FUNCNAME[1]:-}" = sampler_kill ] && [ "$1" = -KILL ] && [ ! -e "$TERM_AT_KILL" ]; then' \
      '    : > "$TERM_AT_KILL"; local r=0' \
      '    if [ "${TERM_WHEN:-}" = before ]; then builtin kill -TERM "$$"; builtin kill "$@" || r=$?; else builtin kill "$@" || r=$?; builtin kill -TERM "$$"; fi' \
      '    return "$r"' \
      '  fi' \
      '  if [ "${FUNCNAME[1]:-}" = _shmutant_kill_tree ] && [ "$1" = -KILL ] && [ "$2" = -- ] && case " ${FUNCNAME[*]} " in *" sweep_unit "*) true ;; *) false ;; esac; then' \
      '    shift 2; local t; for t; do builtin kill -KILL -- "$t"; sleep 0.3; done; return 0' \
      '  fi' \
      '  builtin kill "$@"' \
      '}' \
      'eval "_real_leftovers() $(declare -f unit_leftovers | sed 1d)"' \
      'unit_leftovers() { if [ -n "${LATE_TERM:-}" ] && [ ! -e "$LATE_TERM" ]; then : > "$LATE_TERM"; kill -TERM "$$"; fi; _real_leftovers "$@"; }' \
      'eval "_real_identity() $(declare -f _shmutant_identity | sed 1d)"' \
      '_shmutant_identity() { if [ -n "${NOID:-}" ] && [ "${FUNCNAME[1]}" = main ]; then return 1; fi; _real_identity "$@"; }' \
      'eval "_real_selected() $(declare -f shmutant_selected | sed 1d)"' \
      'shmutant_selected() { [ -z "${EARLY_TERM:-}" ] || kill -TERM "$$"; _real_selected "$@"; }' \
      'eval "_real_sample_unit() $(declare -f sample_unit | sed 1d)"' \
      'sample_unit() { [ -z "${SAMPLER3:-}" ] || return 3; [ -z "${SAMPLER_KIDS:-}" ] || sampler_kids; _real_sample_unit "$@"; }' \
      'eval "_real_sweep_unit() $(declare -f sweep_unit | sed 1d)"' \
      'sweep_unit() { [ -z "${BREAK_SWEEP:-}" ] || { echo "run.sh: cannot set up the sweep for $1" >&2; exit 2; }; _real_sweep_unit "$@"; }' \
      'eval "_real_job_runs() $(declare -f suite_job_runs | sed 1d)"' \
      'suite_job_runs() { if [ -e "${TERM_AT_KILL:-/nonexistent}" ] || [ -e "${TERM_AT_RELEASE:-/nonexistent}" ]; then [ "${FUNCNAME[1]:-}" != sampler_stop ] || [ "${FUNCNAME[2]:-}" != suite_signalled ] || return 0; fi; _real_job_runs "$@"; }' \
      'eval "$(declare -f sampler_job | sed '"'"'s/printf .end %s.n. "$st"/say_end "$st"/'"'"')"' \
      'say_end() { if [ -n "${SPLIT_END:-}" ]; then printf en; sleep 0.5; printf "d %s\n" "$1"; else printf "end %s\n" "$1"; fi; }' \
      'eval "_real_sampler_release() $(declare -f sampler_release | sed 1d)"' \
      'sampler_release() {' \
      '  [ -z "${STOP_JOB:-}" ] || [ -e "$STOP_JOB" ] || { pairs_of "$sampler" > "$STOP_JOB"; builtin kill -STOP "$sampler"; }' \
      '  _real_sampler_release; [ -n "${TERM_AT_RELEASE:-}" ] && [ ! -e "$TERM_AT_RELEASE" ] || return 0' \
      '  echo "$sampler" > "$TERM_AT_RELEASE"; local i' \
      '  for (( i = 0; i < 50; i++ )); do case "$(command -p ps -o stat= -p "$sampler" 2>/dev/null)" in ""|*Z*) break ;; esac; sleep 0.1; done' \
      '  builtin kill -TERM "$$"' \
      '}' \
      'eval "_real_ps() $(declare -f _shmutant_ps | sed 1d)"' \
      '_shmutant_ps() { if [ -n "${PS_LIES:-}" ] && case " ${FUNCNAME[*]} " in *" sampler_stop "*) true ;; *) false ;; esac; then echo T; return 1; fi; _real_ps "$@"; }' \
      'eval "_real_sampler_run() $(declare -f sampler_run | sed 1d)"' \
      'sampler_run() { _real_sampler_run "$@"; local r=$?; [ -z "${SLOW_SAMPLER:-}" ] || command -p sleep 2; return "$r"; }' \
      'eval "_real_sampler_spawned() $(declare -f sampler_spawned | sed 1d)"' \
      'sampler_spawned() { [ -z "${TERM_AT_SPAWN:-}" ] || [ -e "$TERM_AT_SPAWN" ] || { note_started "$TERM_AT_SPAWN"; builtin kill -TERM "$$"; }; _real_sampler_spawned; }'
    mirror_samples
    printf '%s\n' \
      'main "$@"'
  } > "$T/suite/test/run.sh"
  local out c pid dir suite rc unitpid wrapper sampler i line
  local -a groups=()
  out="$(SHMUTANT_SELECT=t_zz_strands bash "$T/suite/test/run.sh" 2>&1)"; rc_is $? 1 'a unit that strands two processes fails the suite, which outlives the sweep that kills them'
  has "$out" 'FAIL: t_zz_strands: 2 process(es) outlived the unit and were killed' 'both are killed'
  has "$out" 'run.sh: 1 unit(s) ran, 1 failed, 2 leftover process(es) swept' 'and counted'
  mapfile -t groups < "$T/strands.groups"
  if [ "${#groups[@]}" -ne 3 ] || [ -z "${groups[0]}" ] || [ -z "${groups[1]}" ] || [ -z "${groups[2]}" ]; then
    fail_ "fixture: t_zz_strands did not record three process groups: [${groups[*]}]"
  else
    [ "${groups[1]}" != "${groups[0]}" ] && [ "${groups[2]}" != "${groups[0]}" ] \
      || fail_ "a process the unit stranded was in the suite's own process group ${groups[0]}: [${groups[*]}]"
  fi
  for c in a b; do
    pid="$(cat "$T/strands.$c" 2>/dev/null)"
    [ -n "$pid" ] || { fail_ "fixture: t_zz_strands never recorded its process $c"; continue; }
    wait_gone "$pid" || { fail_ "process $c that t_zz_strands stranded survived the sweep"; kill -KILL "$pid" 2>/dev/null; }
  done
  # INT under job control, as from a terminal: without it an asynchronous child ignores INT.
  for c in TERM INT HUP; do
    rm -f "$T/slow.pid" "$T/slow.started" "$T/slow.finished"
    if [ "$c" = INT ]; then set -m; fi
    SHMUTANT_SELECT=t_zz_slow bash "$T/suite/test/run.sh" > "$T/slow.out" 2>&1 & suite=$!
    set +m
    if wait_for "$T/slow.started"; then kill "-$c" "$suite"; else fail_ "fixture: t_zz_slow never started ($c)"; kill -KILL "$suite" 2>/dev/null; fi
    rc=0; wait "$suite" 2>/dev/null || rc=$?
    rc_is "$rc" "$(( 128 + $(kill -l "$c") ))" "the suite sent $c ends by that signal"
    pid="$(cat "$T/slow.pid" 2>/dev/null)"
    if [ -z "$pid" ]; then fail_ "fixture: t_zz_slow never recorded its pid ($c)"
    elif ! wait_gone "$pid"; then fail_ "the unit the suite was running outlived the $c sent to the suite"; kill -KILL "$pid" 2>/dev/null; fi
    [ -e "$T/slow.finished" ] && fail_ "the unit ran on after the suite was sent $c"
    hasnt "$(cat "$T/slow.out")" 'could not be written' "the unit's last snapshot found its sweep record ($c)"
    hasnt "$(cat "$T/slow.out")" '_sweep_up' "no job notice printing the unit's source reached the suite's output ($c)"
  done
  # A second TERM while the suite is ending the unit does not cut that short.
  # The unit says it has started only once its group's loop has forked: what it forks is the point.
  SHMUTANT_SELECT=t_zz_stubborn bash "$T/suite/test/run.sh" > "$T/stubborn.out" 2>&1 & suite=$!
  i=0; until [ -e "$T/stubborn.started" ] || [ -e "$T/stubborn.nokids" ]; do i=$((i + 1)); [ "$i" -lt 300 ] || break; sleep 0.1; done
  if [ -e "$T/stubborn.started" ]; then kill -TERM "$suite"; sleep 0.3; kill -TERM "$suite" 2>/dev/null
  elif [ -e "$T/stubborn.nokids" ]; then fail_ 'fixture: the process t_zz_stubborn started in a group of its own forked nothing in ten seconds'; kill -KILL "$suite" 2>/dev/null
  else fail_ 'fixture: t_zz_stubborn never started'; kill -KILL "$suite" 2>/dev/null; fi
  rc=0; wait "$suite" 2>/dev/null || rc=$?
  rc_is "$rc" 143 'the suite sent TERM while its unit ignores it still ends by TERM'
  for c in stubborn grouped; do
    pid="$(cat "$T/$c.pid" 2>/dev/null)"
    if [ -z "$pid" ]; then fail_ "fixture: t_zz_stubborn never recorded its $c pid"
    elif ! wait_gone "$pid" '' 1; then fail_ "the $c process of a unit that ignored TERM outlived the suite"; kill -KILL "$pid" 2>/dev/null; fi
  done
  [ -e "$T/stubborn.finished" ] && fail_ 'the unit that ignored TERM ran on after the suite ended'
  if [ -s "$T/kids" ]; then
    out="$(left_running "$T/kids")"; eq "$out" '' 'no child its process in a group of its own forked outlived the suite'
    for pid in $out; do kill -KILL "$pid" 2>/dev/null; done
  else fail_ 'fixture: the process t_zz_stubborn started in a group of its own forked nothing'; fi
  # Killed, the unit never ran its EXIT trap, so its last snapshot never reached the runner: its
  # directory is left in place, and said so.
  dir="$(cat "$T/stubborn.dir" 2>/dev/null)"
  if [ -z "$dir" ]; then fail_ 'fixture: t_zz_stubborn never recorded its directory'
  elif [ ! -d "$dir" ]; then fail_ 'the directory of a unit killed before its last snapshot was removed'
  else has "$(cat "$T/stubborn.out")" "its directory $dir was left in place" 'and the directory of the killed unit is named'; rm -rf -- "$dir"; fi
  # A unit whose own identity could not be read is ended all the same: the suite reaches it through its
  # wrapper, a job of its own, never through anything the unit records.
  rm -f "$T/slow.pid" "$T/slow.started" "$T/slow.finished"
  NOID=1 SHMUTANT_SELECT=t_zz_slow bash "$T/suite/test/run.sh" > /dev/null 2>&1 & suite=$!
  if wait_for "$T/slow.started"; then kill -TERM "$suite"; else fail_ 'fixture: t_zz_slow never started without its identity'; kill -KILL "$suite" 2>/dev/null; fi
  rc=0; wait "$suite" 2>/dev/null || rc=$?
  rc_is "$rc" 143 'the suite sent TERM while running a unit it could not identify ends by TERM'
  pid="$(cat "$T/slow.pid" 2>/dev/null)"
  if [ -z "$pid" ]; then fail_ 'fixture: t_zz_slow never recorded its pid without its identity'
  elif ! wait_gone "$pid"; then fail_ 'a unit whose identity could not be read outlived the TERM sent to the suite'; kill -KILL "$pid" 2>/dev/null; fi
  # A sampler held stopped does not hold the interrupted suite: it is killed once its time is up, in
  # one signal to the process group it leads, with all it had started: a child, and a child forking
  # more for as long as it runs, so a fork made after any listing is killed too. That one kill names
  # the group and nothing else: not the sampler by number, and not a process group the suite
  # inherited the name of in SHMUTANT_KILL_GROUP.
  local stranger strangerid table
  rm -f "$T/slow.pid" "$T/slow.started" "$T/slow.finished" "$T/sampler.kids" "$T/sampler.forks" "$T/kill.log"; sampler=""
  set -m; sleep 30 > /dev/null 2>&1 & stranger=$!; set +m
  strangerid="$(_shmutant_identity "$stranger" 2>/dev/null)" || strangerid=""
  [ -n "$strangerid" ] || fail_ 'fixture: the start of the process group SHMUTANT_KILL_GROUP names could not be read'
  KILL_LOG="$T/kill.log" SHMUTANT_KILL_GROUP="$stranger" SAMPLER_KIDS=1 SHMUTANT_SELECT=t_zz_slow bash "$T/suite/test/run.sh" > "$T/stopped.out" 2>&1 & suite=$!
  for (( i = 0; i < 100; i++ )); do [ "$(command -p grep -c . "$T/sampler.kids" 2>/dev/null)" = 2 ] && [ -s "$T/sampler.forks" ] && break; sleep 0.1; done
  if wait_for "$T/slow.started" && unitpid="$(cat "$T/slow.pid" 2>/dev/null)" && [ -n "$unitpid" ]; then
    # The wrapper is the one child of the suite that is not its sampler. The table is read whole
    # before the selection, which stops at its first match; a read that failed selects nothing.
    wrapper="$(set -o pipefail; command -p ps -o ppid= -p "$unitpid" 2>/dev/null | tr -d ' ')" || wrapper=""
    table="$(command -p ps -A -o pid= -o ppid= 2>/dev/null)" || table=""
    sampler="$(pick_sampler "$suite" "$wrapper" "$table")" || sampler=""
    if [ -z "$sampler" ]; then fail_ 'fixture: the suite'"'"'s sampler was not found'; kill -TERM "$suite"
    else
      kill -STOP -- "-$sampler"; kill -TERM "$suite"
      i=0; while kill -0 "$suite" 2>/dev/null && [ "$i" -lt 150 ]; do i=$((i + 1)); sleep 0.1; done
      if kill -0 "$suite" 2>/dev/null; then fail_ 'the suite sent TERM hung on its stopped sampler'; kill -KILL -- "-$sampler" 2>/dev/null || kill -KILL "$sampler" 2>/dev/null; fi
    fi
  else fail_ 'fixture: t_zz_slow never started for the stopped sampler'; kill -KILL "$suite" 2>/dev/null; fi
  rc=0; wait "$suite" 2>/dev/null || rc=$?
  rc_is "$rc" 143 'the suite sent TERM with its sampler stopped ends by TERM'
  has "$(cat "$T/stopped.out")" 'FAIL: t_zz_slow: the descendant sampler did not stop and was killed' 'the stopped sampler is reported'
  [ -z "${sampler:-}" ] || wait_gone "$sampler" '' 1 || { fail_ 'the stopped sampler outlived the suite'; kill -KILL "$sampler" 2>/dev/null; }
  [ -z "${sampler:-}" ] || eq "$(cat "$T/kill.log" 2>/dev/null)" "-KILL -- -$sampler" 'the stopped sampler is killed by one signal to its process group, naming nothing else'
  if [ "$(command -p grep -c . "$T/sampler.kids" 2>/dev/null)" = 2 ]; then
    out="$(left_running "$T/sampler.kids")" || fail_ 'fixture: the record of what the sampler started could not be checked'
    eq "$out" '' 'no process the stopped sampler had started outlived the suite'
    for pid in $out; do kill -KILL "$pid" 2>/dev/null; done
  else fail_ "fixture: the sampler did not record the two processes it starts: [$(cat "$T/sampler.kids" 2>/dev/null)]"; fi
  if [ -s "$T/sampler.forks" ]; then
    out="$(left_running "$T/sampler.forks")" || fail_ 'fixture: the record of what the sampler'"'"'s child forked could not be checked'
    eq "$out" '' 'nothing the sampler'"'"'s forking child started outlived the suite'
    for pid in $out; do kill -KILL "$pid" 2>/dev/null; done
  else fail_ 'fixture: the sampler'"'"'s forking child forked nothing'; fi
  _shmutant_alive_since "$stranger" "$strangerid" || fail_ 'killing the stopped sampler signalled the process group SHMUTANT_KILL_GROUP named'
  ! _shmutant_alive_since "$stranger" "$strangerid" || kill -KILL "$stranger" 2>/dev/null; wait "$stranger" 2>/dev/null
  # A unit that stops the sampler while the suite's own process group is orphaned (the suite's parent
  # ends, as a CI step's shell can) does not get the suite hung up (#65). The sampler leads a group
  # of its own, apart from the suite's, so what stopped it stopped no member of the suite's group,
  # and the suite kills it with its group and ends by itself with status 1, failing the unit: never
  # by a SIGHUP (status 129), and never waiting on it for the time a running sampler is given. The
  # suite runs under a shell that leads the suite's group and records its status; that shell's
  # parent ends once the sampler is stopped, which orphans the group, and it survives a hang-up.
  local -a sgroups=()
  local orc
  rm -f "$T/stopper.sampler" "$T/stopper.members" "$T/stopper.groups" "$T/stopper.stopped" "$T/orphan.pid" "$T/orphan.out" "$T/orphan.rc"
  ( set -m
    bash -c 'trap ": hung up" HUP; SHMUTANT_SELECT=t_zz_stops_sampler bash "$1" > "$2" 2>&1; echo "$?" > "$3.part" && mv -f -- "$3.part" "$3"' _ \
      "$T/suite/test/run.sh" "$T/orphan.out" "$T/orphan.rc" & note_started "$T/orphan.pid"
    set +m
    wait_for "$T/stopper.stopped" )
  # Its status written is its end: the shell that writes it was orphaned, so it cannot be waited on.
  i=0; while [ ! -e "$T/orphan.rc" ] && [ "$i" -lt 600 ]; do i=$((i + 1)); sleep 0.1; done
  if [ ! -e "$T/orphan.rc" ]; then
    fail_ 'the orphaned suite hung on the sampler its unit stopped'
    # Killed only while each is still the process recorded.
    end_sampler_group
    for pid in $(left_running "$T/orphan.pid" 2>/dev/null); do kill -KILL -- "-$pid" 2>/dev/null; done
  elif [ "$i" -ge 200 ]; then fail_ "the suite waited on a sampler its unit had stopped for $i polls of a tenth of a second"; fi
  [ -e "$T/stopper.stopped" ] || fail_ "fixture: t_zz_stops_sampler never stopped the sampler: [$(cat "$T/orphan.out" 2>/dev/null)]"
  orc="$(cat "$T/orphan.rc" 2>/dev/null)"
  eq "$orc" 1 'the orphaned suite whose unit stopped the sampler ends by itself, with status 1'
  out="$(cat "$T/orphan.out" 2>/dev/null)"
  has "$out" 'FAIL: t_zz_stops_sampler: the descendant sampler did not stop and was killed' 'a sampler the unit stopped is killed and fails the unit'
  has "$out" 'run.sh: 1 unit(s) ran, 1 failed' 'and the orphaned suite ends with its summary'
  mapfile -t sgroups < "$T/stopper.groups" 2>/dev/null
  if [ "${#sgroups[@]}" -ne 2 ] || [ -z "${sgroups[0]}" ] || [ -z "${sgroups[1]}" ]; then
    fail_ "fixture: t_zz_stops_sampler did not record two process groups: [${sgroups[*]}]"
  else
    [ "${sgroups[1]}" != "${sgroups[0]}" ] || fail_ "the sampler was in the suite's own process group ${sgroups[0]}"
    eq "${sgroups[1]}" "$(cat "$T/stopper.sampler" 2>/dev/null)" 'the sampler'"'"'s group is the one its job leads'
  fi
  # Sent TERM just before or just after the runner kills that sampler's group, the suite kills it
  # once and ends by TERM. The kill and its record are one step, which no handler of the suite's can
  # come between: a stop entered between them would either wait on the sampler still stopped, or
  # kill the group again once the job that reserved its number had died with it.
  local when
  for when in before after; do
    rm -f "$T/stopper.sampler" "$T/stopper.members" "$T/stopper.groups" "$T/stopper.stopped" "$T/kill.log" "$T/termed"
    KILL_LOG="$T/kill.log" TERM_AT_KILL="$T/termed" TERM_WHEN="$when" SHMUTANT_SELECT=t_zz_stops_sampler bash "$T/suite/test/run.sh" > "$T/rekill.out" 2>&1 & suite=$!
    i=0; while kill -0 "$suite" 2>/dev/null && [ "$i" -lt 600 ]; do i=$((i + 1)); sleep 0.1; done
    if kill -0 "$suite" 2>/dev/null; then
      fail_ "the suite sent TERM $when killing its stopped sampler hung"
      end_sampler_group
      kill -KILL "$suite" 2>/dev/null
    fi
    rc=0; wait "$suite" 2>/dev/null || rc=$?
    [ -e "$T/termed" ] || fail_ "fixture: the suite never killed the stopped sampler ($when): [$(cat "$T/rekill.out" 2>/dev/null)]"
    rc_is "$rc" 143 "the suite sent TERM $when it kills its stopped sampler ends by TERM"
    eq "$(command -p grep -c '^-KILL' "$T/kill.log" 2>/dev/null)" 1 "the sampler's group is killed once, the suite sent TERM $when that kill"
  done
  # The job's word that its sampler ended, arriving in two parts with a read's timeout between them,
  # is read whole: the sampler is not taken for one that never ended.
  rc=0; out="$(SPLIT_END=1 SHMUTANT_SELECT=t_zz_traps bash "$T/suite/test/run.sh" 2>&1)" || rc=$?
  rc_is "$rc" 0 'a unit whose sampler said it ended in two parts passes'
  hasnt "$out" 'did not stop' 'and its sampler is not reported as one that did not stop'
  # Sent TERM once it has released the sampler's job and that job has ended, the suite only waits for
  # it: the group's number is no longer the job's, so it is sent nothing, though bash may not yet have
  # reaped the job.
  rm -f "$T/kill.log" "$T/released"
  rc=0; { KILL_LOG="$T/kill.log" TERM_AT_RELEASE="$T/released" SHMUTANT_SELECT=t_zz_traps bash "$T/suite/test/run.sh" > "$T/release.out" 2>&1; } 2>/dev/null || rc=$?
  [ -s "$T/released" ] || fail_ "fixture: the suite was never sent TERM once its sampler was released: [$(cat "$T/release.out" 2>/dev/null)]"
  rc_is "$rc" 143 'the suite sent TERM once its sampler is released ends by TERM'
  [ ! -s "$T/kill.log" ] || fail_ "a sampler group was killed once its job was released: [$(tr '\n' ';' < "$T/kill.log")]"
  hasnt "$(cat "$T/release.out" 2>/dev/null)" 'did not stop' 'nor is its sampler reported as one that did not stop'
  # A job stopped once its sampler has ended, before it could read its release, does not leave the
  # suite waiting on it: the run ends as a harness failure that names it, at once, and the job is
  # sent nothing (its group's number is no longer reserved once it is released).
  rm -f "$T/kill.log" "$T/jobstopped"
  KILL_LOG="$T/kill.log" STOP_JOB="$T/jobstopped" SHMUTANT_SELECT=t_zz_traps bash "$T/suite/test/run.sh" > "$T/jobstop.out" 2>&1 & suite=$!
  i=0; while kill -0 "$suite" 2>/dev/null && [ "$i" -lt 600 ]; do i=$((i + 1)); sleep 0.1; done
  if kill -0 "$suite" 2>/dev/null; then fail_ 'the suite whose released sampler job was stopped hung'; kill -KILL "$suite" 2>/dev/null
  elif [ "$i" -ge 200 ]; then fail_ "the suite waited on a released sampler job held stopped for $i polls of a tenth of a second"; fi
  rc=0; wait "$suite" 2>/dev/null || rc=$?
  line="$(cat "$T/jobstopped" 2>/dev/null)"
  if [ -z "$line" ]; then fail_ "fixture: the sampler's job was never stopped: [$(cat "$T/jobstop.out" 2>/dev/null)]"
  else end_group "${line%%:*}" "$line"; fi
  rc_is "$rc" 2 'a released sampler job held stopped ends the run as a harness failure'
  has "$(cat "$T/jobstop.out" 2>/dev/null)" "run.sh: t_zz_traps: its descendant sampler's job has not ended once released" 'and names it'
  [ ! -s "$T/kill.log" ] || fail_ "a released sampler job was signalled: [$(tr '\n' ';' < "$T/kill.log")]"
  # A group kill that cannot be sent does not leave the suite waiting on a sampler still stopped: it
  # is waited on as long as a running one is given, then the run ends as a harness failure that
  # names it.
  rm -f "$T/stopper.sampler" "$T/stopper.members" "$T/stopper.groups" "$T/stopper.stopped"
  KILL_REFUSED=1 SHMUTANT_SELECT=t_zz_stops_sampler bash "$T/suite/test/run.sh" > "$T/refused.out" 2>&1 & suite=$!
  i=0; while kill -0 "$suite" 2>/dev/null && [ "$i" -lt 900 ]; do i=$((i + 1)); sleep 0.1; done
  if kill -0 "$suite" 2>/dev/null; then fail_ 'the suite whose sampler kill could not be sent hung'; kill -KILL "$suite" 2>/dev/null; fi
  rc=0; wait "$suite" 2>/dev/null || rc=$?
  pid="$(cat "$T/stopper.sampler" 2>/dev/null)"
  if [ -z "$pid" ]; then fail_ "fixture: t_zz_stops_sampler never found the sampler: [$(cat "$T/refused.out" 2>/dev/null)]"
  else end_sampler_group; wait_gone "$pid" '' 1; fi
  rc_is "$rc" 2 'a sampler whose group kill could not be sent ends the run as a harness failure'
  has "$(cat "$T/refused.out" 2>/dev/null)" 'run.sh: t_zz_stops_sampler: its descendant sampler could not be killed and has not ended' 'and names it'
  # Sent TERM between the sampler's start and the record of its pid, the suite still knows its
  # sampler: the signal is held until the pid is recorded, then the sampler is stopped with the rest,
  # not left running once the suite has ended.
  rm -f "$T/spawned"
  rc=0; { TERM_AT_SPAWN="$T/spawned" SHMUTANT_SELECT=t_zz_slow bash "$T/suite/test/run.sh" > "$T/spawn.out" 2>&1; } 2>/dev/null || rc=$?
  rc_is "$rc" 143 'the suite sent TERM as its sampler starts ends by TERM'
  line="$(cat "$T/spawned" 2>/dev/null)"; pid="${line%%:*}"
  if [ -z "$pid" ]; then fail_ "fixture: the suite was never sent TERM as its sampler started: [$(cat "$T/spawn.out" 2>/dev/null)]"
  elif ! wait_gone "$pid" "${line#*:}" 1; then fail_ 'a sampler started as the suite was sent TERM outlived the suite'; end_group "$pid" "$line"; fi
  # A sampler that ends between the runner's last look and its kill (here: killed and reaped by its
  # job) leaves its group to that job, which keeps it until the runner is done: the kill still finds
  # the group it was meant for, and the unit fails as a sampler that did not stop.
  rm -f "$T/stopper.sampler" "$T/stopper.members" "$T/stopper.groups" "$T/stopper.stopped" "$T/kill.log" "$T/gone"
  rc=0; out="$(KILL_LOG="$T/kill.log" GONE_BEFORE_KILL="$T/gone" SHMUTANT_SELECT=t_zz_stops_sampler bash "$T/suite/test/run.sh" 2>&1)" || rc=$?
  [ -e "$T/gone" ] || fail_ "fixture: the sampler was never ended before the kill: [$out]"
  rc_is "$rc" 1 'a unit whose sampler ended just before its kill fails'
  has "$out" 'FAIL: t_zz_stops_sampler: the descendant sampler did not stop and was killed' 'and its group was still there to kill'
  hasnt "$out" 'could not be killed' 'not a group gone before its kill'
  pid="$(cat "$T/stopper.sampler" 2>/dev/null)"
  [ -z "$pid" ] || eq "$(cat "$T/kill.log" 2>/dev/null)" "-KILL -- -$pid" 'the kill names the group the job leads'
  # A stopped state that could not be read is not taken for one: a sampler slow to end, whose state
  # read fails though it prints a stop, is waited on and not killed.
  out="$(PS_LIES=1 SLOW_SAMPLER=1 SHMUTANT_SELECT=t_zz_traps bash "$T/suite/test/run.sh" 2>&1)"; rc_is $? 0 'a unit whose slow sampler'"'"'s state cannot be read passes'
  hasnt "$out" 'the descendant sampler did not stop' 'and its sampler was not killed on a failed read'
  # A unit that kills itself never runs its EXIT trap, so nothing shows what it started in its last
  # moments: the runner says so and leaves its directory in place.
  out="$(SHMUTANT_SELECT=t_zz_selfkill bash "$T/suite/test/run.sh" 2>&1)"; rc_is $? 1 'a unit that kills itself fails'
  has "$out" 'FAIL: t_zz_selfkill: its last snapshot did not reach the runner whole' 'and the runner says its last snapshot is missing'
  dir="$(cat "$T/selfkill.dir" 2>/dev/null)"
  if [ -z "$dir" ]; then fail_ 'fixture: t_zz_selfkill never recorded its directory'
  elif [ ! -d "$dir" ]; then fail_ 'the directory of a unit that killed itself before its last snapshot was removed'
  else has "$out" "its directory $dir was left in place" 'and its directory is named'; rm -rf -- "$dir"; fi
  # A T inherited from the caller is never the runner's to remove: not on a TERM before any unit has
  # run, nor on a harness failure (here, no unit matching).
  local callers="$T/callers"
  mkdir -p "$callers"; : > "$callers/precious"
  rc=0; { env T="$callers" EARLY_TERM=1 SHMUTANT_SELECT=t_zz_slow bash "$T/suite/test/run.sh" > /dev/null 2>&1; } 2>/dev/null || rc=$?
  rc_is "$rc" 143 'the suite sent TERM before its first unit ends by TERM'
  [ -e "$callers/precious" ] || fail_ 'an interrupt before the first unit removed a directory the caller had named T'
  mkdir -p "$callers"; : > "$callers/precious"
  env T="$callers" SHMUTANT_SELECT=t_zz_nothing_matches bash "$T/suite/test/run.sh" > /dev/null 2>&1; rc_is $? 2 'a selection matching no unit is a harness failure'
  [ -e "$callers/precious" ] || fail_ 'a harness failure removed a directory the caller had named T'
  # A harness failure after a unit, before its leftovers are swept (the sweep cannot be set up), leaves
  # the unit's directory in place, where a leftover could still swap another in, and says so.
  out="$(BREAK_SWEEP=1 SHMUTANT_SELECT=t_zz_breaks bash "$T/suite/test/run.sh" 2>&1)"; rc_is $? 2 'a sweep that cannot be set up is a harness failure'
  dir="$(cat "$T/breaks.dir" 2>/dev/null)"
  if [ -z "$dir" ]; then fail_ 'fixture: t_zz_breaks never recorded its directory'
  else
    [ -d "$dir" ] || fail_ 'a harness failure removed the directory of a unit whose leftovers were not swept'
    has "$out" "run.sh: t_zz_breaks: its directory $dir was left in place, because what the unit left behind was not shown to be gone" 'and says so'
    rm -rf -- "$dir"
  fi
  pid="$(cat "$T/breaks.pid" 2>/dev/null)"; [ -z "$pid" ] || { kill -KILL "$pid" 2>/dev/null; wait_gone "$pid"; }
  # A sampler that failed is reported by the interrupted suite as the runner reports it.
  rm -f "$T/slow.pid" "$T/slow.started" "$T/slow.finished"
  SAMPLER3=1 SHMUTANT_SELECT=t_zz_slow bash "$T/suite/test/run.sh" > "$T/sampler3.out" 2>&1 & suite=$!
  if wait_for "$T/slow.started"; then kill -TERM "$suite"; else fail_ 'fixture: t_zz_slow never started with a failing sampler'; kill -KILL "$suite" 2>/dev/null; fi
  wait "$suite" 2>/dev/null
  has "$(cat "$T/sampler3.out")" 'FAIL: t_zz_slow: the descendant sampler could not start' 'an interrupted suite reports the sampler that could not start'
  pid="$(cat "$T/slow.pid" 2>/dev/null)"; [ -z "$pid" ] || wait_gone "$pid" || { fail_ 'the unit outlived the TERM sent with its sampler failed'; kill -KILL "$pid" 2>/dev/null; }
  # TERM after a unit has ended and before it is swept: the interrupted suite still sweeps it.
  rc=0; { LATE_TERM="$T/late" SHMUTANT_SELECT=t_zz_leaves bash "$T/suite/test/run.sh" > "$T/leaves.out" 2>&1; } 2>/dev/null || rc=$?
  rc_is "$rc" 143 'the suite sent TERM before a unit is swept ends by TERM'
  has "$(cat "$T/leaves.out")" 'FAIL: t_zz_leaves: 1 process(es) outlived the unit and were killed' 'and still sweeps that unit'
  pid="$(cat "$T/leaves.pid" 2>/dev/null)"
  if [ -z "$pid" ]; then fail_ 'fixture: t_zz_leaves never recorded its leftover'
  elif ! wait_gone "$pid" '' 1; then fail_ 'the leftover of a unit that ended just before the suite was sent TERM outlived it'; kill -KILL "$pid" 2>/dev/null; fi
  # A unit that handles the signal gets its three seconds: the group is not killed while it runs.
  SHMUTANT_SELECT=t_zz_graceful bash "$T/suite/test/run.sh" > /dev/null 2>&1 & suite=$!
  if wait_for "$T/graceful.started"; then kill -TERM "$suite"; else fail_ 'fixture: t_zz_graceful never started'; kill -KILL "$suite" 2>/dev/null; fi
  rc=0; wait "$suite" 2>/dev/null || rc=$?
  rc_is "$rc" 143 'the suite sent TERM while its unit handles it ends by TERM'
  [ -e "$T/graceful.done" ] || fail_ 'a unit handling the TERM sent to the suite was killed before its handler finished'
  out="$(SHMUTANT_SELECT=t_zz_traps bash "$T/suite/test/run.sh" 2>&1)"; rc_is $? 0 'a unit that only reads its traps passes'
  if [ -e "$T/traps" ]; then eq "$(cat "$T/traps")" '' 'a unit sees none of the suite'"'"'s signal handlers'; else fail_ 'fixture: t_zz_traps never ran'; fi
  printf 'hello\n' > "$T/input"
  out="$(SHMUTANT_SELECT=t_zz_stdin bash "$T/suite/test/run.sh" < "$T/input" 2>&1)"; rc_is $? 0 'a unit that reads stdin passes'
  eq "$(cat "$T/stdin" 2>/dev/null)" eof 'a unit reads end-of-file on stdin, not what the suite was given'
  out="$(SHMUTANT_SELECT=t_zz_errexit bash "$T/suite/test/run.sh" 2>&1)"; rc_is $? 0 'a unit that turns errexit on and fails a command passes'
  [ -e "$T/errexit" ] || fail_ 'the errexit a unit turned on stopped it at its first failing command'
}

t_suite_hup_snapshot_shows_the_unit_before_it_is_ended() {
  # With SHMUTANT_DIAG_DIR set, a suite sent HUP writes one new suite-hup-<suite pid>.XXXXXX/snapshot
  # before it ends the unit it is running: a UTC timestamp, its kind, the suite and the unit, and the
  # whole process table, the unit still in it. A TERM writes none; with the directory unwritable the
  # suite ends by the HUP all the same and prints the same. Its units do not see the setting, and a
  # relative one is refused as the harness refuses it.
  [ "$(tail -n 1 "$here/run.sh")" = 'main "$@"' ] || { fail_ 'run.sh no longer ends with main "$@"'; return; }
  mkdir "$T/tmp" && export TMPDIR="$T/tmp" || { fail_ 'fixture: could not make the copies'"'"' TMPDIR'; return; }
  mkdir -p "$T/suite/test" "$T/diag" "$T/shut" || { fail_ 'fixture: could not make the copy'"'"'s directories'; return; }
  cp -- "$SHMUTANT" "$T/suite/shmutant.sh"
  local qt f rc pid suite out1 out2; printf -v qt '%q' "$T"
  { sed '$d' "$here/run.sh"
    printf '%s\n' "t_zz_slow() { echo \"\${SHMUTANT_DIAG_DIR-unset}\" > $qt/slow.diag; echo \$BASHPID > $qt/slow.pid; : > $qt/slow.started; sleep 10; }" 'main "$@"'
  } > "$T/suite/test/run.sh"
  # signalled_suite <signal> <directory> <output> — the copy running t_zz_slow, sent <signal> once
  # the unit has started; its status. Its pid is left in `suite`.
  signalled_suite() {
    local r=0
    rm -f "$T/slow.pid" "$T/slow.started"
    SHMUTANT_DIAG_DIR="$2" SHMUTANT_SELECT=t_zz_slow bash "$T/suite/test/run.sh" > "$3" 2>&1 & suite=$!
    if wait_for "$T/slow.started"; then kill "-$1" "$suite"; else fail_ "fixture: t_zz_slow never started ($1)"; kill -KILL "$suite" 2>/dev/null; fi
    wait "$suite" 2>/dev/null || r=$?
    return "$r"
  }
  rc=0; signalled_suite HUP "$T/diag" "$T/hup.out" || rc=$?
  rc_is "$rc" 129 'the suite sent HUP ends by it'
  eq "$(cat "$T/slow.diag" 2>/dev/null)" unset 'the unit does not inherit SHMUTANT_DIAG_DIR'
  pid="$(cat "$T/slow.pid" 2>/dev/null)"
  eq "$(n_found "$T/diag" -type f)" 1 'one snapshot for the one hang-up'
  f="$(find "$T/diag" -type f -path "*/suite-hup-$suite.*/snapshot" | head -n 1)"
  if [ -z "$f" ]; then fail_ "no snapshot named by the suite's pid was written"
  else
    [[ "$(sed -n 1p "$f")" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] || fail_ "the snapshot does not start with a UTC timestamp: [$(sed -n 1p "$f")]"
    eq "$(sed -n 2p "$f")" 'kind: suite-hup' 'it names its kind'
    eq "$(sed -n 3p "$f")" "suite $suite, parent $BASHPID" 'it names the suite and its parent'
    [[ "$(sed -n 4p "$f")" =~ ^unit\ t_zz_slow,\ its\ group\ [0-9]+$ ]] || fail_ "it names the unit and its group: [$(sed -n 4p "$f")]"
    [[ "$(sed -n 5p "$f")" =~ ^\ *PID\ +PPID\ +PGID\  ]] || fail_ "the process table follows, with its header: [$(sed -n 5p "$f")]"
    if [ -z "$pid" ]; then fail_ 'fixture: t_zz_slow never recorded its pid'
    else awk -v p="$pid" 'NR > 5 && $1 == p { found = 1 } END { exit !found }' "$f" || fail_ 'the unit was not in the table: it was taken after the unit was ended'; fi
  fi
  rc=0; signalled_suite TERM "$T/diag" "$T/term.out" || rc=$?
  rc_is "$rc" 143 'the suite sent TERM ends by it'
  eq "$(n_found "$T/diag" -type f)" 1 'a TERM writes no snapshot'
  chmod 555 "$T/shut"
  if [ -w "$T/shut" ]; then echo "note: $_unit: an unwritable directory cannot be made here (root?); that case is not checked"
  else
    rc=0; signalled_suite HUP "$T/shut" "$T/shut.out" || rc=$?
    rc_is "$rc" 129 'with the directory unwritable, the suite sent HUP still ends by it'
    eq "$(n_found "$T/shut" -type f)" 0 'and writes nothing'
    out1="$(sed "s/[0-9][0-9]*/N/g" "$T/hup.out")"; out2="$(sed "s/[0-9][0-9]*/N/g" "$T/shut.out")"
    eq "$out2" "$out1" 'and prints what it prints with a writable one'
  fi
  chmod 755 "$T/shut"
  out1="$(SHMUTANT_DIAG_DIR=diag SHMUTANT_SELECT=t_zz_slow bash "$T/suite/test/run.sh" 2>&1)"; rc_is $? 2 'a relative SHMUTANT_DIAG_DIR is refused'
  has "$out1" 'run.sh: SHMUTANT_DIAG_DIR must be an absolute path, got [diag]' 'names it'
}

# hung_up_copy <unit> <diag directory or empty> <output> [twice] — run a copy of this suite
# ($T/suite) on <unit> in a process group of its own, beside a sleep started first in that group.
# The copy is handed a directory made for this call alone (HUP_DIR), so a pid file found there is
# this call's: once its unit has written `target.pid` there, the process it names is sent one
# SIGHUP, and with `twice` a second straight after it. Sets `rc` to the copy's status and `beside`
# to `alive` or `gone` for the sleep, then ends what is left of the group. With no directory to
# hand over, nothing is started: the unit fails, `beside` stays `unread`.
hung_up_copy() {
  local suite sib sibid target hd
  rc=0; beside=unread
  hd="$(mktemp -d "$T/hup.XXXXXX")" || { fail_ "fixture ($1): could not make the copy's pid directory"; return 0; }
  set -m
  HUP_DIR="$hd" SHMUTANT_DIAG_DIR="$2" SHMUTANT_SELECT="$1" bash -c 'sleep 60 > /dev/null 2>&1 & echo "$!" > "$HUP_DIR/sib.pid.part" && mv -f -- "$HUP_DIR/sib.pid.part" "$HUP_DIR/sib.pid"; exec bash "$1/suite/test/run.sh"' _ "$T" > "$3" 2>&1 < /dev/null & suite=$!
  set +m
  if wait_for "$hd/sib.pid" && wait_for "$hd/target.pid"; then
    sib="$(cat "$hd/sib.pid")"; sibid="$(_shmutant_identity "$sib" 2>/dev/null)"
    _shmutant_group_has "$suite" "$sib" || fail_ "fixture ($1): the sleep is not in the copy's process group"
    target="$(cat "$hd/target.pid")"
    kill -HUP "$target" || fail_ "fixture ($1): the target could not be signalled"
    [ "${4:-}" != twice ] || kill -HUP "$target" 2>/dev/null
  else
    fail_ "fixture ($1): the copy never named its target"
  fi
  wait "$suite" 2>/dev/null || rc=$?
  if [ -n "${sib:-}" ]; then
    if wait_gone "$sib" "$sibid" 1; then beside=gone; else beside=alive; fi
    end_group "$suite" "$sib:$sibid"
  fi
}

t_suite_is_not_hung_up_by_a_substitution_of_its_unit() {
  # #75: a unit runs in a process group of its own, and reads it, so that the group bash has recorded
  # for the jobs of the unit's command substitutions is the unit's and not the suite's. A substitution
  # of a unit that holds a job and is sent SIGHUP then hangs up the unit's group: the unit fails, the
  # suite goes on to its report and exits 1, and a process in the suite's own group is untouched.
  # The suite says how the unit's shell ended (its status, past 128), as it does for a unit that
  # exits with such a status, and says nothing for one that fails an assertion.
  [ "$(tail -n 1 "$here/run.sh")" = 'main "$@"' ] || { fail_ 'run.sh no longer ends with main "$@"'; return; }
  mkdir "$T/tmp" && export TMPDIR="$T/tmp" || { fail_ 'fixture: could not make the copy'"'"'s TMPDIR'; return; }
  mkdir -p "$T/suite/test" || { fail_ 'fixture: could not make the copy'"'"'s directories'; return; }
  cp -- "$SHMUTANT" "$T/suite/shmutant.sh"
  local qt rc beside; printf -v qt '%q' "$T"
  { sed '$d' "$here/run.sh"
    printf '%s\n' "t_zz_sub() { local x; x=\"\$(sleep 30 & echo \$BASHPID > \"\$HUP_DIR/target.pid.part\" && mv -f -- \"\$HUP_DIR/target.pid.part\" \"\$HUP_DIR/target.pid\"; wait)\"; echo 't_zz_sub: went on'; }" \
      't_zz_exits() { exit 200; }' 't_zz_fails() { fail_ "as any unit fails"; }' 'main "$@"'
  } > "$T/suite/test/run.sh"
  hung_up_copy t_zz_sub '' "$T/sub.out"
  rc_is "$rc" 1 'the suite ends on its own, with the unit failed, and not by the signal'
  has "$(cat "$T/sub.out")" 'run.sh: 1 unit(s) ran, 1 failed, ' 'and reports the unit'
  has "$(cat "$T/sub.out")" 'run.sh: t_zz_sub: its shell ended with status 129, as one ended by signal 1 does' 'and says how its shell ended'
  hasnt "$(cat "$T/sub.out")" 'FAIL: t_zz_sub' 'without a FAIL line, which would count the unit as a witness gone red'
  local out
  out="$(SHMUTANT_SELECT=t_zz_exits bash "$T/suite/test/run.sh" 2>&1)"; rc_is $? 1 'a unit that exits with a status past 128 fails'
  has "$out" 'run.sh: t_zz_exits: its shell ended with status 200, as one ended by signal 72 does' 'and its status is said, whatever left it'
  out="$(SHMUTANT_SELECT=t_zz_fails bash "$T/suite/test/run.sh" 2>&1)"; rc_is $? 1 'a unit that fails an assertion fails'
  hasnt "$out" 'its shell ended with status' 'and nothing is said of how its shell ended'
  eq "$beside" alive "a process in the suite's own group is not hung up"
}

t_pool_helper_hangup_ends_only_its_pool() {
  # #75: pool() runs the pool in a plain subshell, never in a command substitution, so a hang-up of the
  # pool's shell is not sent on to anybody: that shell alone ends by it (RC 129) and the unit goes on.
  # With SHMUTANT_DIAG_DIR set the suite's copy writes one pool-hup-<pid>.XXXXXX/snapshot first: a UTC
  # timestamp, its kind, the pool's shell, the unit, and the process table; a second HUP sent
  # straight after the first changes neither (two adjacent kills: bash has nothing to say the first
  # was taken before the second, so the pair may arrive as one). With none set, or one that cannot
  # be written, nothing is written and the unit sees the same status. A pool whose captures cannot
  # be set up runs nothing: the unit fails, with RC 2. One whose stream or stderr capture cannot be
  # read back fails the unit with RC 2. The unit's noclobber refuses neither capture, on a first
  # call or a second; a link the unit left at the name the stderr capture once had is not written
  # through; and a callback finds no capture by name in the unit's directory to replace.
  [ "$(tail -n 1 "$here/run.sh")" = 'main "$@"' ] || { fail_ 'run.sh no longer ends with main "$@"'; return; }
  mkdir "$T/tmp" && export TMPDIR="$T/tmp" || { fail_ 'fixture: could not make the copy'"'"'s TMPDIR'; return; }
  mkdir -p "$T/suite/test" "$T/diag" "$T/shut" || { fail_ 'fixture: could not make the copy'"'"'s directories'; return; }
  cp -- "$SHMUTANT" "$T/suite/shmutant.sh"
  local qt rc beside f pid; printf -v qt '%q' "$T"
  { sed '$d' "$here/run.sh"
    printf '%s\n' \
      "t_zz_pool() { mk_toy \"\$T/toy\"; TOY=\"\$T/toy\"; shmutant_reset; shmutant_target lib.sh; shmutant_mut 'a' '\$1 + \$2' '\$1 - \$2' 'add-works'" \
      "  zz_prepare() { echo \$BASHPID > $qt/pool.pid; toy_prepare \"\$1\"; }" \
      "  zz_run() { cp -- $qt/pool.pid \"\$HUP_DIR/target.pid.part\" && mv -f -- \"\$HUP_DIR/target.pid.part\" \"\$HUP_DIR/target.pid\"; sleep 2; }" \
      "  SHMUTANT_JOBS=1 SHMUTANT_BASELINE=0 pool lbl \"\$T/wd\" zz_prepare zz_run" \
      "  echo \"t_zz_pool: the pool returned \$RC.\"; }" \
      "t_zz_nocapture() { mk_toy \"\$T/toy\"; TOY=\"\$T/toy\"; shmutant_reset; shmutant_target lib.sh; shmutant_mut 'a' '\$1 + \$2' '\$1 - \$2' 'add-works'" \
      "  zz_mark_run() { : > $qt/nocapture.ran; bash \"\$1/test.sh\"; }" \
      "  chmod 555 \"\$T\"; if [ -w \"\$T\" ]; then echo 't_zz_nocapture: skipped'; chmod 755 \"\$T\"; return; fi" \
      "  SHMUTANT_BASELINE=0 pool lbl \"\$T/wd\" toy_prepare zz_mark_run; chmod 755 \"\$T\"" \
      "  echo \"t_zz_nocapture: RC \$RC.\"; }" \
      "t_zz_noclobber() { mk_toy \"\$T/toy\"; TOY=\"\$T/toy\"; shmutant_reset; shmutant_target lib.sh; shmutant_mut 'a' '\$1 + \$2' '\$1 - \$2' 'add-works'" \
      "  echo precious > \"\$T/victim\"; ln -s \"\$T/victim\" \"\$T/err\"" \
      "  set -C; SHMUTANT_BASELINE=0 pool lbl \"\$T/wd\" toy_prepare toy_run; echo \"t_zz_noclobber: first RC \$RC, \$(verdict_of a).\"" \
      "  SHMUTANT_BASELINE=0 pool lbl \"\$T/wd\" toy_prepare toy_run; set +C; echo \"t_zz_noclobber: second RC \$RC, \$(verdict_of a).\"" \
      "  echo \"t_zz_noclobber: the link's target holds [\$(command cat \"\$T/victim\")].\"; }" \
      "t_zz_lostcapture() { mk_toy \"\$T/toy\"; TOY=\"\$T/toy\"; shmutant_reset; shmutant_target lib.sh; shmutant_mut 'a' '\$1 + \$2' '\$1 - \$2' 'add-works'" \
      "  zz_seen() { find \"\$T\" -maxdepth 1 -name 'pool*' | wc -l | tr -d ' ' > $qt/captures.seen; bash \"\$1/test.sh\"; }" \
      "  SHMUTANT_BASELINE=0 pool lbl \"\$T/wd0\" toy_prepare zz_seen; echo \"t_zz_lostcapture: intact RC \$RC, \$(verdict_of a).\"" \
      "  cat() { [ \"\$#\" -eq 0 ] && [ ! -e $qt/cat.once ] && { : > $qt/cat.once; return 1; }; command cat \"\$@\"; }" \
      "  SHMUTANT_BASELINE=0 pool lbl \"\$T/wd\" toy_prepare toy_run; unset -f cat; echo \"t_zz_lostcapture: stream unread RC \$RC.\"" \
      "  cat() { [ \"\$#\" -eq 0 ] && [ -e $qt/cat.first ] && return 1; [ \"\$#\" -ne 0 ] || : > $qt/cat.first; command cat \"\$@\"; }" \
      "  SHMUTANT_BASELINE=0 pool lbl \"\$T/wd\" toy_prepare toy_run; unset -f cat; echo \"t_zz_lostcapture: stderr unread RC \$RC.\"; }" \
      'main "$@"'
  } > "$T/suite/test/run.sh"
  hung_up_copy t_zz_pool "$T/diag" "$T/diag.out" twice
  [ "$rc" -le 1 ] || fail_ "the suite ended with status $rc: the hang-up of a pool's shell reached it"
  has "$(cat "$T/diag.out")" 't_zz_pool: the pool returned 129.' 'the unit goes on, and sees its pool ended by the signal'
  eq "$beside" alive "a process in the suite's own group is not hung up"
  pid="$(cat "$T/pool.pid" 2>/dev/null)"
  eq "$(n_found "$T/diag" -type f)" 1 'one snapshot for the one hang-up'
  f="$(find "$T/diag" -type f -path "*/pool-hup-$pid.*/snapshot" | head -n 1)"
  if [ -z "$f" ]; then fail_ "no snapshot named by the pool shell's pid was written"
  else
    [[ "$(sed -n 1p "$f")" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] || fail_ "the snapshot does not start with a UTC timestamp: [$(sed -n 1p "$f")]"
    eq "$(sed -n 2p "$f")" 'kind: pool-hup' 'it names its kind'
    eq "$(sed -n 3p "$f")" "pool shell $pid" "it names the pool's shell"
    eq "$(sed -n 4p "$f")" 'unit t_zz_pool' 'it names the unit'
    [[ "$(sed -n 5p "$f")" =~ ^\ *PID\ +PPID\ +PGID\  ]] || fail_ "the process table follows, with its header: [$(sed -n 5p "$f")]"
    awk -v p="$pid" 'NR > 5 && $1 == p { found = 1 } END { exit !found }' "$f" || fail_ "the pool's shell was not in the table: it was taken after that shell ended"
  fi
  hung_up_copy t_zz_pool '' "$T/none.out"
  [ "$rc" -le 1 ] || fail_ "with no directory set, the suite ended with status $rc"
  has "$(cat "$T/none.out")" 't_zz_pool: the pool returned 129.' 'with no directory set, the unit sees the same status'
  eq "$(n_found "$T/diag" -type f)" 1 'and nothing more is written'
  chmod 555 "$T/shut"
  if [ -w "$T/shut" ]; then echo "note: $_unit: an unwritable directory cannot be made here (root?); that case is not checked"
  else
    hung_up_copy t_zz_pool "$T/shut" "$T/shut.out"
    [ "$rc" -le 1 ] || fail_ "with the directory unwritable, the suite ended with status $rc"
    has "$(cat "$T/shut.out")" 't_zz_pool: the pool returned 129.' 'with the directory unwritable, the unit sees the same status'
    eq "$(n_found "$T/shut" -type f)" 0 'and writes nothing'
  fi
  chmod 755 "$T/shut"
  local out; out="$(SHMUTANT_SELECT=t_zz_nocapture bash "$T/suite/test/run.sh" 2>&1)"; rc=$?
  case "$out" in
    *'t_zz_nocapture: skipped'*) echo "note: $_unit: an unwritable directory cannot be made here (root?); that case is not checked" ;;
    *) rc_is "$rc" 1 'a pool whose capture file cannot be made fails its unit'
       has "$out" 'FAIL: t_zz_nocapture: fixture: pool could not set up its captures' 'and says so'
       has "$out" 't_zz_nocapture: RC 2.' 'with RC 2'
       [ ! -e "$T/nocapture.ran" ] || fail_ 'the pool ran although its captures could not be set up' ;;
  esac
  out="$(SHMUTANT_SELECT=t_zz_noclobber bash "$T/suite/test/run.sh" 2>&1)"; rc_is $? 0 "under the unit's noclobber the pool runs and the unit passes"
  has "$out" 't_zz_noclobber: first RC 0, killed.' 'a first call under noclobber captures its pool'
  has "$out" 't_zz_noclobber: second RC 0, killed.' 'and so does a second'
  has "$out" "t_zz_noclobber: the link's target holds [precious]." 'a link at the old stderr name is not written through'
  out="$(SHMUTANT_SELECT=t_zz_lostcapture bash "$T/suite/test/run.sh" 2>&1)"; rc_is $? 1 'a pool whose capture is lost fails its unit'
  has "$out" 't_zz_lostcapture: intact RC 0, killed.' 'a pool whose captures are read back whole reports as it did'
  eq "$(cat "$T/captures.seen" 2>/dev/null)" 0 "a callback finds no capture by name in the unit's directory"
  eq "$(printf '%s\n' "$out" | grep -c '^FAIL: t_zz_lostcapture: fixture: pool could not read its captures back$')" 2 'a stream or a stderr capture that cannot be read back is said, once each'
  has "$out" 't_zz_lostcapture: stream unread RC 2.' 'RC is 2 for a lost stream, whatever the pool returned'
  has "$out" 't_zz_lostcapture: stderr unread RC 2.' 'and for a lost stderr capture'
}

t_suite_removes_a_unit_directory_only_while_it_is_the_runners() {
  # A copy of this suite with one extra unit, which moves the directory the runner made for it aside
  # and moves a directory of the caller's, holding a file, into that path. However the unit then ends
  # (through its EXIT trap; killing itself; without its EXIT trap; the suite sent TERM; a harness
  # failure), the caller's directory and its file survive, the refusal names the path, and the
  # directory moved aside is left where it is. The same unit leaving its directory in place has it
  # removed when it ends through its EXIT trap or by the suite's TERM, and kept, named, when its last
  # snapshot never reached the runner. Only the runner checks and removes it, never the unit's shell
  # nor before the unit's leftovers are swept and shown gone from records that reached it whole (a
  # harness failure, a leftover the sweep could not kill, an interrupted sweep, a record that could
  # not be read or was cut, leaves the path as it is), and a symlink is refused too. The unit can
  # name none of the sweep's files. A leftover the fixture needs swept is first seen by the sampler
  # (seen_by_sampler), not given a fixed time to be.
  [ "$(tail -n 1 "$here/run.sh")" = 'main "$@"' ] || { fail_ 'run.sh no longer ends with main "$@"'; return; }
  # The copy makes its directories in this unit's, which one case below makes unsearchable for a time.
  mkdir "$T/tmp" && export TMPDIR="$T/tmp" || { fail_ 'fixture: could not make the copy'"'"'s TMPDIR'; return; }
  mkdir -p "$T/suite/test"
  cp -- "$SHMUTANT" "$T/suite/shmutant.sh"
  local qt; printf -v qt '%q' "$T"
  { sed '$d' "$here/run.sh"
    cat <<EOF
  t_zz_swaps() {
    echo "\$T" > $qt/swaps.dir
    if [ -n "\${LINK:-}" ]; then mv -- "\$T" $qt/swaps.aside && ln -s $qt/callers "\$T" || { echo 'fixture: the link failed'; exit 1; }
    elif [ -z "\${KEEP:-}" ]; then mv -- "\$T" $qt/swaps.aside && mv -- $qt/callers "\$T" || { echo 'fixture: the swap failed'; exit 1; }; fi
    case "\${HOW:-}" in
      selfkill) kill -KILL "\$BASHPID" ;;
      untrap)   trap - EXIT ;;
      rmself)   cd / && rm -rf -- "\$T" ;;
      signal)   : > $qt/swaps.started; sleep 10 ;;
      harness)  sleep 30 > /dev/null 2>&1 & note_started $qt/swaps.pid; seen_by_sampler \$! ;;
      # A leftover only the sampler saw: its parent ends once the sampler has recorded it, so the
      # unit's last snapshot does not name it.
      orphan) ( sleep 30 > /dev/null 2>&1 & note_started $qt/swaps.pid; seen_by_sampler \$! ) ;;
      # A leftover in a group of its own, which a TERM sent to the unit's group does not reach.
      survivor|unsampled)
        set -m; sleep 30 > /dev/null 2>&1 & note_started $qt/swaps.pid; set +m
        [ "\$HOW" = unsampled ] || seen_by_sampler \$!
        [ -z "\${LATE:-}" ] || { : > $qt/swaps.started; sleep 10; } ;;
      # What the unit can see of the sweep, once the sampler has seen a leftover: the entries of
      # TMPDIR, where the sweep makes its files, and every shell variable naming a path there.
      names)
        set -m; sleep 30 > /dev/null 2>&1 & note_started $qt/swaps.pid; set +m
        seen_by_sampler \$! && { ls -A "\$TMPDIR"; tmp_names; } > $qt/swaps.names ;;
    esac
  }
EOF
    printf '%s\n' 'eval "_real_dir_id() $(declare -f _shmutant_dir_id | sed 1d)"' \
      '_shmutant_dir_id() {' \
      '  _real_dir_id "$@"' \
      '  [ -n "${SWAP_RACE:-}" ] && [ "${FUNCNAME[1]:-}" = _real_dir_remove ] && [ ! -e "$SWAP_RACE/raced" ] || return 0' \
      '  [ -n "${_unit:-}" ] || [ -n "$(left_running "$SWAP_RACE/swaps.pid" 2>/dev/null)" ] || return 0' \
      '  : > "$SWAP_RACE/raced"; mv -- "$1" "$SWAP_RACE/swaps.aside" && mv -- "$SWAP_RACE/callers" "$1"' \
      '}' \
      'eval "_real_kill_twice() $(declare -f _shmutant_kill_tree_twice | sed 1d)"' \
      '_shmutant_kill_tree_twice() { [ -n "${SURVIVE:-}" ] && [ "${FUNCNAME[1]:-}" = _real_sweep_unit ] && return 0; _real_kill_twice "$@"; }' \
      'eval "_real_sample_unit() $(declare -f sample_unit | sed 1d)"' \
      'sample_unit() { [ -z "${SAMPLER_FAILS:-}" ] || return 3; _real_sample_unit "$@"; }' \
      'eval "_real_sweep_unit() $(declare -f sweep_unit | sed 1d)"' \
      'sweep_unit() {' \
      '  [ "${HOW:-}" != harness ] || { echo "run.sh: cannot set up the sweep for $1" >&2; exit 2; }' \
      '  if [ -n "${TERM_IN_SWEEP:-}" ] && [ ! -e "$TERM_IN_SWEEP" ]; then : > "$TERM_IN_SWEEP"; kill -TERM "$$"; fi; _real_sweep_unit "$@"' \
      '}' \
      'eval "_real_sweep_read() $(declare -f sweep_read | sed 1d)"' \
      'sweep_read() {' \
      '  case "${CAT_FAILS:-}" in "$1:before") return 1 ;; "$1:after") _real_sweep_read "$@"; return 1 ;; esac' \
      '  _real_sweep_read "$@" || return' \
      '  [ -n "${TERM_IN_READ:-}" ] && [ "$1" = record ] && [ ! -e "$TERM_IN_READ" ] && : > "$TERM_IN_READ" && kill -TERM "$$"' \
      '  return 0' \
      '}' \
      'eval "_real_sweep_file_name() $(declare -f sweep_file_name | sed 1d)"' \
      'sweep_file_name() { [ -z "${NAMED_IN_SWEEP:-}" ] || case " ${FUNCNAME[*]} " in *" sweep_unit "*) echo "$1" >> "$NAMED_IN_SWEEP" ;; esac; _real_sweep_file_name "$@"; }' \
      'eval "_real_dir_remove() $(declare -f unit_dir_remove | sed 1d)"' \
      'unit_dir_remove() {' \
      '  local r=0' \
      '  if [ -n "${TERM_BEFORE_REMOVE:-}" ] && [ "${FUNCNAME[1]:-}" = main ] && [ ! -e "$TERM_BEFORE_REMOVE" ]; then : > "$TERM_BEFORE_REMOVE"; kill -TERM "$$"; fi' \
      '  [ -z "${HIDE:-}" ] || chmod a-x -- "${T%/*}"; _real_dir_remove || r=$?; [ -z "${HIDE:-}" ] || chmod u+x -- "${T%/*}"; return "$r"' \
      '}'
    mirror_samples
    # A line the sampler counts once more than it writes: what a record cut after it was written reads as.
    printf '%s\n' 'eval "_real_sample_put_cut() $(declare -f sample_put | sed 1d)"' \
      'sample_put() { _real_sample_put_cut "$@" || return 1; [ -z "${CUT:-}" ] || [ -e "$CUT" ] || { : > "$CUT"; SAMPLE_LINES=$(( SAMPLE_LINES + 1 )); }; }' \
      'main "$@"'
  } > "$T/suite/test/run.sh"
  export SAMPLE_MIRROR="$T/sampled"
  local how keep out rc want dir pid suite refusal
  for how in trap selfkill untrap signal harness; do
    for keep in '' 1; do
      rm -rf -- "$T/swaps.aside" "$T/swaps.dir" "$T/swaps.started" "$T/swaps.pid" "$T/callers"
      mkdir "$T/callers" && : > "$T/callers/precious" || { fail_ 'fixture: could not make the caller'"'"'s directory'; return; }
      rc=0
      if [ "$how" = signal ]; then
        KEEP="$keep" HOW="$how" SHMUTANT_SELECT=t_zz_swaps bash "$T/suite/test/run.sh" > "$T/swaps.out" 2>&1 & suite=$!
        if wait_for "$T/swaps.started"; then kill -TERM "$suite"; else fail_ "fixture: t_zz_swaps never started (keep=[$keep])"; kill -KILL "$suite" 2>/dev/null; fi
        wait "$suite" 2>/dev/null || rc=$?
        want=143
      else
        KEEP="$keep" HOW="$how" SHMUTANT_SELECT=t_zz_swaps bash "$T/suite/test/run.sh" > "$T/swaps.out" 2>&1 || rc=$?
        case "$how" in harness) want=2 ;; trap) want=$(( keep ? 0 : 1 )) ;; *) want=1 ;; esac
      fi
      out="$(cat "$T/swaps.out")"
      rc_is "$rc" "$want" "the suite's status when the unit ends by $how (keep=[$keep])"
      for pid in $(left_running "$T/swaps.pid" 2>/dev/null); do kill -KILL "$pid" 2>/dev/null; wait_gone "$pid"; done
      dir="$(cat "$T/swaps.dir" 2>/dev/null)"
      [ -n "$dir" ] || { fail_ "fixture: t_zz_swaps never recorded its directory ($how, keep=[$keep]): [$out]"; continue; }
      refusal="$dir could not be shown to be the directory the runner made for it, so it was not removed"
      if [ "$how" = harness ] || [ "$how" = selfkill ] || [ "$how" = untrap ]; then
        # Before the sweep (harness), or with no last snapshot to sweep (a unit killed before its EXIT
        # trap ran, or one that removed it), whatever is at the path is left there: a leftover could
        # still swap it.
        refusal="its directory $dir was left in place, because what the unit left behind was not shown to be gone"
        has "$out" "$refusal" "a unit that ends by $how leaves the path as it is (keep=[$keep])"
        [ "$how" = harness ] || has "$out" 'FAIL: t_zz_swaps: its last snapshot did not reach the runner whole' "and says its last snapshot is missing ($how, keep=[$keep])"
        if [ -n "$keep" ]; then [ -d "$dir" ] || fail_ "a unit that ended by $how had its directory removed"; rm -rf -- "$dir"
        elif [ -e "$dir/precious" ]; then rm -rf -- "$dir"
        else fail_ "a directory the unit moved into its own path was removed when it ended by $how"; fi
      elif [ -n "$keep" ]; then
        [ ! -e "$dir" ] || { fail_ "the directory of a unit that left it in place was not removed ($how)"; rm -rf -- "$dir"; }
        hasnt "$out" 'could not be shown' "and nothing was refused ($how)"
      else
        if [ -e "$dir/precious" ]; then mv -- "$dir" "$T/callers.kept" && rm -rf -- "$T/callers.kept"
        else fail_ "a directory the unit moved into its own path was removed when it ended by $how"; fi
        has "$out" "$refusal" "and the refusal names the path ($how)"
        [ -d "$T/swaps.aside" ] || fail_ "the directory the unit moved aside was looked for and removed ($how)"
      fi
    done
  done
  # Which line said so: the unit's verdict and the runner's, or the harness's own report.
  rm -rf -- "$T/swaps.aside" "$T/callers"; mkdir "$T/callers"; : > "$T/callers/precious"
  out="$(KEEP='' HOW=trap SHMUTANT_SELECT=t_zz_swaps bash "$T/suite/test/run.sh" 2>/dev/null)"
  dir="$(cat "$T/swaps.dir" 2>/dev/null)"
  has "$out" "FAIL: t_zz_swaps: $dir could not be shown to be the directory the runner made for it, so it was not removed by the runner" 'the runner fails the unit'
  has "$out" 'run.sh: 1 unit(s) ran, 1 failed' 'and the unit is counted as failed'
  [ -z "$dir" ] || rm -rf -- "$dir"
  rm -rf -- "$T/swaps.aside" "$T/callers"; mkdir "$T/callers"; : > "$T/callers/precious"
  out="$(KEEP='' HOW=harness SHMUTANT_SELECT=t_zz_swaps bash "$T/suite/test/run.sh" 2>&1 >/dev/null)"
  for pid in $(left_running "$T/swaps.pid" 2>/dev/null); do kill -KILL "$pid" 2>/dev/null; wait_gone "$pid"; done
  dir="$(cat "$T/swaps.dir" 2>/dev/null)"
  has "$out" "run.sh: t_zz_swaps: its directory $dir was left in place, because what the unit left behind was not shown to be gone and could still put another directory there" 'a harness failure says so on stderr'
  [ -z "$dir" ] || rm -rf -- "$dir"
  # The check and the removal are two steps, taken only by the runner once the unit's leftovers are
  # swept. A swap right after a check made while a process of the unit's could still run (in the
  # unit's own shell, or with its leftover alive at a harness failure) finds no such check made.
  for how in trap harness; do
    rm -rf -- "$T/swaps.aside" "$T/callers" "$T/raced" "$T/swaps.pid"; mkdir "$T/callers"; : > "$T/callers/precious"
    out="$(SWAP_RACE="$T" KEEP=1 HOW="$how" SHMUTANT_SELECT=t_zz_swaps bash "$T/suite/test/run.sh" 2>&1)"
    for pid in $(left_running "$T/swaps.pid" 2>/dev/null); do kill -KILL "$pid" 2>/dev/null; wait_gone "$pid"; done
    [ ! -e "$T/raced" ] || fail_ "the directory was checked for removal while a process of the unit's could still swap it ($how): [$out]"
    [ -e "$T/callers/precious" ] || fail_ "a directory swapped in between the check and the removal lost its file ($how)"
    dir="$(cat "$T/swaps.dir" 2>/dev/null)"
    if [ "$how" = trap ]; then [ -n "$dir" ] && [ ! -e "$dir" ] || fail_ "the directory of a unit that left it in place was not removed: [$out]"
    else [ -z "$dir" ] || rm -rf -- "$dir"; fi
  done
  # A sweep that could not kill what the unit left behind (survivor), or that swept a record its
  # sampler could not keep (unsampled), does not let the directory go, after the unit ends or when
  # the suite is sent TERM (late): the leftover could still swap it.
  local late kind why
  for kind in survivor unsampled; do
    case "$kind" in
      survivor)  why='FAIL: t_zz_swaps: 1 process(es) outlived the unit and could not be killed' ;;
      unsampled) why='FAIL: t_zz_swaps: the descendant sampler could not start' ;;
    esac
    for late in '' 1; do
      rm -rf -- "$T/swaps.aside" "$T/callers" "$T/raced" "$T/swaps.pid" "$T/swaps.started"; mkdir "$T/callers"; : > "$T/callers/precious"
      rc=0
      if [ -n "$late" ]; then
        SURVIVE="${kind%unsampled}" SAMPLER_FAILS="${kind%survivor}" LATE=1 SWAP_RACE="$T" KEEP=1 HOW="$kind" SHMUTANT_SELECT=t_zz_swaps bash "$T/suite/test/run.sh" > "$T/swaps.out" 2>&1 & suite=$!
        if wait_for "$T/swaps.started"; then kill -TERM "$suite"; else fail_ "fixture: t_zz_swaps never started ($kind)"; kill -KILL "$suite" 2>/dev/null; fi
        wait "$suite" 2>/dev/null || rc=$?
        want=143
      else
        SURVIVE="${kind%unsampled}" SAMPLER_FAILS="${kind%survivor}" SWAP_RACE="$T" KEEP=1 HOW="$kind" SHMUTANT_SELECT=t_zz_swaps bash "$T/suite/test/run.sh" > "$T/swaps.out" 2>&1 || rc=$?
        want=1
      fi
      out="$(cat "$T/swaps.out")"
      for pid in $(left_running "$T/swaps.pid" 2>/dev/null); do kill -KILL "$pid" 2>/dev/null; wait_gone "$pid"; done
      rc_is "$rc" "$want" "the suite's status ($kind, late=[$late])"
      has "$out" "$why" "and why the leftovers are not known gone is reported ($kind, late=[$late])"
      [ ! -e "$T/raced" ] || fail_ "the directory was checked for removal while a leftover could still swap it ($kind, late=[$late]): [$out]"
      [ -e "$T/callers/precious" ] || fail_ "a directory a leftover swapped in lost its file ($kind, late=[$late])"
      dir="$(cat "$T/swaps.dir" 2>/dev/null)"
      has "$out" "its directory $dir was left in place, because what the unit left behind was not shown to be gone" "and its directory is left in place, and named ($kind, late=[$late])"
      [ -n "$dir" ] && [ -d "$dir" ] || fail_ "the directory of a unit whose leftovers were not shown gone was removed ($kind, late=[$late])"
      [ -z "$dir" ] || rm -rf -- "$dir"
    done
  done
  # The unit can name none of the sweep's files: each is made by mktemp and opened, and its name
  # removed, before the unit runs, and none is named while the unit's leftovers are swept. TMPDIR
  # holds only the units' directories while the unit runs, and no variable the unit inherits names a
  # path there but its own directory. The records are read through the runner's descriptors, so its
  # leftover is swept and the directory goes.
  local names listed
  rm -rf -- "$T/swaps.aside" "$T/callers" "$T/raced" "$T/swaps.pid" "$T/swaps.names" "$T/named-in-sweep"; mkdir "$T/callers"; : > "$T/callers/precious"
  # A line an earlier run left in the mirror is gone once this run's copy starts (mirror_samples).
  printf 'stale-line\n' >> "$SAMPLE_MIRROR"
  rc=0; out="$(NAMED_IN_SWEEP="$T/named-in-sweep" SWAP_RACE="$T" KEEP=1 HOW=names SHMUTANT_SELECT=t_zz_swaps bash "$T/suite/test/run.sh" 2>&1)" || rc=$?
  ! command -p grep -qx stale-line "$SAMPLE_MIRROR" || fail_ 'a line an earlier run left in the sample mirror survived into this run'
  [ ! -s "$T/named-in-sweep" ] || fail_ "the sweep named a file of its own while the unit's leftovers ran: [$(cat "$T/named-in-sweep")]"
  pid="$(left_running "$T/swaps.pid" 2>/dev/null)"
  [ -z "$pid" ] || { fail_ "the leftover of a unit that looked for the sweep's files outlived the sweep"; kill -KILL "$pid" 2>/dev/null; wait_gone "$pid"; }
  rc_is "$rc" 1 'a unit that leaves a process fails'
  has "$out" 'FAIL: t_zz_swaps: 1 process(es) outlived the unit and were killed' 'and its leftover is swept from the records it cannot name'
  dir="$(cat "$T/swaps.dir" 2>/dev/null)"
  if [ ! -s "$T/swaps.names" ]; then fail_ "fixture: t_zz_swaps never listed what it can see of the sweep: [$out]"
  elif ! listed="$(cat "$T/swaps.names")" || [ -z "$listed" ]; then fail_ 'fixture: what t_zz_swaps listed of the sweep could not be read'
  # A variable holding the unit's own directory, a path below it, or its identity (`inode:path`,
  # T_ID) is the unit's: compared whole. A filter that failed is not a list that came back empty.
  elif ! names="$(set -o pipefail; printf '%s\n' "$listed" | { command -p grep -vxF -- "${dir##*/}" || [ "$?" = 1 ]; } | names_outside "$dir")"; then
    fail_ 'what t_zz_swaps listed of the sweep could not be filtered'
  else
    eq "$names" '' 'the unit can name no file of the sweep'"'"'s, in TMPDIR or in a variable'
  fi
  [ -n "$dir" ] && [ ! -e "$dir" ] || fail_ "the directory of a unit whose records were whole was not removed: [$out]"
  # A mirror that cannot be emptied stops the copy before any unit runs.
  rc=0; out="$(SAMPLE_MIRROR="$T/no-such-dir/mirror" KEEP=1 HOW=trap SHMUTANT_SELECT=t_zz_swaps bash "$T/suite/test/run.sh" 2>&1)" || rc=$?
  rc_is "$rc" 2 'a copy whose sample mirror cannot be emptied stops'
  hasnt "$out" 'unit(s) ran' 'before any unit runs'
  # The suite sent TERM just after the first sweep read the sampler's record (TERM_IN_READ) sweeps
  # again from a descriptor of its own, so the whole record is swept a second time, not what the
  # first read left; or as the first sweep begins its kill (TERM_IN_SWEEP). The leftover is one only
  # the sampler's record names. Either way an interrupted sweep never lets the directory go.
  local at
  for at in TERM_IN_READ TERM_IN_SWEEP; do
    rm -rf -- "$T/swaps.aside" "$T/callers" "$T/raced" "$T/swaps.pid" "$T/termed"; mkdir "$T/callers"; : > "$T/callers/precious"
    rc=0; out="$(env "$at=$T/termed" SURVIVE=1 SWAP_RACE="$T" KEEP=1 HOW=orphan SHMUTANT_SELECT=t_zz_swaps bash "$T/suite/test/run.sh" 2>&1)" || rc=$?
    pid="$(left_running "$T/swaps.pid" 2>/dev/null)"
    [ -e "$T/termed" ] || fail_ "fixture: the suite was never sent TERM ($at): [$out]"
    rc_is "$rc" 143 "the suite sent TERM as it sweeps ends by TERM ($at)"
    has "$out" 'run.sh: t_zz_swaps: left behind' "and the second sweep still finds the leftover in the whole record ($at)"
    [ ! -e "$T/raced" ] || fail_ "an interrupted sweep let the directory be checked for removal ($at): [$out]"
    [ -e "$T/callers/precious" ] || fail_ "a directory a leftover swapped in after an interrupted sweep lost its file ($at)"
    dir="$(cat "$T/swaps.dir" 2>/dev/null)"
    [ -n "$dir" ] && [ -d "$dir" ] || fail_ "the directory of a unit whose sweep was interrupted was removed ($at): [$out]"
    [ -z "$dir" ] || rm -rf -- "$dir"
    for pid in $pid; do kill -KILL "$pid" 2>/dev/null; wait_gone "$pid"; done
  done
  # The same once the sweep is done and found a survivor, just before the runner would check the
  # directory: the interrupted suite owes no second sweep, and still leaves the directory in place.
  rm -rf -- "$T/swaps.aside" "$T/callers" "$T/raced" "$T/swaps.pid" "$T/termed"; mkdir "$T/callers"; : > "$T/callers/precious"
  rc=0; out="$(TERM_BEFORE_REMOVE="$T/termed" SURVIVE=1 SWAP_RACE="$T" KEEP=1 HOW=survivor SHMUTANT_SELECT=t_zz_swaps bash "$T/suite/test/run.sh" 2>&1)" || rc=$?
  for pid in $(left_running "$T/swaps.pid" 2>/dev/null); do kill -KILL "$pid" 2>/dev/null; wait_gone "$pid"; done
  rc_is "$rc" 143 'the suite sent TERM after a sweep that left a survivor ends by TERM'
  [ ! -e "$T/raced" ] || fail_ "a sweep that left a survivor let the directory be checked for removal once interrupted: [$out]"
  [ -e "$T/callers/precious" ] || fail_ 'a directory a survivor swapped in after an interrupted sweep lost its file'
  dir="$(cat "$T/swaps.dir" 2>/dev/null)"
  [ -n "$dir" ] && [ -d "$dir" ] || fail_ "the directory of a unit with a survivor was removed once the suite was interrupted: [$out]"
  [ -z "$dir" ] || rm -rf -- "$dir"
  # A read of a record that fails, before its first byte or after all of it, fails the unit and keeps
  # the directory, never reading as an empty record: the sampler's record (what was read of it is
  # still swept), and the last snapshot, here of a unit that removed its own directory and exited 0.
  local how_cat
  for how_cat in record:after record:before final:before; do
    rm -rf -- "$T/swaps.aside" "$T/callers" "$T/raced" "$T/swaps.pid"
    case "$how_cat" in final:*) how=rmself ;; *) how=survivor ;; esac
    rc=0; out="$(CAT_FAILS="$how_cat" KEEP=1 HOW="$how" SHMUTANT_SELECT=t_zz_swaps bash "$T/suite/test/run.sh" 2>&1)" || rc=$?
    pid="$(left_running "$T/swaps.pid" 2>/dev/null)"
    if [ "$how_cat" = record:after ]; then
      [ -z "$pid" ] || fail_ "the leftover named in a record whose read failed after it outlived the sweep: [$out]"
    fi
    for pid in $pid; do kill -KILL "$pid" 2>/dev/null; wait_gone "$pid"; done
    rc_is "$rc" 1 "a unit whose record could not be read fails ($how_cat)"
    case "$how_cat" in
      record:*) has "$out" 'FAIL: t_zz_swaps: its sweep record could not be read' "and says so ($how_cat)" ;;
      final:*)  has "$out" 'FAIL: t_zz_swaps: its last snapshot could not be read' "and says so ($how_cat)" ;;
    esac
    dir="$(cat "$T/swaps.dir" 2>/dev/null)"
    if [ "$how" = rmself ]; then [ -n "$dir" ] && [ ! -e "$dir" ] || fail_ "fixture: the unit did not remove its own directory: [$out]"
    else [ -n "$dir" ] && [ -d "$dir" ] || fail_ "the directory of a unit whose record could not be read was removed ($how_cat): [$out]"; fi
    [ -z "$dir" ] || rm -rf -- "$dir"
  done
  # A sampler's record whose last line does not count the lines before it was cut or added to after
  # the sampler wrote it: that fails the unit, and the directory is left in place.
  rm -rf -- "$T/swaps.aside" "$T/callers" "$T/raced" "$T/swaps.pid" "$T/cut"
  rc=0; out="$(CUT="$T/cut" KEEP=1 HOW=survivor SHMUTANT_SELECT=t_zz_swaps bash "$T/suite/test/run.sh" 2>&1)" || rc=$?
  for pid in $(left_running "$T/swaps.pid" 2>/dev/null); do kill -KILL "$pid" 2>/dev/null; wait_gone "$pid"; done
  [ -e "$T/cut" ] || fail_ "fixture: the sampler never wrote a line to miscount: [$out]"
  rc_is "$rc" 1 'a unit whose sampler record was cut fails'
  has "$out" 'FAIL: t_zz_swaps: its sweep record is not the one the sampler wrote' 'and says so'
  dir="$(cat "$T/swaps.dir" 2>/dev/null)"
  [ -n "$dir" ] && [ -d "$dir" ] || fail_ "the directory of a unit whose sampler record was cut was removed: [$out]"
  [ -z "$dir" ] || rm -rf -- "$dir"
  # A path whose parent cannot be searched cannot be shown absent: the directory there is reported as
  # not removed, not taken for gone. (Root searches any directory, so this cannot be set up as root.)
  if [ "$(id -u)" != 0 ]; then
    rm -rf -- "$T/swaps.aside" "$T/callers"
    rc=0; out="$(HIDE=1 KEEP=1 HOW=trap SHMUTANT_SELECT=t_zz_swaps bash "$T/suite/test/run.sh" 2>&1)" || rc=$?
    chmod u+x -- "$T/tmp" 2>/dev/null
    dir="$(cat "$T/swaps.dir" 2>/dev/null)"
    rc_is "$rc" 1 'a unit whose directory cannot be looked up fails'
    has "$out" "FAIL: t_zz_swaps: its directory $dir could not be removed by the runner" 'and its directory is reported as not removed'
    [ -n "$dir" ] && [ -d "$dir" ] || fail_ 'fixture: the directory that could not be looked up is gone'
    [ -z "$dir" ] || rm -rf -- "$dir"
  else echo "note: $_unit: running as root; a parent directory root cannot search cannot be made"; fi
  # A symlink put at the path, even to a directory, is not the runner's directory either: left as it is.
  rm -rf -- "$T/swaps.aside" "$T/callers"; mkdir "$T/callers"; : > "$T/callers/precious"
  out="$(LINK=1 HOW=trap SHMUTANT_SELECT=t_zz_swaps bash "$T/suite/test/run.sh" 2>&1)"; rc_is $? 1 'a unit that puts a symlink at its path fails'
  dir="$(cat "$T/swaps.dir" 2>/dev/null)"
  has "$out" "FAIL: t_zz_swaps: $dir could not be shown to be the directory the runner made for it, so it was not removed by the runner" 'and the runner refuses it'
  [ -n "$dir" ] && [ -L "$dir" ] || fail_ 'the symlink a unit put at its path was removed'
  [ -e "$T/callers/precious" ] || fail_ 'the directory a symlink at the unit'"'"'s path named lost its file'
  [ -z "$dir" ] || rm -f -- "$dir"
}

t_suite_runs_no_unit_where_ps_cannot_run() {
  # A copy of this suite with one unit that leaves a marker, and a copy of that in which ps cannot
  # be executed: that one exits 2 with one line on stderr before it runs any unit, or sets up the
  # sweep — given a TMPDIR that does not exist, setting it up first would fail with another line.
  # The first copy runs the unit, and exits 2 only for a selection that matches nothing.
  [ "$(tail -n 1 "$here/run.sh")" = 'main "$@"' ] || { fail_ 'run.sh no longer ends with main "$@"'; return; }
  local out qt cause='run.sh: ps cannot run here (sandboxed?); the suite needs it, so no unit was run. Run the suite outside the sandbox.'
  # The unit is written as source, so this directory goes into it quoted for the shell.
  printf -v qt '%q' "$T"
  mkdir -p "$T/suite/test" "$T/suite-nops/test"
  cp -- "$SHMUTANT" "$T/suite/shmutant.sh"
  cp -- "$SHMUTANT" "$T/suite-nops/shmutant.sh"
  { sed '$d' "$here/run.sh"
    printf '%s\n' "t_zz_ran() { : > $qt/ran; }" 'main "$@"'
  } > "$T/suite/test/run.sh"
  { sed '$d' "$T/suite/test/run.sh"
    printf '%s\n' 'command() { [ "$1 $2" = "-p ps" ] && return 126; builtin command "$@"; }' 'main "$@"'
  } > "$T/suite-nops/test/run.sh"
  out="$(SHMUTANT_SELECT=t_zz_ran bash "$T/suite-nops/test/run.sh" 2> "$T/err")"; rc_is $? 2 'where ps cannot run, the suite exits 2'
  eq "$(cat "$T/err")" "$cause" 'one line on stderr names the cause and the remedy'
  eq "$out" '' 'nothing on stdout, so no FAIL line and no summary'
  [ ! -e "$T/ran" ] || fail_ 'a unit ran although ps cannot run'
  out="$(TMPDIR="$T/missing" SHMUTANT_SELECT=t_zz_ran bash "$T/suite-nops/test/run.sh" 2> "$T/err")"; rc_is $? 2 'where ps cannot run and TMPDIR does not exist, the suite exits 2'
  eq "$(cat "$T/err")" "$cause" 'naming ps, which it checks before it sets up the sweep'
  out="$(SHMUTANT_SELECT=t_zz_ran bash "$T/suite/test/run.sh" 2>&1)"; rc_is $? 0 'where ps runs, the unit runs'
  [ -e "$T/ran" ] || fail_ 'fixture: where ps runs, the marker unit left no marker'
  has "$out" 'run.sh: 1 unit(s) ran, 0 failed' 'and the summary counts it'
  out="$(SHMUTANT_SELECT=t_zz_none bash "$T/suite/test/run.sh" 2> "$T/err")"; rc_is $? 2 'a selection that matches no unit exits 2'
  eq "$(cat "$T/err")" 'run.sh: no unit matched the selection [t_zz_none]' 'with one line on stderr naming the selection'
  eq "$out" '' 'and nothing on stdout'
}

t_ps_runs_needs_ps_to_report_this_shell() {
  # fake_ps <output> <status> — the probe's verdict when ps prints <output> and returns <status>.
  fake_ps() {
    local ps_out="$1" ps_rc="$2"
    ( command() { [ "$1 $2" = '-p ps' ] && { printf '%s' "$ps_out"; return "$ps_rc"; }; builtin command "$@"; }
      ps_runs )
  }
  ps_runs || fail_ 'ps runs here, yet the probe said it does not'
  fake_ps '' 126 && fail_ 'a ps that could not be executed passed the probe'
  fake_ps "$$" 1 && fail_ 'a ps that reported this pid but failed passed the probe'
  fake_ps '' 0 && fail_ 'a ps that printed nothing passed the probe'
  fake_ps "$(( $$ + 1 ))" 0 && fail_ 'a ps that reported another pid passed the probe'
  fake_ps "$$"$'\n'"$$" 0 && fail_ 'a ps that reported this pid twice passed the probe'
  fake_ps "  $$ "$'\n' 0 || fail_ 'a ps that reported this pid padded with blanks failed the probe'
}

t_seen_by_sampler_matches_the_process_now() {
  # A mirrored line for the pid with another start (a number reused since) is not the process now at
  # that pid: the handshake waits, and fails, rather than pass on it. The line with its start passes.
  sleep 30 > /dev/null 2>&1 & local p=$! real stale rc
  real="$(_shmutant_identity "$p")" || { fail_ 'fixture: no identity for the sleep'; kill -KILL "$p"; wait "$p" 2>/dev/null; return; }
  case "$real" in e*) stale=e99999 ;; *[!0-9]*) stale='Thu Jan  1 00:00:00 1970' ;; *) stale=1 ;; esac
  printf '%s:%s\n' "$p" "$stale" > "$T/mirror"
  rc=0; ( SAMPLE_MIRROR="$T/mirror"; _failed=0; seen_by_sampler "$p" > /dev/null ) || rc=$?
  rc_is "$rc" 1 'a mirrored line carrying another start passed the handshake'
  printf '%s:%s\n' "$p" "$real" >> "$T/mirror"
  rc=0; ( SAMPLE_MIRROR="$T/mirror"; seen_by_sampler "$p" > /dev/null ) || rc=$?
  rc_is "$rc" 0 'the mirrored line carrying the start of the process now at the pid failed the handshake'
  kill -KILL "$p" 2>/dev/null; wait "$p" 2>/dev/null
}

t_sampler_state_probe_gives_up_on_a_stalled_ps() {
  # The two sampler waits look for a sampler held stopped through sampler_stopped, whose process-table
  # read is bounded: a ps that stalls is given up on and read as no state, never waited on, so neither
  # wait can hang the run on it. Modelled by a state read whose ps never answers.
  sleep 60 > /dev/null 2>&1 & local p=$!
  local t0 t1 rc
  stop_shown "$p" || fail_ 'fixture: the process could not be stopped'
  sampler_stopped "$p" || fail_ 'fixture: a stopped process was not shown stopped'
  t0=$SECONDS
  ( command() {
      if [ "${1:-}" = -p ] && [ "${2:-}" = ps ] && case "$*" in *stat=*) true ;; *) false ;; esac; then exec sleep 30; fi
      builtin command "$@"
    }
    sampler_stopped "$p" ); rc=$?
  t1=$SECONDS
  rc_is "$rc" 1 'a state read whose ps stalled is read as no state'
  [ $(( t1 - t0 )) -le 15 ] || fail_ "a state read whose ps stalled was waited on for $(( t1 - t0 )) s"
  kill -KILL "$p" 2>/dev/null; wait "$p" 2>/dev/null
}

t_names_outside_compares_a_path_byte_for_byte() {
  # A directory whose name holds a backslash is matched as it is, not as awk would read an escape.
  # A quote is part of a raw value, so a path that only adds one is another path, never inside.
  local d='/tmp/a\tb' got
  got="$(printf '%s\n' "T=$d" "PWD=$d/sub" "T_ID=12:$d" "OTHER=/tmp/a	b" "NEAR=${d}c" "QUOTED=${d}'" | names_outside "$d")"
  eq "$got" "OTHER=/tmp/a	b"$'\n'"NEAR=${d}c"$'\n'"QUOTED=${d}'" 'only the values outside the directory are named'
}

t_unit_leftovers_fails_closed() {
  # Every identity recorded for a pid is checked: a stale one recorded first (a reused pid) must
  # not hide the live process now at that number.
  sleep 30 > /dev/null 2>&1 & local leak=$!
  local real stale
  real="$(_shmutant_identity "$leak")" || { fail_ 'fixture: no identity for the sleep'; kill -KILL "$leak"; wait "$leak" 2>/dev/null; return; }
  case "$real" in e*) stale=e1 ;; *[!0-9]*) stale='Thu Jan  1 00:00:00 1970' ;; *) stale=1 ;; esac
  left=(); unit_leftovers "$leak:$stale" "$leak:$real"
  case " ${left[*]%%:*} " in *" $leak "*) ;; *) fail_ 'a live process recorded after a stale identity at its pid was not reported' ;; esac
  # Named from the table that found it: once it has gone, that line is all there is to name it by.
  case $'\n'"${left_named[*]-}" in *$'\n'"$leak "*' sleep 30'*) ;; *) fail_ "a leftover was not named from the table that found it: [${left_named[*]-}]" ;; esac
  # Elapsed-time identities a second apart both match one live process: it is still one leftover.
  ( _shmutant_identity_table() { SHMUTANT_START=(["$leak"]=e100); }
    left=(); unit_leftovers "$leak:e100" "$leak:e101"
    [ "${#left[@]}" = 1 ] || { echo "FAIL: $_unit: one live process sampled under two elapsed-time identities was counted ${#left[@]} times"; exit 1; } ) || _failed=1
  # An identity table that cannot be read clears nothing: the leftovers are unverified, not absent.
  ( _shmutant_identity_table() { SHMUTANT_START=(); }
    left=(); unit_leftovers "$leak:$real"
    [ "$left_unverified" = 1 ] || { echo "FAIL: $_unit: an unreadable identity table passed the unit as clean"; exit 1; } ) || _failed=1
  ( _shmutant_identity_table() { SHMUTANT_START=(); }
    left=(); unit_leftovers
    [ "$left_unverified" = 1 ] || { echo "FAIL: $_unit: an unreadable identity table passed a unit with no samples as clean"; exit 1; } ) || _failed=1
  # A sample taken while its table could not be read says so, and that too is unverified.
  left=(); unit_leftovers unverified
  [ "$left_unverified" = 1 ] || fail_ 'a sample recorded while its table could not be read passed as clean'
  # A line that is not a record names no process: one whose pid is not a number, `*` or `@`
  # included, never matches a live process or reads the whole table for one.
  left=(); unit_leftovers '@:x' '*:x' "x$leak:$real" "end 1" 'done'
  eq "${#left[@]}:$left_unverified" 0:0 'lines that are not records named a leftover'
  kill -KILL "$leak" 2>/dev/null; wait "$leak" 2>/dev/null
}

# shellcheck disable=SC2034
t_cli_sampler_never_signals_a_reaped_sleep() {
  # The CLI sampler ends the sleep in flight when it is stopped. A sleep it already reaped may have
  # given its number to an unrelated process, so the trap must not signal it. The sampler's subshell
  # is taken from the source and run with a slow snapshot and a kill that records a dead target.
  local sub sp="" i=0
  sub="$(cli_sampler_src)"
  [ -n "$sub" ] || { fail_ 'could not find the CLI sampler in the source'; return; }
  : > "$T/snaps"
  ( SHMUTANT_CLI_CHILD=$BASHPID
    _shmutant_snapshot() { printf 'x\n' >> "$T/snaps"; command -p sleep 1; }
    kill() {
      if [ "$1" = -0 ] || [ -z "${1:-}" ]; then builtin kill "$@"; return; fi
      builtin kill -0 "$1" 2>/dev/null || printf '%s\n' "$1" >> "$T/stale"
      builtin kill "$@"
    }
    start_sampler() { eval "$sub"' > /dev/null 2>&1 & sp=$!'; }
    start_sampler
    # stopped once the second snapshot has begun, so the first sleep has already been reaped
    until [ "$(grep -c x "$T/snaps")" -ge 2 ]; do i=$((i + 1)); [ "$i" -lt 200 ] || break; command -p sleep 0.05; done
    builtin kill -TERM "$sp"; wait "$sp" 2>/dev/null )
  [ "$(grep -c x "$T/snaps")" -ge 2 ] || { fail_ 'fixture: the sampler never reached its second snapshot'; return; }
  if [ -s "$T/stale" ]; then fail_ "the sampler's trap signalled a sleep it had already reaped (pid $(head -n 1 "$T/stale"))"; fi
}

# cli_sampler_src — the CLI sampler's subshell, as it stands in the source (empty when not found).
cli_sampler_src() {
  sed -n 's/^  \(( \(local s=""; \)\{0,1\}trap .*kill -0 "\$SHMUTANT_CLI_CHILD".* done )\) 1>&"\$SHMUTANT_CLI_SEEN_W".*/\1/p' "$SHMUTANT"
}

# shellcheck disable=SC2034
t_cli_sampler_samples_under_a_nameref_on_s() {
  # #98: a BASH_ENV file can make the sampler's `s` a nameref to SHMUTANT_CLI_CHILD. Assigned
  # undeclared, the first `s=""` emptied the child's pid and the loop ended before its first
  # sample. The sampler, taken from the source, runs in a function of a shell holding that nameref;
  # its snapshot stub records the sample and stops the sampler with TERM, so it ends either way.
  local sub sp="" i=0
  sub="$(cli_sampler_src)"
  [ -n "$sub" ] || { fail_ 'could not find the CLI sampler in the source'; return; }
  : > "$T/snaps"; : > "$T/end"
  ( shopt -u localvar_inherit
    SHMUTANT_CLI_CHILD=$BASHPID
    declare -g -n s=SHMUTANT_CLI_CHILD
    _shmutant_snapshot() { printf 'x\n' >> "$T/snaps"; builtin kill -TERM "$BASHPID"; }
    start_sampler() { eval "$sub"' > /dev/null 2>&1 & sp=$!'; }
    start_sampler
    until ! builtin kill -0 "$sp" 2>/dev/null; do i=$((i + 1)); [ "$i" -lt 200 ] || break; command -p sleep 0.05; done
    if [ "$i" -ge 200 ]; then printf 'timeout\n' > "$T/end"; _shmutant_ps_end "$sp"; wait "$sp" 2>/dev/null; fi )
  [ -s "$T/snaps" ] || fail_ 'the sampler took no snapshot under a nameref on s to SHMUTANT_CLI_CHILD'
  [ ! -s "$T/end" ] || fail_ 'fixture: the sampler did not end after the TERM its snapshot sent'
}

# shellcheck disable=SC2034
t_cli_sampler_sends_no_kill_0_under_an_integer_s() {
  # #98: a BASH_ENV file can make the sampler's `s` an integer, 0. Assigned undeclared, `s=""` left
  # it 0, and a TERM with no sleep in flight called `kill 0`, which signals the CLI's own process
  # group. The TERM lands at two points, each delivered by the sampler to itself, so no scheduler
  # decides it: during a snapshot (between two sleeps), and right as its trap is installed (before
  # a declaration that came after it). The kill stub forwards only the loop's liveness probe and
  # records every other operand; the handler's own `exit 0` is the proof that it ran.
  local sub sp case i rc want
  sub="$(cli_sampler_src)"
  [ -n "$sub" ] || { fail_ 'could not find the CLI sampler in the source'; return; }
  # The third case is the stub's own: a record it cannot write (readable, not writable) ends the
  # sampler with 3, so a lost `[0]` cannot read as none sent.
  for case in snapshot trap unwritable; do
    : > "$T/snaps"; rm -f "$T/ops"; : > "$T/ops"; : > "$T/end"; sp=""; i=0; want='status 0'
    if [ "$case" = unwritable ]; then
      chmod a-w "$T/ops"
      if : >> "$T/ops" 2>/dev/null; then echo "note: $_unit: a file without write permission is writable here; the stub's own case is skipped"; continue; fi
      want='status 3'
    fi
    ( shopt -u localvar_inherit
      SHMUTANT_CLI_CHILD=$BASHPID
      declare -g -i s=0
      _shmutant_snapshot() { printf 'x\n' >> "$T/snaps"; [ "$case" = trap ] || builtin kill -TERM "$BASHPID"; }
      # shellcheck disable=SC2064
      [ "$case" != trap ] || trap() { builtin trap "$@"; builtin kill -TERM "$BASHPID"; }
      kill() {
        local a
        [ "$#" = 2 ] && [ "$1" = -0 ] && { builtin kill "$@"; return; }
        # A target that could not be recorded ends the sampler with 3: lost evidence is no pass.
        for a in "$@"; do case "$a" in -*) ;; *) printf '[%s]\n' "$a" >> "$T/ops" 2>/dev/null || exit 3 ;; esac; done
        return 0
      }
      start_sampler() { eval "$sub"' > /dev/null 2>&1 & sp=$!'; }
      start_sampler
      until ! builtin kill -0 "$sp" 2>/dev/null; do i=$((i + 1)); [ "$i" -lt 200 ] || break; command -p sleep 0.05; done
      if [ "$i" -ge 200 ]; then printf 'timeout\n' > "$T/end"; _shmutant_ps_end "$sp"; wait "$sp" 2>/dev/null
      else wait "$sp"; printf 'status %s\n' "$?" > "$T/end"; fi )
    [ "$case" = trap ] || [ -s "$T/snaps" ] || { fail_ 'fixture: the sampler never began a snapshot'; continue; }
    eq "$(cat "$T/end")" "$want" "the sampler's TERM handler ending the sampler at its $case"
    [ "$case" != unwritable ] || { chmod u+w "$T/ops"; continue; }
    rc=0; grep -qx '\[0\]' "$T/ops" || rc=$?
    case "$rc" in
      0) fail_ "a sampler sent TERM at its $case under an integer s called kill 0: [$(tr '\n' ' ' < "$T/ops")]" ;;
      1) ;;
      *) fail_ "fixture: the record of the kill targets could not be read (grep status $rc)" ;;
    esac
  done
}

t_cli_refuses_a_readonly_s() {
  # #98: the sampler declares `s`, and bash refuses a local over a readonly global, which would
  # leave its trap the caller's value. A CLI whose `s` a BASH_ENV file made readonly refuses the
  # run before the plan runs. Started in a process group of its own: without the refusal, its
  # sampler's trap signals whatever the caller's `s` holds.
  mk_toy "$T/toy"; rm -f "$T/ran"
  local qt cli rc; printf -v qt '%q' "$T"
  cat > "$T/toy/plan-ro.sh" <<EOF
: > $qt/ran
prepare() { shmutant_copy_tree "\$SHMUTANT_PLAN_DIR" "\$1"; }
run() { bash "\$1/test.sh"; }
shmutant_target lib.sh
shmutant_mut 'a' '\$1 + \$2' '\$1 - \$2' 'add-works'
EOF
  printf 'readonly s=\n' > "$T/env.sh"
  set -m
  BASH_ENV="$T/env.sh" bash "$SHMUTANT" run "$T/toy/plan-ro.sh" --no-baseline --workdir "$T/wd" > "$T/o" 2>"$T/e" & cli=$!
  set +m
  wait "$cli"; rc=$?
  rc_is "$rc" 2 "a CLI whose s is readonly [$(head -n 2 "$T/e" | tr '\n' ';' | cut -c1-300)]"
  has "$(cat "$T/e")" "run: s is readonly in the CLI's shell" 'the refusal names the name'
  [ ! -e "$T/ran" ] || fail_ 'the plan ran before the refusal'
}

t_cli_samples_under_a_bash_env_nameref_on_s() {
  # #98: a CLI run under a BASH_ENV file that makes `s` a nameref to SHMUTANT_CLI_CHILD still
  # samples. prepare's helper starts a sleep in a process group of its own and stays until it has
  # seen the CLI's sampler move from one sleep to another, so a snapshot began and ended while it
  # lived; then it goes, and the sleep is no descendant of the plan when the plan leaves. Only the
  # sampler can have named it, and the run ends it.
  mk_toy "$T/toy"; rm -f "$T/cli" "$T/left" "$T/left.pid" "$T/seen"
  cat > "$T/inter.sh" <<'EOF'
# inter.sh <shmutant.sh> <cli-pid-file> <helper-file> <outcome-file> — <helper-file> gets the sleep's
# `pid:identity` record, <outcome-file> one word: sampled, or why not. Every way out before the
# record is written ends the sleep; once it is written, the unit owns it.
cli_file="$2" helper_file="$3" outcome="$4"
. "$1" || { echo unloadable > "$outcome"; exit 1; }
job=""
give_up() { echo "$1" > "$outcome"; [ -z "$job" ] || { _shmutant_ps_end "$job"; wait "$job" 2>/dev/null; }; exit 1; }
# A signal before the record is written ends the sleep as well: nothing else could name it.
trap 'give_up interrupted' INT TERM HUP
i=0; until [ -s "$cli_file" ]; do i=$((i + 1)); [ "$i" -lt 100 ] || give_up no-cli; sleep 0.1; done
cli="$(< "$cli_file")"
case "$cli" in ''|*[!0-9]*) give_up no-cli ;; esac
# The sleep writes its own pid before it is a sleep; job control gives it a process group of its own.
set -m
sh -c 'echo $$ > "$1.tmp" && mv "$1.tmp" "$1" && exec sleep 3600' sh "$helper_file.pid" < /dev/null > /dev/null 2>&1 & job=$!
set +m
i=0; until [ -s "$helper_file.pid" ]; do i=$((i + 1)); [ "$i" -lt 100 ] || give_up no-helper; sleep 0.1; done
[ "$(< "$helper_file.pid")" = "$job" ] || give_up no-helper
i=0; until [ "$(SHMUTANT_PS_BOUND=10 _shmutant_ps -o args= -p "$job" 2>/dev/null)" = 'sleep 3600' ]; do
  i=$((i + 1)); [ "$i" -lt 100 ] || give_up no-helper; sleep 0.1
done
g="$(SHMUTANT_PS_BOUND=10 _shmutant_ps -o pgid= -p "$job")" || give_up unreadable
[ "$(printf '%s' "$g" | tr -d ' ')" = "$job" ] || give_up same-group
id="$(SHMUTANT_PS_BOUND=10 _shmutant_identity "$job")" && [ -n "$id" ] || give_up no-identity
{ printf '%s:%s\n' "$job" "$id" > "$helper_file.part" && mv -f -- "$helper_file.part" "$helper_file"; } || give_up unwritable
job=""; trap - INT TERM HUP
# The sampler's sleeps: `sleep 0.5` whose parent is a child of the CLI and no ancestor of this shell.
sleeps() {
  local table
  table="$(SHMUTANT_PS_BOUND=10 _shmutant_ps -A -o pid= -o ppid= -o args=)" || return 1
  printf '%s\n' "$table" | awk -v cli="$cli" -v me="$$" '
    { pp[$1] = $2; a = $0; sub(/^ *[0-9]+ +[0-9]+ +/, "", a); args[$1] = a }
    END { for (p = me; (p in pp) && p > 1; p = pp[p]) anc[p] = 1
          for (p in args) if (args[p] ~ /^([^ ]*\/)?sleep 0\.5$/ && pp[pp[p]] == cli && !(pp[p] in anc)) print p }'
}
first=""; i=0
while [ "$i" -lt 200 ]; do
  cur="$(sleeps)" || { echo unreadable > "$outcome"; exit 1; }
  if [ -z "$first" ]; then first="$(printf '%s\n' "$cur" | head -n 1)"
  elif [ -n "$cur" ]; then
    rc=0; printf '%s\n' "$cur" | grep -qx -- "$first" || rc=$?
    case "$rc" in 0) ;; 1) echo sampled > "$outcome"; exit 0 ;; *) echo unreadable > "$outcome"; exit 1 ;; esac
  fi
  i=$((i + 1)); sleep 0.1
done
echo unsampled > "$outcome"; exit 1
EOF
  local qt cli rc; printf -v qt '%q' "$T"
  cat > "$T/toy/plan-env.sh" <<EOF
prepare() { bash $qt/inter.sh $(printf '%q' "$SHMUTANT") $qt/cli $qt/left $qt/seen || return 1; shmutant_copy_tree "\$SHMUTANT_PLAN_DIR" "\$1"; }
run() { bash "\$1/test.sh"; }
shmutant_target lib.sh
shmutant_mut 'a' '\$1 + \$2' '\$1 - \$2' 'add-works'
EOF
  printf 'declare -n s=SHMUTANT_CLI_CHILD\n' > "$T/env.sh"
  BASH_ENV="$T/env.sh" bash "$SHMUTANT" run "$T/toy/plan-env.sh" --no-baseline --workdir "$T/wd" > "$T/o" 2>"$T/e" & cli=$!
  printf '%s\n' "$cli" > "$T/cli.tmp" && mv "$T/cli.tmp" "$T/cli"
  wait "$cli"; rc=$?
  [ -s "$T/left" ] || { fail_ "fixture: prepare did not start the helper ($(cat "$T/seen" 2>/dev/null)) [$(head -n 2 "$T/e" | tr '\n' ';' | cut -c1-300)]"; return; }
  eq "$(cat "$T/seen" 2>/dev/null)" sampled "the CLI's sampler cycling while the helper's parent lived"
  rc_is "$rc" 0 "the CLI under a BASH_ENV nameref on s [$(head -n 2 "$T/e" | tr '\n' ';' | cut -c1-300)]"
  run_gone "$T/left" 'a helper only the sampler could name, after the CLI' 30
}

t_unit_snapshot_reads_ancestry_and_identity_together() {
  # A child forked between an identity read and a separate walk would be listed without an identity
  # and skipped. The snapshot takes both from one read, so an identity table lacking the child
  # changes nothing.
  sleep 30 > /dev/null 2>&1 & local child=$!
  local me=$BASHPID out
  out="$( _shmutant_identity_table() { SHMUTANT_START=([1]=not-the-child); }; unit_snapshot "$me" )"
  printf '%s\n' "$out" | grep -q "^$child:" || fail_ "a child the identity table lacks was not recorded by the snapshot: [$out]"
  kill -KILL "$child" 2>/dev/null; wait "$child" 2>/dev/null
}

t_unit_snapshot_reports_a_record_it_could_not_write() {
  # The snapshot's output is the sweep record. A sample or an `unverified` that never reached it
  # reads as nothing left behind, so a write that failed (here, an output opened read-only) is its
  # status, in each of the two lines it owes; one written, or nothing owed, is not a failure.
  sleep 30 > /dev/null 2>&1 & local child=$!
  local me=$BASHPID rc
  rc=0; unit_snapshot "$me" > "$T/rec" || rc=$?
  rc_is "$rc" 0 'a sample that was written'
  grep -q "^$child:" "$T/rec" || fail_ "the written sample does not name the child: [$(cat "$T/rec")]"
  rc=0; unit_snapshot "$me" 1< /dev/null 2>/dev/null || rc=$?
  rc_is "$rc" 1 'a sample that could not be written is reported'
  rc=0; ( _shmutant_descendants_started() { return 1; }; unit_snapshot "$me" ) > "$T/unv" || rc=$?
  rc_is "$rc" 0 'an unverified that was written'
  eq "$(cat "$T/unv")" unverified 'the unverified is the line written'
  rc=0; ( _shmutant_descendants_started() { return 1; }; unit_snapshot "$me" 1< /dev/null 2>/dev/null ) || rc=$?
  rc_is "$rc" 1 'an unverified that could not be written is reported'
  # a pid with no descendants owes the record nothing, so even an unwritable output is no failure
  rc=0; unit_snapshot "$child" 1< /dev/null 2>/dev/null || rc=$?
  rc_is "$rc" 0 'a snapshot that owes nothing writes nothing and does not fail'
  kill -KILL "$child" 2>/dev/null; wait "$child" 2>/dev/null
}

# shellcheck disable=SC2034
t_group_kill_skips_a_group_its_holder_no_longer_holds() {
  # A holder continued after the group stop reads its end-of-file and goes when no writer is left,
  # and the group number it reserved is then free to be reused: the final KILL must not be sent to it.
  mkdir -p "$T/d"
  ( exec {vf}>|"$T/chan"; SHMUTANT_VERDICT_FD="$vf"
    cb() { : > "$T/started"; sleep 30; }
    SHMUTANT_TIMEOUT=0 _shmutant_run_bounded "$T/d" cb "$T/d" sel ) > /dev/null 2>&1 & local outer=$!
  wait_for "$T/started" || { fail_ 'the callback never started'; _shmutant_kill_tree KILL "$outer" "$outer:"; wait "$outer" 2>/dev/null; return; }
  local grp holder holderid
  read -r _ grp holder holderid < <(awk '$1 == "group" { print; exit }' "$T/chan")
  if [ -z "$holder" ] || ! kill -0 "$holder" 2>/dev/null; then fail_ 'no live holder was published'; _shmutant_kill_tree KILL "$outer" "$outer:"; wait "$outer" 2>/dev/null; return; fi
  # stranded: stopped by an earlier freeze that was cut short, and then every writer ended
  kill -STOP "$holder"
  _shmutant_kill_tree KILL "$outer" "$outer:"; wait "$outer" 2>/dev/null
  ( _shmutant_freeze_from() { wait_gone "$holder"; }
    kill() { case " $* " in *" -KILL "*" -$grp "*) printf 'x\n' >> "$T/group-killed" ;; *" -CONT -- -$grp "*) printf 'x\n' >> "$T/group-continued" ;; esac; builtin kill "$@"; }
    _shmutant_kill_tree_twice -g "$grp" "$grp:" ) 2>/dev/null
  if [ -e "$T/group-killed" ]; then fail_ 'the group was signalled by number after its holder had gone'; fi
  # Nothing of the run is left in it to show the number is still the run's: not continued either.
  if [ -e "$T/group-continued" ]; then fail_ 'a group with nothing of the run left in it was continued after its holder had gone'; fi
  # Only while it is still the holder: it has gone by now, and its number may be another's.
  [ -z "$holderid" ] || _shmutant_kill_tree KILL "" "$holder:$holderid"
  wait_gone "$holder" "$holderid"
}

# shellcheck disable=SC2034
t_freeze_continues_a_group_with_members_it_could_not_record() {
  # #51: a freeze that could not tell its guard every member of the group it stopped (no table of
  # starts, here) keeps the holder stopped. Should the holder be killed from outside before the
  # freeze's KILL, the group is no longer shown to be the run's and is not killed; but it may hold a
  # member nothing else reaches, so it is continued, never left stopped.
  local grp holder holderid outer
  mkdir -p "$T/d"; rm -f "$T/started" "$T/group-killed" "$T/group-continued"
  ( exec {vf}>|"$T/chan"; SHMUTANT_VERDICT_FD="$vf"
    cb() { : > "$T/started"; sleep 30; }
    SHMUTANT_TIMEOUT=0 _shmutant_run_bounded "$T/d" cb "$T/d" sel ) > /dev/null 2>&1 & outer=$!
  wait_for "$T/started" || { fail_ 'the callback never started'; _shmutant_kill_tree KILL "$outer" "$outer:"; wait "$outer" 2>/dev/null; return; }
  read -r _ grp holder holderid < <(awk '$1 == "group" { print; exit }' "$T/chan")
  if [ -z "$holder" ] || ! kill -0 "$holder" 2>/dev/null; then fail_ 'no live holder was published'; _shmutant_kill_tree KILL "$outer" "$outer:"; wait "$outer" 2>/dev/null; return; fi
  ( _shmutant_identity_table() { SHMUTANT_START=(); }
    _shmutant_freeze_from() { builtin kill -KILL "$holder" 2>/dev/null; wait_gone "$holder" "$holderid" 50; }
    kill() { case " $* " in *" -KILL "*" -$grp "*) printf 'x\n' >> "$T/group-killed" ;; *" -CONT -- -$grp "*) printf 'x\n' >> "$T/group-continued" ;; esac; builtin kill "$@"; }
    _shmutant_kill_tree_twice -g "$grp" "$grp:" ) 2>/dev/null
  if [ -e "$T/group-killed" ]; then fail_ 'a group whose kept holder was killed from outside was killed by number'; fi
  [ -e "$T/group-continued" ] || fail_ 'a group stopped with members the freeze could not record was not continued once its holder had gone'
  _shmutant_kill_tree KILL "$outer" "$outer:"; wait "$outer" 2>/dev/null
}

# shellcheck disable=SC2034
t_descendants_started_reports_an_unreadable_table() {
  # A failed process-table read must be told apart from a pid with no descendants. The table always
  # lists the caller, so an empty or failed read returns 1, in each of the three reading modes.
  sleep 30 > /dev/null 2>&1 & local lone=$!
  local out rc
  out="$(_shmutant_descendants_started "$lone")"; rc=$?
  rc_is "$rc" 0 'a pid with no descendants is a working read'
  eq "$out" '' 'and lists nothing'
  ( SHMUTANT_PROC=1; _shmutant_proc_table() { :; }
    _shmutant_descendants_started "$lone" > /dev/null ) && fail_ 'an unreadable /proc table was reported as a pid with no descendants'
  ( SHMUTANT_PROC=0; SHMUTANT_PS_LSTART=1
    command() { case "$*" in *'-A -o pid= -o ppid= -o lstart='*) return 1 ;; esac; builtin command "$@"; }
    _shmutant_descendants_started "$lone" > /dev/null ) && fail_ 'a failed lstart table read was reported as a pid with no descendants'
  ( SHMUTANT_PROC=0; SHMUTANT_PS_LSTART=0
    command() { case "$*" in *'-A -o pid= -o ppid= -o etime='*) return 1 ;; esac; builtin command "$@"; }
    _shmutant_descendants_started "$lone" > /dev/null ) && fail_ 'a failed etime table read was reported as a pid with no descendants'
  kill -KILL "$lone" 2>/dev/null; wait "$lone" 2>/dev/null
}

t_sampler_never_samples_a_pid_that_is_not_the_unit() {
  # The unit hands the sampler its pid with the identity it read for itself. If that number now
  # belongs to another process, the sampler must not record that process's descendants.
  ( sleep 30 > /dev/null 2>&1 & echo "$!" > "$T/stranger-child.pid"; sleep 60 ) > /dev/null 2>&1 & local stranger=$!
  wait_for "$T/stranger-child.pid" || { fail_ 'fixture: the stranger never started its child'; kill -KILL "$stranger" 2>/dev/null; return; }
  local schild pfd sp
  schild="$(cat "$T/stranger-child.pid")"
  command -p mkfifo "$T/up"; exec {pfd}<>"$T/up"
  case "$(_shmutant_identity "$stranger")" in
    e*) printf '%s e1\n' "$stranger" ;;
    *[!0-9]*) printf '%s Thu Jan  1 00:00:00 1970\n' "$stranger" ;;
    *) printf '%s 1\n' "$stranger" ;;
  esac >&"$pfd"
  sample_unit "$pfd" > "$T/seen" 2>/dev/null & sp=$!
  sleep 1; printf 'none\n' >&"$pfd"; wait "$sp"; exec {pfd}>&-
  if grep -q "^$schild:" "$T/seen"; then fail_ 'the sampler recorded a descendant of a process that was not the unit'; fi
  kill -KILL "$schild" "$stranger" 2>/dev/null; wait "$stranger" 2>/dev/null; wait_gone "$schild"
}

# shellcheck disable=SC2034
t_group_kill_checks_the_holder_identity() {
  # A live pid at the holder's number that no longer carries the holder's identity is not the
  # holder: the group it once reserved may have been reused, so it must not be killed. It is
  # continued (#47), letting go a member a freeze stopped there, only while a process the kill
  # targets is still in it; with none, nothing is sent to it.
  sleep 30 > /dev/null 2>&1 & local stranger=$!
  # m leads a group of its own, and mc, its child, is in it: the stranger at the holder's number, below,
  # is a member of the group, so only its identity tells it from the holder.
  rm -f "$T/mc"
  set -m; sh -c 'sleep 30 & echo "$!" > "$1"; wait' _ "$T/mc" < /dev/null > /dev/null 2>&1 & local m=$!; set +m
  local mc="" i
  local -a known=()
  # Identities read now, at the start: the cleanup below ends only the processes these still name.
  mapfile -t known < <(pairs_of "$m" "$stranger")
  for (( i = 0; i < 50; i++ )); do [ -s "$T/mc" ] && break; sleep 0.1; done
  mc="$(cat "$T/mc" 2>/dev/null)"
  case "$mc" in ''|*[!0-9]*) fail_ 'fixture: the member of the group never started'; end_group "$m" "${known[@]}"; _shmutant_kill_tree_twice 0: "${known[@]}" 2>/dev/null; wait "$stranger" "$m" 2>/dev/null; return ;; esac
  mapfile -t -O "${#known[@]}" known < <(pairs_of "$mc")
  ( holder="$stranger"; holderid="not-the-holders-start"; SHMUTANT_KILL_GROUP=99999
    kill() { case " $* " in *" -KILL "*" -99999 "*) printf 'x\n' >> "$T/group-killed" ;; *" -CONT -- -99999 "*) printf 'x\n' >> "$T/group-continued" ;; esac; }
    _shmutant_kill_tree KILL "" )
  if [ -e "$T/group-killed" ]; then fail_ 'the group was killed for a holder whose identity no longer matches'; fi
  if [ -e "$T/group-continued" ]; then fail_ 'a group with no target of the kill in it was continued'; fi
  # #51: unless the freeze stopped it with members its guard was not told of (group_untold): reached by
  # nothing else, they are let go through it, and it is still never killed.
  ( holder="$stranger"; holderid="not-the-holders-start"; SHMUTANT_KILL_GROUP=99999; group_untold=1
    kill() { case " $* " in *" -KILL "*" -99999 "*) printf 'x\n' >> "$T/untold-killed" ;; *" -CONT -- -99999 "*) printf 'x\n' >> "$T/untold-continued" ;; esac; }
    _shmutant_kill_tree KILL "" )
  if [ -e "$T/untold-killed" ]; then fail_ 'a group stopped with members never told was killed for a holder whose identity no longer matches'; fi
  [ -e "$T/untold-continued" ] || fail_ 'a group stopped with members never told was not continued when its holder no longer matched'
  ( holder="$mc"; holderid="not-the-holders-start"; SHMUTANT_KILL_GROUP="$m"
    kill() { case " $* " in *" -KILL "*" -$m "*) printf 'x\n' >> "$T/m-killed" ;; *" -CONT -- -$m "*) printf 'cont\n' >> "$T/m-order"; printf 'x\n' >> "$T/m-continued" ;; *" -KILL "*" $m "*) printf 'kill\n' >> "$T/m-order" ;; esac; }
    _shmutant_kill_tree KILL "" "$m:" )
  if [ -e "$T/m-killed" ]; then fail_ 'the group of a holder whose identity no longer matches was killed'; fi
  [ -e "$T/m-continued" ] || fail_ 'a group a target of the kill is still in was not continued when its holder no longer matched'
  # continued only after the target that showed it to be the run's is killed, while still stopped
  eq "$(tr '\n' ' ' < "$T/m-order" 2>/dev/null)" 'kill cont ' 'the group is continued after its member is killed'
  end_group "$m" "${known[@]}"; wait "$m" 2>/dev/null
  # The stranger by the identity it started with, never by its number alone.
  _shmutant_kill_tree_twice 0: "${known[@]}" 2>/dev/null; wait "$stranger" 2>/dev/null
}

t_freeze_treats_an_unreadable_table_as_unsettled() {
  # A leftover's children cannot be found when the process table cannot be read: the freeze has
  # not reached them, and must report that it did not settle instead of passing for a complete one.
  ( sleep 30 > /dev/null 2>&1 & echo "$!" > "$T/child.pid"; sleep 60 ) > /dev/null 2>&1 & local parent=$!
  wait_for "$T/child.pid" || { fail_ 'fixture: the child never started'; kill -KILL "$parent" 2>/dev/null; return; }
  local child pid_id u
  child="$(cat "$T/child.pid")"; pid_id="$(_shmutant_identity "$parent")"
  : > "$T/unsettled"; exec {u}>>"$T/unsettled"
  ( _shmutant_descendants_started() { return 1; }
    SHMUTANT_UNSETTLED_FD="$u" _shmutant_kill_tree_twice 0: "$parent:$pid_id" ) 2>/dev/null
  exec {u}>&-
  grep -qx unsettled "$T/unsettled" || fail_ 'a freeze that could not read the process table was not reported unsettled'
  kill -KILL "$child" "$parent" 2>/dev/null; wait "$parent" 2>/dev/null; wait_gone "$child"
}

t_freeze_without_any_listing_is_not_unsettled() {
  # A host with neither /proc nor ps can never list a tree: the freeze has nothing it failed to read,
  # and every kill there is not reported unsettled.
  ( sleep 30 > /dev/null 2>&1 & echo "$!" > "$T/child.pid"; sleep 60 ) > /dev/null 2>&1 & local parent=$!
  wait_for "$T/child.pid" || { fail_ 'fixture: the child never started'; kill -KILL "$parent" 2>/dev/null; return; }
  local child pid_id u
  child="$(cat "$T/child.pid")"; pid_id="$(_shmutant_identity "$parent")"
  : > "$T/unsettled"; exec {u}>>"$T/unsettled"
  ( _shmutant_descendants_started() { return 1; }
    _shmutant_can_list() { return 1; }
    SHMUTANT_UNSETTLED_FD="$u" _shmutant_kill_tree_twice 0: "$parent:$pid_id" ) 2>/dev/null
  exec {u}>&-
  if grep -qx unsettled "$T/unsettled"; then fail_ 'a freeze on a host with no process listing was reported unsettled'; fi
  kill -KILL "$child" "$parent" 2>/dev/null; wait "$parent" 2>/dev/null; wait_gone "$child"
}

t_wait_gone_takes_a_reused_pid_as_gone() {
  # A pid that now carries another identity is not the process waited on: that one is gone, and a
  # caller that kills on a timeout must not be handed a stranger's number. Given one look, which
  # times nothing, the wait must answer on it: a wait that treated the pid as the process would
  # need another, and expire.
  sleep 30 > /dev/null 2>&1 & local p=$!
  local real stale rc=0
  real="$(_shmutant_identity "$p")" || { fail_ 'fixture: no identity for the sleep'; kill -KILL "$p"; wait "$p" 2>/dev/null; return; }
  case "$real" in e*) stale=e1 ;; *[!0-9]*) stale='Thu Jan  1 00:00:00 1970' ;; *) stale=1 ;; esac
  wait_gone "$p" "$stale" 1 || rc=$?
  [ "$rc" = 0 ] || fail_ 'a pid carrying another identity was waited on as if it were the process'
  # a bound that is not a count of looks is refused, never read as a wait that expired
  local bad
  for bad in 0 -1 x 01 10000 ''; do
    rc=0; wait_gone "$p" "$real" "$bad" 2>/dev/null || rc=$?
    rc_is "$rc" 2 "a bound of [$bad] looks is refused"
  done
  # and the bound given is the one kept: a live process given three looks is looked at three times,
  # two naps apart (counted by a stub for the nap), then given up on. Its identity is stubbed to
  # one that cannot move: on the elapsed-time form, real ones read a nap apart are two clock readings.
  : > "$T/naps"
  rc=0; ( sleep() { printf 'nap\n' >> "$T/naps"; command sleep "$@"; }; _shmutant_identity() { printf 'held'; }; wait_gone "$p" held 3 ) || rc=$?
  rc_is "$rc" 1 'a live process outlasts three looks'
  eq "$(grep -cx nap "$T/naps")" 2 'three looks are two naps apart'
  kill -KILL "$p" 2>/dev/null; wait "$p" 2>/dev/null
}

t_wait_descendants_waits_for_the_count_and_expires() {
  # A root held at a FIFO has no descendant (the read is a builtin), so the wait expires and says so;
  # let go, it forks two, and the wait for two answers.
  command -p mkfifo "$T/gate" || { fail_ 'fixture: could not make the gate'; return; }
  ( read -r _ < "$T/gate"; sleep 30 & sleep 30 & wait ) & local root=$!
  wait_descendants "$root" 1; rc_is $? 1 'a root with no descendant is waited for until the bound, then reported'
  printf 'go\n' > "$T/gate"
  wait_descendants "$root" 2; rc_is $? 0 'a root that forks two is found to have two'
  local c
  for c in '' nope -1 0 01 10000 99999999999999999999; do
    wait_descendants "$root" "$c" 2>/dev/null; rc_is $? 2 "a count of [$c] is refused"
  done
  wait_descendants "$root" 2>/dev/null; rc_is $? 2 'no count is refused'
  _shmutant_kill_tree KILL "$root" "$root:"; wait "$root" 2>/dev/null
  # Looks counted through a stubbed walk: two descendants appear only at the fourth, and none ever
  # makes the wait look fifty times.
  ( _shmutant_descendants() { printf 'x\n' >> "$T/looks"; [ "$(command -p wc -l < "$T/looks")" -lt "$LATE_AT" ] || printf '1\n2\n'; }
    rm -f "$T/looks"; LATE_AT=4; wait_descendants 1 2; echo "rc=$? looks=$(command -p wc -l < "$T/looks" | tr -d ' ')"
    rm -f "$T/looks"; LATE_AT=99; wait_descendants 1 2; echo "rc=$? looks=$(command -p wc -l < "$T/looks" | tr -d ' ')" ) > "$T/counted"
  eq "$(tr '\n' ' ' < "$T/counted")" 'rc=0 looks=4 rc=1 looks=50 ' 'the wait looks until the count appears, and fifty times when it never does'
  # A walk that fails, whatever it printed first, has found nothing.
  ( _shmutant_descendants() { printf '1\n2\n3\n'; return 1; }; wait_descendants 1 2 ); rc_is $? 1 'a walk that failed is never the count reached'
}

t_wait_gone_takes_a_zombie_as_gone() {
  # A child that has exited but was never reaped still answers `kill -0`, as a reparented one does
  # forever under a PID 1 that does not reap. Its parent here execs into a sleep, which never waits.
  # Given one look, which times nothing, the wait must answer on it: a zombie taken for a running
  # process would need another, and expire.
  bash -c 'sleep 0.2 & echo "$!" > child.pid; exec sleep 30' & local parent=$!
  wait_for "$T/child.pid" || { fail_ 'the child never started'; kill -KILL "$parent" 2>/dev/null; wait "$parent" 2>/dev/null; return; }
  local child i=0
  child="$(cat "$T/child.pid")"
  until case "$(ps -o stat= -p "$child" 2>/dev/null)" in *Z*) true ;; *) false ;; esac; do
    i=$((i + 1)); [ "$i" -lt 50 ] || break; sleep 0.1
  done
  case "$(ps -o stat= -p "$child" 2>/dev/null)" in
    *Z*) ;;
    *) fail_ 'fixture: the child never became a zombie'; kill -KILL "$parent" 2>/dev/null; wait "$parent" 2>/dev/null; return ;;
  esac
  wait_gone "$child" '' 1 || fail_ 'a zombie was waited on as if it were still running'
  kill -KILL "$parent" 2>/dev/null; wait "$parent" 2>/dev/null
}

t_left_running_names_only_a_recorded_process_still_running() {
  # The checks that a unit's processes are gone read their records through left_running. It names
  # a recorded process while it runs, frozen or not, and clears one that exited or whose pid now
  # carries another identity. A record that names nothing fails it: a check would then pass
  # vacuously.
  local p d out
  left_running "$T/missing" > /dev/null; rc_is $? 1 'a record that does not exist names nothing'
  : > "$T/empty"; left_running "$T/empty" > /dev/null; rc_is $? 1 'an empty record names nothing'
  printf 'not-a-pid\n' > "$T/malformed"; left_running "$T/malformed" > /dev/null; rc_is $? 1 'a line that is not a record is refused'
  ( exit 0 ) & d=$!; wait "$d"
  sleep 30 & p=$!; note_started "$T/live.id"
  case "$(cat "$T/live.id")" in "$p:"?*) ;; *) fail_ "note_started recorded [$(cat "$T/live.id")], not $p with an identity" ;; esac
  out="$(left_running "$T/live.id")"; rc_is $? 0 'a recorded process is read'
  eq "$out" "$p" 'and named while it runs'
  kill -STOP "$p"
  eq "$(left_running "$T/live.id")" "$p" 'and while it is frozen'
  kill -CONT "$p"
  printf '%s:%s\n' "$p" 'not its start' > "$T/reused.id"
  eq "$(left_running "$T/reused.id")" '' 'a pid that now carries another identity was reused, and is not named'
  printf '%s\n' "$p" > "$T/bare.pids"
  eq "$(left_running "$T/bare.pids")" "$p" 'a pid recorded without an identity is named while it runs'
  printf '%s:\n' "$p" > "$T/noid.id"
  eq "$(left_running "$T/noid.id")" "$p" 'so is one whose identity could not be read when it started'
  left_running "$T/live.id" 1< /dev/null; rc_is $? 1 'a survivor that cannot be written out fails the check'
  note_started "$T/no-such-dir/x.id" 2>/dev/null && fail_ 'a record that could not be written was reported written'
  left_running "$T/no-such-dir/x.id" > /dev/null; rc_is $? 1 'and it leaves nothing a check could pass on'
  printf '%s\n%s' "$d" "$p" > "$T/cut.pids"
  eq "$(left_running "$T/cut.pids")" "$p" 'a last record without its newline is still read'
  kill -KILL "$p"; wait "$p" 2>/dev/null
  out="$(left_running "$T/live.id")"; rc_is $? 0 'a record of a process that has exited is still read'
  eq "$out" '' 'and names nothing'
}

t_note_written_records_the_process_a_pid_file_names() {
  # A unit records a process it did not start itself through note_written: the pid another wrote to
  # a file, with the identity read then (note_pid). No pid within its looks, a file that holds
  # anything but one pid, or a record already at its file records nothing and says so by its status,
  # so a check on that record fails instead of passing on nothing, or on an earlier call's.
  local p w c
  sleep 30 & p=$!
  note_pid "$T/named.id" "$p"; rc_is $? 0 'a named process is recorded'
  case "$(cat "$T/named.id" 2>/dev/null)" in "$p:"?*) ;; *) fail_ "note_pid recorded [$(cat "$T/named.id" 2>/dev/null)], not $p with an identity" ;; esac
  ( set -C; note_pid "$T/noclobber.id" "$p" ); rc_is $? 0 'a record at a new name is written under a caller'"'"'s noclobber'
  eq "$(cat "$T/noclobber.id" 2>/dev/null)" "$(cat "$T/named.id" 2>/dev/null)" 'and is whole'
  ( sleep 0.3; echo "$p" > "$T/late.pid" ) & w=$!
  note_written "$T/late.id" "$T/late.pid"; rc_is $? 0 'a pid file written while it waits is read'
  wait "$w"
  eq "$(cat "$T/late.id" 2>/dev/null)" "$(cat "$T/named.id" 2>/dev/null)" 'and names that process with its identity'
  printf '%s' "$p" > "$T/cut.pid"
  note_written "$T/cut.id" "$T/cut.pid" 1; rc_is $? 0 'a pid without its newline is still read'
  eq "$(cat "$T/cut.id" 2>/dev/null)" "$(cat "$T/named.id" 2>/dev/null)" 'and recorded'
  note_written "$T/none.id" "$T/none.pid" 2; rc_is $? 1 'no pid file within its looks records nothing'
  : > "$T/empty.pid"; note_written "$T/empty.id" "$T/empty.pid" 1; rc_is $? 1 'an empty pid file holds no pid'
  printf 'x%s\n' "$p" > "$T/bad.pid"; note_written "$T/bad.id" "$T/bad.pid" 1; rc_is $? 1 'a line that is not a pid is refused'
  printf '%s\n%s\n' "$p" "$p" > "$T/two.pid"; note_written "$T/two.id" "$T/two.pid" 1; rc_is $? 1 'two lines are not one pid'
  [ -e "$T/none.id" ] || [ -e "$T/empty.id" ] || [ -e "$T/bad.id" ] || [ -e "$T/two.id" ] && fail_ 'a record was written for a pid that never came'
  # A record already at the file is refused at once, with a pid ready to be read: a later call that
  # recorded nothing would otherwise leave it for a check to pass on. It is left as it was.
  printf 'earlier\n' > "$T/taken.id"
  note_written "$T/taken.id" "$T/late.pid" 1; rc_is $? 1 'a file that something is at already is refused'
  eq "$(cat "$T/taken.id")" earlier 'and is left as it was'
  for c in '' x 0 01 10000; do
    note_written "$T/bound.id" "$T/late.pid" "$c" 2>/dev/null; rc_is $? 2 "a bound of [$c] looks is refused"
  done
  [ -e "$T/bound.id" ] && fail_ 'a record was written under a bound that was refused'
  # The recorders declare no name: a caller's variables, readonly and integer, are neither read nor set.
  ( readonly looks=0 id=1 part=2; declare -ir i=9
    note_written "$T/readonly.id" "$T/late.pid" 1 ); rc_is $? 0 'a caller'"'"'s readonly variables do not reach the recorders'
  eq "$(cat "$T/readonly.id" 2>/dev/null)" "$(cat "$T/named.id" 2>/dev/null)" 'and the record is the one made without them'
  note_written "$T/no-such-dir/x.id" "$T/late.pid" 1 2>/dev/null; rc_is $? 1 'a record that could not be written is reported'
  # In a subshell: the failure it reports is the answer looked for, not this unit's.
  ( run_gone "$T/none.id" 'the unrecorded process' 1 ) > /dev/null; rc_is $? 1 'and a wait on a record never written fails'
  kill -KILL "$p"; wait "$p" 2>/dev/null
  note_written "$T/ended.id" "$T/late.pid" 1; rc_is $? 0 'a pid whose process has ended is still recorded'
  eq "$(cat "$T/ended.id" 2>/dev/null)" "$p:" 'without an identity, which a wait on the record refuses'
}

t_run_gone_fails_and_ends_what_outlives_the_wait() {
  # A witness that interrupted a run waits for it through run_gone. A record whose processes have all
  # ended passes quietly; one that names nothing fails; a bound that is not a count is refused; and a
  # survivor past the bound fails the unit by name and is killed, with the child it started, before
  # run_gone returns. Each call runs in a subshell, so its failures land in `out`, not on this unit.
  local out p s sid child cid i=0
  sleep 0.1 & note_started "$T/done.id"; p=$!; wait "$p"
  out="$(run_gone "$T/done.id" 'the finished run' 3)"; rc_is $? 0 'a record whose processes have ended passes'
  eq "$out" '' 'and fails nothing'
  : > "$T/empty.ids"; printf '999999999:\n' > "$T/noid.ids"; printf '%s\n' "$p" > "$T/bare.ids"
  for c in empty noid bare; do
    out="$(run_gone "$T/$c.ids" 'the unrecorded run' 3)"; rc_is $? 1 "a record that names no process with its identity fails ($c)"
    has "$out" "FAIL: $_unit: the unrecorded run: its record names no process that could be verified" "and says why ($c)"
  done
  for c in '' x -1 0 01 10000; do
    out="$(run_gone "$T/done.id" 'the finished run' "$c" 2>&1)"; rc_is $? 2 "a bound of [$c] looks is refused"
  done
  for c in 1 9999; do out="$(run_gone "$T/done.id" 'the finished run' "$c")"; rc_is $? 0 "a bound of $c looks is accepted"; done
  # Started from a subshell that ends at once: not this shell's job, so its death is never reported here.
  ( bash -c 'sleep 30 & echo "$!" > "$1/child.pid"; wait' _ "$T" & note_started "$T/survivor.id" )
  s="$(cat "$T/survivor.id" 2>/dev/null)"; sid="${s#*:}"; s="${s%%:*}"
  until [ -s "$T/child.pid" ]; do i=$((i + 1)); [ "$i" -lt 50 ] || break; sleep 0.1; done
  child="$(cat "$T/child.pid" 2>/dev/null)"; cid="$(_shmutant_identity "$child" 2>/dev/null)"
  if [ -z "$s" ] || [ -z "$sid" ] || [ -z "$child" ] || [ -z "$cid" ]; then
    fail_ 'fixture: the survivor or its child was not recorded'; _shmutant_kill_tree KILL "" "$s:$sid" "$child:$cid"; return
  fi
  out="$(run_gone "$T/survivor.id" 'the stubborn run' 3)"; rc_is $? 1 'a survivor past the bound fails'
  has "$out" "FAIL: $_unit: the stubborn run was still running: " 'and is named'
  wait_gone "$s" "$sid" 1 || fail_ 'the survivor was still running when run_gone returned'
  wait_gone "$child" "$cid" 1 || fail_ 'the child the survivor started was still running when run_gone returned'
  _shmutant_kill_tree KILL "" "$s:$sid" "$child:$cid"
  # A record whose last line has no newline: that survivor is still killed.
  ( sleep 30 > /dev/null 2>&1 & note_started "$T/unterminated.id" )
  s="$(cat "$T/unterminated.id" 2>/dev/null)"; sid="${s#*:}"; s="${s%%:*}"
  if [ -z "$s" ] || [ -z "$sid" ]; then fail_ 'fixture: the unterminated survivor was not recorded'
  else
    printf '%s:%s' "$s" "$sid" > "$T/unterminated.id"
    out="$(run_gone "$T/unterminated.id" 'the unterminated run' 2)"; rc_is $? 1 'a survivor recorded without a final newline fails'
    wait_gone "$s" "$sid" 1 || { fail_ 'a survivor recorded without a final newline was still running when run_gone returned'; _shmutant_kill_tree KILL "" "$s:$sid"; }
  fi
  # A pid recorded twice, its live identity first and a stale one after: the survivor is still killed.
  ( sleep 30 > /dev/null 2>&1 & note_started "$T/twice.id" )
  s="$(cat "$T/twice.id" 2>/dev/null)"; sid="${s#*:}"; s="${s%%:*}"
  if [ -z "$s" ] || [ -z "$sid" ]; then fail_ 'fixture: the twice-recorded survivor was not recorded'
  else
    printf '%s:%s\n%s:%s\n' "$s" "$sid" "$s" 'not its start' > "$T/twice.id"
    out="$(run_gone "$T/twice.id" 'the twice-recorded run' 2)"; rc_is $? 1 'a survivor recorded twice fails'
    wait_gone "$s" "$sid" 1 || { fail_ 'a survivor recorded with a stale identity after its own was still running when run_gone returned'; _shmutant_kill_tree KILL "" "$s:$sid"; }
  fi
  # A survivor in a group of its own that keeps forking is frozen with its tree before the kill, so no
  # child it forks meanwhile escapes.
  ( set -m; bash -c 'while :; do sleep 30 > /dev/null 2>&1 & echo "$!" >> "$1/kids"; sleep 0.02; done' _ "$T" & note_started "$T/forker.id" )
  s="$(cat "$T/forker.id" 2>/dev/null)"; sid="${s#*:}"; s="${s%%:*}"
  i=0; until [ "$(wc -l < "$T/kids" 2>/dev/null)" -ge 3 ] 2>/dev/null; do i=$((i + 1)); [ "$i" -lt 50 ] || break; sleep 0.1; done
  if [ -z "$s" ] || [ -z "$sid" ] || [ ! -s "$T/kids" ]; then
    fail_ 'fixture: the forking survivor was not recorded'; _shmutant_kill_tree KILL "" "$s:$sid"; return
  fi
  out="$(run_gone "$T/forker.id" 'the forking run' 2)"; rc_is $? 1 'a forking survivor past the bound fails'
  wait_gone "$s" "$sid" 1 || fail_ 'the forking survivor was still running when run_gone returned'
  out="$(left_running "$T/kids")"
  eq "$out" '' 'no child the forking survivor started was still running when run_gone returned'
  for p in $out; do kill -KILL "$p" 2>/dev/null; done
  # The record is read once. Replaced during the wait by a line naming a process that has ended, it
  # still has the survivor first recorded waited for, failed and killed: the first look's sleep swaps it.
  sleep 0.1 & note_started "$T/ended.id"; wait "$!"
  ( sleep 30 > /dev/null 2>&1 & note_started "$T/swapped.id" )
  s="$(cat "$T/swapped.id" 2>/dev/null)"; sid="${s#*:}"; s="${s%%:*}"
  if [ -z "$s" ] || [ -z "$sid" ] || [ ! -s "$T/ended.id" ]; then fail_ 'fixture: the survivor whose record is replaced was not recorded'
  else
    out="$( sleep() { cp -f -- "$T/ended.id" "$T/swapped.id" || printf 'the copy failed\n' >> "$T/swap.err"; command sleep "$@"; }
      run_gone "$T/swapped.id" 'the swapped run' 3 )"; rc_is $? 1 'a survivor whose record is replaced during the wait fails'
    [ ! -s "$T/swap.err" ] && cmp -s -- "$T/ended.id" "$T/swapped.id" || fail_ 'fixture: the record was not replaced during the wait'
    has "$out" "FAIL: $_unit: the swapped run was still running: " 'and is named'
    wait_gone "$s" "$sid" 1 || { fail_ 'a survivor whose record was replaced during the wait was still running when run_gone returned'; _shmutant_kill_tree KILL "" "$s:$sid"; }
  fi
  # Its identity read again once the wait has ended: a read that fails and then works still has the
  # survivor killed; one that never works fails the unit as not killed, and nothing is sent to it. Each
  # case is in the unit's own group and one outside it. The reads stubbed are those run_gone makes
  # itself after the wait (none of them wait_gone's), only for the survivor, counted in a file since
  # each runs in a substitution.
  for c in once never; do
    for g in own other; do
      rm -f "$T/reads"
      if [ "$g" = other ]; then ( set -m; sleep 30 > /dev/null 2>&1 & note_started "$T/unread.id" )
      else ( sleep 30 > /dev/null 2>&1 & note_started "$T/unread.id" ); fi
      s="$(cat "$T/unread.id" 2>/dev/null)"; sid="${s#*:}"; s="${s%%:*}"
      [ -n "$s" ] && [ -n "$sid" ] || { fail_ "fixture: the survivor whose identity is not read was not recorded ($c, $g)"; continue; }
      # Names of their own: the stub runs inside run_gone, whose locals would shadow the unit's. Every
      # signal but -0 sent to the survivor, or to a group it leads, is recorded: a stop let go again at
      # once leaves no state behind to see.
      rm -f "$T/signals"
      out="$( stub_pid="$s" stub_mode="$c"; eval "_real_identity() $(declare -f _shmutant_identity | sed 1d)"
        kill() { [ "${1:-}" = -0 ] || case " $* " in *" $stub_pid "*|*" -$stub_pid "*) printf '%s\n' "$*" >> "$T/signals" ;; esac; builtin kill "$@"; }
        _shmutant_identity() {
          if [ "$1" = "$stub_pid" ] && [ "${FUNCNAME[1]}" != wait_gone ] && { [ "$stub_mode" = never ] || [ ! -s "$T/reads" ]; }; then
            printf 'failed\n' >> "$T/reads"; return 1
          fi
          _real_identity "$@"
        }
        run_gone "$T/unread.id" 'the unread run' 2 )"; rc_is $? 1 "a survivor whose identity read fails after the wait fails ($c, $g)"
      has "$out" "FAIL: $_unit: the unread run was still running: " "and is named ($c, $g)"
      [ -s "$T/reads" ] || fail_ "fixture: no identity read of the survivor was made to fail ($c, $g)"
      if [ "$c" = once ]; then
        hasnt "$out" 'could not be identified' "a survivor identified on a later read is not reported unidentified ($c, $g)"
        [ -s "$T/signals" ] || fail_ "fixture: no signal to a survivor identified on a later read was seen ($g)"
        wait_gone "$s" "$sid" 1 || { fail_ "a survivor whose identity read failed once was still running when run_gone returned ($g)"; _shmutant_kill_tree KILL "" "$s:$sid"; }
      else
        has "$out" "FAIL: $_unit: the unread run: $s could not be identified, so it was not killed" "a survivor never identified is reported ($g)"
        [ ! -s "$T/signals" ] || fail_ "a survivor never identified was signalled, if only stopped and let go ($g): [$(tr '\n' ';' < "$T/signals")]"
        kill -0 "$s" 2>/dev/null; rc_is $? 0 "a survivor never identified is still there ($g)"
        _shmutant_kill_tree KILL "" "$s:$sid"; wait_gone "$s" "$sid" || fail_ "fixture: the survivor never identified could not be ended ($g)"
      fi
    done
  done
  # Identified, in the unit's own group, with a child, and its identity unreadable at a check around
  # the listing of its descendants (call 1 identifies it after the wait, call 2 is before the listing,
  # call 3 after it): read once, it is
  # killed with its child; never read, it is still killed, and its child fails the unit as not killed.
  local mode child cid
  for mode in before-once after-once before-always after-always; do
    rm -f "$T/reads" "$T/child.pid"
    ( bash -c 'sleep 30 > /dev/null 2>&1 & echo "$!" > "$1/child.pid"; wait' _ "$T" & note_started "$T/late.id" )
    s="$(cat "$T/late.id" 2>/dev/null)"; sid="${s#*:}"; s="${s%%:*}"
    i=0; until [ -s "$T/child.pid" ]; do i=$((i + 1)); [ "$i" -lt 50 ] || break; sleep 0.1; done
    child="$(cat "$T/child.pid" 2>/dev/null)"; cid="$(_shmutant_identity "$child" 2>/dev/null)"
    if [ -z "$s" ] || [ -z "$sid" ] || [ -z "$child" ] || [ -z "$cid" ]; then
      fail_ "fixture: the survivor whose later check fails, or its child, was not recorded ($mode)"; _shmutant_kill_tree KILL "" "$s:$sid" "$child:$cid"; continue
    fi
    out="$( stub_pid="$s" stub_mode="$mode"; eval "_real_identity() $(declare -f _shmutant_identity | sed 1d)"
      _shmutant_identity() {
        local n
        if [ "$1" = "$stub_pid" ] && [ "${FUNCNAME[2]}" = carries_identity ] && [ "${FUNCNAME[3]}" = run_gone ]; then
          printf 'call\n' >> "$T/reads"; n="$(command -p wc -l < "$T/reads" | command -p tr -d ' ')"
          case "$stub_mode:$n" in
            before-once:2|after-once:3) return 1 ;;
            before-always:*) [ "$n" -lt 2 ] || return 1 ;;
            after-always:*) [ "$n" -lt 3 ] || return 1 ;;
          esac
        fi
        _real_identity "$@"
      }
      run_gone "$T/late.id" 'the late run' 2 )"; rc_is $? 1 "a survivor whose later identity check fails fails ($mode)"
    [ -s "$T/reads" ] || fail_ "fixture: no check around the listing of the descendants was made ($mode)"
    wait_gone "$s" "$sid" 1 || { fail_ "a survivor whose identity check failed around listing its descendants was still running when run_gone returned ($mode)"; _shmutant_kill_tree KILL "" "$s:$sid"; }
    case "$mode" in
      *-once)
        hasnt "$out" 'could not be confirmed' "a check that works on a later read reports nothing unconfirmed ($mode)"
        wait_gone "$child" "$cid" 1 || { fail_ "the child of a survivor whose check worked on a later read was still running when run_gone returned ($mode)"; _shmutant_kill_tree KILL "" "$child:$cid"; } ;;
      *)
        has "$out" "FAIL: $_unit: the late run: the identity of $s could not be confirmed around listing its descendants, so they were not killed" "a check that never works is reported ($mode)"
        _shmutant_kill_tree KILL "" "$child:$cid"; wait_gone "$child" "$cid" || fail_ "fixture: the child of the survivor could not be ended ($mode)" ;;
    esac
  done
}

# --- runner -----------------------------------------------------------------------------------------------

# unit_snapshot <pid> — print `pid:identity` for each live descendant of <pid>, taking ancestry and
# start identity from the same process-table read, so a child forked between two reads is never
# listed without its identity; or the line `unverified` when that read failed. Only the read's own
# status says so: a second read would race whatever the unit forks in between. Returns 1 when what
# it owes the record could not be written: a sample or an `unverified` lost there would let a unit
# that left a process behind pass, its leftover unswept.
unit_snapshot() {
  local out
  out="$(_shmutant_descendants_started "$1")" || { printf 'unverified\n' || return 1; return 0; }
  [ -n "$out" ] || return 0
  # Rewritten before it is written, in one printf: a pipeline reports only its last command, and
  # the write is the status that matters.
  out="$(set -o pipefail; printf '%s\n' "$out" | command -p sed 's/ /:/')" || return 1
  printf '%s\n' "$out"
}

# unit_dir_remove — remove the unit's directory $T, but only while that path still names, by
# identity, the directory the runner made ($T_ID, read when it was made): a unit can move its
# directory aside and put another in its place, and that one is never removed. The directory moved
# aside is not looked for. The check and the removal are two steps, so nothing is removed until the
# unit's leftovers have been swept and shown gone, from a record the sampler kept to the end
# ($T_SWEPT, $T_SAMPLED): a process of the unit's still running could put another directory at the
# path between them. One the sweep never saw (it detached between two samples) still could. 0 when nothing is at the path or it was removed; 1 when the removal failed;
# 2 when the path names something else (another directory, a symlink, or no identity to compare it
# with); 3 when the unit's leftovers have not been swept, or could not be shown gone. Nothing is at
# the path only where its parent can be searched: a lookup that failed is not an absence (1).
unit_dir_remove() {
  if [ ! -e "$T" ] && [ ! -L "$T" ]; then
    ( cd -- "${T%/*}" ) 2>/dev/null || return 1
    return 0
  fi
  [ "${T_SWEPT:-}" = 1 ] || return 3
  [ -n "${T_ID:-}" ] && [ ! -L "$T" ] && [ "$(_shmutant_dir_id "$T")" = "$T_ID" ] || return 2
  rm -rf -- "$T"
}

# unit_dir_failed <prefix> <unit> <status> [by] — the line reporting a unit_dir_remove <status> of 1,
# 2 or 3 for <unit>, led by <prefix> (`FAIL` for a unit's verdict, `run.sh` for the harness's own
# report), with [by] naming who tried.
unit_dir_failed() {
  if [ "$3" = 3 ]; then
    printf '%s: %s: its directory %s was left in place, because what the unit left behind was not shown to be gone and could still put another directory there\n' "$1" "$2" "$T"
  elif [ "$3" = 2 ]; then
    printf '%s: %s: %s could not be shown to be the directory the runner made for it, so it was not removed%s\n' "$1" "$2" "$T" "${4:+ by $4}"
  else
    printf '%s: %s: its directory %s could not be removed%s\n' "$1" "$2" "$T" "${4:+ by $4}"
  fi
}

# unit_finish — a unit's EXIT trap, run in the unit's own shell: write what is still attached to
# the unit, then `done`, to the descriptor the runner opened for it ($SWEEP_FINAL_FD), the only
# channel the unit has to its sweep. The runner sweeps nothing more and lets the directory go only
# when that channel ends in `done` (sweep_record), so a snapshot that could not be written, a unit
# that closed the channel, and a unit killed before its trap ran all keep the directory. A write
# that failed here also fails the unit, whatever status it was leaving with. No report can stop
# the exit, so the unit's own errexit cannot pass the unit. It keeps no variable of its own: one the
# unit had made readonly would refuse the assignment. It leaves the unit's directory to the runner
# (unit_dir_remove): here the unit's processes may still run.
unit_finish() {
  { unit_snapshot "$BASHPID" && printf 'done\n'; } 1>&"$SWEEP_FINAL_FD" 2>/dev/null && return 0
  printf 'FAIL: %s: its last snapshot could not be written to the sweep record, so what the unit left behind is unverified\n' "$_unit" || :
  exit 1
}

# sample_unit <fd> — read the unit's `pid identity` from <fd>, then print `pid:identity` for its descendants
# every half second while it is still the process it was, until a second line arrives on <fd>.
# It runs beside the unit, never inside it: a unit's bare `wait` would block on it. A double fork
# that detaches within one poll is not seen here; the unit's EXIT trap snapshots what is still
# attached when it ends. Both run the shmutant.sh the suite sourced, so in a mutation row they use
# the mutated primitives; the outer pool's own cleanup still ends that row's leftovers.
# Returns 3 when the unit is still running but its identity cannot be read, so nothing could be
# sampled; a unit already gone by then has nothing to sample, and that is not a failure. Returns 1
# when it cannot write a sample, or an `unverified` its retries owe. Every line goes through
# sample_put, which counts it for the record's last line (sampler_run).
sample_unit() {
  local up uid="" id="" now="" i snap
  # The unit sends its pid with the identity it read for itself: a number reused by the time this
  # runs belongs to another process, whose descendants must never be sampled or swept.
  read -r up uid <&"$1" || return 0
  case "$up" in ''|*[!0-9]*) return 0 ;; esac
  for (( i = 0; i < 10; i++ )); do
    id="$(_shmutant_identity "$up")" && break
    kill -0 "$up" 2>/dev/null || return 0
    command -p sleep 0.05
  done
  if [ -z "$id" ] || [ -z "$uid" ]; then kill -0 "$up" 2>/dev/null && return 3; return 0; fi
  _shmutant_same_start "$id" "$uid" || return 0
  id="$uid"
  while :; do
    # An identity that cannot be read while the unit still runs is retried, then recorded as
    # unverified: a sampler that stopped silently would leave the rest of the unit unsampled.
    now="$(_shmutant_identity "$up")" || now=""
    for (( i = 0; i < 10 && ${#now} == 0; i++ )); do
      # Past the first pass, a read already failed while the unit ran: what it did since is unverified.
      kill -0 "$up" 2>/dev/null || { [ "$i" -eq 0 ] || sample_put unverified || return 1; return 0; }
      command -p sleep 0.05
      now="$(_shmutant_identity "$up")" || now=""
    done
    # Spent retries are all past the first pass: unverified, whether or not the unit has ended since.
    if [ -z "$now" ]; then sample_put unverified || return 1; return 0; fi
    _shmutant_same_start "$now" "$id" || return 0
    snap="$(unit_snapshot "$up")" || return 1
    [ -z "$snap" ] || sample_put "$snap" || return 1
    IFS= read -t 0.5 -r _ <&"$1" && break
  done
  return 0
}

# sample_put <lines> — write <lines> (one or more, newline-separated) to the sampler's record, and
# add them to SAMPLE_LINES, the count the record's last line states. Returns 1 when the write failed.
sample_put() {
  local nl="${1//[!$'\n']/}"
  printf '%s\n' "$1" || return 1
  SAMPLE_LINES=$(( ${SAMPLE_LINES:-0} + ${#nl} + 1 ))
}

# sampler_job <fd> <hold-fd> <status-fd> — the sampler's job, which leads a process group of its own
# and holds it: it starts the sampler in its group (sampler_run <fd>), says the sampler's pid
# (`pid <n>`) and, once the sampler has ended, its status (`end <status>`) on <status-fd>, then
# waits on <hold-fd> until the runner releases it (sampler_stop) and ends with that status. It
# ignores INT, TERM and HUP throughout, and its sampler does not. So from the moment it is started
# until the runner is done with it, the group has a member, and the group's number is this job's
# whenever the runner kills the group, however late bash reaps anything (no process or group takes
# a number while a group of that number exists). The release is a line on <hold-fd>, or its end;
# the job looks for either once a second and also ends once the runner ($$) has, so a release the
# kernel never delivers cannot hold it (D10).
sampler_job() {
  local cfd="$1" hfd="$2" tfd="$3" w st=0 runner=$$ r
  trap '' INT TERM HUP
  ( trap - INT TERM HUP; exec {hfd}<&- {tfd}>&-; sampler_run "$cfd" ) & w=$!
  exec {cfd}<&-
  { printf 'pid %s\n' "$w" >&"$tfd"; } 2>/dev/null
  wait "$w" || st=$?
  { printf 'end %s\n' "$st" >&"$tfd"; } 2>/dev/null
  while :; do
    IFS= read -r -t 1 _ <&"$hfd" && break
    r=$?; [ "$r" -gt 128 ] || break
    kill -0 "$runner" 2>/dev/null || break
  done
  return "$st"
}

# sampler_run <fd> — the sampler: sample the unit (sample_unit <fd>) and end the record with
# `end <n>`, <n> the lines written before it. A record whose last line is not that count was cut or
# added to after the sampler wrote it (sweep_record). It ends with sample_unit's status; it writes no
# last line after a failure, which is reported on its own.
sampler_run() {
  local st=0
  SAMPLE_LINES=0
  sample_unit "$1" || st=$?
  [ "$st" = 0 ] || return "$st"
  printf 'end %s\n' "$SAMPLE_LINES" || return 1
}

# unit_leftovers <line>… — set `left` to each `pid:identity` among the record's lines whose pid is
# still the process it was when seen, judged against one process table; every identity recorded for
# a pid is checked, since a reused pid carries a new one. A zombie is not a leftover: it has already
# exited and is only waiting to be reaped. The lines are already in memory (sweep_record read them
# through the runner's own descriptors), so no read of them here can fail and be taken for an empty
# record. Only a read that worked can clear a process: both tables list at least this shell, so an
# empty identity table sets `left_unverified` whatever the record holds, as does a sample recorded
# while its table could not be read (`unverified`); an empty or failed state read keeps every
# verified process. `left_named` gets each leftover's `pid ppid stat args` line from the state read
# that found it, so a leftover that ends before anything else reads the table is still named; it
# is empty when that read failed.
unit_leftovers() {
  local p id st pp args table line
  local -a found=()
  local -A SHMUTANT_START=() state=() got=() named=()
  left=(); left_named=(); left_unverified=0
  _shmutant_identity_table
  if [ "${#SHMUTANT_START[@]}" -eq 0 ]; then
    left_unverified=1
    return 0
  fi
  # One entry per live pid: elapsed-time identities a second apart both match the same process.
  for line; do
    [ "$line" != unverified ] || { left_unverified=1; continue; }
    p="${line%%:*}"; id="${line#*:}"
    case "$p" in ''|*[!0-9]*) continue ;; esac
    [ "$p" != "$line" ] && [ -z "${got[$p]:-}" ] || continue
    [ -n "${SHMUTANT_START[$p]:-}" ] && _shmutant_same_start "${SHMUTANT_START[$p]}" "$id" && { found+=("$p:$id"); got["$p"]=1; }
  done
  [ "${#found[@]}" -gt 0 ] || return 0
  if ! table="$(command -p ps -A -o pid= -o ppid= -o stat= -o args= 2>/dev/null)" || [ -z "$table" ]; then
    left=("${found[@]}"); return 0
  fi
  while read -r p pp st args; do [ -n "$p" ] && { state["$p"]="$st"; named["$p"]="$p $pp $st $args"; }; done <<< "$table"
  for p in "${found[@]}"; do
    case "${state[${p%%:*}]:-}" in ''|Z*) ;; *) left+=("$p"); left_named+=("${named[${p%%:*}]:0:200}") ;; esac
  done
}

# sweep_record <unit> — sweep <unit> (sweep_unit) from what reached the runner: the sampler's record
# and the unit's last snapshot, each read whole through a descriptor the runner opened before
# anything was spawned, on a file whose name it had already removed. No unit can name either, and
# nothing is copied: the lines are swept from memory. The directory may then go (T_SWEPT) only when
# both reads worked, the last snapshot ends in `done` (unit_finish), the sampler kept its record to
# the end (T_SAMPLED) and that record's last line is the count of the lines before it
# (sampler_run), and the sweep showed every leftover gone. Each read that failed, and each record
# that is not whole, fails the unit, and what it found wrong is kept (SEEN_BAD). Each pass reads
# through descriptors of its own ($sfd and $ffd, then $sfd2 and $ffd2), so a pass an interrupt cut
# anywhere leaves the next one (suite_signalled) the whole of both records; a pass entered again
# sweeps what it can but never lets the directory go, since the first may have stopped anywhere.
# A third pass has no descriptor left and sweeps nothing. It runs in main's scope.
sweep_record() {
  local u="$1" rfd lfd data fin last body n
  if [ -n "${SEEN_SWEEPING:-}" ]; then
    SEEN_BAD=1; T_SWEPT=""
    [ "$SEEN_SWEEPING" = 1 ] || return 0
    SEEN_SWEEPING=2; rfd="$sfd2"; lfd="$ffd2"
  else
    SEEN_SWEEPING=1; rfd="$sfd"; lfd="$ffd"
  fi
  if ! data="$(sweep_read record "$rfd")"; then
    printf 'FAIL: %s: its sweep record could not be read, so what the unit left behind is unverified\n' "$u"
    urc=1; SEEN_BAD=1
  fi
  if ! fin="$(sweep_read final "$lfd")"; then
    printf 'FAIL: %s: its last snapshot could not be read, so what the unit left behind is unverified\n' "$u"
    urc=1; SEEN_BAD=1
  elif [ "${fin##*$'\n'}" != 'done' ]; then
    printf 'FAIL: %s: its last snapshot did not reach the runner whole, so what the unit left behind is unverified\n' "$u"
    urc=1; SEEN_BAD=1
  fi
  # The sampler's last line, then the lines before it.
  last="${data##*$'\n'}"
  if [ "$last" = "$data" ]; then body=""; else body="${data%$'\n'*}"; fi
  case "$last" in
    'end '*) ;;
    *) body="$data"; last="" ;;
  esac
  if [ "${T_SAMPLED:-}" = 1 ]; then
    n=0; [ -z "$body" ] || { n="${body//[!$'\n']/}"; n=$(( ${#n} + 1 )); }
    if [ "$last" != "end $n" ]; then
      printf 'FAIL: %s: its sweep record is not the one the sampler wrote (cut short or added to), so what the unit left behind is unverified\n' "$u"
      urc=1; SEEN_BAD=1
    fi
  fi
  [ "${fin##*$'\n'}" != 'done' ] || { if [ "$fin" = 'done' ]; then fin=""; else fin="${fin%$'\n'*}"; fi; }
  seen_lines "$body"$'\n'"$fin"
  if sweep_unit "$u" && [ -z "${SEEN_BAD:-}" ] && [ "${T_SAMPLED:-}" = 1 ]; then T_SWEPT=1; fi
  return 0
}

# sweep_read <what> <fd> — print what is left to read on <fd>, the sweep's descriptor on its <what>
# (`record` or `final`). Fails when the read failed: what it printed may then be only part.
sweep_read() {
  command -p cat <&"$2" 2>/dev/null
}

# seen_lines <text> — set SEEN_LINES to the non-empty lines of <text>, none of them read as a pattern.
seen_lines() {
  local - IFS=$'\n'
  set -f
  # shellcheck disable=SC2206
  SEEN_LINES=($1)
}

# ps_runs — true when ps runs here and reports this shell's own pid; a zero status alone is not
# proof. Units read process state through ps, and some of their absence checks would pass vacuously
# without it; where there is no /proc (macOS) the leak check after every unit reads through ps too,
# and every unit would fail on that one cause. So where ps cannot run (an agent sandbox refusing the
# setuid /bin/ps), main stops before any unit. The per-unit checks still fail closed.
ps_runs() {
  local out
  out="$(command -p ps -o pid= -p "$$" 2>/dev/null)" || return 1
  [ "${out//[[:space:]]/}" = "$$" ]
}

# sweep_unit <unit> — what follows a unit once it has ended: every process its record (SEEN_LINES,
# set by sweep_record) names that is still the process it was when seen is listed, frozen and
# killed, then checked gone. Each is counted, and one unverified or surviving fails the unit. It runs
# in main's scope, setting main's `urc` and `swept`; an interrupted suite sweeps the same way
# (suite_signalled). Returns 1 when what it found could not be shown gone (unverified, escaped a
# freeze, or not killed), so a process of the unit's may still run; 0 otherwise.
sweep_unit() {
  local u="$1" i unshown=0 st
  local -a victims=()
  unit_leftovers "${SEEN_LINES[@]}"
  if [ "$left_unverified" = 1 ]; then
    printf 'FAIL: %s: the process table could not be read, so what the unit left behind is unverified\n' "$u"
    urc=1; unshown=1
  fi
  if [ "${#left[@]}" -gt 0 ]; then
    # Named before the kill: a leftover is diagnosed from this list, not from a count. From the
    # table that found it, so one that ends on its own just after is named too; read again only
    # when that table could not be read.
    { printf 'run.sh: %s: left behind (pid ppid stat args):\n' "$u"
      if [ "${#left_named[@]}" -gt 0 ]; then printf '%s\n' "${left_named[@]}"
      else command -p ps -o pid= -o ppid= -o stat= -o args= -p "$(IFS=,; printf '%s' "${left[*]%%:*}")" 2>/dev/null | command -p cut -c1-200
      fi
    } | command -p sed 's/^/  /'
    victims=("${left[@]}")
    # `0:` names no root: only the victims, each still the process it was, are frozen and killed.
    # A freeze that never settled is reported on the unit's unsettled channel ($ufd, read through
    # $urd: opened, its name removed, before the unit ran); what escaped the freeze is unverified.
    SHMUTANT_UNSETTLED_FD="$ufd" _shmutant_kill_tree_twice 0: "${victims[@]}"
    st="$(command -p cat <&"$urd" 2>/dev/null)" || st=unsettled
    case $'\n'"$st"$'\n' in
      *$'\n'unsettled$'\n'*)
        printf 'FAIL: %s: its leftovers kept forking through every freeze pass, so what escaped them is unverified\n' "$u"
        urc=1; unshown=1 ;;
    esac
    # Checked, not assumed: a process the suite cannot signal is still there after the kill.
    for (( i = 0; i < 30; i++ )); do
      unit_leftovers "${victims[@]}"
      [ "${#left[@]}" -gt 0 ] || [ "$left_unverified" = 1 ] || break
      command -p sleep 0.1
    done
    [ "$left_unverified" = 1 ] && left=("${victims[@]}")
    [ "${#left[@]}" -eq "${#victims[@]}" ] || printf 'FAIL: %s: %d process(es) outlived the unit and were killed\n' "$u" "$(( ${#victims[@]} - ${#left[@]} ))"
    [ "${#left[@]}" -eq 0 ] || { printf 'FAIL: %s: %d process(es) outlived the unit and could not be killed\n' "$u" "${#left[@]}"; unshown=1; }
    swept=$((swept + ${#victims[@]} - ${#left[@]})); urc=1
  fi
  return "$unshown"
}

# sweep_file_name <what> — print the name of a new file made for the sweep's <what> (mktemp, in
# TMPDIR). The caller opens it and removes the name before the unit runs.
sweep_file_name() {
  command -p mktemp "${TMPDIR:-/tmp}/shmutant-$1.XXXXXX"
}

# suite_job_runs <pid> — true while <pid> is a job of this shell that bash has not seen end, running or
# stopped. That is
# bash's own table: a number it lists is this shell's unreaped child, so it cannot have been given to
# another process, and a zombie bash has reaped is no longer listed.
suite_job_runs() {
  local p
  for p in $(jobs -rp) $(jobs -sp); do [ "$p" = "$1" ] && return 0; done
  return 1
}

# sampler_stop <tenths> — end the unit's sampler, which its job ($sampler, sampler_job) runs in a
# process group the job leads (D8, D10): send it `none` on its channel while that is open ($pfd), and
# wait for the job to say it has ended (on $tr), at most <tenths> tenths of a second, and no longer
# once it is seen stopped. One that has not ended then is killed with its whole group in one signal
# (sampler_kill): everything it started is in that group (the sampler starts nothing in another), so
# nothing forked after a listing escapes, and nothing is frozen. The job keeps the group's number
# reserved until the runner releases it (sampler_release), which it does only after that kill. Sets
# `src` to the sampler's status and leaves `sampler_killed` (which main clears for each unit) at 1
# when it was killed, 2 when the kill could not be sent; clears `sampler`; does nothing when there is
# no sampler. A stop entered again by an interrupt (suite_signalled) once the kill was sent, or once
# the job was released, only waits, as the group's number is no longer reserved; one entered after
# the first had read the end it waited for waits for an end that does not come again, and kills the
# group, still held. A sampler the kill could not reach is waited on as long as a running one is given,
# then ends the run as a harness failure (exit 2), never hanging it.
# sampler_stopped <pid> — whether <pid> is stopped now, read through a process table bounded to two
# seconds (_shmutant_ps): a ps that stalls reads as no state, never as a wait, so neither stop loop
# below can hang on it.
sampler_stopped() {
  SHMUTANT_PS_BOUND=2 _shmutant_proc_stopped "$1"
}

sampler_stop() {
  local i line part="" w="" ended=""
  [ -n "${sampler:-}" ] || return 0
  if [ "${sampler_killed:-0}" = 0 ] && [ "${sampler_released:-0}" = 0 ]; then
    [ -z "${pfd:-}" ] || { printf 'none\n' >&"$pfd"; } 2>/dev/null
    for (( i = 0; i < $1; i++ )); do
      if IFS= read -r -t 0.1 -u "$tr" line; then
        line="$part$line"; part=""
        case "$line" in 'pid '*) w="${line#pid }" ;; 'end '*) ended=1; break ;; esac
        continue
      fi
      # A read the timeout cut short hands over what it had read of the line: kept for the next.
      part="$part$line"
      suite_job_runs "$sampler" || break
      # Once a second: a sampler held stopped will not end, so it is not waited on.
      (( i % 10 != 9 )) || [ -z "$w" ] || ! sampler_stopped "$w" || break
    done
    [ -n "$ended" ] || ! suite_job_runs "$sampler" || sampler_kill
  fi
  sampler_release
  sampler_job_wait
  src=0; wait "$sampler" 2>/dev/null || src=$?
  sampler=""
}

# sampler_job_wait — wait for the sampler's job ($sampler), released or killed, to end, which it does
# at once. One that has not, thirty seconds on or once seen stopped (a job held stopped cannot read its
# release), ends the run as a harness failure (exit 2), never hanging it, and is sent nothing: its
# group's number is no longer reserved for a kill.
sampler_job_wait() {
  local i
  for (( i = 0; i < 300; i++ )); do
    suite_job_runs "$sampler" || return 0
    (( i % 10 != 9 )) || ! sampler_stopped "$sampler" || break
    command -p sleep 0.1
  done
  suite_job_runs "$sampler" || return 0
  if [ "${sampler_killed:-0}" = 2 ]; then
    echo "run.sh: ${u:-a unit}: its descendant sampler could not be killed and has not ended" >&2
  else
    echo "run.sh: ${u:-a unit}: its descendant sampler's job has not ended once released" >&2
  fi
  exit 2
}

# sampler_kill — KILL the sampler's process group and say so (`sampler_killed` 1, or 2 when the
# signal could not be sent), with no handler of the suite's able to run between the two
# (signals_hold). A stop entered between them would otherwise kill the group a second time, after
# the job that reserved its number had died with it, or skip the kill and wait on a sampler
# still stopped.
sampler_kill() {
  signals_hold
  if kill -KILL -- "-$sampler" 2>/dev/null; then sampler_killed=1; else sampler_killed=2; fi
  signals_release
}

# sampler_release — let the sampler's job end (sampler_job) by a line on its hold channel, then that
# channel's end ($hw), once `sampler_released` (which main clears for each unit) says so, with no
# handler of the suite's able to run between the two (signals_hold): a stop entered after the line
# would otherwise find the sampler not yet released and could kill a group whose job has ended. The
# runner still holds a read end of the channel ($hr), so the line cannot raise SIGPIPE here even once
# the job has gone.
sampler_release() {
  signals_hold
  sampler_released=1
  if [ -n "${hw:-}" ]; then { printf 'go\n' >&"$hw"; } 2>/dev/null; exec {hw}>&-; fi
  hw=""
  signals_release
}

# sampler_spawned — record the sampler just started in the background ($!) as `sampler`.
sampler_spawned() {
  sampler=$!
}

# signals_hold — until signals_release, INT, TERM and HUP only note themselves (`held`), so that no
# handler of the suite's (suite_signalled) runs in the middle of what must be found whole: a kill
# and its record, the sweep's files made and their names removed, a sampler started and its pid
# recorded. The handlers they replace are saved (`held_int`, `held_term`, `held_hup`).
signals_hold() {
  held=""
  held_int="$(_shmutant_saved_trap INT)"; held_term="$(_shmutant_saved_trap TERM)"; held_hup="$(_shmutant_saved_trap HUP)"
  trap 'held=INT' INT; trap 'held=TERM' TERM; trap 'held=HUP' HUP
}

# signals_release — put each handler signals_hold saved back in place of its noting one, a signal at
# a time, so that none is left at its default meanwhile; then send the suite the signal held, if
# any, which its own handler now takes.
signals_release() {
  local h
  if [ -n "$held_int" ]; then eval "$held_int"; else trap - INT; fi
  if [ -n "$held_term" ]; then eval "$held_term"; else trap - TERM; fi
  if [ -n "$held_hup" ]; then eval "$held_hup"; else trap - HUP; fi
  h="$held"; held=""
  [ -z "$h" ] || kill "-$h" "$$"
}

# sampler_report <unit> — print the unit's failure for a sampler that sampler_stop found killed or
# ended badly. Returns 1 when it printed one, so what the unit left behind is unverified.
sampler_report() {
  if [ "${sampler_killed:-0}" = 2 ]; then
    printf 'FAIL: %s: the descendant sampler did not stop and its process group could not be killed, so what the unit left behind is unverified\n' "$1"
  elif [ "${sampler_killed:-0}" = 1 ]; then
    printf 'FAIL: %s: the descendant sampler did not stop and was killed, so what the unit left behind is unverified\n' "$1"
  elif [ "${src:-0}" = 3 ]; then
    printf 'FAIL: %s: the descendant sampler could not start, so what the unit left behind is unverified\n' "$1"
  elif [ "${src:-0}" != 0 ]; then
    printf 'FAIL: %s: the descendant sampler stopped abnormally (status %s), so what the unit left behind is unverified\n' "$1" "$src"
  else
    return 0
  fi
  return 1
}

# suite_diag_snapshot <unit group or empty> — with SUITE_DIAG_DIR set (main checked it), the
# harness's snapshot of the process table as the hang-up left it, in suite-hup-<suite pid>.XXXXXX/snapshot
# there: the suite's pid and parent, the unit and its group. It never changes the suite's
# status or output.
suite_diag_snapshot() {
  [ -n "${SUITE_DIAG_DIR:-}" ] || return 0
  SHMUTANT_DIAG_DIR="$SUITE_DIAG_DIR" SHMUTANT_DIAG_ID="${SUITE_DIAG_ID:-}" \
    _shmutant_diag_snapshot suite-hup "$$" "suite $$, parent $PPID" "unit ${u:-none}, its group ${1:-none}"
}

# suite_signalled <signal> — the suite was sent INT, TERM or HUP. A unit runs in a process group of its
# own, which a signal sent to the suite's group (a ^C at the terminal) no longer reaches, so the suite
# ends the unit before itself, ignoring further INT, TERM and HUP meanwhile. The group is led by the
# unit's wrapper, which ignores those three signals and so ends exactly when the unit does; while the
# wrapper is a running job of this shell the group is ours. It is sent the signal, then KILL if the
# wrapper still runs three seconds later. Caught between the spawn and the record of its pid, the
# wrapper is the last background job, unless that is still the sampler. The sampler is then stopped as
# the runner stops it (sampler_stop, killed with its group if it has not ended three seconds later),
# the unit is swept as any ended unit is (sweep_record), and its directory is removed while it is
# still the one the runner made (unit_dir_remove). Only then does the suite end by the signal, so
# nothing of the unit outlives it unreported.
suite_signalled() {
  local g="" i
  trap '' INT TERM HUP
  case "${SWEEP_UNIT:-}" in
    '')       ;;
    spawning) [ "$!" = "${sampler:-}" ] || g=$! ;;
    *)        g=$SWEEP_UNIT ;;
  esac
  [ "$1" != HUP ] || suite_diag_snapshot "$g"
  if [ -n "$g" ] && suite_job_runs "$g"; then
    kill "-$1" -- "-$g" 2>/dev/null
    for (( i = 0; i < 30; i++ )); do suite_job_runs "$g" || break; sleep 0.1; done
    ! suite_job_runs "$g" || kill -KILL -- "-$g" 2>/dev/null
  fi
  [ -z "$g" ] || wait "$g" 2>/dev/null
  # Its failures are reported as the runner reports them: what it could not sample is unverified.
  if [ -n "${sampler:-}" ]; then
    sampler_stop 30
    sampler_report "$u" && T_SAMPLED=1
  fi
  # The sweep is owed only while this unit's records are held.
  [ -z "${SWEEP_OWED:-}" ] || sweep_record "$u"
  if [ -n "${T:-}" ]; then
    unit_dir_remove || unit_dir_failed run.sh "$u" "$?" >&2
  fi
  T=""; T_ID=""; T_SWEPT=""; T_SAMPLED=""
  trap - "$1"
  kill "-$1" "$$"
}

main() {
  local units u ran=0 failed=0 swept=0 urc sfd sfd2 ffd ffd2 sw hr hx ufd urd tw f sd left_unverified=0
  local -a left=() left_named=()
  ps_runs || { echo 'run.sh: ps cannot run here (sandboxed?); the suite needs it, so no unit was run. Run the suite outside the sandbox.' >&2; exit 2; }
  # Checked as the harness checks it, then hidden from the units again.
  SHMUTANT_DIAG_DIR="$SUITE_DIAG_DIR"; SHMUTANT_DIAG_ID=""
  _shmutant_diag_dir_check run.sh || exit 2
  SUITE_DIAG_DIR="$SHMUTANT_DIAG_DIR"; SUITE_DIAG_ID="$SHMUTANT_DIAG_ID"
  unset SHMUTANT_DIAG_DIR SHMUTANT_DIAG_ID
  units="$(declare -F | awk '$3 ~ /^t_/ { print $3 }')"
  # Every name the cleanup below reads is this run's own before any handler can run: a T inherited
  # from the environment is someone else's path, a T_ID someone else's directory, and a T_SWEPT or
  # T_SAMPLED no sweep or sampler of this run's.
  T=""; T_ID=""; T_SWEPT=""; T_SAMPLED=""; SEEN_SWEEPING=""; SEEN_BAD=""; SEEN_LINES=(); SWEEP_UNIT=""; SWEEP_OWED=""
  SWEEP_FINAL_FD=""; sampler=""; sampler_killed=0; sampler_released=0; src=0; pfd=""; hw=""; hr=""; tr=""; held=""
  # A harness failure (exit 2) mid-run still removes the unit directory the runner made, and only that,
  # unless it came before the unit's leftovers were swept: it is then left in place, and said so.
  trap '[ -z "${T:-}" ] || unit_dir_remove || unit_dir_failed run.sh "${u:-a unit}" "$?" >&2' EXIT
  trap 'suite_signalled INT' INT; trap 'suite_signalled TERM' TERM; trap 'suite_signalled HUP' HUP
  for u in $units; do
    shmutant_selected "$u" || continue
    ran=$((ran + 1))
    SEEN_SWEEPING=""; SEEN_BAD=""; SEEN_LINES=()
    # The sampler's record ($sw, read through $sfd and $sfd2), the unit's last snapshot
    # ($SWEEP_FINAL_FD, read through $ffd and $ffd2), the sweep's unsettled channel ($ufd, $urd), the
    # sampler's channel ($pfd), its job's hold channel ($hw; the runner keeps a read end, $hr, until
    # the unit is done) and its job's status channel ($tw, read through $tr) are files whose names
    # are removed once they
    # are open, before anything is spawned: no unit can name one, so none can be removed, replaced,
    # linked elsewhere or made unreadable by name, and each read goes through the runner's own
    # descriptor (sweep_record). A set-up that fails removes the name it had made. An interrupt is
    # held until the sampler has started and been recorded (signals_hold), so it finds the set-up
    # whole: no name left behind, and no sampler it does not know of.
    signals_hold
    f=""
    { f="$(sweep_file_name seen)" && exec {sw}>>"$f" {sfd}<"$f" {sfd2}<"$f" && command -p rm -f -- "$f" \
        && f="$(sweep_file_name final)" && exec {SWEEP_FINAL_FD}>>"$f" {ffd}<"$f" {ffd2}<"$f" && command -p rm -f -- "$f" \
        && f="$(sweep_file_name unsettled)" && exec {ufd}>>"$f" {urd}<"$f" && command -p rm -f -- "$f" \
        && f="$(command -p mktemp -d "${TMPDIR:-/tmp}/shmutant-chan.XXXXXX")" && command -p mkfifo -- "$f/up" "$f/hold" "$f/status" \
        && exec {pfd}<>"$f/up" {hw}<>"$f/hold" {hr}<"$f/hold" {hx}>>"$f/hold" && exec {hw}>&- && hw="$hx" \
        && exec {tr}<>"$f/status" {tw}>>"$f/status" \
        && command -p rm -rf -- "$f"; } \
      || { [ -z "$f" ] || command -p rm -rf -- "$f"; echo "run.sh: cannot set up the sweep for $u" >&2; exit 2; }
    f=""
    # The unit's directory is made here, not in the unit, so that the runner removes it once the
    # unit has ended and been swept, after every unit and on an interrupt (suite_signalled); the
    # unit's own shell never removes it. Absolute, so that a unit reading $T after changing directory
    # finds the same directory. Its identity is read before anything is spawned, and every removal
    # checks it (unit_dir_remove): the unit may have put another directory at this path. Until the
    # identity is read, nothing but the runner has used it.
    T=""; T_ID=""; T="$(mktemp -d "${TMPDIR:-/tmp}/shmutant-test.XXXXXX")" && sd="$(_shmutant_abs "$T")" \
      && T_ID="$(_shmutant_dir_id "$sd")" && [ -n "$T_ID" ] \
      || { echo "run.sh: cannot create the directory for $u" >&2
           [ -z "$T" ] || rm -rf -- "$T" || echo "run.sh: $u: its directory $T could not be removed" >&2
           T=""; T_ID=""; exit 2; }
    T="$sd"; T_SWEPT=1; sampler_killed=0; sampler_released=0
    # The sampler leads a process group of its own (job control, for this spawn only), as the unit
    # does: the suite's group then holds only the suite and what it runs itself, and a sampler
    # something stopped can neither hang it up nor be frozen with it (D8 and D10 in
    # .ai-dev-baseline/decisions.md). It keeps only its own descriptors: the record's write end as
    # its output, its channel, and its hold and status channels' ends.
    set -m
    sampler_job "$pfd" "$hr" "$tw" >&"$sw" 2>/dev/null < /dev/null \
      {sw}>&- {sfd}<&- {sfd2}<&- {ffd}<&- {ffd2}<&- {SWEEP_FINAL_FD}>&- {ufd}>&- {urd}<&- {hw}>&- {tr}<&- & sampler_spawned
    set +m
    exec {sw}>&- {tw}>&-
    signals_release
    # The unit runs in a process group of its own (job control, for this spawn only): nothing it leaves
    # behind shares the suite's group, which the sweep's freeze could otherwise hang up (D8 in
    # .ai-dev-baseline/decisions.md). Stdin from /dev/null: a background group reading the terminal
    # would be stopped. A signal sent to the suite reaches the unit through suite_signalled. The
    # wrapper leading the group ignores INT, TERM and HUP, so it ends exactly when the unit does; its
    # own stderr goes nowhere (bash would print each signalled unit's source there), the unit's to
    # the suite's.
    # The unit's subshell is tested by `||`, never `; urc=$?`: errexit a unit turns on stays ignored
    # inside it, so its assertions still print instead of the unit dying at the first failing command.
    urc=0
    # From here until its sweep, a process of the unit's may run: its directory is not removed. Nor
    # is it after a sweep of a record the sampler did not keep to the end (T_SAMPLED).
    T_SWEPT=""; T_SAMPLED=""
    SWEEP_OWED=1; SWEEP_UNIT=spawning
    set -m
    { trap '' INT TERM HUP; (
      # Job control on and off again, first: bash then reads the process group this shell was
      # moved into. Unread, the group it has recorded for the jobs of the unit's command
      # substitutions is still the suite's, and a hang-up taken by one of them is sent on to the
      # suite, shmutant's run wrapper and its holder (D8).
      set -m; set +m
      # The wrapper's ignore would pass to the unit, and `trap -p` in a subshell reports the suite's
      # handlers although none is active: a unit that saves and restores traps, as the pool does,
      # would install them for real.
      trap - INT TERM HUP
      _sweep_up=$BASHPID; _sweep_id=""
      for _ in 1 2 3 4 5 6 7 8 9 10; do
        _sweep_id="$(_shmutant_identity "$_sweep_up" 2>/dev/null)" && break
        command -p sleep 0.05
      done
      # Recorded here, not left to the sampler: one that starts after the unit ended finds no pid to check.
      # Either write lost fails the unit before it runs: without the mark, or without the pid the
      # sampler waits for, what it reparented would pass unseen. Only its directory exists yet.
      [ -n "$_sweep_id" ] || printf 'unverified\n' 1>&"$SWEEP_FINAL_FD" \
        || { printf 'FAIL: %s: its own identity could not be read and the sweep record could not say so, so it was not run\n' "$u"; exit 1; }
      printf '%s %s\n' "$_sweep_up" "$_sweep_id" >&"$pfd" \
        || { printf 'FAIL: %s: its pid could not be handed to the descendant sampler, so it was not run\n' "$u"; exit 1; }
      # The unit keeps one descriptor of the sweep's: the one its last snapshot is written to.
      exec {pfd}>&- {sfd}<&- {sfd2}<&- {ffd}<&- {ffd2}<&- {ufd}>&- {urd}<&- {hw}>&- {hr}<&- {tr}<&-
      _unit="$u"; _failed=0
      trap unit_finish EXIT
      cd "$T" || exit 1
      "$u"
      exit "$_failed"
    ) 2>&3 3>&- || exit "$?"; } 3>&2 2>/dev/null < /dev/null & SWEEP_UNIT=$!
    set +m
    exec {SWEEP_FINAL_FD}>&-
    wait "$SWEEP_UNIT" || urc=$?
    # A unit ends with 0 or 1. A status past 128 is what a shell ended by a signal leaves, and
    # what a unit that exits with one leaves too: the status is said, with the signal it would be.
    # On stderr and never as a FAIL line, which would count the unit as a witness gone red (#83).
    [ "$urc" -le 128 ] || echo "run.sh: $u: its shell ended with status $urc, as one ended by signal $(( urc - 128 )) does" >&2
    SWEEP_UNIT=""
    # A sampler that has not ended thirty seconds after the unit (a loaded host can slow a healthy
    # one for a few) is not waited on further, nor one seen stopped.
    sampler_stop 300
    exec {pfd}>&-; pfd=""
    if sampler_report "$u"; then T_SAMPLED=1; else urc=1; fi
    # Only a sweep that showed every leftover gone, of records whole and kept to the end, lets the
    # directory go: a leftover still running could put another directory at the path between the
    # check and the removal (sweep_record).
    sweep_record "$u"
    SWEEP_OWED=""
    exec {sfd}<&- {sfd2}<&- {ffd}<&- {ffd2}<&- {ufd}>&- {urd}<&- {tr}<&- {hr}<&-
    SEEN_LINES=()
    # The directory is the runner's, removed now the unit's leftovers are swept, and only while it is
    # still the one the runner made: another directory there, one that cannot go, or a sweep that
    # could not show the unit's leftovers gone, fails the unit.
    unit_dir_remove || { unit_dir_failed FAIL "$u" "$?" 'the runner'; urc=1; }
    T=""; T_ID=""; T_SWEPT=""; T_SAMPLED=""
    [ "$urc" -eq 0 ] || failed=$((failed + 1))
  done
  if [ "$ran" -eq 0 ]; then
    printf 'run.sh: no unit matched the selection [%s]\n' "${SHMUTANT_SELECT:-}" >&2
    exit 2
  fi
  printf 'run.sh: %d unit(s) ran, %d failed, %d leftover process(es) swept\n' "$ran" "$failed" "$swept"
  [ "$failed" -eq 0 ]
}

main "$@"
