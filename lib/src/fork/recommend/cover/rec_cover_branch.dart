import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_encoder.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_head.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_image.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_model_store.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_source.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_spec.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_vector.dart';
import 'package:jhentai/src/fork/recommend/rec_constants.dart';
import 'package:jhentai/src/fork/recommend/rec_dao.dart';
import 'package:jhentai/src/fork/recommend/rec_sync_common.dart';
import 'package:jhentai/src/service/log.dart';

/// What the settings page shows about the covers
class RecCoverStats {
  /// The one in use, everything else here is about it
  final RecCoverModelSpec model;

  /// Of the newest [RecConstants.coverFavoritesTarget]
  final int embeddedFavorites;
  final int embeddedCandidates;

  /// Null while there is no head
  final RecCoverHeadMeta? head;

  /// Technical text, null if the covers didn't fail in the last refresh
  final String? lastError;

  /// See [RecConstants.coverMaxUnfinishedStarts]
  final bool isPaused;

  const RecCoverStats({
    this.model = builtInCoverModel,
    this.embeddedFavorites = 0,
    this.embeddedCandidates = 0,
    this.head,
    this.lastError,
    this.isPaused = false,
  });
}

/// [medianMs] is per image, from the encoded picture to the embedding
typedef RecCoverSelfTestResult = ({double cosine, int medianMs});

/// The second opinion of the recommender: which covers look like those of the favorites.
///
/// Embeds covers with an image model, trains a small head on the embeddings and scores the candidates with it. What it computes is stored at
/// once, so it can be interrupted anywhere.
///
/// All of it belongs to one of the models of [models]. After a switch the rest counts as missing and is replaced step by step.
class RecCoverBranch {
  static const int _selfTestRuns = 5;

  final RecDao dao;
  final RecCoverSource source;
  final RecCoverModelStore models;
  final RecCoverEncoderFactory _createEncoder;
  final RecCoverDecoder _decode;
  final RecCoverTrainer _train;
  final Future<ByteData> Function(String asset) _loadAsset;

  /// For the decoder, which belongs to the engine and could keep a run waiting forever
  final Duration decodeTimeout;

  RecCoverBranch({
    required this.dao,
    RecCoverSource? source,
    RecCoverModelStore? models,
    RecCoverEncoderFactory? createEncoder,
    RecCoverDecoder? decode,
    RecCoverTrainer? train,
    Future<ByteData> Function(String asset)? loadAsset,
    this.decodeTimeout = const Duration(seconds: 30),
  })  : source = source ?? recCoverSource,
        models = models ?? RecCoverModelStore(),
        _createEncoder = createEncoder ?? RecOrtCoverEncoder.new,
        _decode = decode ?? decodeCover,
        _train = train ?? trainCoverHeadInIsolate,
        _loadAsset = loadAsset ?? rootBundle.load;

  /// Embeds up to [budget] covers, then trains the head if due and scores what has no score of it.
  ///
  /// [check] is called between all steps and throws when the run has to end. [onEmbedding] is called when covers are about to be embedded,
  /// which is what takes long. [onProgress] counts the part of [budget] that is used up. [onScored] is called when the scores have changed.
  ///
  /// Does nothing while the covers are paused, see [RecConstants.coverMaxUnfinishedStarts].
  Future<void> run({
    required int budget,
    required int now,
    required void Function() check,
    RecCancelToken? cancelToken,
    VoidCallback? onEmbedding,
    RecProgressCallback? onProgress,
    VoidCallback? onScored,
  }) async {
    if (await _isPausedAfterCrashes()) {
      log.warning('The covers are paused, the app ended too often while the model was started');
      return;
    }
    RecCoverModelSpec spec = models.active;

    /// Embeddings stay useful without the model or the network, and the previous head without a new one
    (Object, StackTrace)? firstFailure;
    for (Future<void> Function() step in [
      () => _embedCovers(spec, budget: budget, now: now, check: check, cancelToken: cancelToken, onEmbedding: onEmbedding, onProgress: onProgress),
      () => _trainHead(spec, now: now, check: check),
      () => _scoreCandidates(spec, check: check, onScored: onScored),
    ]) {
      check();
      try {
        await step();
      } on RecSyncException {
        rethrow;
      } catch (e, s) {
        log.warning('A step of the covers failed', e);
        firstFailure ??= (e, s);
      }
    }
    if (firstFailure != null) {
      Error.throwWithStackTrace(firstFailure.$1, firstFailure.$2);
    }
  }

  // ---------------------------------------------------------------- crashes

  /// An error of the runtime of the model can end the app, and the next automatic refresh would do it again. So it is recorded before that
  /// can happen, and no longer than necessary: the app may as well be closed by the user.
  Future<T> _recordStart<T>(Future<T> Function() action) async {
    await dao.setKvInt(RecKvKeys.coverStarting, 1);
    try {
      return await action();
    } finally {
      await dao.deleteKv(RecKvKeys.coverStarting);
    }
  }

  /// Counts the start that didn't end, if there is one
  Future<bool> _isPausedAfterCrashes() {
    return dao.transaction(() async {
      int unfinished = await dao.getKvInt(RecKvKeys.coverUnfinishedStarts) ?? 0;
      if (await dao.getKv(RecKvKeys.coverStarting) != null) {
        unfinished++;
        await dao.setKvInt(RecKvKeys.coverUnfinishedStarts, unfinished);
        await dao.deleteKv(RecKvKeys.coverStarting);
      }
      return unfinished >= RecConstants.coverMaxUnfinishedStarts;
    });
  }

  /// Ends the pause, and makes the next one as far away as at first
  Future<void> forgetCrashes() {
    return dao.transaction(() async {
      await dao.deleteKv(RecKvKeys.coverStarting);
      await dao.deleteKv(RecKvKeys.coverUnfinishedStarts);
    });
  }

  // ---------------------------------------------------------------- embedding

  Future<void> _embedCovers(
    RecCoverModelSpec spec, {
    required int budget,
    required int now,
    required void Function() check,
    RecCancelToken? cancelToken,
    VoidCallback? onEmbedding,
    RecProgressCallback? onProgress,
  }) async {
    List<RecCoverTask> tasks = selectCovers(
      favorites: await dao.listFavoritesToEmbed(model: spec.id, now: now, limit: budget),
      bestCandidates: await dao.listCandidatesToEmbed(model: spec.id, now: now, limit: budget),
      shuffledCandidates: await dao.listCandidatesToEmbed(model: spec.id, now: now, limit: budget, shuffled: true),
      budget: budget,
    );
    if (tasks.isEmpty) {
      return;
    }

    RecCoverEncoder encoder = _createEncoder(spec, models.fileOf(spec));
    try {
      /// Without a model there is no point in downloading covers
      await _recordStart(encoder.load);
      check();
      onEmbedding?.call();
      onProgress?.call((done: 0, total: tasks.length));
      await _embedTasks(spec, encoder, tasks, now: now, check: check, cancelToken: cancelToken, onProgress: onProgress);
    } finally {
      /// It takes a lot of memory
      await encoder.release();
    }
  }

  Future<void> _embedTasks(
    RecCoverModelSpec spec,
    RecCoverEncoder encoder,
    List<RecCoverTask> tasks, {
    required int now,
    required void Function() check,
    RecCancelToken? cancelToken,
    RecProgressCallback? onProgress,
  }) async {
    Future<void> putFailure(RecCoverTask task, {required int retryAfter}) =>
        dao.putCoverFailure(task.gid, model: spec.id, failedAt: now - RecConstants.coverRetrySeconds + retryAfter, now: now);

    bool isModelProven = false;
    int embedded = 0;
    Object? failure;

    /// Since the last cover that worked. If none works after them, the problem may be another one.
    List<RecCoverTask> failedInARow = [];
    for (int i = 0; i < tasks.length; i++) {
      check();
      RecCoverTask task = tasks[i];
      Float32List? input;
      try {
        Uint8List bytes = await source.load(task.thumb, cancelToken: cancelToken);
        input = coverToNchw(await _decode(bytes, spec.inputSize).timeout(decodeTimeout), spec);
      } on RecSyncException {
        rethrow;
      } catch (e) {
        failure = e;
      }
      check();

      /// An error of the model isn't one of the cover and ends the loop
      Float32List? embedding;
      if (input != null) {
        Float32List pixels = input;
        Float32List output = isModelProven ? await encoder.embed(pixels) : await _recordStart(() => encoder.embed(pixels));
        embedding = normalizeVector(_checkOutput(spec, output));
        if (!isModelProven) {
          isModelProven = true;
          await forgetCrashes();
        }
        if (embedding == null) {
          failure = 'the embedding is not usable';
        }
      }

      if (embedding != null) {
        await dao.putCover(task.gid, model: spec.id, embedding: quantizeVector(embedding, spec.int8Scale), now: now);
        embedded++;
        for (RecCoverTask failed in failedInARow) {
          await putFailure(failed, retryAfter: RecConstants.coverRetrySeconds);
        }
        failedInARow.clear();
      } else {
        log.debug('No embedding of the cover ${task.gid}: $failure');
        await putFailure(task, retryAfter: task.hasFailed ? RecConstants.coverRetrySeconds : RecConstants.coverFirstRetrySeconds);
        failedInARow.add(task);
      }
      onProgress?.call((done: i + 1, total: tasks.length));
      if (failedInARow.length >= RecConstants.coverMaxFailuresInARow) {
        break;
      }
    }

    log.info('Embedded $embedded of ${tasks.length} covers');
    if (failedInARow.length >= RecConstants.coverMaxFailuresInARow || (embedded == 0 && failedInARow.isNotEmpty)) {
      throw StateError('${failedInARow.length} covers in a row failed, the last one: $failure');
    }
  }

  /// What to spend the [budget] on. The lists are in the order of their importance and hold what is missing.
  ///
  /// Favorites and candidates get one half each, and what the other one doesn't need. Half of the candidates are the best ones. The other
  /// half are arbitrary ones: a head that only knows the best ones wouldn't know what the rest looks like.
  @visibleForTesting
  static List<RecCoverTask> selectCovers({
    required List<RecCoverTask> favorites,
    required List<RecCoverTask> bestCandidates,
    required List<RecCoverTask> shuffledCandidates,
    required int budget,
  }) {
    List<RecCoverTask> takeCandidates(int count) {
      List<RecCoverTask> best = bestCandidates.take((count + 1) ~/ 2).toList();
      Set<int> bestGids = {for (RecCoverTask task in best) task.gid};
      return _interleave([best, shuffledCandidates.where((task) => !bestGids.contains(task.gid)).take(count - best.length).toList()]);
    }

    List<RecCoverTask> candidates = takeCandidates(budget - math.min(budget ~/ 2, favorites.length));
    return _interleave([favorites.take(budget - candidates.length).toList(), candidates]);
  }

  /// One of each in turn, so that an interrupted run got some of all
  static List<RecCoverTask> _interleave(List<List<RecCoverTask>> lists) {
    int longest = lists.fold(0, (length, list) => math.max(length, list.length));
    return [
      for (int i = 0; i < longest; i++)
        for (List<RecCoverTask> list in lists)
          if (i < list.length) list[i],
    ];
  }

  static Float32List _checkOutput(RecCoverModelSpec spec, Float32List output) {
    if (output.length != spec.dimension) {
      throw StateError('The cover model returned ${output.length} values instead of ${spec.dimension}');
    }
    return output;
  }

  // ---------------------------------------------------------------- head

  Future<void> _trainHead(RecCoverModelSpec spec, {required int now, required void Function() check}) async {
    if (!isHeadDue(
      head: (await dao.loadCoverHead(model: spec.id, dimension: spec.dimension))?.meta,
      model: spec.id,
      positives: await dao.countEmbeddedFavorites(model: spec.id),
      negatives: await dao.countEmbeddedNegatives(model: spec.id),
      now: now,
    )) {
      return;
    }

    var data = await dao.loadCoverTrainingInput(model: spec.id, dimension: spec.dimension, scale: spec.int8Scale);
    RecCoverTrainingOutput output = await _train(data.input);
    check();
    RecCoverHead head = await dao.saveCoverHead(
      output,
      model: spec.id,
      trainedAt: now,
      embeddedPositives: data.embeddedPositives,
      embeddedNegatives: data.embeddedNegatives,
    );
    log.info('Cover head ${jsonEncode(head.meta.toJson())}');
  }

  /// [head] is null if there is none that can be used
  static bool isHeadDue({required RecCoverHeadMeta? head, required String model, required int positives, required int negatives, required int now}) {
    if (positives < RecConstants.coverMinPositives || negatives < RecConstants.coverMinNegatives) {
      return false;
    }
    bool hasGrown(int count, int before) => count > before && count - before >= before * RecConstants.coverRetrainGrowth;

    return head == null ||
        head.model != model ||
        hasGrown(positives, head.embeddedPositives) ||
        hasGrown(negatives, head.embeddedNegatives) ||
        now - head.trainedAt > RecConstants.retrainAfterSeconds ||

        /// Trained with a wrong clock
        head.trainedAt > now;
  }

  Future<void> _scoreCandidates(RecCoverModelSpec spec, {required void Function() check, VoidCallback? onScored}) async {
    RecCoverHead? head = await dao.loadCoverHead(model: spec.id, dimension: spec.dimension);
    if (head == null) {
      return;
    }

    int done = 0;
    while (true) {
      check();
      List<({int gid, Int8List embedding})> covers =
          await dao.listCoversToScore(model: spec.id, headVersion: head.meta.version, limit: RecConstants.scoreBatchSize);
      if (covers.isEmpty) {
        break;
      }

      /// Every cover gets a score, so it isn't listed again
      await dao.updateCoverScores({for (var cover in covers) cover.gid: head.score(cover.embedding, spec.int8Scale)}, headVersion: head.meta.version);
      done += covers.length;

      /// Let the UI draw
      await Future.delayed(Duration.zero);
    }
    if (done > 0) {
      log.info('Scored $done covers with head ${head.meta.version}');
      onScored?.call();
    }
  }

  // ---------------------------------------------------------------- answers

  /// Scores of the current head by gid, empty without one
  Future<Map<int, double>> loadScores() async {
    RecCoverModelSpec spec = models.active;
    RecCoverHeadMeta? head = await dao.loadCoverHeadMeta(model: spec.id);
    return head == null ? const {} : await dao.coverScores(model: spec.id, headVersion: head.version);
  }

  Future<RecCoverStats> loadStats() async {
    RecCoverModelSpec spec = models.active;
    return RecCoverStats(
      model: spec,
      embeddedFavorites: await dao.countEmbeddedNewestFavorites(model: spec.id),
      embeddedCandidates: await dao.countEmbeddedCandidates(model: spec.id),
      head: await dao.loadCoverHeadMeta(model: spec.id),
      lastError: await dao.getKv(RecKvKeys.coverLastError),
      isPaused: (await dao.getKvInt(RecKvKeys.coverUnfinishedStarts) ?? 0) >= RecConstants.coverMaxUnfinishedStarts,
    );
  }

  /// Compares what this device computes for the bundled picture with the offline reference. Throws what went wrong. A good result ends a
  /// pause after crashes.
  Future<RecCoverSelfTestResult> selfTest() async {
    RecCoverModelSpec spec = models.active;
    RecCoverSelfTestResult result = await _selfTest(spec, models.fileOf(spec));
    if (result.cosine >= RecConstants.coverMinSelfTestCosine) {
      await forgetCrashes();
    }
    return result;
  }

  Future<RecCoverSelfTestResult> _selfTest(RecCoverModelSpec spec, File? file) async {
    RecCoverEncoder encoder = _createEncoder(spec, file);
    try {
      return await _compareWithReference(spec, encoder);
    } finally {
      await encoder.release();
    }
  }

  Future<RecCoverSelfTestResult> _compareWithReference(RecCoverModelSpec spec, RecCoverEncoder encoder) async {
    await encoder.load();
    ByteData image = await _loadAsset(spec.selfTestImageAsset);
    ByteData expected = await _loadAsset(spec.selfTestVectorAsset);
    List<double> reference = [for (int i = 0; i < expected.lengthInBytes ~/ 4; i++) expected.getFloat32(i * 4, Endian.little)];

    late Float32List output;
    List<int> durations = [];
    for (int i = 0; i < _selfTestRuns; i++) {
      Stopwatch stopwatch = Stopwatch()..start();
      RecCoverPixels pixels = await _decode(image.buffer.asUint8List(image.offsetInBytes, image.lengthInBytes), spec.inputSize).timeout(decodeTimeout);
      output = _checkOutput(spec, await encoder.embed(coverToNchw(pixels, spec)));
      durations.add(stopwatch.elapsedMilliseconds);
    }
    durations.sort();
    return (cosine: cosineSimilarity(output, reference), medianMs: durations[_selfTestRuns ~/ 2]);
  }

  // ---------------------------------------------------------------- models, not during a run

  /// Uses the model in [file] from now on, if it is a known one and works on this device. [file] itself is left alone. Otherwise nothing
  /// changes: throws a [RecCoverImportException], or whatever else went wrong.
  Future<void> importModel(File file) async {
    RecCoverModelSpec? spec = await models.identify(file);
    if (spec == null) {
      throw const RecCoverImportException.unknownFile();
    }

    File staged = await models.stage(file, spec);
    try {
      RecCoverSelfTestResult result = await _selfTest(spec, staged);

      /// Not a number is no pass
      if (!(result.cosine >= RecConstants.coverMinSelfTestCosine)) {
        throw RecCoverImportException.selfTestFailed(result.cosine);
      }
      await models.activate(staged, spec);
      await forgetCrashes();
      log.info('Imported the cover model ${spec.id}, cosine ${result.cosine}, ${result.medianMs} ms');
    } finally {
      if (await staged.exists()) {
        await staged.delete();
      }
    }
  }

  /// Deletes the imported model
  Future<void> useBuiltInModel() async {
    await models.deleteImported();

    /// They were those of the other model
    await forgetCrashes();
  }
}
