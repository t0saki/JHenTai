import 'dart:collection';

import 'package:collection/collection.dart';
import 'package:get/get.dart';
import 'package:intl/intl.dart';
import 'package:jhentai/src/database/database.dart';
import 'package:jhentai/src/fork/recommend/rec_item.dart';
import 'package:jhentai/src/model/gallery.dart';
import 'package:jhentai/src/model/gallery_image.dart';
import 'package:jhentai/src/model/gallery_tag.dart';
import 'package:jhentai/src/model/gallery_url.dart';
import 'package:jhentai/src/setting/eh_setting.dart';
import 'package:jhentai/src/setting/site_setting.dart';

final RegExp _coverSize = RegExp(r'-(\d+)-(\d+)-\w+_(?:l|250|300)\.\w+$');

/// A new object each time, the list may modify it. Tags aren't translated yet, like those of a freshly parsed page.
Gallery recGallery2Gallery(RecGallery gallery) {
  RecItem item = gallery.item;
  RegExpMatch? coverSize = _coverSize.firstMatch(gallery.thumb);
  List<GalleryTag> tags = [
    for (String tag in item.tags)
      GalleryTag(tagData: TagData(namespace: tag.substring(0, tag.indexOf(':')), key: tag.substring(tag.indexOf(':') + 1))),
  ];

  return Gallery(
    galleryUrl: GalleryUrl(isEH: ehSetting.site.value == 'EH', gid: item.gid, token: item.token),
    title: SiteSetting.preferJapaneseTitle.isTrue && item.titleJpn.isNotEmpty ? item.titleJpn : item.title,
    category: item.category,
    cover: GalleryImage(
      url: gallery.thumb,
      width: double.tryParse(coverSize?.group(1) ?? ''),
      height: double.tryParse(coverSize?.group(2) ?? ''),
    ),
    pageCount: item.pages > 0 ? item.pages : null,
    rating: gallery.rating,
    hasRated: false,
    language: tags
        .map((tag) => tag.tagData)
        .firstWhereOrNull((tag) => tag.namespace == 'language' && tag.key != 'translated' && tag.key != 'rewrite')
        ?.key,
    uploader: item.uploader,

    /// UTC, like on the site
    publishTime: DateFormat('yyyy-MM-dd HH:mm', 'en_US').format(DateTime.fromMillisecondsSinceEpoch(item.posted * 1000, isUtc: true)),
    isExpunged: false,
    tags: LinkedHashMap.of(tags.groupListsBy((tag) => tag.tagData.namespace)),
  );
}
