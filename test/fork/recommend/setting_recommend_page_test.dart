import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/fork/recommend/page/recommend_text.dart';
import 'package:jhentai/src/fork/recommend/page/setting_recommend_page.dart';
import 'package:jhentai/src/fork/recommend/recommend_service.dart';
import 'package:jhentai/src/fork/recommend/recommend_setting.dart';

import 'recommend_ui_test_util.dart';

void main() {
  FakeRecommendService Function() getService = setUpRecommendUi();
  late FakeRecommendService service;
  RecommendSetting originalSetting = recommendSetting;
  setUp(() {
    service = getService();
    recommendSetting = RecommendSetting();
  });
  tearDown(() => recommendSetting = originalSetting);

  Future<void> pumpPage(WidgetTester tester, {double width = 1000}) async {
    tester.view.physicalSize = Size(width, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await pumpRecommendUi(tester, const SettingRecommendPage());
  }

  Future<void> tap(WidgetTester tester, String text) async {
    await tester.tap(find.text(text).last);
    await settle(tester);
  }

  testWidgets('status before the first sync', (tester) async {
    await pumpPage(tester);
    for (String text in ['空闲', '还没有模型', '0']) {
      expect(find.text(text), findsWidgets);
    }
    expect(find.text('从未'), findsNWidgets(2));
  });

  testWidgets('status', (tester) async {
    service.setUpSynced(812);
    await pumpPage(tester);
    expect(find.text('19,000 / 19,193'), findsOneWidget);
    expect(find.text('训练于 ${formatRecTime(testModelMeta.trainedAt)}，正样本 19,000 / 负样本 57,000 / 特征 61,741'), findsOneWidget);
    expect(find.text('812'), findsOneWidget);

    service.cooldownUntil = 1798400000;
    service.update([RecommendService.statusId]);
    await tester.pump();
    expect(find.textContaining('网站拒绝了请求'), findsOneWidget);
  });

  testWidgets('fits on a phone', (tester) async {
    service.setUpSynced(812);
    service.isRunning = true;
    await pumpPage(tester, width: 360);
    expect(tester.takeException(), isNull);
  });

  testWidgets('three controls are saved', (tester) async {
    await pumpPage(tester);
    await tester.tap(find.byType(Switch));
    await settle(tester);
    expect(recommendSetting.autoRefresh.value, isFalse);

    expect(find.byType(DropdownButton<int>), findsNWidgets(2));
    await tap(tester, '30 天');
    await tap(tester, '60 天');
    expect(recommendSetting.retentionDays.value, 60);
    await tap(tester, '8');
    await tap(tester, '16');
    expect(recommendSetting.maxPagesPerRefresh.value, 16);
  });

  testWidgets('actions, dangerous ones after a confirmation', (tester) async {
    await pumpPage(tester);
    await tap(tester, '立即刷新');
    await tap(tester, '重新训练模型');
    expect(service.calls, ['refresh(true)', 'retrain']);

    service.calls.clear();
    for (String action in ['重新全量同步收藏', '清空推荐数据']) {
      await tap(tester, action);
      await tap(tester, '取消');
    }
    expect(service.calls, isEmpty);
    for (String action in ['重新全量同步收藏', '清空推荐数据']) {
      await tap(tester, action);
      await tap(tester, '确定');
    }
    expect(service.calls, ['fullResyncFavorites', 'resetAll']);
  });

  testWidgets('a run can only be stopped', (tester) async {
    service.isRunning = true;
    await pumpPage(tester);
    await tap(tester, '立即刷新');
    await tap(tester, '重新训练模型');
    expect(service.calls, isEmpty);
    await tap(tester, '停止');
    expect(service.calls, ['cancel']);
  });

  testWidgets('taste is grouped by kind', (tester) async {
    service.features = (
      positive: [(feature: 't:artist:b', weight: 2.0), (feature: 't:female:x', weight: 1.0), (feature: 't:artist:a', weight: 0.5)],
      negative: [(feature: 'p:6', weight: -1.5)],
    );
    await pumpPage(tester);
    await tap(tester, '我的口味');
    expect(find.text('作者'), findsOneWidget);
    for (String text in ['b +2.00', 'a +0.50', 'x +1.00', '201+ -1.50']) {
      expect(find.text(text, findRichText: true), findsOneWidget);
    }
    expect([find.text('喜欢'), find.text('不喜欢')], everyElement(findsOneWidget));
  });
}
