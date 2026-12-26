#!/bin/sh
# Runs probes against a throwaway copy of the fixture: run.sh [name...]
# PROBE_PORT (default 18099) and NVIM_APPNAME select an
# isolated setup, so several checkouts can run at the same time.
here=$(cd "$(dirname "$0")" && pwd)
export PROBE_PORT="${PROBE_PORT:-18099}" PROBE_COMMON="$here/common.lua"
[ $# -gt 0 ] || set -- $(cd "$here" && ls *_probe.lua | sed 's/_probe.lua//')
status=0
for name; do
  PROBE_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/probe-$name.XXXXXX"); export PROBE_ROOT
  cp -r "$here/fixture/." "$PROBE_ROOT"
  mkdir -p "$PROBE_ROOT/.java-analyzer"
  find "$PROBE_ROOT" -name application.properties -exec sed -i "s/^server.port=.*/server.port=$PROBE_PORT/" {} +
  echo "== $name"
  (cd "$PROBE_ROOT" && timeout 400 nvim --headless -u "${XDG_CONFIG_HOME:-$HOME/.config}/${NVIM_APPNAME:-nvim}/init.lua" -l "$here/${name}_probe.lua" 2>&1) > "$PROBE_ROOT/probe.out" || status=1
  if [ -n "$VERBOSE" ]; then cat "$PROBE_ROOT/probe.out"; else grep -aE "^FAIL|probe done|Error|error:" "$PROBE_ROOT/probe.out"; fi
  grep -q "probe done" "$PROBE_ROOT/probe.out" || { echo "$name did not finish:"; tail -15 "$PROBE_ROOT/probe.out"; status=1; }
  rm -rf "$PROBE_ROOT"
done
exit $status
