## `nim_everywhere/tls_peer_name` when OpenSSL lacks a function it needs,
## built once per function with `-d:tlsPeerNameDrop=<function>`. The cases
## are in `tls_peer_name_missing_function_cases`; where OpenSSL cannot be
## linked in yet (`openssl_not_run`) they are reported as not run instead.

import ./openssl_not_run

when opensslUnavailable:
  reportNotRun("test_tls_peer_name_missing_function")
else:
  include ./tls_peer_name_missing_function_cases
