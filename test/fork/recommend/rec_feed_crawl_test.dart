import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/exception/eh_site_exception.dart';
import 'package:jhentai/src/fork/recommend/rec_constants.dart';
import 'package:jhentai/src/fork/recommend/rec_dao.dart';
import 'package:jhentai/src/fork/recommend/rec_feed_crawl.dart';
import 'package:jhentai/src/fork/recommend/rec_item.dart';
import 'package:jhentai/src/fork/recommend/rec_site_parsers.dart';
import 'package:jhentai/src/fork/recommend/rec_sync_common.dart';
import 'package:jhentai/src/model/search_config.dart';

import '../filter_test_util.dart';
import 'rec_test_util.dart';

void main() {
  setUpLog();

  const int pageSize = 3;

  late RecDao dao;
  late FakeClock clock;
  late RecFeedCrawl crawler;

  /// Newest first
  late List<int> site;
  late Set<int> siteFavorites;
  late Map<int, int> posted;
  late List<String?> cursors;
  late List<String?> keywords;
  late void Function(String? cursor) onRequest;

  SearchConfig feed([String keyword = r'language:chinese$']) => SearchConfig(keyword: keyword);

  setUp(() {
    dao = openMemoryDao();
    clock = FakeClock();
    site = List.generate(60, (i) => 1000 - i);
    siteFavorites = {};
    posted = {};
    cursors = [];
    keywords = [];
    onRequest = (_) {};
    crawler = RecFeedCrawl(
      dao: dao,
      gate: clock.gate(dao),
      fetchPage: (searchConfig, cursor) async {
        cursors.add(cursor);
        keywords.add(searchConfig.keyword);
        onRequest(cursor);
        int start = cursor == null ? 0 : site.indexOf(int.parse(cursor)) + 1;
        List<int> gids = site.skip(start).take(pageSize).toList();
        return FeedPage(
          rows: [
            for (int gid in gids)
              FeedPageRow(
                gallery: buildRecGallery(gid, fetchedAt: RecGallery.provisional, posted: posted[gid] ?? 0),
                isFavorite: siteFavorites.contains(gid),
              ),
          ],
          nextCursor: start + pageSize < site.length ? '${gids.last}' : null,
        );
      },
    );
  });
  tearDown(() => dao.close());

  Future<int?> highWater() => dao.getKvInt(RecKvKeys.feedHighWater);

  Future<List<int>> candidates() async => [
        for (int gid = 2000; gid > 0; gid--)
          if (await dao.getCandidate(gid) != null) gid
      ];

  group('feed', () {
    test('the first crawl reads 5 pages', () async {
      expect(await crawler.crawl(feed()), (pages: 5, newCandidates: 15));
      expect(cursors, [null, '998', '995', '992', '989']);
      expect(await highWater(), 1000);
      expect(await candidates(), site.take(15));

      RecCandidate candidate = (await dao.getCandidate(1000))!;
      expect([candidate.source, candidate.state], [RecCandidate.feedSource, RecCandidateState.fresh]);
      expect(candidate.firstSeen, DateTime.utc(2026, 12, 28, 12).millisecondsSinceEpoch ~/ 1000);
      expect(await dao.countMissingMetadata(now: clock.seconds), 15);
    });

    test('later crawls stop at the high-water mark', () async {
      await crawler.crawl(feed());
      cursors.clear();
      expect(await crawler.crawl(feed()), (pages: 1, newCandidates: 0));

      site = [1004, 1003, 1002, 1001, ...site];
      cursors.clear();
      expect(await crawler.crawl(feed()), (pages: 2, newCandidates: 4));
      expect(cursors, [null, '1002']);
      expect(await highWater(), 1004);
    });

    test('the page limit holds, the gap is skipped', () async {
      await crawler.crawl(feed());
      site = [for (int gid = 1100; gid > 1000; gid--) gid, ...site];
      cursors.clear();
      expect(await crawler.crawl(feed(), maxPages: 4), (pages: 4, newCandidates: 12));
      expect(await highWater(), 1100);

      cursors.clear();
      expect((await crawler.crawl(feed(), maxPages: 4)).pages, 1);
    });

    test('no setting allows more than 16 pages', () async {
      await dao.setKvInt(RecKvKeys.feedHighWater, 1);
      await dao.setKv(RecKvKeys.feedSignature, RecFeedCrawl.signatureOf(feed()));
      expect((await crawler.crawl(feed(), maxPages: 1000)).pages, RecConstants.maxFeedPagesPerRefresh);
    });

    test('ends with the list', () async {
      site = [5, 4];
      expect(await crawler.crawl(feed()), (pages: 1, newCandidates: 2));
      site = [];
      expect(await crawler.crawl(feed()), (pages: 1, newCandidates: 0));
      expect(await highWater(), 5);
    });

    test('favorites are skipped, whether we or the site know them', () async {
      await dao.upsertFavorites([const RecFavorite(gid: 1000, token: 't', seq: 0)]);
      siteFavorites = {999};
      expect((await crawler.crawl(feed(), maxPages: 1)).newCandidates, 1);
      expect(await candidates(), [998]);
    });

    test('an interrupted crawl keeps its candidates and is repeated', () async {
      onRequest = (cursor) => cursor == '995' ? throw DioException.connectionError(requestOptions: RequestOptions(), reason: '') : null;
      await expectLater(crawler.crawl(feed()), throwsStop(RecStopReason.network));
      expect(cursors, [null, '998', '995', '995', '995']);
      expect(await highWater(), isNull);
      expect(await candidates(), hasLength(6));

      onRequest = (_) {};
      expect(await crawler.crawl(feed()), (pages: 5, newCandidates: 9));
      expect(await highWater(), 1000);
    });

    test('pruned candidates stay away, but a late published gallery with an old gid is found', () async {
      await crawler.crawl(feed());
      await dao.pruneCandidates(firstSeenBefore: clock.seconds + 1);
      expect(await candidates(), isEmpty);

      posted[500] = clock.seconds - RecConstants.secondsPerDay;
      site = [1001, 500, 1000, 999];
      expect(await crawler.crawl(feed()), (pages: 1, newCandidates: 2));
      expect(await candidates(), [1001, 500]);
    });

    test('an old gid in the middle of a page does not end the crawl', () async {
      await crawler.crawl(feed());
      site = [1006, 500, 1005, 1004, 1003, 1002, 1000];
      cursors.clear();
      expect((await crawler.crawl(feed())).newCandidates, 5);
      expect(cursors, [null, '1005', '1002']);
    });
  });

  group('feed change', () {
    test('drops the high-water mark and fresh candidates only', () async {
      await crawler.crawl(feed(), maxPages: 1);
      await dao.setCandidateState(1000, RecCandidateState.dismissed);
      await dao.setKvJson(RecKvKeys.creatorCrawled, {'artist:a': clock.seconds});

      await crawler.switchFeed(feed());
      expect(await candidates(), [1000, 999, 998]);

      await crawler.switchFeed(feed('other'));
      expect(await candidates(), [1000]);
      expect(await highWater(), isNull);
      expect(await dao.getKv(RecKvKeys.creatorCrawled), isNull);
    });

    test('is noticed by the crawl itself', () async {
      await crawler.crawl(feed());
      cursors.clear();
      expect((await crawler.crawl(SearchConfig(keyword: r'language:chinese$', includeMisc: false))).pages, 5);
    });

    test('during a crawl stops it without storing results of the old feed', () async {
      Future<void>? change;
      onRequest = (cursor) => cursor == '998' ? change = crawler.switchFeed(feed('other')) : null;
      await expectLater(crawler.crawl(feed()), throwsStop(RecStopReason.cancelled));
      await change;
      expect(await candidates(), isEmpty);
      expect(await highWater(), isNull);
    });
  });

  group('creators', () {
    const List<String> wanted = ['group:g', 'artist:c', 'artist:a b'];

    Future<Map<String, dynamic>?> crawled() => dao.getKvJson(RecKvKeys.creatorCrawled);

    test('picks the first ones that were not crawled for 90 days', () {
      const int now = 1000 * RecConstants.secondsPerDay;
      List<String> pick(Map<String, dynamic> crawled, [int limit = 2]) => RecFeedCrawl.pickCreators(wanted, crawled, now: now, limit: limit);

      expect(pick({}, 10), wanted);
      expect(pick({}), ['group:g', 'artist:c']);
      expect(pick({}, 0), isEmpty);
      expect(RecFeedCrawl.pickCreators([], {'artist:c': 5}, now: now, limit: 2), isEmpty);

      /// When they were crawled doesn't matter as long as they are due
      expect(pick({'group:g': 5, 'artist:c': 4}, 10), wanted);
      const int limit = now - 90 * RecConstants.secondsPerDay;
      expect(pick({'group:g': limit + 1, 'artist:c': limit}), ['artist:c', 'artist:a b']);
      expect(pick({'group:g': now, 'artist:c': now, 'artist:a b': now}), isEmpty);

      /// Written with a wrong clock, or damaged
      expect(pick({'group:g': now + 1, 'artist:c': 'damaged', 'artist:a b': null}, 10), wanted);
    });

    test('reads one page each, then those that come next', () async {
      expect(await crawler.crawlCreators(feed(), wanted: wanted), (pages: 2, newCandidates: 3));
      expect(cursors, [null, null]);
      expect(keywords, [r'language:chinese$ group:"g$"', r'language:chinese$ artist:"c$"']);
      expect((await dao.getCandidate(1000))!.source, 'creator:group:g');
      expect(await highWater(), isNull);

      keywords.clear();
      expect((await crawler.crawlCreators(feed(), wanted: wanted)).pages, 1);
      expect(keywords, [r'language:chinese$ artist:"a b$"']);
      expect((await crawler.crawlCreators(feed(), wanted: wanted)).pages, 0);
      expect(await crawler.crawlCreators(feed(), wanted: []), (pages: 0, newCandidates: 0));

      keywords.clear();
      clock.now = clock.now.add(const Duration(days: 90));
      expect((await crawler.crawlCreators(feed(), wanted: wanted)).pages, 2);
      expect(keywords, [r'language:chinese$ group:"g$"', r'language:chinese$ artist:"c$"']);
    });

    test('only remembers those that are not due', () async {
      await dao.setKv(RecKvKeys.feedSignature, RecFeedCrawl.signatureOf(feed()));
      await dao.setKvJson(RecKvKeys.creatorCrawled, {
        'artist:recent': clock.seconds - 89 * RecConstants.secondsPerDay,
        'artist:long ago': clock.seconds - 91 * RecConstants.secondsPerDay,
        'artist:future': clock.seconds + 1000,
        'artist:damaged': 'x',
        'artist:nested': [1],
      });
      await crawler.crawlCreators(feed(), wanted: ['artist:c']);
      expect(await crawled(), {'artist:recent': clock.seconds - 89 * RecConstants.secondsPerDay, 'artist:c': clock.seconds});
    });

    test('a creator whose page cannot be parsed does not block the others', () async {
      onRequest = (_) => throw const FormatException();
      expect(await crawler.crawlCreators(feed(), wanted: wanted), (pages: 2, newCandidates: 0));
      expect((await crawled())!.keys, ['group:g', 'artist:c']);
      onRequest = (_) {};
      keywords.clear();
      await crawler.crawlCreators(feed(), wanted: wanted);
      expect(keywords, [r'language:chinese$ artist:"a b$"']);
    });

    test('a ban stops the run and leaves the creator due', () async {
      onRequest = (_) => throw EHSiteException(type: EHSiteExceptionType.banned, message: '');
      await expectLater(crawler.crawlCreators(feed(), wanted: wanted), throwsStop(RecStopReason.coolingDown));
      expect(cursors, hasLength(1));
      expect(await crawled(), isNull);
    });
  });
}
