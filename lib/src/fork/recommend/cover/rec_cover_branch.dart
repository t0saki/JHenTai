import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_backend.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_download.dart';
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
import 'package:jhentai/src/fork/recommend/recommend_setting.dart';
import 'package:jhentai/src/service/log.dart';

enum RecCoverBackendProblem {
  /// The app ended while it was in use
  crashed,

  /// It couldn't be used, or gave something else than the reference
  failed,
}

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

  /// The backend that had a problem, and whether it was in use and therefore given up for the CPU. Null if that didn't happen since one was
  /// chosen.
  final ({RecCoverBackend backend, RecCoverBackendProblem problem, bool isGivenUp})? backendProblem;

  const RecCoverStats({
    this.model = builtInCoverModel,
    this.embeddedFavorites = 0,
    this.embeddedCandidates = 0,
    this.head,
    this.lastError,
    this.isPaused = false,
    this.backendProblem,
  });
}

/// [medianMs] is per image, from the encoded picture to the embedding
typedef RecCoverSelfTestResult = ({double cosine, int medianMs});

/// [result] is null if the backend isn't available or failed, which [error] tells in technical text
typedef RecCoverBackendResult = ({RecCoverBackend backend, bool isAvailable, RecCoverSelfTestResult? result, String? error});

/// The second opinion of the recommender: which covers look like those of the favorites.
///
/// Embeds covers with an image model, trains a small head on the embeddings and scores the candidates with it. What it computes is stored at
/// once, so it can be interrupted anywhere.
///
/// All of it belongs to one of the models of [models]. After a switch the rest counts as missing and is replaced step by step.
class RecCoverBranch {
  static const int _selfTestRuns = 5;

  /// Value of [RecKvKeys.coverStarting] while a model is tested that isn't installed yet
  static const String _installMarker = 'install';

  final RecDao dao;
  final RecCoverSource source;
  final RecCoverModelStore models;
  final RecCoverDownloader downloader;
  final RecCoverEncoderFactory _createEncoder;
  final RecCoverDecoder _decode;
  final RecCoverTrainer _train;
  final Future<ByteData> Function(String asset) _loadAsset;

  /// For the decoder, which belongs to the engine and could keep a run waiting forever
  final Duration decodeTimeout;

  /// Starts of the model that are going on in this process, see [_recordStart]
  int _recordedStarts = 0;

  /// What the last one of them has recorded, null if there is none
  String? _marker;
  bool _isSuspended = false;

  /// How often that has begun
  int _suspensions = 0;
  Future<void> _markerWrites = Future.value();

  RecCoverBranch({
    required this.dao,
    RecCoverSource? source,
    RecCoverModelStore? models,
    RecCoverDownloader? downloader,
    RecCoverEncoderFactory? createEncoder,
    RecCoverDecoder? decode,
    RecCoverTrainer? train,
    Future<ByteData> Function(String asset)? loadAsset,
    this.decodeTimeout = const Duration(seconds: 30),
  })  : source = source ?? recCoverSource,
        models = models ?? RecCoverModelStore(),
        downloader = downloader ?? RecCoverDownloader(),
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
    await noteUnfinishedStart();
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

  /// An error of the runtime of the model, or of a driver, can end the app, and the next automatic refresh would do it again. So it is recorded
  /// before that can happen, and no longer than necessary: the app may as well be closed by the user. [marker] is the name of the backend or
  /// [_installMarker].
  Future<T> _recordStart<T>(String marker, Future<T> Function() action) async {
    await noteUnfinishedStart();
    _recordedStarts++;
    _marker = marker;
    try {
      await _storeMarker();
      return await action();
    } finally {
      _recordedStarts--;
      if (_recordedStarts == 0) {
        _marker = null;
        await _storeMarker();
      }
    }
  }

  /// One after the other, and each one with the state of that moment: the last one is right, whatever changed meanwhile
  Future<void> _storeMarker() {
    Future<void> write = _markerWrites.then((_) {
      String? marker = _isSuspended ? null : _marker;
      return marker == null ? dao.deleteKv(RecKvKeys.coverStarting) : dao.setKv(RecKvKeys.coverStarting, marker);
    });
    _markerWrites = write.then((_) {}, onError: (_) {});
    return write;
  }

  /// While the system may end the app at any time, that isn't a crash: nothing is recorded, not even a start that is going on. Afterwards it is
  /// again, if it is still going on.
  Future<void> setSuspended(bool value) async {
    if (value) {
      _suspensions++;
    }
    _isSuspended = value;

    /// One that is stored but not of this process is that of a crash, see [noteUnfinishedStart]
    if (_marker != null) {
      await _storeMarker();
    }
  }

  /// Calls [test]. If the app was suspended at any moment meanwhile, a failure says nothing about the backend. The time goes on while the app
  /// stands still, so even a timeout after it is back may be caused by that.
  Future<({bool isPassed, bool wasSuspended, Object? error})> _testBackend(
    RecCoverBackend backend,
    Future<RecCoverSelfTestResult> Function() test,
  ) async {
    bool wasSuspended = _isSuspended;
    int suspensions = _suspensions;
    bool isPassed = false;
    Object? error;
    try {
      RecCoverSelfTestResult result = await test();
      isPassed = _isPassed(result);
      if (!isPassed) {
        log.warning('The cover model gives cosine ${result.cosine} with ${backend.label}');
      }
    } catch (e) {
      error = e;
      log.warning('The cover model does not work with ${backend.label}', e);
    }
    return (isPassed: isPassed, wasSuspended: wasSuspended || suspensions != _suspensions, error: error);
  }

  /// Drivers may crash at any time, not only at the start. The CPU has proven itself with the first embedding.
  Future<T> _recordUse<T>(RecCoverBackend backend, Future<T> Function() action, {bool isProven = true}) =>
      backend == RecCoverBackend.cpu && isProven ? action() : _recordStart(backend.name, action);

  /// Draws the conclusions if the app ended during a start: another backend than the CPU isn't used again, one on the CPU is counted. A model
  /// that was to be installed isn't, which is enough. Call it before anything that starts the model, the sooner the better.
  Future<void> noteUnfinishedStart() async {
    if (_recordedStarts > 0) {
      return;
    }
    String? name = await dao.getKv(RecKvKeys.coverStarting);
    if (name == null) {
      return;
    }
    if (name == _installMarker) {
      log.warning('The app ended while a cover model was tested to be installed');
      await dao.deleteKv(RecKvKeys.coverStarting);
      return;
    }

    RecCoverBackend backend = RecCoverBackend.values.where((backend) => backend.name == name).firstOrNull ?? RecCoverBackend.cpu;
    log.warning('The app ended while the cover model was started with ${backend.label}');
    if (backend == RecCoverBackend.cpu) {
      await dao.setKvInt(RecKvKeys.coverUnfinishedStarts, (await dao.getKvInt(RecKvKeys.coverUnfinishedStarts) ?? 0) + 1);
    } else {
      await _giveUpBackend(backend, RecCoverBackendProblem.crashed);
    }
    await dao.deleteKv(RecKvKeys.coverStarting);
  }

  Future<bool> _isPausedAfterCrashes() async =>
      (await dao.getKvInt(RecKvKeys.coverUnfinishedStarts) ?? 0) >= RecConstants.coverMaxUnfinishedStarts;

  /// Ends the pause, and makes the next one as far away as at first. A start that is going on stays recorded.
  Future<void> forgetCrashes() {
    return dao.transaction(() async {
      if (_recordedStarts == 0) {
        await dao.deleteKv(RecKvKeys.coverStarting);
      }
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

    /// The app may have left the foreground meanwhile
    check();

    /// Without a model there is no point in downloading covers
    ({RecCoverEncoder encoder, RecCoverBackend backend}) started = await _startEncoder(spec);
    RecCoverEncoder encoder = started.encoder;
    try {
      check();
      onEmbedding?.call();
      onProgress?.call((done: 0, total: tasks.length));
      await _embedTasks(spec, encoder, tasks, backend: started.backend, now: now, check: check, cancelToken: cancelToken, onProgress: onProgress);
    } finally {
      /// It takes a lot of memory
      await _recordUse(started.backend, encoder.release);
    }
  }

  /// The model on the chosen backend. Another one than the CPU has to prove every time that it works, an update of the system may have changed
  /// its driver. If it doesn't, it's the CPU from then on.
  Future<({RecCoverEncoder encoder, RecCoverBackend backend})> _startEncoder(RecCoverModelSpec spec) async {
    RecCoverRuntime runtime = _runtime;
    if (runtime.backend != RecCoverBackend.cpu) {
      RecCoverEncoder encoder = _createEncoder(spec, models.fileOf(spec), runtime);
      ({bool isPassed, bool wasSuspended, Object? error}) test = await _testBackend(
        runtime.backend,
        () => _recordStart(runtime.backend.name, () => _compareWithReference(spec, encoder, runs: 1)),
      );
      if (test.isPassed) {
        return (encoder: encoder, backend: runtime.backend);
      }
      if (test.error is RecCoverModelMissingException) {
        throw test.error!;
      }
      await _recordUse(runtime.backend, encoder.release);
      if (test.wasSuspended) {
        throw const RecSyncException(RecStopReason.cancelled, 'The app left the foreground while the cover model was started');
      }
      await _giveUpBackend(runtime.backend, RecCoverBackendProblem.failed);
    }

    RecCoverEncoder encoder = _createEncoder(spec, models.fileOf(spec), (backend: RecCoverBackend.cpu, threads: runtime.threads));
    try {
      await _recordStart(RecCoverBackend.cpu.name, encoder.load);
      return (encoder: encoder, backend: RecCoverBackend.cpu);
    } catch (_) {
      await encoder.release();
      rethrow;
    }
  }

  Future<void> _embedTasks(
    RecCoverModelSpec spec,
    RecCoverEncoder encoder,
    List<RecCoverTask> tasks, {
    required RecCoverBackend backend,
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
        Float32List output = await _recordUse(backend, () => encoder.embed(pixels), isProven: isModelProven);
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
      isPaused: await _isPausedAfterCrashes(),
      backendProblem: _parseBackendProblem(await dao.getKv(RecKvKeys.coverBackendProblem)),
    );
  }

  /// Compares what this device computes for the bundled picture with the offline reference. Throws what went wrong. A good result ends a
  /// pause after crashes.
  Future<RecCoverSelfTestResult> selfTest() async {
    RecCoverModelSpec spec = models.active;
    RecCoverSelfTestResult result = await _selfTest(spec, models.fileOf(spec), _runtime);
    if (_isPassed(result)) {
      await forgetCrashes();
    }
    return result;
  }

  /// Not a number is no pass
  static bool _isPassed(RecCoverSelfTestResult result) => result.cosine >= RecConstants.coverMinSelfTestCosine;

  /// [marker] is that of [_recordStart], the backend if null
  Future<RecCoverSelfTestResult> _selfTest(RecCoverModelSpec spec, File? file, RecCoverRuntime runtime, {String? marker}) async {
    RecCoverEncoder encoder = _createEncoder(spec, file, runtime);
    try {
      return await _recordStart(marker ?? runtime.backend.name, () => _compareWithReference(spec, encoder, runs: _selfTestRuns));
    } finally {
      await _recordUse(runtime.backend, encoder.release);
    }
  }

  Future<RecCoverSelfTestResult> _compareWithReference(RecCoverModelSpec spec, RecCoverEncoder encoder, {required int runs}) async {
    await encoder.load();
    ByteData image = await _loadAsset(spec.selfTestImageAsset);
    ByteData expected = await _loadAsset(spec.selfTestVectorAsset);
    List<double> reference = [for (int i = 0; i < expected.lengthInBytes ~/ 4; i++) expected.getFloat32(i * 4, Endian.little)];

    late Float32List output;
    List<int> durations = [];
    for (int i = 0; i < runs; i++) {
      Stopwatch stopwatch = Stopwatch()..start();
      RecCoverPixels pixels = await _decode(image.buffer.asUint8List(image.offsetInBytes, image.lengthInBytes), spec.inputSize).timeout(decodeTimeout);
      output = _checkOutput(spec, await encoder.embed(coverToNchw(pixels, spec)));
      durations.add(stopwatch.elapsedMilliseconds);
    }
    durations.sort();
    return (cosine: cosineSimilarity(output, reference), medianMs: durations[runs ~/ 2]);
  }

  // ---------------------------------------------------------------- backends, not during a run

  static RecCoverRuntime get _runtime => (backend: recommendSetting.coverBackend.value, threads: recommendSetting.coverThreads.value);

  /// Uses [backend] from now on if the self-test of the current model passes with it. Otherwise nothing changes: throws a
  /// [RecCoverInstallException] or a [RecCoverBackendUnavailableException], or whatever else went wrong.
  Future<void> selectBackend(RecCoverBackend backend) async {
    if (backend != RecCoverBackend.cpu) {
      RecCoverModelSpec spec = models.active;
      RecCoverSelfTestResult result = await _selfTest(spec, models.fileOf(spec), (backend: backend, threads: _runtime.threads));
      if (!_isPassed(result)) {
        throw RecCoverInstallException.selfTestFailed(result.cosine);
      }
      log.info('The cover model uses ${backend.label}, cosine ${result.cosine}, ${result.medianMs} ms');
    }
    await recommendSetting.saveCoverBackend(backend);
    await dao.deleteKv(RecKvKeys.coverBackendProblem);
  }

  /// Tests the current model with every backend of this platform. Changes nothing.
  Future<List<RecCoverBackendResult>> compareBackends() async {
    RecCoverModelSpec spec = models.active;
    List<RecCoverBackendResult> results = [];
    for (RecCoverBackend backend in recommendSetting.coverBackendOptions) {
      try {
        RecCoverSelfTestResult result = await _selfTest(spec, models.fileOf(spec), (backend: backend, threads: _runtime.threads));
        results.add((backend: backend, isAvailable: true, result: result, error: null));
      } on RecCoverModelMissingException {
        rethrow;
      } catch (e) {
        log.warning('The cover model does not work with ${backend.label}', e);
        results.add((backend: backend, isAvailable: e is! RecCoverBackendUnavailableException, result: null, error: '$e'));
      }
    }
    log.info('Cover backends of ${spec.id}: $results');
    return results;
  }

  /// Records the problem. If [backend] is the one in use and not only tried, it's the CPU from now on.
  Future<void> _giveUpBackend(RecCoverBackend backend, RecCoverBackendProblem problem) async {
    bool isInUse = recommendSetting.coverBackend.value == backend;
    if (isInUse) {
      await recommendSetting.saveCoverBackend(RecCoverBackend.cpu);
    }
    await dao.setKv(RecKvKeys.coverBackendProblem, [problem.name, backend.name, if (isInUse) _givenUp].join(':'));
  }

  static const String _givenUp = 'given_up';

  static ({RecCoverBackend backend, RecCoverBackendProblem problem, bool isGivenUp})? _parseBackendProblem(String? text) {
    List<String> parts = text?.split(':') ?? const [];
    RecCoverBackendProblem? problem = RecCoverBackendProblem.values.where((problem) => problem.name == parts.elementAtOrNull(0)).firstOrNull;
    RecCoverBackend? backend = RecCoverBackend.values.where((backend) => backend.name == parts.elementAtOrNull(1)).firstOrNull;
    return problem == null || backend == null ? null : (backend: backend, problem: problem, isGivenUp: parts.elementAtOrNull(2) == _givenUp);
  }

  // ---------------------------------------------------------------- models, not during a run

  /// Installs the model in [file], if it is a known one and works on this device. [file] itself is left alone. Returns the model, which isn't
  /// used before [useModel]. Otherwise nothing changes: throws a [RecCoverInstallException], or whatever else went wrong.
  Future<RecCoverModelSpec> importModel(File file) async {
    RecCoverModelSpec? spec = await models.identify(file);
    if (spec == null) {
      throw const RecCoverInstallException(RecCoverInstallError.unknownFile);
    }

    File partial = await models.createPartialFile(spec, isDownload: false);
    try {
      await file.copy(partial.path);
      await _testModel(spec, partial);
      await models.install(partial, spec);
      return spec;
    } finally {
      await _deleteIfExists(partial);
    }
  }

  /// The first half of a download, may go on during a run. See [RecCoverDownloader.download]. Then call [installDownload].
  Future<File> downloadModel(RecCoverModelSpec spec, {String? token, RecCancelToken? cancelToken, RecProgressCallback? onProgress}) async {
    File partial = await models.createPartialFile(spec, isDownload: true);
    await downloader.download(spec, partial, token: token, cancelToken: cancelToken, onProgress: onProgress);
    return partial;
  }

  /// Same as [importModel] for the result of [downloadModel], which is gone afterwards in any case
  Future<void> installDownload(RecCoverModelSpec spec, File partial) async {
    try {
      await verifyModel(spec, partial);
      await models.install(partial, spec);
    } finally {
      await _deleteIfExists(partial);
    }
  }

  /// Throws a [RecCoverInstallException], or whatever else went wrong, if [file] isn't the one of [spec] or doesn't work on this device
  Future<void> verifyModel(RecCoverModelSpec spec, File file) async {
    if ((await models.identify(file))?.id != spec.id) {
      throw const RecCoverInstallException(RecCoverInstallError.wrongFile);
    }
    await _testModel(spec, file);
  }

  /// On the CPU, which every model has to work with
  Future<void> _testModel(RecCoverModelSpec spec, File file) async {
    RecCoverRuntime runtime = (backend: RecCoverBackend.cpu, threads: _runtime.threads);
    RecCoverSelfTestResult result = await _selfTest(spec, file, runtime, marker: _installMarker);
    if (!_isPassed(result)) {
      throw RecCoverInstallException.selfTestFailed(result.cosine);
    }
    log.info('The cover model ${spec.id} works, cosine ${result.cosine}, ${result.medianMs} ms');
  }

  /// Instead of [installDownload]
  Future<void> discardDownload(File partial) => _deleteIfExists(partial);

  static Future<void> _deleteIfExists(File file) async {
    if (await file.exists()) {
      await file.delete();
    }
  }

  /// Ranks with [spec] from now on, which must be installed. If it doesn't work with the chosen backend, that is the CPU from now on. Throws a
  /// [RecCoverInterruptedException] if that can't be told, and nothing changes.
  Future<void> useModel(RecCoverModelSpec spec) async {
    if (!models.isInstalled(spec)) {
      throw RecCoverModelMissingException(models.fileOf(spec)!.path);
    }

    RecCoverRuntime runtime = _runtime;
    if (runtime.backend != RecCoverBackend.cpu) {
      ({bool isPassed, bool wasSuspended, Object? error}) test =
          await _testBackend(runtime.backend, () => _selfTest(spec, models.fileOf(spec), runtime));
      if (!test.isPassed && test.wasSuspended) {
        throw const RecCoverInterruptedException();
      }
      if (!test.isPassed) {
        await _giveUpBackend(runtime.backend, RecCoverBackendProblem.failed);
      }
    }
    await models.activate(spec);

    /// They were those of the other model
    await forgetCrashes();
  }

  /// If it is in use, the built-in one is used from now on
  Future<void> deleteModel(RecCoverModelSpec spec) async {
    bool isActive = models.active.id == spec.id;
    await models.delete(spec);
    if (isActive) {
      await forgetCrashes();
    }
  }
}
