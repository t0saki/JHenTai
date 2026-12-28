import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/fork/recommend/rec_gallery_convert.dart';
import 'package:jhentai/src/fork/recommend/rec_item.dart';
import 'package:jhentai/src/model/gallery.dart';
import 'package:jhentai/src/setting/eh_setting.dart';
import 'package:jhentai/src/setting/site_setting.dart';

import 'rec_test_util.dart';

void main() {
  tearDown(() {
    ehSetting.site.value = 'EH';
    SiteSetting.preferJapaneseTitle.value = true;
  });

  RecGallery source({String titleJpn = '日本', String thumb = 'https://ehgt.org/a.webp'}) {
    return RecGallery(
      item: buildItem(
        12345,
        title: 'English',
        titleJpn: titleJpn,
        uploader: 'someone',
        posted: DateTime.utc(2026, 12, 28, 23, 5).millisecondsSinceEpoch ~/ 1000,
        pages: 24,
        tags: ['language:translated', 'language:chinese', 'female:a:b', 'artist:x', 'female:c'],
      ),
      rating: 4.5,
      thumb: thumb,
      fetchedAt: 1,
    );
  }

  test('fills everything a card shows', () {
    ehSetting.site.value = 'EX';
    Gallery gallery = recGallery2Gallery(source());

    expect(gallery.galleryUrl.url, 'https://exhentai.org/g/12345/token12345/');
    expect([gallery.title, gallery.category, gallery.uploader, gallery.language], ['日本', 'Doujinshi', 'someone', 'chinese']);
    expect([gallery.pageCount, gallery.rating, gallery.publishTime], [24, 4.5, '2026-12-28 23:05']);
    expect([gallery.cover.url, gallery.cover.width, gallery.isFavorite], ['https://ehgt.org/a.webp', null, false]);
    expect(gallery.tags.map((namespace, tags) => MapEntry(namespace, tags.map((tag) => tag.tagData.key).toList())), {
      'language': ['translated', 'chinese'],
      'female': ['a:b', 'c'],
      'artist': ['x'],
    });
  });

  test('title follows the account setting', () {
    expect(recGallery2Gallery(source(titleJpn: '')).title, 'English');
    SiteSetting.preferJapaneseTitle.value = false;
    expect(recGallery2Gallery(source()).title, 'English');
  });

  test('reads the cover size from old addresses', () {
    Gallery gallery = recGallery2Gallery(source(thumb: 'https://ehgt.org/87/e2/87e24175-1760553-1280-1798-png_250.jpg'));
    expect([gallery.cover.width, gallery.cover.height], [1280, 1798]);
  });
}
