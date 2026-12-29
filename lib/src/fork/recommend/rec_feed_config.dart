import 'dart:convert';

import 'package:jhentai/src/enum/config_enum.dart';
import 'package:jhentai/src/model/search_config.dart';
import 'package:jhentai/src/service/local_config_service.dart';
import 'package:jhentai/src/service/log.dart';

/// The feed, a saved search new galleries are taken from. Kept with the searches of all other pages.
class RecFeedConfig {
  RecFeedConfig._();

  /// Sub key of [ConfigEnum.searchConfig], under which the page finds the feed as well
  static const String key = 'RecommendPageLogic';

  static SearchConfig defaultFeed() => SearchConfig(keyword: r'language:chinese$');

  static Future<SearchConfig> load() async {
    String? text = await read();
    if (text == null) {
      return defaultFeed();
    }
    try {
      return parse(text);
    } catch (e, s) {
      log.error('Saved feed is damaged, use the default one', e, s);
      return defaultFeed();
    }
  }

  /// Throws anything if [text] isn't a feed. The filter dialog offers other lists as well, but only this one shows new uploads.
  static SearchConfig parse(String text) => SearchConfig.fromJson(jsonDecode(text)).copyWith(searchType: SearchType.gallery);

  /// As it is stored, null if the user never changed it
  static Future<String?> read() => localConfigService.read(configKey: ConfigEnum.searchConfig, subConfigKey: key);

  static Future<void> write(SearchConfig feed) =>
      localConfigService.write(configKey: ConfigEnum.searchConfig, subConfigKey: key, value: jsonEncode(feed));
}
