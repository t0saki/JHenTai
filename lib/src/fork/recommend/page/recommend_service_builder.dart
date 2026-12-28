import 'package:flutter/widgets.dart';
import 'package:jhentai/src/fork/recommend/recommend_service.dart';

/// Rebuilds whenever [recommendService] updates one of [ids]
class RecommendServiceBuilder extends StatefulWidget {
  final List<String> ids;
  final Widget Function(BuildContext context, RecommendService service) builder;

  const RecommendServiceBuilder({super.key, this.ids = const [RecommendService.statusId, RecommendService.statsId], required this.builder});

  @override
  State<RecommendServiceBuilder> createState() => _RecommendServiceBuilderState();
}

class _RecommendServiceBuilderState extends State<RecommendServiceBuilder> {
  final RecommendService _service = recommendService;
  final List<VoidCallback> _disposers = [];

  @override
  void initState() {
    super.initState();
    for (String id in widget.ids) {
      _disposers.add(_service.addListenerId(id, () => setState(() {})));
    }
  }

  @override
  void dispose() {
    for (VoidCallback disposer in _disposers) {
      disposer();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _service);
}
