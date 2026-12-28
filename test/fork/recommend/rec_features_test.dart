import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/fork/recommend/rec_features.dart';
import 'package:jhentai/src/fork/recommend/rec_item.dart';

import 'rec_test_util.dart';

List<String> tokens(String title, [String titleJpn = '']) =>
    extractFeatures(buildItem(1, category: '', title: title, titleJpn: titleJpn)).map((f) => f.substring(2)).toList();

void main() {
  test('all kinds of features', () {
    RecItem item = buildItem(
      1,
      title: '(C107) [Circle] Name [Chinese]',
      category: 'Artist CG',
      uploader: 'Some One',
      pages: 30,
      tags: ['female:big breasts', 'artist:x:y', 'language:chinese', 'reclass:manga', 'temp:odd', 'bare', 'female:'],
    );
    expect(extractFeatures(item), ['t:female:big breasts', 't:artist:x:y', 'k:artist cg', 'p:2', 'b:c107', 'b:circle', 'b:chinese', 'u:Some One']);
  });

  test('nothing known gives no features', () {
    expect(extractFeatures(buildItem(1, category: '', uploader: '')), isEmpty);
  });

  test('page buckets', () {
    expect([1, 10, 11, 20, 21, 30, 31, 50, 51, 100, 101, 200, 201, 5000].map(pageBucket), [0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6]);
    expect(extractFeatures(buildItem(1, category: '', pages: 1)), ['p:0']);
    expect(extractFeatures(buildItem(1, category: '', pages: 0)), isEmpty);
    expect(extractFeatures(buildItem(1, category: '', pages: -1)), isEmpty);
  });

  test('bracket tokens of every bracket type, in both titles', () {
    expect(tokens('[A b] (c) 【無修正】', '（ＤＬ版）'), ['a b', 'c', '無修正', 'dl版']);
  });

  test('tokens are trimmed, folded and de-duplicated', () {
    expect(tokens('[ Chinese ] (CHINESE)', '【Ｃｈｉｎｅｓｅ】[　]'), ['chinese']);
    expect(tokens('[ＡＩ　Ｇｅｎｅｒａｔｅｄ]'), ['ai generated']);
  });

  test('nested brackets end at the first closing one', () {
    expect(tokens('[Circle (Artist)] Title'), ['circle (artist']);
  });

  test('tokens are limited to 40 characters', () {
    expect(tokens('[${'a' * 40}]'), ['a' * 40]);
    expect(tokens('[${'a' * 41}]'), isEmpty);
    expect(tokens('[${'\u{20000}' * 40}]'), ['\u{20000}' * 40]);
    expect(tokens('[] [unclosed'), isEmpty);
  });

  test('escaped and plain titles give the same token', () {
    expect(tokens('[Tom &amp; Jerry&#039;s]'), tokens("[Tom & Jerry's]"));
    expect(tokens('[a &amp;lt; b]'), ['a &lt; b']);
  });

  test('background rows', () {
    RecItem item = RecItem.fromBackgroundJson(
        {'g': 5, 'c': 'Manga', 'n': 20, 'u': 'up', 't': 'T', 'j': 'J', 'p': 123, 'x': ['female:x', 'odd'], 'r': 3});
    expect(
      [item.gid, item.category, item.pages, item.uploader, item.title, item.titleJpn, item.posted, item.tags, item.rootGid],
      [5, 'Manga', 20, 'up', 'T', 'J', 123, ['female:x', 'temp:odd'], 3],
    );

    item = RecItem.fromBackgroundJson({'g': 5, 'c': 'Manga', 'n': 20, 't': 'T', 'p': 123, 'x': []});
    expect([item.uploader, item.titleJpn, item.rootGid], [null, '', null]);

    /// As in rows from gdata, or the feature would only exist on background rows
    item = RecItem.fromBackgroundJson({'g': 5, 'c': 'Manga', 'n': 20, 'u': '(Disowned)', 't': 'T', 'p': 123, 'x': []});
    expect(item.uploader, isNull);
    expect(extractFeatures(item).where((feature) => feature.startsWith('u:')), isEmpty);
  });
}
