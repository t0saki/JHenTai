import 'dart:convert';

import 'package:dio/dio.dart' show Headers;
import 'package:html/dom.dart';
import 'package:html/parser.dart' show parse;
import 'package:jhentai/src/config/ui_config.dart';
import 'package:jhentai/src/exception/eh_site_exception.dart';
import 'package:jhentai/src/fork/recommend/rec_features.dart';
import 'package:jhentai/src/fork/recommend/rec_item.dart';
import 'package:jhentai/src/model/gallery.dart';
import 'package:jhentai/src/model/gallery_page.dart';
import 'package:jhentai/src/model/gallery_tag.dart';
import 'package:jhentai/src/utils/eh_spider_parser.dart';

/// [favedAt] (unix seconds) is null when the display mode doesn't show it
typedef FavoritePageRow = ({int gid, String token, int? favcat, int? favedAt});

class FavoritePage {
  final List<FavoritePageRow> rows;

  /// Null on the last page
  final String? nextCursor;
  final FavoriteSortOrder? sortOrder;

  const FavoritePage({required this.rows, this.nextCursor, this.sortOrder});
}

class FeedPageRow {
  final RecGallery gallery;

  /// As marked by the site, our own list may not know it yet
  final bool isFavorite;

  const FeedPageRow({required this.gallery, this.isFavorite = false});
}

class FeedPage {
  /// In the order of the page
  final List<FeedPageRow> rows;

  /// Null on the last page
  final String? nextCursor;

  const FeedPage({required this.rows, this.nextCursor});
}

/// All parsers run in an isolate: top-level functions that neither translate texts nor read settings

FavoritePage forkFavoritePageParser(Headers headers, dynamic data) {
  String html = _requireListPage(data);
  GalleryPageInfo pageInfo = EHSpiderParser.galleryPage2GalleryPageInfo(headers, html);

  /// The last page has it too, without a link. A cut off page must not pass for the last one: that would delete the favorites after it.
  if (pageInfo.galleries.isNotEmpty && !html.contains('id="unext"')) {
    throw const FormatException('Favorites page without navigation');
  }

  Document document = parse(html);
  Map<int, int> favoritedTimes = _parseFavoritedTimes(document);
  Map<int, _PostedCell> postedCells = _parsePostedCells(document);
  return FavoritePage(
    rows: [
      for (Gallery gallery in pageInfo.galleries)
        (
          gid: gallery.gid,
          token: gallery.token,
          favcat: gallery.favoriteTagIndex ?? postedCells[gallery.gid]?.favcat,
          favedAt: favoritedTimes[gallery.gid],
        ),
    ],
    nextCursor: pageInfo.nextGid,
    sortOrder: pageInfo.favoriteSortOrder,
  );
}

FeedPage forkFeedPageParser(Headers headers, dynamic data) {
  String html = _requireListPage(data);
  GalleryPageInfo pageInfo = EHSpiderParser.galleryPage2GalleryPageInfo(headers, html);
  Map<int, _PostedCell> postedCells = _parsePostedCells(parse(html));
  return FeedPage(
    rows: [
      for (Gallery gallery in pageInfo.galleries)
        FeedPageRow(
          gallery: listRow2RecGallery(gallery, posted: postedCells[gallery.gid]?.posted),
          isFavorite: gallery.isFavorite || (postedCells[gallery.gid]?.isFavorite ?? false),
        ),
    ],
    nextCursor: pageInfo.nextGid,
  );
}

/// The galleries gdata has data of. Error entries and unusable ones are left out. [RecGallery.fetchedAt] is still to be set.
List<RecGallery> forkGdataParser(Headers headers, dynamic data) {
  if (data is String && !data.trimLeft().startsWith('{')) {
    if (isRefusalText(data)) {
      throw _refusal();
    }
    throw FormatException('Not a gdata response: ${_head(data)}');
  }

  dynamic body = data is String ? jsonDecode(data) : data;
  if (body is! Map || body['gmetadata'] is! List) {
    throw FormatException('gdata response without gmetadata: ${_head(body.toString())}');
  }
  return (body['gmetadata'] as List).map(_parseGdataEntry).whereType<RecGallery>().toList();
}

RecGallery? _parseGdataEntry(dynamic entry) {
  if (entry is! Map || entry['error'] != null) {
    return null;
  }

  int? gid = _parseInt(entry['gid']);
  String token = entry['token']?.toString() ?? '';
  String category = entry['category']?.toString() ?? '';
  dynamic tags = entry['tags'];
  if (gid == null || token.isEmpty || category.isEmpty || tags is! List) {
    return null;
  }

  String? uploader = entry['uploader']?.toString();
  return RecGallery(
    item: RecItem(
      gid: gid,
      token: token,
      title: unescapeHtml(entry['title']?.toString() ?? ''),
      titleJpn: unescapeHtml(entry['title_jpn']?.toString() ?? ''),
      category: category,
      uploader: uploader == RecItem.disownedUploader ? null : uploader,
      posted: _parseInt(entry['posted']) ?? 0,
      pages: _parseInt(entry['filecount']) ?? 0,
      tags: tags.whereType<String>().map(RecItem.normalizeTag).toList(),
      rootGid: _parseInt(entry['first_gid']) ?? _parseInt(entry['parent_gid']) ?? gid,
    ),
    rating: double.tryParse(entry['rating']?.toString() ?? '') ?? 0,
    thumb: entry['thumb']?.toString() ?? '',
    fetchedAt: RecGallery.provisional,
  );
}

/// What a list row tells about a gallery until gdata is asked. [posted]: unix seconds, if known better than from [Gallery.publishTime].
RecGallery listRow2RecGallery(Gallery gallery, {int? posted}) {
  return RecGallery(
    item: RecItem(
      gid: gallery.gid,
      token: gallery.token,
      title: gallery.title,
      category: gallery.category,
      uploader: gallery.uploader,
      posted: posted ?? parseSiteTime(gallery.publishTime) ?? 0,
      pages: gallery.pageCount ?? 0,
      tags: [
        for (List<GalleryTag> tags in gallery.tags.values)
          for (GalleryTag tag in tags) '${tag.tagData.namespace}:${tag.tagData.key}',
      ],
    ),
    rating: gallery.rating,
    thumb: gallery.cover.url,
    fetchedAt: RecGallery.provisional,
  );
}

final RegExp _siteTime = RegExp(r'(\d{4})-(\d{2})-(\d{2})\s*(\d{2}):(\d{2})');

/// 'yyyy-MM-dd HH:mm' in UTC => unix seconds
int? parseSiteTime(String text) {
  RegExpMatch? match = _siteTime.firstMatch(text);
  if (match == null) {
    return null;
  }
  List<int> parts = [for (int i = 1; i <= 5; i++) int.parse(match.group(i)!)];
  return DateTime.utc(parts[0], parts[1], parts[2], parts[3], parts[4]).millisecondsSinceEpoch ~/ 1000;
}

final RegExp _galleryLink = RegExp(r'/g/(\d+)/[0-9a-z]{10}');

/// gid => unix seconds
Map<int, int> _parseFavoritedTimes(Document document) {
  Map<int, int> times = {};
  for (Element cell in document.querySelectorAll('.itg .glfav')) {
    int? time = parseSiteTime(cell.text);
    if (time == null) {
      continue;
    }

    /// The row is the closest ancestor with a gallery link
    for (Element? element = cell.parent; element != null && !element.classes.contains('itg'); element = element.parent) {
      RegExpMatch? match = _galleryLink.firstMatch(element.querySelector('a[href*="/g/"]')?.attributes['href'] ?? '');
      if (match != null) {
        times[int.parse(match.group(1)!)] = time;
        break;
      }
    }
  }
  return times;
}

typedef _PostedCell = ({int? posted, bool isFavorite, int? favcat});

final RegExp _borderColor = RegExp(r'border-color:\s*#(\w{3})');

/// The element with the publish time has the border colour of the favorite folder. [EHSpiderParser] expects it inside a wrapper, which
/// Minimal+ rows don't have, and takes their galleries for no favorites.
Map<int, _PostedCell> _parsePostedCells(Document document) {
  Map<int, _PostedCell> cells = {};
  for (Element cell in document.querySelectorAll('[id^="posted_"]')) {
    int? gid = int.tryParse(cell.id.substring('posted_'.length));
    if (gid != null) {
      String? color = _borderColor.firstMatch(cell.attributes['style'] ?? '')?.group(1);
      cells[gid] = (posted: parseSiteTime(cell.text), isFavorite: color != null, favcat: UIConfig.favoriteTagIndex[color]);
    }
  }
  return cells;
}

final RegExp _listTable = RegExp(r'class="itg[\s"]');
final RegExp _noResults = RegExp('No hits found|No unfiltered results', caseSensitive: false);
final RegExp _refusalText = RegExp('opening pages too fast|IP address has been (?:temporarily )?banned', caseSensitive: false);

/// [EHRequest] only knows the ban text at the very start of a page, and not the warning that precedes a ban
bool isRefusalText(String text) => _refusalText.hasMatch(text);

/// To the parsers of [EHSpiderParser] any other page looks like a list without galleries, which would mean "the end" to a crawl
String _requireListPage(dynamic data) {
  if (data is! String) {
    throw FormatException('Not a page: ${data.runtimeType}');
  }
  if (_listTable.hasMatch(data)) {
    return data;
  }
  if (isRefusalText(data)) {
    throw _refusal();
  }
  if (_noResults.hasMatch(data)) {
    return data;
  }
  throw FormatException('Not a gallery list: ${_head(data)}');
}

EHSiteException _refusal() => EHSiteException(type: EHSiteExceptionType.banned, message: 'The site refuses requests for now: too many page loads');

int? _parseInt(dynamic value) => int.tryParse(value?.toString() ?? '');

String _head(String text) => text.length <= 100 ? text : text.substring(0, 100);
