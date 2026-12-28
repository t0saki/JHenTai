import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:jhentai/src/fork/recommend/rec_constants.dart';

/// Stored as JSON in rec_kv
class RecCoverHeadMeta {
  final int version;

  /// [RecCoverModelSpec.id] of the embeddings it was trained on
  final String model;

  /// Unix seconds
  final int trainedAt;

  /// Samples of the training
  final int nPos;
  final int nNeg;

  /// Galleries that had an embedding then, more than were used
  final int embeddedPositives;
  final int embeddedNegatives;
  final int durationMs;

  const RecCoverHeadMeta({
    required this.version,
    required this.model,
    required this.trainedAt,
    required this.nPos,
    required this.nNeg,
    required this.embeddedPositives,
    required this.embeddedNegatives,
    required this.durationMs,
  });

  factory RecCoverHeadMeta.fromJson(Map<String, dynamic> json) {
    return RecCoverHeadMeta(
      version: json['version'] as int,
      model: json['model'] as String,
      trainedAt: json['trainedAt'] as int,
      nPos: json['nPos'] as int,
      nNeg: json['nNeg'] as int,
      embeddedPositives: json['embeddedPositives'] as int,
      embeddedNegatives: json['embeddedNegatives'] as int,
      durationMs: json['durationMs'] as int,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'version': version,
      'model': model,
      'trainedAt': trainedAt,
      'nPos': nPos,
      'nNeg': nNeg,
      'embeddedPositives': embeddedPositives,
      'embeddedNegatives': embeddedNegatives,
      'durationMs': durationMs,
    };
  }
}

/// A linear function of the standardized embedding. Higher is better, only the order and the relative distances matter.
class RecCoverHead {
  final RecCoverHeadMeta meta;
  final Float64List mean;
  final Float64List inverseStd;
  final Float64List weights;

  const RecCoverHead({required this.meta, required this.mean, required this.inverseStd, required this.weights});

  /// [embedding] is a stored one, see [quantizeVector]
  double score(Int8List embedding, double scale) {
    if (embedding.length != weights.length) {
      throw ArgumentError('Expected ${weights.length} dimensions, got ${embedding.length}');
    }
    double result = 0;
    for (int i = 0; i < weights.length; i++) {
      result += weights[i] * (embedding[i] / scale - mean[i]) * inverseStd[i];
    }
    return result;
  }
}

/// Plain data only, it is sent to an isolate
class RecCoverTrainingInput {
  final int dimension;

  /// See [quantizeVector]
  final double scale;

  /// One embedding after the other, the positives first
  final Int8List embeddings;
  final int nPos;
  final int nNeg;

  const RecCoverTrainingInput({required this.dimension, required this.scale, required this.embeddings, required this.nPos, required this.nNeg});
}

class RecCoverTrainingOutput {
  final Float64List mean;
  final Float64List inverseStd;
  final Float64List weights;
  final int nPos;
  final int nNeg;
  final int durationMs;

  const RecCoverTrainingOutput({
    required this.mean,
    required this.inverseStd,
    required this.weights,
    required this.nPos,
    required this.nNeg,
    required this.durationMs,
  });
}

typedef RecCoverTrainer = Future<RecCoverTrainingOutput> Function(RecCoverTrainingInput input);

/// Runs [trainCoverHead] in its own isolate
Future<RecCoverTrainingOutput> trainCoverHeadInIsolate(RecCoverTrainingInput input) => Isolate.run(() => trainCoverHead(input));

/// Ridge regression of the centred label (1 = favorite) on the standardized embeddings
RecCoverTrainingOutput trainCoverHead(RecCoverTrainingInput input) {
  final int d = input.dimension;
  final int n = input.nPos + input.nNeg;
  if (input.nPos < 1 || input.nNeg < 1 || input.embeddings.length != n * d) {
    throw ArgumentError('Unusable training data: ${input.nPos} + ${input.nNeg} samples, ${input.embeddings.length} values');
  }

  Stopwatch stopwatch = Stopwatch()..start();
  final Float64List rows = Float64List(n * d);
  for (int i = 0; i < rows.length; i++) {
    rows[i] = input.embeddings[i] / input.scale;
  }

  final Float64List mean = Float64List(d);
  for (int row = 0, i = 0; row < n; row++) {
    for (int j = 0; j < d; j++, i++) {
      mean[j] += rows[i];
    }
  }
  for (int j = 0; j < d; j++) {
    mean[j] /= n;
  }

  final Float64List inverseStd = Float64List(d);
  for (int row = 0, i = 0; row < n; row++) {
    for (int j = 0; j < d; j++, i++) {
      rows[i] -= mean[j];
      inverseStd[j] += rows[i] * rows[i];
    }
  }
  for (int j = 0; j < d; j++) {
    inverseStd[j] = 1 / math.max(math.sqrt(inverseStd[j] / n), RecConstants.coverMinStd);
  }
  for (int row = 0, i = 0; row < n; row++) {
    for (int j = 0; j < d; j++, i++) {
      rows[i] *= inverseStd[j];
    }
  }

  final double meanLabel = input.nPos / n;
  final Float64List labels = Float64List(n);
  for (int row = 0; row < n; row++) {
    labels[row] = (row < input.nPos ? 1 : 0) - meanLabel;
  }

  return RecCoverTrainingOutput(
    mean: mean,
    inverseStd: inverseStd,
    weights: solveRidge(rows, labels, dimension: d, lambda: RecConstants.coverRidgeLambdaPerSample * n),
    nPos: input.nPos,
    nNeg: input.nNeg,
    durationMs: stopwatch.elapsedMilliseconds,
  );
}

/// w = (ZᵀZ + λI)⁻¹ Zᵀy, where [rows] is Z row by row. Throws a [StateError] if that has no finite solution.
Float64List solveRidge(Float64List rows, Float64List y, {required int dimension, required double lambda}) {
  final int n = y.length;
  final int d = dimension;
  if (d < 1 || rows.length != n * d) {
    throw ArgumentError('Expected $n x $d values, got ${rows.length}');
  }

  /// The lower triangle of ZᵀZ, four samples at a time: each pass goes through the whole matrix, which doesn't fit into the CPU cache
  final Float64List gram = Float64List(d * d);
  final Float64List solution = Float64List(d);
  for (int row = 0; row < n; row += 4) {
    final int a = row * d;
    final int b = row + 1 < n ? a + d : -1;
    final int c = row + 2 < n ? a + 2 * d : -1;
    final int e = row + 3 < n ? a + 3 * d : -1;
    if (e >= 0) {
      for (int i = 0; i < d; i++) {
        final double za = rows[a + i];
        final double zb = rows[b + i];
        final double zc = rows[c + i];
        final double ze = rows[e + i];
        final int target = i * d;
        for (int j = 0; j <= i; j++) {
          gram[target + j] += za * rows[a + j] + zb * rows[b + j] + zc * rows[c + j] + ze * rows[e + j];
        }
      }
    } else {
      for (final int start in [a, b, c]) {
        if (start < 0) {
          continue;
        }
        for (int i = 0; i < d; i++) {
          final double z = rows[start + i];
          for (int j = 0; j <= i; j++) {
            gram[i * d + j] += z * rows[start + j];
          }
        }
      }
    }
  }
  for (int row = 0, k = 0; row < n; row++) {
    for (int j = 0; j < d; j++, k++) {
      solution[j] += rows[k] * y[row];
    }
  }
  for (int i = 0; i < d; i++) {
    gram[i * d + i] += lambda;
  }

  solveCholesky(gram, solution);
  return solution;
}

/// Solves Ax = b for a symmetric positive definite A, of which only the lower triangle is read. Overwrites it with the Cholesky factor, and
/// [b] with x.
void solveCholesky(Float64List a, Float64List b) {
  final int d = b.length;
  if (a.length != d * d) {
    throw ArgumentError('Expected a matrix of $d x $d, got ${a.length} values');
  }

  for (int i = 0; i < d; i++) {
    final int rowI = i * d;
    for (int j = 0; j <= i; j++) {
      final int rowJ = j * d;
      double sum = a[rowI + j];
      for (int k = 0; k < j; k++) {
        sum -= a[rowI + k] * a[rowJ + k];
      }
      if (i != j) {
        a[rowI + j] = sum / a[rowJ + j];
      } else if (sum > 0 && sum.isFinite) {
        a[rowI + i] = math.sqrt(sum);
      } else {
        throw StateError('The matrix is not positive definite');
      }
    }
  }

  for (int i = 0; i < d; i++) {
    double sum = b[i];
    for (int k = 0; k < i; k++) {
      sum -= a[i * d + k] * b[k];
    }
    b[i] = sum / a[i * d + i];
  }
  for (int i = d - 1; i >= 0; i--) {
    b[i] /= a[i * d + i];
    final double x = b[i];
    for (int k = 0; k < i; k++) {
      b[k] -= a[i * d + k] * x;
    }
  }
  if (!b.every((value) => value.isFinite)) {
    throw StateError('The solution is not finite');
  }
}
