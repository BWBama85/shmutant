#!/usr/bin/env bash
# The project's check, the `Check:` line of AGENTS.md: lint, CHECKSUMS against shmutant.sh, the
# suite and the release test, in that order. Exits with the status of the first step that fails,
# 0 when every step passed.
#
# Run it outside Claude Code's sandbox: the suite reads the process table through the setuid
# /bin/ps, which the sandbox refuses, and only a bare `bash test/run.sh` is excluded from it (D3 in
# docs/decisions.md). CI runs the same steps as jobs of their own.
set -o pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 2

shellcheck --severity=warning -e SC1091 shmutant.sh test/run.sh test/mutants.sh test/adapters/check.sh \
  test/adapters/bats/test/mutants.sh test/adapters/bats/lib/parse.sh test/adapters/shellspec/spec/mutants.sh \
  test/adapters/shellspec/lib/parse.sh scripts/release.sh scripts/bump.sh scripts/check.sh test/release.sh || exit

# The digest on its own line, so that a checksum command that fails is a failure and never an
# empty digest compared with an empty file.
sum="$(bash shmutant.sh checksum)" || { s=$?; echo "check: bash shmutant.sh checksum failed (status $s)" >&2; exit "$s"; }
want="$(cat CHECKSUMS)" || exit
[ -n "$sum" ] && [ "$sum  shmutant.sh" = "$want" ] || { echo "check: CHECKSUMS does not match shmutant.sh" >&2; exit 1; }

bash test/run.sh || exit
bash test/release.sh || exit
