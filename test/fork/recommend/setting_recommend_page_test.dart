import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_branch.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_encoder.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_head.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_model_store.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_spec.dart';
import 'package:jhentai/src/fork/recommend/page/recommend_text.dart';
import 'package:jhentai/src/fork/recommend/page/setting_recommend_page.dart';
import 'package:jhentai/src/fork/recommend/recommend_service.dart';
import 'package:jhentai/src/fork/recommend/recommend_setting.dart';

import 'recommend_ui_test_util.dart';

class _FakeFilePicker extends FilePicker {
  final String? path;
  final List<String> calls;

  _FakeFilePicker(this.path, this.calls);

  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    bool allowCompression = true,
    int compressionQuality = 30,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
  }) async {
    return path == null ? null : FilePickerResult([PlatformFile(name: 'model.onnx', size: 1, path: path)]);
  }

  @override
  Future<bool?> clearTemporaryFiles() async {
    calls.add('clearTemporaryFiles');
    return true;
  }
}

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
    await tester.tap(find.byType(Switch).first);
    await settle(tester);
    expect(recommendSetting.autoRefresh.value, isFalse);

    expect(find.byType(DropdownButton<int>), findsNWidgets(3));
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

  group('covers', () {
    const String page = 'huggingface.co/animetimm/mobilenetv4_conv_small.dbv4-full';

    void setCovers(RecCoverStats covers) => service.stats = RecStats(favorites: 19000, candidates: 812, covers: covers);

    testWidgets('switch and budget are saved', (tester) async {
      await pumpPage(tester);
      await tester.tap(find.byType(Switch).last);
      await settle(tester);
      expect(recommendSetting.useCovers.value, isFalse);
      expect(service.calls, ['setUseCovers(false)']);
      await tap(tester, '300');
      await tap(tester, '600');
      expect(recommendSetting.coversPerRefresh.value, 600);
    });

    testWidgets('status', (tester) async {
      setCovers(const RecCoverStats(embeddedFavorites: 80, embeddedCandidates: 150));
      await pumpPage(tester);
      expect(find.textContaining('模型 anime_ages_mnv3_384（内置）\n最新收藏 80 / 600，候选 150 / 812\n尚未参与排序', findRichText: true), findsOneWidget);
      expect(find.textContaining('上次错误', findRichText: true), findsNothing);
      expect(find.text('使用内置模型'), findsNothing);

      setCovers(const RecCoverStats(
        model: importableCoverModel,
        head: RecCoverHeadMeta(
          version: 1, model: 'x', trainedAt: 1798400000, nPos: 600, nNeg: 1500, embeddedPositives: 600, embeddedNegatives: 1500, durationMs: 1, //
        ),
        lastError: 'out of memory',
      ));
      service.update([RecommendService.statsId]);
      await tester.pump();
      expect(
        find.textContaining('模型 animetimm_mnv4s_384（已导入）\n最新收藏 0 / 600，候选 0 / 812\n训练于 ${formatRecTime(1798400000)}，正样本 600 / 负样本 1,500\n上次错误: out of memory',
            findRichText: true),
        findsOneWidget,
      );
    });

    testWidgets('with fewer favorites than wanted, and paused', (tester) async {
      service.stats = const RecStats(favorites: 120, covers: RecCoverStats(embeddedFavorites: 80, isPaused: true));
      await pumpPage(tester);
      expect(find.textContaining('最新收藏 80 / 120', findRichText: true), findsOneWidget);
      expect(find.textContaining('封面分析连续 3 次未能完成，已暂停', findRichText: true), findsOneWidget);
    });

    testWidgets('a missing model is said in plain words', (tester) async {
      setCovers(RecCoverStats(lastError: '${const RecCoverModelMissingException('assets/a.onnx')}'));
      await pumpPage(tester);
      expect(find.textContaining('上次错误: 此版本未包含封面模型', findRichText: true), findsOneWidget);
      service.coverModelResult = const RecCoverModelMissingException('assets/a.onnx');
      await tap(tester, '测试封面模型');
      expect(find.textContaining(': 此版本未包含封面模型'), findsNWidgets(2));
    });

    testWidgets('self-test', (tester) async {
      await pumpPage(tester);
      await tap(tester, '测试封面模型');
      expect(find.text('相似度 0.9999（应为 1），每张 210 毫秒'), findsOneWidget);
      service.coverModelResult = StateError('libonnxruntime.so not found');
      await tap(tester, '测试封面模型');
      expect(find.textContaining('libonnxruntime.so not found'), findsOneWidget);
    });

    testWidgets('import', (tester) async {
      await pumpPage(tester);
      expect(find.text('可选，更准也更快的模型。登录 Hugging Face，在 $page 页面同意条款后下载 model.onnx'), findsOneWidget);

      FilePicker.platform = _FakeFilePicker(null, service.calls);
      await tap(tester, '导入模型文件');
      expect(service.calls, ['clearTemporaryFiles']);

      service.calls.clear();
      FilePicker.platform = _FakeFilePicker('/cache/model.onnx', service.calls);
      service.coverModelResult = const RecCoverImportException.unknownFile();
      await tap(tester, '导入模型文件');
      expect(find.text('不是支持的模型文件，需要的是 $page 页面上的 model.onnx'), findsOneWidget);
      expect(service.calls, ['importCoverModel(/cache/model.onnx)', 'clearTemporaryFiles']);

      service.coverModelResult = const RecCoverImportException.selfTestFailed(0.5);
      await tap(tester, '导入模型文件');
      expect(find.textContaining('相似度 0.5000'), findsOneWidget);

      service.coverModelResult = (cosine: 1.0, medianMs: 1);
      await tap(tester, '导入模型文件');
      expect(find.textContaining('可选，更准也更快的模型'), findsOneWidget);
    });

    testWidgets('back to the built-in model', (tester) async {
      setCovers(const RecCoverStats(model: importableCoverModel));
      await pumpPage(tester);
      await tap(tester, '使用内置模型');
      expect(service.calls, ['useBuiltInCoverModel']);
    });

    testWidgets('the model is left alone during a run', (tester) async {
      setCovers(const RecCoverStats(model: importableCoverModel));
      service.isRunning = true;
      await pumpPage(tester);
      for (String action in ['测试封面模型', '导入模型文件', '使用内置模型']) {
        await tap(tester, action);
      }
      expect(service.calls, isEmpty);
    });
  });
}
