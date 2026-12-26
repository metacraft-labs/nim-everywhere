## Throwaway TLS material for tests: certificate authorities and server
## certificates made with the OpenSSL library Nim already loads for `-d:ssl`,
## written into a directory the test owns.
##
## Why: a test of how a client checks a server's certificate needs a CA the
## test controls, server certificates naming chosen hosts, and a second CA
## the client does not trust. Nothing here reads or changes the host's
## certificate store, and no key outlives the test's directory. Every client
## context a test builds from this names the throwaway CA file explicitly
## (`newContext(caFile = ...)`), so the host's trusted CAs are never consulted.
##
## The certificates follow RFC 5280: X.509 v3, a CA with
## `basicConstraints: critical, CA:TRUE` and `keyUsage: keyCertSign`, and a
## server certificate whose names are in `subjectAltName` (RFC 6125 § 6.4
## and RFC 2818 § 3.1: a client matches the host against these, and an IP
## address against an `iPAddress` entry). Keys are EC P-256, signatures
## SHA-256. API reference: https://docs.openssl.org/3.0/man3/
##
## Needs OpenSSL 3.0 or later (`EVP_PKEY_Q_keygen`).

when not defined(ssl):
  {.error: "throwaway_tls needs -d:ssl".}

import std/os
# For `-d:ssl`'s OpenSSL. The procedures below are linked against libcrypto
# by name, so link it here rather than relying on whether this Nim's
# std/openssl links it or loads it at run time. Binding with `dynlib`
# instead would open a second handle by file name, and the names
# std/openssl knows do not cover OpenSSL 3 on every platform.
import std/openssl
{.passL: "-lcrypto".}

const
  nidKeyUsage = 83.cint         # NID_key_usage
  nidSubjectAltName = 85.cint   # NID_subject_alt_name
  nidBasicConstraints = 87.cint # NID_basic_constraints
  mbstringAsc = 0x1001.cint     # MBSTRING_ASC

{.push cdecl.}
proc keygen(libctx: pointer; propq, kind: cstring): pointer
  {.importc: "EVP_PKEY_Q_keygen", varargs.}
proc pkeyFree(key: pointer) {.importc: "EVP_PKEY_free".}
proc certNew(): pointer {.importc: "X509_new".}
proc certFree(cert: pointer) {.importc: "X509_free".}
proc certSetVersion(cert: pointer; version: clong): cint {.importc: "X509_set_version".}
proc certSerial(cert: pointer): pointer {.importc: "X509_get_serialNumber".}
proc asn1IntegerSet(a: pointer; v: clong): cint {.importc: "ASN1_INTEGER_set".}
proc certNotBefore(cert: pointer): pointer {.importc: "X509_getm_notBefore".}
proc certNotAfter(cert: pointer): pointer {.importc: "X509_getm_notAfter".}
proc gmtimeAdj(t: pointer; seconds: clong): pointer {.importc: "X509_gmtime_adj".}
proc certSetPubkey(cert, key: pointer): cint {.importc: "X509_set_pubkey".}
proc certSubject(cert: pointer): pointer {.importc: "X509_get_subject_name".}
proc certSetIssuer(cert, name: pointer): cint {.importc: "X509_set_issuer_name".}
proc nameAddEntry(name: pointer; field: cstring; kind: cint; bytes: cstring;
    len, loc, setv: cint): cint {.importc: "X509_NAME_add_entry_by_txt".}
proc v3SetCtx(ctx, issuer, subject, req, crl: pointer; flags: cint)
  {.importc: "X509V3_set_ctx".}
proc v3ExtConfNid(conf, ctx: pointer; nid: cint; value: cstring): pointer
  {.importc: "X509V3_EXT_conf_nid".}
proc certAddExt(cert, ext: pointer; loc: cint): cint {.importc: "X509_add_ext".}
proc extFree(ext: pointer) {.importc: "X509_EXTENSION_free".}
proc sha256Md(): pointer {.importc: "EVP_sha256".}
proc certSign(cert, key, md: pointer): cint {.importc: "X509_sign".}
proc bioNewFile(path, mode: cstring): pointer {.importc: "BIO_new_file".}
proc bioFree(bio: pointer): cint {.importc: "BIO_free".}
proc pemWriteCert(bio, cert: pointer): cint {.importc: "PEM_write_bio_X509".}
proc pemWriteKey(bio, key, enc, kstr: pointer; klen: cint; cb, u: pointer): cint
  {.importc: "PEM_write_bio_PrivateKey".}
{.pop.}

type
  TlsFixtureError* = object of CatchableError
    ## A step of making the throwaway material failed: the test cannot run,
    ## which is not a verdict about the code under test.

  Issuer* = object
    ## A CA made by `newThrowawayCa`: its certificate file (the `caFile` a
    ## client trusts) and what signs the server certificates it issues.
    certFile*: string
    cert: pointer
    key: pointer

  ServerIdentity* = object
    ## A server certificate and its key, as files a TLS server loads.
    certFile*: string
    keyFile*: string

proc must(ok: bool; what: string) =
  if not ok:
    raise newException(TlsFixtureError, "throwaway TLS material: " & what & " failed")

proc writePem(path: string; cert, key: pointer) =
  ## Writes `cert` and/or `key` (whichever is not nil) to a new file `path`.
  let bio = bioNewFile(path.cstring, "w")
  must(bio != nil, "opening " & path)
  try:
    if cert != nil: must(pemWriteCert(bio, cert) == 1, "writing " & path)
    if key != nil:
      must(pemWriteKey(bio, key, nil, nil, 0, nil, nil) == 1, "writing " & path)
  finally:
    discard bioFree(bio)

proc addExt(cert, issuerCert: pointer; nid: cint; value: string) =
  # X509V3_CTX is opaque; 32 pointers is several times its size in every
  # OpenSSL 3 release, and X509V3_set_ctx fills in the fields it uses.
  var v3: array[32, pointer]
  v3SetCtx(addr v3, issuerCert, cert, nil, nil, 0)
  let ext = v3ExtConfNid(nil, addr v3, nid, value.cstring)
  must(ext != nil, "extension " & value)
  try:
    must(certAddExt(cert, ext, -1) == 1, "adding extension " & value)
  finally:
    extFree(ext)

var serialCounter = 0

proc newCert(commonName: string; key: pointer): pointer =
  ## An unsigned v3 certificate for `key`, valid from a minute ago for an hour.
  result = certNew()
  must(result != nil, "X509_new")
  inc serialCounter
  must(certSetVersion(result, 2) == 1, "setting the version")
  must(asn1IntegerSet(certSerial(result), clong(serialCounter)) == 1, "setting the serial")
  must(gmtimeAdj(certNotBefore(result), -60) != nil, "setting notBefore")
  must(gmtimeAdj(certNotAfter(result), 3600) != nil, "setting notAfter")
  must(certSetPubkey(result, key) == 1, "setting the public key")
  must(nameAddEntry(certSubject(result), "CN", mbstringAsc, commonName.cstring,
    -1, -1, 0) == 1, "setting the subject")

proc newKey(): pointer =
  result = keygen(nil, nil, "EC", cstring"P-256")
  must(result != nil, "generating an EC P-256 key")

proc newThrowawayCa*(dir, name: string): Issuer =
  ## A self-signed CA called `name`, written to `dir/<name>.pem`.
  result.key = newKey()
  result.cert = newCert(name, result.key)
  must(certSetIssuer(result.cert, certSubject(result.cert)) == 1, "setting the issuer")
  addExt(result.cert, result.cert, nidBasicConstraints, "critical,CA:TRUE")
  addExt(result.cert, result.cert, nidKeyUsage, "critical,keyCertSign,cRLSign")
  must(certSign(result.cert, result.key, sha256Md()) > 0, "signing " & name)
  result.certFile = dir / (name & ".pem")
  writePem(result.certFile, result.cert, nil)

proc issueServer*(ca: Issuer; dir, name: string;
    subjectAltNames: string): ServerIdentity =
  ## A server certificate signed by `ca`, its names given in OpenSSL's
  ## `subjectAltName` syntax ("DNS:host" or "IP:127.0.0.1", comma separated),
  ## written to `dir/<name>.pem` and its key to `dir/<name>.key`. `name` is
  ## also the subject's common name. With `subjectAltNames` empty the
  ## certificate has no `subjectAltName` extension, so its common name is
  ## its only name.
  let key = newKey()
  defer: pkeyFree(key)
  let cert = newCert(name, key)
  defer: certFree(cert)
  must(certSetIssuer(cert, certSubject(ca.cert)) == 1, "setting the issuer")
  addExt(cert, ca.cert, nidBasicConstraints, "critical,CA:FALSE")
  addExt(cert, ca.cert, nidKeyUsage, "critical,digitalSignature")
  if subjectAltNames.len > 0:
    addExt(cert, ca.cert, nidSubjectAltName, subjectAltNames)
  must(certSign(cert, ca.key, sha256Md()) > 0, "signing " & name)
  result.certFile = dir / (name & ".pem")
  result.keyFile = dir / (name & ".key")
  writePem(result.certFile, cert, nil)
  writePem(result.keyFile, nil, key)
  setFilePermissions(result.keyFile, {fpUserRead, fpUserWrite})

proc release*(ca: var Issuer) =
  ## Frees the CA's in-memory key and certificate. The files stay in `dir`,
  ## which the test removes.
  if ca.cert != nil: certFree(ca.cert)
  if ca.key != nil: pkeyFree(ca.key)
  ca.cert = nil
  ca.key = nil
