import '../../model/search_config.dart';
import '../../routes/routes.dart';
import '../base/old_base_page_state.dart';

enum RanklistType {
  allTime,
  year,
  month,
  day,
}

class RanklistPageState extends OldBasePageState {
  @override
  String get route => Routes.ranklist;

  @override
  SearchConfig searchConfig = SearchConfig(searchType: SearchType.ranklist);

  RanklistType ranklistType = RanklistType.day;
}
