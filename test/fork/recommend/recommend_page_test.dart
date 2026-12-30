import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:jhentai/src/fork/recommend/page/recommend_empty_view.dart';
import 'package:jhentai/src/fork/recommend/page/recommend_page.dart';
import 'package:jhentai/src/fork/recommend/page/recommend_page_logic.dart';
import 'package:jhentai/src/fork/recommend/page/recommend_text.dart';
import 'package:jhentai/src/fork/recommend/rec_feed_config.dart';
import 'package:jhentai/src/fork/recommend/recommend_service.dart';
import 'package:jhentai/src/fork/recommend/recommend_setting.dart';
import 'package:jhentai/src/model/gallery.dart';
import 'package:jhentai/src/model/search_config.dart';
import 'package:jhentai/src/pages/search/mixin/new_search_argument.dart';
import 'package:jhentai/src/setting/user_setting.dart';
import 'package:jhentai/src/widget/loading_state_indicator.dart';

import 'recommend_ui_test_util.dart';

void main() {
  FakeRecommendService Function() getService = setUpRecommendUi();
  late FakeRecommendService service;
  setUp(() => service = getService());

  RecommendPageLogic logic() => Get.find<RecommendPageLogic>();

  List<int> numbersOf(List<Gallery> galleries) => galleries.map((gallery) => gallery.gid - testGidBase).toList();

  List<int> shown() => numbersOf(logic().state.galleries);

  /// The list doesn't tell finders which of its children are on stage, and keeps removed ones for reuse
  Finder card(int number) => find.text('Gallery $number', skipOffstage: false).hitTestable();

  Future<void> pumpPage(WidgetTester tester) => pumpRecommendUi(tester, const RecommendPage(showTitle: true, name: 'test'));

  group('empty page', () {
    testWidgets('not logged in', (tester) async {
      userSetting.ipbMemberId.value = null;
      await pumpPage(tester);
      expect(find.text('需要登录后才能操作'), findsOneWidget);
      expect(find.byType(FilledButton), findsNothing);
    });

    testWidgets('never synced: only the button starts the sync, its progress is shown and can be stopped', (tester) async {
      await pumpPage(tester);
      expect(service.calls, ['buildRanking']);
      await tester.tap(find.text('开始同步收藏并建立推荐'));
      expect(service.calls.last, 'startInitialSync');

      service.phase = RecPhase.syncingFavorites;
      service.progress = (done: 4200, total: 19193);
      service.update([RecommendService.statusId]);
      await tester.pump();
      expect(find.text('同步收藏 4,200 / 19,193'), findsOneWidget);
      expect(tester.widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator)).value, closeTo(0.2188, 1e-3));

      await tester.tap(find.text('停止'));
      expect(service.calls.last, 'cancel');
    });

    testWidgets('fills by itself when the first sync ends', (tester) async {
      await pumpPage(tester);
      await tester.tap(find.text('开始同步收藏并建立推荐'));
      service.endRun(newRanking: buildTestRanking(3));
      await settle(tester);
      expect(shown(), [1, 2, 3]);
    });

    testWidgets('interrupted first sync', (tester) async {
      service.stats = const RecStats(favorites: 500, isFavoriteWalkPending: true);
      service.lastError = 'offline';
      await pumpPage(tester);
      expect(find.text('刷新失败: offline'), findsOneWidget);
      await tester.tap(find.text('继续同步'));
      expect(service.calls.last, 'startInitialSync');
    });

    testWidgets('not enough favorites', (tester) async {
      service.stats = const RecStats(favorites: 12, trainableFavorites: 12, favoritesSyncedAt: 1);
      await pumpPage(tester);
      expect(find.text('收藏数量不足，至少需要 30 个。多收藏一些后下拉刷新'), findsOneWidget);
    });

    testWidgets('cooling down', (tester) async {
      service.cooldownUntil = 1798400000;
      await pumpPage(tester);
      expect(find.text('网站拒绝了请求，${formatRecTime(1798400000)} 之前不会再发送请求'), findsOneWidget);
    });

    testWidgets('no candidates, can be pulled down', (tester) async {
      service.setUpSynced(0);
      await pumpPage(tester);
      expect(find.text('暂无新的推荐，下拉刷新'), findsOneWidget);
      await tester.drag(find.byType(CustomScrollView), const Offset(0, 500));
      await settle(tester);
      expect(service.calls, contains('refresh(true)'));
    });

    testWidgets('a database error can be retried', (tester) async {
      service.setUpSynced(3);
      service.rankingError = StateError('broken');
      await pumpPage(tester);
      expect(logic().state.loadingState, LoadingState.error);

      service.rankingError = null;
      await tester.tap(find.byIcon(Icons.refresh));
      await settle(tester);
      await tester.pump(const Duration(seconds: 5));
      expect(shown(), [1, 2, 3]);
    });

    test('reason after an interruption between the favorites and the first training', () {
      RecommendEmptyReason reason(RecStats stats) => RecommendEmptyReason.of(service..stats = stats, isLoggedIn: true);

      expect(
        reason(const RecStats(favorites: 100, trainableFavorites: 10, missingMetadata: 90, favoritesSyncedAt: 1)),
        RecommendEmptyReason.syncUnfinished,
      );
      expect(
        reason(const RecStats(favorites: 100, trainableFavorites: 100, favoritesSyncedAt: 1)),
        RecommendEmptyReason.syncUnfinished,
      );
      expect(
        reason(const RecStats(favorites: 100, trainableFavorites: 10, missingMetadata: 0, favoritesSyncedAt: 1)),
        RecommendEmptyReason.notEnoughFavorites,
      );
    });
  });

  group('list', () {
    testWidgets('pages to the end in ranking order', (tester) async {
      service.setUpSynced(60);
      await pumpPage(tester);
      expect(card(1), findsOneWidget);
      expect([shown().length, logic().state.loadingState, logic().state.prevGid], [25, LoadingState.idle, null]);

      for (int i = 0; i < 20 && logic().state.loadingState != LoadingState.noMore; i++) {
        await tester.drag(find.byType(CustomScrollView), const Offset(0, -3000));
        await settle(tester);
      }
      expect(shown(), List.generate(60, (i) => i + 1));
      expect(logic().state.loadingState, LoadingState.noMore);
      await tester.drag(find.byType(CustomScrollView), const Offset(0, -3000));
      await settle(tester);
      expect(find.text('noMoreData'.tr), findsOneWidget);
      expect(service.calls, ['buildRanking']);
    });

    testWidgets('a cursor of an older snapshot ends the list', (tester) async {
      service.setUpSynced(60);
      await pumpPage(tester);
      String cursor = logic().state.nextGid!;
      expect(numbersOf((await logic().getGalleryPage(nextGid: cursor)).galleries), List.generate(25, (i) => i + 26));

      await logic().handleClearAndRefresh();
      expect((await logic().getGalleryPage(nextGid: cursor)).galleries, isEmpty);
      expect((await logic().getGalleryPage(nextGid: cursor)).nextGid, isNull);
    });

    testWidgets('becoming obsolete while loading loads it again', (tester) async {
      service.setUpSynced(3);
      await pumpPage(tester);
      Future<void> first = logic().handleClearAndRefresh();
      service.ranking = buildTestRanking(2, from: 10);
      service.update([RecommendService.resetId]);
      await first;
      await settle(tester);
      expect(shown(), [10, 11]);
      expect([logic().state.loadingState, logic().state.refreshState], [LoadingState.noMore, LoadingState.idle]);
    });

    testWidgets('pulling down refreshes in the background and then shows the new ranking', (tester) async {
      service.setUpSynced(3);
      await pumpPage(tester);
      service.ranking = buildTestRanking(3, from: 7);
      await tester.drag(find.byType(CustomScrollView), const Offset(0, 500));
      await settle(tester);
      expect(service.calls, ['buildRanking', 'refresh(true)', 'buildRanking']);
      expect(shown(), [7, 8, 9]);
    });

    testWidgets('a run started elsewhere only offers the new ranking', (tester) async {
      service.setUpSynced(3);
      await pumpPage(tester);

      service.isRunning = true;
      service.phase = RecPhase.fetchingMetadata;
      service.progress = (done: 310, total: 770);
      service.update([RecommendService.statusId]);
      await tester.pump();
      expect(find.text('抓取标签 310 / 770'), findsOneWidget);
      expect(card(1), findsOneWidget);
      await tester.tap(find.byIcon(Icons.close));
      expect(service.calls.last, 'cancel');

      service.endRun(newRanking: buildTestRanking(3, from: 7));
      await settle(tester);
      expect(shown(), [1, 2, 3]);
      await tester.tap(find.text('推荐已更新，点击查看'));
      await settle(tester);
      expect(shown(), [7, 8, 9]);
      expect(find.text('推荐已更新，点击查看'), findsNothing);
    });

    testWidgets('a failed run can be repeated from the status line', (tester) async {
      service.setUpSynced(3);
      service.phase = RecPhase.error;
      await pumpPage(tester);
      await tester.tap(find.textContaining('点击重试'));
      await settle(tester);
      expect(service.calls, contains('refresh(true)'));
    });

    testWidgets('a feed that was replaced by an import is shown', (tester) async {
      service.setUpSynced(3);
      await pumpPage(tester);
      expect(logic().state.searchConfig.keyword, r'language:chinese$');
      await RecFeedConfig.write(SearchConfig(keyword: 'imported', includeManga: false));
      service.update([RecommendService.resetId]);
      await settle(tester);
      expect([logic().state.searchConfig.keyword, logic().state.searchConfig.includeManga], ['imported', false]);
    });

    testWidgets('another share of old works shows the new list from its start', (tester) async {
      RecommendSetting originalSetting = recommendSetting;
      addTearDown(() => recommendSetting = originalSetting);
      recommendSetting = RecommendSetting(operatingSystem: 'android');
      service.setUpSynced(60);
      await pumpPage(tester);
      await tester.drag(find.byType(CustomScrollView), const Offset(0, -3000));
      await settle(tester);
      expect(shown().length, greaterThan(25));

      service.calls.clear();
      service.ranking = buildTestRanking(60).reversed.toList();
      await service.setOldWorkInterval(5);
      await settle(tester);
      expect(service.calls, ['setOldWorkInterval(5)', 'buildRanking']);
      expect(shown(), List.generate(25, (i) => 60 - i));
      expect(card(60), findsOneWidget);
    });

    testWidgets('an edited feed is saved, then crawled', (tester) async {
      service.setUpSynced(3);
      await pumpPage(tester);
      expect(logic().state.searchConfig.keyword, r'language:chinese$');
      await tester.tap(find.byIcon(Icons.filter_alt_outlined));
      await settle(tester);
      await tester.tap(find.text('Manga'));
      await tester.pump();
      await tester.tap(find.byIcon(Icons.check));
      await settle(tester);
      expect(service.calls, containsAllInOrder([r'changeFeed(language:chinese$, manga: false)', 'refresh(true)']));
      expect(logic().state.searchConfig.searchType, SearchType.gallery);
    });
  });

  group('card', () {
    Future<void> openMenu(WidgetTester tester, int number) async {
      await tester.longPress(card(number));
      await settle(tester);
    }

    testWidgets('tap marks it as opened', (tester) async {
      service.setUpSynced(3);
      await pumpPage(tester);
      await tester.tap(card(2));
      await settle(tester);
      expect(find.text('details page'), findsOneWidget);
      expect(service.calls, contains('markOpened(10002)'));
    });

    testWidgets('menu has three actions, without an artist two', (tester) async {
      service.setUpSynced(2);
      await pumpPage(tester);
      await openMenu(tester, 1);
      for (String action in ['为什么推荐', '搜索该画师', '不感兴趣']) {
        expect(find.text(action), findsOneWidget);
      }
      await tester.tap(find.text('取消'));
      await settle(tester);

      logic().state.galleries[1].tags.remove('artist');
      await openMenu(tester, 2);
      expect(find.text('搜索该画师'), findsNothing);
      expect(find.text('不感兴趣'), findsOneWidget);
    });

    testWidgets('search this artist', (tester) async {
      service.setUpSynced(1);
      await pumpPage(tester);
      await openMenu(tester, 1);
      await tester.tap(find.text('搜索该画师'));
      await settle(tester);
      expect(find.text('search page'), findsOneWidget);
      expect((Get.arguments as NewSearchArgument).keyword, r'artist:"someone$"');
    });

    testWidgets('not interested removes it', (tester) async {
      service.setUpSynced(3);
      await pumpPage(tester);
      await openMenu(tester, 2);
      await tester.tap(find.text('不感兴趣'));
      await settle(tester);
      expect(service.calls, contains('dismiss(10002)'));
      expect(shown(), [1, 3]);
      expect(card(2), findsNothing);
      expect(card(3), findsOneWidget);
    });

    testWidgets('stays when that could not be stored', (tester) async {
      service.setUpSynced(1);
      service.isDismissStored = false;
      await pumpPage(tester);
      await logic().dismiss(logic().state.galleries.single);
      expect(shown(), [1]);
    });

    testWidgets('dismissing everything shown loads the next page, then ends in the empty state', (tester) async {
      service.setUpSynced(26);
      await pumpPage(tester);
      for (int i = 0; i < 25; i++) {
        await logic().dismiss(logic().state.galleries.first);
      }
      await settle(tester);
      expect(shown(), [26]);
      await logic().dismiss(logic().state.galleries.single);
      await settle(tester);
      expect(logic().state.loadingState, LoadingState.noData);
      expect(find.text('暂无新的推荐，下拉刷新'), findsOneWidget);
    });

    testWidgets('explanation', (tester) async {
      service.setUpSynced(1);
      service.explanation = (
        score: 1.834,
        cover: -0.421,
        positive: [
          (feature: 't:artist:someone', weight: 1.2),
          (feature: 'p:2', weight: 0.5),
          (feature: 'b:c107', weight: 0.4),
          (feature: 'u:Poster', weight: 0.3),
        ],
        negative: [(feature: 'k:game cg', weight: -0.75)],
      );
      await pumpPage(tester);
      await openMenu(tester, 1);
      await tester.tap(find.text('为什么推荐'));
      await settle(tester);
      expect(find.text('分数: 1.83'), findsOneWidget);
      expect(find.text('其中封面: -0.42'), findsOneWidget);
      for (String chip in ['作者 someone +1.20', '页数 21-30 +0.50', '标题 [c107] +0.40', '上传者 Poster +0.30', '类别 Game CG -0.75']) {
        expect(find.text(chip, findRichText: true), findsOneWidget);
      }
    });
  });
}
