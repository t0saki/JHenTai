import 'dart:math' as math;

import 'package:jhentai/src/fork/recommend/rec_constants.dart';

typedef RecFeatureWeight = ({String feature, double weight});

/// Stored as JSON in rec_kv
class RecModelMeta {
  final int version;

  /// Unix seconds
  final int trainedAt;
  final int nPos;
  final int nNeg;
  final int nFeatures;
  final int durationMs;

  const RecModelMeta({
    required this.version,
    required this.trainedAt,
    required this.nPos,
    required this.nNeg,
    required this.nFeatures,
    required this.durationMs,
  });

  factory RecModelMeta.fromJson(Map<String, dynamic> json) {
    return RecModelMeta(
      version: json['version'] as int,
      trainedAt: json['trainedAt'] as int,
      nPos: json['nPos'] as int,
      nNeg: json['nNeg'] as int,
      nFeatures: json['nFeatures'] as int,
      durationMs: json['durationMs'] as int,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'version': version,
      'trainedAt': trainedAt,
      'nPos': nPos,
      'nNeg': nNeg,
      'nFeatures': nFeatures,
      'durationMs': durationMs,
    };
  }
}

/// A trained model held in memory
class RecModel {
  final RecModelMeta meta;
  final Map<String, double> weights;
  final double bias;

  const RecModel({required this.meta, required this.weights, required this.bias});

  /// Higher is better, only the order matters. Unknown features contribute nothing.
  double score(Iterable<String> features) {
    double result = bias;
    for (String feature in features) {
      result += weights[feature] ?? 0;
    }
    return result;
  }

  /// The [top] features that speak for a gallery and the two that speak most against it, strongest first
  ({List<RecFeatureWeight> positive, List<RecFeatureWeight> negative}) explain(Iterable<String> features, {int top = 4}) {
    List<RecFeatureWeight> known = [
      for (String feature in features)
        if (weights[feature] != null) (feature: feature, weight: weights[feature]!),
    ];

    /// Ties are broken by name so that the result doesn't depend on the order of [features]
    known.sort((a, b) {
      int result = b.weight.compareTo(a.weight);
      return result != 0 ? result : a.feature.compareTo(b.feature);
    });

    return (
      positive: known.where((f) => f.weight > RecConstants.explainMinPositive).take(top).toList(),
      negative: known.reversed.where((f) => f.weight < RecConstants.explainMaxNegative).take(2).toList(),
    );
  }
}

/// Score used to order the list: new uploads get a small bonus. [posted] and [now] are unix seconds.
double displayScore(double score, {required int posted, required int now}) {
  double ageDays = math.max(0, now - posted) / RecConstants.secondsPerDay;
  return score + RecConstants.displayRecencyNudge * math.pow(2, -ageDays / RecConstants.displayRecencyHalfLifeDays);
}
