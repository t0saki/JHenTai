import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/exception/eh_site_exception.dart';
import 'package:jhentai/src/fork/recommend/rec_dao.dart';
import 'package:jhentai/src/fork/recommend/rec_item.dart';
import 'package:jhentai/src/fork/recommend/rec_request_gate.dart';
import 'package:jhentai/src/fork/recommend/rec_site_api.dart';
import 'package:jhentai/src/fork/recommend/rec_site_parsers.dart';
import 'package:jhentai/src/fork/recommend/rec_sync_common.dart';
import 'package:jhentai/src/model/gallery_page.dart';
import 'package:jhentai/src/model/search_config.dart';
import 'package:jhentai/src/network/eh_request.dart';
import 'package:jhentai/src/service/isolate_service.dart';
import 'package:jhentai/src/setting/favorite_setting.dart';

import '../filter_test_util.dart';
import 'rec_test_util.dart';

const String tooFast = 'You are opening pages too fast, thus placing a heavy load on the server. Back down, or your IP address will be banned.';

int utc(int year, int month, int day, int hour, int minute) => DateTime.utc(year, month, day, hour, minute).millisecondsSinceEpoch ~/ 1000;

/// Answers with [body] and records what was asked for
class FakeSite implements HttpClientAdapter {
  String body = '';
  late Uri uri;
  String sent = '';

  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    uri = options.uri;
    sent = utf8.decode(await requestStream?.expand((chunk) => chunk).toList() ?? []);
    return ResponseBody.fromString(body, 200, headers: {
      Headers.contentTypeHeader: ['text/html; charset=UTF-8']
    });
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  setUpLog();

  final String html = File('test/fork/recommend/fixtures/favorites_minimal_plus.html').readAsStringSync();
  final Headers headers = Headers();
  final Matcher throwsRefusal = throwsA(isA<EHSiteException>().having((e) => e.type, 'type', EHSiteExceptionType.banned));

  group('favorites page', () {
    test('Minimal+', () {
      FavoritePage page = forkFavoritePageParser(headers, html);
      expect(page.rows, [
        (gid: 9000001, token: 'aaaaaaaaaa', favcat: 0, favedAt: utc(2026, 12, 28, 8, 56)),
        (gid: 9000002, token: 'bbbbbbbbbb', favcat: 0, favedAt: utc(2026, 12, 27, 21, 10)),
        (gid: 9000003, token: 'cccccccccc', favcat: 0, favedAt: utc(2026, 12, 8, 18, 4)),
      ]);
      expect(page.nextCursor, '9000003-1796753086');
      expect(page.sortOrder, FavoriteSortOrder.favoritedTime);
    });

    test('without favorited times', () {
      FavoritePage page = forkFavoritePageParser(headers, html.replaceAll(RegExp(r'<td class="glfm glfav">[^<]*</td>'), ''));
      expect(page.rows.map((row) => row.gid), [9000001, 9000002, 9000003]);
      expect(page.rows.map((row) => row.favedAt), everyElement(isNull));
      expect(page.nextCursor, '9000003-1796753086');
    });

    test('a time split into two elements belongs to its own row', () {
      String split = html.replaceFirst('2026-12-27 21:10', '<p>2026-12-27</p><p>21:10</p>').replaceFirst('2026-12-28 08:56', '');
      expect(forkFavoritePageParser(headers, split).rows.map((row) => row.favedAt), [
        null,
        utc(2026, 12, 27, 21, 10),
        utc(2026, 12, 8, 18, 4),
      ]);
    });

    test('last page', () {
      String last = html.replaceFirst(RegExp('<a id="unext"[^>]*>Next &gt;</a>'), '<span id="unext">Next &gt;</span>');
      FavoritePage page = forkFavoritePageParser(headers, last);
      expect(page.nextCursor, isNull);
      expect(page.rows, hasLength(3));
    });

    test('a page without navigation is not taken for the last one', () {
      String cut = html.replaceFirst(RegExp('<a id="unext"[^>]*>Next &gt;</a>'), '');
      expect(() => forkFavoritePageParser(headers, cut), throwsFormatException);
    });

    test('folders', () {
      String colored = html.replaceFirst('border-color:#000', 'border-color:#e8e').replaceFirst('border-color:#000', 'border-color:#e8e');
      expect(forkFavoritePageParser(headers, colored).rows.map((row) => row.favcat), [9, 0, 0]);

      /// Not worth losing the page for
      String unknown = html.replaceAll('border-color:#000', 'border-color:#123');
      expect(forkFavoritePageParser(headers, unknown).rows.map((row) => row.favcat), [null, null, null]);
    });

    test('a row that cannot be parsed throws', () {
      expect(() => forkFavoritePageParser(headers, html.replaceFirst('<img style=', '<img data-style=')), throwsA(anything));
      expect(() => forkFavoritePageParser(headers, html.replaceFirst('/g/9000002/', '/x/9000002/')), throwsA(anything));
    });
  });

  test('pages that are not a list are never an empty list', () {
    for (var parser in [forkFavoritePageParser, forkFeedPageParser]) {
      expect(() => parser(headers, tooFast), throwsRefusal);
      expect(() => parser(headers, '<html><body>$tooFast</body></html>'), throwsRefusal);
      expect(() => parser(headers, '<p>Your IP address has been temporarily banned</p>'), throwsRefusal);
      expect(() => parser(headers, '<html>This page requires you to log on.</html>'), throwsFormatException);
      expect(() => parser(headers, null), throwsFormatException);
    }
    String empty = '<html><body><div class="ido"><p>No hits found</p></div></body></html>';
    expect(forkFavoritePageParser(headers, empty).rows, isEmpty);
    expect(forkFeedPageParser(headers, empty).rows, isEmpty);
  });

  test('a title with the text of the warning is no refusal', () {
    expect(forkFeedPageParser(headers, html.replaceAll('Sample Title One', 'opening pages too fast')).rows, hasLength(3));
  });

  test('feed page', () {
    FeedPage page = forkFeedPageParser(headers, html);
    expect(page.nextCursor, '9000003-1796753086');
    expect(page.rows.map((row) => row.isFavorite), everyElement(isTrue));
    FeedPage unmarked = forkFeedPageParser(headers, html.replaceAll('border-color:#000;', ''));
    expect(unmarked.rows.map((row) => row.isFavorite), everyElement(isFalse));

    RecGallery gallery = page.rows.first.gallery;
    expect(gallery.item.title, '[Circle A (Artist A)] Sample Title One [Chinese] [DL版]');
    expect([gallery.gid, gallery.item.token, gallery.item.category], [9000001, 'aaaaaaaaaa', 'Doujinshi']);
    expect(gallery.item.posted, utc(2026, 12, 19, 18, 46));
    expect(gallery.thumb, 'https://s.exhentai.org/w/00/000/00000-fixture.webp');
    expect(gallery.fetchedAt, RecGallery.provisional);
  });

  group('gdata', () {
    Map<String, dynamic> entry(int gid, [Map<String, dynamic> more = const {}]) => {
          'gid': gid,
          'token': 'aaaaaaaaaa',
          'title': '(C99) A &amp; B',
          'title_jpn': '日本&#039;',
          'category': 'Manga',
          'thumb': 'https://ehgt.org/t.webp',
          'uploader': 'someone',
          'posted': '1376143500',
          'filecount': '20',
          'rating': '4.43',
          'tags': ['artist:x y', 'bare'],
          ...more,
        };

    List<RecGallery> parseEntries(List<dynamic> entries) => forkGdataParser(headers, jsonEncode({'gmetadata': entries}));

    test('normal entry', () {
      RecGallery gallery = parseEntries([entry(1)]).single;
      expect(gallery.toRow(), [
        1, 'aaaaaaaaaa', '(C99) A & B', "日本'", 'Manga', 'someone', 1376143500, 20, 4.43, 'https://ehgt.org/t.webp', 'artist:x y\ntemp:bare', 1, 0, //
      ]);
    });

    test('version chain', () {
      List<RecGallery> galleries = parseEntries([
        entry(3, {'first_gid': 1, 'parent_gid': 2}),
        entry(4, {'first_gid': '1'}),
        entry(5, {'parent_gid': 2}),
        entry(6),
      ]);
      expect(galleries.map((g) => g.item.rootGid), [1, 1, 2, 6]);
    });

    test('unusable entries are left out', () {
      List<RecGallery> galleries = parseEntries([
        {'gid': 1, 'error': 'Key missing, or incorrect key provided.'},
        entry(2, {'tags': null}),
        entry(3, {'category': ''}),
        'nonsense',
        entry(4, {'uploader': '(Disowned)', 'rating': null, 'filecount': null}),
      ]);
      expect(galleries.map((g) => g.gid), [4]);
      expect(galleries.single.item.uploader, isNull);
    });

    test('responses that are no metadata throw', () {
      expect(() => forkGdataParser(headers, '{"error":"busy"}'), throwsFormatException);
      expect(() => forkGdataParser(headers, 'oops'), throwsFormatException);
      expect(() => forkGdataParser(headers, tooFast), throwsRefusal);
      expect(forkGdataParser(headers, '{"gmetadata":[]}'), isEmpty);
    });
  });

  test('site time', () {
    expect(parseSiteTime('2026-12-28 08:56'), utc(2026, 12, 28, 8, 56));
    expect(parseSiteTime(''), isNull);
  });

  group('production adapters', () {
    final FakeSite site = FakeSite();
    EHRequest original = ehRequest;

    setUpAll(() async {
      await isolateService.doInitBean();
      ehRequest = EHRequest()..dioForTesting = (Dio()..httpClientAdapter = site);
    });
    tearDownAll(() => ehRequest = original);

    test('favorites: reads all folders and changes no account setting', () async {
      site.body = html;
      expect((await fetchFavoritePage(null)).rows, hasLength(3));
      expect(site.uri.path, '/favorites.php');
      expect(site.uri.queryParameters, isEmpty);

      await fetchFavoritePage('9000003-1796753086');
      expect(site.uri.queryParameters, {'next': '9000003-1796753086'});
    });

    test('feed', () async {
      site.body = html;
      expect((await fetchFeedPage(SearchConfig(keyword: r'language:chinese$'), '5')).rows, hasLength(3));
      expect(site.uri.queryParameters, {'next': '5', 'f_search': r'language:chinese$', 'f_cats': '0'});
    });

    test('gdata', () async {
      site.body = '{"gmetadata":[{"gid":1,"error":"x"}]}';
      expect(await fetchRecMetadata([(gid: 1, token: 'a'), (gid: 2, token: 'b')]), isEmpty);
      expect(site.uri.toString(), 'https://api.e-hentai.org/api.php');
      expect(jsonDecode(site.sent)['gidlist'], [
        [1, 'a'],
        [2, 'b']
      ]);
    });

    test('a warning detected in the parser isolate starts the cooldown', () async {
      RecDao dao = openMemoryDao();
      RecRequestGate gate = FakeClock().gate(dao);
      site.body = tooFast;
      await expectLater(
        gate.run(RecRequestKind.listPage, () => fetchFavoritePage(null), budget: RecRequestBudget(5)),
        throwsStop(RecStopReason.coolingDown),
      );
      expect(await gate.cooldownUntil(), isNotNull);
      await dao.close();
    });

    test('total of the folders', () {
      expect(countSiteFavorites(), isNull);
      favoriteSetting.favoriteCounts = [19000, 193, 0, 0, 0, 0, 0, 0, 0, 0];
      expect(countSiteFavorites(), 19193);
    });
  });
}
