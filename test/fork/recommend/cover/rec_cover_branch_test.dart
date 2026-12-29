import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_branch.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_encoder.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_head.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_image.dart';
import 'package:jhentai/src/fork/recommend/rec_constants.dart';
import 'package:jhentai/src/fork/recommend/rec_dao.dart';
import 'package:jhentai/src/fork/recommend/rec_sync_common.dart';

import '../../filter_test_util.dart';
import '../rec_test_util.dart';
import 'rec_cover_test_util.dart';

const int day = RecConstants.secondsPerDay;

void main() {
  setUpLog();
  setUpCoverSettings();

  late RecDao dao;
  late FakeCoverSource source;
  late FakeCoverEncoder encoder;
  late RecCoverBranch branch;
  late RecCancelToken token;
  late int now;
  late Future<RecCoverTrainingOutput> Function(RecCoverTrainingInput input) train;
  late RecCoverDecoder decode;

  setUp(() {
    dao = openMemoryDao();
    source = FakeCoverSource();
    encoder = FakeCoverEncoder();
    token = RecCancelToken();
    now = 1000 * day;
    train = (input) async => trainCoverHead(input);
    decode = fakeDecodeCover;
    branch = RecCoverBranch(
      dao: dao,
      source: source,
      models: buildModelStore(),
      createEncoder: (_, __, ___) => encoder,
      decode: (bytes, size) => decode(bytes, size),
      train: (input) => train(input),
      loadAsset: loadTestAsset,
      decodeTimeout: const Duration(milliseconds: 50),
    );
  });
  tearDown(() => dao.close());

  String thumb(int gid) => 'https://ehgt.org/$gid.webp';

  /// Favorites are odd and get the gids from 10001 on, the newest first. Candidates have those from 20000 on, a higher gid has a higher score.
  Future<void> fill({int favorites = 0, int candidates = 0}) async {
    List<int> favoriteGids = [for (int i = 0; i < favorites; i++) 10001 + i * 2];
    List<int> candidateGids = [for (int i = 0; i < candidates; i++) 20000 + i];
    await dao.transaction(() async {
      await dao.upsertFavorites([for (int i = 0; i < favorites; i++) RecFavorite(gid: favoriteGids[i], token: 't', seq: i)]);
      await dao.upsertGalleries([for (int gid in favoriteGids) buildRecGallery(gid, thumb: thumb(gid))]);
      await dao.insertCandidates([for (int gid in candidateGids) buildRecGallery(gid, thumb: thumb(gid))], source: 'feed', now: now);
      await dao.updateScores({for (int gid in candidateGids) gid: gid / 1000}, modelVersion: 1);
    });
  }

  Future<void> run({int budget = 300, RecProgressCallback? onProgress, void Function()? onEmbedding, void Function()? onScored}) {
    return branch.run(
      budget: budget,
      now: now,
      check: () {
        if (token.isCancelled) {
          throw const RecSyncException(RecStopReason.cancelled, 'Cancelled');
        }
      },
      cancelToken: token,
      onProgress: onProgress,
      onEmbedding: onEmbedding,
      onScored: onScored,
    );
  }

  List<int> loadedGids() => [for (String url in source.urls) int.parse(RegExp(r'\d+').firstMatch(url)!.group(0)!)];

  group('selection', () {
    List<RecCoverTask> tasks(Iterable<int> gids) => [for (int gid in gids) (gid: gid, thumb: '', hasFailed: false)];
    List<int> select({int favorites = 0, Iterable<int> best = const [], Iterable<int> shuffled = const [], required int budget}) =>
        RecCoverBranch.selectCovers(
          favorites: tasks([for (int i = 0; i < favorites; i++) 1000 + i]),
          bestCandidates: tasks(best),
          shuffledCandidates: tasks(shuffled),
          budget: budget,
        ).map((task) => task.gid).toList();

    test('half favorites, a quarter best and a quarter arbitrary candidates, in turn', () {
      expect(select(favorites: 9, best: [9, 8, 7, 6], shuffled: [3, 9, 1, 8], budget: 8), [1000, 9, 1001, 3, 1002, 8, 1003, 1]);
    });

    test('without favorites everything goes to candidates, none twice', () {
      expect(select(best: [9, 8, 7, 6, 5], shuffled: [3, 9, 1, 8, 7], budget: 5), [9, 3, 8, 1, 7]);
    });

    test('what one side does not need goes to the other', () {
      expect(select(favorites: 1, best: [9, 8, 7, 6], shuffled: [3, 9, 1, 8], budget: 4), hasLength(4));
      expect(select(favorites: 9, best: [9, 8], shuffled: [8, 9], budget: 8), [1000, 9, 1001, 8, 1002, 1003, 1004, 1005]);
      expect(select(favorites: 2, best: [9], shuffled: [9], budget: 8), [1000, 9, 1001]);
      expect(select(budget: 8), isEmpty);
    });
  });

  test('embeds, trains and scores, and goes on where it stopped', () async {
    await fill(favorites: 160, candidates: 500);
    List<RecSyncProgress> progress = [];
    int embeddings = 0;
    int scored = 0;
    Future<void> next() => run(onProgress: progress.add, onEmbedding: () => embeddings++, onScored: () => scored++);

    await next();
    expect(loadedGids().take(2), [10001, 20499]);
    expect(loadedGids().where((gid) => gid < 20000), [for (int i = 0; i < 150; i++) 10001 + i * 2]);
    expect(loadedGids().toSet(), containsAll([for (int gid = 20425; gid < 20500; gid++) gid]));
    expect([progress.first, progress.last], [(done: 0, total: 300), (done: 300, total: 300)]);

    /// 150 others aren't enough
    expect([(await branch.loadStats()).head, scored], [null, 0]);
    expect(await branch.loadScores(), isEmpty);

    source.urls.clear();
    await next();
    expect(loadedGids().where((gid) => gid < 20000), hasLength(10));
    expect(loadedGids().toSet(), hasLength(300));
    RecCoverStats stats = await branch.loadStats();
    expect([stats.embeddedFavorites, stats.embeddedCandidates, stats.head!.nPos, stats.head!.nNeg, stats.head!.version], [160, 440, 160, 440, 1]);
    expect([embeddings, scored], [2, 1]);

    /// Favorites are red, and so are odd candidates
    Map<int, double> scores = await branch.loadScores();
    expect(scores, hasLength(440));
    expect([for (int gid in scores.keys) if (gid.isOdd) scores[gid]!], everyElement(greaterThan(scores.entries.firstWhere((e) => e.key.isEven).value)));

    /// The rest belongs to the same head
    await next();
    expect((await branch.loadStats()).head!.version, 2);
    expect(await branch.loadScores(), hasLength(500));

    /// Nothing left to do
    int loads = encoder.loads;
    await next();
    expect([encoder.loads, embeddings, scored], [loads, 3, 2]);
  });

  test('new covers are scored by the head there is', () async {
    await fill(favorites: 100, candidates: 1000);
    await run(budget: 1000);
    expect((await branch.loadStats()).head!.version, 1);
    await run(budget: 50);
    expect((await branch.loadStats()).head!.version, 1);
    expect(await branch.loadScores(), hasLength(950));
  });

  test('stops with the newest 600 favorites, and goes on with a new one', () async {
    await fill(favorites: 620, candidates: 10);
    await run(budget: 600);
    expect((await branch.loadStats()).embeddedFavorites, 590);
    source.urls.clear();
    await run(budget: 600);
    expect(source.urls, hasLength(10));
    source.urls.clear();
    await run(budget: 600);
    expect(source.urls, isEmpty);

    await dao.prependFavorites([const RecFavorite(gid: 15001, token: 't', seq: 0)]);
    await dao.upsertGalleries([buildRecGallery(15001, thumb: thumb(15001))]);
    expect((await branch.loadStats()).embeddedFavorites, 599);
    await run(budget: 600);
    expect(source.urls, [thumb(15001)]);
    expect((await branch.loadStats()).embeddedFavorites, 600);
    expect(await dao.countEmbeddedFavorites(model: testModelId), 601);
  });

  test('the model is freed after every run and self-test, whatever happens', () async {
    await fill(favorites: 3);
    encoder.onLoad = () => throw StateError('');
    await expectLater(run(), throwsStateError);
    await expectLater(branch.selfTest(), throwsStateError);
    encoder.onLoad = () {};
    encoder.onEmbed = () => token.cancel();
    await expectLater(run(), throwsStop(RecStopReason.cancelled));
    token = RecCancelToken();
    encoder.onEmbed = () {};
    await run();
    await branch.selfTest();
    expect([encoder.loads, encoder.releases], [5, 5]);

    /// Nothing to embed, nothing to load
    await run();
    expect([encoder.loads, encoder.releases], [5, 5]);
  });

  group('failures', () {
    test('a cover that fails is left alone for 7 days, the others go on', () async {
      await fill(favorites: 5);
      source.onLoad = (url) => url == thumb(10003) ? throw StateError('404') : null;
      await run();
      expect((await branch.loadStats()).embeddedFavorites, 4);

      source.urls.clear();
      now += 7 * day - 1;
      await run();
      expect(source.urls, isEmpty);
      now += 1;
      source.onLoad = (_) {};
      await run();
      expect(source.urls, [thumb(10003)]);
      expect((await branch.loadStats()).embeddedFavorites, 5);
    });

    test('an embedding that is no direction is one of the cover', () async {
      await fill(favorites: 3);
      encoder.output = (nchw) => encoder.embeds == 2 ? Float32List(3) : Float32List.fromList([1, 0, 0]);
      await run();
      expect([encoder.embeds, (await branch.loadStats()).embeddedFavorites], [3, 2]);
    });

    test('fewer than 8 fail the run as well if none works, and are tried again after 6 hours', () async {
      await fill(favorites: 5);
      source.onLoad = (_) => throw StateError('offline');
      await expectLater(run(), throwsA(isA<StateError>().having((e) => e.message, 'message', contains('offline'))));
      expect(source.urls, hasLength(5));

      source.urls.clear();
      source.onLoad = (_) {};
      now += 6 * 3600 - 1;
      await run();
      expect(source.urls, isEmpty);
      now += 1;
      await run();
      expect((await branch.loadStats()).embeddedFavorites, 5);
    });

    test('the last ones after some that worked are tried again after 6 hours, the run is fine', () async {
      await fill(favorites: 6);
      source.onLoad = (url) => {thumb(10003), thumb(10009), thumb(10011)}.contains(url) ? throw StateError('') : null;
      await run();
      expect((await branch.loadStats()).embeddedFavorites, 3);

      source.urls.clear();
      source.onLoad = (_) {};
      now += 6 * 3600;
      await run();
      expect(source.urls, [thumb(10009), thumb(10011)]);
    });

    test('the early retry is given once, so dead covers do not block those behind them', () async {
      await fill(favorites: 20);
      Set<String> dead = {for (int i = 0; i < 8; i++) thumb(10001 + i * 2)};
      source.onLoad = (url) => dead.contains(url) ? throw StateError('404') : null;
      await expectLater(run(), throwsStateError);
      now += 6 * 3600;
      await expectLater(run(), throwsStateError);
      expect(source.urls, [...dead, ...dead]);

      now += 6 * 3600;
      await run();
      expect((await branch.loadStats()).embeddedFavorites, 12);
      source.urls.clear();
      now += 6 * day;
      await run();
      expect(source.urls, isEmpty);
    });

    test('a picture whose decoding never ends is a failure of the cover', () async {
      await fill(favorites: 3);
      decode = (bytes, size) => bytes[0] == (10003 & 255) ? Completer<RecCoverPixels>().future : fakeDecodeCover(bytes, size);
      await run();
      expect((await branch.loadStats()).embeddedFavorites, 2);
      decode = (_, __) => Completer<RecCoverPixels>().future;
      await expectLater(branch.selfTest(), throwsA(isA<TimeoutException>()));
    });

    test('a failed training leaves the previous head in use, and the first failure is reported', () async {
      await fill(favorites: 100, candidates: 1000);
      await run(budget: 600);
      expect(await branch.loadScores(), hasLength(500));

      train = (_) => throw StateError('training');
      await expectLater(run(budget: 300), throwsA(isA<StateError>().having((e) => e.message, 'message', 'training')));
      expect((await branch.loadStats()).head!.version, 1);
      expect(await branch.loadScores(), hasLength(800));

      encoder.onEmbed = () => throw StateError('embedding');
      await expectLater(run(budget: 300), throwsA(isA<StateError>().having((e) => e.message, 'message', 'embedding')));
    });

    test('8 in a row stop the run and are tried again after 6 hours', () async {
      await fill(favorites: 20);
      source.onLoad = (_) => throw StateError('offline');
      await expectLater(run(), throwsA(isA<StateError>().having((e) => e.message, 'message', contains('offline'))));
      expect(source.urls, hasLength(8));

      source.onLoad = (_) {};
      await run();
      expect((await branch.loadStats()).embeddedFavorites, 12);
      now += 6 * 3600;
      await run();
      expect((await branch.loadStats()).embeddedFavorites, 20);
    });

    test('without the model nothing is downloaded, and nothing is marked', () async {
      await fill(favorites: 5);
      bool wasEmbedding = false;
      encoder.onLoad = () => throw const RecCoverModelMissingException('model.onnx');
      await expectLater(run(onEmbedding: () => wasEmbedding = true), throwsA(isA<RecCoverModelMissingException>()));
      expect([source.urls, wasEmbedding], [isEmpty, false]);

      encoder.onLoad = () {};
      await run();
      expect((await branch.loadStats()).embeddedFavorites, 5);
    });

    test('an error of the model ends the embedding, not the training and the scoring', () async {
      await fill(favorites: 100, candidates: 300);
      encoder.onEmbed = () => encoder.embeds > 350 ? throw StateError('no memory') : null;
      await expectLater(run(budget: 600), throwsStateError);
      expect(encoder.embeds, 351);
      expect(await branch.loadScores(), hasLength(250));
    });

    test('an output of another length is an error of the model', () async {
      await fill(favorites: 5);
      encoder.output = (_) => Float32List(4);
      await expectLater(run(), throwsStateError);
      expect(encoder.embeds, 1);
    });
  });

  test('a cancellation ends it before the next cover', () async {
    await fill(favorites: 20, candidates: 20);
    encoder.onEmbed = () => encoder.embeds == 3 ? token.cancel() : null;
    await expectLater(run(), throwsStop(RecStopReason.cancelled));
    expect([source.urls.length, encoder.embeds], [3, 3]);
    expect(await dao.countEmbeddedFavorites(model: testModelId), 2);

    token = RecCancelToken();
    source.onLoad = (_) => token.cancel();
    await expectLater(run(), throwsStop(RecStopReason.cancelled));
    expect(encoder.embeds, 3);
  });

  group('crashes of the runtime', () {
    Future<bool> isRecorded() async => await dao.getKv(RecKvKeys.coverStarting) != null;
    Future<int> unfinished() async => await dao.getKvInt(RecKvKeys.coverUnfinishedStarts) ?? 0;

    /// What a crash leaves behind
    Future<void> crash() => dao.setKvInt(RecKvKeys.coverStarting, 1);

    test('only loading and the first embedding are recorded, not the downloads and the rest', () async {
      await fill(favorites: 3);
      List<String> recorded = [];
      Future<void> note(String step) async => recorded.add('$step ${await isRecorded()}');
      encoder.onLoad = () => note('load');
      source.onLoad = (_) => note('download');
      encoder.onEmbed = () => note('embed');
      await run();
      expect(recorded, ['load true', 'download false', 'embed true', 'download false', 'embed false', 'download false', 'embed false']);
      expect(await isRecorded(), isFalse);
    });

    test('an exception or a cancellation is no crash', () async {
      await fill(favorites: 3);
      encoder.onLoad = () => throw StateError('');
      await expectLater(run(), throwsStateError);
      expect([await isRecorded(), await unfinished()], [false, 0]);
      encoder.onLoad = () {};
      encoder.onEmbed = () => throw StateError('');
      await expectLater(run(), throwsStateError);
      expect(await isRecorded(), isFalse);
      encoder.onEmbed = () {};
      source.onLoad = (_) => token.cancel();
      await expectLater(run(), throwsStop(RecStopReason.cancelled));
      expect([await isRecorded(), await unfinished()], [false, 0]);
    });

    /// Failing without a crash neither counts nor resets
    Future<void> crashThreeTimes() async {
      encoder.onLoad = () => throw StateError('');
      for (int i = 1; i <= 2; i++) {
        await crash();
        await expectLater(run(), throwsStateError);
        expect([await unfinished(), (await branch.loadStats()).isPaused], [i, false]);
      }
      encoder.onLoad = () {};
      await crash();
      int loads = encoder.loads;
      await run();
      await run();
      expect([encoder.loads, await unfinished(), (await branch.loadStats()).isPaused], [loads, 3, true]);
    }

    test('three in a row pause the covers until a self-test works', () async {
      await fill(favorites: 3);
      await crashThreeTimes();
      encoder.output = (_) => Float32List.fromList([0, 1, 0]);
      await branch.selfTest();
      expect((await branch.loadStats()).isPaused, isTrue);

      encoder.output = FakeCoverEncoder().output;
      await branch.selfTest();
      expect((await branch.loadStats()).isPaused, isFalse);
      await run();
      expect((await branch.loadStats()).embeddedFavorites, 3);
    });

    test('or until they are forgotten', () async {
      await fill(favorites: 3);
      await crashThreeTimes();
      await crash();
      await branch.forgetCrashes();
      expect([await isRecorded(), await unfinished()], [false, 0]);
      await run();
      expect((await branch.loadStats()).embeddedFavorites, 3);
    });

    test('a first embedding resets the count', () async {
      await fill(favorites: 3);
      await dao.setKvInt(RecKvKeys.coverUnfinishedStarts, 1);
      await crash();
      encoder.onEmbed = () => encoder.embeds == 2 ? throw StateError('') : null;
      await expectLater(run(), throwsStateError);
      expect(await unfinished(), 0);
    });
  });

  group('self-test', () {
    test('compares with the reference', () async {
      RecCoverSelfTestResult result = await branch.selfTest();
      expect(encoder.embeds, 5);
      expect(result.cosine, closeTo(1, 1e-6));
      expect(result.medianMs, greaterThanOrEqualTo(0));

      encoder.output = (_) => Float32List.fromList([1, 1, 0]);
      expect((await branch.selfTest()).cosine, lessThan(0.5));
    });

    test('reports what is wrong', () async {
      encoder.onLoad = () => throw const RecCoverModelMissingException('model.onnx');
      await expectLater(branch.selfTest(), throwsA(isA<RecCoverModelMissingException>()));
    });
  });
}
