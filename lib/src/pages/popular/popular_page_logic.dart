import 'package:jhentai/src/fork/filter/client_filter_logic_mixin.dart';
import 'package:jhentai/src/widget/loading_state_indicator.dart';

import '../base/base_page_logic.dart';
import 'popular_page_state.dart';

class PopularPageLogic extends BasePageLogic with ClientFilterLogicMixin {
  @override
  final PopularPageState state = PopularPageState();

  @override
  bool get useSearchConfig => true;

  @override
  String get searchConfigKey => 'PopularPageLogic';

  /// The filter was changed while loading, load again once finished
  bool _isRefreshPending = false;

  bool get _isBusy => state.loadingState == LoadingState.loading || state.refreshState == LoadingState.loading;

  @override
  bool Function() captureLoadCancellation() => () => _isRefreshPending;

  @override
  Future<void> handleClearAndRefresh() async {
    if (_isBusy) {
      _isRefreshPending = true;
      return;
    }
    return super.handleClearAndRefresh();
  }

  @override
  Future<void> handleRefresh({String? updateId}) async {
    await super.handleRefresh(updateId: updateId);
    await _refreshIfPending();
  }

  @override
  Future<void> loadMore({bool checkLoadingState = true}) async {
    await super.loadMore(checkLoadingState: checkLoadingState);
    await _refreshIfPending();
  }

  Future<void> _refreshIfPending() async {
    if (!_isRefreshPending || _isBusy) {
      return;
    }
    _isRefreshPending = false;
    return handleClearAndRefresh();
  }
}
