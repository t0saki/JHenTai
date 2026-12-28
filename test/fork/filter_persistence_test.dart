import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:jhentai/src/enum/config_enum.dart';
import 'package:jhentai/src/l18n/locale_text.dart';
import 'package:jhentai/src/model/search_config.dart';
import 'package:jhentai/src/pages/base/base_page_logic.dart';
import 'package:jhentai/src/pages/popular/popular_page_logic.dart';
import 'package:jhentai/src/pages/ranklist/ranklist_page_logic.dart';
import 'package:jhentai/src/service/local_config_service.dart';
import 'package:jhentai/src/widget/eh_search_config_dialog.dart';

import 'filter_test_util.dart';

/// Only the request is replaced, how the config is wired is what the page really does
class _FakeRanklistPageLogic extends RanklistPageLogic {
  @override
  Future<List<dynamic>> getGalleriesAndPageInfoByPage(int pageIndex) async {
    return [
      [buildGallery(gid: 1, category: 'Manga'), buildGallery(gid: 2, category: 'Misc')],
      1,
      null,
      null,
    ];
  }
}

void main() {
  setUpLog();
  setUpWithoutDatabase();
  tearDown(Get.reset);

  test('popular and ranklist persist their configs under separate keys', () {
    for ((BasePageLogic, String, SearchType) expected in [
      (PopularPageLogic(), 'PopularPageLogic', SearchType.popular),
      (RanklistPageLogic(), 'RanklistPageLogic', SearchType.ranklist),
    ]) {
      expect(expected.$1.useSearchConfig, isTrue);
      expect(expected.$1.searchConfigKey, expected.$2);
      expect(expected.$1.state.searchConfig.searchType, expected.$3);
    }
  });

  testWidgets('a ranklist filter applied in the dialog is saved, and restored before the first load', (tester) async {
    await tester.pumpWidget(GetMaterialApp(translations: LocaleText(), locale: const Locale('zh', 'CN'), home: const Scaffold()));

    RanklistPageLogic logic = _FakeRanklistPageLogic();
    logic.onInit();
    await tester.pump();
    expect(logic.state.galleries.map((g) => g.gid), [1, 2]);

    logic.handleTapFilterButton();
    await tester.pumpAndSettle();
    expect(find.text('clientFilterHint'.tr), findsOneWidget);
    await tester.tap(find.text('Misc'));
    await tester.tap(find.byIcon(Icons.check));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 2));
    expect(logic.state.galleries.map((g) => g.gid), [1]);

    Map<(ConfigEnum, String), String> saved = (localConfigService as InMemoryLocalConfigService).values;
    expect(saved.keys, [(ConfigEnum.searchConfig, 'RanklistPageLogic')]);
    expect(SearchConfig.fromJson(jsonDecode(saved.values.single)).searchType, SearchType.ranklist);

    RanklistPageLogic restarted = _FakeRanklistPageLogic();
    restarted.onInit();
    await tester.pump(const Duration(seconds: 2));
    expect(restarted.state.searchConfig.includeMisc, isFalse);
    expect(restarted.state.galleries.map((g) => g.gid), [1]);
    expect(find.byType(EHSearchConfigDialog), findsNothing);
  });
}
