#!/usr/bin/env bash
# Run one JavaScript unittest program and decide its verdict from its output
# as well as its exit status.
#
#   js-test-gate.sh <command> [args...]
#
# Why the exit status alone is not enough: a Nim `unittest` compiled with
# `nim js` reports a failed `check` as a `[FAILED]` line, but whether the
# emitted program then exits non-zero depends on how it was compiled (without
# `-d:nodejs` its `quit(1)` is a no-op under node). So a run passes only when
# it exits 0, prints no failure sentinel, and prints at least one `[OK]` (a
# run that executed no test at all is not a pass).
#
# Two callers: `nim-js-test-gate.sh` (the Justfile's `test-js`, which compiles
# and runs in one `nim js -r`) and the build graph in `repro.nim`, which
# compiles with `nim js -d:nodejs` in one edge and runs `node <file>.js`
# through this gate in the next.
set -euo pipefail

if [[ $# -eq 0 ]]; then
  echo "usage: js-test-gate.sh <command> [args...]" >&2
  exit 2
fi

log="$(mktemp)"
trap 'rm -f "$log"' EXIT

set +e
"$@" 2>&1 | tee "$log"
status="${PIPESTATUS[0]}"
set -e

if grep -Eq '\[(FAILED|ABORTED)\]|AssertionDefect|Check failed|Test failed|FAILED:' "$log"; then
  echo "nim_js_test_gate_failed: failing unittest sentinel found" >&2
  exit 1
fi

if [[ "$status" -ne 0 ]]; then
  echo "nim_js_test_gate_failed: $1 exited with $status" >&2
  exit "$status"
fi

if ! grep -Eq '\[OK\]' "$log"; then
  echo "nim_js_test_gate_failed: no passing unittest sentinel found" >&2
  exit 1
fi

echo "nim_js_test_gate_ok"
