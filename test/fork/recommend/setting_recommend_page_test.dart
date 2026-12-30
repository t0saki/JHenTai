import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_backend.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_branch.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_download.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_encoder.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_head.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_model_store.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_spec.dart';
import 'package:jhentai/src/fork/recommend/page/recommend_picked_file.dart';
import 'package:jhentai/src/fork/recommend/page/recommend_text.dart';
import 'package:jhentai/src/fork/recommend/page/setting_recommend_page.dart';
import 'package:jhentai/src/fork/recommend/recommend_service.dart';
import 'package:jhentai/src/fork/recommend/recommend_setting.dart';
import 'package:path/path.dart' as p;

import 'recommend_ui_test_util.dart';

class _FakeFilePicker extends FilePicker {
  final String? path;
  final List<String> calls;

  /// The answer waits for this
  final Future<void>? answer;

  final Object? error;

  _FakeFilePicker(this.path, this.calls, {this.answer, this.error});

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
    if (answer != null) {
      calls.add('pickFiles');
      await answer;
    }
    if (error != null) {
      throw error!;
    }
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
    recommendSetting = RecommendSetting(operatingSystem: 'android');
  });
  tearDown(() => recommendSetting = originalSetting);

  Future<void> pumpPage(WidgetTester tester, {double width = 1000}) async {
    tester.view.physicalSize = Size(width, 2800);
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

    expect(find.byType(DropdownButton<int>), findsNWidgets(5));
    await tap(tester, '30 天');
    await tap(tester, '60 天');
    expect(recommendSetting.retentionDays.value, 60);
    await tap(tester, '8');
    await tap(tester, '16');
    expect(recommendSetting.maxPagesPerRefresh.value, 16);
  });

  testWidgets('the share of old works is changed by the service', (tester) async {
    await pumpPage(tester);
    expect([find.text('画师旧作'), find.text('高分新图的画师此前的作品，每位画师最多 3 本')], everyElement(findsOneWidget));
    int resets = 0;
    service.addListenerId(RecommendService.resetId, () => resets++);

    await tap(tester, '每 10 本最多 1 本');
    for (String option in ['不显示', '每 20 本最多 1 本', '每 5 本最多 1 本']) {
      expect(find.text(option).hitTestable(), findsOneWidget, reason: option);
    }
    await tap(tester, '每 5 本最多 1 本');
    expect([service.calls, recommendSetting.oldWorkInterval.value, resets], [['setOldWorkInterval(5)'], 5, 1]);
    expect(find.text('每 5 本最多 1 本').hitTestable(), findsOneWidget);

    await tap(tester, '每 5 本最多 1 本');
    await tap(tester, '不显示');
    expect([service.calls.last, recommendSetting.oldWorkInterval.value, resets], ['setOldWorkInterval(0)', 0, 2]);
    expect(find.text('不显示').hitTestable(), findsOneWidget);
  });

  testWidgets('the share of old works in English, on a phone', (tester) async {
    await pumpPage(tester, width: 360);
    Get.locale = const Locale('en', 'US');
    Get.forceAppUpdate();
    await settle(tester);
    expect(find.text('Of the creators of the best new galleries, at most 3 each'), findsOneWidget);
    await tap(tester, 'At most 1 in 10');
    await tap(tester, 'None');
    expect(recommendSetting.oldWorkInterval.value, 0);
    expect(find.text('None').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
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

      setCovers(const RecCoverStats(
        model: mobileNetV4CoverModel,
        head: RecCoverHeadMeta(
          version: 1, model: 'x', trainedAt: 1798400000, nPos: 600, nNeg: 1500, embeddedPositives: 600, embeddedNegatives: 1500, durationMs: 1, //
        ),
        lastError: 'out of memory',
      ));
      service.update([RecommendService.statsId]);
      await tester.pump();
      expect(
        find.textContaining('模型 animetimm_mnv4s_384\n最新收藏 0 / 600，候选 0 / 812\n训练于 ${formatRecTime(1798400000)}，正样本 600 / 负样本 1,500\n上次错误: out of memory',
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
      expect(find.text('此版本未包含封面模型'), findsOneWidget);
    });

    testWidgets('self-test', (tester) async {
      await pumpPage(tester);
      await tap(tester, '测试封面模型');
      expect(find.text('相似度 0.9999（应为 1），每张 210 毫秒'), findsOneWidget);
      service.coverModelResult = StateError('libonnxruntime.so not found');
      await tap(tester, '测试封面模型');
      expect(find.textContaining('libonnxruntime.so not found'), findsOneWidget);
    });

    group('models', () {
      Future<void> pumpModels(WidgetTester tester) async {
        await pumpPage(tester);
        await tap(tester, '封面模型');
      }

      testWidgets('each one with its size, text, state and actions', (tester) async {
        service.coverModelStates = [
          RecCoverModelState.installed, RecCoverModelState.inUse, RecCoverModelState.installed, RecCoverModelState.notInstalled, //
        ];
        await pumpModels(tester);
        for (String text in [
          'anime_ages_mnv3_384 · 16.8 MB', 'animetimm_mnv4s_384 · 74.1 MB', 'animetimm_mnv3l_384 · 81.0 MB', 'wd_vit_v3_224 · 89.0 MB', //
          '默认。小而快', '内置', '使用中', '已安装', '未安装', '下载', '导入文件', '打开网页', //
        ]) {
          expect(find.text(text), findsOneWidget, reason: text);
        }
        expect(find.text('使用'), findsNWidgets(2));
        expect(find.text('删除'), findsNWidgets(2));

        await tester.tap(find.text('使用').first);
        await settle(tester);
        await tester.tap(find.text('删除').first);
        await settle(tester);
        await tap(tester, '确定');
        expect(service.calls, ['useCoverModel(anime_ages_mnv3_384)', 'deleteCoverModel(animetimm_mnv4s_384)']);
      });

      testWidgets('fits on a phone', (tester) async {
        await pumpPage(tester, width: 360);
        await tap(tester, '封面模型');
        expect(tester.takeException(), isNull);
      });

      testWidgets('a gated model is downloaded with a token, which is asked for every time', (tester) async {
        await pumpModels(tester);
        await tester.tap(find.text('下载').first);
        await settle(tester);
        expect(find.textContaining('只读令牌即可'), findsOneWidget);
        expect(find.text('https://huggingface.co/animetimm/mobilenetv4_conv_small.dbv4-full'), findsOneWidget);
        await tap(tester, '取消');
        expect(service.calls, isEmpty);

        await tester.tap(find.text('下载').first);
        await settle(tester);
        expect(tester.widget<TextField>(find.byType(TextField)).obscureText, isTrue);
        await tester.enterText(find.byType(TextField), ' hf_secret ');
        service.coverError = const RecCoverDownloadException(RecCoverDownloadError.forbidden, 'HTTP 403');
        await tap(tester, '下载');
        expect(service.calls, ['downloadCoverModel(animetimm_mnv4s_384, hf_secret)']);
        expect(find.textContaining('403：没有该模型的访问权限'), findsOneWidget);
        expect(find.textContaining('hf_secret'), findsNothing);
      });

      testWidgets('another one without', (tester) async {
        await pumpModels(tester);
        await tap(tester, '下载');
        expect(service.calls, ['downloadCoverModel(wd_vit_v3_224, null)']);
      });

      testWidgets('progress and cancel', (tester) async {
        await pumpModels(tester);
        service.coverDownload = (model: wdVitCoverModel, step: RecCoverDownloadStep.downloading, progress: (done: 44500000, total: 88983052));
        service.update([RecommendService.coverModelsId]);
        await tester.pump();
        expect(find.text('44.5 MB / 89.0 MB'), findsOneWidget);
        await tap(tester, '取消');
        expect(service.calls, ['cancelCoverDownload']);

        /// One at a time
        await tester.tap(find.text('下载').first);
        await settle(tester);
        expect(find.byType(TextField), findsNothing);

        service.coverDownload = (model: wdVitCoverModel, step: RecCoverDownloadStep.waiting, progress: null);
        service.update([RecommendService.coverModelsId]);
        await tester.pump();
        expect([find.text('等待本次刷新结束后检查'), find.text('取消')], everyElement(findsOneWidget));

        /// Too late to cancel
        service.coverDownload = (model: wdVitCoverModel, step: RecCoverDownloadStep.checking, progress: null);
        service.update([RecommendService.coverModelsId]);
        await tester.pump();
        expect(find.text('正在检查文件'), findsOneWidget);
        expect(find.text('取消'), findsNothing);
      });

      testWidgets('import', (tester) async {
        await pumpModels(tester);
        FilePicker.platform = _FakeFilePicker(null, service.calls);
        await tap(tester, '导入文件');
        expect(service.calls, isEmpty);

        service.calls.clear();
        Directory cache = Directory.systemTemp.createTempSync('jhentai_rec_cache_');
        addTearDown(() => cache.deleteSync(recursive: true));
        File picked = File(p.join(cache.path, 'model.onnx'))..writeAsStringSync('x');
        RecPickedFiles original = recPickedFiles;
        recPickedFiles = RecPickedFiles(operatingSystem: 'android', directories: () => [cache]);
        addTearDown(() => recPickedFiles = original);
        FilePicker.platform = _FakeFilePicker(picked.path, service.calls);
        service.coverError = const RecCoverInstallException(RecCoverInstallError.unknownFile);
        await tap(tester, '导入文件');
        expect(find.textContaining('不是支持的模型文件'), findsOneWidget);
        expect(service.calls, ['importCoverModel(${picked.path})']);
        expect([picked.existsSync(), service.pickedExisted], [false, [true]]);

        service.coverError = const RecCoverInstallException.selfTestFailed(0.5);
        await tap(tester, '导入文件');
        expect(find.textContaining('相似度 0.5000'), findsOneWidget);
        service.coverError = null;
        await tap(tester, '导入文件');
        expect(find.textContaining('相似度 0.5000'), findsNothing);
      });
    });

    testWidgets('a second tap while the picker opens does nothing', (tester) async {
      await pumpPage(tester);
      await tap(tester, '封面模型');
      Completer<void> answer = Completer();
      FilePicker.platform = _FakeFilePicker(null, service.calls, answer: answer.future);

      /// Of another model, it is the same picker
      await tester.tap(find.text('导入文件').first);
      await settle(tester);
      await tap(tester, '导入文件');
      expect(service.calls, ['pickFiles']);
      answer.complete();
      await settle(tester);
      await tap(tester, '导入文件');
      expect(service.calls, ['pickFiles', 'pickFiles']);

      /// It works again, also after an error
      FilePicker.platform = _FakeFilePicker(null, service.calls, answer: Future.value(), error: StateError('x'));
      await tap(tester, '导入文件');
      await tap(tester, '导入文件');
      expect(service.calls, hasLength(4));
    });

    testWidgets('leaving the app during a test is said in plain words', (tester) async {
      service.coverModelStates[1] = RecCoverModelState.installed;
      service.coverError = const RecCoverInterruptedException();
      await pumpPage(tester);
      await tap(tester, '封面模型');
      await tap(tester, '使用');
      expect(find.textContaining('测试期间应用切到了后台'), findsOneWidget);
      expect(find.textContaining('foreground'), findsNothing);
    });

    testWidgets('results of another model are gone when an import has changed it', (tester) async {
      setCovers(const RecCoverStats());
      service.comparison = [(backend: RecCoverBackend.cpu, isAvailable: true, result: (cosine: 1.0, medianMs: 123), error: null)];
      await pumpPage(tester);
      await tap(tester, '测试封面模型');
      await tap(tester, '比较推理后端');
      service.coverError = const RecCoverBackendUnavailableException(RecCoverBackend.nnapi, 'x');
      await tester.tap(find.byType(DropdownButton<RecCoverBackend>));
      await settle(tester);
      await tap(tester, 'NNAPI');
      List<Finder> texts = [find.textContaining('210 毫秒'), find.textContaining('123 毫秒'), find.textContaining('未启用 NNAPI')];
      expect(texts, everyElement(findsOneWidget));

      /// What an import does that keeps the model, then one that doesn't
      void import(RecCoverModelSpec model) {
        setCovers(RecCoverStats(model: model));
        service.update([RecommendService.statsId]);
        service.update([RecommendService.rankingId, RecommendService.resetId, RecommendService.coverModelsId]);
        service.update([RecommendService.statusId]);
      }

      import(builtInCoverModel);
      await tester.pump();
      expect(texts, everyElement(findsOneWidget));
      import(mobileNetV4CoverModel);
      await tester.pump();
      expect(texts, everyElement(findsNothing));
      await tap(tester, '测试封面模型');
      expect(texts.first, findsOneWidget);
    });

    group('backend', () {
      Future<void> select(WidgetTester tester, String label) async {
        await tester.tap(find.byType(DropdownButton<RecCoverBackend>));
        await settle(tester);
        await tap(tester, label);
      }

      testWidgets('is only kept if it works, threads are saved', (tester) async {
        await pumpPage(tester);
        service.coverError = const RecCoverInstallException.selfTestFailed(0.5);
        await select(tester, 'NNAPI');
        expect(find.text('未启用 NNAPI。在本机上的结果不正确（相似度 0.5000）'), findsOneWidget);
        expect(recommendSetting.coverBackend.value, RecCoverBackend.cpu);
        service.coverError = const RecCoverBackendUnavailableException(RecCoverBackend.xnnpack, 'x');
        await select(tester, 'XNNPACK');
        expect(find.text('未启用 XNNPACK。XNNPACK 在本机上不可用'), findsOneWidget);

        service.coverError = null;
        await select(tester, 'XNNPACK');
        expect(find.textContaining('未启用'), findsNothing);
        expect(recommendSetting.coverBackend.value, RecCoverBackend.xnnpack);
        expect(service.calls, ['selectCoverBackend(nnapi)', 'selectCoverBackend(xnnpack)', 'selectCoverBackend(xnnpack)']);

        await tap(tester, '2');
        await tap(tester, '4');
        expect(recommendSetting.coverThreads.value, 4);
      });

      testWidgets('offers those of the platform', (tester) async {
        for ((String, List<String>) row in [
          ('android', ['CPU', 'XNNPACK', 'NNAPI']),
          ('ios', ['CPU', 'XNNPACK', 'Core ML', 'Core ML (NN)']),
          ('linux', ['CPU', 'XNNPACK']),
        ]) {
          recommendSetting = RecommendSetting(operatingSystem: row.$1);
          await pumpPage(tester, width: 360);
          DropdownButton<RecCoverBackend> button = tester.widget(find.byType(DropdownButton<RecCoverBackend>));
          expect(button.items!.map((item) => item.value!.label), row.$2);
          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox());
        }
      });

      testWidgets('comparison', (tester) async {
        service.comparison = [
          (backend: RecCoverBackend.cpu, isAvailable: true, result: (cosine: 1.0, medianMs: 200), error: null),
          (backend: RecCoverBackend.xnnpack, isAvailable: true, result: null, error: 'broken'),
          (backend: RecCoverBackend.nnapi, isAvailable: false, result: null, error: 'x'),
        ];
        await pumpPage(tester);
        await tap(tester, '比较推理后端');
        expect(find.text('CPU: 相似度 1.0000（应为 1），每张 200 毫秒\nXNNPACK: 失败: broken\nNNAPI: 不可用'), findsOneWidget);
      });

      testWidgets('with a problem is named, and whether it was given up', (tester) async {
        await pumpPage(tester);
        for ((RecCoverBackendProblem problem, bool isGivenUp, String text) row in [
          (RecCoverBackendProblem.crashed, true, '应用在使用 NNAPI 时退出，已改回 CPU'),
          (RecCoverBackendProblem.crashed, false, '应用在测试 NNAPI 时退出'),
          (RecCoverBackendProblem.failed, true, 'NNAPI 无法使用或结果不正确，已改回 CPU'),
          (RecCoverBackendProblem.failed, false, '测试 NNAPI 时无法使用或结果不正确'),
        ]) {
          setCovers(RecCoverStats(backendProblem: (backend: RecCoverBackend.nnapi, problem: row.$1, isGivenUp: row.$2)));
          service.update([RecommendService.statsId]);
          await tester.pump();
          expect(find.textContaining(row.$3, findRichText: true), findsOneWidget);
          expect(find.textContaining('已改回', findRichText: true), row.$2 ? findsOneWidget : findsNothing);
        }
      });
    });

    testWidgets('the model is left alone during a run', (tester) async {
      service.coverModelStates[1] = RecCoverModelState.installed;
      service.isRunning = true;
      await pumpPage(tester);
      await tap(tester, '封面模型');
      for (String action in ['测试封面模型', '导入文件', '使用', '删除', '比较推理后端']) {
        await tap(tester, action);
      }
      expect(service.calls, isEmpty);
      expect(tester.widget<DropdownButton<RecCoverBackend>>(find.byType(DropdownButton<RecCoverBackend>)).onChanged, isNull);
    });
  });
}
