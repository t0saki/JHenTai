import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/exception/eh_site_exception.dart';
import 'package:jhentai/src/fork/recommend/rec_constants.dart';
import 'package:jhentai/src/fork/recommend/rec_dao.dart';
import 'package:jhentai/src/fork/recommend/rec_favorite_sync.dart';
import 'package:jhentai/src/fork/recommend/rec_item.dart';
import 'package:jhentai/src/fork/recommend/rec_site_parsers.dart';
import 'package:jhentai/src/fork/recommend/rec_sync_common.dart';
import 'package:jhentai/src/model/gallery_page.dart';

import '../filter_test_util.dart';
import 'rec_test_util.dart';

void main() {
  setUpLog();

  const int pageSize = 3;

  late RecDao dao;
  late FakeClock clock;
  late RecFavoriteSync sync;

  /// Favorites of the account, newest first. A cursor is the gid after which a page starts, so pages don't shift.
  late List<int> site;
  late List<String?> requests;

  /// Called before each answer
  late void Function(String? cursor) onRequest;

  FavoritePageRow row(int gid) => (gid: gid, token: 'token$gid', favcat: 1, favedAt: gid);

  Future<FavoritePage> fetch(String? cursor) async {
    requests.add(cursor);
    onRequest(cursor);
    int start = cursor == null ? 0 : site.indexWhere((gid) => gid < int.parse(cursor));
    List<int> gids = start < 0 ? [] : site.skip(start).take(pageSize).toList();
    bool hasMore = start >= 0 && start + pageSize < site.length;
    return FavoritePage(rows: gids.map(row).toList(), nextCursor: hasMore ? '${gids.last}' : null);
  }

  setUp(() {
    dao = openMemoryDao();
    clock = FakeClock();
    requests = [];
    onRequest = (_) {};
    site = List.generate(10, (i) => 100 - i);
    sync = RecFavoriteSync(dao: dao, gate: clock.gate(dao), fetchPage: fetch, expectedTotal: () => site.length);
  });
  tearDown(() => dao.close());

  Future<List<int>> stored() async => (await dao.listFavorites(limit: 10000)).map((f) => f.gid).toList();

  Future<int?> changes() => dao.getKvInt(RecKvKeys.favChanges);

  void failAt(String cursor, Object error) => onRequest = (c) => c == cursor ? throw error : null;

  group('full sync', () {
    test('stores all pages in order and reports progress', () async {
      List<RecSyncProgress> progress = [];
      expect(await sync.isFullSyncDue(), isTrue);
      expect(await sync.sync(onProgress: progress.add), (isFull: true, completed: true, added: 10, removed: 0));

      expect(requests, [null, '98', '95', '92']);
      expect(await stored(), site);
      expect((await dao.getFavorite(100))!.favedAt, 100);
      expect(progress, [for (int done in [0, 3, 6, 9, 10]) (done: done, total: 10)]);
      expect(await dao.getKvInt(RecKvKeys.favFullDoneAt), clock.seconds);
      expect(await dao.getKv(RecKvKeys.favFullCursor), isNull);
      expect(await sync.isFullSyncDue(), isFalse);
      expect(await changes(), 10);
    });

    test('resumes at the failed page, also after a restart', () async {
      failAt('95', DioException.connectionError(requestOptions: RequestOptions(), reason: ''));
      await expectLater(sync.sync(), throwsStop(RecStopReason.network));
      expect(requests, [null, '98', '95', '95', '95']);
      expect(await stored(), site.take(6));
      expect(await dao.getKvInt(RecKvKeys.favFullDoneAt), isNull);

      requests.clear();
      onRequest = (_) {};
      sync = RecFavoriteSync(dao: dao, gate: clock.gate(dao), fetchPage: fetch);
      expect(await sync.sync(), (isFull: true, completed: true, added: 4, removed: 0));
      expect(requests, ['95', '92']);
      expect(await stored(), site);
      expect(await changes(), 10);
    });

    test('only a complete walk deletes favorites', () async {
      await sync.sync();
      site.removeWhere((gid) => gid == 100 || gid == 91);

      for (Object error in [const FormatException('parse'), DioException.connectionError(requestOptions: RequestOptions(), reason: '')]) {
        failAt('94', error);
        await expectLater(sync.sync(forceFull: true), throwsA(isA<RecSyncException>()));
        expect(await stored(), unorderedEquals(List.generate(10, (i) => 100 - i)));
      }

      onRequest = (_) {};
      requests.clear();
      expect(await sync.isFullSyncDue(), isTrue);
      expect(await sync.sync(), (isFull: true, completed: true, added: 0, removed: 2));
      expect(requests, ['94']);
      expect(await stored(), site);
      expect(await changes(), 12);
    });

    test('a parse failure stops without a retry and keeps the position', () async {
      failAt('98', const FormatException('unknown colour'));
      await expectLater(sync.sync(), throwsStop(RecStopReason.unexpectedResponse));
      expect(requests, [null, '98']);
      expect(await dao.getKv(RecKvKeys.favFullCursor), '98');
      expect(await dao.getKvInt(RecKvKeys.favFullSeq), 3);
    });

    test('a ban stops at once and blocks the next run', () async {
      failAt('98', EHSiteException(type: EHSiteExceptionType.banned, message: 'banned'));
      await expectLater(sync.sync(), throwsStop(RecStopReason.coolingDown));
      await expectLater(sync.sync(), throwsStop(RecStopReason.coolingDown));
      expect(requests, [null, '98']);

      clock.now = clock.now.add(const Duration(hours: 6));
      onRequest = (_) {};
      expect((await sync.sync()).completed, isTrue);
    });

    test('cancellation takes effect before the next request and keeps the finished page', () async {
      RecCancelToken token = RecCancelToken();
      onRequest = (cursor) => cursor == '98' ? token.cancel() : null;
      await expectLater(sync.sync(cancelToken: token), throwsStop(RecStopReason.cancelled));
      expect(requests, [null, '98']);
      expect(await dao.getKv(RecKvKeys.favFullCursor), '95');
    });

    test('a run has a request limit, the next one goes on', () async {
      site = List.generate(pageSize * RecConstants.maxFullFavoriteRequests + 1, (i) => 100000 - i);
      expect((await sync.sync()).completed, isFalse);
      expect(requests, hasLength(RecConstants.maxFullFavoriteRequests));
      expect(await sync.sync(), (isFull: true, completed: true, added: 1, removed: 0));
      expect(await dao.countFavorites(), site.length);
    });

    test('paging in circles is stopped', () async {
      sync = RecFavoriteSync(
        dao: dao,
        gate: clock.gate(dao),
        fetchPage: (cursor) async {
          requests.add(cursor);
          return FavoritePage(rows: [row(1)], nextCursor: cursor == 'a' ? 'b' : 'a');
        },
      );
      await expectLater(sync.sync(), throwsStop(RecStopReason.unexpectedResponse));
      expect(requests, [null, 'a', 'b']);
    });

    test('a list without any favorites deletes nothing', () async {
      await sync.sync();
      List<int> before = site;
      site = [];
      await expectLater(sync.sync(forceFull: true), throwsStop(RecStopReason.unexpectedResponse));
      expect(await stored(), before);
    });

    group('when the user changes the sort order', () {
      /// gids by favorited time, the published time follows the gid
      late List<int> byFavoritedTime;
      late FavoriteSortOrder? order;

      /// Like the site: a cursor is a position in the current order, whatever order it comes from
      Future<FavoritePage> fetchInOrder(String? cursor) async {
        requests.add(cursor);
        onRequest(cursor);
        List<int> gids = [...byFavoritedTime];
        if (order == FavoriteSortOrder.publishedTime) {
          gids.sort((a, b) => b.compareTo(a));
        }
        int start = cursor == null ? 0 : gids.indexOf(int.parse(cursor)) + 1;
        List<int> page = gids.skip(start).take(pageSize).toList();
        return FavoritePage(rows: page.map(row).toList(), nextCursor: start + pageSize < gids.length ? '${page.last}' : null, sortOrder: order);
      }

      /// Stops before the third page
      Future<void> syncPartly(RecFavoriteSync sync) async {
        RecCancelToken token = RecCancelToken();
        int count = 0;
        onRequest = (_) => ++count == 2 ? token.cancel() : null;
        await expectLater(sync.sync(forceFull: true, cancelToken: token), throwsStop(RecStopReason.cancelled));
        onRequest = (_) {};
        requests.clear();
      }

      setUp(() {
        order = FavoriteSortOrder.favoritedTime;
        byFavoritedTime = [50, 90, 20, 80, 40, 10, 70, 30, 60, 100];
        sync = RecFavoriteSync(dao: dao, gate: clock.gate(dao), fetchPage: fetchInOrder);
      });

      test('a resumed walk starts again and loses nothing', () async {
        await sync.sync();
        await syncPartly(sync);
        order = FavoriteSortOrder.publishedTime;
        expect(await sync.sync(), (isFull: true, completed: true, added: 0, removed: 0));
        expect(requests, ['10', null, '80', '50', '20']);
        expect(await stored(), [100, 90, 80, 70, 60, 50, 40, 30, 20, 10]);
        expect(await dao.getKv(RecKvKeys.favFullOrder), isNull);
      });

      test('the first walk as well, and removed favorites are still found', () async {
        await syncPartly(sync);
        order = FavoriteSortOrder.publishedTime;
        byFavoritedTime.remove(90);
        expect(await sync.sync(), (isFull: true, completed: true, added: 4, removed: 1));
        expect(await stored(), [100, 80, 70, 60, 50, 40, 30, 20, 10]);
      });

      test('an order that keeps changing ends the run, a stable one completes the next', () async {
        onRequest = (_) => order = requests.length.isOdd ? FavoriteSortOrder.favoritedTime : FavoriteSortOrder.publishedTime;
        await expectLater(sync.sync(), throwsStop(RecStopReason.unexpectedResponse));
        expect(requests.length, lessThan(6));
        expect(await dao.getKvInt(RecKvKeys.favFullDoneAt), isNull);

        onRequest = (_) {};
        expect((await sync.sync()).completed, isTrue);
        expect(await dao.countFavorites(), 10);
      });

      test('without a known order an empty page after a cursor is not taken for the end', () async {
        order = null;
        await sync.sync();
        await syncPartly(sync);
        order = FavoriteSortOrder.publishedTime;
        sync = RecFavoriteSync(
          dao: dao,
          gate: clock.gate(dao),
          fetchPage: (cursor) async {
            FavoritePage page = await fetchInOrder(cursor);
            return FavoritePage(rows: page.rows, nextCursor: page.nextCursor);
          },
        );
        expect(await sync.sync(), (isFull: true, completed: true, added: 0, removed: 0));
        expect(requests, ['10', null, '80', '50', '20']);
      });
    });

    test('a site that always ends with an empty page is walked twice, not forever', () async {
      Map<String?, FavoritePage> pages = {
        null: FavoritePage(rows: [row(9), row(8)], nextCursor: '8'),
        '8': const FavoritePage(rows: []),
      };
      sync = RecFavoriteSync(
        dao: dao,
        gate: clock.gate(dao),
        fetchPage: (cursor) async {
          requests.add(cursor);
          return pages[cursor]!;
        },
      );
      await dao.upsertFavorites([const RecFavorite(gid: 7, token: 't', seq: 0)]);
      expect(await sync.sync(), (isFull: true, completed: true, added: 2, removed: 1));
      expect(requests, [null, '8', null, '8']);
      expect(await stored(), [9, 8]);
      expect(await dao.getKv(RecKvKeys.favFullRepeated), isNull);
    });

    test('an account without favorites is done after one page', () async {
      site = [];
      expect(await sync.sync(), (isFull: true, completed: true, added: 0, removed: 0));
      expect(await sync.isFullSyncDue(), isFalse);
    });

    test('a favorite added in the app during the walk stays', () async {
      onRequest = (cursor) => cursor == '95' ? throw const FormatException() : null;
      await expectLater(sync.sync(), throwsA(isA<RecSyncException>()));
      await dao.prependFavorites([const RecFavorite(gid: 500, token: 't', seq: 0)]);
      onRequest = (_) {};
      expect((await sync.sync()).removed, 0);
      expect(await stored(), [500, ...site]);
    });

    test('clearing all data during a request stops the walk instead of leaving a gap', () async {
      Future<void>? clearing;
      onRequest = (cursor) => cursor == '95' ? clearing = dao.clearAll() : null;
      await expectLater(sync.sync(), throwsStop(RecStopReason.cancelled));
      await clearing;
      expect(await dao.countFavorites(), 0);
      expect(await dao.getKv(RecKvKeys.favFullCursor), isNull);
    });
  });

  group('incremental sync', () {
    setUp(() async {
      await sync.sync();
      requests.clear();
      await dao.setKvInt(RecKvKeys.favChanges, 0);
    });

    test('stops after the first page without news', () async {
      expect(await sync.sync(), (isFull: false, completed: true, added: 0, removed: 0));
      expect(requests, [null]);
    });

    test('puts new favorites in front, newest first', () async {
      site = [105, 104, 103, 102, ...site];
      expect(await sync.sync(), (isFull: false, completed: true, added: 4, removed: 0));
      expect(requests, [null, '103', '99']);
      expect(await stored(), site);
      expect(await changes(), 4);
    });

    test('an interrupted run stores nothing, otherwise the next one would stop before the missing ones', () async {
      List<int> before = site;
      site = [105, 104, 103, 102, 101, ...site];
      failAt('103', const FormatException());
      await expectLater(sync.sync(), throwsStop(RecStopReason.unexpectedResponse));
      expect(await stored(), before);

      onRequest = (_) {};
      expect((await sync.sync()).added, 5);
      expect(await stored(), site);
    });

    test('gives way to a full sync when 5 pages are not enough', () async {
      site = [for (int i = 0; i < 20; i++) 300 - i, ...site.skip(1)];
      expect(await sync.sync(), (isFull: false, completed: false, added: 15, removed: 0));
      expect(requests, hasLength(RecConstants.maxIncrementalFavoritePages));
      expect(await dao.countFavorites(), 25);

      expect(await sync.isFullSyncDue(), isTrue);
      expect(await sync.sync(), (isFull: true, completed: true, added: 5, removed: 1));
      expect(await stored(), site);
    });

    test('marks candidates that were favorited elsewhere', () async {
      await dao.insertCandidates([buildRecGallery(105, fetchedAt: RecGallery.provisional)], source: RecCandidate.feedSource, now: 0);
      site = [105, ...site];
      await sync.sync();
      expect((await dao.getCandidate(105))!.state, RecCandidateState.favorited);
    });
  });
}
