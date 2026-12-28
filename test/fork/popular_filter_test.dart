import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:jhentai/src/database/database.dart';
import 'package:jhentai/src/fork/filter/gallery_tag_enricher.dart';
import 'package:jhentai/src/l18n/locale_text.dart';
import 'package:jhentai/src/model/gallery.dart';
import 'package:jhentai/src/model/gallery_page.dart';
import 'package:jhentai/src/model/search_config.dart';
import 'package:jhentai/src/pages/popular/popular_page_logic.dart';
import 'package:jhentai/src/service/local_block_rule_service.dart';
import 'package:jhentai/src/service/tag_translation_service.dart';
import 'package:jhentai/src/widget/eh_search_config_dialog.dart';
import 'package:jhentai/src/widget/loading_state_indicator.dart';

import 'filter_test_util.dart';

/// One page of 3 galleries in Minimal mode, the first is a Manga. gdata tells that only the second is yuri.
/// Uses the real [postHandleNewGalleries].
class _FakePopularPageLogic extends PopularPageLogic {
  Completer<void>? gate;
  int requestCount = 0;
  int metadataRequestCount = 0;

  late final GalleryTagEnricher enricher = GalleryTagEnricher(fetch: (batch) async {
    metadataRequestCount++;
    return batch.map((e) => buildMetadata(e.gid, tags: [e.gid == 2 ? 'female:yuri' : 'male:yaoi'], pageCount: e.gid * 10)).toList();
  });

  @override
  GalleryTagEnricher get tagEnricher => enricher;

  @override
  Future<GalleryPageInfo> getGalleryPage({String? prevGid, String? nextGid, DateTime? seek}) async {
    requestCount++;
    await gate?.future;
    return GalleryPageInfo(
      galleries: [
        buildGallery(gid: 1, category: 'Manga', pageCount: null),
        buildGallery(gid: 2, pageCount: null),
        buildGallery(gid: 3, pageCount: null),
      ],
    );
  }
}

class _FakeTagTranslationService extends TagTranslationService {
  @override
  bool get isReady => true;

  @override
  Future<TagData?> getTagTranslation(String namespace, String key) async {
    return key == 'yaoi' ? TagData(namespace: namespace, key: key, translatedNamespace: '男性', tagName: '男同') : null;
  }
}

/// Blocks gallery 3 and records what it was asked about
class _FakeLocalBlockRuleService extends LocalBlockRuleService {
  final List<List<(int gid, String? tagName)>> calls = [];

  @override
  Future<List<T>> executeRules<T>(List<T> items) async {
    List<Gallery> galleries = items.cast<Gallery>();
    calls.add(galleries.map((g) => (g.gid, g.tags.values.first.first.tagData.tagName)).toList());
    return items.where((item) => (item as Gallery).gid != 3).toList();
  }
}

void main() {
  setUpLog();
  setUpWithoutDatabase();

  late _FakePopularPageLogic logic;

  setUp(() => logic = _FakePopularPageLogic());

  List<int> gids() => logic.state.galleries.map((g) => g.gid).toList();

  SearchConfig config({String? keyword, bool includeManga = true, int? pageAtLeast}) =>
      SearchConfig(searchType: SearchType.popular, keyword: keyword, includeManga: includeManga, pageAtLeast: pageAtLeast);

  test('without filter nothing changes', () async {
    await logic.loadMore();
    expect(gids(), [1, 2, 3]);
    expect(logic.metadataRequestCount, 0);
    expect(logic.state.loadingState, LoadingState.noMore);
  });

  test('filters by tags and page count which list rows lack', () async {
    logic.state.searchConfig = config(keyword: 'female:yuri');
    await logic.loadMore();
    expect(gids(), [2]);
    expect(logic.state.galleries.single.tags.keys, ['female']);

    logic.state.searchConfig = config(pageAtLeast: 30);
    await logic.handleClearAndRefresh();
    expect(gids(), [3]);
  });

  test('ends in no data without placeholder if nothing matches', () async {
    logic.state.searchConfig = config(keyword: 'female:netorare');
    await logic.loadMore();
    expect(gids(), isEmpty);
    expect(logic.state.loadingState, LoadingState.noData);

    await logic.handleRefresh();
    expect(logic.state.loadingState, LoadingState.noData);
  });

  test('a filter applied while loading or refreshing takes effect', () async {
    for (Future<void> Function() load in [logic.loadMore, logic.handleRefresh]) {
      logic.state.searchConfig = config();
      logic.requestCount = 0;
      logic.gate = Completer();
      Future<void> first = load();
      logic.state.searchConfig = config(includeManga: false);
      await logic.handleClearAndRefresh();
      expect(logic.requestCount, 1);

      logic.gate!.complete();
      await first;
      expect(logic.requestCount, 2);
      expect(gids(), [2, 3]);
      expect(logic.state.loadingState, LoadingState.noMore);
      expect(logic.state.refreshState, LoadingState.idle);
    }
  });

  test('filters enriched tags by translated name, then applies block rules to what is left', () async {
    TagTranslationService originalTranslation = tagTranslationService;
    _FakeLocalBlockRuleService blockRule = _FakeLocalBlockRuleService();
    tagTranslationService = _FakeTagTranslationService();
    localBlockRuleService = blockRule;
    addTearDown(() => tagTranslationService = originalTranslation);

    logic.state.searchConfig = config(keyword: '男同');
    await logic.loadMore();
    expect(blockRule.calls, [
      [(1, '男同'), (3, '男同')],
    ]);
    expect(gids(), [1]);
  });

  group('dialog', () {
    Future<void> pumpDialog(WidgetTester tester, SearchType type) => tester.pumpWidget(GetMaterialApp(
          translations: LocaleText(),
          locale: const Locale('zh', 'CN'),
          home: Scaffold(body: EHSearchConfigDialog(type: EHSearchConfigDialogType.filter, searchConfig: SearchConfig(searchType: type))),
        ));

    for (SearchType type in [SearchType.popular, SearchType.ranklist, SearchType.gallery]) {
      testWidgets('$type', (tester) async {
        bool isClientFiltered = type != SearchType.gallery;
        await pumpDialog(tester, type);

        for (String key in ['language', 'pagesBetween', 'minimumRating', 'keyword']) {
          expect(find.text(key.tr, skipOffstage: false), findsOneWidget);
        }
        for (String key in ['onlySearchExpungedGalleries', 'onlyShowGalleriesWithTorrents', 'disableFilterForLanguage', 'disableFilterForTags']) {
          expect(find.text(key.tr, skipOffstage: false), isClientFiltered ? findsNothing : findsOneWidget);
        }
        expect(find.text('clientFilterHint'.tr, skipOffstage: false), isClientFiltered ? findsOneWidget : findsNothing);

        DropdownButton<String?> languages = tester.widget(find.byType(DropdownButton<String?>, skipOffstage: false));
        expect(languages.items!.any((item) => item.value == 'japanese'), isClientFiltered);
      });
    }
  });
}
