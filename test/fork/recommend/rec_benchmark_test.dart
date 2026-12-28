import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/fork/recommend/rec_background.dart';
import 'package:jhentai/src/fork/recommend/rec_constants.dart';
import 'package:jhentai/src/fork/recommend/rec_dao.dart';
import 'package:jhentai/src/fork/recommend/rec_item.dart';
import 'package:jhentai/src/fork/recommend/rec_trainer.dart';
import 'package:jhentai/src/fork/recommend/rec_training_set.dart';

import 'rec_test_util.dart';

/// Timings of a realistic training: REC_BENCHMARK=1 flutter test --no-pub test/fork/recommend/rec_benchmark_test.dart
void main() {
  test(
    '19,000 positives and 57,000 negatives',
    () async {
      Stopwatch stopwatch = Stopwatch()..start();
      void report(String step) {
        // ignore: avoid_print
        print('${step.padRight(40)} ${stopwatch.elapsedMilliseconds} ms');
        stopwatch.reset();
      }

      Uint8List gz = File(RecConstants.backgroundAsset).readAsBytesSync();
      stopwatch.reset();
      List<RecItem> background = decodeBackground(gz);
      report('decode (cold)');
      decodeBackground(gz);
      report('decode (warm)');

      /// Copies under new gids, so that all of the background stays available as negatives
      const int nPos = 19000;
      const int now = 1798000000;
      List<TrainingFavorite> favorites = [
        for (int i = 0; i < nPos; i++)
          TrainingFavorite(item: _withGid(background[i * background.length ~/ nPos], 10000000 + i), favedAt: now - i * 5000, rank: i),
      ];
      TrainingInput input = TrainingInput(
        favorites: favorites,
        favoriteGids: [for (TrainingFavorite favorite in favorites) favorite.item.gid],
        observedNegatives: const [],
        dismissed: const [],
        backgroundGz: gz,
        now: now,
      );

      stopwatch.reset();
      List<TrainingSample> samples = assembleSamples(input, background);
      report('assemble ${samples.length} samples');
      var dataset = buildDataset(samples);
      report('features and vocabulary (${dataset.vocabulary.length})');
      trainLogisticRegression(dataset.samples);
      report('SGD, ${dataset.samples.indices.length} non-zeros');

      TrainingOutput output = await trainModelInIsolate(input);
      report('whole training in an isolate');
      expect([output.nPos, output.nNeg], [nPos, nPos * RecConstants.negRatio]);

      RecDao dao = openMemoryDao();
      await dao.modelVersion();
      stopwatch.reset();
      await dao.saveModel(output, trainedAt: now);
      report('save model');
      await dao.loadModel();
      report('load model');
      await dao.close();
    },
    skip: Platform.environment['REC_BENCHMARK'] == null ? 'set REC_BENCHMARK=1 to run' : false,
    timeout: const Timeout(Duration(minutes: 5)),
  );
}

RecItem _withGid(RecItem item, int gid) {
  return RecItem(
    gid: gid,
    token: item.token,
    title: item.title,
    titleJpn: item.titleJpn,
    category: item.category,
    uploader: item.uploader,
    posted: item.posted,
    pages: item.pages,
    tags: item.tags,
  );
}
