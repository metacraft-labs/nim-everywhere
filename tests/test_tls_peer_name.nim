## `nim_everywhere/tls_peer_name`: a TLS client accepts only a certificate
## that names the host it was given, checked by OpenSSL during the handshake.
##
## No mocks. Each handshake is a real TLS server on loopback (`std/net`,
## OpenSSL) in a thread, presenting a certificate from a throwaway CA this
## test makes in its own temporary directory (`throwaway_tls`). Every client
## context trusts only that CA file, so the host's certificate store is never
## read. The client always connects to 127.0.0.1 and does the handshake
## itself (`SSL_connect`), never through a `std/net` call that checks a name
## of its own, so the name under test is the only one checked. The DNS names
## in the certificates (`*.example.test`, RFC 2606) are never resolved.
##
## A refused handshake is told apart from any other failure by OpenSSL's
## verification result: `X509_V_ERR_HOSTNAME_MISMATCH` for a name and
## `X509_V_ERR_IP_ADDRESS_MISMATCH` for an address
## (https://docs.openssl.org/3.0/man3/X509_STORE_CTX_get_error/). The server
## records whether its side of the handshake finished and whether the probe
## line the client sends after it arrived, so an accepted handshake is shown
## to carry data and a refused one to carry none.
##
## Matching rules checked (RFC 6125 § 6.4, RFC 2818 § 3.1):
##   - a DNS name against the certificate's DNS names, without regard to case;
##     the subject's common name only when there are none;
##   - a wildcard covers one whole left-most label, never a partial label;
##   - an address only against the certificate's IP address entries;
##   - one trailing dot of a name is dropped;
##   - names a resolver might read as an address, and malformed names, are
##     refused before any context is made.

when not defined(ssl):
  {.error: "test_tls_peer_name needs -d:ssl".}

import std/[asyncdispatch, asyncnet, atomics, net, openssl, os, tempfiles,
  unittest]
import nim_everywhere/tls_peer_name
import ./throwaway_tls

const
  HostnameMismatch = 62   ## X509_V_ERR_HOSTNAME_MISMATCH
  IpAddressMismatch = 64  ## X509_V_ERR_IP_ADDRESS_MISMATCH
  Probe = "probe-after-handshake"

type
  Seen = ref object
    accepted: Atomic[bool]   ## a TCP connection reached the server
    handshook: Atomic[bool]  ## the server's side of the TLS handshake finished
    probeSeen: Atomic[bool]  ## the client's probe line arrived
    stopping: Atomic[bool]   ## `stop` is releasing the accept: that is no client
  ServerArgs = tuple[listener: Socket; identity: ServerIdentity; seen: Seen]
  Server = object
    listener: Socket
    port: Port
    seen: Seen
    thread: Thread[ServerArgs]
  Outcome = object
    accepted: bool  ## the client's handshake finished and the probe was sent
    verify: int     ## OpenSSL's verification result for the connection
    error: string
    seen: Seen

proc serveOnce(args: ServerArgs) {.thread.} =
  ## Accepts one connection, completes TLS as the server presenting
  ## `identity`, and reads one line.
  var peer: Socket
  args.listener.accept(peer)
  if args.seen.stopping.load():
    peer.close()
    return
  args.seen.accepted.store(true)
  defer: peer.close()
  let ctx = newContext(verifyMode = CVerifyNone,
    certFile = args.identity.certFile, keyFile = args.identity.keyFile)
  defer: ctx.destroyContext()
  try:
    ctx.wrapConnectedSocket(peer, handshakeAsServer)
  except CatchableError:
    return # the client refused the certificate
  args.seen.handshook.store(true)
  try:
    if peer.recvLine(timeout = 5000) == Probe:
      args.seen.probeSeen.store(true)
  except CatchableError:
    discard

proc start(s: var Server; identity: ServerIdentity) =
  s.listener = newSocket()
  s.listener.bindAddr(Port(0), "127.0.0.1")
  s.listener.listen()
  s.port = s.listener.getLocalAddr()[1]
  s.seen = Seen()
  createThread(s.thread, serveOnce, (s.listener, identity, s.seen))

proc stop(s: var Server) =
  if not s.seen.accepted.load():
    # No client came: release the server's accept.
    s.seen.stopping.store(true)
    let poke = newSocket()
    try: poke.connect("127.0.0.1", s.port) except CatchableError: discard
    poke.close()
  joinThread(s.thread)
  s.listener.close()

proc talk(ctx: SslContext; identity: ServerIdentity; expect = ""): Outcome =
  ## One handshake with `ctx` against a server presenting `identity`. With
  ## `expect`, the name is set on this connection only (`expectPeerName`).
  var server: Server
  server.start(identity)
  result.seen = server.seen
  let sock = newSocket()
  try:
    try:
      sock.connect("127.0.0.1", server.port)  # plain TCP: no name is checked here
      ctx.wrapSocket(sock)
      if expect.len > 0 and not expectPeerName(sock.sslHandle, expect):
        result.error = "expectPeerName refused " & expect
      else:
        ErrClearError()
        let rc = SSL_connect(sock.sslHandle)
        result.verify = SSL_get_verify_result(sock.sslHandle)
        if rc == 1:
          sock.send(Probe & "\r\n")
          result.accepted = true
        else:
          result.error = "the handshake failed"
    except CatchableError as e:
      result.error = e.msg
  finally:
    sock.close()
    server.stop()

proc talkAsync(ctx: SslContext; identity: ServerIdentity; expect: string): Outcome =
  ## `talk` through `std/asyncnet`, the name set with
  ## `expectPeerName(AsyncSocket, ...)`.
  var server: Server
  server.start(identity)
  result.seen = server.seen
  let sock = newAsyncSocket()
  try:
    try:
      ctx.wrapSocket(sock)
      if not expectPeerName(sock, expect):
        result.error = "expectPeerName refused " & expect
      else:
        try:
          waitFor sock.connect("127.0.0.1", server.port)
        finally:
          result.verify = SSL_get_verify_result(sock.sslHandle)
        waitFor sock.send(Probe & "\r\n")
        result.accepted = true
    except CatchableError as e:
      result.error = e.msg
  finally:
    sock.close()
    server.stop()

proc refusalText(host, problem: string): string =
  "cannot check that a TLS server's certificate names " & host & ": " & problem

proc bindRefusal(ctx: SslContext; host: string): string =
  ## "" when `ctx` was bound to `host`, else the refusal's message.
  try:
    bindPeerName(ctx, host)
    ""
  except PeerNameError as e:
    e.msg

var dir, caPath, caCopyPath: string
var trusted, untrusted: Issuer
var exact, wildcard, partialWildcard, cnOnly, cnAndSan, ipv4, ipv6, dnsSpellsIp,
  otherCa: ServerIdentity

proc contextRefusal(host: string): string =
  ## "" when `hostBoundContext(host, caPath)` gave a context, else the
  ## refusal's message.
  try:
    discard hostBoundContext(host, caPath)
    ""
  except PeerNameError as e:
    e.msg

proc bound(host: string): SslContext = hostBoundContext(host, caPath)

proc bindInThread(args: (SslContext, ptr Atomic[int])) {.thread.} =
  ## Binds the context to a.example.test in this thread: 1 when bound, 2
  ## when refused.
  try:
    bindPeerName(args[0], "a.example.test")
    args[1][].store(1)
  except PeerNameError:
    args[1][].store(2)

proc fillToTheLimit(args: (string, ptr Atomic[int])) {.thread.} =
  ## In a thread of its own, takes `MaxBoundHosts` contexts for the CA file
  ## `args[0]`, then asks for one more. Stores 1 when that one was refused as
  ## expected, 2 when it was not refused, 3 when refused with another
  ## message, 4 when one below the limit was refused.
  for i in 0 ..< MaxBoundHosts:
    try:
      discard hostBoundContext("h" & $i & ".example.test", args[0])
    except PeerNameError:
      args[1][].store(4)
      return
  let next = "h" & $MaxBoundHosts & ".example.test"
  try:
    discard hostBoundContext(next, args[0])
    args[1][].store(2)
  except PeerNameError as e:
    if e.msg == refusalText(next, "this thread has contexts for " &
        $MaxBoundHosts & " hosts and CA files already"):
      args[1][].store(1)
    else:
      args[1][].store(3)

proc verifyingContext(): SslContext =
  ## A context of the caller's own: verifies peers against the throwaway CA,
  ## bound to no host.
  newContext(verifyMode = CVerifyPeer, caFile = caPath)

dir = createTempDir("tls-peer-name-", "")
setFilePermissions(dir, {fpUserRead, fpUserWrite, fpUserExec})
trusted = newThrowawayCa(dir, "trusted-ca")
untrusted = newThrowawayCa(dir, "untrusted-ca")
caPath = trusted.certFile
caCopyPath = dir / "trusted-ca-copy.pem"
copyFile(caPath, caCopyPath)
exact = trusted.issueServer(dir, "exact", "DNS:a.example.test")
wildcard = trusted.issueServer(dir, "wildcard", "DNS:*.example.test")
partialWildcard = trusted.issueServer(dir, "partial-wildcard", "DNS:f*.example.test")
cnOnly = trusted.issueServer(dir, "cn.example.test", "")
cnAndSan = trusted.issueServer(dir, "cn2.example.test", "DNS:san.example.test")
ipv4 = trusted.issueServer(dir, "ipv4", "IP:127.0.0.1")
ipv6 = trusted.issueServer(dir, "ipv6", "IP:::1")
dnsSpellsIp = trusted.issueServer(dir, "127.0.0.1", "DNS:127.0.0.1")
otherCa = untrusted.issueServer(dir, "exact-other-ca", "DNS:a.example.test")

suite "a host-bound context accepts only a certificate for its host":
  test "the certificate's DNS name is accepted and data follows":
    let o = talk(bound("a.example.test"), exact)
    checkpoint "verify=" & $o.verify & " error=" & o.error
    check o.accepted
    check o.verify == X509_V_OK
    check o.seen.handshook.load()
    check o.seen.probeSeen.load()

  test "a certificate for another name is refused during the handshake":
    let o = talk(bound("b.example.test"), exact)
    checkpoint "verify=" & $o.verify & " error=" & o.error
    check not o.accepted
    check o.verify == HostnameMismatch
    check o.seen.accepted.load()
    check not o.seen.handshook.load()
    check not o.seen.probeSeen.load()

  test "a certificate from a CA the context does not trust is refused":
    let o = talk(bound("a.example.test"), otherCa)
    checkpoint "verify=" & $o.verify & " error=" & o.error
    check not o.accepted
    check o.verify notin [X509_V_OK, HostnameMismatch, IpAddressMismatch]
    check not o.seen.probeSeen.load()

  test "the name is matched without regard to case":
    let o = talk(bound("A.Example.TEST"), exact)
    checkpoint "verify=" & $o.verify & " error=" & o.error
    check o.accepted

  test "one trailing dot of the name is dropped":
    let o = talk(bound("a.example.test."), exact)
    checkpoint "verify=" & $o.verify & " error=" & o.error
    check o.accepted

suite "wildcards":
  test "a wildcard covers one left-most label":
    let o = talk(bound("b.example.test"), wildcard)
    checkpoint "verify=" & $o.verify & " error=" & o.error
    check o.accepted

  test "a wildcard does not cover the name below it":
    let o = talk(bound("example.test"), wildcard)
    checkpoint "verify=" & $o.verify & " error=" & o.error
    check not o.accepted
    check o.verify == HostnameMismatch

  test "a wildcard does not cover two labels":
    let o = talk(bound("x.b.example.test"), wildcard)
    checkpoint "verify=" & $o.verify & " error=" & o.error
    check not o.accepted
    check o.verify == HostnameMismatch

  test "a wildcard in part of a label covers nothing":
    let o = talk(bound("foo.example.test"), partialWildcard)
    checkpoint "verify=" & $o.verify & " error=" & o.error
    check not o.accepted
    check o.verify == HostnameMismatch

suite "the subject's common name":
  test "without DNS names the common name is matched":
    let o = talk(bound("cn.example.test"), cnOnly)
    checkpoint "verify=" & $o.verify & " error=" & o.error
    check o.accepted

  test "with a DNS name the common name is not matched":
    let o = talk(bound("cn2.example.test"), cnAndSan)
    checkpoint "verify=" & $o.verify & " error=" & o.error
    check not o.accepted
    check o.verify == HostnameMismatch

suite "addresses":
  test "an IPv4 address matches the certificate's IP address entry":
    let o = talk(bound("127.0.0.1"), ipv4)
    checkpoint "verify=" & $o.verify & " error=" & o.error
    check o.accepted

  test "an address does not match a DNS name or common name that spells it":
    let o = talk(bound("127.0.0.1"), dnsSpellsIp)
    checkpoint "verify=" & $o.verify & " error=" & o.error
    check not o.accepted
    check o.verify == IpAddressMismatch

  test "another address is refused":
    let o = talk(bound("127.0.0.2"), ipv4)
    checkpoint "verify=" & $o.verify & " error=" & o.error
    check not o.accepted
    check o.verify == IpAddressMismatch

  test "a bracketed IPv6 address matches the certificate's IP address entry":
    # The name is set on the context; the connection itself is over IPv4.
    let o = talk(bound("[::1]"), ipv6)
    checkpoint "verify=" & $o.verify & " error=" & o.error
    check o.accepted

suite "names refused before any context is made":
  test "a name a resolver might read as an address is refused":
    for name in ["127.1", "0x7f.1", "1.2.3.4.", "a.example.0x1", "10"]:
      let expected = refusalText(name, "not a full address literal")
      check contextRefusal(name) == expected

  test "a malformed name is refused":
    for (name, problem) in [("", "no host name"), ("[]", "no host name"),
        (".a.example.test", "a name may not start with a dot"),
        ("a..example.test", "not a host name"),
        ("a.example.test..", "not a host name"), (".", "not a host name"),
        ("a b.example.test", "not a host name"),
        ("a/b.example.test", "not a host name"),
        ("a.example.test:443", "not a host name")]:
      let expected = refusalText(name, problem)
      check contextRefusal(name) == expected

suite "binding a context of the caller's own":
  test "a context that does not verify peers is not bound":
    let refusal = bindRefusal(newContext(verifyMode = CVerifyNone), "a.example.test")
    # Bound to a name first: unittest prints a failed check's expression,
    # and one over 80 columns would be split across two lines.
    let expected = refusalText("a.example.test", "the TLS context does not verify peers")
    check refusal == expected

  test "a context is bound once":
    let ctx = verifyingContext()
    let first = bindRefusal(ctx, "a.example.test")
    check first == ""
    let second = bindRefusal(ctx, "b.example.test")
    let alreadyBound = refusalText("b.example.test", "the TLS context is already bound to a host")
    check second == alreadyBound
    let other = talk(ctx, cnAndSan)  # a certificate for san.example.test only
    checkpoint "verify=" & $other.verify & " error=" & other.error
    check other.verify == HostnameMismatch
    let right = talk(ctx, exact)
    check right.accepted

  test "a context from hostBoundContext is not bound again":
    let again = bindRefusal(bound("a.example.test"), "b.example.test")
    let alreadyBound = refusalText("b.example.test", "the TLS context is already bound to a host")
    check again == alreadyBound

  test "a context bound in another thread is seen as bound":
    let ctx = verifyingContext()
    var t: Thread[(SslContext, ptr Atomic[int])]
    var outcome: Atomic[int]
    createThread(t, bindInThread, (ctx, addr outcome))
    joinThread(t)
    check outcome.load() == 1
    let again = bindRefusal(ctx, "b.example.test")
    let alreadyBound = refusalText("b.example.test", "the TLS context is already bound to a host")
    check again == alreadyBound

suite "one connection checked with expectPeerName":
  test "the name is checked on that connection only":
    let ctx = verifyingContext()
    let wrong = talk(ctx, exact, expect = "b.example.test")
    checkpoint "wrong: verify=" & $wrong.verify & " error=" & wrong.error
    check not wrong.accepted
    check wrong.verify == HostnameMismatch
    check not wrong.seen.probeSeen.load()
    let right = talk(ctx, exact, expect = "a.example.test")
    checkpoint "right: verify=" & $right.verify & " error=" & right.error
    check right.accepted
    check right.seen.probeSeen.load()
    let stillUnbound = bindRefusal(ctx, "a.example.test")
    check stillUnbound == ""

  test "the name set on a connection is matched without regard to case":
    # Not through the per-thread cache, whose key is already lower case, so
    # the mixed-case name is the one the handshake compares.
    let o = talk(verifyingContext(), exact, expect = "A.Example.TEST")
    checkpoint "verify=" & $o.verify & " error=" & o.error
    check o.accepted
    check o.seen.probeSeen.load()

  test "a connection that does not verify its peer is refused":
    let ctx = newContext(verifyMode = CVerifyNone)
    let ssl = SSL_new(ctx.context)
    let unverified = expectPeerName(ssl, "a.example.test")
    SSL_free(ssl)
    check not unverified

  test "a connection whose context is bound is refused":
    let ssl = SSL_new(bound("a.example.test").context)
    let onBound = expectPeerName(ssl, "a.example.test")
    SSL_free(ssl)
    check not onBound

  test "a refused name is refused on a connection too":
    let ssl = SSL_new(verifyingContext().context)
    let badName = expectPeerName(ssl, "127.1")
    SSL_free(ssl)
    check not badName

  test "an asynchronous connection is checked the same way":
    let ctx = verifyingContext()
    let wrong = talkAsync(ctx, exact, "b.example.test")
    checkpoint "wrong: verify=" & $wrong.verify & " error=" & wrong.error
    check not wrong.accepted
    check wrong.verify == HostnameMismatch
    check not wrong.seen.probeSeen.load()
    let right = talkAsync(ctx, exact, "a.example.test")
    checkpoint "right: verify=" & $right.verify & " error=" & right.error
    check right.accepted
    check right.seen.probeSeen.load()

suite "hostBoundContext and contextForUrl":
  test "the same host and CA file give the same context in a thread":
    let same = hostBoundContext("a.example.test", caPath) ==
      hostBoundContext("A.EXAMPLE.TEST", caPath)
    check same
    let otherFile = hostBoundContext("a.example.test", caPath) ==
      hostBoundContext("a.example.test", caCopyPath)
    check not otherFile

  test "a thread keeps at most MaxBoundHosts contexts":
    var t: Thread[(string, ptr Atomic[int])]
    var limitOutcome: Atomic[int]
    createThread(t, fillToTheLimit, (caPath, addr limitOutcome))
    joinThread(t)
    check limitOutcome.load() == 1
    let mainThread = contextRefusal("h" & $MaxBoundHosts & ".example.test")
    check mainThread == ""

  test "contextForUrl gives no context for a URL that is not https":
    let plain = contextForUrl("http://a.example.test/", caPath)
    check plain.isNil
    let ftp = contextForUrl("ftp://a.example.test/", caPath)
    check ftp.isNil

  test "contextForUrl binds the host of an https URL":
    let viaUrl = contextForUrl("https://a.example.test:8443/x?y=1", caPath) ==
      bound("a.example.test")
    check viaUrl
    let upperScheme = contextForUrl("HTTPS://A.example.test/", caPath) ==
      bound("a.example.test")
    check upperScheme

  test "contextForUrl refuses an https URL whose host is refused":
    var refusal = ""
    try:
      discard contextForUrl("https://127.1/", caPath)
    except PeerNameError as e:
      refusal = e.msg
    check refusal == refusalText("127.1", "not a full address literal")

trusted.release()
untrusted.release()
removeDir(dir)
