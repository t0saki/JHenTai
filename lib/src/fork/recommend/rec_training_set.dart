import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:jhentai/src/fork/recommend/rec_background.dart';
import 'package:jhentai/src/fork/recommend/rec_constants.dart';
import 'package:jhentai/src/fork/recommend/rec_features.dart';
import 'package:jhentai/src/fork/recommend/rec_item.dart';
import 'package:jhentai/src/fork/recommend/rec_trainer.dart';

class TrainingFavorite {
  final RecItem item;

  /// Unix seconds, null when the favorites page didn't show it
  final int? favedAt;

  /// Position among all favorites, 0 = newest
  final int rank;

  const TrainingFavorite({required this.item, required this.favedAt, required this.rank});
}

/// Plain data only, it is sent to an isolate
class TrainingInput {
  /// Favorites whose metadata is known
  final List<TrainingFavorite> favorites;

  /// Every favorite, with or without metadata
  final List<int> favoriteGids;

  /// Candidates that were shown long enough without being favorited
  final List<RecItem> observedNegatives;
  final List<RecItem> dismissed;

  /// Content of [RecConstants.backgroundAsset]
  final Uint8List backgroundGz;

  /// Unix seconds
  final int now;

  const TrainingInput({
    required this.favorites,
    required this.favoriteGids,
    required this.observedNegatives,
    required this.dismissed,
    required this.backgroundGz,
    required this.now,
  });
}

class TrainingOutput {
  final Map<String, double> weights;
  final double bias;
  final int nPos;
  final int nNeg;
  final int durationMs;

  const TrainingOutput({required this.weights, required this.bias, required this.nPos, required this.nNeg, required this.durationMs});

  int get nFeatures => weights.length;
}

typedef TrainingSample = ({RecItem item, int label, double weight});

/// Runs [trainModel] in its own isolate
Future<TrainingOutput> trainModelInIsolate(TrainingInput input) => Isolate.run(() => trainModel(input));

/// Throws a [StateError] with fewer than [RecConstants.minPositives] positives: such a model must never replace a real one
TrainingOutput trainModel(TrainingInput input) {
  if (input.favorites.length < RecConstants.minPositives) {
    throw StateError('Not enough favorites to train: ${input.favorites.length}');
  }

  Stopwatch stopwatch = Stopwatch()..start();
  List<TrainingSample> samples = assembleSamples(input, decodeBackground(input.backgroundGz));
  ({List<String> vocabulary, LrSamples samples}) dataset = buildDataset(samples);
  ({Float64List weights, double bias}) model = trainLogisticRegression(dataset.samples);

  int nPos = samples.where((sample) => sample.label == 1).length;
  return TrainingOutput(
    weights: Map.fromIterables(dataset.vocabulary, model.weights),
    bias: model.bias,
    nPos: nPos,
    nNeg: samples.length - nPos,
    durationMs: stopwatch.elapsedMilliseconds,
  );
}

/// Positives, dismissed, observed, background, each by gid: the same data always gives the same model.
///
/// A gallery that is a favorite, or another version of one, is never a negative. A gid is used at most once, the strongest signal wins.
List<TrainingSample> assembleSamples(TrainingInput input, List<RecItem> background) {
  Set<int> favoriteVersions = {
    ...input.favoriteGids,
    for (TrainingFavorite favorite in input.favorites) favorite.item.rootGid ?? favorite.item.gid,
  };
  Set<int> usedGids = {};

  List<RecItem> takeNegatives(List<RecItem> items) {
    return items
        .where((item) => !favoriteVersions.contains(item.gid) && !favoriteVersions.contains(item.rootGid) && usedGids.add(item.gid))
        .toList()
      ..sort((a, b) => a.gid.compareTo(b.gid));
  }

  List<TrainingFavorite> positives = [...input.favorites]..sort((a, b) => a.item.gid.compareTo(b.item.gid));
  List<RecItem> dismissed = takeNegatives(input.dismissed);
  List<RecItem> observed = takeNegatives(input.observedNegatives);
  int backgroundLimit = positives.length * RecConstants.negRatio - dismissed.length - observed.length;

  return [
    for (TrainingFavorite favorite in positives)
      (
        item: favorite.item,
        label: 1,
        weight: positiveWeight(favedAt: favorite.favedAt, rank: favorite.rank, nFavorites: input.favoriteGids.length, now: input.now),
      ),
    for (RecItem item in dismissed) (item: item, label: 0, weight: RecConstants.dismissedWeight),
    for (RecItem item in observed) (item: item, label: 0, weight: 1.0),
    for (RecItem item in takeEvenly(takeNegatives(background), backgroundLimit)) (item: item, label: 0, weight: 1.0),
  ];
}

/// At most [limit] items at a constant (possibly fractional) stride
List<T> takeEvenly<T>(List<T> items, int limit) {
  if (limit <= 0) {
    return [];
  }
  if (items.length <= limit) {
    return items;
  }
  return [for (int i = 0; i < limit; i++) items[i * items.length ~/ limit]];
}

/// Recent favorites count more, old tastes keep a floor
double positiveWeight({required int? favedAt, required int rank, required int nFavorites, required int now}) {
  double recency;
  if (favedAt != null) {
    double ageDays = math.max(0, now - favedAt) / RecConstants.secondsPerDay;
    recency = math.pow(2, -ageDays / RecConstants.positiveHalfLifeDays).toDouble();
  } else {
    recency = nFavorites <= 0 ? 1 : (1 - rank / nFavorites).clamp(0.0, 1.0);
  }
  return RecConstants.positiveWeightFloor + (1 - RecConstants.positiveWeightFloor) * recency;
}

/// Maps the features that occur in at least [minDf] samples to dense ids, in sorted order
({List<String> vocabulary, LrSamples samples}) buildDataset(List<TrainingSample> samples, {int minDf = RecConstants.minDf}) {
  /// Features are numbered as they come first and renumbered once the vocabulary is known, to hold ints instead of millions of strings
  Map<String, int> rawIds = {};
  List<Int32List> rawFeatures = [
    for (TrainingSample sample in samples)
      Int32List.fromList([for (String feature in extractFeatures(sample.item)) rawIds.putIfAbsent(feature, () => rawIds.length)]),
  ];

  /// [extractFeatures] doesn't repeat a feature, so occurrences are samples
  Int32List sampleCounts = Int32List(rawIds.length);
  for (Int32List features in rawFeatures) {
    for (int rawId in features) {
      sampleCounts[rawId]++;
    }
  }

  List<String> vocabulary = rawIds.keys.where((feature) => sampleCounts[rawIds[feature]!] >= minDf).toList()..sort();
  Int32List denseIds = Int32List(rawIds.length)..fillRange(0, rawIds.length, -1);
  for (int i = 0; i < vocabulary.length; i++) {
    denseIds[rawIds[vocabulary[i]]!] = i;
  }

  return (
    vocabulary: vocabulary,
    samples: LrSamples.fromLists(vocabulary.length, [
      for (int i = 0; i < samples.length; i++)
        (
          features: [
            for (int rawId in rawFeatures[i])
              if (denseIds[rawId] >= 0) denseIds[rawId],
          ],
          label: samples[i].label,
          weight: samples[i].weight,
        ),
    ]),
  );
}
