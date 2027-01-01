## `nim_everywhere/tls_peer_name` when OpenSSL lacks a function it needs: no
## context or connection that would skip the name check is handed out.
##
## Built once per function, with `-d:tlsPeerNameDrop=<function>`, the
## module's test-only switch that treats that one function as missing. Each
## build checks the refusal that function's absence must cause, and that the
## checks that do not need it still work. No mocks: the rest is the real
## OpenSSL the program loads. No network: every check here happens before a
## connection would be made.

when not defined(ssl):
  {.error: "test_tls_peer_name_missing_function needs -d:ssl".}

const tlsPeerNameDrop {.strdefine.} = ""
  ## The same define the module reads.

when tlsPeerNameDrop notin ["X509_VERIFY_PARAM_set1_host",
    "X509_VERIFY_PARAM_set_hostflags", "X509_VERIFY_PARAM_set1_ip_asc",
    "CRYPTO_get_ex_new_index", "SSL_CTX_get0_param", "SSL_get0_param"]:
  {.error: "build with -d:tlsPeerNameDrop=<one of the functions this test knows>".}

import std/[net, openssl, os, tempfiles, unittest]
import nim_everywhere/tls_peer_name
import ./throwaway_tls

proc refusalText(host, problem: string): string =
  "cannot check that a TLS server's certificate names " & host & ": " & problem

var dir = createTempDir("tls-peer-name-drop-", "")
setFilePermissions(dir, {fpUserRead, fpUserWrite, fpUserExec})
var ca = newThrowawayCa(dir, "trusted-ca")
let caPath = ca.certFile

proc contextRefusal(host: string): string =
  ## "" when `hostBoundContext` gave a context, else the refusal's message.
  try:
    discard hostBoundContext(host, caPath)
    ""
  except PeerNameError as e:
    e.msg

proc bindRefusal(host: string): string =
  ## The same for `bindPeerName` on a fresh verifying context.
  try:
    bindPeerName(newContext(verifyMode = CVerifyPeer, caFile = caPath), host)
    ""
  except PeerNameError as e:
    e.msg

proc connectionAccepts(host: string): bool =
  ## `expectPeerName` on a connection of a fresh verifying context.
  let ctx = newContext(verifyMode = CVerifyPeer, caFile = caPath)
  let ssl = SSL_new(ctx.context)
  result = expectPeerName(ssl, host)
  SSL_free(ssl)

suite "without " & tlsPeerNameDrop:
  when tlsPeerNameDrop in ["X509_VERIFY_PARAM_set1_host",
      "X509_VERIFY_PARAM_set_hostflags"]:
    test "a DNS name is refused, every time":
      let expected = refusalText("a.example.test",
        "OpenSSL lacks X509_VERIFY_PARAM_set1_host")
      let first = contextRefusal("a.example.test")
      check first == expected
      let again = contextRefusal("a.example.test")
      check again == expected
      let viaBind = bindRefusal("a.example.test")
      check viaBind == expected
      let onConnection = connectionAccepts("a.example.test")
      check not onConnection

    test "an address is still bound":
      let address = contextRefusal("127.0.0.1")
      check address == ""

  elif tlsPeerNameDrop == "X509_VERIFY_PARAM_set1_ip_asc":
    test "an address is refused, every time":
      let expected = refusalText("127.0.0.1",
        "OpenSSL lacks X509_VERIFY_PARAM_set1_ip_asc")
      let first = contextRefusal("127.0.0.1")
      check first == expected
      let again = contextRefusal("127.0.0.1")
      check again == expected
      let onConnection = connectionAccepts("127.0.0.1")
      check not onConnection

    test "a DNS name is still bound":
      let name = contextRefusal("a.example.test")
      check name == ""

  elif tlsPeerNameDrop == "CRYPTO_get_ex_new_index":
    test "no context is bound, since a bound one could not be told apart":
      let expected = refusalText("a.example.test",
        "OpenSSL lacks CRYPTO_get_ex_new_index")
      let first = contextRefusal("a.example.test")
      check first == expected
      let viaBind = bindRefusal("a.example.test")
      check viaBind == expected

    test "no connection is checked either":
      let onConnection = connectionAccepts("a.example.test")
      check not onConnection

  elif tlsPeerNameDrop == "SSL_CTX_get0_param":
    test "no context is bound":
      let expected = refusalText("a.example.test",
        "OpenSSL lacks SSL_CTX_get0_param")
      let first = contextRefusal("a.example.test")
      check first == expected
      let viaBind = bindRefusal("a.example.test")
      check viaBind == expected

    test "one connection is still checked":
      let onConnection = connectionAccepts("a.example.test")
      check onConnection

  elif tlsPeerNameDrop == "SSL_get0_param":
    test "no connection is checked":
      let onConnection = connectionAccepts("a.example.test")
      check not onConnection

    test "a context is still bound":
      let name = contextRefusal("a.example.test")
      check name == ""

ca.release()
removeDir(dir)
