import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/exception/eh_site_exception.dart';
import 'package:jhentai/src/fork/filter/gallery_client_filter.dart';
import 'package:jhentai/src/fork/filter/gallery_tag_enricher.dart';
import 'package:jhentai/src/model/gallery.dart';
import 'package:jhentai/src/model/gallery_metadata.dart';
import 'package:jhentai/src/model/search_config.dart';

import 'filter_test_util.dart';

void main() {
  setUpLog();

  final GalleryClientFilter tagFilter = GalleryClientFilter.fromSearchConfig(SearchConfig(keyword: 'female:yuri'));

  late List<List<int>> requests;
  late List<Duration> delays;
  late DateTime now;
  late Future<List<GalleryMetadata>> Function(List<int> gids) respond;

  GalleryTagEnricher buildEnricher({int cacheCapacity = 2000}) => GalleryTagEnricher(
        cacheCapacity: cacheCapacity,
        fetch: (batch) {
          requests.add(batch.map((e) => e.gid).toList());
          return respond(requests.last);
        },
        delay: (duration) async {
          delays.add(duration);
          now = now.add(duration);
        },
        now: () => now,
      );

  setUp(() {
    requests = [];
    delays = [];
    now = DateTime(2026);
    respond = (gids) async => gids.map((gid) => buildMetadata(gid, tags: ['female:yuri', 'language:chinese'], pageCount: 33)).toList();
  });

  List<Gallery> buildEmptyRows(int count, {int from = 1}) => List.generate(count, (i) => buildGallery(gid: from + i, pageCount: null));

  test('only requests rows without tags or with possibly truncated tags', () async {
    List<Gallery> galleries = [
      buildGallery(gid: 1),
      buildGallery(gid: 2, tags: List.generate(11, (i) => 'female:tag$i')),
      buildGallery(gid: 3, tags: [...List.generate(6, (i) => 'female:tag$i'), ...List.generate(6, (i) => 'male:tag$i')]),
    ];

    expect(await buildEnricher().enrich(galleries, tagFilter), (complete: true, siteException: null));

    expect(requests, [
      [1, 3]
    ]);
    expect(galleries[2].tags.keys, ['female', 'language']);
    expect(galleries[2].tags['female']!.single.tagData.key, 'yuri');
    expect(galleries[2].pageCount, 20);
    expect(galleries[1].tags['female'], hasLength(11));
  });

  test('requests nothing if the filter needs no tags', () async {
    GalleryClientFilter filter = GalleryClientFilter.fromSearchConfig(SearchConfig(minimumRating: 4, includeMisc: false));
    await buildEnricher().enrich(buildEmptyRows(3), filter);
    expect(requests, isEmpty);
  });

  test('requests rows without page count if the filter needs it', () async {
    GalleryClientFilter filter = GalleryClientFilter.fromSearchConfig(SearchConfig(pageAtMost: 10));
    List<Gallery> galleries = [buildGallery(gid: 1, pageCount: null), buildGallery(gid: 2, pageCount: 5)];
    await buildEnricher().enrich(galleries, filter);

    expect(requests, [
      [1]
    ]);
    expect(galleries.map((g) => g.pageCount), [33, 5]);
  });

  test('splits into chunks of 25 and cools down after 4 requests, across calls too', () async {
    GalleryTagEnricher enricher = buildEnricher();

    await enricher.enrich(buildEmptyRows(60), tagFilter);
    expect(requests.map((r) => r.length), [25, 25, 10]);
    expect(delays, isEmpty);

    await enricher.enrich(buildEmptyRows(50, from: 100), tagFilter);
    expect(requests, hasLength(5));
    expect(delays, [const Duration(seconds: 5)]);

    now = now.add(const Duration(seconds: 5));
    await enricher.enrich(buildEmptyRows(100, from: 200), tagFilter);
    expect(requests, hasLength(9));
    expect(delays, hasLength(1));
  });

  test('caches by gid and evicts the least recently used', () async {
    GalleryTagEnricher enricher = buildEnricher(cacheCapacity: 2);

    await enricher.enrich(buildEmptyRows(2), tagFilter);
    List<Gallery> again = buildEmptyRows(1);
    await enricher.enrich(again, tagFilter);
    expect(requests, hasLength(1));
    expect(again.single.tags['female']!.single.tagData.key, 'yuri');
    expect(again.single.pageCount, 33);

    /// 2 is evicted, not 1
    await enricher.enrich(buildEmptyRows(1, from: 3), tagFilter);
    await enricher.enrich(buildEmptyRows(1), tagFilter);
    expect(requests, hasLength(2));
    await enricher.enrich(buildEmptyRows(1, from: 2), tagFilter);
    expect(requests.last, [2]);
  });

  test('keeps the watched tag colors of the row', () async {
    Gallery gallery = buildGallery(tags: ['female:yuri', ...List.generate(11, (i) => 'male:tag$i')]);
    gallery.tags['female']!.first.backgroundColor = const Color(0xFF112233);
    await buildEnricher().enrich([gallery], tagFilter);

    expect(gallery.tags['female']!.single.backgroundColor, const Color(0xFF112233));
    expect(gallery.tags['male'], isNull);
  });

  test('an ordinary failure keeps the row and goes on with the next chunk', () async {
    respond = (gids) async => gids.contains(1) ? throw const FormatException('bad') : gids.map((gid) => buildMetadata(gid, tags: ['a:b'])).toList();
    List<Gallery> galleries = buildEmptyRows(30);

    expect(await buildEnricher().enrich(galleries, tagFilter), (complete: false, siteException: null));
    expect(requests, hasLength(2));
    expect(galleries.first.tags, isEmpty);
    expect(galleries.last.tags, isNotEmpty);
  });

  test('stops once the site refuses', () async {
    EHSiteException banned = EHSiteException(type: EHSiteExceptionType.banned, message: 'banned');
    respond = (gids) async => throw banned;

    expect(await buildEnricher().enrich(buildEmptyRows(60), tagFilter), (complete: false, siteException: banned));
    expect(requests, hasLength(1));
  });

  test('stops once cancelled', () async {
    await buildEnricher().enrich(buildEmptyRows(60), tagFilter, isCancelled: () => requests.length == 1);
    expect(requests, hasLength(1));
  });
}
