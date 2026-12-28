import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:jhentai/src/config/ui_config.dart';
import 'package:jhentai/src/fork/recommend/page/recommend_text.dart';
import 'package:jhentai/src/utils/route_util.dart';

/// Which features speak for a gallery and which against it
class RecommendExplainDialog extends StatelessWidget {
  final double score;

  /// What the cover adds to [score], null if it doesn't count
  final double? cover;
  final List<RecFeatureText> positive;
  final List<RecFeatureText> negative;

  const RecommendExplainDialog({super.key, required this.score, this.cover, required this.positive, required this.negative});

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text('recommendWhy'.tr),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('${'score'.tr}: ${score.toStringAsFixed(2)}'),
            if (cover != null) Text('${'recommendCoverPart'.tr}: ${formatRecWeight(cover!)}'),
            const SizedBox(height: 12),
            if (positive.isEmpty && negative.isEmpty) Text('recommendNoReason'.tr),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [for (RecFeatureText feature in [...positive, ...negative]) RecommendFeatureChip(feature: feature, showGroup: true)],
            ),
          ],
        ),
      ),
      actions: [TextButton(onPressed: backRoute, child: Text('OK'.tr))],
    );
  }
}

class RecommendFeatureChip extends StatelessWidget {
  final RecFeatureText feature;
  final bool showGroup;

  const RecommendFeatureChip({super.key, required this.feature, this.showGroup = false});

  @override
  Widget build(BuildContext context) {
    Color color = feature.weight < 0 ? UIConfig.alertColor(context) : UIConfig.primaryColor(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(color: color.withValues(alpha: 0.12), borderRadius: BorderRadius.circular(8)),
      child: Text.rich(
        TextSpan(
          children: [
            TextSpan(text: showGroup ? '${feature.group} ${feature.text} ' : '${feature.text} '),
            TextSpan(text: formatRecWeight(feature.weight), style: TextStyle(color: color)),
          ],
        ),
        style: const TextStyle(fontSize: 13),
      ),
    );
  }
}
