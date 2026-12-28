import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/model/tab_bar_icon.dart';
import 'package:jhentai/src/pages/layout/desktop/desktop_layout_page_state.dart';
import 'package:jhentai/src/pages/layout/mobile_v2/mobile_layout_page_v2_state.dart';
import 'package:jhentai/src/routes/eh_page.dart';
import 'package:jhentai/src/routes/routes.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('the saved default tab is an index, existing ones keep theirs', () {
    expect({for (TabBarIconNameEnum name in TabBarIconNameEnum.values) name.name: name.index}, {
      'home': 0,
      'search': 1,
      'popular': 2,
      'ranklist': 3,
      'watched': 4,
      'favorite': 5,
      'history': 6,
      'download': 7,
      'setting': 8,
      'recommend': 9,
    });
  });

  test('the tab follows popular in every layout', () {
    for (List<TabBarIcon> icons in [MobileLayoutPageV2State().icons, DesktopLayoutPageState().icons]) {
      int index = icons.indexWhere((icon) => icon.name == TabBarIconNameEnum.recommend);
      expect(icons[index - 1].name, TabBarIconNameEnum.popular);
      expect(icons[index].routeName, Routes.recommend);
    }
  });

  test('routes', () {
    EHPage page(String name) => Routes.pages.singleWhere((page) => page.name == name);

    expect(page(Routes.recommend).side, Side.left);
    expect(page(Routes.settingRecommend).side, Side.right);
    expect(Routes.settingRecommend, startsWith(Routes.settingPrefix));
  });
}
