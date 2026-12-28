/// Strings that only exist in this fork. Never edit lib/src/l18n/*.dart, which upstream changes constantly; add keys here instead.
/// Every key must be in both [_enUS] and [_zhCN]. [_zhTW] is optional, and any locale without a translation falls back to en_US.
/// A key must not already exist upstream, because fork keys are spread last in LocaleText and would silently override it.
import 'package:flutter/foundation.dart';

class ForkLocaleText {
  static const Map<String, String> _enUS = {
    'hhRequestNotAccepted': 'H@H request was not accepted by the server',
    'clientFilterHint': 'Popular and ranklist are filtered on this device. The stricter the filter, the more pages need to be scanned',
    'filterScanPaused': 'Scanned %s pages, tap to continue',
    'filterTagsFetchFailed': 'Failed to fetch full tags, the filter result may be inaccurate',
    'hhDownloadedBefore': 'Already downloaded with H@H on %s-%s-%s. Download it again?',
  };

  static const Map<String, String> _zhCN = {
    'hhRequestNotAccepted': 'H@H 请求未被服务器接受',
    'clientFilterHint': '热门与排行由本机筛选，条件越严需要扫描的页数越多',
    'filterScanPaused': '已扫描 %s 页，点击继续',
    'filterTagsFetchFailed': '获取完整标签失败，筛选结果可能不准确',
    'hhDownloadedBefore': '这本在 %s 年 %s 月 %s 日已用 H@H 下载过，仍要再次下载吗？',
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
