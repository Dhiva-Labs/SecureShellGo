// ML-KEM-768 (FIPS 203, August 2024), pure Dart.
//
// Added for SecureShell Go; see README.SSGO.md. Only the parameter set the
// mlkem768x25519-sha256 key exchange uses is implemented: k = 3, eta1 =
// eta2 = 2, du = 10, dv = 4. Algorithm numbers in the comments are those of
// FIPS 203.
//
// Arithmetic is on plain Dart ints and assumes the 64-bit integers of the
// Dart VM and AOT targets (every platform the SSH client runs on); it is not
// meant for dart2js.
//
// Side channels: polynomial coefficients are kept in [0, q) and reduced with
// Barrett multiplication and branch-free conditional subtraction, never with
// `%` or `~/` on secret values (KyberSlash). Compression uses a multiply and
// shift rather than a division. Decapsulation compares the re-encrypted
// ciphertext in constant time and selects the implicit-rejection key with a
// mask. Rejection sampling of the public matrix branches on public data only.

import 'dart:math';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:pointycastle/digests/sha3.dart';
import 'package:pointycastle/digests/shake.dart';

const int _q = 3329;
const int _n = 256;
const int _k = 3;
const int _du = 10;
const int _dv = 4;

/// Bytes in one polynomial encoded at 12 bits per coefficient.
const int _polyBytes = 384;

/// floor(2^36 / q), for [_reduce].
const int _barrettMul = (1 << 36) ~/ _q;

/// floor(2^48 / (2q)) + 1, for [_roundDiv].
const int _roundMul = (1 << 48) ~/ (2 * _q) + 1;

/// 128^-1 mod q, the scale [_invNtt] ends with.
const int _invN = 3303;

/// Returns [a] - q if that is non-negative, else [a]. For 0 <= a < 2q this is
/// a mod q, without a branch.
int _csub(int a) {
  final t = a - _q;
  return t + ((t >> 63) & _q);
}

/// a mod q for 0 <= a < 2^36, without a division: the Barrett quotient is at
/// most one short, which [_csub] corrects.
int _reduce(int a) => _csub(a - ((a * _barrettMul) >> 36) * _q);

/// floor(x / (2q)) for 0 <= x < 2^24, without a division. Exact over that
/// range because x * (_roundMul - 2^48 / 2q) / 2^48 stays below 1 / 2q.
int _roundDiv(int x) => (x * _roundMul) >> 48;

/// Compress_d (FIPS 203 §4.2.1): round(2^d / q * x) mod 2^d, for x in [0, q).
@visibleForTesting
int mlkemCompress(int x, int d) =>
    _roundDiv((x << (d + 1)) + _q) & ((1 << d) - 1);

/// Decompress_d (FIPS 203 §4.2.1): round(q / 2^d * y), for y in [0, 2^d).
@visibleForTesting
int mlkemDecompress(int y, int d) => (y * _q + (1 << (d - 1))) >> d;

int _bitRev7(int i) {
  var r = 0;
  for (var b = 0; b < 7; b++) {
    r |= ((i >> b) & 1) << (6 - b);
  }
  return r;
}

int _powMod(int base, int exp) {
  var result = 1;
  var b = base % _q;
  var e = exp;
  while (e > 0) {
    if (e & 1 == 1) result = result * b % _q;
    b = b * b % _q;
    e >>= 1;
  }
  return result;
}

/// zeta^BitRev7(i) for i in [0, 128), zeta = 17 (FIPS 203 §4.3, Appendix A).
final Int32List _zetas = Int32List.fromList(
  List.generate(128, (i) => _powMod(17, _bitRev7(i))),
);

/// zeta^(2 BitRev7(i) + 1) for i in [0, 128), used by BaseCaseMultiply.
final Int32List _gammas = Int32List.fromList(
  List.generate(128, (i) => _powMod(17, 2 * _bitRev7(i) + 1)),
);

typedef _Poly = Int32List;

_Poly _newPoly() => Int32List(_n);

/// Algorithm 9, NTT. In place; coefficients stay in [0, q).
void _ntt(_Poly f) {
  var i = 1;
  for (var len = 128; len >= 2; len >>= 1) {
    for (var start = 0; start < _n; start += 2 * len) {
      final zeta = _zetas[i++];
      for (var j = start; j < start + len; j++) {
        final t = _reduce(zeta * f[j + len]);
        f[j + len] = _csub(f[j] - t + _q);
        f[j] = _csub(f[j] + t);
      }
    }
  }
}

/// Algorithm 10, NTT^-1. In place; coefficients stay in [0, q).
void _invNtt(_Poly f) {
  var i = 127;
  for (var len = 2; len <= 128; len <<= 1) {
    for (var start = 0; start < _n; start += 2 * len) {
      final zeta = _zetas[i--];
      for (var j = start; j < start + len; j++) {
        final t = f[j];
        f[j] = _csub(t + f[j + len]);
        f[j + len] = _reduce(zeta * (f[j + len] - t + _q));
      }
    }
  }
  for (var j = 0; j < _n; j++) {
    f[j] = _reduce(f[j] * _invN);
  }
}

/// Adds the NTT-domain product f * g (Algorithms 11 and 12) to [acc]
/// without reducing. Each call adds less than 2q^2 + q per coefficient, so
/// a handful of calls stay far inside [_reduce]'s range.
void _mulAccNtt(Int64List acc, _Poly f, _Poly g) {
  for (var i = 0; i < 128; i++) {
    final a0 = f[2 * i], a1 = f[2 * i + 1];
    final b0 = g[2 * i], b1 = g[2 * i + 1];
    acc[2 * i] += a0 * b0 + _reduce(a1 * b1) * _gammas[i];
    acc[2 * i + 1] += a0 * b1 + a1 * b0;
  }
}

/// Inner product of two vectors of NTT-domain polynomials, reduced.
_Poly _dotNtt(List<_Poly> a, List<_Poly> b) {
  final acc = Int64List(_n);
  for (var j = 0; j < a.length; j++) {
    _mulAccNtt(acc, a[j], b[j]);
  }
  final r = _newPoly();
  for (var i = 0; i < _n; i++) {
    r[i] = _reduce(acc[i]);
  }
  return r;
}

/// Algorithm 5, ByteEncode_d. Coefficients must already fit in d bits.
void _byteEncode(_Poly f, int d, Uint8List out, int offset) {
  var acc = 0, bits = 0, o = offset;
  for (var i = 0; i < _n; i++) {
    acc |= f[i] << bits;
    bits += d;
    while (bits >= 8) {
      out[o++] = acc & 0xff;
      acc >>= 8;
      bits -= 8;
    }
  }
}

/// Algorithm 6, ByteDecode_d, without the mod-q step for d = 12.
_Poly _byteDecodeRaw(Uint8List b, int offset, int d) {
  final f = _newPoly();
  final mask = (1 << d) - 1;
  var acc = 0, bits = 0, o = offset;
  for (var i = 0; i < _n; i++) {
    while (bits < d) {
      acc |= b[o++] << bits;
      bits += 8;
    }
    f[i] = acc & mask;
    acc >>= d;
    bits -= d;
  }
  return f;
}

/// Algorithm 6, ByteDecode_12: each 12-bit value reduced mod q.
_Poly _byteDecode12(Uint8List b, int offset) {
  final f = _byteDecodeRaw(b, offset, 12);
  for (var i = 0; i < _n; i++) {
    f[i] = _csub(f[i]);
  }
  return f;
}

Uint8List _sha3(int bits, List<Uint8List> parts) {
  final digest = SHA3Digest(bits);
  for (final p in parts) {
    digest.update(p, 0, p.length);
  }
  final out = Uint8List(bits ~/ 8);
  digest.doFinal(out, 0);
  return out;
}

/// H (FIPS 203 §4.1): SHA3-256.
Uint8List _h(Uint8List s) => _sha3(256, [s]);

/// G (FIPS 203 §4.1): SHA3-512, split into two 32-byte halves.
(Uint8List, Uint8List) _g(List<Uint8List> parts) {
  final out = _sha3(512, parts);
  return (
    Uint8List.sublistView(out, 0, 32),
    Uint8List.sublistView(out, 32, 64),
  );
}

Uint8List _shake256(List<Uint8List> parts, int length) {
  final xof = SHAKEDigest(256);
  for (final p in parts) {
    xof.update(p, 0, p.length);
  }
  final out = Uint8List(length);
  // Not doFinal: pointycastle 4.0's SHAKEDigest.doFinal passes the digest
  // size as the output offset.
  xof.doOutput(out, 0, length);
  return out;
}

/// J (FIPS 203 §4.1): SHAKE256(s, 32 bytes).
Uint8List _j(Uint8List z, Uint8List c) => _shake256([z, c], 32);

/// PRF_eta (FIPS 203 §4.1) with eta = 2: SHAKE256(s || b, 128 bytes).
Uint8List _prf(Uint8List s, int b) => _shake256([
      s,
      Uint8List.fromList([b])
    ], 128);

/// Algorithm 8, SamplePolyCBD_eta with eta = 2, from 128 bytes.
_Poly _samplePolyCbd2(Uint8List b) {
  final f = _newPoly();
  for (var i = 0; i < 128; i++) {
    final byte = b[i];
    final x0 = (byte & 1) + ((byte >> 1) & 1);
    final y0 = ((byte >> 2) & 1) + ((byte >> 3) & 1);
    final x1 = ((byte >> 4) & 1) + ((byte >> 5) & 1);
    final y1 = ((byte >> 6) & 1) + ((byte >> 7) & 1);
    f[2 * i] = _csub(x0 - y0 + _q);
    f[2 * i + 1] = _csub(x1 - y1 + _q);
  }
  return f;
}

/// Algorithm 7, SampleNTT, from the 34-byte seed rho || j || i. Rejection
/// sampling over public data.
_Poly _sampleNtt(Uint8List rho, int b32, int b33) {
  final seed = Uint8List(34)
    ..setRange(0, 32, rho)
    ..[32] = b32
    ..[33] = b33;
  final xof = SHAKEDigest(128)..update(seed, 0, seed.length);
  // One SHAKE128 block: a multiple of 3, so no triple straddles two reads.
  final block = Uint8List(168);
  final a = _newPoly();
  var j = 0;
  while (j < _n) {
    xof.doOutput(block, 0, block.length);
    for (var p = 0; p < block.length && j < _n; p += 3) {
      final d1 = block[p] | ((block[p + 1] & 0x0f) << 8);
      final d2 = (block[p + 1] >> 4) | (block[p + 2] << 4);
      if (d1 < _q) a[j++] = d1;
      if (d2 < _q && j < _n) a[j++] = d2;
    }
  }
  return a;
}

/// The public matrix A-hat from rho. FIPS 203 defines A-hat[i, j] =
/// SampleNTT(rho || j || i) in both K-PKE.KeyGen and K-PKE.Encrypt; with
/// [transposed] the result is its transpose, whose entry [i][j] is
/// A-hat[j, i] = SampleNTT(rho || i || j).
List<List<_Poly>> _matrix(Uint8List rho, {required bool transposed}) {
  return List.generate(
    _k,
    (i) => List.generate(
      _k,
      (j) => transposed ? _sampleNtt(rho, i, j) : _sampleNtt(rho, j, i),
    ),
  );
}

/// Algorithm 13, K-PKE.KeyGen. Returns (ek_PKE, dk_PKE).
(Uint8List, Uint8List) _pkeKeyGen(Uint8List d) {
  final (rho, sigma) = _g([
    d,
    Uint8List.fromList([_k])
  ]);
  final a = _matrix(rho, transposed: false);
  var nonce = 0;
  final s = List.generate(_k, (_) => _samplePolyCbd2(_prf(sigma, nonce++)));
  final e = List.generate(_k, (_) => _samplePolyCbd2(_prf(sigma, nonce++)));
  for (final p in s) {
    _ntt(p);
  }
  for (final p in e) {
    _ntt(p);
  }
  final ek = Uint8List(_polyBytes * _k + 32);
  final dk = Uint8List(_polyBytes * _k);
  for (var i = 0; i < _k; i++) {
    final t = _dotNtt(a[i], s);
    for (var c = 0; c < _n; c++) {
      t[c] = _csub(t[c] + e[i][c]);
    }
    _byteEncode(t, 12, ek, _polyBytes * i);
    _byteEncode(s[i], 12, dk, _polyBytes * i);
  }
  ek.setRange(_polyBytes * _k, ek.length, rho);
  return (ek, dk);
}

/// Algorithm 14, K-PKE.Encrypt. [ek] must have passed the modulus check.
Uint8List _pkeEncrypt(Uint8List ek, Uint8List m, Uint8List r) {
  final tHat = List.generate(_k, (i) => _byteDecode12(ek, _polyBytes * i));
  final rho = Uint8List.sublistView(ek, _polyBytes * _k);
  final aT = _matrix(rho, transposed: true);
  var nonce = 0;
  final y = List.generate(_k, (_) => _samplePolyCbd2(_prf(r, nonce++)));
  final e1 = List.generate(_k, (_) => _samplePolyCbd2(_prf(r, nonce++)));
  final e2 = _samplePolyCbd2(_prf(r, nonce++));
  for (final p in y) {
    _ntt(p);
  }

  final c = Uint8List(MlKem768.ciphertextLength);
  for (var i = 0; i < _k; i++) {
    final u = _dotNtt(aT[i], y);
    _invNtt(u);
    for (var x = 0; x < _n; x++) {
      u[x] = mlkemCompress(_csub(u[x] + e1[i][x]), _du);
    }
    _byteEncode(u, _du, c, 32 * _du * i);
  }

  final v = _dotNtt(tHat, y);
  _invNtt(v);
  for (var x = 0; x < _n; x++) {
    // Decompress_1(ByteDecode_1(m)): each message bit becomes 0 or
    // round(q / 2) = 1665.
    final mu = ((m[x >> 3] >> (x & 7)) & 1) * ((_q + 1) >> 1);
    v[x] = mlkemCompress(_csub(_csub(v[x] + e2[x]) + mu), _dv);
  }
  _byteEncode(v, _dv, c, 32 * _du * _k);
  return c;
}

/// Algorithm 15, K-PKE.Decrypt.
Uint8List _pkeDecrypt(Uint8List dk, Uint8List c) {
  final sHat = List.generate(_k, (i) => _byteDecode12(dk, _polyBytes * i));
  final u = List.generate(_k, (i) {
    final p = _byteDecodeRaw(c, 32 * _du * i, _du);
    for (var x = 0; x < _n; x++) {
      p[x] = mlkemDecompress(p[x], _du);
    }
    _ntt(p);
    return p;
  });
  final v = _byteDecodeRaw(c, 32 * _du * _k, _dv);
  final w = _dotNtt(sHat, u);
  _invNtt(w);
  final m = Uint8List(32);
  for (var x = 0; x < _n; x++) {
    final vx = mlkemDecompress(v[x], _dv);
    final bit = mlkemCompress(_csub(vx - w[x] + _q), 1);
    m[x >> 3] |= bit << (x & 7);
  }
  return m;
}

/// An ML-KEM-768 key pair: the encapsulation key [ek] (1184 bytes) and the
/// decapsulation key [dk] (2400 bytes).
class MlKem768KeyPair {
  final Uint8List ek;
  final Uint8List dk;

  MlKem768KeyPair(this.ek, this.dk);
}

/// ML-KEM-768 (FIPS 203).
abstract final class MlKem768 {
  static const encapsulationKeyLength = _polyBytes * _k + 32; // 1184
  static const decapsulationKeyLength = 2 * _polyBytes * _k + 96; // 2400
  static const ciphertextLength = 32 * (_du * _k + _dv); // 1088
  static const sharedSecretLength = 32;

  static final _random = Random.secure();

  static Uint8List _randomBytes(int length) {
    final out = Uint8List(length);
    for (var i = 0; i < length; i++) {
      out[i] = _random.nextInt(256);
    }
    return out;
  }

  /// Algorithm 19, ML-KEM.KeyGen, with d and z from [Random.secure].
  static MlKem768KeyPair generateKeyPair() =>
      keyGenInternal(_randomBytes(32), _randomBytes(32));

  /// Algorithm 16, ML-KEM.KeyGen_internal: the deterministic key pair for
  /// the 32-byte seeds [d] and [z].
  static MlKem768KeyPair keyGenInternal(Uint8List d, Uint8List z) {
    if (d.length != 32 || z.length != 32) {
      throw ArgumentError('ML-KEM seeds d and z must be 32 bytes');
    }
    final (ek, dkPke) = _pkeKeyGen(d);
    final dk = Uint8List(decapsulationKeyLength)
      ..setRange(0, dkPke.length, dkPke)
      ..setRange(dkPke.length, dkPke.length + ek.length, ek)
      ..setRange(
          dkPke.length + ek.length, dkPke.length + ek.length + 32, _h(ek))
      ..setRange(decapsulationKeyLength - 32, decapsulationKeyLength, z);
    return MlKem768KeyPair(ek, dk);
  }

  /// The encapsulation key input check of FIPS 203 §7.2: the right length,
  /// and every 12-bit coefficient below q (ByteEncode_12(ByteDecode_12(ek))
  /// == ek).
  static bool checkEncapsulationKey(Uint8List ek) {
    if (ek.length != encapsulationKeyLength) return false;
    for (var i = 0; i < _k; i++) {
      final f = _byteDecodeRaw(ek, _polyBytes * i, 12);
      for (var x = 0; x < _n; x++) {
        if (f[x] >= _q) return false;
      }
    }
    return true;
  }

  /// The decapsulation key input check of FIPS 203 §7.3: the right length,
  /// and the stored H(ek) matching the stored ek.
  static bool checkDecapsulationKey(Uint8List dk) {
    if (dk.length != decapsulationKeyLength) return false;
    const ekStart = _polyBytes * _k;
    const ekEnd = ekStart + encapsulationKeyLength;
    final hash = _h(Uint8List.sublistView(dk, ekStart, ekEnd));
    var diff = 0;
    for (var i = 0; i < 32; i++) {
      diff |= hash[i] ^ dk[ekEnd + i];
    }
    return diff == 0;
  }

  /// Algorithm 20, ML-KEM.Encaps, with m from [Random.secure]. Returns
  /// (shared key K, ciphertext c).
  static (Uint8List, Uint8List) encapsulate(Uint8List ek) =>
      encapsulateInternal(ek, _randomBytes(32));

  /// Algorithm 17, ML-KEM.Encaps_internal, after the input check. Returns
  /// (shared key K, ciphertext c).
  static (Uint8List, Uint8List) encapsulateInternal(Uint8List ek, Uint8List m) {
    if (!checkEncapsulationKey(ek)) {
      throw ArgumentError('Invalid ML-KEM-768 encapsulation key');
    }
    if (m.length != 32) throw ArgumentError('ML-KEM message must be 32 bytes');
    final (key, r) = _g([m, _h(ek)]);
    final c = _pkeEncrypt(ek, m, r);
    return (Uint8List.fromList(key), c);
  }

  /// Algorithm 21, ML-KEM.Decaps, with its input checks; Algorithm 18 for
  /// the rest. A ciphertext of the right length never fails: a forged one
  /// yields the implicit-rejection key J(z || c) instead.
  static Uint8List decapsulate(Uint8List dk, Uint8List c) {
    if (c.length != ciphertextLength) {
      throw ArgumentError(
        'ML-KEM-768 ciphertext is ${c.length} bytes, expected '
        '$ciphertextLength',
      );
    }
    if (!checkDecapsulationKey(dk)) {
      throw ArgumentError('Invalid ML-KEM-768 decapsulation key');
    }
    const ekStart = _polyBytes * _k;
    const hStart = ekStart + encapsulationKeyLength;
    final dkPke = Uint8List.sublistView(dk, 0, ekStart);
    final ekPke = Uint8List.sublistView(dk, ekStart, hStart);
    final h = Uint8List.sublistView(dk, hStart, hStart + 32);
    final z = Uint8List.sublistView(dk, hStart + 32, hStart + 64);

    final m = _pkeDecrypt(dkPke, c);
    final (kPrime, r) = _g([m, h]);
    final kBar = _j(z, c);
    final cPrime = _pkeEncrypt(ekPke, m, r);

    var diff = 0;
    for (var i = 0; i < ciphertextLength; i++) {
      diff |= c[i] ^ cPrime[i];
    }
    // -1 (all ones) when the ciphertexts match, else 0.
    final keep = (diff - 1) >> 63;
    final out = Uint8List(sharedSecretLength);
    for (var i = 0; i < sharedSecretLength; i++) {
      out[i] = (kPrime[i] & keep) | (kBar[i] & ~keep);
    }
    return out;
  }
}
