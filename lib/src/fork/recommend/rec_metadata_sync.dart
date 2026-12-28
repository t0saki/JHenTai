import 'package:jhentai/src/fork/recommend/rec_constants.dart';
import 'package:jhentai/src/fork/recommend/rec_dao.dart';
import 'package:jhentai/src/fork/recommend/rec_item.dart';
import 'package:jhentai/src/fork/recommend/rec_request_gate.dart';
import 'package:jhentai/src/fork/recommend/rec_sync_common.dart';
import 'package:jhentai/src/service/log.dart';

/// Returns the galleries the site has data of, in any order
typedef RecMetadataFetcher = Future<List<RecGallery>> Function(List<RecGidToken> batch);

/// [completed] is false if galleries without metadata are left for the next run
typedef MetadataSyncResult = ({bool completed, int fetched, int unavailable});

/// Asks gdata for every favorite and candidate without metadata. What is missing is read from the database before each request, so a run
/// can be interrupted anywhere.
class RecMetadataSync {
  final RecDao dao;
  final RecRequestGate gate;
  final RecMetadataFetcher fetchMetadata;

  RecMetadataSync({required this.dao, required this.gate, required this.fetchMetadata});

  /// Throws a [RecSyncException] when the run has to stop
  Future<MetadataSyncResult> sync({RecProgressCallback? onProgress, RecCancelToken? cancelToken}) async {
    RecRequestBudget budget = RecRequestBudget(RecConstants.maxMetadataRequests);
    int total = await dao.countMissingMetadata(now: gate.nowSeconds);
    int fetched = 0;
    int unavailable = 0;
    onProgress?.call((done: 0, total: total));

    while (true) {
      List<RecGidToken> batch = await dao.listMissingMetadata(now: gate.nowSeconds, limit: RecConstants.metadataBatchSize);
      if (batch.isEmpty) {
        return _finish(completed: true, fetched: fetched, unavailable: unavailable);
      }

      List<RecGallery> answers;
      try {
        answers = await gate.run(RecRequestKind.gdata, () => fetchMetadata(batch), budget: budget, cancelToken: cancelToken);
      } on RecSyncException catch (e) {
        if (e.reason == RecStopReason.requestLimit) {
          return _finish(completed: false, fetched: fetched, unavailable: unavailable);
        }
        rethrow;
      }

      int now = gate.nowSeconds;
      Set<int> asked = {for (RecGidToken gallery in batch) gallery.gid};
      Map<int, RecGallery> usable = {
        for (RecGallery gallery in answers)
          if (asked.contains(gallery.gid) && gallery.item.category.isNotEmpty)
            gallery.gid: RecGallery(item: gallery.item, rating: gallery.rating, thumb: gallery.thumb, fetchedAt: now),
      };

      /// Every gallery of the batch gets an answer here, otherwise the loop would ask for it again
      List<RecGidToken> missing = batch.where((gallery) => !usable.containsKey(gallery.gid)).toList();
      await dao.transaction(() async {
        await dao.upsertGalleries(usable.values.toList());
        await dao.markMetadataUnavailable(missing, now: now);
      });

      fetched += usable.length;
      unavailable += missing.length;
      onProgress?.call((done: fetched + unavailable, total: total));

      /// 25 dead galleries in a row are unlikely. If gdata has a problem instead, only this batch is put off for 30 days.
      if (usable.isEmpty && batch.length == RecConstants.metadataBatchSize) {
        log.warning('gdata has no data of a whole batch, stop for now');
        return _finish(completed: false, fetched: fetched, unavailable: unavailable);
      }
    }
  }

  MetadataSyncResult _finish({required bool completed, required int fetched, required int unavailable}) {
    log.info('Metadata sync ${completed ? 'done' : 'pauses'}: $fetched fetched, $unavailable unavailable');
    return (completed: completed, fetched: fetched, unavailable: unavailable);
  }
}
