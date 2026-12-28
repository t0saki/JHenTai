import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:jhentai/src/fork/recommend/page/recommend_empty_view.dart';
import 'package:jhentai/src/fork/recommend/page/recommend_page_logic.dart';
import 'package:jhentai/src/fork/recommend/page/recommend_page_state.dart';
import 'package:jhentai/src/fork/recommend/page/recommend_status_line.dart';
import 'package:jhentai/src/pages/base/base_page.dart';
import 'package:jhentai/src/pages/base/base_page_logic.dart';
import 'package:jhentai/src/routes/routes.dart';
import 'package:jhentai/src/utils/route_util.dart';

class RecommendPage extends BasePage {
  const RecommendPage({
    super.key,
    super.showMenuButton,
    super.showTitle,
    super.name,
  }) : super(showFilterButton: true, showScroll2TopButton: true);

  @override
  RecommendPageLogic get logic => Get.put<RecommendPageLogic>(RecommendPageLogic(), permanent: true);

  @override
  RecommendPageState get state => Get.find<RecommendPageLogic>().state;

  @override
  List<Widget> buildAppBarActions() {
    return [
      ...super.buildAppBarActions(),
      IconButton(icon: const Icon(Icons.settings_outlined, size: 24), onPressed: () => toRoute(Routes.settingRecommend)),
    ];
  }

  @override
  Widget buildBody(BuildContext context) {
    return Column(
      children: [
        GetBuilder<BasePageLogic>(
          id: logic.statusLineId,
          global: false,
          init: logic,
          builder: (_) => RecommendStatusLine(
            /// The empty list shows the same in its middle
            isVisible: state.galleries.isNotEmpty,
            isRankingOutdated: state.isRankingOutdated,
            onReload: logic.handleClearAndRefresh,
            onRetry: logic.refreshRecommendations,
          ),
        ),
        Expanded(child: super.buildBody(context)),
      ],
    );
  }

  /// Scrollable, so that it can be pulled down as well
  @override
  Widget buildCenterStatusIndicator() {
    return CustomScrollView(
      controller: state.scrollController,
      physics: const BouncingScrollPhysics(parent: AlwaysScrollableScrollPhysics()),
      slivers: [
        buildPullDownIndicator(),
        SliverFillRemaining(hasScrollBody: false, child: super.buildCenterStatusIndicator()),
      ],
    );
  }

  @override
  Widget? buildNoDataWidget() => const RecommendEmptyView();
}
