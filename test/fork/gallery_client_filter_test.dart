import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/database/database.dart';
import 'package:jhentai/src/fork/filter/gallery_client_filter.dart';
import 'package:jhentai/src/model/gallery.dart';
import 'package:jhentai/src/model/search_config.dart';

import 'filter_test_util.dart';

bool matches(SearchConfig config, Gallery gallery) => GalleryClientFilter.fromSearchConfig(config).matches(gallery);

bool matchesKeyword(String keyword, Gallery gallery) => matches(SearchConfig(keyword: keyword), gallery);

void main() {
  test('default config and blank keywords are inactive', () {
    for (SearchConfig config in [SearchConfig(), SearchConfig(keyword: ' - ~ "" female: ', tags: [])]) {
      GalleryClientFilter filter = GalleryClientFilter.fromSearchConfig(config);
      expect(filter.isActive, isFalse);
      expect(filter.needsTags, isFalse);
      expect(filter.matches(buildGallery()), isTrue);
    }
  });

  test('isActive and needsTags', () {
    GalleryClientFilter of(SearchConfig config) => GalleryClientFilter.fromSearchConfig(config);

    for (SearchConfig config in [SearchConfig(includeMisc: false), SearchConfig(minimumRating: 2), SearchConfig(pageAtMost: 5)]) {
      expect(of(config).isActive, isTrue);
      expect(of(config).needsTags, isFalse);
    }
    for (SearchConfig config in [
      SearchConfig(language: 'chinese'),
      SearchConfig(keyword: 'abc'),
      SearchConfig(tags: [const TagData(namespace: 'female', key: 'yuri')]),
    ]) {
      expect(of(config).isActive, isTrue);
      expect(of(config).needsTags, isTrue);
    }
  });

  group('categories', () {
    test('each flag controls its category', () {
      Map<String, SearchConfig> excluding = {
        'Doujinshi': SearchConfig(includeDoujinshi: false),
        'Manga': SearchConfig(includeManga: false),
        'Artist CG': SearchConfig(includeArtistCG: false),
        'Game CG': SearchConfig(includeGameCg: false),
        'Western': SearchConfig(includeWestern: false),
        'Non-H': SearchConfig(includeNonH: false),
        'Image Set': SearchConfig(includeImageSet: false),
        'Cosplay': SearchConfig(includeCosplay: false),
        'Asian Porn': SearchConfig(includeAsianPorn: false),
        'Misc': SearchConfig(includeMisc: false),
      };

      excluding.forEach((excluded, config) {
        for (String category in excluding.keys) {
          expect(matches(config, buildGallery(category: category)), category != excluded, reason: '$category while excluding $excluded');
        }
      });
    });

    test('unknown categories pass', () {
      SearchConfig config = SearchConfig()..disableAllCategories();
      expect(matches(config, buildGallery(category: 'Private')), isTrue);
      expect(matches(config, buildGallery(category: '')), isTrue);
      expect(matches(config, buildGallery(category: 'Misc')), isFalse);
    });
  });

  test('rating compares the half-star value in list rows', () {
    expect(matches(SearchConfig(minimumRating: 4), buildGallery(rating: 3.5)), isFalse);
    expect(matches(SearchConfig(minimumRating: 4), buildGallery(rating: 4)), isTrue);
    expect(matches(SearchConfig(minimumRating: 5), buildGallery(rating: 4.5)), isFalse);
    expect(matches(SearchConfig(minimumRating: 5), buildGallery(rating: 5)), isTrue);
    expect(matches(SearchConfig(minimumRating: 1), buildGallery(rating: 0)), isTrue);
  });

  test('page range', () {
    SearchConfig config = SearchConfig(pageAtLeast: 10, pageAtMost: 30);
    expect(matches(config, buildGallery(pageCount: 9)), isFalse);
    expect(matches(config, buildGallery(pageCount: 10)), isTrue);
    expect(matches(config, buildGallery(pageCount: 30)), isTrue);
    expect(matches(config, buildGallery(pageCount: 31)), isFalse);
    expect(matches(config, buildGallery(pageCount: null)), isTrue);

    /// max below min is dropped, as in search params
    expect(matches(SearchConfig(pageAtLeast: 10, pageAtMost: 5), buildGallery(pageCount: 100)), isTrue);
  });

  test('language looks at all language tags', () {
    Gallery chinese = buildGallery(tags: ['language:translated', 'language:chinese']);
    Gallery rewrite = buildGallery(tags: ['language:translated', 'language:rewrite']);
    Gallery bilingual = buildGallery(tags: ['language:english', 'language:chinese']);
    Gallery untagged = buildGallery(tags: ['female:yuri'])..language = 'english';
    Gallery japanese = buildGallery(tags: ['language:japanese']);

    expect(matches(SearchConfig(language: 'chinese'), chinese), isTrue);
    expect(matches(SearchConfig(language: 'chinese'), bilingual), isTrue);
    expect(matches(SearchConfig(language: 'chinese'), untagged), isFalse);
    expect(matches(SearchConfig(language: 'english'), chinese), isFalse);

    expect(matches(SearchConfig(language: 'japanese'), untagged), isTrue);
    expect(matches(SearchConfig(language: 'japanese'), rewrite), isTrue);
    expect(matches(SearchConfig(language: 'japanese'), japanese), isTrue);
    expect(matches(SearchConfig(language: 'japanese'), chinese), isFalse);
  });

  group('terms', () {
    Gallery gallery = buildGallery(
      title: '[Circle] Re:Zero Summer Book',
      tags: ['female:big breasts', 'female:yuri', 'artist:some one', 'cosplayer:nana', 'other:full color'],
    );

    test('all includes must match, any exclude rejects', () {
      expect(matchesKeyword('female:yuri artist:some', gallery), isTrue);
      expect(matchesKeyword('female:yuri artist:other', gallery), isFalse);
      expect(matchesKeyword('female:yuri -artist:some', gallery), isFalse);
      expect(matchesKeyword('-female:netorare -male:yuri', gallery), isTrue);
    });

    test('start of any word by default, whole key with a trailing dollar', () {
      expect(matchesKeyword('female:big', gallery), isTrue);
      expect(matchesKeyword('female:breasts', gallery), isTrue);
      expect(matchesKeyword('female:brea', gallery), isTrue);
      expect(matchesKeyword('female:reasts', gallery), isFalse);
      expect(matchesKeyword('female:"g breasts"', gallery), isFalse);
      expect(matchesKeyword('-female:breasts', gallery), isFalse);
      expect(matchesKeyword(r'female:breasts$', gallery), isFalse);
      expect(matchesKeyword(r'female:big$', gallery), isFalse);
      expect(matchesKeyword(r'female:"big breasts$"', gallery), isTrue);
      expect(matchesKeyword(r'female:"big breasts"$', gallery), isTrue);
      expect(matchesKeyword(r'-female:yur$', gallery), isTrue);
      expect(matchesKeyword('-female:yur', gallery), isFalse);
    });

    test('namespace abbreviations, ignoring case', () {
      expect(matchesKeyword('f:yuri', gallery), isTrue);
      expect(matchesKeyword('A:Some', gallery), isTrue);
      expect(matchesKeyword('cos:nana', gallery), isTrue);
      expect(matchesKeyword('m:yuri', gallery), isFalse);
    });

    test('quoted multi-word terms', () {
      expect(matchesKeyword('female:"big breasts"', gallery), isTrue);
      expect(matchesKeyword('-female:"big breasts"', gallery), isFalse);
      expect(matchesKeyword('"summer book"', gallery), isTrue);
      expect(matchesKeyword('"book summer"', gallery), isFalse);
      expect(matchesKeyword('"summer book', gallery), isTrue);
      expect(matchesKeyword('"-summer"', gallery), isFalse);
    });

    test('at least one of the or-terms must match', () {
      expect(matchesKeyword('~female:netorare ~female:yuri', gallery), isTrue);
      expect(matchesKeyword('~female:netorare ~male:yaoi', gallery), isFalse);
      expect(matchesKeyword('~female:yuri artist:other', gallery), isFalse);
      expect(matchesKeyword('~female:yuri ~male:yaoi -other:full', gallery), isFalse);
    });

    test('terms without namespace match title and tags', () {
      expect(matchesKeyword('ZERO', gallery), isTrue);
      expect(matchesKeyword('re:zero', gallery), isTrue);
      expect(matchesKeyword('yuri', gallery), isTrue);
      expect(matchesKeyword('breasts', gallery), isTrue);
      expect(matchesKeyword('reasts', gallery), isFalse);
      expect(matchesKeyword(r'big$', gallery), isFalse);
      expect(matchesKeyword('-summer', gallery), isFalse);
    });

    test('a trailing dollar without namespace only finds whole tags, never titles', () {
      expect(matchesKeyword('summer', gallery), isTrue);
      expect(matchesKeyword(r'summer$', gallery), isFalse);
      expect(matchesKeyword(r'-summer$', gallery), isTrue);
      expect(matchesKeyword(r'yuri$', gallery), isTrue);
      expect(matchesKeyword(r'"big breasts$"', gallery), isTrue);
      expect(matchesKeyword(r'breasts$', gallery), isFalse);
    });

    test('terms without namespace match anywhere in a title but not in the middle of a tag, as the site does', () {
      Gallery strawberry = buildGallery(title: 'Strawberry', tags: ['character:asuka']);
      expect(matchesKeyword('berry', strawberry), isTrue);
      expect(matchesKeyword('-berry', strawberry), isFalse);
      expect(matchesKeyword('suka', strawberry), isFalse);
    });

    test('trailing wildcards', () {
      expect(matchesKeyword('female:big*', gallery), isTrue);
      expect(matchesKeyword('-female:big%', gallery), isFalse);
      expect(matchesKeyword('female:"big br*"', gallery), isTrue);
      expect(matchesKeyword('zer*', gallery), isTrue);
      expect(GalleryClientFilter.fromSearchConfig(SearchConfig(keyword: '* female:%')).isActive, isFalse);
    });

    test('alternate namespace names of the site', () {
      Gallery tagged = buildGallery(tags: ['character:asuka', 'group:abc', 'language:chinese', 'parody:eva']);
      for (String keyword in ['char:asuka', 'circle:abc', 'lang:chinese', 'series:eva']) {
        expect(matchesKeyword(keyword, tagged), isTrue, reason: keyword);
        expect(matchesKeyword('-$keyword', tagged), isFalse, reason: keyword);
      }
    });

    test('title and uploader qualifiers need no tags', () {
      Gallery uploaded = buildGallery(title: 'Maid', uploader: 'Bob', tags: ['female:yuri']);
      expect(matchesKeyword('title:maid', uploaded), isTrue);
      expect(matchesKeyword('-title:maid', uploaded), isFalse);
      expect(matchesKeyword('title:yuri', uploaded), isFalse);
      expect(matchesKeyword('uploader:bob', uploaded), isTrue);
      expect(matchesKeyword('-uploader:bob', uploaded), isFalse);
      expect(matchesKeyword('uploader:bo', uploaded), isFalse);
      expect(matchesKeyword('uploader:bo*', uploaded), isTrue);
      expect(matchesKeyword('uploader:bob', gallery), isFalse);
      expect(matchesKeyword('-uploader:bob', gallery), isTrue);

      GalleryClientFilter filter = GalleryClientFilter.fromSearchConfig(SearchConfig(keyword: 'title:maid uploader:bob'));
      expect(filter.isActive, isTrue);
      expect(filter.needsTags, isFalse);
      expect(filter.needsTagTranslation, isFalse);
    });

    test('terms without namespace match translated names', () {
      Gallery translated = buildGallery();
      translated.tags = buildTags(['female:big breasts']);
      translated.tags['female']!.first.tagData = const TagData(namespace: 'female', key: 'big breasts', translatedNamespace: '女性', tagName: '巨乳');

      expect(GalleryClientFilter.fromSearchConfig(SearchConfig(keyword: '巨乳')).needsTagTranslation, isTrue);
      expect(GalleryClientFilter.fromSearchConfig(SearchConfig(keyword: 'female:big')).needsTagTranslation, isFalse);
      expect(matchesKeyword('巨', translated), isTrue);
      expect(matchesKeyword('-巨乳', translated), isFalse);
      expect(matchesKeyword('百合', translated), isFalse);
    });

    test('tags of the config: suggestions are exact, manual input is parsed', () {
      expect(matches(SearchConfig(tags: [const TagData(namespace: 'female', key: 'big breasts')]), gallery), isTrue);
      expect(matches(SearchConfig(tags: [const TagData(namespace: 'female', key: 'big')]), gallery), isFalse);
      expect(matches(SearchConfig(tags: [const TagData(namespace: '-female', key: 'big breasts')]), gallery), isFalse);
      expect(matches(SearchConfig(tags: [const TagData(namespace: '-female', key: 'big')]), gallery), isTrue);
      expect(matches(SearchConfig(tags: [const TagData(namespace: '', key: 'f:big -male:yaoi')]), gallery), isTrue);
      expect(matches(SearchConfig(tags: [const TagData(namespace: '', key: '-yuri')]), gallery), isFalse);
      expect(matches(SearchConfig(keyword: 'zero', tags: [const TagData(namespace: '', key: 'winter')]), gallery), isFalse);
    });
  });
}
