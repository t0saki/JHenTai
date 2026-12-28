import 'dart:math' as math;
import 'dart:typed_data';

import 'package:jhentai/src/fork/recommend/rec_constants.dart';

/// Binary samples with sparse binary features, stored flat: the features of sample i are [indices] from [offsets]\[i\] to [offsets]\[i + 1\]
class LrSamples {
  final int nFeatures;
  final Int32List offsets;
  final Int32List indices;

  /// 0 or 1
  final Float64List labels;
  final Float64List weights;

  LrSamples({required this.nFeatures, required this.offsets, required this.indices, required this.labels, required this.weights});

  factory LrSamples.fromLists(int nFeatures, List<({List<int> features, int label, double weight})> samples) {
    Int32List offsets = Int32List(samples.length + 1);
    for (int i = 0; i < samples.length; i++) {
      offsets[i + 1] = offsets[i] + samples[i].features.length;
    }
    return LrSamples(
      nFeatures: nFeatures,
      offsets: offsets,
      indices: Int32List.fromList([for (var sample in samples) ...sample.features]),
      labels: Float64List.fromList([for (var sample in samples) sample.label.toDouble()]),
      weights: Float64List.fromList([for (var sample in samples) sample.weight]),
    );
  }

  int get length => labels.length;
}

int xorshift32(int state) {
  int x = state & 0xFFFFFFFF;
  x ^= (x << 13) & 0xFFFFFFFF;
  x ^= x >> 17;
  x ^= (x << 5) & 0xFFFFFFFF;
  return x & 0xFFFFFFFF;
}

/// Fisher-Yates over 0..n-1, returns the PRNG state to continue with
({Int32List order, int state}) shuffledOrder(int n, int seed) {
  Int32List order = Int32List(n);
  for (int i = 0; i < n; i++) {
    order[i] = i;
  }

  int s = seed != 0 ? seed : 1;
  for (int i = n - 1; i > 0; i--) {
    s = xorshift32(s);
    int j = s % (i + 1);
    int tmp = order[i];
    order[i] = order[j];
    order[j] = tmp;
  }
  return (order: order, state: s);
}

/// Logistic regression by Adagrad SGD. A port of the offline reference tools/lr_ref.py: keep the order of the floating point operations,
/// a golden test compares the resulting weights.
({Float64List weights, double bias}) trainLogisticRegression(
  LrSamples samples, {
  int epochs = RecConstants.epochs,
  double eta = RecConstants.eta,
  double l2 = RecConstants.l2,
  int seed = RecConstants.seed,
  double eps = RecConstants.adagradEps,
}) {
  final Int32List offsets = samples.offsets;
  final Int32List indices = samples.indices;
  final Float64List w = Float64List(samples.nFeatures);
  final Float64List squares = Float64List(samples.nFeatures);
  double b = 0;
  double biasSquares = 0;
  int s = seed;

  for (int epoch = 0; epoch < epochs; epoch++) {
    final ({Int32List order, int state}) shuffled = shuffledOrder(samples.length, s);
    s = shuffled.state;

    for (final int k in shuffled.order) {
      final int start = offsets[k];
      final int end = offsets[k + 1];

      double z = b;
      for (int i = start; i < end; i++) {
        z += w[indices[i]];
      }
      final double p = z >= 0 ? 1.0 / (1.0 + math.exp(-z)) : math.exp(z) / (1.0 + math.exp(z));
      final double g = (p - samples.labels[k]) * samples.weights[k];

      for (int i = start; i < end; i++) {
        final int f = indices[i];
        final double gf = g + l2 * w[f];
        squares[f] += gf * gf;
        w[f] -= eta * gf / math.sqrt(squares[f] + eps);
      }
      biasSquares += g * g;
      b -= eta * g / math.sqrt(biasSquares + eps);
    }
  }
  return (weights: w, bias: b);
}
