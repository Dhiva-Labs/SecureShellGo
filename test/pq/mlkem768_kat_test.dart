// Known-answer tests for the vendored ML-KEM-768 (third_party/dartssh2),
// against NIST ACVP vectors. test/pq/vectors/mlkem768_acvp.json holds the
// ML-KEM-768 cases of ACVP-Server's ML-KEM-keyGen-FIPS203 and
// ML-KEM-encapDecap-FIPS203 internalProjection.json, trimmed; the file
// records the source commit and the sha256 of each original.

// ignore_for_file: implementation_imports

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/src/kex/mlkem768.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pointycastle/digests/shake.dart';

Uint8List _hex(String s) => Uint8List.fromList([
  for (var i = 0; i < s.length; i += 2)
    int.parse(s.substring(i, i + 2), radix: 16),
]);

String _toHex(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

void main() {
  final vectors =
      jsonDecode(File('test/pq/vectors/mlkem768_acvp.json').readAsStringSync())
          as Map<String, dynamic>;
  List<Map<String, dynamic>> cases(String name) =>
      (vectors[name] as List).cast<Map<String, dynamic>>();

  test('vector file holds the expected ML-KEM-768 case counts', () {
    expect(cases('keyGen'), hasLength(25));
    expect(cases('encapsulation'), hasLength(25));
    expect(cases('decapsulation'), hasLength(10));
    expect(cases('encapsulationKeyCheck'), hasLength(10));
    expect(cases('decapsulationKeyCheck'), hasLength(10));
  });

  group('ACVP ML-KEM-768 keyGen (d, z -> ek, dk)', () {
    for (final t in cases('keyGen')) {
      test('tcId ${t['tcId']}', () {
        final pair = MlKem768.keyGenInternal(_hex(t['d']), _hex(t['z']));
        expect(_toHex(pair.ek), (t['ek'] as String).toLowerCase());
        expect(_toHex(pair.dk), (t['dk'] as String).toLowerCase());
      });
    }
  });

  group('ACVP ML-KEM-768 encapsulation (ek, m -> c, K)', () {
    for (final t in cases('encapsulation')) {
      test('tcId ${t['tcId']}', () {
        final (key, c) = MlKem768.encapsulateInternal(
          _hex(t['ek']),
          _hex(t['m']),
        );
        expect(_toHex(c), (t['c'] as String).toLowerCase());
        expect(_toHex(key), (t['k'] as String).toLowerCase());
      });
    }
  });

  group('ACVP ML-KEM-768 decapsulation (dk, c -> K)', () {
    for (final t in cases('decapsulation')) {
      test('tcId ${t['tcId']} (${t['reason']})', () {
        final key = MlKem768.decapsulate(_hex(t['dk']), _hex(t['c']));
        expect(_toHex(key), (t['k'] as String).toLowerCase());
      });
    }

    test('covers both valid and implicitly rejected ciphertexts', () {
      final passed = cases('decapsulation').map((t) => t['testPassed']).toSet();
      expect(passed, {true, false});
    });

    test('a modified ciphertext yields J(z || c), not the real key', () {
      // Re-derive what implicit rejection must return for each modified
      // ciphertext, independently of decapsulate's own selection logic.
      for (final t in cases(
        'decapsulation',
      ).where((t) => t['testPassed'] == false)) {
        final dk = _hex(t['dk']);
        final c = _hex(t['c']);
        final z = dk.sublist(2400 - 32);
        final expected = _shake256(Uint8List.fromList([...z, ...c]), 32);
        expect(_toHex(MlKem768.decapsulate(dk, c)), _toHex(expected));
      }
    });
  });

  group('ACVP ML-KEM-768 encapsulation key check', () {
    for (final t in cases('encapsulationKeyCheck')) {
      test('tcId ${t['tcId']} (${t['reason']})', () {
        final ek = _hex(t['ek']);
        expect(MlKem768.checkEncapsulationKey(ek), t['testPassed']);
        if (t['testPassed'] == false) {
          expect(
            () => MlKem768.encapsulateInternal(ek, Uint8List(32)),
            throwsArgumentError,
          );
        }
      });
    }
  });

  group('ACVP ML-KEM-768 decapsulation key check', () {
    for (final t in cases('decapsulationKeyCheck')) {
      test('tcId ${t['tcId']} (${t['reason']})', () {
        final dk = _hex(t['dk']);
        expect(MlKem768.checkDecapsulationKey(dk), t['testPassed']);
        if (t['testPassed'] == false) {
          expect(
            () => MlKem768.decapsulate(dk, Uint8List(1088)),
            throwsArgumentError,
          );
        }
      });
    }
  });

  group('ML-KEM-768 round trip and input lengths', () {
    test('random key pairs agree on the shared key', () {
      for (var i = 0; i < 20; i++) {
        final pair = MlKem768.generateKeyPair();
        expect(pair.ek, hasLength(1184));
        expect(pair.dk, hasLength(2400));
        final (key, c) = MlKem768.encapsulate(pair.ek);
        expect(c, hasLength(1088));
        expect(MlKem768.decapsulate(pair.dk, c), key);
      }
    });

    test('rejects a ciphertext of the wrong length', () {
      final pair = MlKem768.generateKeyPair();
      expect(
        () => MlKem768.decapsulate(pair.dk, Uint8List(1087)),
        throwsArgumentError,
      );
      expect(
        () => MlKem768.decapsulate(pair.dk, Uint8List(1089)),
        throwsArgumentError,
      );
    });

    test('rejects an encapsulation key of the wrong length', () {
      expect(
        () => MlKem768.encapsulateInternal(Uint8List(1183), Uint8List(32)),
        throwsArgumentError,
      );
    });
  });

  group('compression matches the exact FIPS 203 rounding', () {
    // Compress_d(x) = round(2^d * x / q) mod 2^d, round-half-up; checked for
    // every x in [0, q) against plain integer division.
    for (final d in [1, 4, 10]) {
      test('Compress_$d over all of Z_q', () {
        for (var x = 0; x < 3329; x++) {
          final exact =
              (((x << (d + 1)) + 3329) ~/ (2 * 3329)) & ((1 << d) - 1);
          expect(mlkemCompress(x, d), exact, reason: 'x = $x');
        }
      });
      test('Decompress_$d over all of [0, 2^$d)', () {
        for (var y = 0; y < (1 << d); y++) {
          final exact = ((y * 3329 * 2) + (1 << d)) ~/ (1 << (d + 1));
          expect(mlkemDecompress(y, d), exact, reason: 'y = $y');
        }
      });
    }
  });
}

Uint8List _shake256(Uint8List input, int length) {
  final xof = SHAKEDigest(256)..update(input, 0, input.length);
  final out = Uint8List(length);
  xof.doOutput(out, 0, length);
  return out;
}
