import 'dart:convert';
import 'dart:math' as math;

import 'package:jhentai/src/fork/recommend/rec_constants.dart';
import 'package:jhentai/src/fork/recommend/rec_dao.dart';
import 'package:jhentai/src/fork/recommend/rec_item.dart';
import 'package:jhentai/src/fork/recommend/rec_request_gate.dart';
import 'package:jhentai/src/fork/recommend/rec_site_parsers.dart';
import 'package:jhentai/src/fork/recommend/rec_sync_common.dart';
import 'package:jhentai/src/model/search_config.dart';
import 'package:jhentai/src/service/log.dart';

/// [cursor] is null for the first page
typedef FeedPageFetcher = Future<FeedPage> Function(SearchConfig searchConfig, String? cursor);

typedef FeedCrawlResult = ({int pages, int newCandidates});

/// Collects new galleries of the feed, a saved search, as candidates
class RecFeedCrawl {
  final RecDao dao;
  final RecRequestGate gate;
  final FeedPageFetcher fetchPage;

  RecFeedCrawl({required this.dao, required this.gate, required this.fetchPage});

  /// Identifies what a feed asks the site for
  static String signatureOf(SearchConfig feed) => jsonEncode({'searchType': feed.searchType.name, ...feed.toQueryParameters()});

  /// Forgets what belongs to another feed: the high-water mark, the fresh candidates and which creators were crawled. Both crawls do this by
  /// themselves, call it when the user edits the feed to update the list at once. A crawl of the old feed that is still running then stops.
  Future<void> switchFeed(SearchConfig feed) {
    String signature = signatureOf(feed);
    return dao.transaction(() async {
      String? previous = await dao.getKv(RecKvKeys.feedSignature);
      if (previous == signature) {
        return;
      }
      if (previous != null) {
        log.info('Recommender feed changed from $previous to $signature');
        await dao.deleteKv(RecKvKeys.feedHighWater);
        await dao.deleteKv(RecKvKeys.creatorCrawled);
        await dao.deleteCandidatesInState(RecCandidateState.fresh);
      }
      await dao.setKv(RecKvKeys.feedSignature, signature);
    });
  }

  /// Newest first, down to what the last completed crawl saw. The high-water mark only moves when the crawl completes, so an interrupted
  /// one is repeated. Throws a [RecSyncException] when the run has to stop.
  Future<FeedCrawlResult> crawl(
    SearchConfig feed, {
    int maxPages = RecConstants.defaultFeedPagesPerRefresh,
    RecProgressCallback? onProgress,
    RecCancelToken? cancelToken,
  }) async {
    await switchFeed(feed);
    String signature = signatureOf(feed);

    int? highWater = await dao.getKvInt(RecKvKeys.feedHighWater);
    int pageLimit = maxPages.clamp(1, RecConstants.maxFeedPagesPerRefresh);
    if (highWater == null) {
      pageLimit = math.min(pageLimit, RecConstants.firstFeedCrawlPages);
    }

    RecRequestBudget budget = RecRequestBudget(pageLimit * RecConstants.maxAttemptsPerRequest);
    int? newHighWater = highWater;
    int newCandidates = 0;
    int pages = 0;
    String? cursor;
    bool reachedEnd = false;
    onProgress?.call((done: 0, total: pageLimit));

    while (pages < pageLimit && !reachedEnd) {
      FeedPage page = await _fetch(feed, cursor, budget, cancelToken);
      pages++;

      int oldestNewUpload = gate.nowSeconds - RecConstants.feedLateUploadSeconds;
      newCandidates += await _store(
        signature,
        page.rows.where((row) => highWater == null || row.gallery.gid > highWater || row.gallery.item.posted > oldestNewUpload),
        source: RecCandidate.feedSource,
      );
      for (FeedPageRow row in page.rows) {
        newHighWater = math.max(newHighWater ?? 0, row.gallery.gid);
      }
      onProgress?.call((done: pages, total: pageLimit));

      /// The last row rather than any row: a late published gallery with an old gid must not end the crawl
      bool reachedKnown = highWater != null && page.rows.isNotEmpty && page.rows.last.gallery.gid <= highWater;
      reachedEnd = reachedKnown || page.nextCursor == null || page.nextCursor == cursor;
      cursor = page.nextCursor;
    }

    if (!reachedEnd && highWater != null) {
      log.info('Feed crawl stopped at the limit of $pageLimit pages, galleries between $cursor and $highWater are skipped');
    }
    if (newHighWater != null) {
      int value = newHighWater;
      await dao.transaction(() async {
        await _checkSignature(signature);
        await dao.setKvInt(RecKvKeys.feedHighWater, value);
      });
    }
    log.info('Feed crawl done: $pages pages, $newCandidates new candidates');
    return (pages: pages, newCandidates: newCandidates);
  }

  /// One page of the feed for each of the two favorite creators that weren't looked at for the longest time, to find their older works.
  /// [weights] are those of the model. Throws a [RecSyncException] when the run has to stop.
  Future<FeedCrawlResult> crawlCreators(
    SearchConfig feed, {
    required Map<String, double> weights,
    RecProgressCallback? onProgress,
    RecCancelToken? cancelToken,
  }) async {
    await switchFeed(feed);
    String signature = signatureOf(feed);

    List<String> creators = pickCreators(
      weights,
      await dao.getKvJson(RecKvKeys.creatorCrawled) ?? const {},
      now: gate.nowSeconds,
      limit: RecConstants.maxCreatorPagesPerRefresh,
    );
    RecRequestBudget budget = RecRequestBudget(creators.length * RecConstants.maxAttemptsPerRequest);
    int newCandidates = 0;
    int pages = 0;

    for (String creator in creators) {
      onProgress?.call((done: pages, total: creators.length));

      int separator = creator.indexOf(':');
      String term = '${creator.substring(0, separator)}:"${creator.substring(separator + 1)}\$"';
      List<FeedPageRow> rows;
      try {
        rows = (await _fetch(feed.copyWith(keyword: '${feed.keyword ?? ''} $term'.trim()), null, budget, cancelToken)).rows;
      } on RecSyncException catch (e) {
        if (e.reason != RecStopReason.unexpectedResponse) {
          rethrow;
        }

        /// Counts as crawled, otherwise this creator would be the first choice of every run
        log.warning('Skip creator $creator', e);
        rows = const [];
      }
      pages++;

      newCandidates += await _store(signature, rows, source: RecCandidate.creatorSource(creator), crawledCreator: creator);
    }

    onProgress?.call((done: pages, total: creators.length));
    log.info('Creator crawl done: $creators, $newCandidates new candidates');
    return (pages: pages, newCandidates: newCandidates);
  }

  /// The [limit] creators ('artist:name' or 'group:name') to crawl next: never crawled ones first, then the longest ago, then by weight.
  /// [crawled] maps creators to unix seconds.
  static List<String> pickCreators(Map<String, double> weights, Map<String, dynamic> crawled, {required int now, required int limit}) {
    List<MapEntry<String, double>> creators = [
      for (MapEntry<String, double> entry in weights.entries)
        if (entry.value > 0 && (entry.key.startsWith('t:artist:') || entry.key.startsWith('t:group:'))) MapEntry(entry.key.substring(2), entry.value),
    ]..sort((a, b) {
        int result = b.value.compareTo(a.value);
        return result != 0 ? result : a.key.compareTo(b.key);
      });

    /// A time in the future was written with a wrong clock
    int crawledAt(String creator) {
      dynamic time = crawled[creator];
      return time is int && time <= now ? time : 0;
    }

    List<String> pool = creators.take(RecConstants.creatorPoolSize).map((entry) => entry.key).toList();
    Map<String, int> rank = {for (int i = 0; i < pool.length; i++) pool[i]: i};
    return (pool.where((creator) => now - crawledAt(creator) >= RecConstants.creatorRecrawlSeconds).toList()
          ..sort((a, b) {
            int result = crawledAt(a).compareTo(crawledAt(b));
            return result != 0 ? result : rank[a]!.compareTo(rank[b]!);
          }))
        .take(limit)
        .toList();
  }

  Future<FeedPage> _fetch(SearchConfig searchConfig, String? cursor, RecRequestBudget budget, RecCancelToken? cancelToken) {
    return gate.run(RecRequestKind.listPage, () => fetchPage(searchConfig, cursor), budget: budget, cancelToken: cancelToken);
  }

  /// Returns the number of new candidates
  Future<int> _store(String signature, Iterable<FeedPageRow> rows, {required String source, String? crawledCreator}) {
    return dao.transaction(() async {
      await _checkSignature(signature);

      List<RecGallery> galleries = [
        for (FeedPageRow row in rows)
          if (!row.isFavorite) row.gallery,
      ];
      int count = await dao.insertCandidates(galleries, source: source, now: gate.nowSeconds);
      if (crawledCreator != null) {
        Map<String, dynamic> crawled = await dao.getKvJson(RecKvKeys.creatorCrawled) ?? {};
        await dao.setKvJson(RecKvKeys.creatorCrawled, {...crawled, crawledCreator: gate.nowSeconds});
      }
      return count;
    });
  }

  /// The feed may have been changed, or all data cleared, during the request
  Future<void> _checkSignature(String signature) async {
    if (await dao.getKv(RecKvKeys.feedSignature) != signature) {
      throw const RecSyncException(RecStopReason.cancelled, 'The feed was changed');
    }
  }
}
