import 'package:jhentai/src/fork/recommend/recommend_service.dart';
import 'package:jhentai/src/pages/base/base_page_state.dart';
import 'package:jhentai/src/routes/routes.dart';

class RecommendPageState extends BasePageState {
  @override
  String get route => Routes.recommend;

  /// A run changed the ranking after the shown list was built
  bool isRankingOutdated = false;

  RecommendPageState() {
    /// The feed new galleries are taken from, replaced once the saved one is read
    searchConfig = RecommendService.defaultFeed();
  }
}
