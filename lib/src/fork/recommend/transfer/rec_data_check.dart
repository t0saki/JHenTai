import 'dart:convert';

import 'package:jhentai/src/fork/recommend/cover/rec_cover_head.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_spec.dart';
import 'package:jhentai/src/fork/recommend/rec_constants.dart';
import 'package:jhentai/src/fork/recommend/rec_dao.dart';
import 'package:jhentai/src/fork/recommend/rec_features.dart';
import 'package:jhentai/src/fork/recommend/rec_gallery_convert.dart';
import 'package:jhentai/src/fork/recommend/rec_item.dart';
import 'package:jhentai/src/fork/recommend/rec_scorer.dart';
import 'package:jhentai/src/model/gallery_page.dart';

/// What is wrong with the data. Contains nothing of it.
class RecDataException implements Exception {
  final String message;

  const RecDataException(this.message);

  @override
  String toString() => 'RecDataException: $message';
}

/// The year 9999. A [DateTime] can't be much later, and the pages show times.
const int maxRecTime = 253402300799;

bool _isTime(int time) => time >= 0 && time <= maxRecTime;

/// The list and the covers request it. Of any host, the site has changed them before.
bool _isCover(String thumb) {
  Uri? uri = thumb.isEmpty ? null : Uri.tryParse(thumb);
  return thumb.isEmpty || (uri != null && (uri.isScheme('https') || uri.isScheme('http')) && uri.host.isNotEmpty);
}

const Set<String> _numberKeys = {
  RecKvKeys.modelVersion,
  RecKvKeys.favFullSeq,
  RecKvKeys.favFullDoneAt,
  RecKvKeys.favChanges,
  RecKvKeys.feedHighWater,
  RecKvKeys.memberId,
  RecKvKeys.lastRefreshAt,
  RecKvKeys.coverHeadVersion,
};

const Set<String> _objectKeys = {RecKvKeys.modelMeta, RecKvKeys.creatorCrawled, RecKvKeys.coverHeadMeta};

/// Throws anything if the app couldn't work with the data of [foreign], which came from elsewhere: one value it can't read would make every
/// refresh or the ranking fail until the user deletes everything.
///
/// Reads everything, by the same code that will read it later. That only means something in tables this app has made: in others the same query
/// may find other rows. [models] are the cover models this version knows.
Future<void> checkRecData(RecDao foreign, {required List<RecCoverModelSpec> models}) async {
  void require(bool condition, String what) => condition ? null : throw RecDataException(what);

  require(await foreign.hasRightTypes(), 'types');
  for (RecCoverModelSpec model in models) {
    require(await foreign.hasEmbeddingsOfLength(model.dimension, model: model.id), 'embeddings of ${model.id}');
  }

  /// Reading a text already fails if it isn't valid UTF-8, so all of them are read, needed or not
  await foreign.readAll('rec_gallery', (row) {
    RecGallery gallery = RecGallery.fromRow(row);
    recGallery2Gallery(gallery);
    extractFeatures(gallery.item);
    require(_isCover(gallery.thumb), 'address of a cover');
  });
  await foreign.readAll('rec_favorite', (_) {});
  await foreign.readAll('rec_candidate', (row) => RecCandidateState.fromCode(row['state'] as int));
  await foreign.readAll('rec_weight', (row) => require(isFeature(row['feature'] as String), 'features'));
  await foreign.readAll('rec_hh', (row) => require(_isTime(row['ts'] as int), 'time of a download'));
  await foreign.readAll('rec_cover', (_) {});
  await foreign.readAll('rec_kv', (_) {});

  for (String key in _numberKeys) {
    require(await foreign.getKv(key) == null || await foreign.getKvInt(key) != null, key);
  }
  for (String key in _objectKeys) {
    require(await foreign.getKv(key) == null || await foreign.getKvJson(key) != null, key);
  }

  /// See [RecFeedCrawl.pickCreators]. All of it is written again with every crawl, which fails with something deeply nested.
  Map<String, dynamic>? crawled = await foreign.getKvJson(RecKvKeys.creatorCrawled);
  require(crawled == null || crawled.values.every((time) => time is int), RecKvKeys.creatorCrawled);
  for (String key in [RecKvKeys.favFullDoneAt, RecKvKeys.lastRefreshAt]) {
    require(_isTime(await foreign.getKvInt(key) ?? 0), key);
  }
  String? order = await foreign.getKv(RecKvKeys.favFullOrder);
  require(order == null || FavoriteSortOrder.values.any((value) => value.name == order), RecKvKeys.favFullOrder);

  RecModelMeta? meta = await foreign.loadModelMeta();
  require(meta == null || (_isTime(meta.trainedAt) && await foreign.loadModel() != null), RecKvKeys.modelMeta);

  dynamic headModel = (await foreign.getKvJson(RecKvKeys.coverHeadMeta))?['model'];
  if (headModel != null) {
    RecCoverHeadMeta? headMeta = await foreign.loadCoverHeadMeta(model: headModel as String);
    require(_isTime(headMeta!.trainedAt), RecKvKeys.coverHeadMeta);
    for (RecCoverModelSpec model in models.where((model) => model.id == headModel)) {
      RecCoverHead? head = await foreign.loadCoverHead(model: model.id, dimension: model.dimension);
      require(head != null && [head.mean, head.inverseStd, head.weights].every((part) => part.every((x) => x.isFinite)), RecKvKeys.coverHeadVectors);
    }
  } else {
    require(await foreign.getKv(RecKvKeys.coverHeadMeta) == null, RecKvKeys.coverHeadMeta);
  }
  base64Decode(await foreign.getKv(RecKvKeys.coverHeadVectors) ?? '');
}
