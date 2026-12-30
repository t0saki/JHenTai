import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart' hide Response;
import 'package:jhentai/src/enum/config_enum.dart';
import 'package:jhentai/src/exception/eh_site_exception.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_backend.dart';
import 'package:jhentai/src/fork/recommend/rec_constants.dart';
import 'package:jhentai/src/fork/recommend/rec_dao.dart';
import 'package:jhentai/src/fork/recommend/rec_favorite_sync.dart';
import 'package:jhentai/src/fork/recommend/rec_feed_crawl.dart';
import 'package:jhentai/src/fork/recommend/rec_item.dart';
import 'package:jhentai/src/fork/recommend/rec_metadata_sync.dart';
import 'package:jhentai/src/fork/recommend/rec_request_gate.dart';
import 'package:jhentai/src/fork/recommend/rec_scorer.dart';
import 'package:jhentai/src/fork/recommend/rec_site_parsers.dart';
import 'package:jhentai/src/fork/recommend/rec_sync_common.dart';
import 'package:jhentai/src/fork/recommend/rec_training_set.dart';
import 'package:jhentai/src/fork/recommend/recommend_service.dart';
import 'package:jhentai/src/fork/recommend/recommend_setting.dart';
import 'package:jhentai/src/main.dart';
import 'package:jhentai/src/model/gallery.dart';
import 'package:jhentai/src/model/search_config.dart';
import 'package:jhentai/src/service/jh_service.dart';
import 'package:jhentai/src/service/local_block_rule_service.dart';
import 'package:jhentai/src/service/local_config_service.dart';
import 'package:jhentai/src/setting/user_setting.dart';

import '../filter_test_util.dart';
import 'rec_test_util.dart';

class _BlockSomeService extends LocalBlockRuleService {
  final Set<int> blocked = {};

  @override
  Future<List<T>> executeRules<T>(List<T> items) async => items.where((item) => !blocked.contains((item as Gallery).gid)).toList();
}

/// The real services on a real database, only the site is faked
void main() {
  setUpLog();
  setUpWithoutDatabase();

  const int day = RecConstants.secondsPerDay;

  RecommendSetting originalSetting = recommendSetting;

  late RecDao dao;
  late FakeClock clock;
  late RecommendService service;
  late int? member;

  /// Newest first. Gids have 5 digits, which makes the tokens valid ones.
  late List<int> siteFavorites;
  late List<int> siteUploads;

  /// 'favorites', 'feed <keyword>' or 'gdata', in the order of the requests
  late List<String> requests;

  /// Called before each answer
  late FutureOr<void> Function(String request) onRequest;

  late List<TrainingInput> trainings;
  late Future<TrainingOutput> Function(TrainingInput input) trainer;

  /// What the site finds for a creator ('artist:name'). Gids from 30000 on were posted long ago.
  late Map<String, List<int>> siteWorks;

  /// Nobody made the other galleries
  late Map<int, List<String>> creators;

  int postedAt(int gid) => clock.seconds - (gid < 30000 ? 5 : 400) * day;

  /// Odd uploads look like the favorites
  RecGallery metadata(int gid) {
    return RecGallery(
      item: buildItem(
        gid,
        title: 'Title $gid',
        posted: postedAt(gid),
        tags: [...?creators[gid], gid < 20000 || gid.isOdd ? 'female:liked' : 'female:other', 'language:chinese'],
      ),
      thumb: 'https://ehgt.org/$gid.webp',
      fetchedAt: 0,
    );
  }

  RecommendService buildService() {
    RecRequestGate gate = clock.gate(dao);
    Future<void> answer(String request) async {
      requests.add(request);
      await onRequest(request);
    }

    return RecommendService(
      dao: dao,
      gate: gate,
      favoriteSync: RecFavoriteSync(
        dao: dao,
        gate: gate,
        expectedTotal: () => siteFavorites.length,
        fetchPage: (cursor) async {
          await answer('favorites');
          int start = cursor == null ? 0 : siteFavorites.indexOf(int.parse(cursor)) + 1;
          List<int> gids = siteFavorites.skip(start).take(20).toList();
          return FavoritePage(
            rows: [for (int gid in gids) (gid: gid, token: 'token$gid', favcat: 0, favedAt: clock.seconds)],
            nextCursor: start + 20 < siteFavorites.length ? '${gids.last}' : null,
          );
        },
      ),
      metadataSync: RecMetadataSync(
        dao: dao,
        gate: gate,
        fetchMetadata: (batch) async {
          await answer('gdata');
          return batch.map((gallery) => metadata(gallery.gid)).toList();
        },
      ),
      feedCrawl: RecFeedCrawl(
        dao: dao,
        gate: gate,
        fetchPage: (searchConfig, cursor) async {
          await answer('feed ${searchConfig.keyword}');
          RegExpMatch? creator = RegExp(r'((?:artist|group):)"(.+)\$"').firstMatch(searchConfig.keyword ?? '');
          return FeedPage(rows: [
            for (int gid in creator == null ? siteUploads : siteWorks['${creator.group(1)}${creator.group(2)}'] ?? const [])
              FeedPageRow(gallery: RecGallery(item: buildItem(gid, posted: postedAt(gid)), fetchedAt: RecGallery.provisional)),
          ]);
        },
      ),
      memberId: () => member,
      loadBackground: () async => encodeBackground([
        for (int i = 1; i <= 60; i++) {'g': i, 'c': 'Doujinshi', 't': 'Background $i', 'p': 1, 'x': ['female:other']},
      ]),
      train: (input) {
        trainings.add(input);
        return trainer(input);
      },
      autoRefreshDelay: Duration.zero,
    );
  }

  setUp(() {
    dao = openMemoryDao();
    clock = FakeClock();
    member = 1;
    siteFavorites = List.generate(40, (i) => 10040 - i);
    siteUploads = List.generate(6, (i) => 20006 - i);
    siteWorks = {};
    creators = {};
    requests = [];
    onRequest = (_) {};
    trainings = [];
    trainer = (input) async => trainModel(input);
    recommendSetting = RecommendSetting();
    addTearDown(() => recommendSetting = originalSetting);
    recommendSetting.creatorBacklog.value = false;
    service = buildService();
  });
  tearDown(() => dao.close());

  Future<int?> kv(String key) => dao.getKvInt(key);

  Future<List<int>> rankedGids() async => (await service.buildRanking()).map((row) => row.gallery.gid).toList();

  Future<void> syncInitially() async {
    expect(await service.startInitialSync(), RecRunResult.completed);
    requests.clear();
  }

  group('refresh', () {
    test('the initial sync goes through all steps in order', () async {
      Set<RecPhase> phases = {};
      service.addListenerId(RecommendService.statusId, () => phases.add(service.phase));

      Future<RecRunResult> run = service.startInitialSync();
      expect(service.isRunning, isTrue);
      expect(await run, RecRunResult.completed);

      expect(requests, ['favorites', 'favorites', r'feed language:chinese$', 'gdata', 'gdata']);
      expect(phases.where((phase) => phase != RecPhase.idle), [
        RecPhase.syncingFavorites, RecPhase.crawlingFeed, RecPhase.fetchingMetadata, RecPhase.training, RecPhase.scoring, //
      ]);
      expect([service.phase, service.progress, service.lastError, service.isRunning], [RecPhase.idle, null, null, false]);

      expect([service.modelMeta!.version, service.modelMeta!.nPos], [1, 40]);
      expect([service.stats.favorites, service.stats.trainableFavorites, service.stats.siteFavorites], [40, 40, 40]);
      expect([service.stats.candidates, service.stats.missingMetadata, service.stats.isFavoriteWalkPending], [6, 0, false]);
      expect([service.stats.favoritesSyncedAt, service.stats.lastRefreshAt], [isNotNull, clock.seconds]);
      expect(await rankedGids(), [20005, 20003, 20001, 20006, 20004, 20002]);
    });

    test('scores carry the model version and follow a new model', () async {
      await syncInitially();
      RecCandidate before = (await dao.getCandidate(20005))!;
      expect(before.scoredModel, 1);
      RecModel model = (await dao.loadModel())!;
      expect(before.score, closeTo(model.score(['t:female:liked', 'k:doujinshi']), 1e-9));

      expect(await service.retrain(), RecRunResult.completed);
      expect((await dao.getCandidate(20005))!.scoredModel, 2);
      expect(service.modelMeta!.version, 2);
      expect(requests, isEmpty);
    });

    test('more candidates than one chunk are all scored', () async {
      siteUploads = List.generate(RecConstants.scoreBatchSize * 2 + 1, (i) => 21000 - i);
      await syncInitially();
      expect(await service.buildRanking(), hasLength(siteUploads.length));
    });

    test('is single-flight', () async {
      await syncInitially();
      Future<RecRunResult> first = service.refresh(manual: true);
      expect(service.refresh(), same(first));
      expect(service.startInitialSync(), same(first));
      expect(await service.retrain(), RecRunResult.busy);
      expect(await service.fullResyncFavorites(), RecRunResult.busy);
      await first;
      expect(requests, ['favorites', r'feed language:chinese$']);

      await service.refresh();
      expect(requests, hasLength(4));
    });

    test('waits for the end of a training, once for all callers', () async {
      await syncInitially();
      late Future<List<RecRunResult>> refreshes;
      trainer = (input) async {
        refreshes = Future.wait([service.refresh(manual: true), service.refresh(), service.startInitialSync()]);
        return trainModel(input);
      };
      expect(await service.retrain(), RecRunResult.completed);
      expect(await refreshes, List.filled(3, RecRunResult.completed));
      expect(requests, ['favorites', r'feed language:chinese$']);
      expect([service.isRunning, trainings.length], [false, 2]);
    });

    test('that waits is dropped by a cancel, but not by one before it', () async {
      await syncInitially();
      late Future<RecRunResult> refresh;
      trainer = (input) async {
        refresh = service.refresh(manual: true);
        service.cancel();
        return trainModel(input);
      };
      expect(await service.retrain(), RecRunResult.cancelled);
      expect(await refresh, RecRunResult.cancelled);
      expect([requests, service.isRunning], [isEmpty, false]);

      trainer = (input) async {
        service.cancel();
        refresh = service.refresh(manual: true);
        return trainModel(input);
      };
      expect(await service.retrain(), RecRunResult.cancelled);
      expect(await refresh, RecRunResult.completed);
      expect(requests, hasLength(2));
    });

    test('never begins the first full sync, only a manual one goes on with it', () async {
      expect(await service.refresh(manual: true), RecRunResult.needsInitialSync);
      expect(requests, isEmpty);

      onRequest = (_) => service.cancel();
      expect(await service.startInitialSync(), RecRunResult.cancelled);
      expect(requests, ['favorites']);
      expect([service.phase, service.stats.favorites], [RecPhase.idle, 20]);
      expect([service.stats.isInitialSyncDone, service.stats.isFavoriteWalkPending], [false, true]);

      onRequest = (_) {};
      requests.clear();
      expect(await service.refresh(), RecRunResult.needsInitialSync);
      expect(requests, isEmpty);
      expect(await service.refresh(manual: true), RecRunResult.completed);
      expect(requests.where((request) => request == 'favorites'), hasLength(1));
    });

    test('cancel ends the run before the next step', () async {
      await syncInitially();
      siteUploads = [20010];
      onRequest = (request) => request.startsWith('feed') ? service.cancel() : null;
      expect(await service.refresh(), RecRunResult.cancelled);
      expect(requests, ['favorites', r'feed language:chinese$']);
      expect([service.isRunning, service.phase, service.lastError], [false, RecPhase.idle, null]);

      /// What the crawl stored isn't lost
      onRequest = (_) {};
      expect(await service.refresh(), RecRunResult.completed);
      expect(await rankedGids(), contains(20010));
    });

    test('a refusal starts the cooldown, which stops later runs before any request', () async {
      await syncInitially();
      onRequest = (request) => throw EHSiteException(type: EHSiteExceptionType.banned, message: 'banned');
      expect(await service.refresh(manual: true), RecRunResult.coolingDown);
      expect(requests, ['favorites']);
      expect([service.phase, service.cooldownUntil], [RecPhase.coolingDown, clock.seconds + RecConstants.cooldownSeconds]);

      onRequest = (_) {};
      expect(await service.refresh(manual: true), RecRunResult.coolingDown);
      expect(await service.fullResyncFavorites(), RecRunResult.coolingDown);
      expect(requests, hasLength(1));

      /// Needs no request
      expect(await service.retrain(), RecRunResult.completed);
      expect(service.phase, RecPhase.coolingDown);

      clock.now = clock.now.add(const Duration(hours: 6, seconds: 1));
      expect([service.phase, service.cooldownUntil], [RecPhase.idle, null]);
      expect(await service.refresh(manual: true), RecRunResult.completed);
    });

    test('a failure is reported and the next run starts normally', () async {
      await syncInitially();
      int? lastRefreshAt = service.stats.lastRefreshAt;
      onRequest = (request) => throw DioException.connectionError(requestOptions: RequestOptions(), reason: 'offline');
      expect(await service.refresh(), RecRunResult.failed);
      expect(requests, hasLength(RecConstants.maxAttemptsPerRequest));
      expect([service.phase, service.lastErrorReason, service.isRunning], [RecPhase.error, RecStopReason.network, false]);
      expect(service.lastError, contains('offline'));
      await service.reloadState();
      expect(service.phase, RecPhase.error);
      expect(await kv(RecKvKeys.lastRefreshAt), lastRefreshAt);

      onRequest = (_) {};
      expect(await service.refresh(), RecRunResult.completed);
      expect([service.phase, service.lastError, service.lastErrorReason], [RecPhase.idle, null, null]);
    });

    test('a failed training leaves the old model in use', () async {
      await syncInitially();
      siteUploads = [20011];
      await dao.setKvInt(RecKvKeys.favChanges, 20);
      trainer = (_) => throw StateError('out of memory');
      expect(await service.refresh(), RecRunResult.failed);
      expect([service.phase, service.lastError], [RecPhase.error, contains('out of memory')]);
      expect((await dao.getCandidate(20011))!.scoredModel, 1);
      expect(await kv(RecKvKeys.favChanges), 20);
    });

    test('without a login nothing runs', () async {
      member = null;
      expect(await service.startInitialSync(), RecRunResult.notLoggedIn);
      expect(await service.refresh(manual: true), RecRunResult.notLoggedIn);
      expect(requests, isEmpty);
      expect(await service.buildRanking(), isEmpty);
    });

    test('update() without ids does not start a refresh', () async {
      await syncInitially();
      int notified = 0;
      service.addListener(() => notified++);
      service.update();
      expect([notified, service.isRunning, requests], [1, false, isEmpty]);
    });

    test('a full resync finds favorites removed elsewhere', () async {
      await syncInitially();
      siteFavorites.removeAt(30);
      await service.refresh();
      expect(service.stats.favorites, 40);
      expect(await service.fullResyncFavorites(), RecRunResult.completed);
      expect(service.stats.favorites, 39);
    });
  });

  group('old works', () {
    /// Of the newest uploads, best first: two artists, one of them again, an anthology, a group
    void addCreators() {
      siteUploads = List.generate(12, (i) => 20012 - i);
      creators = {
        20011: ['artist:a', 'artist:b', 'group:x'],
        20009: ['artist:b'],
        20007: ['artist:x', 'artist:y', 'artist:z'],
        20005: ['group:g'],
      };
      siteWorks = {
        'artist:a': [30001, 30003],
        'artist:b': [30005],
        'group:g': [30007],
      };
      recommendSetting.creatorBacklog.value = true;
    }

    List<String> creatorRequests() => requests.where((request) => request.contains('"')).toList();

    test('are looked for after the scoring, and are in the list of the same refresh', () async {
      addCreators();
      List<RecPhase> phases = [];
      service.addListenerId(RecommendService.statusId, () => phases.isEmpty || phases.last != service.phase ? phases.add(service.phase) : null);
      expect(await service.startInitialSync(), RecRunResult.completed);

      expect(requests, [
        'favorites', 'favorites', r'feed language:chinese$', 'gdata', 'gdata', 'gdata', //
        r'feed language:chinese$ artist:"a$"', r'feed language:chinese$ artist:"b$"', 'gdata',
      ]);
      expect(phases.where((phase) => phase != RecPhase.idle), [
        RecPhase.syncingFavorites, RecPhase.crawlingFeed, RecPhase.fetchingMetadata, RecPhase.training, RecPhase.scoring, //
        RecPhase.crawlingFeed, RecPhase.fetchingMetadata, RecPhase.scoring,
      ]);
      for (int gid in siteWorks['artist:a']!) {
        RecCandidate candidate = (await dao.getCandidate(gid))!;
        expect([candidate.source, candidate.score, candidate.scoredModel], ['creator:artist:a', isNotNull, 1]);
      }
      List<RecRankedGallery> ranking = await service.buildRanking();
      expect(ranking.where((row) => row.isOld).map((row) => row.gallery.gid), unorderedEquals([30001, 30003, 30005]));
      expect(service.stats.missingMetadata, 0);

      /// Then those that come next, until all were crawled
      requests.clear();
      await service.refresh();
      expect(requests, ['favorites', r'feed language:chinese$', r'feed language:chinese$ group:"g$"', 'gdata']);
      expect((await dao.getCandidate(30007))!.score, isNotNull);
      requests.clear();
      phases.clear();
      await service.refresh();
      expect(requests, ['favorites', r'feed language:chinese$']);

      /// Nothing was found, so there is no second round of metadata and scores
      expect(phases.where((phase) => phase != RecPhase.idle), [
        RecPhase.syncingFavorites, RecPhase.crawlingFeed, RecPhase.fetchingMetadata, RecPhase.scoring, RecPhase.crawlingFeed, //
      ]);
    });

    test('are looked for in the order of the list, not of the gids', () async {
      addCreators();

      /// The newest upload, but it doesn't look like the favorites
      creators[20012] = ['artist:late'];
      expect(await service.startInitialSync(), RecRunResult.completed);
      expect(creatorRequests(), [r'feed language:chinese$ artist:"a$"', r'feed language:chinese$ artist:"b$"']);
    });

    test('are only those posted long before they were found, the others are new ones', () async {
      addCreators();
      siteWorks['artist:a'] = [30001, 29001];
      await syncInitially();
      Map<int, bool> isOld = {for (RecRankedGallery row in await service.buildRanking()) row.gallery.gid: row.isOld};
      expect([isOld[30001], isOld[30005], isOld[29001]], [true, true, false]);

      await service.setOldWorkInterval(0);
      expect(await rankedGids(), allOf(contains(29001), isNot(contains(30001))));
    });

    test('are found again after a long pause', () async {
      addCreators();
      creators = {
        20011: ['artist:a'],
        20021: ['artist:a'],
      };
      await syncInitially();
      expect((await dao.getCandidate(30001))!.source, 'creator:artist:a');

      clock.now = clock.now.add(const Duration(days: 91));
      siteUploads = [20021];
      expect(await service.refresh(), RecRunResult.completed);
      expect(creatorRequests(), [r'feed language:chinese$ artist:"a$"']);
      for (int gid in siteWorks['artist:a']!) {
        expect((await dao.getCandidate(gid))?.score, isNotNull, reason: '$gid');
      }
      expect(await rankedGids(), unorderedEquals([20021, 30001, 30003]));
    });

    test('are not looked for by the creators of expired candidates', () async {
      siteUploads = [20011];
      creators = {
        20011: ['artist:c'],
        20021: ['artist:a'],
      };
      await syncInitially();
      expect(await rankedGids(), [20011]);

      clock.now = clock.now.add(const Duration(days: 40));
      siteUploads = [20021];
      recommendSetting.creatorBacklog.value = true;
      expect(await service.refresh(), RecRunResult.completed);
      expect(creatorRequests(), [r'feed language:chinese$ artist:"a$"']);
      expect(await dao.getCandidate(20011), isNull);
    });

    test('are not needed for the pruning: it happens even if the site refuses the search for them', () async {
      await syncInitially();
      clock.now = clock.now.add(const Duration(days: 31));
      siteUploads = [20021];
      creators[20021] = ['artist:a'];
      recommendSetting.creatorBacklog.value = true;
      onRequest = (request) => request.contains('"') ? throw EHSiteException(type: EHSiteExceptionType.banned, message: 'banned') : null;
      expect(await service.refresh(), RecRunResult.coolingDown);
      expect(creatorRequests(), hasLength(1));
      expect(await dao.getCandidate(20006), isNull);
      expect(await rankedGids(), [20021]);
    });

    test('are not looked for if switched off or without a model', () async {
      addCreators();
      recommendSetting.oldWorkInterval.value = 0;
      expect(await service.startInitialSync(), RecRunResult.completed);
      recommendSetting.oldWorkInterval.value = 10;
      recommendSetting.creatorBacklog.value = false;
      expect(await service.refresh(), RecRunResult.completed);
      expect([creatorRequests(), await dao.getKv(RecKvKeys.creatorCrawled)], [isEmpty, null]);

      recommendSetting.creatorBacklog.value = true;
      expect(await service.refresh(), RecRunResult.completed);
      expect(creatorRequests(), hasLength(2));

      await service.resetAll();
      requests.clear();
      siteFavorites = siteFavorites.take(29).toList();
      expect(await service.startInitialSync(), RecRunResult.completed);
      expect([service.modelMeta, creatorRequests()], [null, isEmpty]);
    });

    test('are looked for and scored with the previous model if the training fails', () async {
      await syncInitially();
      addCreators();
      await dao.setKvInt(RecKvKeys.favChanges, 20);
      trainer = (_) => throw StateError('out of memory');
      expect(await service.refresh(), RecRunResult.failed);
      expect(service.lastError, contains('out of memory'));
      expect((await dao.getCandidate(30001))!.scoredModel, 1);
    });

    test('are not looked for in a feed that was replaced meanwhile', () async {
      addCreators();
      bool changed = false;
      onRequest = (request) async {
        if (request == 'gdata' && !changed) {
          changed = true;

          /// Stays when the feed changes, so there is a creator to look for
          await service.markOpened(20005);
          await service.changeFeed(SearchConfig(keyword: 'other'));
        }
      };
      expect(await service.startInitialSync(), RecRunResult.completed);
      expect(requests.where((request) => request.startsWith('feed')), [
        r'feed language:chinese$', 'feed other', r'feed other artist:"a$"', r'feed other artist:"b$"', //
      ]);
    });

    test('a cancellation ends the run before they are looked for, or before their metadata', () async {
      addCreators();
      onRequest = (request) => request.contains('"b') ? service.cancel() : null;
      expect(await service.startInitialSync(), RecRunResult.cancelled);
      expect(requests.last, r'feed language:chinese$ artist:"b$"');

      await service.resetAll();
      onRequest = (_) {};
      requests.clear();
      service.addListenerId(RecommendService.rankingId, () => service.phase == RecPhase.scoring ? service.cancel() : null);
      expect(await service.startInitialSync(), RecRunResult.cancelled);
      expect([creatorRequests(), await dao.loadModel()], [isEmpty, isNotNull]);
    });

    test('a switch of the account before they are looked for ends the run', () async {
      addCreators();
      service.addListenerId(RecommendService.rankingId, () => service.phase == RecPhase.scoring ? member = 2 : null);
      expect(await service.startInitialSync().timeout(const Duration(seconds: 30)), RecRunResult.cancelled);
      expect(creatorRequests(), isEmpty);
      await service.reloadState();
      expect([await dao.countFavorites(), await kv(RecKvKeys.memberId)], [0, 2]);
    });

    test('are looked for by the creators of the 50 best new galleries', () {
      RecRankedGallery row(int gid, List<String> tags, {bool isOld = false}) =>
          (gallery: buildRecGallery(gid, tags: tags), score: 0, display: 0, isOld: isOld);

      expect(RecommendService.creatorsToCrawl([]), isEmpty);
      expect(
        RecommendService.creatorsToCrawl([
          row(1, ['artist:old'], isOld: true),
          row(2, ['female:x', 'artist:b', 'group:g']),
          row(3, ['artist:a', 'artist:b']),
          row(4, ['artist:x', 'artist:y', 'artist:z']),
          row(5, ['group:h']),
          row(6, []),
        ]),
        ['artist:b', 'artist:a', 'group:h'],
      );
      expect(
        RecommendService.creatorsToCrawl([
          for (int i = 0; i < 100; i++) row(i, ['artist:$i'], isOld: i.isOdd),
          for (int i = 100; i < 200; i++) row(i, ['artist:$i']),
        ]),
        ['artist:0', for (int i = 2; i < 100; i += 2) 'artist:$i'],
      );
    });

    group('in the list', () {
      setUp(() async {
        siteUploads = List.generate(150, (i) => 20150 - i);
        creators = {
          20149: ['artist:a'],
          20147: ['artist:b'],
        };
        siteWorks = {
          'artist:a': List.generate(9, (i) => 30009 - i),
          'artist:b': List.generate(9, (i) => 30109 - i),
        };
        recommendSetting.creatorBacklog.value = true;
        await syncInitially();
      });

      Map<int, int> oldPlaces(List<RecRankedGallery> ranking) => {
            for (int i = 0; i < ranking.length; i++)
              if (ranking[i].isOld) ranking[i].gallery.gid: i,
          };

      void expectSpaced(Iterable<int> places, int distance) {
        List<int> sorted = places.toList()..sort();
        for (int i = 1; i < sorted.length; i++) {
          expect(sorted[i] - sorted[i - 1], greaterThanOrEqualTo(distance), reason: '$sorted');
        }
      }

      test('come one in ten places, three of each creator', () async {
        List<RecRankedGallery> ranking = await service.buildRanking();
        Map<int, int> places = oldPlaces(ranking);
        expect(ranking, hasLength(150 + 6));
        expect(ranking.map((row) => row.gallery.gid).toSet(), hasLength(150 + 6));

        /// The best ones, which are those that look like the favorites
        expect(places.keys, unorderedEquals([30009, 30007, 30005, 30109, 30107, 30105]));
        expectSpaced(places.values, 10);
        expectSpaced([for (int gid in places.keys) if (gid < 30100) places[gid]!], RecConstants.oldWorkCreatorGap);
        expect({for (int gid in places.keys) (await dao.getCandidate(gid))!.source}, {'creator:artist:a', 'creator:artist:b'});
      });

      test('blocked ones take no place', () async {
        localBlockRuleService = _BlockSomeService()..blocked.addAll([30009, 30007]);
        expect(oldPlaces(await service.buildRanking()).keys, unorderedEquals([30005, 30003, 30001, 30109, 30107, 30105]));
      });

      test('follow the setting, which the page is told', () async {
        List<int> before = await rankedGids();
        int resets = 0;
        service.addListenerId(RecommendService.resetId, () => resets++);

        await service.setOldWorkInterval(5);
        expect([resets, recommendSetting.oldWorkInterval.value], [1, 5]);
        List<RecRankedGallery> ranking = await service.buildRanking();
        expect(ranking.map((row) => row.gallery.gid), isNot(before));
        expect(ranking.map((row) => row.gallery.gid), unorderedEquals(before));
        expectSpaced(oldPlaces(ranking).values, 5);

        await service.setOldWorkInterval(0);
        expect(resets, 2);
        expect(oldPlaces(await service.buildRanking()), isEmpty);
        expect(await rankedGids(), hasLength(150));

        await service.setOldWorkInterval(10);
        expect(await rankedGids(), before);
        expect(requests, isEmpty);
      });
    });
  });

  group('training', () {
    test('happens again after 20 changes, whether added or removed', () async {
      await syncInitially();
      expect(await kv(RecKvKeys.favChanges), 0);

      for (int gid = 10040; gid > 10030; gid--) {
        siteFavorites.remove(gid);
        await service.onFavoriteChanged(gid, 'token$gid', favIndex: null);
      }
      for (int gid = 10050; gid < 10059; gid++) {
        siteFavorites.insert(0, gid);
        await service.onFavoriteChanged(gid, 'token$gid', favIndex: 0);
      }
      await service.refresh();
      expect(trainings, hasLength(1));

      siteFavorites.insert(0, 10060);
      await service.refresh();
      expect(trainings, hasLength(2));
      expect(trainings.last.favorites, hasLength(40));
      expect(await kv(RecKvKeys.favChanges), 0);

      await service.refresh();
      expect(trainings, hasLength(2));
    });

    test('changes made meanwhile count towards the next one', () async {
      await syncInitially();
      trainer = (input) async {
        await service.onFavoriteChanged(10040, 'token10040', favIndex: null);
        return trainModel(input);
      };
      await service.retrain();
      expect(await kv(RecKvKeys.favChanges), 1);
    });

    test('is not possible with fewer than 30 favorites', () async {
      siteFavorites = siteFavorites.take(29).toList();
      await syncInitially();
      expect([trainings, service.modelMeta], [isEmpty, null]);
      expect(await service.retrain(), RecRunResult.notEnoughFavorites);
      expect(await service.buildRanking(), isEmpty);
    });

    test('rules', () {
      const int now = 100 * day;
      RecModelMeta meta({int trainedAt = now - day, int nPos = 100}) =>
          RecModelMeta(version: 1, trainedAt: trainedAt, nPos: nPos, nNeg: 1, nFeatures: 1, durationMs: 1);
      bool isDue(RecModelMeta? meta, {bool synced = true, int trainable = 100, int changes = 0}) => RecommendService.isTrainingDue(
          meta: meta, isInitialSyncDone: synced, trainable: trainable, favoriteChanges: changes, now: now);

      expect(isDue(null), isTrue);
      expect(isDue(null, synced: false), isFalse);
      expect(isDue(null, trainable: 29), isFalse);
      expect(isDue(meta()), isFalse);
      expect(isDue(meta(), changes: 19), isFalse);
      expect(isDue(meta(), changes: 20), isTrue);
      expect(isDue(meta(), changes: 20, trainable: 29), isFalse);
      expect(isDue(meta(), trainable: 120), isTrue);
      expect(isDue(meta(trainedAt: now - 7 * day)), isFalse);
      expect(isDue(meta(trainedAt: now - 7 * day - 1)), isTrue);
      expect(isDue(meta(trainedAt: now + 1)), isTrue);
    });
  });

  group('pruning', () {
    test('removes expired candidates after they were negatives', () async {
      await syncInitially();
      siteUploads = [20020];
      clock.now = clock.now.add(const Duration(days: 31));
      await service.refresh();

      expect(trainings.last.observedNegatives.map((item) => item.gid), contains(20006));
      expect(await dao.getCandidate(20006), isNull);
      expect(await rankedGids(), [20020]);
      expect(await dao.getGallery(10040), isNotNull);
    });

    test('rule', () {
      const int now = 100 * day;
      int before({int retentionDays = 30, int? trainedAt}) =>
          RecommendService.pruneBefore(now: now, retentionDays: retentionDays, trainedAt: trainedAt);

      expect(before(), 70 * day);
      expect(before(trainedAt: now), 70 * day);
      expect(before(retentionDays: 21, trainedAt: now - 7 * day), 79 * day);

      /// No training for 20 days
      expect(before(trainedAt: now - 20 * day), 66 * day);
    });
  });

  group('automatic refresh', () {
    test('never before the first full sync completed', () async {
      await service.autoRefreshIfDue();
      expect(requests, isEmpty);

      await dao.setKv(RecKvKeys.favFullCursor, '');
      await dao.setKvInt(RecKvKeys.favFullSeq, 0);
      await service.autoRefreshIfDue();
      expect(requests, isEmpty);
    });

    test('only 6 hours after the last refresh, if logged in and switched on', () async {
      await syncInitially();
      await service.autoRefreshIfDue();
      clock.now = clock.now.add(const Duration(hours: 6));
      await service.autoRefreshIfDue();
      expect(requests, isEmpty);

      clock.now = clock.now.add(const Duration(seconds: 1));
      member = null;
      await service.autoRefreshIfDue();
      member = 1;
      recommendSetting.autoRefresh.value = false;
      await service.autoRefreshIfDue();
      expect(requests, isEmpty);

      recommendSetting.autoRefresh.value = true;
      await service.autoRefreshIfDue();
      expect(requests, ['favorites', r'feed language:chinese$']);
      await service.autoRefreshIfDue();
      expect(requests, hasLength(2));
    });

    test('restarting the app again and again does not repeat a failing one', () async {
      await syncInitially();
      clock.now = clock.now.add(const Duration(days: 1));
      onRequest = (_) => throw const FormatException('changed page');
      for (int i = 0; i < 5; i++) {
        service = buildService();
        await service.autoRefreshIfDue();
      }
      expect(requests, hasLength(1));

      clock.now = clock.now.add(const Duration(minutes: 31));
      await service.autoRefreshIfDue();
      expect(requests, hasLength(2));
    });

    test('is started after the app start, which also restores the state', () async {
      await syncInitially();
      clock.now = clock.now.add(const Duration(days: 1));
      service = buildService();
      Completer<void> requested = Completer();
      onRequest = (request) => requested.isCompleted ? null : requested.complete();

      await service.doAfterBeanReady();
      expect([service.stats.favorites, service.modelMeta!.version], [40, 1]);
      await requested.future;
      await service.refresh();
    });
  });

  group('favorites changed on the details page', () {
    test('adding stores the favorite in front and takes the candidate out', () async {
      await syncInitially();
      await service.onFavoriteChanged(20005, 'token20005', favIndex: 3);

      RecFavorite favorite = (await dao.listFavorites(limit: 1)).single;
      expect([favorite.gid, favorite.token, favorite.favcat, favorite.favedAt], [20005, 'token20005', 3, clock.seconds]);
      expect((await dao.getCandidate(20005))!.state, RecCandidateState.favorited);
      expect(await rankedGids(), isNot(contains(20005)));
      expect(await kv(RecKvKeys.favChanges), 1);
      expect(service.stats.favorites, 41);
    });

    test('moving to another folder keeps time and position', () async {
      await syncInitially();
      RecFavorite before = (await dao.getFavorite(10030))!;
      clock.now = clock.now.add(const Duration(days: 1));
      await service.onFavoriteChanged(10030, 'token10030', favIndex: 7);

      RecFavorite after = (await dao.getFavorite(10030))!;
      expect([after.favcat, after.favedAt, after.seq], [7, before.favedAt, before.seq]);
      expect(await kv(RecKvKeys.favChanges), 0);
    });

    test('removing deletes the favorite and brings the candidate back', () async {
      await syncInitially();
      await service.onFavoriteChanged(20005, 'token20005', favIndex: 3);
      await service.onFavoriteChanged(20005, 'token20005', favIndex: null);
      expect(await dao.getFavorite(20005), isNull);
      expect((await dao.getCandidate(20005))!.state, RecCandidateState.opened);
      expect(await rankedGids(), contains(20005));
      expect(await kv(RecKvKeys.favChanges), 2);

      /// Wasn't one
      await service.onFavoriteChanged(20003, 'token20003', favIndex: null);
      expect(await kv(RecKvKeys.favChanges), 2);
      expect((await dao.getCandidate(20003))!.state, RecCandidateState.fresh);
    });
  });

  test('no hook throws when the database is broken', () async {
    await syncInitially();
    await dao.db.customStatement('DROP TABLE rec_favorite');
    await dao.db.customStatement('DROP TABLE rec_candidate');
    await dao.db.customStatement('DROP TABLE rec_hh');
    await service.onFavoriteChanged(1, 't', favIndex: 0);
    await service.recordHHDownload(1, 'org');
    await service.markOpened(1);
    expect(await service.hhDownloadedAt(1), isNull);
    expect(await service.dismiss(1), isFalse);
    expect(await service.refresh(manual: true), RecRunResult.failed);
    expect([service.isRunning, service.phase], [false, RecPhase.error]);
  });

  test('H@H downloads', () async {
    expect(await service.hhDownloadedAt(5), isNull);
    await service.recordHHDownload(5, 'org');
    expect(await service.hhDownloadedAt(5), clock.now.toLocal());
    expect((await dao.getHHDownload(5))!.resolution, 'org');
  });

  group('cards', () {
    test('dismissed ones disappear for good, opened ones stay', () async {
      await syncInitially();
      await service.markOpened(20003);
      expect((await dao.getCandidate(20003))!.state, RecCandidateState.opened);
      expect(await service.dismiss(20003), isTrue);
      await service.markOpened(20003);
      expect(await rankedGids(), [20005, 20001, 20006, 20004, 20002]);
      await service.refresh();
      expect(await rankedGids(), hasLength(5));
      expect(service.stats.candidates, 5);
    });

    test('dismissing one that was favorited or pruned meanwhile is no failure', () async {
      await syncInitially();
      await service.onFavoriteChanged(20005, 'token20005', favIndex: 0);
      expect(await service.dismiss(20005), isTrue);
      expect((await dao.getCandidate(20005))!.state, RecCandidateState.favorited);

      await dao.pruneCandidates(firstSeenBefore: clock.seconds + 1);
      expect(await dao.getCandidate(20003), isNull);
      expect(await service.dismiss(20003), isTrue);
    });

    test('blocked ones are left out', () async {
      await syncInitially();
      localBlockRuleService = _BlockSomeService()..blocked.addAll([20005, 20004]);
      expect(await rankedGids(), [20003, 20001, 20006, 20002]);
    });

    test('new uploads get a bonus', () async {
      await syncInitially();
      await dao.updateScores({20001: 1.0, 20003: 1.1}, modelVersion: 1);
      await dao.db.customStatement('UPDATE rec_gallery SET posted = ? WHERE gid = 20001', [clock.seconds]);
      await dao.db.customStatement('UPDATE rec_gallery SET posted = 0 WHERE gid = 20003');
      List<RecRankedGallery> ranking = await service.buildRanking();
      RecRankedGallery recent = ranking.firstWhere((row) => row.gallery.gid == 20001);
      expect([recent.score, recent.display], [1.0, closeTo(1.3, 1e-9)]);
      expect(ranking.indexOf(recent), lessThan(ranking.indexWhere((row) => row.gallery.gid == 20003)));
    });

    test('explain and top features', () async {
      expect(await service.explain(20005), isNull);
      expect((await service.topFeatures()).positive, isEmpty);
      await syncInitially();

      RecExplanation liked = (await service.explain(20005))!;
      expect(liked.positive.first.feature, 't:female:liked');
      expect(liked.score, (await dao.getCandidate(20005))!.score);
      expect((await service.explain(20006))!.negative.map((f) => f.feature), contains('t:female:other'));
      expect(await service.explain(99999), isNull);

      ({List<RecFeatureWeight> positive, List<RecFeatureWeight> negative}) top = await service.topFeatures(positive: 1, negative: 1);
      expect([top.positive.single.feature, top.negative.single.feature], ['t:female:liked', 't:female:other']);
    });
  });

  group('feed', () {
    Future<void> change(String keyword) => service.changeFeed(SearchConfig(keyword: keyword));

    test('is the saved one, always of the type gallery', () async {
      expect((await service.loadFeed()).keyword, r'language:chinese$');
      await service.changeFeed(SearchConfig(searchType: SearchType.favorite, keyword: 'a', includeCosplay: false));
      SearchConfig feed = await service.loadFeed();
      expect([feed.searchType, feed.keyword, feed.includeCosplay], [SearchType.gallery, 'a', false]);

      await localConfigService.write(configKey: ConfigEnum.searchConfig, subConfigKey: RecommendService.feedConfigKey, value: '{');
      expect((await service.loadFeed()).keyword, r'language:chinese$');
    });

    test('a change drops fresh candidates and the high-water mark', () async {
      await syncInitially();
      await service.markOpened(20003);

      await change(r'language:chinese$');
      expect(await rankedGids(), hasLength(6));

      await change('other');
      expect(await rankedGids(), [20003]);
      expect(await kv(RecKvKeys.feedHighWater), isNull);
      expect(requests, isEmpty);

      await service.refresh(manual: true);
      expect(requests, ['favorites', 'feed other', 'gdata']);
      expect(await rankedGids(), hasLength(6));
    });

    test('a change during a training is followed by a crawl of the new feed', () async {
      await syncInitially();
      late Future<RecRunResult> refresh;
      trainer = (input) async {
        await change('other');
        refresh = service.refresh(manual: true);
        return trainModel(input);
      };
      await service.retrain();
      expect(await refresh, RecRunResult.completed);
      expect(requests, ['favorites', 'feed other', 'gdata']);
      expect(await rankedGids(), hasLength(6));
    });

    test('a change during the crawl makes the run start over with the new feed', () async {
      await syncInitially();
      onRequest = (request) => request == r'feed language:chinese$' ? change('other') : null;
      expect(await service.refresh(), RecRunResult.completed);
      expect(requests, ['favorites', r'feed language:chinese$', 'favorites', 'feed other', 'gdata']);
      expect(await dao.getKv(RecKvKeys.feedSignature), contains('other'));
    });

    test('a change after the crawl as well', () async {
      await syncInitially();
      siteUploads.insert(0, 20030);
      bool changed = false;
      onRequest = (request) async {
        if (request == 'gdata' && !changed) {
          changed = true;
          await change('other');
        }
      };
      expect(await service.refresh(), RecRunResult.completed);
      expect(requests.where((request) => request.startsWith('feed')), [r'feed language:chinese$', 'feed other']);
    });

    test('a cancelled run does not start over', () async {
      await syncInitially();
      onRequest = (request) async {
        if (request.startsWith('feed')) {
          await change('other');
          service.cancel();
        }
      };
      expect(await service.refresh(), RecRunResult.cancelled);
      expect(requests, ['favorites', r'feed language:chinese$']);
    });
  });

  group('reset and account', () {
    test('what a page shows is obsolete after a reset, a new feed or another account, but not after a refresh', () async {
      int resets = 0;
      service.addListenerId(RecommendService.resetId, () => resets++);
      await syncInitially();
      await service.refresh();
      await service.onFavoriteChanged(20001, 'token20001', favIndex: 0);
      expect(resets, 0);

      expect(await service.changeFeed(RecommendService.defaultFeed()), isFalse);
      expect(resets, 0);
      expect(await service.changeFeed(SearchConfig(keyword: 'language:japanese')), isTrue);
      expect(resets, 1);
      await service.resetAll();
      expect(resets, 2);
      member = 2;
      await service.onAccountChanged();
      expect(resets, 3);
    });

    test('resetAll deletes everything but the cooldown and needs a new initial sync', () async {
      await syncInitially();
      await service.recordHHDownload(5, 'org');
      await dao.setKvInt(RecKvKeys.cooldownUntil, clock.seconds + 100);
      await service.resetAll();

      expect([service.stats.favorites, service.stats.candidates, service.modelMeta], [0, 0, null]);
      expect(service.stats.isInitialSyncDone, isFalse);
      expect([await service.hhDownloadedAt(5), await dao.loadModel(), await service.explain(20005)], [null, null, null]);
      expect([service.phase, service.cooldownUntil], [RecPhase.coolingDown, clock.seconds + 100]);
      expect(await kv(RecKvKeys.memberId), 1);

      clock.now = clock.now.add(const Duration(seconds: 101));
      expect(await service.refresh(manual: true), RecRunResult.needsInitialSync);
    });

    test('a reset while logged out does not cost the next sync of the same account', () async {
      await syncInitially();
      member = null;
      await service.onAccountChanged();
      await service.resetAll();
      expect(await kv(RecKvKeys.memberId), isNull);

      member = 1;
      await service.onAccountChanged();
      expect(await kv(RecKvKeys.memberId), 1);
      await syncInitially();
      service = buildService();
      await service.reloadState();
      expect([service.stats.favorites, service.modelMeta?.version], [40, 1]);
    });

    test('resetAll waits for the run it cancels', () async {
      late Future<void> reset;
      onRequest = (request) {
        if (request == 'gdata') {
          reset = service.resetAll();
        }
      };
      expect(await service.startInitialSync(), RecRunResult.cancelled);
      await reset;
      expect(await dao.countFavorites(), 0);
      expect(await dao.countCandidates(), 0);
      expect(await dao.getGallery(10040), isNull);
      expect(service.isRunning, isFalse);
    });

    test('another account finds nothing of the previous one', () async {
      await syncInitially();
      await service.recordHHDownload(5, 'org');
      member = 2;
      await service.onAccountChanged();

      expect([service.stats.favorites, service.modelMeta], [0, null]);
      expect(await kv(RecKvKeys.memberId), 2);
      expect([await service.buildRanking(), await service.hhDownloadedAt(5), await service.explain(20005)], [isEmpty, null, null]);
      await service.autoRefreshIfDue();
      expect(requests, isEmpty);
    });

    test('also if the switch happened while the app was not running, whatever is called first', () async {
      await syncInitially();
      member = 2;
      service = buildService();
      await service.onFavoriteChanged(7, 'token7', favIndex: 0);
      expect((await dao.listFavorites(limit: 10)).map((favorite) => favorite.gid), [7]);
    });

    test('the same account keeps its data over a logout', () async {
      await syncInitially();
      member = null;
      await service.onAccountChanged();
      expect(service.stats.favorites, 0);
      expect(await service.buildRanking(), isEmpty);
      await service.onFavoriteChanged(7, 'token7', favIndex: 0);

      member = 1;
      await service.onAccountChanged();
      expect(service.stats.favorites, 40);
      expect(await service.buildRanking(), hasLength(6));
    });

    test('a switch during a run ends it before the data is wiped', () async {
      late Future<void> accountSwitch;
      onRequest = (request) {
        if (request == 'gdata') {
          member = 2;
          accountSwitch = service.onAccountChanged();
        }
      };
      expect(await service.startInitialSync(), RecRunResult.cancelled);
      await accountSwitch;
      expect(requests.where((request) => request == 'gdata'), hasLength(1));
      expect([await dao.countFavorites(), await dao.getGallery(20006), await kv(RecKvKeys.memberId)], [0, null, 2]);
      expect(service.phase, RecPhase.idle);
    });

    test('login and logout are noticed', () async {
      addTearDown(() {
        userSetting = UserSetting();
        Get.reset();
      });
      await syncInitially();
      userSetting = UserSetting();
      await service.doInitBean();
      expect(Get.find<RecommendService>(), same(service));

      Completer<void> wiped = Completer();
      service.addListenerId(RecommendService.rankingId, () => wiped.isCompleted ? null : wiped.complete());
      member = 2;
      userSetting.ipbMemberId.value = 2;
      await wiped.future;
      expect(await dao.countFavorites(), 0);
    });

    test('a logout during the training discards the model', () async {
      trainer = (input) async {
        member = null;
        return trainModel(input);
      };
      expect(await service.startInitialSync(), RecRunResult.cancelled);
      expect(await dao.loadModel(), isNull);
    });
  });

  test('both beans are registered and initialized after what they need', () {
    List<JHLifeCircleBean> beans = topologicalSort(lifeCircleBeans);
    int index = beans.indexOf(recommendService);
    expect(index, isNonNegative);
    for (JHLifeCircleBean dependency in recommendService.initDependencies) {
      expect(beans.indexOf(dependency), inExclusiveRange(-1, index));
    }
  });

  test('settings survive a restart, values without an option are ignored', () async {
    recommendSetting = RecommendSetting(operatingSystem: 'android')..creatorBacklog.value = false;
    expect(jsonDecode(recommendSetting.toConfigString()), {
      'autoRefresh': true, 'retentionDays': 30, 'maxPagesPerRefresh': 8, 'creatorBacklog': false, 'oldWorkInterval': 10, //
      'useCovers': true, 'coversPerRefresh': 300, 'coverModel': null, 'coverBackend': 'cpu', 'coverThreads': 2, //
    });
    await recommendSetting.saveAutoRefresh(false);
    await recommendSetting.saveRetentionDays(60);
    await recommendSetting.saveMaxPagesPerRefresh(16);
    await recommendSetting.saveCreatorBacklog(true);
    await recommendSetting.saveOldWorkInterval(20);
    await recommendSetting.saveUseCovers(false);
    await recommendSetting.saveCoversPerRefresh(600);
    await recommendSetting.saveCoverModel('wd_vit_v3_224');
    await recommendSetting.saveCoverBackend(RecCoverBackend.nnapi);
    await recommendSetting.saveCoverThreads(4);

    RecommendSetting restored = RecommendSetting(operatingSystem: 'android');
    await restored.initBean();
    expect(restored.toConfigString(), recommendSetting.toConfigString());

    restored.applyBeanConfig('{"retentionDays": 1, "maxPagesPerRefresh": 1000, "coversPerRefresh": 7}');
    expect([restored.retentionDays.value, restored.maxPagesPerRefresh.value, restored.autoRefresh.value], [60, 16, false]);
    expect([restored.useCovers.value, restored.coversPerRefresh.value], [false, 600]);

    restored.applyBeanConfig('{"oldWorkInterval": 7}');
    expect(restored.oldWorkInterval.value, 20);
    restored.applyBeanConfig('{"oldWorkInterval": "5"}');
    expect(restored.oldWorkInterval.value, 20);
    restored.applyBeanConfig('{"oldWorkInterval": 0}');
    expect(restored.oldWorkInterval.value, 0);

    restored.applyBeanConfig('{"coverModel": 3, "coverBackend": "tpu", "coverThreads": 64}');
    expect([restored.coverModel.value, restored.coverBackend.value, restored.coverThreads.value], ['wd_vit_v3_224', RecCoverBackend.nnapi, 4]);
  });
}
