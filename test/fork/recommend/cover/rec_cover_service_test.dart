
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/widgets.dart' show AppLifecycleState, WidgetsBinding;
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_backend.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_branch.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_encoder.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_head.dart';
import 'package:jhentai/src/fork/recommend/rec_constants.dart';
import 'package:jhentai/src/fork/recommend/rec_dao.dart';
import 'package:jhentai/src/fork/recommend/rec_favorite_sync.dart';
import 'package:jhentai/src/fork/recommend/rec_feed_crawl.dart';
import 'package:jhentai/src/fork/recommend/rec_item.dart';
import 'package:jhentai/src/fork/recommend/rec_metadata_sync.dart';
import 'package:jhentai/src/fork/recommend/rec_request_gate.dart';
import 'package:jhentai/src/fork/recommend/rec_scorer.dart';
import 'package:jhentai/src/fork/recommend/rec_site_parsers.dart';
import 'package:jhentai/src/fork/recommend/rec_training_set.dart';
import 'package:jhentai/src/fork/recommend/recommend_service.dart';
import 'package:jhentai/src/fork/recommend/recommend_setting.dart';
import 'package:jhentai/src/model/search_config.dart';

import '../../filter_test_util.dart';
import '../rec_test_util.dart';
import 'rec_cover_test_util.dart';

class _HookedDao extends RecDao {
  /// Called when the candidates whose covers are embedded next are asked for
  void Function() onListCandidates = () {};

  _HookedDao(super.db);

  @override
  Future<List<RecCoverTask>> listCandidatesToEmbed({required String model, required int now, required int limit, bool shuffled = false}) {
    onListCandidates();
    return super.listCandidatesToEmbed(model: model, now: now, limit: limit, shuffled: shuffled);
  }
}

/// The covers as a part of a refresh: 120 favorites with odd gids, 240 uploads, a small model instead of the real one
void main() {
  setUpLog();
  setUpWithoutDatabase();

  RecommendSetting originalSetting = recommendSetting;

  late _HookedDao dao;
  late FakeClock clock;
  late FakeCoverSource source;
  late FakeCoverEncoder encoder;
  late RecommendService service;
  late int? member;
  late List<String> feeds;
  late StreamController<AppLifecycleState> lifecycle;
  late RecommendService Function(String operatingSystem, {bool isLifecycleReal}) build;
  late Future<TrainingOutput> Function(TrainingInput input) trainTags;

  RecGallery metadata(int gid) {
    return RecGallery(
      item: buildItem(gid, title: 'Title $gid', posted: 1000, tags: [gid < 20000 || gid % 3 == 0 ? 'female:liked' : 'female:other']),
      thumb: 'https://ehgt.org/$gid.webp',
      fetchedAt: 0,
    );
  }

  setUp(() {
    dao = _HookedDao(openMemoryDao().db);
    clock = FakeClock();
    source = FakeCoverSource();
    encoder = FakeCoverEncoder();
    member = 1;
    feeds = [];
    trainTags = (input) async => trainModel(input);
    recommendSetting = RecommendSetting();
    addTearDown(() => recommendSetting = originalSetting);
    recommendSetting.creatorBacklog.value = false;
    recommendSetting.coversPerRefresh.value = 600;

    RecRequestGate gate = clock.gate(dao);
    lifecycle = StreamController(sync: true);
    build = (operatingSystem, {isLifecycleReal = false}) => RecommendService(
      dao: dao,
      gate: gate,
      favoriteSync: RecFavoriteSync(
        dao: dao,
        gate: gate,
        fetchPage: (_) async => FavoritePage(
          rows: [for (int i = 0; i < 120; i++) (gid: 10001 + i * 2, token: 't', favcat: 0, favedAt: clock.seconds)],
          nextCursor: null,
        ),
      ),
      metadataSync: RecMetadataSync(dao: dao, gate: gate, fetchMetadata: (batch) async => batch.map((gallery) => metadata(gallery.gid)).toList()),
      feedCrawl: RecFeedCrawl(
        dao: dao,
        gate: gate,
        fetchPage: (config, _) async {
          feeds.add(config.keyword ?? '');
          return FeedPage(rows: [
            for (int gid = 20240; gid > 20000; gid--) FeedPageRow(gallery: RecGallery(item: buildItem(gid, posted: 1000), fetchedAt: RecGallery.provisional)),
          ]);
        },
      ),
      coverBranch: RecCoverBranch(
        dao: dao,
        source: source,
        models: buildModelStore(),
        createEncoder: (_, __, ___) => encoder,
        decode: fakeDecodeCover,
        train: (input) async => trainCoverHead(input),
        loadAsset: loadTestAsset,
      ),
      memberId: () => member,
      loadBackground: () async => encodeBackground([
        for (int i = 1; i <= 60; i++) {'g': i, 'c': 'Doujinshi', 't': 'Background $i', 'p': 1, 'x': ['female:other']},
      ]),
      train: (input) => trainTags(input),
      autoRefreshDelay: Duration.zero,
      operatingSystem: operatingSystem,
      lifecycle: isLifecycleReal ? null : lifecycle.stream,
    );
    service = build('android');
  });
  tearDown(() => dao.close());

  /// What the ranking is without covers
  Future<List<(int, double, double)>> tagRanking() async {
    List<(int, double, double)> rows = [
      for (var key in await dao.listRankedKeys()) (key.gid, key.score, displayScore(key.score, posted: key.posted, now: clock.seconds)),
    ];
    return rows
      ..sort((a, b) {
        int result = b.$3.compareTo(a.$3);
        return result != 0 ? result : b.$1.compareTo(a.$1);
      });
  }

  Future<List<(int, double, double)>> ranking() async =>
      [for (RecRankedGallery row in await service.buildRanking()) (row.gallery.gid, row.score, row.display)];

  test('a refresh embeds, trains and ranks with covers', () async {
    List<RecPhase> phases = [];
    service.addListenerId(RecommendService.statusId, () => phases.isEmpty || phases.last != service.phase ? phases.add(service.phase) : null);
    expect(await service.startInitialSync(), RecRunResult.completed);
    expect(phases.where((phase) => phase != RecPhase.idle).last, RecPhase.embeddingCovers);

    RecCoverStats covers = service.stats.covers;
    expect([covers.embeddedFavorites, covers.embeddedCandidates, covers.head!.version, covers.lastError], [120, 240, 1, null]);

    /// Odd covers look like the favorites
    List<(int, double, double)> withCovers = await ranking();
    expect(withCovers, hasLength(240));
    expect(withCovers.take(40).map((row) => (row.$1.isOdd, row.$1 % 3)), everyElement((true, 0)));

    RecExplanation explanation = (await service.explain(20001))!;
    double tagScore = (await dao.getCandidate(20001))!.score!;
    expect(explanation.cover, isPositive);
    expect(explanation.score, closeTo(tagScore + explanation.cover!, 1e-9));
    expect(withCovers.firstWhere((row) => row.$1 == 20001).$2, closeTo(explanation.score, 1e-9));
    expect((await service.explain(20002))!.cover, isNegative);

    /// Switched off, nothing is left of them
    recommendSetting.useCovers.value = false;
    expect(await ranking(), await tagRanking());
    expect((await service.explain(20001))!.cover, isNull);
    expect((await service.explain(20001))!.score, closeTo(tagScore, 1e-9));
  });

  test('switched off nothing is loaded, and the ranking is the one of the tags', () async {
    recommendSetting.useCovers.value = false;
    expect(await service.startInitialSync(), RecRunResult.completed);
    expect([encoder.loads, source.urls], [0, isEmpty]);
    expect(await ranking(), await tagRanking());
  });

  test('a broken model does not fail the refresh, the error is kept until it works', () async {
    encoder.onEmbed = () => throw StateError('no\nmemory ${'x' * 500}');
    expect(await service.startInitialSync(), RecRunResult.completed);
    expect([service.phase, service.lastError], [RecPhase.idle, null]);
    expect(service.stats.lastRefreshAt, clock.seconds);
    expect(service.stats.covers.lastError, startsWith('Bad state: no memory'));
    expect(service.stats.covers.lastError!.length, lessThan(210));
    expect(await ranking(), await tagRanking());

    encoder.onEmbed = () {};
    expect(await service.refresh(), RecRunResult.completed);
    expect(service.stats.covers.lastError, isNull);
    expect(service.stats.covers.head, isNotNull);
  });

  test('a missing model is reported, the phase is never entered', () async {
    encoder.onLoad = () => throw const RecCoverModelMissingException('model.onnx');
    Set<RecPhase> phases = {};
    service.addListenerId(RecommendService.statusId, () => phases.add(service.phase));
    expect(await service.startInitialSync(), RecRunResult.completed);
    expect(service.stats.covers.lastError, startsWith(RecCoverModelMissingException.prefix));
    expect(phases, isNot(contains(RecPhase.embeddingCovers)));
    expect(source.urls, isEmpty);
  });

  test('a broken table does not fail the refresh or the ranking', () async {
    expect(await service.startInitialSync(), RecRunResult.completed);
    await dao.db.customStatement('ALTER TABLE rec_cover RENAME COLUMN score TO other');
    expect(await ranking(), await tagRanking());
    expect((await service.explain(20001))!.cover, isNull);
    await dao.deleteKv(RecKvKeys.coverHeadMeta);
    expect(await service.refresh(), RecRunResult.completed);
    expect(service.stats.covers.lastError, isNotNull);
  });

  test('a cancellation ends the run at once, what is embedded stays', () async {
    encoder.onEmbed = () => encoder.embeds == 5 ? service.cancel() : null;
    expect(await service.startInitialSync(), RecRunResult.cancelled);
    expect(encoder.embeds, 5);
    expect([service.stats.covers.lastError, service.stats.covers.embeddedFavorites + service.stats.covers.embeddedCandidates], [null, 5]);

    /// Those that came before are done
    expect(await ranking(), hasLength(240));
  });

  test('a logout as well', () async {
    encoder.onEmbed = () => encoder.embeds == 5 ? member = null : null;
    expect(await service.startInitialSync(), RecRunResult.cancelled);
    expect(encoder.embeds, 5);
  });

  test('a new feed does not wait for the covers, and both rounds share the budget', () async {
    recommendSetting.coversPerRefresh.value = 150;
    List<String> events = [];
    source.onLoad = (_) => events.add('cover of feed ${feeds.length}');
    encoder.onEmbed = () async {
      if (encoder.embeds == 50) {
        await service.changeFeed(SearchConfig(keyword: 'other'));
      }
    };
    expect(await service.startInitialSync(), RecRunResult.completed);
    expect(feeds, [r'language:chinese$', 'other']);
    expect([events.where((event) => event.endsWith('1')).length, events.length], [50, 150]);
    expect(service.stats.covers.lastError, isNull);

    /// The next refresh has a new one
    encoder.onEmbed = () {};
    await service.refresh();
    expect(encoder.embeds, 300);
  });

  test('a new feed does not wait for a download of a cover', () async {
    source.onLoad = (url) {
      if (source.urls.length == 5) {
        unawaited(service.changeFeed(SearchConfig(keyword: 'other')));
        return Completer<void>().future;
      }
    };
    expect(await service.startInitialSync(), RecRunResult.completed);
    expect(feeds, [r'language:chinese$', 'other']);
  });

  test('pruning and the time of the refresh do not wait for the covers', () async {
    recommendSetting.useCovers.value = false;
    await service.startInitialSync();
    recommendSetting.useCovers.value = true;
    clock.now = clock.now.add(const Duration(days: 40));

    int? lastRefreshAt;
    RecCandidate? expired;
    encoder.onEmbed = () async {
      if (encoder.embeds == 1) {
        lastRefreshAt = await dao.getKvInt(RecKvKeys.lastRefreshAt);
        expired = await dao.getCandidate(20001);
        service.cancel();
      }
    };
    expect(await service.refresh(), RecRunResult.cancelled);
    expect([lastRefreshAt, expired], [clock.seconds, null]);
    expect(service.stats.lastRefreshAt, clock.seconds);
  });

  test('a failed training of the tags is still reported and not a complete refresh, the covers run anyway', () async {
    trainTags = (_) => throw StateError('out of memory');
    expect(await service.startInitialSync(), RecRunResult.failed);
    expect(service.lastError, contains('out of memory'));
    expect(await dao.getKvInt(RecKvKeys.lastRefreshAt), isNull);
    expect(service.stats.covers.embeddedFavorites, 120);
  });

  group('switched off during a run', () {
    test('ends the covers quietly', () async {
      encoder.onEmbed = () => encoder.embeds == 5 ? service.setUseCovers(false) : null;
      expect(await service.startInitialSync(), RecRunResult.completed);
      expect([encoder.embeds, feeds.length, service.phase, service.lastError], [5, 1, RecPhase.idle, null]);
      expect([service.stats.covers.lastError, service.stats.lastRefreshAt], [null, clock.seconds]);
      expect(await ranking(), await tagRanking());
    });

    test('without waiting for a download', () async {
      source.onLoad = (_) {
        unawaited(service.setUseCovers(false));
        return Completer<void>().future;
      };
      expect(await service.startInitialSync(), RecRunResult.completed);
      expect([source.urls.length, encoder.embeds, service.stats.covers.lastError], [1, 0, null]);
    });
  });

  group('in the background', () {
    TestWidgetsFlutterBinding.ensureInitialized();
    tearDown(Get.reset);

    Future<void> start(String operatingSystem, {bool isLifecycleReal = false}) async {
      recommendSetting = RecommendSetting(operatingSystem: operatingSystem)
        ..creatorBacklog.value = false
        ..coversPerRefresh.value = 600
        ..coverBackend.value = operatingSystem == 'ios' ? RecCoverBackend.coreMlProgram : RecCoverBackend.nnapi;
      service = build(operatingSystem, isLifecycleReal: isLifecycleReal);
      await service.doInitBean();
    }

    /// The first one is for the self-test
    const int count = 6;

    void leaveDuringCover(List<String?> markers) {
      encoder.onEmbed = () async {
        if (encoder.embeds == count) {
          markers.add(await dao.getKv(RecKvKeys.coverStarting));
          for (AppLifecycleState state in [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused]) {
            lifecycle.add(state);
          }
        }
      };
    }

    test('iOS ends the covers after the one at hand, nothing is recorded against the backend', () async {
      await start('ios');
      List<String?> markers = [];
      leaveDuringCover(markers);
      expect(await service.startInitialSync(), RecRunResult.completed);
      expect([encoder.embeds, encoder.releases, markers], [count, 1, ['coreMlProgram']]);

      RecCoverStats covers = service.stats.covers;
      expect(covers.embeddedFavorites + covers.embeddedCandidates, count - 1);
      expect([covers.lastError, covers.backendProblem, covers.isPaused], [null, null, false]);
      expect([service.phase, service.lastError, service.stats.lastRefreshAt], [RecPhase.idle, null, clock.seconds]);
      expect(await dao.getKv(RecKvKeys.coverStarting), isNull);

      /// What the next start does after the suspended app was ended
      await service.doAfterBeanReady();
      expect([recommendSetting.coverBackend.value, service.stats.covers.backendProblem], [RecCoverBackend.coreMlProgram, null]);

      /// They don't even begin before the app is back, the rest of a refresh works
      encoder.onEmbed = () {};
      expect(await service.refresh(), RecRunResult.completed);
      expect([encoder.embeds, feeds.length, service.stats.covers.lastError], [count, 2, null]);

      lifecycle.add(AppLifecycleState.hidden);
      lifecycle.add(AppLifecycleState.inactive);
      lifecycle.add(AppLifecycleState.resumed);
      expect(await service.refresh(), RecRunResult.completed);
      expect([service.stats.covers.embeddedFavorites, service.stats.covers.embeddedCandidates], [120, 240]);
    });

    test('iOS does not wait for a download', () async {
      await start('ios');
      source.onLoad = (_) {
        lifecycle.add(AppLifecycleState.paused);
        return Completer<void>().future;
      };
      expect(await service.startInitialSync(), RecRunResult.completed);
      expect([source.urls.length, encoder.releases, service.stats.covers.lastError], [1, 1, null]);
      expect(await dao.getKv(RecKvKeys.coverStarting), isNull);
    });

    test('losing the focus is not enough', () async {
      await start('ios');
      encoder.onEmbed = () => lifecycle.add(AppLifecycleState.inactive);
      await service.startInitialSync();
      expect([service.stats.covers.embeddedFavorites, service.stats.covers.embeddedCandidates], [120, 240]);
    });

    test('iOS is asked for its state if nothing else is given', () async {
      await start('ios', isLifecycleReal: true);
      addTearDown(() => WidgetsBinding.instance.handleAppLifecycleStateChanged(AppLifecycleState.resumed));
      encoder.onEmbed = () {
        if (encoder.embeds == count) {
          for (AppLifecycleState state in [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused]) {
            WidgetsBinding.instance.handleAppLifecycleStateChanged(state);
          }
        }
      };
      WidgetsBinding.instance.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      expect(await service.startInitialSync(), RecRunResult.completed);
      expect(encoder.embeds, count);
    });

    test('iOS starts no model if it was left while the covers were chosen', () async {
      await start('ios');
      dao.onListCandidates = () => lifecycle.add(AppLifecycleState.paused);
      expect(await service.startInitialSync(), RecRunResult.completed);
      expect([encoder.loads, encoder.embeds, service.stats.covers.lastError], [0, 0, null]);
      expect(recommendSetting.coverBackend.value, RecCoverBackend.coreMlProgram);
    });

    test('after a run nothing is recorded, whatever the app does then', () async {
      await start('ios');
      await service.startInitialSync();
      for (AppLifecycleState state in [AppLifecycleState.paused, AppLifecycleState.hidden, AppLifecycleState.resumed]) {
        lifecycle.add(state);
        await Future.delayed(const Duration(milliseconds: 20));
        expect(await dao.getKv(RecKvKeys.coverStarting), isNull);
      }
    });

    test('a record that could not be written does not prevent later ones', () async {
      await start('ios');
      await dao.db.customStatement("CREATE TRIGGER fail BEFORE INSERT ON rec_kv WHEN new.k = 'cover_starting' BEGIN SELECT RAISE(ABORT, 'full'); END");
      await expectLater(service.testCoverModel(), throwsA(anything));
      await dao.db.customStatement('DROP TRIGGER fail');
      List<String?> markers = [];
      encoder.onEmbed = () async => markers.add(await dao.getKv(RecKvKeys.coverStarting));
      expect((await service.testCoverModel()).cosine, closeTo(1, 1e-6));
      expect(markers, everyElement('coreMlProgram'));
      expect(await dao.getKv(RecKvKeys.coverStarting), isNull);
    });

    group('a failure', () {
      const List<AppLifecycleState> leave = [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused];
      const List<AppLifecycleState> comeBack = [AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed];
      Object? problem() => service.stats.covers.backendProblem;

      /// Loading or computing fails in some way, after the app went through [states]
      void breakModel(String how, List<AppLifecycleState> states) {
        FutureOr<void> fail() {
          states.forEach(lifecycle.add);
          return how == 'nonsense' ? null : throw TimeoutException(how);
        }

        encoder.onLoad = () => how == 'load' ? fail() : null;
        encoder.onEmbed = () => how == 'load' ? null : fail();
        if (how == 'nonsense') {
          encoder.output = (_) => Float32List.fromList([0, 1, 0]);
        }
      }

      for (String how in ['load', 'embed', 'nonsense']) {
        for ((String, List<AppLifecycleState>) row in [('in the background', leave), ('after it', [...leave, ...comeBack])]) {
          test('of the start ($how) ${row.$1} says nothing about the backend', () async {
            await start('ios');
            breakModel(how, row.$2);
            expect(await service.startInitialSync(), RecRunResult.completed);

            /// The CPU wasn't tried either
            expect([encoder.loads, encoder.releases], [1, 1]);
            expect([recommendSetting.coverBackend.value, problem(), service.stats.covers.lastError], [RecCoverBackend.coreMlProgram, null, null]);
            expect([service.phase, service.stats.lastRefreshAt, await dao.getKv(RecKvKeys.coverStarting)], [RecPhase.idle, clock.seconds, null]);
          });

          test('of the change to another model ($how) ${row.$1} changes nothing', () async {
            await start('ios');
            await service.reloadState();
            Directory directory = Directory.systemTemp.createTempSync('jhentai_rec_cover_file_');
            addTearDown(() => directory.deleteSync(recursive: true));
            File file = File('${directory.path}/x')..writeAsStringSync(importableTestBytes);
            await service.importCoverModel(file.path);
            await dao.setKv(RecKvKeys.coverLastError, 'x');

            breakModel(how, row.$2);
            await expectLater(service.useCoverModel(importableTestSpec), throwsA(isA<RecCoverInterruptedException>()));
            await service.reloadState();
            expect([service.stats.covers.model, service.stats.covers.lastError], [testCoverSpec, 'x']);
            expect([recommendSetting.coverBackend.value, problem()], [RecCoverBackend.coreMlProgram, null]);

            /// Works when the app stays
            comeBack.forEach(lifecycle.add);
            encoder
              ..onLoad = (() {})
              ..onEmbed = (() {})
              ..output = FakeCoverEncoder().output;
            await service.useCoverModel(importableTestSpec);
            expect([service.stats.covers.model, recommendSetting.coverBackend.value], [importableTestSpec, RecCoverBackend.coreMlProgram]);
          });
        }

        test('without the background ($how) still gives up the backend', () async {
          await start('ios');

          /// Being there before is no excuse, nor is losing the focus
          [...leave, ...comeBack].forEach(lifecycle.add);
          breakModel(how, [AppLifecycleState.inactive]);
          expect(await service.startInitialSync(), RecRunResult.completed);
          expect(recommendSetting.coverBackend.value, RecCoverBackend.cpu);
          expect(problem(), (backend: RecCoverBackend.coreMlProgram, problem: RecCoverBackendProblem.failed, isGivenUp: true));
        });
      }

      test('is what matters: a model that passes is used, even if the app was left meanwhile', () async {
        await start('ios');
        await service.reloadState();
        Directory directory = Directory.systemTemp.createTempSync('jhentai_rec_cover_file_');
        addTearDown(() => directory.deleteSync(recursive: true));
        await service.importCoverModel((File('${directory.path}/x')..writeAsStringSync(importableTestBytes)).path);
        encoder.onLoad = () => [...leave, ...comeBack].forEach(lifecycle.add);
        await service.useCoverModel(importableTestSpec);
        expect([service.stats.covers.model, recommendSetting.coverBackend.value, problem()], [importableTestSpec, RecCoverBackend.coreMlProgram, null]);
      });

      test('that begins in the background counts as one there', () async {
        await start('ios');
        await service.reloadState();
        leave.forEach(lifecycle.add);
        breakModel('load', []);
        await expectLater(service.useCoverModel(testCoverSpec), throwsA(isA<RecCoverInterruptedException>()));
        expect(recommendSetting.coverBackend.value, RecCoverBackend.coreMlProgram);
      });

      test('of a cover later on is no error of the step', () async {
        await start('ios');
        encoder.onEmbed = () {
          if (encoder.embeds == count) {
            leave.forEach(lifecycle.add);
            throw TimeoutException('x');
          }
        };
        expect(await service.startInitialSync(), RecRunResult.completed);
        expect([encoder.embeds, encoder.releases, service.stats.covers.lastError], [count, 1, null]);
        expect([recommendSetting.coverBackend.value, problem()], [RecCoverBackend.coreMlProgram, null]);
      });
    });

    group('during a long start of the model', () {
      late Completer<void> loading;
      late Completer<void> isLoading;

      setUp(() {
        loading = Completer();
        isLoading = Completer();
        encoder.onLoad = () {
          isLoading.complete();
          return loading.future;
        };
      });

      Future<String?> marker() async {
        /// What a change of the state causes takes a moment
        await Future.delayed(const Duration(milliseconds: 20));
        return dao.getKv(RecKvKeys.coverStarting);
      }

      /// Another start of the app with what is stored now
      Future<void> expectNothingRecorded(RecCoverBackend backend) async {
        FakeCoverEncoder unused = encoder;
        encoder = FakeCoverEncoder();
        RecommendService next = build('ios');
        await next.doAfterBeanReady();
        expect([recommendSetting.coverBackend.value, next.stats.covers.backendProblem, next.stats.covers.isPaused], [backend, null, false]);
        expect(await dao.getKv(RecKvKeys.coverUnfinishedStarts), isNull);
        encoder = unused;
      }

      for (RecCoverBackend backend in [RecCoverBackend.coreMlProgram, RecCoverBackend.cpu]) {
        test('iOS takes the record back while it is in the background, with ${backend.name}', () async {
          await start('ios');
          recommendSetting.coverBackend.value = backend;
          Future<RecRunResult> run = service.startInitialSync();
          await isLoading.future;
          expect(await marker(), backend.name);

          lifecycle.add(AppLifecycleState.paused);
          expect(await marker(), isNull);
          await expectNothingRecorded(backend);

          lifecycle.add(AppLifecycleState.hidden);
          expect(await marker(), backend.name);
          lifecycle.add(AppLifecycleState.resumed);
          expect(await marker(), backend.name);
          loading.complete();
          await run;
          expect(await marker(), isNull);
        });
      }

      test('iOS as well while the user compares the backends', () async {
        await start('ios');
        recommendSetting.coverBackend.value = RecCoverBackend.xnnpack;
        List<String?> markers = [];
        encoder.onEmbed = () async => encoder.embeds % 5 == 0 ? markers.add(await dao.getKv(RecKvKeys.coverStarting)) : null;
        Future<void> comparison = service.compareCoverBackends();
        await isLoading.future;
        expect(await marker(), 'cpu');
        lifecycle.add(AppLifecycleState.paused);
        expect(await marker(), isNull);

        /// The tests that begin in the background aren't recorded either
        encoder.onLoad = () => encoder.loads == 3 ? lifecycle.add(AppLifecycleState.hidden) : null;
        loading.complete();
        await comparison;
        expect(markers, [null, null, 'coreMlProgram', 'coreMlNeuralNetwork']);
        expect(await marker(), isNull);
        await expectNothingRecorded(RecCoverBackend.xnnpack);
      });

      test('iOS leaves it away when the app ends', () async {
        await start('ios');
        Future<void> selfTest = service.testCoverModel();
        await isLoading.future;
        lifecycle.add(AppLifecycleState.paused);
        lifecycle.add(AppLifecycleState.detached);
        expect(await marker(), isNull);
        loading.complete();
        await selfTest;
      });

      test('iOS keeps the record of a crash of an earlier start', () async {
        await start('ios');
        await dao.setKv(RecKvKeys.coverStarting, 'coreMlProgram');
        lifecycle.add(AppLifecycleState.paused);
        lifecycle.add(AppLifecycleState.resumed);
        expect(await marker(), 'coreMlProgram');
      });

      test('Android keeps it all the time', () async {
        await start('android');
        Future<RecRunResult> run = service.startInitialSync();
        await isLoading.future;
        for (AppLifecycleState state in [AppLifecycleState.paused, AppLifecycleState.hidden, AppLifecycleState.resumed]) {
          lifecycle.add(state);
          expect(await marker(), 'nnapi');
        }
        loading.complete();
        await run;
        expect(await marker(), isNull);
      });
    });

    for (String operatingSystem in ['android', 'linux']) {
      test('$operatingSystem goes on', () async {
        await start(operatingSystem);
        leaveDuringCover([]);
        expect(await service.startInitialSync(), RecRunResult.completed);
        expect([service.stats.covers.embeddedFavorites, service.stats.covers.embeddedCandidates], [120, 240]);
        expect(service.stats.covers.head, isNotNull);
      });
    }
  });

  test('switching off and on ends a pause after crashes', () async {
    await service.startInitialSync();
    await dao.setKvInt(RecKvKeys.coverUnfinishedStarts, 3);
    await service.reloadState();
    expect(service.stats.covers.isPaused, isTrue);
    await service.setUseCovers(false);
    expect(service.stats.covers.isPaused, isTrue);
    await service.setUseCovers(true);
    expect([service.stats.covers.isPaused, recommendSetting.useCovers.value], [false, true]);
  });

  test('a reset deletes embeddings and head', () async {
    await service.startInitialSync();
    await service.resetAll();
    expect([service.stats.covers.embeddedFavorites, service.stats.covers.head], [0, null]);
    expect(await dao.countEmbeddedNegatives(model: testModelId), 0);
    expect(await dao.getKv(RecKvKeys.coverHeadVectors), isNull);
  });

  test('covers of pruned candidates are deleted', () async {
    await service.startInitialSync();
    clock.now = clock.now.add(const Duration(days: 40));
    encoder.onEmbed = () => throw StateError('');
    await service.refresh();
    expect(await dao.getCandidate(20001), isNull);
    expect((await dao.db.customSelect('SELECT COUNT(*) AS n FROM rec_cover').getSingle()).read<int>('n'), 120);
  });
}
