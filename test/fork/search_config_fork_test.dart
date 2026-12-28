import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/consts/eh_consts.dart';
import 'package:jhentai/src/database/database.dart';
import 'package:jhentai/src/model/search_config.dart';
import 'package:jhentai/src/service/tag_translation_service.dart';
import 'package:jhentai/src/widget/eh_search_config_dialog.dart';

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
