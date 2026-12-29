
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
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

/// The covers as a part of a refresh: 120 favorites with odd gids, 240 uploads, a small model instead of the real one
void main() {
  setUpLog();
  setUpWithoutDatabase();

  RecommendSetting originalSetting = recommendSetting;

  late RecDao dao;
  late FakeClock clock;
  late FakeCoverSource source;
  late FakeCoverEncoder encoder;
  late RecommendService service;
  late int? member;
  late List<String> feeds;
  late Future<TrainingOutput> Function(TrainingInput input) trainTags;

  RecGallery metadata(int gid) {
    return RecGallery(
      item: buildItem(gid, title: 'Title $gid', posted: 1000, tags: [gid < 20000 || gid % 3 == 0 ? 'artist:liked' : 'artist:other']),
      thumb: 'https://ehgt.org/$gid.webp',
      fetchedAt: 0,
    );
  }

  setUp(() {
    dao = openMemoryDao();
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
    service = RecommendService(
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
        for (int i = 1; i <= 60; i++) {'g': i, 'c': 'Doujinshi', 't': 'Background $i', 'p': 1, 'x': ['artist:other']},
      ]),
      train: (input) => trainTags(input),
      autoRefreshDelay: Duration.zero,
    );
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
