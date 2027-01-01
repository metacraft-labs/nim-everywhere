## For the test programs whose cases need OpenSSL linked in
## (`test_tls_peer_name`, `test_tls_peer_name_missing_function`): where that
## cannot be done yet, they report their cases as not run instead.
##
## The decision is made here, in the test program, because only the compiler
## that builds the test knows for certain which platform the program is for.
## On the Windows ARM64 CI leg the build recipe is evaluated by an x64 engine
## under emulation, while the tests are compiled by a native ARM64 Nim.

# `reportNotRun` expands `suite` and `test` where it is called, and they need
# the rest of `unittest` there.
import std/unittest
export unittest

const opensslUnavailable* = defined(windows) and defined(arm64)
  ## True where the test programs cannot link OpenSSL: Windows ARM64, for
  ## which Reprobuild's openssl package has no build yet. The cases then are
  ## not compiled at all, so nothing of OpenSSL is imported or linked.

template reportNotRun*(program: string) =
  ## One skipped case standing for every case of `program`, with the reason.
  ## The test runner counts it as skipped, never as passed.
  suite program:
    test "every case (NOT RUN)":
      echo "NOT RUN: ", program, " needs OpenSSL linked in, and Reprobuild's ",
        "openssl package has no build for Windows ARM64 yet"
      skip()
