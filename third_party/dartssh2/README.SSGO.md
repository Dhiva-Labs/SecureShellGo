# dartssh2, vendored for SecureShell Go

This is dartssh2 4.1.0 from pub.dev
(https://pub.dev/packages/dartssh2/versions/4.1.0, upstream
https://github.com/vicajilau/dartssh2), copied into the tree and used by the
app through `dependency_overrides` in the top-level `pubspec.yaml`.
The upstream LICENSE (MIT) is kept alongside.

## What was copied

`lib/`, `LICENSE`, `pubspec.yaml`, `README.md`, `CHANGELOG.md` and
`analysis_options.yaml`, unchanged. Upstream's `test/`, `example/`,
`tool/` and `media/` were left out: they import packages the app does not
depend on, and the app's own tests cover what it uses.

## Changes from 4.1.0

All of them add the post-quantum hybrid key exchange
`mlkem768x25519-sha256` (draft-ietf-sshm-mlkem-hybrid-kex; OpenSSH's
default since 10.0), client side only. `git log -- third_party/dartssh2`
shows them against the unchanged 4.1.0 import, the first commit there.

New files:

- `lib/src/kex/mlkem768.dart`: ML-KEM-768 per FIPS 203 (key generation,
  encapsulation, decapsulation with implicit rejection, and the
  encapsulation and decapsulation key input checks), pure Dart, with SHA3
  and SHAKE from pointycastle. Assumes 64-bit ints (Dart VM and AOT, not
  dart2js). No division or `%` on secret values; constant-time ciphertext
  comparison and key selection in decapsulation.
- `lib/src/kex/kex_mlkem768x25519.dart`: `SSHKexMlKem768X25519`, the
  client half of the hybrid exchange. C_INIT = ek (1184) || X25519 key
  (32); S_REPLY must be exactly 1120 bytes, ciphertext (1088) || X25519 key
  (32); K = SHA-256(ML-KEM secret || raw 32-byte X25519 secret). An S_REPLY
  of any other length, or an all-zero X25519 secret, throws
  `SSHHandshakeError`, which closes the connection.

Changed files:

- `lib/src/algorithm/ssh_kex_type.dart`: `SSHKexType.mlkem768x25519`
  (`mlkem768x25519-sha256`, SHA-256), and a new `isPostQuantum` flag on
  every `SSHKexType` (true only for that one).
- `lib/src/ssh_algorithm.dart`: `SSHKexType.mlkem768x25519` is first in
  the default `kex` list of `SSHAlgorithms()`; the rest of the list is
  unchanged. Servers without it negotiate the next entry as before.
- `lib/src/ssh_kex_utils.dart`: `computeExchangeHash` and `deriveKey`
  take the shared secret either as `sharedSecret` (BigInt, written as an
  mpint, as before) or as `sharedSecretString` (bytes, written as an SSH
  string, which the hybrid exchange requires in both places); exactly one
  must be given. The classic exchanges' bytes are unchanged.
- `lib/src/kex/kex_x25519.dart`: `computeSecretBytes` returns the raw 32
  bytes after the existing length and all-zero checks; `computeSecret`
  (the mpint path) now wraps it, with the same result as before.
  `SSHKexX25519.fromPrivateKey` (`@visibleForTesting`) for reproducible
  tests.
- `lib/src/ssh_transport.dart`: creates `SSHKexMlKem768X25519` when the
  hybrid is negotiated (an `UnsupportedError` in server mode, which
  dartssh2 does not implement for key exchange anyway), sends C_INIT in
  message 30, reads S_REPLY from message 31, and keeps K as a string for
  the exchange hash and every key derivation, including on rekey. New
  getter `negotiatedKex`: the `SSHKexType` of the last completed key
  exchange (initial or rekey), `null` before the first.
- `lib/src/ssh_client.dart`: `SSHClient.negotiatedKex`, forwarding the
  transport's. For a post-quantum badge in the app:

  ```dart
  final pq = client.negotiatedKex?.isPostQuantum ?? false;
  ```

## Tests

In the app, not here: `test/pq/mlkem768_kat_test.dart` (NIST ACVP
ML-KEM-768 vectors in `test/pq/vectors/`), `test/pq/hybrid_kex_test.dart`
(K, its encoding, the default list, and a connection aborting on a bad
S_REPLY), and `test/pq/interop_test.dart` (live OpenSSH, opt-in with
`SSGO_PQ_INTEROP=1`; servers from `tool/pq_interop/start.sh`).

## Updating

To move to a newer dartssh2, copy its `lib/` and metadata here and re-apply
the changes above, or drop the override once upstream has the exchange
with K encoded as a string.
