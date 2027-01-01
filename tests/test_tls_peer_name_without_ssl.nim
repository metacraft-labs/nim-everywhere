## `nim_everywhere/tls_peer_name` without `-d:ssl` (and on the JavaScript
## backend) declares nothing, so a program that imports it unconditionally
## still builds, and no TLS client can be given a context from it there.
##
## No mocks: this only compiles the module the way such a program does.

when defined(ssl):
  {.error: "build test_tls_peer_name_without_ssl without -d:ssl".}

import std/unittest
import nim_everywhere/tls_peer_name {.all.}

suite "tls_peer_name without -d:ssl":
  test "the module declares nothing":
    check not declared(bindPeerName)
    check not declared(expectPeerName)
    check not declared(hostBoundContext)
    check not declared(contextForUrl)
    check not declared(PeerNameError)
    check not declared(MaxBoundHosts)
    check not declared(checkedName)
