/// Strings that only exist in this fork. Never edit lib/src/l18n/*.dart, which upstream changes constantly; add keys here instead.
/// Every key must be in both [_enUS] and [_zhCN]. [_zhTW] is optional, and any locale without a translation falls back to en_US.
/// A key must not already exist upstream, because fork keys are spread last in LocaleText and would silently override it.
import 'package:flutter/foundation.dart';

class ForkLocaleText {
  static const Map<String, String> _enUS = {
    'hhRequestNotAccepted': 'H@H request was not accepted by the server',
  };

  static const Map<String, String> _zhCN = {
    'hhRequestNotAccepted': 'H@H 请求未被服务器接受',
  };

  static const Map<String, String> _zhTW = {};

  @visibleForTesting
  static const Map<String, Map<String, String>> translations = {
    'en_US': _enUS,
    'zh_CN': _zhCN,
    'zh_TW': _zhTW,
  };

  /// en_US fork keys overlaid with the fork keys of [locale]
  static Map<String, String> keysOf(String locale) => overlay(translations, locale);

  @visibleForTesting
  static Map<String, String> overlay(Map<String, Map<String, String>> translations, String locale) {
    return {...?translations['en_US'], ...?translations[locale]};
  }
}
