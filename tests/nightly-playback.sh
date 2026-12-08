#!/bin/bash
# Tinker Desk's nightly deep run of Tandem's randomized tests: the playback
# check (PlaybackCheckTests: random timelines drawn through the player,
# stills, export and both check readers, which must agree) and the timeline
# property tests (TimelinePropertyTests: random edit sequences through the
# coordinator). CI runs a few seeds of each; this runs hundreds of the
# first and thousands of the second, new seeds each night, and leaves what
# it found in nights/<date>-<time>/summary.txt
# (nights/latest is the newest).
#
#   tests/nightly-playback.sh --install     on Tinker Desk: clones main and adds a LaunchAgent for 01:00
#   tests/nightly-playback.sh --uninstall   takes the LaunchAgent, the clone and the nights away
#   tests/nightly-playback.sh run           a night now, in the clone it's run from
#
# Everything lives in ~/.cache/tandem-nightly: src/ (its own copy of main,
# fetched before each night) and nights/. Each suite goes through
# ~/.local/bin/heavy, so it takes turns with everyone else's builds.
# TANDEM_NIGHTLY_PLAYBACK_SEEDS and TANDEM_NIGHTLY_PROPERTY_SEEDS change how
# many seeds run.
set -uo pipefail
base="$HOME/.cache/tandem-nightly"
label=com.mikerosoft.tandem.nightly-playback
plist="$HOME/Library/LaunchAgents/$label.plist"

case "${1:-}" in
  --install)
    mkdir -p "$base/nights" "$HOME/Library/LaunchAgents"
    [ -d "$base/src/.git" ] || git clone -q https://github.com/mikecann/tandem.git "$base/src" || exit 1
    # Through Desk Runner (~/.local/bin/desk), as threadbear's nightly-fuzz.sh
    # does: on macOS 27 a process launchd starts itself can't write in
    # folders other runs made, while Desk Runner's can. The fetch happens
    # here rather than in the script, as bash reads a script while it runs
    # it; a failed fetch runs last night's copy.
    cat >"$plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key>
  <array>
    <string>/usr/bin/python3</string><string>$HOME/.local/bin/desk</string>
    <string>cd "$base/src" &amp;&amp; { git fetch -q origin main &amp;&amp; git reset -q --hard FETCH_HEAD; exec /bin/bash tests/nightly-playback.sh run; }</string>
  </array>
  <key>StartCalendarInterval</key><dict><key>Hour</key><integer>1</integer><key>Minute</key><integer>0</integer></dict>
  <key>EnvironmentVariables</key><dict><key>PATH</key><string>/usr/bin:/bin:/usr/sbin:/sbin</string></dict>
  <key>StandardOutPath</key><string>$base/launchd.log</string>
  <key>StandardErrorPath</key><string>$base/launchd.log</string>
  <key>ProcessType</key><string>Background</string>
</dict>
</plist>
PLIST
    launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
    if ! launchctl bootstrap "gui/$(id -u)" "$plist"; then
      echo "launchctl couldn't load $plist, so nothing will run at night." >&2
      exit 1
    fi
    echo "Installed $label: nightly at 01:00, results in $base/nights."
    exit 0 ;;
  --uninstall)
    launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
    rm -f "$plist"
    rm -rf "$base"
    echo "Removed $label and $base."
    exit 0 ;;
  run) ;;
  *) echo "usage: $0 --install | --uninstall | run" >&2; exit 2 ;;
esac

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# One night at a time.
if [ -z "${TANDEM_NIGHTLY_LOCKED:-}" ]; then
  mkdir -p "$base"
  TANDEM_NIGHTLY_LOCKED=1 exec /usr/bin/lockf -t 0 "$base/.running" /bin/bash "$0" run
fi

# A folder per run, so running one by hand on the same day as a nightly
# doesn't write over the night's results.
night="$(date +%F-%H%M)"
out="$base/nights/$night"
mkdir -p "$out"
summary="$out/summary.txt"
say() { echo "$(date '+%H:%M:%S') $*" | tee -a "$out/night.log"; }
# Old nights go after a month.
find "$base/nights" -mindepth 1 -maxdepth 1 -type d -mtime +30 -exec rm -rf {} + 2>/dev/null

playback_seeds="${TANDEM_NIGHTLY_PLAYBACK_SEEDS:-150}"
property_seeds="${TANDEM_NIGHTLY_PROPERTY_SEEDS:-5000}"
# New seeds each night: the day number picks where they start.
day=$(( $(date +%s) / 86400 ))
commit="$(git -C "$root" log -1 --format='%h %s' 2>/dev/null | cut -c1-80)"

# <seconds> <command...>: the command in its own process group, stopped
# (the whole group, test runners included) after that long, exiting 142.
# macOS has no timeout. It runs inside heavy, so time spent queued behind
# other builds doesn't count against the suite.
limit_script='
  my $seconds = shift;
  my $pid = fork() // exit 127;
  if ($pid == 0) { setpgrp(0, 0); exec { $ARGV[0] } @ARGV or exit 127 }
  $SIG{ALRM} = sub { kill "TERM", -$pid; sleep 10; kill "KILL", -$pid; exit 142 };
  # When heavy (or anyone) stops this wrapper, stop the test group too,
  # since it has a group of its own that heavy would otherwise miss.
  for my $signal (qw(TERM INT HUP)) {
    $SIG{$signal} = sub { kill $signal, -$pid; sleep 10; kill "KILL", -$pid; exit 128 + 15 };
  }
  alarm $seconds;
  waitpid($pid, 0);
  # A test run killed by a signal fails, as it would in the shell.
  exit($? & 127 ? 128 + ($? & 127) : $? >> 8);
'

# <name> <hours> <env...>: runs one filter of swift test with those
# settings into <name>.log, and adds a line to the summary.
suite() {
  local name="$1" hours="$2"; shift 2
  local log="$out/$name.log" started rc=0
  started=$(date +%s)
  say "$name: $*"
  (cd "$root" && "$HOME/.local/bin/heavy" perl -e "$limit_script" $(( hours * 3600 )) env "$@" swift test --filter "$name") >"$log" 2>&1 || rc=$?
  local minutes=$(( ($(date +%s) - started) / 60 ))
  local result=passed
  [ "$rc" = 0 ] || result="FAILED (exit $rc)"
  [ "$rc" != 142 ] || result="STOPPED after $hours h"
  say "$name: $result in $minutes min"
  {
    echo "$name: $result in $minutes min ($*)"
    # The tests' own lines: each failing seed, shrunk, with how to replay it.
    grep -E "seeds?, [0-9]+ failed|failed with [0-9]+ steps|failed after [0-9]+ steps|fails as an earlier|Replay with|^\\[|error: " "$log" | head -40 | sed 's/^/  /'
  } >>"$summary"
}

{
  echo "Tandem nightly, $night"
  echo "From $commit"
  echo
} >"$summary"
say "night $night from $commit"
suite PlaybackCheckTests 3 TANDEM_PLAYBACK_SEEDS="$playback_seeds" TANDEM_PLAYBACK_SHRINK=25 TANDEM_PLAYBACK_SEED_BASE=$(( day * playback_seeds ))
suite TimelinePropertyTests 2 TANDEM_PROPERTY_SEEDS="$property_seeds" TANDEM_PROPERTY_SEED_BASE=$(( day * property_seeds ))
ln -sfn "$out" "$base/nights/latest"
say "night over: $summary"
