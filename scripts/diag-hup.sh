#!/usr/bin/env bash
# Diagnostic only (PR #118): how often, and from whom, the clock-step unit's shell is hung up.
# diag-hup.sh <mode> <iterations>; mode: unit | strace | harness. Writes under $RUNNER_TEMP/diag-out.
U=t_watchdog_tells_a_clock_step_from_another_process_at_its_runners_number
mode="$1"; n="$2"; out="$RUNNER_TEMP/diag-out"; mkdir -p "$out"
uname -a; ps --version 2>&1 | head -1; sleep --version 2>&1 | head -1; cat --version 2>&1 | head -1
load=(); for _ in $(seq "$(nproc)"); do yes > /dev/null & load+=("$!"); done
fails=0
for i in $(seq "$n"); do
  t="$RUNNER_TEMP/t$i"; mkdir -p "$t"
  case "$mode" in
    unit) SHMUTANT_SELECT="$U" TMPDIR="$t" perl -e '$SIG{PIPE} = "DEFAULT"; exec @ARGV or die' bash test/run.sh > "$out/$i.log" 2>&1 ;;
    strace) SHMUTANT_SELECT="$U" TMPDIR="$t" strace -f -qq -tt -o "$out/$i.trace" \
              -e trace=clone,clone3,fork,vfork,execve,setpgid,setsid,kill,tgkill,exit_group -e signal=SIGHUP,SIGSTOP,SIGCONT \
              perl -e '$SIG{PIPE} = "DEFAULT"; exec @ARGV or die' bash test/run.sh > "$out/$i.log" 2>&1 ;;
    harness) SHMUTANT_DIAG_DIR="$out/diag$i" TMPDIR="$t" perl -e '$SIG{PIPE} = "DEFAULT"; exec @ARGV or die' bash shmutant.sh run test/mutants.sh \
              --row 'a runner whose start moved with the clock is taken for gone' \
              --row "the watchdog reads no gap to tell another process at its runner's number by" \
              --row "a gap first read of another process at the runner's number vouches for it" \
              --row 'the runner hands its watchdog no start' \
              --workdir "$t/m" --keep > "$out/$i.tsv" 2> "$out/$i.log"
            for f in "$t"/m/*/output; do [ -e "$f" ] && cp "$f" "$out/$i.$(basename "$(dirname "$f")").output"; done ;;
  esac
  rc=$?
  if grep -q 'ended with status\|aborted\|failed' "$out/$i.log" "$out/$i".*output 2>/dev/null && ! grep -q ', 0 failed' "$out/$i.log"; then fails=$((fails + 1)); fi
  echo "iteration $i: rc=$rc $(tail -n 1 "$out/$i.log")"
  grep -h 'ended with status' "$out/$i.log" "$out/$i".*output 2>/dev/null
  if [ "$mode" = strace ]; then
    if grep -q 'ended with status' "$out/$i.log"; then gzip "$out/$i.trace"; else rm -f "$out/$i.trace"; fi
  fi
  rm -rf "$t"
done
kill "${load[@]}"
echo "mode $mode: $fails of $n iterations not clean"
