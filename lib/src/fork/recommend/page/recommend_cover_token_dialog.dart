import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_spec.dart';
import 'package:jhentai/src/utils/route_util.dart';
import 'package:url_launcher/url_launcher_string.dart';

/// Asks for the token of Hugging Face a gated model needs. Results in the token, or in null. It isn't kept anywhere.
class RecommendCoverTokenDialog extends StatefulWidget {
  final RecCoverModelSpec model;

  const RecommendCoverTokenDialog({super.key, required this.model});

  @override
  State<RecommendCoverTokenDialog> createState() => _RecommendCoverTokenDialogState();
}

class _RecommendCoverTokenDialogState extends State<RecommendCoverTokenDialog> {
  final TextEditingController _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    String page = widget.model.origin!.page;
    return AlertDialog(
      title: Text('recommendCoverToken'.tr),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('recommendCoverTokenHint'.tr),
            TextButton(onPressed: () => launchUrlString(page, mode: LaunchMode.externalApplication), child: Text(page)),
            TextField(
              controller: _controller,
              autofocus: true,
              obscureText: true,
              autocorrect: false,
              enableSuggestions: false,
              decoration: const InputDecoration(hintText: 'hf_...'),
              onSubmitted: (_) => _submit(),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: backRoute, child: Text('cancel'.tr)),
        TextButton(onPressed: _submit, child: Text('download'.tr)),
      ],
    );
  }

  void _submit() {
    String token = _controller.text.trim();
    if (token.isNotEmpty) {
      backRoute(result: token);
    }
  }
}
