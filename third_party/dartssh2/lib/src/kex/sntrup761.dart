// Streamlined NTRU Prime sntrup761 (round 3, as in OpenSSH's sntrup761.c and
// SUPERCOP's crypto_kem/sntrup761), pure Dart.
//
// Added for SecureShell Go; see README.SSGO.md. Parameters p = 761,
// q = 4591, w = 286. Public key 1158 bytes, secret key 1763 bytes
// (f || 1/g || pk || rho || Hash4(pk)), ciphertext 1039 bytes (rounded
// polynomial || confirmation hash), shared secret 32 bytes. Hashes are the
// first 32 bytes of SHA-512 over a one-byte prefix and the input.
//
// Arithmetic is on plain Dart ints and assumes the 64-bit integers of the
// Dart VM and AOT targets (every platform the SSH client runs on); it is not
// meant for dart2js, where the Barrett products below would lose precision.
//
// Side channels: reductions mod q and mod 3 are a multiply, shift and
// branch-free conditional subtraction, never `%` or `~/` on secret values.
// The inversions in R3 and Rq are the reference's fixed-iteration divstep
// loops with masked swaps. Short polynomials come from a data-oblivious
// sorting network (Batcher's merge exchange). Decapsulation re-encrypts,
// compares the ciphertext in constant time and selects the implicit-rejection
// input rho with a mask. Branches and `%` remain only on public data: the
// lengths and radixes of the encodings, and the decoding of the public key
// and ciphertext. Key generation retries a non-invertible g, as the reference
// does; that reveals only that a discarded g was not invertible.

import 'dart:math';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:pointycastle/digests/sha512.dart';

const int _p = 761;
const int _q = 4591;
const int _w = 286;
const int _q12 = (_q - 1) ~/ 2; // 2295

const int _hashBytes = 32;
const int _smallBytes = (_p + 3) ~/ 4; // 191
const int _rqBytes = 1158;
const int _roundedBytes = 1007;

/// Bytes of a random-input source: [n] fresh bytes per call.
typedef Sntrup761RandomBytes = Uint8List Function(int n);

// ----- arithmetic mod q and mod 3, division-free

/// floor(2^40 / q) for [_fqFreeze].
const int _fqMul = (1 << 40) ~/ _q;

/// A multiple of q above 2^31, to make [_fqFreeze]'s operand non-negative.
const int _fqOffset = _q << 20;

/// x mod q, centred in [-(q-1)/2, (q-1)/2], for |x| < 2^31. The operand y is
/// below 2^33, so y * [_fqMul] stays below 2^61 and the Barrett quotient is
/// at most one short; the masked subtraction corrects it.
int _fqFreeze(int x) {
  final y = x + _q12 + _fqOffset;
  var r = y - ((y * _fqMul) >> 40) * _q;
  r -= _q;
  r += (r >> 63) & _q;
  return r - _q12;
}

/// floor(2^40 / 3) for [_f3Freeze].
const int _f3Mul = (1 << 40) ~/ 3;

/// x mod 3 in {-1, 0, 1}, for |x| < 2^20.
int _f3Freeze(int x) {
  final y = x + 1 + (3 << 20);
  var r = y - ((y * _f3Mul) >> 40) * 3;
  r -= 3;
  r += (r >> 63) & 3;
  return r - 1;
}

/// x mod 3 in {-1, 0, 1} for x in [-2, 2], with two masks.
int _f3Small(int x) => x - (((1 - x) >> 63) & 3) + (((x + 1) >> 63) & 3);

/// 1/a in Fq, as a^(q-2): a fixed number of multiplications.
int _fqRecip(int a) {
  var ai = a;
  for (var i = 1; i < _q - 2; i++) {
    ai = _fqFreeze(a * ai);
  }
  return ai;
}

/// -1 if x != 0, else 0 (x well inside the 64-bit range).
int _nonzeroMask(int x) => (x | -x) >> 63;

/// -1 if x < 0, else 0.
int _negativeMask(int x) => x >> 63;

// ----- small polynomials

/// 0 if [r] has weight w, else -1.
int _weightwMask(Int8List r) {
  var weight = 0;
  for (var i = 0; i < _p; i++) {
    weight += r[i] & 1;
  }
  return _nonzeroMask(weight - _w);
}

/// h = f * g in R3 = F3[x]/(x^p - x - 1). The products are summed exactly
/// (at most 3p in absolute value) and reduced once at the end, which gives
/// the same result as the reference's reduction after every step.
Int8List _r3Mult(Int8List f, Int8List g) {
  final fg = Int32List(2 * _p - 1);
  for (var i = 0; i < _p; i++) {
    final fi = f[i];
    for (var j = 0; j < _p; j++) {
      fg[i + j] += fi * g[j];
    }
  }
  for (var i = 2 * _p - 2; i >= _p; i--) {
    fg[i - _p] += fg[i];
    fg[i - _p + 1] += fg[i];
  }
  final h = Int8List(_p);
  for (var i = 0; i < _p; i++) {
    h[i] = _f3Freeze(fg[i]);
  }
  return h;
}

/// out = 1/in in R3; returns 0 if [input] is invertible, else -1 (and out
/// is then meaningless). Constant-time divstep loop of 2p - 1 iterations.
int _r3Recip(Int8List out, Int8List input) {
  final f = Int8List(_p + 1);
  final g = Int8List(_p + 1);
  final v = Int8List(_p + 1);
  final r = Int8List(_p + 1);
  r[0] = 1;
  f[0] = 1;
  f[_p - 1] = -1;
  f[_p] = -1;
  for (var i = 0; i < _p; i++) {
    g[_p - 1 - i] = input[i];
  }
  var delta = 1;

  for (var loop = 0; loop < 2 * _p - 1; loop++) {
    v.setRange(1, _p + 1, v); // v = x * v (setRange handles the overlap)
    v[0] = 0;

    final sign = -g[0] * f[0];
    final swap = _negativeMask(-delta) & _nonzeroMask(g[0]);
    delta ^= swap & (delta ^ -delta);
    delta += 1;

    // Conditional swap, then g = (g + sign * f) / x and r = r + sign * v.
    // The update of g[i + 1] lands in g[i]: the reference's update followed
    // by its shift (the new g[0] is always 0 and is dropped).
    var t = swap & (f[0] ^ g[0]);
    f[0] ^= t;
    t = swap & (v[0] ^ r[0]);
    v[0] ^= t;
    r[0] = _f3Small((r[0] ^ t) + sign * v[0]);
    for (var i = 1; i < _p + 1; i++) {
      final fi = f[i];
      final gi = g[i];
      t = swap & (fi ^ gi);
      final nf = fi ^ t;
      f[i] = nf;
      g[i - 1] = _f3Small((gi ^ t) + sign * nf);
      final vi = v[i];
      final ri = r[i];
      t = swap & (vi ^ ri);
      final nv = vi ^ t;
      v[i] = nv;
      r[i] = _f3Small((ri ^ t) + sign * nv);
    }
    g[_p] = 0;
  }

  final sign = f[0];
  for (var i = 0; i < _p; i++) {
    out[i] = sign * v[_p - 1 - i];
  }
  return _nonzeroMask(delta);
}

// ----- polynomials mod q

/// h = f * g in Rq = Fq[x]/(x^p - x - 1), g small. Exact sums (at most
/// 3p(q-1)/2 in absolute value), reduced once.
Int32List _rqMultSmall(Int32List f, Int8List g) {
  final fg = Int32List(2 * _p - 1);
  for (var i = 0; i < _p; i++) {
    final gi = g[i];
    for (var j = 0; j < _p; j++) {
      fg[i + j] += f[j] * gi;
    }
  }
  for (var i = 2 * _p - 2; i >= _p; i--) {
    fg[i - _p] += fg[i];
    fg[i - _p + 1] += fg[i];
  }
  final h = Int32List(_p);
  for (var i = 0; i < _p; i++) {
    h[i] = _fqFreeze(fg[i]);
  }
  return h;
}

/// out = 1/(3 * in) in Rq; returns 0 if invertible, else -1. For short
/// [input] it always succeeds (x^p - x - 1 is irreducible mod q).
int _rqRecip3(Int32List out, Int8List input) {
  final f = Int32List(_p + 1);
  final g = Int32List(_p + 1);
  final v = Int32List(_p + 1);
  final r = Int32List(_p + 1);
  r[0] = _fqRecip(3);
  f[0] = 1;
  f[_p - 1] = -1;
  f[_p] = -1;
  for (var i = 0; i < _p; i++) {
    g[_p - 1 - i] = input[i];
  }
  var delta = 1;

  for (var loop = 0; loop < 2 * _p - 1; loop++) {
    v.setRange(1, _p + 1, v); // v = x * v (setRange handles the overlap)
    v[0] = 0;

    final swap = _negativeMask(-delta) & _nonzeroMask(g[0]);
    delta ^= swap & (delta ^ -delta);
    delta += 1;

    // Conditional swap, then g = (f0 * g - g0 * f) / x and
    // r = f0 * r - g0 * v, fused as in [_r3Recip].
    var t = swap & (f[0] ^ g[0]);
    final f0 = f[0] ^ t;
    final g0 = g[0] ^ t;
    f[0] = f0;
    t = swap & (v[0] ^ r[0]);
    v[0] ^= t;
    r[0] = _fqFreeze(f0 * (r[0] ^ t) - g0 * v[0]);
    for (var i = 1; i < _p + 1; i++) {
      final fi = f[i];
      final gi = g[i];
      t = swap & (fi ^ gi);
      final nf = fi ^ t;
      f[i] = nf;
      g[i - 1] = _fqFreeze(f0 * (gi ^ t) - g0 * nf);
      final vi = v[i];
      final ri = r[i];
      t = swap & (vi ^ ri);
      final nv = vi ^ t;
      v[i] = nv;
      r[i] = _fqFreeze(f0 * (ri ^ t) - g0 * nv);
    }
    g[_p] = 0;
  }

  final scale = _fqRecip(f[0]);
  for (var i = 0; i < _p; i++) {
    out[i] = _fqFreeze(scale * v[_p - 1 - i]);
  }
  return _nonzeroMask(delta);
}

/// Round each coefficient to the nearest multiple of 3.
Int32List _round(Int32List a) {
  final out = Int32List(_p);
  for (var i = 0; i < _p; i++) {
    out[i] = a[i] - _f3Freeze(a[i]);
  }
  return out;
}

// ----- sorting to generate short polynomials

/// Sorts non-negative values below 2^32 in place with Batcher's merge
/// exchange (Knuth, TAOCP 5.2.2, Algorithm M): the comparisons made depend
/// only on the length, and each is a branch-free min/max.
@visibleForTesting
void sntrup761SortUint32(List<int> x) {
  final n = x.length;
  if (n < 2) return;
  var t = 0;
  while ((1 << t) < n) {
    t++;
  }
  for (var p = 1 << (t - 1); p > 0; p >>= 1) {
    var q = 1 << (t - 1);
    var r = 0;
    var d = p;
    for (;;) {
      for (var i = 0; i < n - d; i++) {
        if ((i & p) == r) {
          final a = x[i];
          final b = x[i + d];
          final swap = (b - a) >> 63; // -1 if b < a
          final s = (a ^ b) & swap;
          x[i] = a ^ s;
          x[i + d] = b ^ s;
        }
      }
      if (q == p) break;
      d = q - p;
      q >>= 1;
      r = p;
    }
  }
}

/// A short polynomial (exactly w coefficients ±1, the rest 0) from p random
/// 32-bit words, by sorting.
Int8List _shortFromList(List<int> input) {
  final l = List<int>.filled(_p, 0);
  for (var i = 0; i < _w; i++) {
    l[i] = input[i] & 0xfffffffe;
  }
  for (var i = _w; i < _p; i++) {
    l[i] = (input[i] & 0xfffffffc) | 1;
  }
  sntrup761SortUint32(l);
  final out = Int8List(_p);
  for (var i = 0; i < _p; i++) {
    out[i] = (l[i] & 3) - 1;
  }
  return out;
}

// ----- hashing

/// The first 32 bytes of SHA-512(b || input).
Uint8List _hashPrefix(int b, List<Uint8List> input) {
  final d = SHA512Digest()..updateByte(b);
  for (final part in input) {
    d.update(part, 0, part.length);
  }
  final h = Uint8List(64);
  d.doFinal(h, 0);
  return Uint8List.sublistView(h, 0, _hashBytes);
}

// ----- randomness (one 4-byte draw per word, as the reference does)

int _urandom32(Sntrup761RandomBytes randomBytes) {
  final c = randomBytes(4);
  return c[0] | (c[1] << 8) | (c[2] << 16) | (c[3] << 24);
}

Int8List _shortRandom(Sntrup761RandomBytes randomBytes) =>
    _shortFromList([for (var i = 0; i < _p; i++) _urandom32(randomBytes)]);

Int8List _smallRandom(Sntrup761RandomBytes randomBytes) {
  final out = Int8List(_p);
  for (var i = 0; i < _p; i++) {
    out[i] = (((_urandom32(randomBytes) & 0x3fffffff) * 3) >> 30) - 1;
  }
  return out;
}

// ----- encodings

/// Small polynomial, four coefficients per byte (p mod 4 = 1).
Uint8List _smallEncode(Int8List f) {
  final s = Uint8List(_smallBytes);
  var j = 0;
  for (var i = 0; i < _p ~/ 4; i++) {
    s[i] = (f[j] + 1) |
        ((f[j + 1] + 1) << 2) |
        ((f[j + 2] + 1) << 4) |
        ((f[j + 3] + 1) << 6);
    j += 4;
  }
  s[_p ~/ 4] = f[j] + 1;
  return s;
}

Int8List _smallDecode(Uint8List s, int offset) {
  final f = Int8List(_p);
  var j = 0;
  for (var i = 0; i < _p ~/ 4; i++) {
    var x = s[offset + i];
    f[j++] = (x & 3) - 1;
    x >>= 2;
    f[j++] = (x & 3) - 1;
    x >>= 2;
    f[j++] = (x & 3) - 1;
    x >>= 2;
    f[j++] = (x & 3) - 1;
  }
  f[j] = (s[offset + _p ~/ 4] & 3) - 1;
  return f;
}

/// The reference's mixed-radix Encode: 0 <= r[i] < m[i] < 16384. Branches
/// on the radixes only, which are public constants.
void _encode(BytesBuilder out, List<int> r, List<int> m) {
  final len = r.length;
  if (len == 1) {
    var rr = r[0];
    var mm = m[0];
    while (mm > 1) {
      out.addByte(rr & 0xff);
      rr >>= 8;
      mm = (mm + 255) >> 8;
    }
    return;
  }
  final half = (len + 1) ~/ 2;
  final r2 = List<int>.filled(half, 0);
  final m2 = List<int>.filled(half, 0);
  var i = 0;
  for (; i < len - 1; i += 2) {
    final m0 = m[i];
    var rr = r[i] + r[i + 1] * m0;
    var mm = m[i + 1] * m0;
    while (mm >= 16384) {
      out.addByte(rr & 0xff);
      rr >>= 8;
      mm = (mm + 255) >> 8;
    }
    r2[i ~/ 2] = rr;
    m2[i ~/ 2] = mm;
  }
  if (i < len) {
    r2[i ~/ 2] = r[i];
    m2[i ~/ 2] = m[i];
  }
  _encode(out, r2, m2);
}

/// Inverse of [_encode], reading from [s] at [pos]; returns the position
/// after the bytes read. Every output is reduced below its radix, so any
/// input decodes. Used on public data only (the public key and ciphertext).
int _decode(List<int> out, Uint8List s, int pos, List<int> m) {
  final len = m.length;
  if (len == 1) {
    if (m[0] == 1) {
      out[0] = 0;
    } else if (m[0] <= 256) {
      out[0] = s[pos] % m[0];
    } else {
      out[0] = (s[pos] + (s[pos + 1] << 8)) % m[0];
    }
    return pos;
  }
  final half = (len + 1) ~/ 2;
  final r2 = List<int>.filled(half, 0);
  final m2 = List<int>.filled(half, 0);
  final bottomr = List<int>.filled(len ~/ 2, 0);
  final bottomt = List<int>.filled(len ~/ 2, 0);
  var i = 0;
  for (; i < len - 1; i += 2) {
    final mm = m[i] * m[i + 1];
    if (mm > 256 * 16383) {
      bottomt[i ~/ 2] = 256 * 256;
      bottomr[i ~/ 2] = s[pos] + 256 * s[pos + 1];
      pos += 2;
      m2[i ~/ 2] = (((mm + 255) >> 8) + 255) >> 8;
    } else if (mm >= 16384) {
      bottomt[i ~/ 2] = 256;
      bottomr[i ~/ 2] = s[pos];
      pos += 1;
      m2[i ~/ 2] = (mm + 255) >> 8;
    } else {
      bottomt[i ~/ 2] = 1;
      bottomr[i ~/ 2] = 0;
      m2[i ~/ 2] = mm;
    }
  }
  if (i < len) m2[i ~/ 2] = m[i];
  pos = _decode(r2, s, pos, m2);
  var o = 0;
  for (i = 0; i < len - 1; i += 2) {
    final rr = bottomr[i ~/ 2] + bottomt[i ~/ 2] * r2[i ~/ 2];
    out[o++] = rr % m[i];
    out[o++] = (rr ~/ m[i]) % m[i + 1];
  }
  if (i < len) out[o] = r2[i ~/ 2];
  return pos;
}

final List<int> _rqRadix = List<int>.filled(_p, _q);
final List<int> _roundedRadix = List<int>.filled(_p, (_q + 2) ~/ 3);

Uint8List _rqEncode(Int32List r) {
  final out = BytesBuilder(copy: false);
  _encode(out, [for (final c in r) c + _q12], _rqRadix);
  return out.takeBytes();
}

Int32List _rqDecode(Uint8List s, int offset) {
  final r = List<int>.filled(_p, 0);
  _decode(r, s, offset, _rqRadix);
  return Int32List.fromList([for (final c in r) c - _q12]);
}

Uint8List _roundedEncode(Int32List r) {
  final out = BytesBuilder(copy: false);
  _encode(out, [for (final c in r) ((c + _q12) * 10923) >> 15], _roundedRadix);
  return out.takeBytes();
}

Int32List _roundedDecode(Uint8List s) {
  final r = List<int>.filled(_p, 0);
  _decode(r, s, 0, _roundedRadix);
  return Int32List.fromList([for (final c in r) c * 3 - _q12]);
}

// ----- the core and the KEM

/// Ciphertext bytes (rounded polynomial || confirmation) for input [r]
/// under [pk], with cache = Hash4(pk). Returns (ciphertext, encoded r).
(Uint8List, Uint8List) _hide(Int8List r, Uint8List pk, Uint8List cache) {
  final rEnc = _smallEncode(r);
  final c = _roundedEncode(_round(_rqMultSmall(_rqDecode(pk, 0), r)));
  final confirm = _hashPrefix(2, [_hashPrefix(3, [rEnc]), cache]);
  final ct = Uint8List(Sntrup761.ciphertextLength)
    ..setRange(0, _roundedBytes, c)
    ..setRange(_roundedBytes, Sntrup761.ciphertextLength, confirm);
  return (ct, rEnc);
}

/// An sntrup761 key pair.
class Sntrup761KeyPair {
  Sntrup761KeyPair(this.publicKey, this.secretKey);

  /// 1158 bytes.
  final Uint8List publicKey;

  /// 1763 bytes: f || 1/g || publicKey || rho || Hash4(publicKey).
  final Uint8List secretKey;
}

/// Streamlined NTRU Prime sntrup761, the KEM of sntrup761x25519-sha512.
abstract final class Sntrup761 {
  static const publicKeyLength = _rqBytes; // 1158
  static const secretKeyLength =
      2 * _smallBytes + _rqBytes + _smallBytes + _hashBytes; // 1763
  static const ciphertextLength = _roundedBytes + _hashBytes; // 1039
  static const sharedSecretLength = _hashBytes; // 32

  static final _random = Random.secure();

  static Uint8List _secureRandomBytes(int n) {
    final out = Uint8List(n);
    for (var i = 0; i < n; i++) {
      out[i] = _random.nextInt(256);
    }
    return out;
  }

  /// A fresh key pair from the platform's secure random source.
  static Sntrup761KeyPair generateKeyPair() => keyGenWith(_secureRandomBytes);

  /// Key generation drawing its randomness from [randomBytes], in the
  /// reference's order and call sizes (four bytes per 32-bit word for g, with
  /// retries, then f; then the 191 bytes of rho), so a deterministic source
  /// reproduces the published known-answer tests. Tests only.
  @visibleForTesting
  static Sntrup761KeyPair keyGenWith(Sntrup761RandomBytes randomBytes) {
    final ginv = Int8List(_p);
    for (;;) {
      final g = _smallRandom(randomBytes);
      if (_r3Recip(ginv, g) == 0) {
        final f = _shortRandom(randomBytes);
        final finv = Int32List(_p);
        _rqRecip3(finv, f); // always succeeds for short f
        final pk = _rqEncode(_rqMultSmall(finv, g));
        final rho = randomBytes(_smallBytes);
        final sk = Uint8List(secretKeyLength);
        var o = 0;
        sk.setAll(o, _smallEncode(f));
        o += _smallBytes;
        sk.setAll(o, _smallEncode(ginv));
        o += _smallBytes;
        sk.setAll(o, pk);
        o += _rqBytes;
        sk.setAll(o, rho);
        o += _smallBytes;
        sk.setAll(o, _hashPrefix(4, [pk]));
        return Sntrup761KeyPair(pk, sk);
      }
    }
  }

  /// Encapsulates to [publicKey]: returns (shared secret, ciphertext).
  static (Uint8List, Uint8List) encapsulate(Uint8List publicKey) =>
      encapsulateWith(publicKey, _secureRandomBytes);

  /// [encapsulate] with randomness from [randomBytes]. Tests only.
  @visibleForTesting
  static (Uint8List, Uint8List) encapsulateWith(
    Uint8List publicKey,
    Sntrup761RandomBytes randomBytes,
  ) {
    if (publicKey.length != publicKeyLength) {
      throw ArgumentError.value(
          publicKey.length, 'publicKey.length', 'must be $publicKeyLength');
    }
    final cache = _hashPrefix(4, [publicKey]);
    final r = _shortRandom(randomBytes);
    final (ct, rEnc) = _hide(r, publicKey, cache);
    final k = _hashPrefix(1, [_hashPrefix(3, [rEnc]), ct]);
    return (k, ct);
  }

  /// Decapsulates [ciphertext] with [secretKey]. Never fails on a
  /// ciphertext of the right length: one that does not re-encrypt to itself
  /// yields the implicit-rejection secret Hash0(Hash3(rho) || ciphertext),
  /// selected without a branch.
  static Uint8List decapsulate(Uint8List secretKey, Uint8List ciphertext) {
    if (secretKey.length != secretKeyLength) {
      throw ArgumentError.value(
          secretKey.length, 'secretKey.length', 'must be $secretKeyLength');
    }
    if (ciphertext.length != ciphertextLength) {
      throw ArgumentError.value(ciphertext.length, 'ciphertext.length',
          'must be $ciphertextLength');
    }
    const pkOffset = 2 * _smallBytes;
    const rhoOffset = pkOffset + _rqBytes;
    const cacheOffset = rhoOffset + _smallBytes;
    final pk = Uint8List.sublistView(secretKey, pkOffset, rhoOffset);
    final rho = Uint8List.sublistView(secretKey, rhoOffset, cacheOffset);
    final cache = Uint8List.sublistView(secretKey, cacheOffset);

    // ZDecrypt.
    final f = _smallDecode(secretKey, 0);
    final ginv = _smallDecode(secretKey, _smallBytes);
    final c = _roundedDecode(ciphertext);
    final cf = _rqMultSmall(c, f);
    final e = Int8List(_p);
    for (var i = 0; i < _p; i++) {
      e[i] = _f3Freeze(_fqFreeze(3 * cf[i]));
    }
    final ev = _r3Mult(e, ginv);
    final mask = _weightwMask(ev); // 0 if weight w, else -1
    final r = Int8List(_p);
    for (var i = 0; i < _w; i++) {
      r[i] = ((ev[i] ^ 1) & ~mask) ^ 1;
    }
    for (var i = _w; i < _p; i++) {
      r[i] = ev[i] & ~mask;
    }

    // Re-encrypt and compare.
    final (cnew, rEnc) = _hide(r, pk, cache);
    var diff = 0;
    for (var i = 0; i < ciphertextLength; i++) {
      diff |= ciphertext[i] ^ cnew[i];
    }
    final ok = (1 & ((diff - 1) >> 8)) - 1; // 0 if equal, else -1
    for (var i = 0; i < _smallBytes; i++) {
      rEnc[i] ^= ok & (rEnc[i] ^ rho[i]);
    }
    return _hashPrefix(1 + ok, [_hashPrefix(3, [rEnc]), ciphertext]);
  }
}

// ----- test hooks for the internal encodings and reductions

@visibleForTesting
int sntrup761FqFreeze(int x) => _fqFreeze(x);

/// Whether the small polynomial [g] is invertible in R3, and if so 1/g.
@visibleForTesting
List<int>? sntrup761R3Recip(List<int> g) {
  final out = Int8List(_p);
  return _r3Recip(out, Int8List.fromList(g)) == 0 ? out : null;
}

/// f * g in R3.
@visibleForTesting
List<int> sntrup761R3Mult(List<int> f, List<int> g) =>
    _r3Mult(Int8List.fromList(f), Int8List.fromList(g));

@visibleForTesting
int sntrup761F3Freeze(int x) => _f3Freeze(x);

/// Coefficients in [-(q-1)/2, (q-1)/2] to 1158 bytes.
@visibleForTesting
Uint8List sntrup761RqEncode(List<int> r) => _rqEncode(Int32List.fromList(r));

@visibleForTesting
List<int> sntrup761RqDecode(Uint8List s) => _rqDecode(s, 0);

/// Multiples of 3 in [-(q-1)/2, (q-1)/2] to 1007 bytes.
@visibleForTesting
Uint8List sntrup761RoundedEncode(List<int> r) =>
    _roundedEncode(Int32List.fromList(r));

@visibleForTesting
List<int> sntrup761RoundedDecode(Uint8List s) => _roundedDecode(s);

/// Coefficients in {-1, 0, 1} to 191 bytes.
@visibleForTesting
Uint8List sntrup761SmallEncode(List<int> f) =>
    _smallEncode(Int8List.fromList(f));

@visibleForTesting
List<int> sntrup761SmallDecode(Uint8List s) => _smallDecode(s, 0);
