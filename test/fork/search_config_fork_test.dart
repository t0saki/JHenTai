import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:jhentai/src/consts/eh_consts.dart';
import 'package:jhentai/src/database/database.dart';
import 'package:jhentai/src/fork/filter/suggestion_term.dart';
import 'package:jhentai/src/l18n/locale_text.dart';
import 'package:jhentai/src/model/eh_raw_tag.dart';
import 'package:jhentai/src/model/search_config.dart';
import 'package:jhentai/src/network/eh_request.dart';
import 'package:jhentai/src/service/tag_translation_service.dart';
import 'package:jhentai/src/utils/eh_spider_parser.dart';
import 'package:jhentai/src/widget/eh_search_config_dialog.dart';

import 'filter_test_util.dart';

class _FakeEHRequest extends EHRequest {
  final List<String> suggestionKeywords = [];

  @override
  Future<T> requestTagSuggestion<T>(String keyword, HtmlParser<T> parser) async {
    suggestionKeywords.add(keyword);
    return [EHRawTag(namespace: 'female', key: 'big breasts')] as T;
  }
}

SearchConfig buildConfig(SearchType type) => SearchConfig(
      searchType: type,
      includeManga: false,
      includeWestern: false,
      keyword: 'abc',
      tags: [const TagData(namespace: 'female', key: 'big breasts'), const TagData(namespace: '', key: '-male:yaoi')],
      language: 'chinese',
      onlySearchExpungedGalleries: true,
      onlyShowGalleriesWithTorrents: true,
      pageAtLeast: 10,
      pageAtMost: 100,
      minimumRating: 4,
      disableFilterForLanguage: true,
      disableFilterForUploader: true,
      disableFilterForTags: true,
      searchFavoriteCategoryIndex: 3,
    );

void main() {
  setUpLog();

  const String fSearch = r'abc female:"big breasts$" -male:yaoi language:"chinese"';

  test('persisted enum indexes are stable and ranklist is last', () {
    expect(SearchType.gallery.index, 0);
    expect(SearchType.popular.index, 1);
    expect(SearchType.favorite.index, 2);
    expect(SearchType.watched.index, 3);
    expect(SearchType.history.index, 4);
    expect(SearchType.ranklist.index, 5);
    expect(SearchType.values.last, SearchType.ranklist);
  });

  test('gallery, watched, favorite and history params are the same as upstream', () {
    const Map<String, dynamic> full = {
      'f_search': fSearch,
      'f_cats': 516,
      'f_sh': 'on',
      'f_sto': 'on',
      'f_spf': 10,
      'f_spt': 100,
      'f_srdd': 4,
      'f_sfl': 'on',
      'f_sfu': 'on',
      'f_sft': 'on',
    };
    expect(buildConfig(SearchType.gallery).toQueryParameters(), full);
    expect(buildConfig(SearchType.watched).toQueryParameters(), full);
    expect(buildConfig(SearchType.favorite).toQueryParameters(), {'f_search': fSearch, 'favcat': 3});
    expect(buildConfig(SearchType.history).toQueryParameters(), {'f_search': fSearch});
    expect(SearchConfig().toQueryParameters(), {'f_cats': 0});
  });

  test('popular only sends f_cats, and only if a category is excluded', () {
    expect(buildConfig(SearchType.popular).toQueryParameters(), {'f_cats': 516});
    expect(SearchConfig(searchType: SearchType.popular, keyword: 'abc', language: 'chinese').toQueryParameters(), isEmpty);
  });

  test('ranklist sends nothing', () {
    expect(buildConfig(SearchType.ranklist).toQueryParameters(), isEmpty);
    expect(SearchConfig(searchType: SearchType.ranklist).toPath(), EHConsts.ERanklist);
  });

  test('ranklist config survives persistence', () {
    SearchConfig config = SearchConfig.fromJson(jsonDecode(jsonEncode(buildConfig(SearchType.ranklist))));
    expect(config.searchType, SearchType.ranklist);
    expect(config.toString(), buildConfig(SearchType.ranklist).toString());
  });

  test('the term to suggest for', () {
    expect(findSuggestionTerm('big'), (start: 0, operator: null, text: 'big'));
    expect(findSuggestionTerm('big bre'), (start: 4, operator: null, text: 'bre'));
    expect(findSuggestionTerm('-big'), (start: 0, operator: '-', text: 'big'));
    expect(findSuggestionTerm('-big bre'), (start: 0, operator: '-', text: 'big bre'));
    expect(findSuggestionTerm('yuri ~big bre'), (start: 5, operator: '~', text: 'big bre'));
    expect(findSuggestionTerm('-yuri -big bre'), (start: 6, operator: '-', text: 'big bre'));
    expect(findSuggestionTerm('-female:"big bre'), (start: 0, operator: '-', text: 'female:big bre'));
    expect(findSuggestionTerm('-"big breasts" yu'), (start: 15, operator: null, text: 'yu'));
    expect(findSuggestionTerm('non-h'), (start: 0, operator: null, text: 'non-h'));
    expect(findSuggestionTerm('-'), (start: 0, operator: '-', text: ''));
    expect(findSuggestionTerm(''), (start: 0, operator: null, text: ''));
  });

  for ((String, String, String) expected in [
    ('-big', 'big', r'-female:"big breasts$"'),
    ('-big bre', 'big bre', r'-female:"big breasts$"'),
    ('big', 'big', r'female:"big breasts$"'),
  ]) {
    testWidgets('tapping a suggestion for "${expected.$1}" in the dialog', (tester) async {
      EHRequest original = ehRequest;
      _FakeEHRequest request = _FakeEHRequest();
      ehRequest = request;
      addTearDown(() => ehRequest = original);

      await tester.pumpWidget(GetMaterialApp(translations: LocaleText(), locale: const Locale('zh', 'CN'), home: const Scaffold()));
      Future<dynamic> result = Get.dialog(
        EHSearchConfigDialog(type: EHSearchConfigDialogType.filter, searchConfig: SearchConfig(searchType: SearchType.gallery)),
      );
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField).first, expected.$1);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      expect(request.suggestionKeywords, [expected.$2]);

      await tester.tap(find.descendant(of: find.byType(SearchSuggestionList), matching: find.byType(ListTile)));
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.check));
      await tester.pumpAndSettle();

      SearchConfig config = (await result)['searchConfig'];
      expect(config.toQueryParameters()['f_search'].trim(), expected.$3);
    });
  }

  test('tapping a suggestion keeps the operator of the term', () {
    TagAutoCompletionMatch match(String? operator) => (
          searchText: '',
          matchStart: 0,
          matchEnd: 0,
          tagData: const TagData(namespace: 'female', key: 'big breasts', translatedNamespace: '女性', tagName: '巨乳'),
          operator: operator,
          namespaceMatch: null,
          translatedNamespaceMatch: null,
          keyMatch: null,
          tagNameMatch: null,
          score: 0,
        );

    SearchConfig excluded = SearchConfig(tags: [tagDataWithOperator(match('-'))]);
    expect(excluded.toQueryParameters()['f_search'], r'-female:"big breasts$"');
    expect(excluded.computeTagKeywords(withTranslation: true, separator: ' '), '-女性:巨乳');
    expect(SearchConfig(tags: [tagDataWithOperator(match(null))]).toQueryParameters()['f_search'], r'female:"big breasts$"');
  });
}
