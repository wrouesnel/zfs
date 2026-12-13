#!/usr/bin/env bash

######################################################################
# Collect xfstests results off the test VM, tar them for upload, and
# write a short GitHub job summary. Runs on the runner; always() in the
# workflow so we still grab logs (and the console) on a guest crash.
######################################################################

set -eu

source /var/tmp/env.txt
RES="$RESPATH"            # /var/tmp/test_results
mkdir -p "$RES"

# Pull results + logs off vm1 (best-effort; the VM may have crashed).
rsync -arL zfs@vm1:xfstests/results "$RES/" 2>/dev/null || true
scp zfs@vm1:xfstests/local.config "$RES/" 2>/dev/null || true
scp 'zfs@vm1:/var/tmp/dmesg-*.txt' "$RES/" 2>/dev/null || true
scp 'zfs@vm1:/var/tmp/tests-exitcode.txt' "$RES/" 2>/dev/null || true
cp -f /var/tmp/xfstests-run.log "$RES/" 2>/dev/null || true
# qemu-5-setup.sh already streams the VM serial console to $RES/vm1/console.txt.

TARNAME="xfstests-$OS"
TAR="/tmp/$TARNAME.tar.bz2"
mv "$RES" "$(dirname "$RES")/$TARNAME"
tar cjf "$TAR" -C "$(dirname "$RES")" -h "$TARNAME" || true
mv "$(dirname "$RES")/$TARNAME" "$RES"

# --- Job summary ----------------------------------------------------
SUMMARY="${GITHUB_STEP_SUMMARY:-/dev/stdout}"
{
  echo "## xfstests on ${OSNAME:-$OS}"
  echo
  if [ -f "$RES/tests-exitcode.txt" ]; then
    rv=$(cat "$RES/tests-exitcode.txt")
    if [ "$rv" = "0" ]; then
      echo ":thumbsup: \`./check\` exited 0 — all selected tests passed."
    else
      echo ":warning: \`./check\` exited $rv — failures (or a notrun treated as error)."
    fi
  else
    echo ":interrobang: no exit code recorded — the VM may have crashed mid-run."
  fi
  echo

  # Per-test outcomes from ./check's own output: one line per test,
  # "generic/001 12s", "generic/009 [not run] reason", "generic/015 - output
  # mismatch ...". A test with no outcome line is the one running when the
  # step timed out or the VM died.
  LOG="$RES/xfstests-run.log"
  if [ -f "$LOG" ]; then
    awk '
      /^[a-z]+\/[0-9]+ / {
        t = $1; $1 = ""; sub(/^ +/, "")
        if ($0 ~ /^\[not run\]/) o = "notrun"
        else if ($0 ~ /^\[expunged\]/) o = "excluded"
        else if ($0 ~ /^([0-9]+s)?( *\.\.\. *)? *[0-9]+s$/) o = "pass"
        else if ($0 == "") o = "unfinished"
        else o = "fail"
        out[t] = o; why[t] = $0
      }
      END {
        for (t in out) n[out[t]]++
        printf "| pass | fail | not run | excluded | unfinished |\n"
        printf "|---|---|---|---|---|\n"
        printf "| %d | %d | %d | %d | %d |\n\n", n["pass"], n["fail"], \
            n["notrun"], n["excluded"], n["unfinished"]
        for (t in out)
          if (out[t] == "fail" || out[t] == "unfinished")
            printf "- `%s` %s: %s\n", t, out[t], substr(why[t], 1, 120)
      }' "$LOG" > /tmp/xfstests-outcomes.md || true
    grep -v '^- ' /tmp/xfstests-outcomes.md
    grep '^- ' /tmp/xfstests-outcomes.md | sort
    echo
    echo "Each failed test's .out.bad, .full and .dmesg are in the results/ directory of the artifact."
    echo
  fi

  # xfstests prints a "Failures:" / "Passed all N tests" line near the end of
  # results/check.log. Surface the tail.
  if [ -f "$RES/results/check.log" ]; then
    echo '<details><summary>check.log (tail)</summary>'
    echo
    echo '```'
    tail -n 40 "$RES/results/check.log"
    echo '```'
    echo '</details>'
  fi
} >> "$SUMMARY" 2>/dev/null || true

exit 0
