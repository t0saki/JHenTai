import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluttertoast/fluttertoast.dart';
import 'package:get/get.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_backend.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_branch.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_spec.dart';
import 'package:jhentai/src/fork/recommend/rec_scorer.dart';
import 'package:jhentai/src/fork/recommend/rec_sync_common.dart';
import 'package:jhentai/src/fork/recommend/recommend_service.dart';
import 'package:jhentai/src/fork/recommend/recommend_setting.dart';
import 'package:jhentai/src/fork/recommend/transfer/rec_transfer.dart';
import 'package:jhentai/src/l18n/locale_text.dart';
import 'package:jhentai/src/model/jh_layout.dart';
import 'package:jhentai/src/model/search_config.dart';
import 'package:jhentai/src/routes/routes.dart';
import 'package:jhentai/src/service/log.dart';
import 'package:jhentai/src/service/read_progress_service.dart';
import 'package:jhentai/src/setting/style_setting.dart';
import 'package:jhentai/src/setting/user_setting.dart';
import 'package:jhentai/src/utils/toast_util.dart';

import '../filter_test_util.dart';
import 'rec_test_util.dart';

/// Files can't be written in the fake time of widget tests
class SilentLog extends LogService {
  final List<Object> errors = [];

  @override
  void debug(Object msg, [bool withStack = false]) {}

  @override
  void info(Object msg, [bool withStack = false]) {}

  @override
  void warning(Object msg, [Object? error, bool withStack = false]) {}

  @override
  void error(Object msg, [Object? error, StackTrace? stackTrace]) => errors.add('$msg: $error');
}

const RecModelMeta testModelMeta = RecModelMeta(version: 3, trainedAt: 1798400000, nPos: 19000, nNeg: 57000, nFeatures: 61741, durationMs: 4000);

/// No database and no network. Runs end when the test calls [endRun].
class FakeRecommendService extends RecommendService {
  final List<String> calls = [];

  @override
  RecPhase phase = RecPhase.idle;
  @override
  RecSyncProgress? progress;
  @override
  bool isRunning = false;
  @override
  String? lastError;
  @override
  int? cooldownUntil;
  @override
  RecStats stats = const RecStats();
  @override
  RecModelMeta? modelMeta;

  List<RecRankedGallery> ranking = [];
  Object? rankingError;
  RecExplanation? explanation;
  bool isDismissStored = true;
  ({List<RecFeatureWeight> positive, List<RecFeatureWeight> negative}) features = (positive: [], negative: []);

  /// What a run that doesn't start or ends at once returns
  RecRunResult result = RecRunResult.completed;

  void _begin(String call) {
    calls.add(call);
    isRunning = true;
    update([RecommendService.statusId]);
  }

  void endRun({List<RecRankedGallery>? newRanking}) {
    if (newRanking != null) {
      ranking = newRanking;
      update([RecommendService.rankingId]);
    }
    isRunning = false;
    update([RecommendService.statusId]);
  }

  /// Ready to recommend, ranked by position
  void setUpSynced(int count) {
    stats = RecStats(favorites: 19000, trainableFavorites: 19000, siteFavorites: 19193, candidates: count, favoritesSyncedAt: 1798300000);
    modelMeta = testModelMeta;
    ranking = buildTestRanking(count);
  }

  @override
  Future<void> reloadState() async {}

  @override
  Future<List<RecRankedGallery>> buildRanking() async {
    calls.add('buildRanking');
    if (rankingError != null) {
      throw rankingError!;
    }
    return List.of(ranking);
  }

  @override
  Future<RecRunResult> refresh({bool manual = false}) async {
    calls.add('refresh($manual)');
    return result;
  }

  @override
  Future<RecRunResult> startInitialSync() async {
    _begin('startInitialSync');
    return RecRunResult.completed;
  }

  @override
  Future<RecRunResult> fullResyncFavorites() async {
    calls.add('fullResyncFavorites');
    return result;
  }

  @override
  Future<RecRunResult> retrain() async {
    calls.add('retrain');
    return result;
  }

  @override
  void cancel() => calls.add('cancel');

  @override
  Future<void> resetAll() async => calls.add('resetAll');

  @override
  Future<bool> changeFeed(SearchConfig feed) async {
    calls.add('changeFeed(${feed.keyword}, manga: ${feed.includeManga})');
    return true;
  }

  @override
  Future<void> setOldWorkInterval(int value) {
    calls.add('setOldWorkInterval($value)');
    return super.setOldWorkInterval(value);
  }

  @override
  Future<RecExplanation?> explain(int gid) async => explanation;

  @override
  Future<({List<RecFeatureWeight> positive, List<RecFeatureWeight> negative})> topFeatures({int positive = 40, int negative = 15}) async => features;

  @override
  Future<bool> dismiss(int gid) async {
    calls.add('dismiss($gid)');
    return isDismissStored;
  }

  @override
  Future<void> markOpened(int gid) async => calls.add('markOpened($gid)');

  /// What the cover model does, throws if set to an error
  Object coverModelResult = (cosine: 0.99991, medianMs: 210);

  @override
  Future<RecCoverSelfTestResult> testCoverModel() async {
    calls.add('testCoverModel');
    return coverModelResult is RecCoverSelfTestResult ? coverModelResult as RecCoverSelfTestResult : throw coverModelResult;
  }

  /// The state of the models of [recCoverModels], in their order
  List<RecCoverModelState> coverModelStates = [
    RecCoverModelState.inUse, RecCoverModelState.notInstalled, RecCoverModelState.notInstalled, RecCoverModelState.notInstalled, //
  ];

  @override
  List<({RecCoverModelSpec model, RecCoverModelState state})> get coverModels =>
      [for (int i = 0; i < recCoverModels.length; i++) (model: recCoverModels[i], state: coverModelStates[i])];

  @override
  RecCoverModelDownload? coverDownload;

  /// Thrown by everything that changes the cover model or its backend
  Object? coverError;

  Future<void> _change(String call) async {
    calls.add(call);
    if (coverError != null) {
      throw coverError!;
    }
  }

  /// Whether the file was there whenever an import could have read it
  final List<bool> pickedExisted = [];

  @override
  Future<RecCoverModelSpec> importCoverModel(String path) async {
    pickedExisted.add(File(path).existsSync());
    await _change('importCoverModel($path)');
    return recCoverModels[1];
  }

  @override
  Future<void> downloadCoverModel(RecCoverModelSpec model, {String? token}) => _change('downloadCoverModel(${model.id}, $token)');

  @override
  void cancelCoverDownload() => calls.add('cancelCoverDownload');

  @override
  Future<void> useCoverModel(RecCoverModelSpec model) => _change('useCoverModel(${model.id})');

  @override
  Future<void> deleteCoverModel(RecCoverModelSpec model) => _change('deleteCoverModel(${model.id})');

  @override
  Future<void> selectCoverBackend(RecCoverBackend backend) async {
    await _change('selectCoverBackend(${backend.name})');
    await recommendSetting.saveCoverBackend(backend);
  }

  List<RecCoverBackendResult> comparison = [];

  @override
  Future<List<RecCoverBackendResult>> compareCoverBackends() async => comparison;

  @override
  RecTransferStep? transferStep;

  @override
  List<RecCoverModelSpec> exportableModels = [];
  File exportedFile = File('/nowhere/export.zip');

  /// Thrown by the export and the import
  Object? transferError;

  @override
  Future<File> exportData({required bool withModels}) async {
    calls.add('exportData($withModels)');
    return transferError == null ? exportedFile : throw transferError!;
  }

  /// What the user is asked about
  RecImportSummary? importSummary;

  @override
  Future<bool> importData(String path, {required Future<bool> Function(RecImportSummary summary) confirm}) async {
    calls.add('importData($path)');
    pickedExisted.add(File(path).existsSync());
    if (transferError != null) {
      throw transferError!;
    }
    bool isConfirmed = await confirm(importSummary!);
    pickedExisted.add(File(path).existsSync());
    calls.add('confirmed: $isConfirmed');
    return isConfirmed;
  }

  @override
  Future<void> noteSavedCopy(String name) async => calls.add('noteSavedCopy($name)');

  @override
  Future<void> forgetSavedCopy() async => calls.add('forgetSavedCopy');

  @override
  Future<void> setUseCovers(bool value) async {
    calls.add('setUseCovers($value)');
    await recommendSetting.saveUseCovers(value);
  }
}

/// With 5 digits, which makes the tokens valid ones
const int testGidBase = 10000;

/// Best first. The gids are [testGidBase] + number, the titles 'Gallery <number>'.
List<RecRankedGallery> buildTestRanking(int count, {int from = 1}) {
  return [
    for (int number = from; number < from + count; number++)
      (
        gallery: buildRecGallery(testGidBase + number, title: 'Gallery $number', posted: 1798300000, tags: ['artist:someone', 'language:chinese']),
        score: 1.0 - number,
        display: 1.0 - number,
        isOld: false,
      ),
  ];
}

/// Replaces [recommendService] and everything else the pages need for every test
FakeRecommendService Function() setUpRecommendUi() {
  setUpWithoutDatabase();

  late FakeRecommendService service;
  RecommendService originalService = recommendService;
  LayoutMode originalLayout = styleSetting.actualLayout;
  LogService originalLog = log;

  setUp(() {
    log = SilentLog();
    recommendService = service = FakeRecommendService();
    userSetting = UserSetting();
    userSetting.ipbMemberId.value = 1;
    Get.put(ReadProgressService());
    styleSetting.listMode.value = ListMode.listWithoutTags;
    styleSetting.actualLayout = LayoutMode.mobileV2;
  });
  tearDown(() {
    log = originalLog;
    recommendService = originalService;
    styleSetting.actualLayout = originalLayout;
    userSetting = UserSetting();
    Get.reset();
  });
  return () => service;
}

Future<void> pumpRecommendUi(WidgetTester tester, Widget page) async {
  await tester.pumpWidget(GetMaterialApp(
    translations: LocaleText(),
    locale: const Locale('zh', 'CN'),
    home: page,
    getPages: [
      GetPage(name: Routes.details, page: () => const Text('details page')),
      GetPage(name: Routes.mobileV2Search, page: () => const Text('search page')),
    ],
  ));
  await settle(tester);
}

/// Without this, messages are silently dropped. Afterwards call [takeToast] whenever there may be one: its timer must not outlive the test.
void showToasts(WidgetTester tester) {
  initToast(tester.element(find.byType(Scaffold).first));
  addTearDown(() => FToast().context = null);
}

/// The message that is shown, null if there is none. It is gone afterwards.
Future<String?> takeToast(WidgetTester tester) async {
  Finder toast = find.byWidgetPredicate((widget) => '${widget.runtimeType}' == '_ToastStateFul');
  Finder text = find.descendant(of: toast, matching: find.byType(Text));
  String? message = text.evaluate().isEmpty ? null : tester.widget<Text>(text).data;
  FToast().removeQueuedCustomToasts();
  await tester.pump();
  return message;
}

/// Loading animations never end, [WidgetTester.pumpAndSettle] would time out
Future<void> settle(WidgetTester tester) async {
  for (int i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}
