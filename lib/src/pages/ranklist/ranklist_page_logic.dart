import 'dart:async';

import 'package:jhentai/src/fork/filter/client_filter_logic_mixin.dart';
import 'package:jhentai/src/fork/filter/filter_scan_logic_mixin.dart';
import 'package:jhentai/src/network/eh_request.dart';
import 'package:jhentai/src/pages/ranklist/ranklist_page_state.dart';
import 'package:jhentai/src/utils/eh_spider_parser.dart';

import '../../service/log.dart';
import '../base/old_base_page_logic.dart';

class RanklistPageLogic extends OldBasePageLogic with ClientFilterLogicMixin, FilterScanLogicMixin {
  @override
  final RanklistPageState state = RanklistPageState();

  @override
  bool get useSearchConfig => true;

  @override
  String get searchConfigKey => 'RanklistPageLogic';

  Future<void> handleChangeRanklist(RanklistType newType) async {
    if (newType == state.ranklistType) {
      return;
    }

    state.ranklistType = newType;
    handleClearAndRefresh();
  }

  @override
  Future<List<dynamic>> getGalleriesAndPageInfoByPage(int pageIndex) async {
    await state.searchConfigInitCompleter.future;

    log.info('Get ranklist data, type:${state.ranklistType.name}, pageIndex:$pageIndex');

    return await ehRequest.requestRanklistPage(
      ranklistType: state.ranklistType,
      pageNo: pageIndex,
      parser: EHSpiderParser.ranklistPage2GalleryPageInfo,
    );
  }
}
