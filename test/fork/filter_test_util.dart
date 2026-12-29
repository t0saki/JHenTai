import 'dart:collection';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/database/database.dart';
import 'package:jhentai/src/enum/config_enum.dart';
import 'package:jhentai/src/model/gallery.dart';
import 'package:jhentai/src/model/gallery_image.dart';
import 'package:jhentai/src/model/gallery_metadata.dart';
import 'package:jhentai/src/model/gallery_tag.dart';
import 'package:jhentai/src/model/gallery_url.dart';
import 'package:jhentai/src/service/local_block_rule_service.dart';
import 'package:jhentai/src/service/local_config_service.dart';
import 'package:jhentai/src/service/log.dart';
import 'package:jhentai/src/service/path_service.dart';
import 'package:path/path.dart' as p;

/// [tags]: eg: female:big breasts
LinkedHashMap<String, List<GalleryTag>> buildTags(Iterable<String> tags) {
  LinkedHashMap<String, List<GalleryTag>> result = LinkedHashMap();
  for (String tag in tags) {
    int index = tag.indexOf(':');
    TagData tagData = TagData(namespace: tag.substring(0, index), key: tag.substring(index + 1));
    result.putIfAbsent(tagData.namespace, () => []).add(GalleryTag(tagData: tagData));
  }
  return result;
}

Gallery buildGallery({
  int gid = 1,
  String title = 'Sample Title',
  String category = 'Doujinshi',
  double rating = 4.5,
  int? pageCount = 20,
  String? uploader,
  Iterable<String> tags = const [],
}) {
  return Gallery(
    galleryUrl: GalleryUrl(isEH: true, gid: gid, token: 'a' * 10),
    title: title,
    category: category,
    cover: GalleryImage(url: ''),
    pageCount: pageCount,
    rating: rating,
    hasRated: false,
    uploader: uploader,
    publishTime: '2026-12-28 00:00',
    isExpunged: false,
    tags: buildTags(tags),
  );
}

GalleryMetadata buildMetadata(int gid, {Iterable<String> tags = const [], int pageCount = 20}) {
  return GalleryMetadata(
    galleryUrl: GalleryUrl(isEH: true, gid: gid, token: 'a' * 10),
    title: '',
    japaneseTitle: '',
    category: '',
    cover: GalleryImage(url: ''),
    pageCount: pageCount,
    rating: 0,
    language: 'Japanese',
    publishTime: '',
    isExpunged: false,
    size: '',
    torrentCount: 0,
    tags: buildTags(tags),
  );
}

class InMemoryLocalConfigService extends LocalConfigService {
  final Map<(ConfigEnum, String), String> values = {};

  @override
  Future<int> write({required ConfigEnum configKey, String subConfigKey = LocalConfigService.defaultSubConfigKey, required String value}) async {
    values[(configKey, subConfigKey)] = value;
    return 1;
  }

  @override
  Future<String?> read({required ConfigEnum configKey, String subConfigKey = LocalConfigService.defaultSubConfigKey}) async =>
      values[(configKey, subConfigKey)];

  @override
  Future<bool> delete({required ConfigEnum configKey, String subConfigKey = LocalConfigService.defaultSubConfigKey}) async =>
      values.remove((configKey, subConfigKey)) != null;
}

class NoLocalBlockRuleService extends LocalBlockRuleService {
  @override
  Future<List<T>> executeRules<T>(List<T> items) async => items;
}

/// Replaces the services a list page reads from the database for every test
void setUpWithoutDatabase() {
  LocalConfigService originalLocalConfig = localConfigService;
  LocalBlockRuleService originalLocalBlockRule = localBlockRuleService;
  setUp(() {
    localConfigService = InMemoryLocalConfigService();
    localBlockRuleService = NoLocalBlockRuleService();
  });
  tearDown(() {
    localConfigService = originalLocalConfig;
    localBlockRuleService = originalLocalBlockRule;
  });
}

/// Lets [log] write into a temporary directory
void setUpLog() {
  late Directory root;

  setUp(() {
    root = Directory.systemTemp.createTempSync('jhentai_filter_test_');
    Directory(p.join(root.path, 'logs')).createSync();
    pathService.appSupportDir = root;
    pathService.appDocDir = root;
    log.logDirPath = null;
  });

  tearDown(() async {
    /// logs are written asynchronously
    await Future.delayed(const Duration(milliseconds: 20));
    if (log.logDirPath != null) {
      await log.clear();
    }
    log.logDirPath = null;
    if (root.existsSync()) {
      root.deleteSync(recursive: true);
    }
  });
}
