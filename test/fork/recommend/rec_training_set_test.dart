import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/fork/recommend/rec_background.dart';
import 'package:jhentai/src/fork/recommend/rec_constants.dart';
import 'package:jhentai/src/fork/recommend/rec_features.dart';
import 'package:jhentai/src/fork/recommend/rec_item.dart';
import 'package:jhentai/src/fork/recommend/rec_training_set.dart';

import 'rec_test_util.dart';

const int now = 1000 * RecConstants.secondsPerDay;

TrainingInput buildInput({
  List<RecItem> favorites = const [],
  List<int> otherFavoriteGids = const [],
  List<RecItem> observed = const [],
  List<RecItem> dismissed = const [],
  Uint8List? backgroundGz,
}) {
  return TrainingInput(
    favorites: [for (int i = 0; i < favorites.length; i++) TrainingFavorite(item: favorites[i], favedAt: now, rank: i)],
    favoriteGids: [for (RecItem item in favorites) item.gid, ...otherFavoriteGids],
    observedNegatives: observed,
    dismissed: dismissed,
    backgroundGz: backgroundGz ?? Uint8List(0),
    now: now,
  );
}

List<RecItem> items(Iterable<int> gids) => gids.map(buildItem).toList();

Map<int, double> negativesOf(List<TrainingSample> samples) => {for (var sample in samples.where((s) => s.label == 0)) sample.item.gid: sample.weight};

void main() {
  group('assembleSamples', () {
    test('labels and weights', () {
      List<TrainingSample> samples = assembleSamples(buildInput(favorites: items([2, 1]), observed: items([10]), dismissed: items([11])), items([12]));
      expect(samples.map((s) => (s.item.gid, s.label, s.weight)), [(1, 1, 1.0), (2, 1, 1.0), (11, 0, 3.0), (10, 0, 1.0), (12, 0, 1.0)]);
    });

    test('favorites are weighted by their own time or rank', () {
      TrainingInput input = TrainingInput(
        favorites: [
          TrainingFavorite(item: buildItem(1), favedAt: now - 365 * RecConstants.secondsPerDay, rank: 0),
          TrainingFavorite(item: buildItem(2), favedAt: null, rank: 3),
        ],
        favoriteGids: const [1, 2, 3, 4],
        observedNegatives: const [],
        dismissed: const [],
        backgroundGz: Uint8List(0),
        now: now,
      );
      expect(assembleSamples(input, []).map((s) => s.weight), [closeTo(0.7, 1e-12), closeTo(0.55, 1e-12)]);
    });

    test('favorites and other versions of them are never negatives', () {
      List<TrainingSample> samples = assembleSamples(
        buildInput(
          favorites: [buildItem(5, rootGid: 3), ...items(List.generate(10, (i) => 1000 + i))],
          otherFavoriteGids: [7],
          observed: items([7, 20]),
          dismissed: items([5, 21]),
        ),
        [buildItem(3), buildItem(4, rootGid: 3), buildItem(7), buildItem(8, rootGid: 7), buildItem(9, rootGid: 1)],
      );
      expect(negativesOf(samples), {20: 1.0, 21: 3.0, 9: 1.0});
    });

    test('a gid is used once with its strongest signal', () {
      List<TrainingSample> samples =
          assembleSamples(buildInput(favorites: items([1, 2]), observed: items([10, 11]), dismissed: items([10])), items([10, 11, 12]));
      expect(samples.where((s) => s.label == 0).map((s) => s.item.gid), [10, 11, 12]);
      expect(negativesOf(samples), {10: 3.0, 11: 1.0, 12: 1.0});
    });

    test('only background rows are subsampled, independent of the input order', () {
      TrainingInput input = buildInput(favorites: items([1, 2, 3, 4]), observed: items([10, 11]), dismissed: items([12]));
      List<RecItem> background = items(List.generate(18, (i) => 100 + i));

      Map<int, double> negatives = negativesOf(assembleSamples(input, background));
      expect(negatives.keys, [12, 10, 11, 100, 102, 104, 106, 108, 110, 112, 114, 116]);
      expect(negativesOf(assembleSamples(input, background.reversed.toList())).keys, negatives.keys);
    });

    test('observed rows stay even when they exceed the limit alone', () {
      List<TrainingSample> samples = assembleSamples(buildInput(favorites: items([1]), observed: items([10, 11, 12, 13])), items([20]));
      expect(negativesOf(samples).keys, [10, 11, 12, 13]);
    });
  });

  test('the hyper-parameters are the ones of the offline tuning', () {
    expect(
      [RecConstants.epochs, RecConstants.eta, RecConstants.l2, RecConstants.seed, RecConstants.minDf, RecConstants.negRatio],
      [3, 0.1, 1e-4, 20261228, 2, 3],
    );
  });

  test('takeEvenly fills the limit at an even stride', () {
    expect(takeEvenly([0, 1, 2, 3, 4, 5], 3), [0, 2, 4]);
    expect(takeEvenly([0, 1, 2, 3, 4], 3), [0, 1, 3]);
    expect(takeEvenly([0, 1], 2), [0, 1]);
    expect(takeEvenly([0, 1], 0), isEmpty);
    expect(takeEvenly([0, 1], -5), isEmpty);
  });

  test('positiveWeight', () {
    double byDate(int ageDays) => positiveWeight(favedAt: now - ageDays * RecConstants.secondsPerDay, rank: 0, nFavorites: 1, now: now);
    double byRank(int rank) => positiveWeight(favedAt: null, rank: rank, nFavorites: 100, now: now);

    expect(byDate(0), 1.0);
    expect(byDate(365), closeTo(0.7, 1e-12));
    expect(byDate(730), closeTo(0.55, 1e-12));
    expect(byDate(-10), 1.0);
    expect(byRank(0), 1.0);
    expect(byRank(50), closeTo(0.7, 1e-12));
    expect(byRank(1000), 0.4);
  });

  test('vocabulary keeps features of at least minDf samples in sorted order', () {
    var dataset = buildDataset([
      (item: buildItem(1, category: 'B', tags: ['a:z', 'a:once']), label: 1, weight: 0.5),
      (item: buildItem(2, category: 'B', tags: ['a:c', 'a:z']), label: 0, weight: 1),
      (item: buildItem(3, category: 'X', tags: ['a:c']), label: 0, weight: 3),
      (item: buildItem(4, category: 'Y'), label: 0, weight: 1),
    ]);
    expect(dataset.vocabulary, ['k:b', 't:a:c', 't:a:z']);
    expect(dataset.samples.nFeatures, 3);
    expect(dataset.samples.offsets, [0, 2, 5, 6, 6]);
    expect(dataset.samples.indices, [2, 0, 1, 2, 0, 1]);
    expect(dataset.samples.labels, [1, 0, 0, 0]);
    expect(dataset.samples.weights, [0.5, 1, 3, 1]);
  });

  group('trainModel', () {
    Uint8List background = encodeBackground([
      for (int i = 0; i < 200; i++) {'g': 1000 + i, 'c': 'Manga', 'n': 20, 't': 'T', 'p': 0, 'x': [i % 2 == 0 ? 'female:bad' : 'female:neutral']},
    ]);
    List<RecItem> favorites = [
      for (int i = 0; i < RecConstants.minPositives; i++) buildItem(i + 1, tags: ['female:good', if (i.isEven) 'female:neutral']),
    ];

    test('learns the taste, the same in an isolate', () async {
      TrainingInput input = buildInput(favorites: favorites, backgroundGz: background);
      TrainingOutput output = trainModel(input);
      expect([output.nPos, output.nNeg, output.nFeatures], [30, 90, output.weights.length]);
      expect(output.weights['t:female:good'], greaterThan(0.3));
      expect(output.weights['t:female:bad'], lessThan(-0.1));

      TrainingOutput isolated = await trainModelInIsolate(input);
      expect(isolated.weights, output.weights);
      expect(isolated.bias, output.bias);
    });

    test('refuses too few positives', () {
      expect(() => trainModel(buildInput(favorites: favorites.sublist(1), backgroundGz: background)), throwsStateError);
    });
  });

  group('bundled background sample', () {
    test('decodes completely', () {
      List<RecItem> rows = decodeBackground(File(RecConstants.backgroundAsset).readAsBytesSync());
      expect(rows, hasLength(60000));
      expect(rows.map((row) => row.gid).toSet(), hasLength(60000));
      expect(rows.every((row) => row.tags.isNotEmpty && row.category.isNotEmpty && row.posted > 0), isTrue);
      expect(extractFeatures(rows.first), containsAll(['t:artist:feena', 'k:manga', 'p:5', 'b:feena', 'b:中国翻訳', 'u:Darknemo2000']));
    });

    test('is registered as an asset', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      expect((await loadBackgroundGz()).length, File(RecConstants.backgroundAsset).lengthSync());
    });
  });
}
