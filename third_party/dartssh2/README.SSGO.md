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

All of them add post-quantum hybrid key exchanges, client side only:

- `mlkem768x25519-sha256` (draft-ietf-sshm-mlkem-hybrid-kex; OpenSSH's
  default since 10.0);
- `sntrup761x25519-sha512` and its older name
  `sntrup761x25519-sha512@openssh.com` (OpenSSH's kexsntrup761x25519.c).
  OpenSSH offers it since 8.5 and made it the default in 9.0; 8.5 to 9.8
  (Ubuntu 22.04 and 24.04, Debian 12) know only the `@openssh.com` name,
  and 9.9 added the bare one. These servers lack mlkem768x25519, so
  without sntrup761 they fall back to classic X25519.

`git log -- third_party/dartssh2` shows them against the unchanged 4.1.0
import, the first commit there.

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
- `lib/src/kex/sntrup761.dart`: Streamlined NTRU Prime sntrup761, the
  round-3 KEM as in OpenSSH's sntrup761.c and SUPERCOP (p = 761,
  q = 4591, w = 286; confirmation hash in the ciphertext, one-byte hash
  prefixes, implicit rejection via rho). Key generation, encapsulation and
  decapsulation with the re-encryption check, pure Dart, SHA-512 from
  pointycastle. Public key 1158 bytes, secret key 1763
  (f || 1/g || pk || rho || Hash4(pk)), ciphertext 1039, secret 32.
  Randomness is `Random.secure()`, fresh for every exchange;
  `keyGenWith` and `encapsulateWith` (`@visibleForTesting`) take a byte
  source instead, drawn in the reference's order and call sizes, which is
  how the tests reproduce the published KATs.
- `lib/src/kex/kex_sntrup761x25519.dart`: `SSHKexSntrup761X25519`, the
  client half of that exchange, for both names. C_INIT = pk (1158) ||
  X25519 key (32); S_REPLY must be exactly 1071 bytes, ciphertext (1039)
  || X25519 key (32); K = SHA-512(sntrup761 secret || raw 32-byte X25519
  secret), 64 bytes, encoded as a string like the ML-KEM hybrid's. The
  exchange hash and key derivation use SHA-512. Wrong S_REPLY length or
  an all-zero X25519 secret throws `SSHHandshakeError`; a ciphertext that
  fails the re-encryption check gives the implicit-rejection secret, so the
  host key signature check then fails.

Changed files:

- `lib/src/algorithm/ssh_kex_type.dart`: `SSHKexType.mlkem768x25519`
  (`mlkem768x25519-sha256`, SHA-256), `SSHKexType.sntrup761x25519`
  (`sntrup761x25519-sha512`, SHA-512) and
  `SSHKexType.sntrup761x25519OpenSSH`
  (`sntrup761x25519-sha512@openssh.com`, SHA-512), and a new
  `isPostQuantum` flag on every `SSHKexType` (true only for these three).
- `lib/src/ssh_algorithm.dart`: the default `kex` list of
  `SSHAlgorithms()` starts `mlkem768x25519-sha256`,
  `sntrup761x25519-sha512`, `sntrup761x25519-sha512@openssh.com`; the
  rest of the list is unchanged. Servers without them negotiate the next
  entry as before.
- `lib/src/ssh_kex.dart`: `SSHKexHybrid`, the interface both hybrid
  exchanges implement (`clientInit`, `computeSharedSecret`), which the
  transport dispatches on.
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
- `lib/src/ssh_transport.dart`: creates `SSHKexMlKem768X25519` or
  `SSHKexSntrup761X25519` when a hybrid is negotiated (an
  `UnsupportedError` in server mode, which dartssh2 does not implement for
  key exchange anyway), sends C_INIT in message 30, reads S_REPLY from
  message 31, and keeps K as a string for the exchange hash and every key
  derivation, including on rekey. New
  getter `negotiatedKex`: the `SSHKexType` of the last completed key
  exchange (initial or rekey), `null` before the first.
- `lib/src/ssh_client.dart`: `SSHClient.negotiatedKex`, forwarding the
  transport's. For a post-quantum badge in the app:

  ```dart
  final pq = client.negotiatedKex?.isPostQuantum ?? false;
  ```

## Tests

In the app, not here: `test/pq/mlkem768_kat_test.dart` (NIST ACVP
ML-KEM-768 vectors in `test/pq/vectors/`), `test/pq/sntrup761_test.dart`
(the first 10 entries of the sntrup761 KAT file, reproduced byte for byte
with the NIST AES-256-CTR DRBG reimplemented in the test; 120-seed
round trips; the exact implicit-rejection secret for tampered and
arbitrary ciphertexts; encodings, sorting and reductions),
`test/pq/hybrid_kex_test.dart` (K for both hybrids, its encoding, the
default list, and a connection aborting on a bad S_REPLY), and
`test/pq/interop_test.dart` (live OpenSSH, opt-in with
`SSGO_PQ_INTEROP=1`; servers from `tool/pq_interop/start.sh`, including
`sntrup761x25519-sha512` alone, with RekeyLimit 1M, and the
`@openssh.com` name alone).

## sntrup761 notes

Side channels: reductions mod q and mod 3 are a Barrett multiply, shift
and masked subtraction, never `%` or `~/` on secret values. The inversions
in R3 and Rq are the reference's fixed 2p - 1 divstep iterations with
masked swaps (the update and shift of g fused into one pass, same
result). Short polynomials come from sorting with Batcher's merge exchange,
whose comparisons depend only on the length. Decapsulation compares the
re-encrypted ciphertext in constant time and picks rho with a mask.
Branches and `%` remain only on public data (encoding radixes, decoding of
the public key and ciphertext), and in key generation's retry of a
non-invertible g, as in the reference.

Platform: arithmetic is on plain Dart ints and needs 64-bit integers
(Dart VM and AOT: Android, iOS, Linux, macOS, Windows). The Barrett
products reach 2^61 and would be wrong under dart2js's 53-bit doubles, so
this is not for the web build.

Timings on this machine (AMD Ryzen 5 5500GT, Linux), mean of 100
operations after warm-up, median of several runs, with other work on the
machine (load average 3 to 6):

| ms per operation   | AOT (`dart compile exe`) | JIT (`dart run`) |
| ------------------ | ------------------------ | ---------------- |
| sntrup761 keygen   | 17.6                     | 22.4             |
| sntrup761 encaps   | 4.0                      | 3.5              |
| sntrup761 decaps   | 3.0                      | 2.7              |

For comparison, a whole ML-KEM-768 keygen, encaps and decaps takes about
7.6 ms AOT and 4.2 ms JIT. Live, a connect, auth and `echo ok` against a
local OpenSSH 10.2 averaged about 100 ms with sntrup761x25519-sha512 and
80 ms with mlkem768x25519-sha256 (300 runs each, under the same load).
Phones will be several times slower; these were measured on desktop only.

Key generation runs on the connecting isolate when the exchange starts, as
for ML-KEM and the elliptic curves; it is the cost of one or two frames
once per connection (and per rekey).

## Updating

To move to a newer dartssh2, copy its `lib/` and metadata here and re-apply
the changes above, or drop the override once upstream has the exchanges
with K encoded as a string.
