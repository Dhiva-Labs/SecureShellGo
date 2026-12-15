// sntrup761 in the vendored dartssh2 (third_party/dartssh2): known-answer
// tests, self-consistency, implicit rejection and encodings.
//
// test/pq/vectors/sntrup761_kat.rsp holds the first entries of the sntrup761
// KAT file (NIST PQCgenKAT_kem format, from Bouncy Castle's bc-test-data; the
// file records the source commit and the sha256 of the original). The KAT
// generator's randombytes is the NIST AES-256-CTR DRBG, reimplemented below
// with pointycastle's AES so the keypair, encapsulation and decapsulation
// reproduce each entry byte for byte.

// ignore_for_file: implementation_imports

import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:dartssh2/src/kex/sntrup761.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pointycastle/export.dart';

Uint8List _hex(String s) => Uint8List.fromList([
  for (var i = 0; i < s.length; i += 2)
    int.parse(s.substring(i, i + 2), radix: 16),
]);

/// The NIST PQC AES-256-CTR DRBG (rng.c of the PQC KAT generator), no
/// personalization string. Each [randomBytes] call takes fresh counter
/// blocks and then updates key and V, so call sizes matter.
class _NistDrbg {
  _NistDrbg(Uint8List seed) {
    assert(seed.length == 48);
    _update(seed);
  }

  var _key = Uint8List(32);
  var _v = Uint8List(16);

  void _incV() {
    for (var j = 15; j >= 0; j--) {
      if (_v[j] == 0xff) {
        _v[j] = 0;
      } else {
        _v[j]++;
        break;
      }
    }
  }

  Uint8List _aes(Uint8List block) {
    final aes = AESEngine()..init(true, KeyParameter(_key));
    final out = Uint8List(16);
    aes.processBlock(block, 0, out, 0);
    return out;
  }

  void _update(Uint8List? provided) {
    final temp = Uint8List(48);
    for (var i = 0; i < 3; i++) {
      _incV();
      temp.setRange(16 * i, 16 * i + 16, _aes(_v));
    }
    if (provided != null) {
      for (var i = 0; i < 48; i++) {
        temp[i] ^= provided[i];
      }
    }
    _key = Uint8List.fromList(temp.sublist(0, 32));
    _v = Uint8List.fromList(temp.sublist(32, 48));
  }

  Uint8List randomBytes(int n) {
    final out = Uint8List(n);
    var i = 0;
    while (i < n) {
      _incV();
      final block = _aes(_v);
      final take = min(16, n - i);
      out.setRange(i, i + take, block);
      i += take;
    }
    _update(null);
    return out;
  }
}

List<Map<String, String>> _readKat() {
  final entries = <Map<String, String>>[];
  Map<String, String>? cur;
  for (final line
      in File('test/pq/vectors/sntrup761_kat.rsp').readAsLinesSync()) {
    if (line.startsWith('#') || line.trim().isEmpty) continue;
    final parts = line.split(' = ');
    if (parts[0] == 'count') {
      cur = {};
      entries.add(cur);
    }
    cur![parts[0]] = parts[1].trim();
  }
  return entries;
}

Uint8List _sha512Prefix(int b, List<int> input) {
  final d = SHA512Digest()..updateByte(b);
  final bytes = Uint8List.fromList(input);
  d.update(bytes, 0, bytes.length);
  final out = Uint8List(64);
  d.doFinal(out, 0);
  return out.sublist(0, 32);
}

/// A seeded, deterministic byte source for the self-consistency tests.
Sntrup761RandomBytes _seeded(int seed) {
  final rnd = Random(seed);
  return (n) => Uint8List.fromList(List.generate(n, (_) => rnd.nextInt(256)));
}

void main() {
  group('sntrup761 known-answer tests', () {
    final kat = _readKat();

    test('vector file holds 10 entries of the expected sizes', () {
      expect(kat, hasLength(10));
      for (final e in kat) {
        expect(_hex(e['seed']!), hasLength(48));
        expect(_hex(e['pk']!), hasLength(1158));
        expect(_hex(e['sk']!), hasLength(1763));
        expect(_hex(e['ct']!), hasLength(1039));
        expect(_hex(e['ss']!), hasLength(32));
      }
    });

    for (final e in kat) {
      test('count ${e['count']}: keypair, encapsulation and decapsulation '
          'reproduce pk, sk, ct and ss', () {
        final drbg = _NistDrbg(_hex(e['seed']!));
        final pair = Sntrup761.keyGenWith(drbg.randomBytes);
        expect(pair.publicKey, _hex(e['pk']!));
        expect(pair.secretKey, _hex(e['sk']!));
        final (ss, ct) = Sntrup761.encapsulateWith(
          pair.publicKey,
          drbg.randomBytes,
        );
        expect(ct, _hex(e['ct']!));
        expect(ss, _hex(e['ss']!));
        expect(Sntrup761.decapsulate(pair.secretKey, ct), _hex(e['ss']!));
      });

      test('count ${e['count']}: decapsulating the published ct with the '
          'published sk gives ss', () {
        expect(
          Sntrup761.decapsulate(_hex(e['sk']!), _hex(e['ct']!)),
          _hex(e['ss']!),
        );
      });
    }
  });

  group('sntrup761 self-consistency', () {
    test('sizes are exact', () {
      expect(Sntrup761.publicKeyLength, 1158);
      expect(Sntrup761.secretKeyLength, 1763);
      expect(Sntrup761.ciphertextLength, 1039);
      expect(Sntrup761.sharedSecretLength, 32);
      final pair = Sntrup761.generateKeyPair();
      expect(pair.publicKey, hasLength(1158));
      expect(pair.secretKey, hasLength(1763));
      final (ss, ct) = Sntrup761.encapsulate(pair.publicKey);
      expect(ss, hasLength(32));
      expect(ct, hasLength(1039));
    });

    test('secret key embeds pk and Hash4(pk)', () {
      final pair = Sntrup761.keyGenWith(_seeded(7));
      expect(pair.secretKey.sublist(382, 382 + 1158), pair.publicKey);
      expect(
        pair.secretKey.sublist(1763 - 32),
        _sha512Prefix(4, pair.publicKey),
      );
    });

    test('120 seeds: decapsulate(encapsulate(pk)) == ss; tampered '
        'ciphertexts give the exact implicit-rejection secret', () {
      final rnd = Random(761);
      for (var seed = 0; seed < 120; seed++) {
        final source = _seeded(seed);
        final pair = Sntrup761.keyGenWith(source);
        final (ss, ct) = Sntrup761.encapsulateWith(pair.publicKey, source);
        expect(Sntrup761.decapsulate(pair.secretKey, ct), ss,
            reason: 'seed $seed');

        // Flip one bit, in the rounded polynomial or in the confirmation.
        final tampered = Uint8List.fromList(ct);
        final pos = seed.isEven ? rnd.nextInt(1007) : 1007 + rnd.nextInt(32);
        tampered[pos] ^= 1 << rnd.nextInt(8);
        final rho = pair.secretKey.sublist(382 + 1158, 382 + 1158 + 191);
        final expected = _sha512Prefix(0, [
          ..._sha512Prefix(3, rho),
          ...tampered,
        ]);
        final got = Sntrup761.decapsulate(pair.secretKey, tampered);
        expect(got, expected, reason: 'seed $seed, byte $pos');
        expect(got, isNot(ss));
        // Deterministic.
        expect(Sntrup761.decapsulate(pair.secretKey, tampered), got);
      }
    });

    test('arbitrary 1039-byte ciphertexts decapsulate without throwing, to '
        'the implicit-rejection secret', () {
      final pair = Sntrup761.keyGenWith(_seeded(99));
      final rho = pair.secretKey.sublist(382 + 1158, 382 + 1158 + 191);
      final rnd = Random(4591);
      final inputs = [
        Uint8List(1039),
        Uint8List(1039)..fillRange(0, 1039, 0xff),
        Uint8List(1039)..fillRange(0, 1039, 0x5a),
        for (var i = 0; i < 5; i++)
          Uint8List.fromList(List.generate(1039, (_) => rnd.nextInt(256))),
      ];
      for (final c in inputs) {
        expect(
          Sntrup761.decapsulate(pair.secretKey, c),
          _sha512Prefix(0, [..._sha512Prefix(3, rho), ...c]),
        );
      }
    });

    test('fresh randomness: two key pairs and two encapsulations differ', () {
      final a = Sntrup761.generateKeyPair();
      final b = Sntrup761.generateKeyPair();
      expect(a.publicKey, isNot(b.publicKey));
      final (ss1, ct1) = Sntrup761.encapsulate(a.publicKey);
      final (ss2, ct2) = Sntrup761.encapsulate(a.publicKey);
      expect(ct1, isNot(ct2));
      expect(ss1, isNot(ss2));
      expect(Sntrup761.decapsulate(a.secretKey, ct1), ss1);
      expect(Sntrup761.decapsulate(a.secretKey, ct2), ss2);
    });

    test('wrong key and ciphertext lengths are rejected', () {
      final pair = Sntrup761.keyGenWith(_seeded(1));
      expect(
        () => Sntrup761.encapsulate(Uint8List(1157)),
        throwsArgumentError,
      );
      expect(
        () => Sntrup761.decapsulate(pair.secretKey, Uint8List(1038)),
        throwsArgumentError,
      );
      expect(
        () => Sntrup761.decapsulate(pair.secretKey, Uint8List(1040)),
        throwsArgumentError,
      );
      expect(
        () => Sntrup761.decapsulate(Uint8List(1762), Uint8List(1039)),
        throwsArgumentError,
      );
    });
  });

  group('sntrup761 internals', () {
    test('the sorting network sorts like List.sort, including ties and '
        'the full 32-bit range', () {
      final rnd = Random(286);
      for (final n in [0, 1, 2, 3, 5, 16, 17, 100, 761, 1024, 1025]) {
        for (var trial = 0; trial < 5; trial++) {
          final x = List.generate(n, (_) {
            switch (trial) {
              case 0:
                return rnd.nextInt(4); // many ties
              case 1:
                return 0xffffffff - rnd.nextInt(3);
              default:
                return (rnd.nextInt(1 << 16) << 16) | rnd.nextInt(1 << 16);
            }
          });
          final expected = [...x]..sort();
          sntrup761SortUint32(x);
          expect(x, expected, reason: 'n=$n trial=$trial');
        }
      }
    });

    test('Rq, rounded and small encodings round-trip for random and '
        'extreme polynomials, at the exact sizes', () {
      final rnd = Random(1531);
      List<int> poly(int Function() coeff) => List.generate(761, (_) => coeff());
      final rqCases = [
        poly(() => -2295),
        poly(() => 2295),
        poly(() => 0),
        for (var i = 0; i < 20; i++) poly(() => rnd.nextInt(4591) - 2295),
      ];
      for (final r in rqCases) {
        final enc = sntrup761RqEncode(r);
        expect(enc, hasLength(1158));
        expect(sntrup761RqDecode(enc), r);
      }
      final roundedCases = [
        poly(() => -2295),
        poly(() => 2295),
        for (var i = 0; i < 20; i++) poly(() => 3 * rnd.nextInt(1531) - 2295),
      ];
      for (final r in roundedCases) {
        final enc = sntrup761RoundedEncode(r);
        expect(enc, hasLength(1007));
        expect(sntrup761RoundedDecode(enc), r);
      }
      final smallCases = [
        poly(() => -1),
        poly(() => 1),
        for (var i = 0; i < 20; i++) poly(() => rnd.nextInt(3) - 1),
      ];
      for (final f in smallCases) {
        final enc = sntrup761SmallEncode(f);
        expect(enc, hasLength(191));
        expect(sntrup761SmallDecode(enc), f);
      }
    });

    test('any 1158 or 1007 bytes decode to in-range coefficients', () {
      final rnd = Random(2295);
      for (var i = 0; i < 20; i++) {
        final rq = sntrup761RqDecode(
          Uint8List.fromList(List.generate(1158, (_) => rnd.nextInt(256))),
        );
        expect(rq.every((c) => c >= -2295 && c <= 2295), isTrue);
        final rounded = sntrup761RoundedDecode(
          Uint8List.fromList(List.generate(1007, (_) => rnd.nextInt(256))),
        );
        expect(
          rounded.every((c) => c >= -2295 && c <= 2295 && (c + 2295) % 3 == 0),
          isTrue,
        );
      }
    });

    test('R3 inversion: 1/g * g == 1 for invertible g, and non-invertible '
        'g (the case key generation retries) is reported', () {
      final rnd = Random(3);
      final one = List<int>.filled(761, 0)..[0] = 1;
      var inverted = 0;
      for (var i = 0; i < 10; i++) {
        final g = List.generate(761, (_) => rnd.nextInt(3) - 1);
        final inv = sntrup761R3Recip(g);
        if (inv != null) {
          expect(sntrup761R3Mult(inv, g), one);
          inverted++;
        }
      }
      expect(inverted, greaterThan(0));
      // The zero polynomial has no inverse: the reported failure is what
      // makes key generation draw a new g.
      expect(sntrup761R3Recip(List<int>.filled(761, 0)), isNull);
      expect(sntrup761R3Recip(one), one);
    });

    test('division-free reductions agree with %, across their input ranges',
        () {
      int fq(int x) => (x + 2295) % 4591 - 2295;
      int f3(int x) => (x + 1) % 3 - 1;
      final rnd = Random(3);
      final fqInputs = [
        -(1 << 31) + 1, (1 << 31) - 1, -4591, -2296, -2295, 0, 2295, 2296,
        4591, 10535050, -10535050,
        for (var i = 0; i < 20000; i++) rnd.nextInt(1 << 32) - (1 << 31),
        for (var i = -20000; i < 20000; i++) i,
      ];
      for (final x in fqInputs) {
        expect(sntrup761FqFreeze(x), fq(x), reason: 'Fq $x');
      }
      final f3Inputs = [
        -(1 << 20) + 1, (1 << 20) - 1,
        for (var i = 0; i < 20000; i++) rnd.nextInt(1 << 21) - (1 << 20),
        for (var i = -5000; i < 5000; i++) i,
      ];
      for (final x in f3Inputs) {
        expect(sntrup761F3Freeze(x), f3(x), reason: 'F3 $x');
      }
    });
  });
}
