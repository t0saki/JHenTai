import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_branch.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_head.dart';
import 'package:jhentai/src/fork/recommend/rec_constants.dart';

import 'rec_cover_test_util.dart';

/// Gauss-Jordan elimination with pivoting on the normal equations
List<double> _solveSlowly(List<List<double>> z, List<double> y, double lambda) {
  int d = z.first.length;
  List<List<double>> m = [
    for (int i = 0; i < d; i++)
      [
        for (int j = 0; j < d; j++) z.fold<double>(i == j ? lambda : 0, (sum, row) => sum + row[i] * row[j]),
        [for (int row = 0; row < y.length; row++) z[row][i] * y[row]].fold<double>(0, (sum, value) => sum + value),
      ],
  ];
  for (int column = 0; column < d; column++) {
    int pivot = column;
    for (int row = column; row < d; row++) {
      pivot = m[row][column].abs() > m[pivot][column].abs() ? row : pivot;
    }
    List<double> tmp = m[column];
    m[column] = m[pivot];
    m[pivot] = tmp;
    for (int row = 0; row < d; row++) {
      if (row != column) {
        double factor = m[row][column] / m[column][column];
        for (int k = column; k <= d; k++) {
          m[row][k] -= factor * m[column][k];
        }
      }
    }
  }
  return [for (int i = 0; i < d; i++) m[i][d] / m[i][i]];
}

RecCoverHead _headOf(RecCoverTrainingOutput output) => RecCoverHead(
      meta: buildHeadMeta(),
      mean: output.mean,
      inverseStd: output.inverseStd,
      weights: output.weights,
    );

void main() {
  group('Cholesky', () {
    test('by hand: L = [2 0; 1 3]', () {
      Float64List a = Float64List.fromList([4, 99, 2, 10]);
      Float64List b = Float64List.fromList([8, 22]);
      solveCholesky(a, b);
      expect([a[0], a[2], a[3]], [2, 1, 3]);
      expect(b, [closeTo(1, 1e-12), closeTo(2, 1e-12)]);
    });

    test('refuses what is not positive definite', () {
      expect(() => solveCholesky(Float64List.fromList([1, 0, 2, 1]), Float64List(2)), throwsStateError);
      expect(() => solveCholesky(Float64List.fromList([double.nan]), Float64List(1)), throwsStateError);
      expect(() => solveCholesky(Float64List(3), Float64List(2)), throwsArgumentError);
    });
  });

  group('ridge', () {
    test('by hand', () {
      /// ZᵀZ = [2 0; 0 8], Zᵀy = [2, 8], λ = 2
      Float64List w = solveRidge(
        Float64List.fromList([1, 2, 1, -2]),
        Float64List.fromList([3, -1]),
        dimension: 2,
        lambda: 2,
      );
      expect(w, [closeTo(0.5, 1e-12), closeTo(0.8, 1e-12)]);
    });

    test('equals a slow solution on random data, whatever the number of samples', () {
      math.Random random = math.Random(7);
      for ((int n, int d) size in [(1, 3), (2, 5), (3, 1), (4, 4), (37, 11), (30, 40), (41, 8)]) {
        List<List<double>> z = List.generate(size.$1, (_) => List.generate(size.$2, (_) => random.nextDouble() * 2 - 1));
        List<double> y = List.generate(size.$1, (_) => random.nextDouble() - 0.5);
        Float64List w = solveRidge(Float64List.fromList([for (List<double> row in z) ...row]), Float64List.fromList(y), dimension: size.$2, lambda: 0.7);
        List<double> expected = _solveSlowly(z, y, 0.7);
        for (int i = 0; i < size.$2; i++) {
          expect(w[i], closeTo(expected[i], 1e-9), reason: '$size, weight $i');
        }
      }
    });
  });

  group('training', () {
    /// Positives have a larger first and a smaller second value, the third is noise and the fourth constant
    RecCoverTrainingInput build({int nPos = 60, int nNeg = 120, int seed = 3}) {
      math.Random random = math.Random(seed);
      return RecCoverTrainingInput(
        dimension: 4,
        scale: 254,
        nPos: nPos,
        nNeg: nNeg,
        embeddings: Int8List.fromList([
          for (int i = 0; i < nPos + nNeg; i++) ...[
            (i < nPos ? 40 : -20) + random.nextInt(21) - 10,
            (i < nPos ? -30 : 30) + random.nextInt(21) - 10,
            random.nextInt(101) - 50,
            17,
          ],
        ]),
      );
    }

    test('separates what is separable, a constant dimension does not count', () {
      RecCoverTrainingInput input = build();
      RecCoverTrainingOutput output = trainCoverHead(input);
      expect([output.nPos, output.nNeg], [60, 120]);
      expect([output.weights[0], output.weights[1]], [isPositive, isNegative]);
      expect(output.weights[2].abs(), lessThan(output.weights[0] / 5));
      expect(output.weights[3], closeTo(0, 1e-9));

      RecCoverHead head = _headOf(output);
      List<double> scores = [for (int i = 0; i < 180; i++) head.score(Int8List.sublistView(input.embeddings, i * 4, i * 4 + 4), 254)];
      expect(scores.take(60).reduce(math.min), greaterThan(scores.skip(60).reduce(math.max)));
    });

    test('is the ridge regression with a penalty of 3 per sample', () {
      RecCoverTrainingInput input = build(nPos: 5, nNeg: 9);
      RecCoverTrainingOutput output = trainCoverHead(input);
      List<List<double>> z = [
        for (int row = 0; row < 14; row++)
          [for (int j = 0; j < 4; j++) (input.embeddings[row * 4 + j] / 254 - output.mean[j]) * output.inverseStd[j]],
      ];
      for (int j = 0; j < 3; j++) {
        expect(z.fold<double>(0, (sum, row) => sum + row[j]), closeTo(0, 1e-9));
        expect(z.fold<double>(0, (sum, row) => sum + row[j] * row[j]) / 14, closeTo(1, 1e-9));
      }
      List<double> expected = _solveSlowly(z, [for (int row = 0; row < 14; row++) (row < 5 ? 1 : 0) - 5 / 14], 3.0 * 14);
      for (int j = 0; j < 4; j++) {
        expect(output.weights[j], closeTo(expected[j], 1e-9));
      }
    });

    test('is deterministic, also in an isolate', () async {
      RecCoverTrainingOutput first = trainCoverHead(build());
      RecCoverTrainingOutput second = await trainCoverHeadInIsolate(build());
      expect([second.weights, second.mean, second.inverseStd], [first.weights, first.mean, first.inverseStd]);
    });

    test('needs both classes', () {
      expect(() => trainCoverHead(build(nPos: 0)), throwsArgumentError);
      expect(() => trainCoverHead(build(nNeg: 0)), throwsArgumentError);
    });
  });

  test('score refuses an embedding of another length', () {
    RecCoverHead head = RecCoverHead(meta: buildHeadMeta(), mean: Float64List(2), inverseStd: Float64List(2), weights: Float64List(2));
    expect(() => head.score(Int8List(3), 254), throwsArgumentError);
  });

  test('when a training is due', () {
    const int day = RecConstants.secondsPerDay;
    const int now = 100 * day;
    bool isDue(RecCoverHeadMeta? head, {String model = 'model', int positives = 100, int negatives = 200}) =>
        RecCoverBranch.isHeadDue(head: head, model: model, positives: positives, negatives: negatives, now: now);
    RecCoverHeadMeta head({int trainedAt = now - day}) => buildHeadMeta(trainedAt: trainedAt, embeddedPositives: 100, embeddedNegatives: 200);

    expect(isDue(null), isTrue);
    expect(isDue(null, positives: 99), isFalse);
    expect(isDue(null, negatives: 199), isFalse);

    expect(isDue(head()), isFalse);
    expect(isDue(head(), model: 'other'), isTrue);
    expect(isDue(head(), positives: 109, negatives: 219), isFalse);
    expect(isDue(head(), positives: 110), isTrue);
    expect(isDue(head(), negatives: 220), isTrue);
    expect(isDue(head(), positives: 110, negatives: 199), isFalse);
    expect(isDue(head(trainedAt: now - 7 * day)), isFalse);
    expect(isDue(head(trainedAt: now - 7 * day - 1)), isTrue);
    expect(isDue(head(trainedAt: now + 1)), isTrue);
  });
}
