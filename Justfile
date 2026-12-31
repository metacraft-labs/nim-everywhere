alias t := test
alias fmt := format

# The two standard entry points go through the build graph in repro.nim,
# which carries every leg the direct recipes below run: the native default
# backend, the -d:asyncBackend matrix (asyncdispatch, none, nginx, and the
# chronos probe), the crypto-library override, build-js, and the whole of
# test-js (the gate, the browser-response and HTTP-projection fixtures, their
# guard scripts and mutation runners). The direct recipes stay for running
# one slice by hand. A bare `repro build` builds the test binaries and JS
# outputs, which is what CI builds.
build:
    repro build

build-native:
    nim c --path:src tests/test_platform_smoke.nim
    nim c --path:src tests/test_async_http.nim
    nim c --path:src tests/test_async_backend.nim
    nim c --path:src tests/test_fake_time.nim
    nim c --path:src tests/test_time_facade.nim
    nim c --path:src tests/test_microtask_scheduler.nim
    nim c --path:src tests/test_on_complete_timing.nim
    nim c --path:src tests/test_nimcache_is_worktree_local.nim
    nim c --path:src tests/test_rs256.nim
    nim c -d:ssl --path:src tests/test_tls_peer_name.nim
    nim c --path:src tests/test_tls_peer_name_without_ssl.nim

build-js:
    nim js --path:src tests/test_platform_smoke.nim
    nim js --path:src tests/test_async_http.nim
    nim js --path:src tests/test_rs256.nim

test:
    repro test

test-native:
    nim c -r --path:src tests/test_backend_hook.nim
    nim c -r --path:src tests/test_platform_smoke.nim
    nim c -r --path:src tests/test_async_http.nim
    nim c -r --path:src tests/test_nimcache_is_worktree_local.nim
    nim c -r --path:src tests/test_rs256.nim
    # A bad `-d:nimEverywhereCryptoLib` must not be able to turn verification
    # off. The override is tried FIRST, so an override naming a file that does
    # not exist is the one way a caller could silently disable a signature
    # check; the same suite has to stay green through the fallback.
    nim c -r -d:nimEverywhereCryptoLib=/nonexistent/libcrypto.so.3 --path:src --nimcache:.nimcache/rs256-override tests/test_rs256.nim
    nim c -r -d:ssl --path:src tests/test_tls_peer_name.nim
    nim c -r --path:src tests/test_tls_peer_name_without_ssl.nim
    # `tls_peer_name` refuses, instead of skipping the name check, when OpenSSL
    # lacks a function it needs: one build per function, each treating that
    # one as missing.
    nim c -r -d:ssl -d:tlsPeerNameDrop=X509_VERIFY_PARAM_set1_host --path:src --nimcache:.nimcache/tls-peer-name-drop-X509_VERIFY_PARAM_set1_host tests/test_tls_peer_name_missing_function.nim
    nim c -r -d:ssl -d:tlsPeerNameDrop=X509_VERIFY_PARAM_set_hostflags --path:src --nimcache:.nimcache/tls-peer-name-drop-X509_VERIFY_PARAM_set_hostflags tests/test_tls_peer_name_missing_function.nim
    nim c -r -d:ssl -d:tlsPeerNameDrop=X509_VERIFY_PARAM_set1_ip_asc --path:src --nimcache:.nimcache/tls-peer-name-drop-X509_VERIFY_PARAM_set1_ip_asc tests/test_tls_peer_name_missing_function.nim
    nim c -r -d:ssl -d:tlsPeerNameDrop=CRYPTO_get_ex_new_index --path:src --nimcache:.nimcache/tls-peer-name-drop-CRYPTO_get_ex_new_index tests/test_tls_peer_name_missing_function.nim
    nim c -r -d:ssl -d:tlsPeerNameDrop=SSL_CTX_get0_param --path:src --nimcache:.nimcache/tls-peer-name-drop-SSL_CTX_get0_param tests/test_tls_peer_name_missing_function.nim
    nim c -r -d:ssl -d:tlsPeerNameDrop=SSL_get0_param --path:src --nimcache:.nimcache/tls-peer-name-drop-SSL_get0_param tests/test_tls_peer_name_missing_function.nim

test-js: test-browser-response test-browser-response-mutants test-http-projection
    bash tools/nim-js-test-gate.sh --path:src tests/test_backend_hook.nim
    bash tools/nim-js-test-gate.sh --path:src tests/test_platform_smoke.nim
    bash tools/nim-js-test-gate.sh --path:src tests/test_async_http.nim
    bash tools/nim-js-test-gate.sh --path:src tests/test_rs256.nim
    bash tools/nim-js-test-gate.sh --path:src tests/test_microtask_scheduler.nim
    bash tools/nim-js-test-gate.sh --path:src tests/test_on_complete_timing.nim
    bash tools/nim-js-test-gate.sh --path:src tests/test_js_timer_cancel.nim
    bash tools/nim-js-test-gate.sh --path:src tests/test_js_with_timeout.nim
    bash tools/nim-js-test-gate.sh --path:src tests/test_tls_peer_name_without_ssl.nim

# Async backend matrix — exercise async_compat + fake_time under each
# supported native backend (default/unset, asyncdispatch, chronos, none).
# The same source files compile and pass under every entry; switching
# only changes the underlying Future / sleep primitive.

test-async-default:
    nim c -r --path:src tests/test_async_backend.nim
    nim c -r --path:src tests/test_fake_time.nim
    nim c -r --path:src tests/test_async_http.nim
    nim c -r --path:src tests/test_on_complete_timing.nim

test-async-asyncdispatch:
    nim c -r -d:asyncBackend=asyncdispatch --path:src tests/test_async_backend.nim
    nim c -r -d:asyncBackend=asyncdispatch --path:src tests/test_fake_time.nim
    nim c -r -d:asyncBackend=asyncdispatch --path:src tests/test_async_http.nim
    nim c -r -d:asyncBackend=asyncdispatch --path:src tests/test_on_complete_timing.nim

# chronos may not be installed in every local dev environment. The
# preamble does a one-shot probe ("does this file compile with `import
# chronos`?") and skips with a printed warning if not. CI environments
# that install chronos explicitly will exercise this path.
test-async-chronos:
    @if nim check --hints:off -d:asyncBackend=chronos --path:src tests/test_async_backend.nim >/dev/null 2>&1; then \
      nim c -r -d:asyncBackend=chronos --path:src tests/test_async_backend.nim && \
      nim c -r -d:asyncBackend=chronos --path:src tests/test_fake_time.nim && \
      nim c -r -d:asyncBackend=chronos --path:src tests/test_async_http.nim && \
      nim c -r -d:asyncBackend=chronos --path:src tests/test_on_complete_timing.nim; \
    else \
      echo "[test-async-chronos] chronos not available on nimble path; skipping"; \
    fi

test-async-none:
    nim c -r -d:asyncBackend=none --path:src tests/test_fake_time.nim
    nim c -r -d:asyncBackend=none --path:src tests/test_async_backend.nim
    nim c -r -d:asyncBackend=none --path:src tests/test_async_http.nim
    nim c -r -d:asyncBackend=none --path:src tests/test_on_complete_timing.nim

test-async-matrix: test-async-nginx test-async-default test-async-asyncdispatch test-async-chronos test-async-none

# Time-facade matrix. Exercises the expanded time facade
# (monotonicNowMs, withTimeout, scheduleAt, scheduleEvery, cancelTimer)
# under every supported native backend. Mirrors the structure of
# `test-async-*` above; chronos is gated behind a `nim check` probe
# because it may not be installed in every local dev environment.

test-time-facade-default:
    nim c -r --path:src tests/test_time_facade.nim
    nim c -r --path:src tests/test_microtask_scheduler.nim

test-time-facade-asyncdispatch:
    nim c -r -d:asyncBackend=asyncdispatch --path:src tests/test_time_facade.nim
    nim c -r -d:asyncBackend=asyncdispatch --path:src tests/test_microtask_scheduler.nim

test-time-facade-chronos:
    @if nim check --hints:off -d:asyncBackend=chronos --path:src tests/test_time_facade.nim >/dev/null 2>&1; then \
      nim c -r -d:asyncBackend=chronos --path:src tests/test_time_facade.nim && \
      nim c -r -d:asyncBackend=chronos --path:src tests/test_microtask_scheduler.nim; \
    else \
      echo "[test-time-facade-chronos] chronos not available on nimble path; skipping"; \
    fi

test-time-facade-none:
    nim c -r -d:asyncBackend=none --path:src tests/test_time_facade.nim
    nim c -r -d:asyncBackend=none --path:src tests/test_microtask_scheduler.nim

test-time-matrix: test-time-facade-default test-time-facade-asyncdispatch test-time-facade-chronos test-time-facade-none

# chronos clock-injection-hook recipes.
#
# Local dev recipes; requires `~/metacraft/nim-chronos` clone on the
# `clock-injection-hook` branch. Not wired into the umbrella `test`
# target because the path override in `config.nims` points at the
# developer's machine — once the hook lands upstream, the override
# goes away and these recipes fold back into the default matrix.

test-time-chronos-hook:
    @if nim check --hints:off -d:asyncBackend=chronos -d:chronosClockHook --path:src tests/test_chronos_fake_clock.nim >/dev/null 2>&1; then \
      nim c -r -d:asyncBackend=chronos -d:chronosClockHook --path:src tests/test_chronos_fake_clock.nim; \
    else \
      echo "[test-time-chronos-hook] chronos hook not available; skipping"; \
    fi

# Re-run the existing time-facade suite under the chronos hook to prove
# no regressions when the hook is engaged.
test-time-facade-chronos-hook:
    @if nim check --hints:off -d:asyncBackend=chronos -d:chronosClockHook --path:src tests/test_time_facade.nim >/dev/null 2>&1; then \
      nim c -r -d:asyncBackend=chronos -d:chronosClockHook --path:src tests/test_time_facade.nim; \
    else \
      echo "[test-time-facade-chronos-hook] chronos hook not available; skipping"; \
    fi

# asyncdispatch clock-injection-hook recipes.
#
# Local dev recipes; requires `~/metacraft/codetracer-nim` clone on the
# `clock-injection-hook` branch (the Nim fork carrying the patched
# `lib/pure/asyncdispatch.nim`). The `--lib:` switch must be passed on
# the *command line* — see the `config.nims` comment for why it cannot
# be expressed as `switch("lib", ...)`. Not wired into the umbrella
# `test` target because the path is the developer's machine — once the
# hook lands upstream in Nim, the override goes away and these recipes
# fold back into the default matrix.

asyncdispatch_fork_lib := "/home/zahary/metacraft/codetracer-nim/lib"

test-time-asyncdispatch-hook:
    @if nim check --hints:off --lib:{{asyncdispatch_fork_lib}} -d:asyncBackend=asyncdispatch -d:asyncdispatchClockHook --path:src tests/test_asyncdispatch_fake_clock.nim >/dev/null 2>&1; then \
      nim c -r --lib:{{asyncdispatch_fork_lib}} -d:asyncBackend=asyncdispatch -d:asyncdispatchClockHook --path:src tests/test_asyncdispatch_fake_clock.nim; \
    else \
      echo "[test-time-asyncdispatch-hook] codetracer-nim fork unavailable or asyncdispatch hook not built; skipping"; \
    fi

# Re-run the existing time-facade suite under the asyncdispatch hook to
# prove no regressions when the hook is engaged.
test-time-facade-asyncdispatch-hook:
    @if nim check --hints:off --lib:{{asyncdispatch_fork_lib}} -d:asyncBackend=asyncdispatch -d:asyncdispatchClockHook --path:src tests/test_time_facade.nim >/dev/null 2>&1; then \
      nim c -r --lib:{{asyncdispatch_fork_lib}} -d:asyncBackend=asyncdispatch -d:asyncdispatchClockHook --path:src tests/test_time_facade.nim; \
    else \
      echo "[test-time-facade-asyncdispatch-hook] codetracer-nim fork unavailable or asyncdispatch hook not built; skipping"; \
    fi

lint: lint-nim lint-nix

lint-nim:
    nim check --path:src tests/test_platform_smoke.nim
    nim check --path:src tests/test_async_http.nim
    nim check --path:src tests/test_async_backend.nim
    nim check --path:src tests/test_fake_time.nim
    nim check --path:src tests/test_time_facade.nim
    nim check --path:src tests/test_microtask_scheduler.nim
    nim check --path:src tests/test_on_complete_timing.nim
    nim check -d:ssl --path:src tests/test_tls_peer_name.nim
    nim check --path:src tests/test_tls_peer_name_without_ssl.nim
    nim check -d:ssl -d:tlsPeerNameDrop=X509_VERIFY_PARAM_set1_host --path:src tests/test_tls_peer_name_missing_function.nim

lint-nix:
    nixfmt --check flake.nix

format: format-nim format-nix

# `src/nim_everywhere/tls_peer_name.nim` is left out: it is kept byte for
# byte the same as the copy other repositories carry.
format-nim:
    nimpretty src/nim_everywhere.nim $(ls src/nim_everywhere/*.nim | grep -v '/tls_peer_name\.nim$') tests/test_async_backend.nim tests/test_async_http.nim tests/test_fake_time.nim tests/test_platform_smoke.nim tests/test_time_facade.nim tests/test_microtask_scheduler.nim tests/test_on_complete_timing.nim tests/test_js_timer_cancel.nim tests/test_js_with_timeout.nim

format-nix:
    nixfmt flake.nix

bump-version version:
    sed -i "s/^version       = .*/version       = \"{{version}}\"/" nim_everywhere.nimble
    printf "%s\n" "{{version}}" > VERSION

# Entering the dev shell from another git repository must write nothing there.
# Runs `nix develop`, so it is not part of the in-shell test recipes.
test-dev-shell:
    bash tests/test_dev_shell_writes_nothing_elsewhere.sh
    bash tests/test_dev_shell_linked_worktree.sh

# The nginx worker pumps the same std dispatcher as asyncdispatch.
test-async-nginx:
    nim c -r -d:asyncBackend=nginx --path:src tests/test_async_backend.nim
    nim c -r -d:asyncBackend=nginx --path:src tests/test_fake_time.nim
    nim c -r -d:asyncBackend=nginx --path:src tests/test_time_facade.nim
    nim c -r -d:asyncBackend=nginx --path:src tests/test_backend_hook.nim
    nim c -r -d:asyncBackend=nginx --path:src tests/test_microtask_scheduler.nim
    nim c -r -d:asyncBackend=nginx --path:src tests/test_on_complete_timing.nim

# Native fetch/Response/stream integration in Node; Chromium consumer coverage
# exercises the same primitive beneath both buffered public facades.
test-browser-response:
    nim js --path:src tests/browser_response_fixture.nim
    node tests/test_browser_response.mjs
    nim js -d:isonimStrictNondet --path:src --out:tests/browser_response_fixture_strict.js tests/browser_response_fixture.nim
    RAW_RESPONSE_FIXTURE=tests/browser_response_fixture_strict.js node tests/test_browser_response.mjs
    nim js -d:unqualifiedRawResponse --path:src --out:tests/browser_response_fixture_legacy.js tests/browser_response_fixture.nim
    RAW_RESPONSE_FIXTURE=tests/browser_response_fixture_legacy.js node tests/test_browser_response.mjs
    bash tests/check_browser_response_strict.sh

test-browser-response-mutants:
    node tests/test_browser_response_mutations.mjs

# Full fixed HTTP composition must preserve the historical native Promise turns.
test-http-projection:
    nim js -d:extractedHttpComposition --path:src tests/http_projection_fixture.nim
    node tests/test_http_projection.mjs
    nim js -d:isonimStrictNondet -d:extractedHttpComposition --path:src --out:tests/http_projection_fixture_strict.js tests/http_projection_fixture.nim
    HTTP_PROJECTION_FIXTURE=tests/http_projection_fixture_strict.js node tests/test_http_projection.mjs
    bash tests/check_http_projection_effects.sh
    node tests/test_http_projection_mutations.mjs

# Compile the CI engine's real reader (the fleet Reprobuild pin) against the
# shipping lock. Needs adjacent metacraft-github-actions (pins/reprobuild.json)
# and Reprobuild Git checkouts, the latter containing the pinned revision
# (or --reprobuild <dir> with a source tree of that revision), and python3.
test-ci-engine-lock:
    python3 tests/test_ci_engine_reads_committed_lock.py

# The windows-x64 native Nim binding's tarball identity and store-root
# location check (.github/scripts/native-nim-tarball-identity.ps1), against
# fixtures: it must accept the reviewed layout and refuse a wrong digest and a
# reparse-point alias. Needs PowerShell 7 (`pwsh`) on PATH; on Linux without
# it: nix shell nixpkgs#powershell.
test-native-nim-binding:
    pwsh -NoProfile -NonInteractive -File tests/test_bind_selected_native_nim.ps1

# Run-Stage of the Windows ARM64 SDK provider (.github/scripts/
# windows-native-arm-sdk.ps1), on its own: a stage returns its stdout as one
# string and a failing stage throws. Needs PowerShell 7 (`pwsh`) on PATH; on
# Linux without it: nix shell nixpkgs#powershell.
test-arm-sdk-run-stage:
    pwsh -NoProfile -NonInteractive -File tests/test_windows_native_arm_sdk_run_stage.ps1

# How the ARM SDK provider hashes one tracked entry of the owning source:
# a symlink's target in Git's form, a regular file's bytes as they are.
test-arm-sdk-source-entry:
    pwsh -NoProfile -NonInteractive -File tests/test_windows_native_arm_sdk_source_entry.ps1
