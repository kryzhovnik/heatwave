#!/usr/bin/env bash
set -euo pipefail

# A synthetic crash loop for rule 3: a child burns CPU for about 1.5 s and exits,
# and this script starts it again, until stopped (Ctrl-C) or for SECONDS seconds.
#
#   scripts/crashloop.sh [SECONDS]
#
# The children share one executable (perl) and one parent (this script). Only the
# parents in loop.parents count, so run the probe or the app with
# scripts/crashloop.json5, which adds bash: it reports "Crash loop: perl",
# "Restarted by bash", with no action (only a simulator's launchd_sim has one).

duration="${1:-0}"
start=$SECONDS
while (( duration == 0 || SECONDS - start < duration )); do
  /usr/bin/perl -MTime::HiRes=time -e '$end = time + 1.5; 1 while time < $end'
done
