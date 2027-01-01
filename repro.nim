## Reprobuild project file for nim-everywhere.
##
## **A leaf package.** nim-everywhere is a
## pure-Nim leaf library — the cross-target platform seams (native +
## JavaScript backends: async facade, time facade, HTTP transport,
## filesystem/clock/event-loop seams) that IsoNim apps and other Metacraft
## Nim repos consume. It has NO in-scope sibling build dependency of its
## own, so the ``uses:`` block is just the toolchain floor and there is no
## ``uses: "<sibling>"`` edge.
##
## A recipe that declares its toolchain floor and a typed test graph,
## modelled on the canonical ``runquota/repro.nim`` /
## ``codetracer-trace-format-nim/repro.nim`` /
## ``nim-stackable-hooks/repro.nim`` recipes:
##
## * Declares the upstream toolchain floor via ``uses:`` so consumers that
##   depend on this repo (via ``uses: "nim_everywhere"``) pick up the same
##   floor the nimble file's ``requires "nim >= 2.0.0"`` implies.
## * Declares ``library nim_everywhere`` so consumers can express a
##   workspace dependency on this repo. The importable surface is the
##   ``src/`` tree; consumers ``import nim_everywhere`` (the umbrella at
##   ``src/nim_everywhere.nim``) or the submodules under
##   ``src/nim_everywhere/`` directly.
## * Emits, per host-runnable test file under ``tests/``, a BUILD edge
##   (``buildNimUnittest.build``) that compiles ``build/test-bin/<stem>``
##   and an EXECUTE edge (``edge.testBinary.run``) that runs it — the
##   two-edge test template reprobuild's own ``repro.nim`` uses. The
##   BUILD halves collect into ``test-builds`` and the EXECUTE halves into
##   ``test`` so ``repro build test`` / ``repro test``
##   materialise the runnable closure.
##
## **``--path:src``.** Unlike ``nim-stackable-hooks`` (whose ``config.nims``
## runs ``switch("path", "src")``), this repo's ``config.nims`` does NOT
## add ``src`` to the module path — the repo's Justfile passes
## ``--path:src`` explicitly on every ``nim c`` line. So every BUILD edge
## here passes ``paths = @["src"]`` to reproduce that flag; without it
## ``import nim_everywhere`` does not resolve. (config.nims only carries
## the dev-time ``-d:chronosClockHook`` fork override, which is off in the
## standard build.)
##
## **What the graph runs: every leg of the old ``just build`` / ``just test``.**
## ``just build`` and ``just test`` are ``repro build`` and ``repro test``, so
## the graph carries each leg the recipes ran before that change (recorded
## from the Justfile at the flip, recipe by recipe). Legs that ran the same
## command twice (``test-native`` and ``test-async-default`` both run the
## default-backend ``test_async_http``) are one edge here.
##
##   * Native, default backend (``test-native``, ``test-async-default``,
##     ``test-time-facade-default``; ``build-native`` compiles the same
##     files): ``test_backend_hook``, ``test_platform_smoke``,
##     ``test_async_http``, ``test_nimcache_is_worktree_local``,
##     ``test_rs256``, ``test_async_backend``, ``test_fake_time``,
##     ``test_time_facade``, ``test_microtask_scheduler``,
##     ``test_on_complete_timing``. Plus ``test_rs256`` compiled with
##     ``-d:nimEverywhereCryptoLib=/nonexistent/libcrypto.so.3`` (a bad
##     override must not turn verification off). Plus
##     ``test_tls_peer_name_without_ssl``, ``test_tls_peer_name`` with
##     ``-d:ssl``, and ``test_tls_peer_name_missing_function`` once per
##     OpenSSL function in ``tlsPeerNameDrops``
##     (``-d:tlsPeerNameDrop=<function>``). Compiled for Windows ARM64,
##     these seven report their cases as NOT RUN (skipped), because
##     Reprobuild's openssl package has no build for it yet; the test
##     programs decide that themselves (``tests/openssl_not_run.nim``).
##   * Native ``-d:asyncBackend=`` matrix (``test-async-*``,
##     ``test-time-facade-*``): ``asyncdispatch`` and ``none`` run
##     ``test_async_backend``, ``test_fake_time``, ``test_async_http``,
##     ``test_time_facade``, ``test_microtask_scheduler`` and
##     ``test_on_complete_timing``; ``nginx`` runs ``test_async_backend``,
##     ``test_fake_time``, ``test_time_facade``, ``test_backend_hook``,
##     ``test_microtask_scheduler`` and ``test_on_complete_timing``.
##     Each point is its own binary (``build/test-bin/<stem>-<backend>``) with
##     its own nimcache, so no two points share intermediate files.
##   * ``chronos`` (``test-async-chronos``, ``test-time-facade-chronos``):
##     the recipes first probe whether ``import chronos`` resolves and skip
##     with a message when it does not. The edges run the same probe and the
##     same commands; they are not cacheable, because the verdict depends on
##     whether chronos is installed, which no declared input describes.
##   * JavaScript, compile-only (``build-js``): ``test_platform_smoke``,
##     ``test_async_http``, ``test_rs256`` for the browser target (no
##     ``-d:nodejs``).
##   * JavaScript, run under node (``test-js``): ``test_backend_hook``,
##     ``test_platform_smoke``, ``test_async_http``, ``test_rs256``,
##     ``test_microtask_scheduler``, ``test_on_complete_timing``,
##     ``test_js_timer_cancel``, ``test_js_with_timeout``,
##     ``test_tls_peer_name_without_ssl``. The recipe
##     runs ``nim js -r`` through ``tools/nim-js-test-gate.sh``; here one edge
##     compiles with ``-d:nodejs`` (what ``-r`` implies) and the next runs
##     ``node`` through ``tools/js-test-gate.sh``, the same verdict rules
##     (exit 0, no failure sentinel, at least one ``[OK]``).
##   * Browser response (``test-browser-response``,
##     ``test-browser-response-mutants``): the fixture in its three variants
##     (plain, ``-d:isonimStrictNondet``, ``-d:unqualifiedRawResponse``), each
##     run by ``tests/test_browser_response.mjs``; the strict-diagnostic guard
##     ``tests/check_browser_response_strict.sh``; the mutation runner.
##   * HTTP projection (``test-http-projection``): the fixture plain and
##     strict, each run by ``tests/test_http_projection.mjs``; the effect check
##     ``tests/check_http_projection_effects.sh``; the mutation runner.
##
## Not in the graph, as before: the clock-injection-hook recipes (below) and
## ``test-ci-engine-lock`` / ``test-dev-shell``, which ``just test`` never ran.
##
## **Dev-only clock-injection-hook tests.**
##
##   * ``test_asyncdispatch_fake_clock`` and ``test_chronos_fake_clock`` are
##     DEV-ONLY clock-injection-hook tests. Each opens with a hard
##     ``{.fatal.}`` unless a special define is set —
##     ``-d:asyncdispatchClockHook`` / ``-d:chronosClockHook`` respectively —
##     AND each additionally requires a DEVELOPER-LOCAL compiler/library
##     fork redirect that is NOT part of the reprobuild build environment:
##     the asyncdispatch hook needs ``--lib:`` pointed at a local
##     ``codetracer-nim`` stdlib clone (which ``config.nims`` explicitly
##     documents CANNOT be set from config — the Justfile passes it on the
##     command line), and the chronos hook needs ``config.nims``'s
##     ``switch("path", "~/metacraft/nim-chronos")`` fork override, active
##     only under ``-d:chronosClockHook``. Both files' own docstrings state
##     the umbrella ``just test`` does NOT include them "because the path
##     points at a developer's local clone". They are therefore gated at
##     extraction on their opt-in define (``when defined(asyncdispatchClockHook)``
##     / ``when defined(chronosClockHook)``) — neither define is set in the
##     standard build, so both edges are simply absent from the graph here.
##     This mirrors the file's own gate: without the define the file is a
##     compile-time ``{.fatal.}``, so an ungated edge would fail to build,
##     and even with the define it is unbuildable without the local fork.
##
## **Tool provisioning.** ``defaultToolProvisioning "path"`` matches the
## canonical recipes: the nix dev shell puts ``nim`` + ``gcc`` on ``PATH``,
## so the weak-local PATH resolver is the right default. Without it
## ``repro build`` refuses to run with "typed tool provisioning is required
## for uses declarations".

import repro_project_dsl
import repro_dsl_stdlib/foreign_env

# ``ct_test_nim_unittest`` supplies the ``buildNimUnittest.build(...)``
# typed-tool used by every test BUILD edge below, and the
# ``edge.testBinary.run(...)`` UFCS dispatch for the EXECUTE edges. It
# re-exports ``repro_project_dsl`` so the import order is unimportant.
#
# Note: like the other leaf recipes this file does NOT import
# ``ct_test_runner_install`` — that module is engine-coupled and lives at
# reprobuild's repo root, importable only from reprobuild's own project
# extraction. Without it the execute edges route through the engine's
# default direct-binary runner (run the binary, key on exit status), which
# is exactly the exit-0 verification this corpus needs; the Nim
# ``unittest`` harness prints per-suite results and exits non-zero on
# failure.
import ct_test_nim_unittest
import repro_dsl_stdlib/packages/sh as sh
import repro_dsl_stdlib/nixpkgs_pin

# The C compiler ``nim c`` shells out to on this host (see ``uses:``).
const cBackend =
  when defined(macosx) or (defined(windows) and defined(arm64)): "clang"
  else: "gcc"

const nodeTool = "nimEverywhereNode"
  ## The ``node`` every JavaScript leg runs: the project package declared at
  ## the end of this file, named by its selector so no action can pick up a
  ## second ``node``.

proc withTools(action: BuildActionDef;
               tools: openArray[string]): BuildActionDef =
  ## Names the executables a script edge runs, so tool provisioning puts the
  ## declared ones on its PATH and their identities are part of the edge,
  ## instead of whatever the ambient PATH holds.
  appendRegisteredActionToolIdentityRefs(action.id, @tools)
  action

type
  NimEverywhereTestSpec = object
    ## One entry per test file. ``source`` is the repo-relative ``.nim``
    ## path; ``binary`` is the ``build/test-bin/<stem>`` output.
    source: string
    binary: string

  NativeLeg = object
    ## One native ``nim c -r`` leg of ``just test``: a test file compiled with
    ## ``defines`` into its own binary. ``variant`` names the matrix point; it
    ## suffixes the binary (and so the nimcache) and the action ids, and is
    ## empty for the default backend.
    stem: string
    variant: string
    defines: seq[string]

proc defaultLeg(stem: string): NativeLeg =
  NativeLeg(stem: stem)

proc backendLeg(stem, backend: string): NativeLeg =
  NativeLeg(stem: stem, variant: backend,
    defines: @["asyncBackend=" & backend])

const
  defaultBackendStems = [
    # test-native, test-async-default, test-time-facade-default.
    "test_backend_hook", "test_platform_smoke", "test_async_http",
    "test_nimcache_is_worktree_local", "test_rs256", "test_async_backend",
    "test_fake_time", "test_time_facade", "test_microtask_scheduler",
    "test_on_complete_timing", "test_tls_peer_name_without_ssl"]
  tlsPeerNameDrops = [
    # test-native: `tls_peer_name` refuses, instead of skipping the name
    # check, when OpenSSL lacks a function it needs. One build per function.
    "X509_VERIFY_PARAM_set1_host", "X509_VERIFY_PARAM_set_hostflags",
    "X509_VERIFY_PARAM_set1_ip_asc", "CRYPTO_get_ex_new_index",
    "SSL_CTX_get0_param", "SSL_get0_param"]
  asyncdispatchStems = [
    # test-async-asyncdispatch, test-time-facade-asyncdispatch.
    "test_async_backend", "test_fake_time", "test_async_http",
    "test_time_facade", "test_microtask_scheduler", "test_on_complete_timing"]
  noneBackendStems = [
    # test-async-none, test-time-facade-none.
    "test_fake_time", "test_async_backend", "test_async_http",
    "test_time_facade", "test_microtask_scheduler", "test_on_complete_timing"]
  nginxBackendStems = [
    # test-async-nginx.
    "test_async_backend", "test_fake_time", "test_time_facade",
    "test_backend_hook", "test_microtask_scheduler", "test_on_complete_timing"]
  chronosStems = [
    # test-async-chronos (the first four), test-time-facade-chronos (the
    # rest).
    "test_async_backend", "test_fake_time", "test_async_http",
    "test_on_complete_timing", "test_time_facade", "test_microtask_scheduler"]
  jsBrowserBuildStems = [
    # build-js: compile-only, browser target.
    "test_platform_smoke", "test_async_http", "test_rs256"]
  jsNodeTestStems = [
    # test-js: run under node through the JS gate.
    "test_backend_hook", "test_platform_smoke", "test_async_http",
    "test_rs256", "test_microtask_scheduler", "test_on_complete_timing",
    "test_js_timer_cancel", "test_js_with_timeout",
    "test_tls_peer_name_without_ssl"]

proc nativeLegs(): seq[NativeLeg] =
  for stem in defaultBackendStems:
    result.add(defaultLeg(stem))
  # test-native: a bad `-d:nimEverywhereCryptoLib` must not be able to turn
  # signature verification off; the same suite stays green through the
  # fallback.
  result.add(NativeLeg(stem: "test_rs256", variant: "crypto-override",
    defines: @["nimEverywhereCryptoLib=/nonexistent/libcrypto.so.3"]))
  # test-native: `tls_peer_name` is built only with `-d:ssl`.
  result.add(NativeLeg(stem: "test_tls_peer_name", defines: @["ssl"]))
  for fn in tlsPeerNameDrops:
    result.add(NativeLeg(stem: "test_tls_peer_name_missing_function",
      variant: "drop-" & fn, defines: @["ssl", "tlsPeerNameDrop=" & fn]))
  for stem in asyncdispatchStems:
    result.add(backendLeg(stem, "asyncdispatch"))
  for stem in noneBackendStems:
    result.add(backendLeg(stem, "none"))
  for stem in nginxBackendStems:
    result.add(backendLeg(stem, "nginx"))

const asyncdispatchHookTestSpecs: seq[NimEverywhereTestSpec] = @[
  # ``test_asyncdispatch_fake_clock`` opens with a ``{.fatal.}`` unless
  # ``-d:asyncdispatchClockHook`` (and ``asyncBackend`` in
  # ``["", "asyncdispatch"]``) is set, and additionally needs a ``--lib:``
  # redirect to a developer-local ``codetracer-nim`` stdlib fork. Gated on
  # the opt-in define; absent from the standard-build graph.
  NimEverywhereTestSpec(source: "tests/test_asyncdispatch_fake_clock.nim",
    binary: "build/test-bin/test_asyncdispatch_fake_clock"),
]

const chronosHookTestSpecs: seq[NimEverywhereTestSpec] = @[
  # ``test_chronos_fake_clock`` opens with a ``{.fatal.}`` unless
  # ``-d:chronosClockHook`` (and ``asyncBackend == "chronos"``) is set, and
  # additionally needs ``config.nims``'s local ``nim-chronos`` fork path
  # override. Gated on the opt-in define; absent from the standard-build
  # graph.
  NimEverywhereTestSpec(source: "tests/test_chronos_fake_clock.nim",
    binary: "build/test-bin/test_chronos_fake_clock"),
]

proc chronosProbeCommand(stems: openArray[string]; label: string): string =
  ## The body of the Justfile's ``test-async-chronos`` /
  ## ``test-time-facade-chronos``: probe whether chronos resolves (with
  ## ``nim check`` on the first file, as the recipes do), run every file under
  ## ``-d:asyncBackend=chronos`` when it does, and skip with the recipe's
  ## message when it does not. Binaries and nimcaches go to a temporary
  ## directory: on a host without chronos nothing is produced, so they cannot
  ## be declared outputs of the edge.
  ##
  ## Stricter than the recipe in one way: the recipe skipped on ANY failing
  ## probe, so a compile error under the chronos backend read as "chronos not
  ## available". Here the probe skips only when nim reports that it cannot
  ## open the ``chronos`` module; any other failure prints the diagnostics
  ## and fails the edge.
  result = "set -eu; work=$(mktemp -d); trap 'rm -rf \"$work\"' EXIT; " &
    "if nim check --hints:off -d:asyncBackend=chronos --path:src tests/" &
    stems[0] & ".nim >\"$work/probe.log\" 2>&1; then "
  for stem in stems:
    result.add("nim c -r -d:asyncBackend=chronos --path:src" &
      " --nimcache:\"$work/nimcache-" & stem & "\"" &
      " --out:\"$work/" & stem & "\" tests/" & stem & ".nim; ")
  result.add("elif grep -q 'Error: cannot open file: chronos$' \"$work/probe.log\"; " &
    "then echo \"[" & label &
    "] chronos not available on nimble path; skipping\"; " &
    "else cat \"$work/probe.log\" >&2; exit 1; fi")

package nim_everywhere:
  devEnv:
    when not defined(windows):
      useFlakeDevShell()

  defaultToolProvisioning "path"

  uses:
    # Toolchain floor — the PATH-resolvable binaries the build needs.
    # ``nim`` compiles every test binary (the ``buildNimUnittest.build``
    # edges below); ``gcc`` is the C back-end ``nim c`` shells out to.
    # Mirrors the nimble file's ``requires "nim >= 2.0.0"`` (the nix dev
    # shell furnishes a 2.2.x toolchain). Sufficient for the path-mode
    # resolver under ``nix develop``.
    "nim >=2.0 <3.0"
    when defined(macosx) or (defined(windows) and defined(arm64)):
      "clang >=14"
    else:
      "gcc >=12"
    # ``node`` runs the JavaScript legs (the ``nim js`` test programs and the
    # ``.mjs`` fixture runners); ``bash`` runs the JS gate and the guard
    # scripts; ``sh`` is the shell of the ``sh.shell`` edges. ``node`` comes
    # from the project package ``nimEverywhereNode`` (end of this file), which
    # explains the Node 24 floor.
    "nimEverywhereNode >=24"
    "bash >=4"
    "sh"
    # ``rs256`` loads libcrypto at run time by its soname, and its test
    # requires it on Linux; the ``tls_peer_name`` tests link and load
    # libssl and libcrypto. Naming ``openssl`` on those run edges puts the
    # package's library directory on their loader path. (``nim c -r`` used
    # to find it only because the nixpkgs ``nim`` wrapper exports openssl's
    # ``lib`` on ``LD_LIBRARY_PATH`` to the program it runs.)
    "openssl"

  # Library declaration — the ``src/`` tree is importable when this
  # package is consumed via ``uses: "nim_everywhere"``. The umbrella is
  # ``src/nim_everywhere.nim``; consumers may also import the submodules
  # under ``src/nim_everywhere/`` directly.
  library nim_everywhere

  build:
    # Reprobuild's two-edge test template: one
    # compile-only BUILD edge + one EXECUTE edge per leg. BUILD halves
    # collect into ``test-builds``; EXECUTE halves collect into ``test`` so
    # ``repro test`` materialises the runnable closure (each execute edge
    # transitively depends on its build edge). ``paths = @["src"]``
    # reproduces the repo's ``--path:src`` (this repo's ``config.nims`` does
    # NOT add it).
    var testBuildActions: seq[BuildActionDef] = @[]
    var testExecuteActions: seq[BuildActionDef] = @[]
    # Inputs every JS and script edge reads besides its own files.
    let srcInputs = @["src", "nim_everywhere.nimble", "config.nims"]

    proc emitNativeLeg(source, binary, actionSuffix: string;
                       defines: seq[string];
                       buildActions, executeActions: var seq[BuildActionDef]) =
      let edge = buildNimUnittest.build(
        source = source,
        binary = binary,
        defines = defines,
        paths = @["src"],
        actionId = "nim_everywhere.test_build." & actionSuffix)
      # Nim invokes its platform C backend; name it on this actual compile
      # action so action-scoped tool provisioning includes its executable.
      appendRegisteredActionToolIdentityRefs(edge.action.id, [cBackend])
      buildActions.add(edge.action)
      # ``registerImplicitName = false`` because the BUILD edge already
      # owns the binary basename as the implicit target name; the explicit
      # ``actionId`` is the execute edge's selector (mirrors reprobuild's
      # ``repro.nim`` two-edge shape).
      let executeEdge = edge.testBinary.run(
        actionId = "nim_everywhere.test_execute." & actionSuffix,
        registerImplicitName = false)
      if source == "tests/test_nimcache_is_worktree_local.nim":
        # The test probes the real compiler (``nim dump``) at run time.
        appendRegisteredActionToolIdentityRefs(executeEdge.id, ["nim"])
      if source == "tests/test_rs256.nim":
        # The libcrypto ``rs256`` dlopens (see ``uses:``).
        appendRegisteredActionToolIdentityRefs(executeEdge.id, ["openssl"])
      if "ssl" in defines:
        # ``-d:ssl`` links libssl and libcrypto, and ``tls_peer_name`` also
        # loads them at run time (see ``uses:``): both edges name the
        # package.
        appendRegisteredActionToolIdentityRefs(edge.action.id, ["openssl"])
        appendRegisteredActionToolIdentityRefs(executeEdge.id, ["openssl"])
      executeActions.add(executeEdge)

    # --- Native legs: default backend, crypto override, backend matrix ----
    for leg in nativeLegs():
      let suffix =
        if leg.variant.len > 0: leg.stem & "-" & leg.variant
        else: leg.stem
      emitNativeLeg("tests/" & leg.stem & ".nim",
        "build/test-bin/" & suffix, suffix, leg.defines,
        testBuildActions, testExecuteActions)

    # --- chronos backend: probe, then run or skip (see the header) --------
    testExecuteActions.add(sh.shell(
      command = chronosProbeCommand(chronosStems[0 .. 3], "test-async-chronos"),
      actionId = "nim_everywhere.test_execute.async-chronos",
      cacheable = false,
      extraInputs = srcInputs & @["tests"]).withTools(
        ["nim", cBackend, "grep", "cat", "mktemp", "rm"]))
    testExecuteActions.add(sh.shell(
      command = chronosProbeCommand(chronosStems[4 .. ^1],
        "test-time-facade-chronos"),
      actionId = "nim_everywhere.test_execute.time-facade-chronos",
      cacheable = false,
      extraInputs = srcInputs & @["tests"]).withTools(
        ["nim", cBackend, "grep", "cat", "mktemp", "rm"]))

    # --- JavaScript: build-js (browser target, compile-only) --------------
    for stem in jsBrowserBuildStems:
      testBuildActions.add(nim.js(
        source = "tests/" & stem & ".nim",
        # ``.browser.js``: the implicit target name is the output basename,
        # and the node legs below emit ``<stem>.js`` for some of the same
        # stems.
        output = "build/js/" & stem & ".browser.js",
        paths = @["src"],
        actionId = "nim_everywhere.js_build." & stem,
        extraInputs = srcInputs))

    # --- JavaScript: test-js (run under node through the JS gate) ---------
    # ``nim js -r`` implies ``-d:nodejs``; without it a failing ``unittest``'s
    # ``quit(1)`` is a no-op in the emitted JS, so the compile edge adds it.
    # The gate still checks the output sentinels, exactly as the recipe's
    # gate does.
    for stem in jsNodeTestStems:
      let jsOut = "build/js-test/" & stem & ".js"
      let buildEdge = nim.js(
        source = "tests/" & stem & ".nim",
        output = jsOut,
        defines = @["nodejs"],
        paths = @["src"],
        actionId = "nim_everywhere.js_test_build." & stem,
        extraInputs = srcInputs)
      testBuildActions.add(buildEdge)
      testExecuteActions.add(sh.shell(
        command = "bash tools/js-test-gate.sh node " & jsOut,
        actionId = "nim_everywhere.js_test_execute." & stem,
        after = @[buildEdge],
        extraInputs = @[jsOut, "tools/js-test-gate.sh"]).withTools(
          ["bash", nodeTool, "grep", "tee", "mktemp", "rm"]))

    # --- JavaScript fixtures driven by .mjs runners -----------------------
    proc fixtureEdge(source, output, stem: string;
                     defines: seq[string]): BuildActionDef =
      nim.js(source = source, output = output, defines = defines,
        paths = @["src"], actionId = "nim_everywhere.js_fixture." & stem,
        extraInputs = srcInputs)

    proc scriptEdge(command, stem: string; after: seq[BuildActionDef];
                    inputs: seq[string]): BuildActionDef =
      ## The runners are node programs; the guard scripts are bash; the
      ## guards and both mutation runners compile probes with ``nim js``
      ## themselves. One tool set covers all of them.
      sh.shell(command = command,
        actionId = "nim_everywhere.js_script_execute." & stem,
        after = after, extraInputs = inputs).withTools(
          [nodeTool, "nim", "bash", "grep", "mktemp", "rm", "dirname"])

    # test-browser-response: three fixture variants, each run by the same
    # runner (the recipe's first run reads the default fixture path; here
    # every run names its fixture through the runner's environment variable).
    let browserRunner = "tests/test_browser_response.mjs"
    for (stem, defines) in [
        ("browser_response_fixture", newSeq[string]()),
        ("browser_response_fixture_strict", @["isonimStrictNondet"]),
        ("browser_response_fixture_legacy", @["unqualifiedRawResponse"])]:
      let output = "build/js/" & stem & ".js"
      let fixture = fixtureEdge("tests/browser_response_fixture.nim", output,
        stem, defines)
      testBuildActions.add(fixture)
      testExecuteActions.add(scriptEdge(
        "RAW_RESPONSE_FIXTURE=" & output & " node " & browserRunner,
        stem, @[fixture], @[output, browserRunner]))
    testExecuteActions.add(scriptEdge(
      "bash tests/check_browser_response_strict.sh",
      "check_browser_response_strict", @[],
      srcInputs & @["tests/check_browser_response_strict.sh",
        "tests/browser_response_fixture.nim"]))
    # test-browser-response-mutants
    testExecuteActions.add(scriptEdge(
      "node tests/test_browser_response_mutations.mjs",
      "browser_response_mutations", @[],
      srcInputs & @["tests/test_browser_response_mutations.mjs",
        "tests/browser_response_fixture.nim", browserRunner]))

    # test-http-projection: plain and strict fixtures, the effect check and
    # the mutation runner.
    let projectionRunner = "tests/test_http_projection.mjs"
    let projectionRunnerInputs = @[projectionRunner,
      "tests/http_projection_sample.mjs", "tests/oracles"]
    for (stem, defines) in [
        ("http_projection_fixture", @["extractedHttpComposition"]),
        ("http_projection_fixture_strict",
          @["isonimStrictNondet", "extractedHttpComposition"])]:
      let output = "build/js/" & stem & ".js"
      let fixture = fixtureEdge("tests/http_projection_fixture.nim", output,
        stem, defines)
      testBuildActions.add(fixture)
      testExecuteActions.add(scriptEdge(
        "HTTP_PROJECTION_FIXTURE=" & output & " node " & projectionRunner,
        stem, @[fixture], @[output] & projectionRunnerInputs))
    testExecuteActions.add(scriptEdge(
      "bash tests/check_http_projection_effects.sh",
      "check_http_projection_effects", @[],
      srcInputs & @["tests/check_http_projection_effects.sh",
        "tests/check_http_projection_effects.mjs",
        "tests/http_projection_fixture.nim"]))
    testExecuteActions.add(scriptEdge(
      "node tests/test_http_projection_mutations.mjs",
      "http_projection_mutations", @[],
      srcInputs & @["tests/test_http_projection_mutations.mjs",
        "tests/http_projection_fixture.nim"] & projectionRunnerInputs))

    # Dev-only clock-injection-hook tests — gated at extraction on their
    # opt-in define so they never enter the graph in the standard build
    # (each is a compile-time ``{.fatal.}`` without its define, and even
    # with it needs a developer-local compiler/library fork redirect that
    # is not part of the reprobuild build environment).
    when defined(asyncdispatchClockHook):
      for spec in asyncdispatchHookTestSpecs:
        emitNativeLeg(spec.source, spec.binary,
          "test_asyncdispatch_fake_clock", @[],
          testBuildActions, testExecuteActions)

    when defined(chronosClockHook):
      for spec in chronosHookTestSpecs:
        emitNativeLeg(spec.source, spec.binary,
          "test_chronos_fake_clock", @[],
          testBuildActions, testExecuteActions)

    discard collect("test", testExecuteActions)
    discard collect("test-builds", testBuildActions)

# Node 24, for every JavaScript leg of the graph.
#
# ``tests/oracles/http_projection_80d4.json`` records the order in which Node
# 24 runs Promise turns, and the two HTTP-projection fixture runs
# (``nim_everywhere.js_script_execute.http_projection_fixture`` and
# ``..._strict``) compare against it: they pass under every Node 24 measured
# (24.11.1 to 24.21.0) and fail under every Node 20 and 22. So the floor is
# 24, not the 20 the other legs would accept.
#
# The stdlib ``node`` package cannot be used for that floor yet: its only Nix
# arm is ``nixpkgs#nodejs``, which is Node 22 at the canonical nixpkgs pin, so
# ``uses: "node >=24"`` would be refused under ``--tool-provisioning=nix``
# while every other mode realizes Node 24 (reprobuild-pm
# issues/2026-12-06-the-node-package-realizes-node-22-in-nix-mode-and-node-24-everywhere-else.md).
# Once the fleet's reprobuild pin carries the stdlib fix, delete this package
# and go back to ``uses: "node >=24"``.
#
# ``executable nimEverywhereNode: name: "node"`` makes ``node`` the program
# every mode looks for: nix mode takes ``bin/node`` from the realized store
# path, and path mode (the flake dev shell, and the Node that
# ``.github/scripts/setup-native-node.ps1`` installs on Windows) looks up
# ``node`` on PATH. Both modes hold its ``--version`` to the ``>=24`` range.
package nimEverywhereNode:
  provisioning:
    nixPackage "nixpkgs#nodejs_24", executablePath = "bin/node",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

  executable nimEverywhereNode:
    name: "node"
