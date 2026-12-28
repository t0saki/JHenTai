import 'package:collection/collection.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:jhentai/src/config/ui_config.dart';
import 'package:jhentai/src/fork/recommend/page/recommend_explain_dialog.dart';
import 'package:jhentai/src/fork/recommend/page/recommend_text.dart';
import 'package:jhentai/src/utils/route_util.dart';

/// The strongest features of the model in both directions, by kind
class RecommendTasteDialog extends StatelessWidget {
  final List<RecFeatureText> positive;
  final List<RecFeatureText> negative;

  const RecommendTasteDialog({super.key, required this.positive, required this.negative});

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text('recommendTaste'.tr),
      content: SizedBox(
        width: 480,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (positive.isEmpty && negative.isEmpty) Text('recommendNoModel'.tr),
              ..._buildDirection(context, 'recommendLiked'.tr, positive),
              ..._buildDirection(context, 'recommendDisliked'.tr, negative),
            ],
          ),
        ),
      ),
      actions: [TextButton(onPressed: backRoute, child: Text('OK'.tr))],
    );
  }

  /// Kinds in the order of their strongest feature
  List<Widget> _buildDirection(BuildContext context, String title, List<RecFeatureText> features) {
    if (features.isEmpty) {
      return const [];
    }
    return [
      Text(title, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
      for (MapEntry<String, List<RecFeatureText>> group in features.groupListsBy((feature) => feature.group).entries) ...[
        Padding(
          padding: const EdgeInsets.only(top: 10, bottom: 6),
          child: Text(group.key, style: TextStyle(fontSize: 12, color: UIConfig.settingPageListTileSubTitleColor(context))),
        ),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [for (RecFeatureText feature in group.value) RecommendFeatureChip(feature: feature)],
        ),
      ],
      const SizedBox(height: 20),
    ];
  }
}
