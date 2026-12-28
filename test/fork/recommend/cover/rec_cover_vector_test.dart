import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_vector.dart';

void main() {
  test('normalize', () {
    expect(normalizeVector(Float32List.fromList([3, 0, -4])), [closeTo(0.6, 1e-6), 0, closeTo(-0.8, 1e-6)]);
    expect(normalizeVector(Float32List(3)), isNull);
    expect(normalizeVector(Float32List.fromList([1, double.nan])), isNull);
    expect(normalizeVector(Float32List.fromList([1, double.infinity])), isNull);
  });

  test('int8 round trip', () {
    math.Random random = math.Random(1);
    Float32List vector = normalizeVector(Float32List.fromList(List.generate(1280, (_) => random.nextDouble() - 0.5)))!;
    Float32List restored = dequantizeVector(quantizeVector(vector, 254), 254);
    for (int i = 0; i < vector.length; i++) {
      expect(restored[i], closeTo(vector[i], 0.5 / 254 + 1e-6));
    }
    expect(cosineSimilarity(vector, restored), greaterThan(0.998));
  });

  test('int8 clips at 0.5', () {
    expect(quantizeVector(Float32List.fromList([0.5, -0.5, 0.9, -1, 0, 0.1]), 254), [127, -127, 127, -127, 0, 25]);
  });

  test('cosine', () {
    expect(cosineSimilarity([1, 2], [2, 4]), closeTo(1, 1e-12));
    expect(cosineSimilarity([1, 0], [0, 3]), 0);
    expect(() => cosineSimilarity([1], [1, 2]), throwsArgumentError);
  });
}
