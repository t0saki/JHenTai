import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/fork/l18n/fork_locale_text.dart';
import 'package:jhentai/src/l18n/en_US.dart';
import 'package:jhentai/src/l18n/ko_KR.dart';
import 'package:jhentai/src/l18n/locale_text.dart';
import 'package:jhentai/src/l18n/pt_BR.dart';
import 'package:jhentai/src/l18n/ru_RU.dart';
import 'package:jhentai/src/l18n/zh_CN.dart';
import 'package:jhentai/src/l18n/zh_TW.dart';

void main() {
  final Map<String, Map<String, String>> upstream = {
    'en_US': en_US.keys(),
    'zh_CN': zh_CN.keys(),
    'zh_TW': zh_TW.keys(),
    'pt_BR': pt_BR.keys(),
    'ko_KR': ko_KR.keys(),
    'ru_RU': ru_RU.keys(),
  };

  test('a locale overlays en_US and falls back to it for missing keys', () {
    const translations = {
      'en_US': {'a': 'A', 'b': 'B'},
      'zh_CN': {'a': '甲', 'b': '乙'},
      'zh_TW': {'a': '甲'},
    };

    expect(ForkLocaleText.overlay(translations, 'en_US'), {'a': 'A', 'b': 'B'});
    expect(ForkLocaleText.overlay(translations, 'zh_CN'), {'a': '甲', 'b': '乙'});
    expect(ForkLocaleText.overlay(translations, 'zh_TW'), {'a': '甲', 'b': 'B'});
    expect(ForkLocaleText.overlay(translations, 'ko_KR'), {'a': 'A', 'b': 'B'});
  });

  test('en_US and zh_CN define the same fork keys, other locales add none', () {
    final Set<String> enKeys = ForkLocaleText.translations['en_US']!.keys.toSet();

    expect(ForkLocaleText.translations['zh_CN']!.keys.toSet(), enKeys);
    for (final MapEntry<String, Map<String, String>> entry in ForkLocaleText.translations.entries) {
      expect(entry.value.keys.toSet().difference(enKeys), isEmpty, reason: '${entry.key} has fork keys missing in en_US');
    }
  });

  test('fork keys never shadow upstream keys', () {
    for (final MapEntry<String, Map<String, String>> entry in upstream.entries) {
      final Set<String> shadowed = ForkLocaleText.keysOf(entry.key).keys.toSet().intersection(entry.value.keys.toSet());
      expect(shadowed, isEmpty, reason: 'fork keys shadow upstream keys of ${entry.key}');
    }
  });

  test('LocaleText serves upstream and fork keys for every locale', () {
    final Map<String, Map<String, String>> merged = LocaleText().keys;

    expect(merged.keys.toSet(), upstream.keys.toSet());
    for (final MapEntry<String, Map<String, String>> entry in upstream.entries) {
      expect(merged[entry.key], {...entry.value, ...ForkLocaleText.keysOf(entry.key)});
    }
  });
}
