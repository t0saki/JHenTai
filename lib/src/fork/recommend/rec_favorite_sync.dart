import 'package:jhentai/src/fork/recommend/rec_constants.dart';
import 'package:jhentai/src/fork/recommend/rec_dao.dart';
import 'package:jhentai/src/fork/recommend/rec_request_gate.dart';
import 'package:jhentai/src/fork/recommend/rec_site_parsers.dart';
import 'package:jhentai/src/fork/recommend/rec_sync_common.dart';
import 'package:jhentai/src/model/gallery_page.dart';
import 'package:jhentai/src/service/log.dart';

/// Null for the first page
typedef FavoritePageFetcher = Future<FavoritePage> Function(String? cursor);

typedef FavoriteSyncResult = ({
  bool isFull,

  /// False if the walk goes on in the next run: a full one used up its requests, or an incremental one gave way to a full one
  bool completed,
  int added,
  int removed,
});

/// Keeps rec_favorite equal to the favorites of the account. It never changes the sort order or the display mode, both are account settings.
class RecFavoriteSync {
  final RecDao dao;
  final RecRequestGate gate;
  final FavoritePageFetcher fetchPage;

  /// Number of favorites according to the site, only used for the progress
  final int? Function()? expectedTotal;

  RecFavoriteSync({required this.dao, required this.gate, required this.fetchPage, this.expectedTotal});

  /// Whether the next [sync] walks through all pages
  Future<bool> isFullSyncDue() async {
    return await dao.getKv(RecKvKeys.favFullCursor) != null || await dao.getKvInt(RecKvKeys.favFullDoneAt) == null;
  }

  /// Continues an interrupted full walk, also with [forceFull]. Throws a [RecSyncException] when the run has to stop.
  Future<FavoriteSyncResult> sync({bool forceFull = false, RecProgressCallback? onProgress, RecCancelToken? cancelToken}) async {
    return forceFull || await isFullSyncDue() ? _syncFully(onProgress, cancelToken) : _syncIncrementally(onProgress, cancelToken);
  }

  /// Makes the next [sync] walk through all pages. Does nothing if such a walk is under way.
  Future<void> scheduleFullSync() {
    return dao.transaction(() async {
      if (await dao.getKv(RecKvKeys.favFullCursor) == null) {
        await _beginWalk();
      }
    });
  }

  /// From the first page, also when a walk is under way: what it has seen counts as unseen again
  Future<void> _beginWalk() async {
    await dao.beginFavoriteWalk();
    await dao.setKv(RecKvKeys.favFullCursor, '');
    await dao.setKvInt(RecKvKeys.favFullSeq, 0);
    await dao.deleteKv(RecKvKeys.favFullOrder);
    await dao.deleteKv(RecKvKeys.favFullRepeated);
  }

  Future<FavoriteSyncResult> _syncFully(RecProgressCallback? onProgress, RecCancelToken? cancelToken) async {
    await scheduleFullSync();

    String cursor = await dao.getKv(RecKvKeys.favFullCursor) ?? '';
    int seq = await dao.getKvInt(RecKvKeys.favFullSeq) ?? 0;
    int added = 0;
    Set<String> visitedCursors = {cursor};
    bool isOrderChanged = false;
    RecRequestBudget budget = RecRequestBudget(RecConstants.maxFullFavoriteRequests);
    log.info('Full favorites sync from ${cursor.isEmpty ? 'the start' : '$cursor, $seq done'}');
    onProgress?.call((done: seq, total: expectedTotal?.call()));

    while (true) {
      FavoritePage page;
      try {
        page = await _fetch(cursor, budget, cancelToken);
      } on RecSyncException catch (e) {
        if (e.reason == RecStopReason.requestLimit) {
          log.info('Full favorites sync pauses at $seq: ${e.message}');
          return (isFull: true, completed: false, added: added, removed: 0);
        }
        rethrow;
      }

      /// The user changed the sort order: going on from the cursor would leave out favorites, and then delete them
      String? order = await dao.getKv(RecKvKeys.favFullOrder);
      bool isOtherOrder = order != null && page.sortOrder != null && page.sortOrder!.name != order;
      if (isOtherOrder && isOrderChanged) {
        throw const RecSyncException(RecStopReason.unexpectedResponse, 'The sort order of the favorites keeps changing');
      }

      /// Nothing after the cursor: maybe it doesn't fit any more. Believed the second time, otherwise the walk might never end.
      bool isEndDoubtful =
          cursor.isNotEmpty && page.rows.isEmpty && page.nextCursor == null && await dao.getKv(RecKvKeys.favFullRepeated) == null;

      if (isOtherOrder || isEndDoubtful) {
        log.warning('Full favorites sync starts again after $seq: ${isOtherOrder ? 'the sort order was changed' : 'it ended with an empty page'}');
        await dao.transaction(() async {
          await _checkNotReset(cursor);
          await _beginWalk();
          if (!isOtherOrder) {
            await dao.setKv(RecKvKeys.favFullRepeated, '1');
          }
        });
        isOrderChanged = isOrderChanged || isOtherOrder;
        cursor = '';
        seq = 0;
        visitedCursors = {cursor};
        onProgress?.call((done: seq, total: expectedTotal?.call()));
        continue;
      }

      String? nextCursor = page.nextCursor;
      if (nextCursor != null && !visitedCursors.add(nextCursor)) {
        throw RecSyncException(RecStopReason.unexpectedResponse, 'Favorites paging goes in circles at $nextCursor');
      }

      ({int added, int removed}) change = await dao.transaction(() async {
        await _checkNotReset(cursor);

        int added = (await _unknownRows(page.rows)).length;
        int removed = 0;
        await dao.upsertFavorites([for (int i = 0; i < page.rows.length; i++) _toFavorite(page.rows[i], seq + i)]);

        if (nextCursor != null) {
          await dao.setKv(RecKvKeys.favFullCursor, nextCursor);
          await dao.setKvInt(RecKvKeys.favFullSeq, seq + page.rows.length);
          if (page.sortOrder != null) {
            await dao.setKv(RecKvKeys.favFullOrder, page.sortOrder!.name);
          }
        } else {
          /// Rather an error of the site than someone who removed all favorites
          if (seq + page.rows.length == 0 && await dao.countFavorites() > 0) {
            throw const RecSyncException(RecStopReason.unexpectedResponse, 'The site shows no favorites at all');
          }
          removed = await dao.finishFavoriteWalk();
          await dao.deleteKv(RecKvKeys.favFullCursor);
          await dao.deleteKv(RecKvKeys.favFullSeq);
          await dao.deleteKv(RecKvKeys.favFullOrder);
          await dao.deleteKv(RecKvKeys.favFullRepeated);
          await dao.setKvInt(RecKvKeys.favFullDoneAt, gate.nowSeconds);
        }

        await dao.markFavoritedCandidates();
        await recordFavoriteChanges(dao, added + removed);
        return (added: added, removed: removed);
      });

      added += change.added;
      seq += page.rows.length;
      onProgress?.call((done: seq, total: expectedTotal?.call()));

      if (nextCursor == null) {
        log.info('Full favorites sync done: $seq favorites, $added added, ${change.removed} removed');
        return (isFull: true, completed: true, added: added, removed: change.removed);
      }
      cursor = nextCursor;
    }
  }

  /// The data may have been cleared during the request. Going on would leave out all favorites before this page.
  Future<void> _checkNotReset(String cursor) async {
    if (await dao.getKv(RecKvKeys.favFullCursor) != cursor) {
      throw const RecSyncException(RecStopReason.cancelled, 'Favorites sync was reset');
    }
  }

  /// Nothing is stored before known favorites are reached: a half stored walk would make the next one stop too early
  Future<FavoriteSyncResult> _syncIncrementally(RecProgressCallback? onProgress, RecCancelToken? cancelToken) async {
    Map<int, FavoritePageRow> newRows = {};
    String cursor = '';
    bool upToDate = false;
    RecRequestBudget budget = RecRequestBudget(RecConstants.maxIncrementalFavoritePages * RecConstants.maxAttemptsPerRequest);

    for (int i = 0; i < RecConstants.maxIncrementalFavoritePages && !upToDate; i++) {
      FavoritePage page = await _fetch(cursor, budget, cancelToken);
      if (page.sortOrder == FavoriteSortOrder.publishedTime) {
        log.warning('Favorites are sorted by published time, old galleries favorited elsewhere are only found by a full sync');
      }

      List<FavoritePageRow> unknown = await _unknownRows(page.rows);
      for (FavoritePageRow row in unknown) {
        newRows.putIfAbsent(row.gid, () => row);
      }
      onProgress?.call((done: newRows.length, total: null));

      upToDate = unknown.isEmpty || page.nextCursor == null;
      cursor = page.nextCursor ?? '';
    }

    await dao.transaction(() async {
      await dao.prependFavorites([for (FavoritePageRow row in newRows.values) _toFavorite(row, 0)]);
      if (!upToDate) {
        await scheduleFullSync();
      }
      await dao.markFavoritedCandidates();
      await recordFavoriteChanges(dao, newRows.length);
    });
    log.info('Incremental favorites sync: ${newRows.length} added${upToDate ? '' : ', too many new ones, a full sync is due'}');
    return (isFull: false, completed: upToDate, added: newRows.length, removed: 0);
  }

  Future<FavoritePage> _fetch(String cursor, RecRequestBudget budget, RecCancelToken? cancelToken) {
    return gate.run(
      RecRequestKind.listPage,
      () => fetchPage(cursor.isEmpty ? null : cursor),
      budget: budget,
      cancelToken: cancelToken,
    );
  }

  Future<List<FavoritePageRow>> _unknownRows(List<FavoritePageRow> rows) async {
    Set<int> known = await dao.knownFavoriteGids(rows.map((row) => row.gid));
    return rows.where((row) => !known.contains(row.gid)).toList();
  }

  static RecFavorite _toFavorite(FavoritePageRow row, int seq) =>
      RecFavorite(gid: row.gid, token: row.token, favcat: row.favcat, favedAt: row.favedAt, seq: seq);
}

/// Counts towards the next training. Reset [RecKvKeys.favChanges] after each training.
Future<void> recordFavoriteChanges(RecDao dao, int count) {
  return dao.transaction(() async {
    await dao.setKvInt(RecKvKeys.favChanges, (await dao.getKvInt(RecKvKeys.favChanges) ?? 0) + count);
  });
}
