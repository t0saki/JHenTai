import 'dart:collection';

import 'package:jhentai/src/database/database.dart';
import 'package:jhentai/src/exception/eh_site_exception.dart';
import 'package:jhentai/src/model/gallery.dart';
import 'package:jhentai/src/model/gallery_metadata.dart';
import 'package:jhentai/src/model/gallery_tag.dart';
import 'package:jhentai/src/network/eh_request.dart';
import 'package:jhentai/src/service/log.dart';
import 'package:jhentai/src/utils/eh_spider_parser.dart';

import 'gallery_client_filter.dart';

typedef GalleryMetadataFetcher = Future<List<GalleryMetadata>> Function(List<({int gid, String token})> batch);

/// [complete] is false if some requests failed and the galleries involved still carry what their list rows show.
/// [siteException] is set if the site refused us, no further request should be sent for now.
typedef GalleryTagEnrichResult = ({bool complete, EHSiteException? siteException});

GalleryTagEnricher galleryTagEnricher = GalleryTagEnricher(
  fetch: (batch) => ehRequest.requestGalleryMetadatas<List<GalleryMetadata>>(
    list: batch,
    parser: EHSpiderParser.galleryMetadataJson2GalleryMetadatas,
  ),
);

/// Completes tags and page counts through the gdata API for galleries whose list rows can't answer a filter
class GalleryTagEnricher {
  /// Compact rows show at most 12 tags, so a row with that many may be truncated
  static const int truncatedTagCount = 12;

  /// Limits of the gdata API, see https://ehwiki.org/wiki/API
  static const int batchSize = 25;
  static const int maxRequestsInBurst = 4;
  static const Duration burstCooldown = Duration(seconds: 5);

  final GalleryMetadataFetcher fetch;
  final int cacheCapacity;
  final Future<void> Function(Duration) _delay;
  final DateTime Function() _now;

  /// gid => metadata, the least recently used comes first
  final LinkedHashMap<int, ({Map<String, List<String>> tags, int? pageCount})> _cache = LinkedHashMap();

  int _requestsInBurst = 0;
  DateTime? _lastRequestTime;

  GalleryTagEnricher({
    required this.fetch,
    this.cacheCapacity = 2000,
    Future<void> Function(Duration)? delay,
    DateTime Function()? now,
  })  : _delay = delay ?? Future.delayed,
        _now = now ?? DateTime.now;

  static bool needsEnrichment(Gallery gallery, GalleryClientFilter filter) {
    if (filter.needsPageCount && gallery.pageCount == null) {
      return true;
    }
    if (!filter.needsTags) {
      return false;
    }
    int tagCount = gallery.tags.values.fold(0, (count, tags) => count + tags.length);
    return tagCount == 0 || tagCount >= truncatedTagCount;
  }

  /// Never throws. Pass only galleries that passed [GalleryClientFilter.passesCheapChecks].
  Future<GalleryTagEnrichResult> enrich(List<Gallery> galleries, GalleryClientFilter filter, {bool Function()? isCancelled}) async {
    List<Gallery> pending = [];
    for (Gallery gallery in galleries.where((g) => needsEnrichment(g, filter))) {
      if (!_applyCache(gallery)) {
        pending.add(gallery);
      }
    }

    bool complete = true;
    for (int i = 0; i < pending.length; i += batchSize) {
      List<Gallery> batch = pending.skip(i).take(batchSize).toList();

      await _waitForRequestSlot();
      if (isCancelled?.call() ?? false) {
        return (complete: false, siteException: null);
      }

      try {
        List<GalleryMetadata> metadatas = await fetch(batch.map((g) => (gid: g.gid, token: g.token)).toList());
        metadatas.forEach(_addCache);
        batch.forEach(_applyCache);
      } on EHSiteException catch (e) {
        log.error('Fetch gallery tags for filter failed, stop', e.message);
        return (complete: false, siteException: e);
      } catch (e) {
        log.error('Fetch gallery tags for filter failed', e.toString());
        complete = false;
      }
    }
    return (complete: complete, siteException: null);
  }

  Future<void> _waitForRequestSlot() async {
    if (_lastRequestTime != null && _now().difference(_lastRequestTime!) >= burstCooldown) {
      _requestsInBurst = 0;
    }
    if (_requestsInBurst >= maxRequestsInBurst) {
      await _delay(burstCooldown);
      _requestsInBurst = 0;
    }
    _requestsInBurst++;
    _lastRequestTime = _now();
  }

  void _addCache(GalleryMetadata metadata) {
    int gid = metadata.galleryUrl.gid;
    _cache.remove(gid);
    _cache[gid] = (
      tags: metadata.tags.map((namespace, tags) => MapEntry(namespace, tags.map((tag) => tag.tagData.key).toList())),
      pageCount: metadata.pageCount > 0 ? metadata.pageCount : null,
    );
    while (_cache.length > cacheCapacity) {
      _cache.remove(_cache.keys.first);
    }
  }

  bool _applyCache(Gallery gallery) {
    ({Map<String, List<String>> tags, int? pageCount})? cached = _cache.remove(gallery.gid);
    if (cached == null) {
      return false;
    }
    _cache[gallery.gid] = cached;

    LinkedHashMap<String, List<GalleryTag>> rowTags = gallery.tags;
    gallery.tags = LinkedHashMap.of(
      cached.tags.map((namespace, keys) => MapEntry(namespace, keys.map((key) => _buildTag(rowTags, namespace, key)).toList())),
    );
    gallery.pageCount ??= cached.pageCount;
    return true;
  }

  /// Tags in list rows carry the colors of the user's watched tags, gdata doesn't
  GalleryTag _buildTag(LinkedHashMap<String, List<GalleryTag>> rowTags, String namespace, String key) {
    for (GalleryTag tag in rowTags[namespace] ?? const []) {
      if (tag.tagData.key == key) {
        return tag;
      }
    }
    return GalleryTag(tagData: TagData(namespace: namespace, key: key));
  }
}
