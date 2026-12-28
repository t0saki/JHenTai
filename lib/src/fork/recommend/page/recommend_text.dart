import 'package:collection/collection.dart';
import 'package:get/get.dart';
import 'package:intl/intl.dart';
import 'package:jhentai/src/config/ui_config.dart';
import 'package:jhentai/src/fork/recommend/rec_scorer.dart';
import 'package:jhentai/src/fork/recommend/rec_sync_common.dart';
import 'package:jhentai/src/fork/recommend/recommend_service.dart';
import 'package:jhentai/src/service/log.dart';
import 'package:jhentai/src/service/tag_translation_service.dart';

/// A model feature for people. [group] is what kind of feature it is, eg: artist, category, uploader.
typedef RecFeatureText = ({String group, String text, double weight});

/// First pages of the buckets of [pageBucket]
const List<String> _pageRanges = ['1-10', '11-20', '21-30', '31-50', '51-100', '101-200', '201+'];

/// Local time. [time] is in unix seconds.
String formatRecTime(int time) => DateFormat('yyyy-MM-dd HH:mm').format(DateTime.fromMillisecondsSinceEpoch(time * 1000));

String formatRecCount(int count) => NumberFormat('#,##0', 'en_US').format(count);

/// eg: '+1.20', '-0.35'
String formatRecWeight(double weight) => '${weight < 0 ? '' : '+'}${weight.toStringAsFixed(2)}';

/// What the running [service] does, eg: 'Syncing favorites 4,200 / 19,193'
String describeRecProgress(RecommendService service) {
  String phase = switch (service.phase) {
    RecPhase.syncingFavorites => 'recommendSyncingFavorites'.tr,
    RecPhase.crawlingFeed => 'recommendCrawlingFeed'.tr,
    RecPhase.fetchingMetadata => 'recommendFetchingMetadata'.tr,
    RecPhase.training => 'recommendTraining'.tr,
    RecPhase.scoring => 'recommendScoring'.tr,
    RecPhase.embeddingCovers => 'recommendEmbeddingCovers'.tr,

    /// How the previous run ended, this one is about to begin
    RecPhase.idle || RecPhase.coolingDown || RecPhase.error => 'recommendPreparing'.tr,
  };
  RecSyncProgress? progress = service.progress;
  if (progress == null) {
    return phase;
  }
  int? total = progress.total;
  return '$phase ${formatRecCount(progress.done)}${total == null ? '' : ' / ${formatRecCount(total)}'}';
}

/// 0..1, null when unknown
double? recProgressFraction(RecSyncProgress? progress) {
  int? total = progress?.total;
  return total == null || total <= 0 ? null : (progress!.done / total).clamp(0.0, 1.0);
}

/// Tags are translated if the user turned that on
Future<List<RecFeatureText>> describeRecFeatures(List<RecFeatureWeight> features) => Future.wait(features.map(_describeFeature));

Future<RecFeatureText> _describeFeature(RecFeatureWeight feature) async {
  /// See [extractFeatures]
  String value = feature.feature.substring(feature.feature.indexOf(':') + 1);
  switch (feature.feature.substring(0, feature.feature.indexOf(':'))) {
    case 't':
      int separator = value.indexOf(':');
      String namespace = value.substring(0, separator);
      String key = value.substring(separator + 1);
      return (group: namespace.tr, text: await _translateTag(namespace, key) ?? key, weight: feature.weight);
    case 'k':
      String? category = UIConfig.galleryCategoryColor.keys.firstWhereOrNull((category) => category.toLowerCase() == value);
      return (group: 'category'.tr, text: category ?? value, weight: feature.weight);
    case 'p':
      return (group: 'recommendPageCount'.tr, text: _pageRanges.elementAtOrNull(int.tryParse(value) ?? -1) ?? value, weight: feature.weight);
    case 'b':
      return (group: 'recommendTitlePart'.tr, text: '[$value]', weight: feature.weight);
    case 'u':
      return (group: 'uploader'.tr, text: value, weight: feature.weight);
    default:
      return (group: '', text: feature.feature, weight: feature.weight);
  }
}

Future<String?> _translateTag(String namespace, String key) async {
  if (!tagTranslationService.isReady) {
    return null;
  }
  try {
    return (await tagTranslationService.getTagTranslation(namespace, key))?.tagName;
  } catch (e, s) {
    log.error('Translate tag $namespace:$key failed', e, s);
    return null;
  }
}
