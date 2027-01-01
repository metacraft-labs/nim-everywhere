## `nim_everywhere/tls_peer_name`: a TLS client accepts only a certificate
## that names the host it was given. The cases are in `tls_peer_name_cases`;
## where OpenSSL cannot be linked in yet (`openssl_not_run`) they are
## reported as not run instead.

import ./openssl_not_run

when opensslUnavailable:
  reportNotRun("test_tls_peer_name")
else:
  include ./tls_peer_name_cases
