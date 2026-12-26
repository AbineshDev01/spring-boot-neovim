#!/bin/sh
# Runs probes against a throwaway copy of the fixture: run.sh [name...]
# The databases are H2 and SQLite files made by the probes; their drivers have
# to be in ~/.m2. NVIM_APPNAME selects an isolated setup, VERBOSE=1 shows every
# check.
here=$(cd "$(dirname "$0")" && pwd)
export PROBE_COMMON="$here/common.lua"
[ $# -gt 0 ] || set -- $(cd "$here" && ls *_probe.lua | sed 's/_probe.lua//')
status=0
for name; do
  PROBE_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/probe-database-$name.XXXXXX"); export PROBE_ROOT
  cp -r "$here/fixture/." "$PROBE_ROOT"
  echo "== $name"
  (cd "$PROBE_ROOT" && timeout 400 nvim --headless -u "${XDG_CONFIG_HOME:-$HOME/.config}/${NVIM_APPNAME:-nvim}/init.lua" -l "$here/${name}_probe.lua" 2>&1) > "$PROBE_ROOT/probe.out" || status=1
  if [ -n "$VERBOSE" ]; then cat "$PROBE_ROOT/probe.out"; else grep -aE "^FAIL|probe done|Error|error:" "$PROBE_ROOT/probe.out"; fi
  grep -q "probe done" "$PROBE_ROOT/probe.out" || { echo "$name did not finish:"; tail -15 "$PROBE_ROOT/probe.out"; status=1; }
  rm -rf "$PROBE_ROOT"
done
exit $status
