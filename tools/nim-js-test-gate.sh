#!/usr/bin/env bash
# Compile and run one Nim unittest file on the JavaScript backend
# (`nim js -r <args>`) and judge it with js-test-gate.sh, which holds the
# verdict rules.
set -euo pipefail
exec bash "$(dirname "${BASH_SOURCE[0]}")/js-test-gate.sh" nim js -r "$@"
