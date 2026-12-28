import 'package:jhentai/src/fork/recommend/rec_dao.dart';
import 'package:jhentai/src/fork/recommend/rec_favorite_sync.dart';
import 'package:jhentai/src/fork/recommend/rec_feed_crawl.dart';
import 'package:jhentai/src/fork/recommend/rec_item.dart';
import 'package:jhentai/src/fork/recommend/rec_metadata_sync.dart';
import 'package:jhentai/src/fork/recommend/rec_request_gate.dart';
import 'package:jhentai/src/fork/recommend/rec_site_parsers.dart';
import 'package:jhentai/src/model/search_config.dart';
import 'package:jhentai/src/network/eh_request.dart';
import 'package:jhentai/src/setting/favorite_setting.dart';

/// The sync services wired to the real site and the real database. There must be only one gate, it paces all of them.
RecRequestGate recRequestGate = RecRequestGate(dao: recDao);

RecFavoriteSync recFavoriteSync = RecFavoriteSync(
  dao: recDao,
  gate: recRequestGate,
  fetchPage: fetchFavoritePage,
  expectedTotal: countSiteFavorites,
);

RecMetadataSync recMetadataSync = RecMetadataSync(dao: recDao, gate: recRequestGate, fetchMetadata: fetchRecMetadata);

RecFeedCrawl recFeedCrawl = RecFeedCrawl(dao: recDao, gate: recRequestGate, fetchPage: fetchFeedPage);

/// Across all folders, in the order the account is set to
Future<FavoritePage> fetchFavoritePage(String? cursor) {
  return ehRequest.requestGalleryPage(
    searchConfig: SearchConfig(searchType: SearchType.favorite),
    nextGid: cursor,
    parser: forkFavoritePageParser,
  );
}

Future<FeedPage> fetchFeedPage(SearchConfig searchConfig, String? cursor) {
  return ehRequest.requestGalleryPage(searchConfig: searchConfig, nextGid: cursor, parser: forkFeedPageParser);
}

Future<List<RecGallery>> fetchRecMetadata(List<RecGidToken> batch) {
  return ehRequest.requestGalleryMetadatas(list: batch, parser: forkGdataParser);
}

/// Null while the counts of the folders are unknown
int? countSiteFavorites() {
  List<int> counts = favoriteSetting.favoriteCounts;
  return counts.any((count) => count < 0) ? null : counts.fold<int>(0, (sum, count) => sum + count);
}
