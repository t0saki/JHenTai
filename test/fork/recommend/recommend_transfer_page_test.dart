import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_backend.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_spec.dart';
import 'package:jhentai/src/fork/recommend/page/recommend_picked_file.dart';
import 'package:jhentai/src/fork/recommend/page/recommend_text.dart';
import 'package:jhentai/src/fork/recommend/page/recommend_transfer_dialogs.dart';
import 'package:jhentai/src/fork/recommend/page/setting_recommend_page.dart';
import 'package:jhentai/src/fork/recommend/recommend_service.dart';
import 'package:jhentai/src/fork/recommend/transfer/rec_transfer.dart';
import 'package:jhentai/src/l18n/locale_text.dart';
import 'package:jhentai/src/service/log.dart';
import 'package:jhentai/src/service/path_service.dart';
import 'package:jhentai/src/setting/user_setting.dart';
import 'package:path/path.dart' as p;

import 'recommend_ui_test_util.dart';

class _FakeFilePicker extends FilePicker {
  final List<String> calls;
  final String? path;

  /// Like the picker of iOS, which writes the file there first
  final Directory? documents;

  /// The answer waits for this
  final Future<void>? answer;

  final Object? error;

  _FakeFilePicker(this.calls, this.path, {this.documents, this.answer, this.error});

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
    calls.add('pickFiles(${type.name})');
    await answer;
    if (error != null) {
      throw error!;
    }
    return path == null ? null : FilePickerResult([PlatformFile(name: 'x.zip', size: 1, path: path)]);
  }

  @override
  Future<String?> saveFile({
    String? dialogTitle,
    String? fileName,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Uint8List? bytes,
    bool lockParentWindow = false,
  }) async {
    calls.add('saveFile($fileName, ${bytes?.length})');
    if (documents != null) {
      File(p.join(documents!.path, fileName)).writeAsBytesSync(bytes!);
    }
    await answer;
    if (error != null) {
      throw error!;
    }
    return path;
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

  setUp(() => service = getService());

  Future<void> pumpPage(WidgetTester tester, {double width = 1000}) async {
    tester.view.physicalSize = Size(width, 3000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await pumpRecommendUi(tester, const SettingRecommendPage());
  }

  Future<void> tap(WidgetTester tester, String text) async {
    await tester.tap(find.text(text).last);
    await settle(tester);
  }

  bool isEnabled(WidgetTester tester, String text) => tester.widget<ListTile>(find.ancestor(of: find.text(text), matching: find.byType(ListTile)).first).enabled;

  List<Object> errors() => (log as SilentLog).errors;

  File createFile(String name) {
    Directory directory = Directory.systemTemp.createTempSync('jhentai_rec_page_test_');
    addTearDown(() => directory.deleteSync(recursive: true));
    return File(p.join(directory.path, name))..writeAsStringSync('content');
  }

  group('export', () {
    testWidgets('says what is in the file, without the models unless the user wants them', (tester) async {
      service.exportedFile = createFile('export.zip');
      await pumpPage(tester, width: 360);
      await tap(tester, '导出推荐数据');
      expect(find.textContaining('包含你的收藏列表和其他个人数据'), findsOneWidget);
      expect(find.byType(CheckboxListTile), findsNothing);
      await tap(tester, '取消');
      expect(service.calls, isEmpty);

      service.exportableModels = [mobileNetV4CoverModel, wdVitCoverModel];
      await tap(tester, '导出推荐数据');
      expect(tester.widget<CheckboxListTile>(find.byType(CheckboxListTile)).value, isFalse);
      expect(find.text('包含已安装的封面模型（163.1 MB）'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tap(tester, '确定');
      expect(find.text('export.zip\n0.0 MB'), findsOneWidget);
      await tap(tester, '关闭');

      await tap(tester, '导出推荐数据');
      await tester.tap(find.byType(CheckboxListTile));
      await settle(tester);
      await tap(tester, '确定');
      expect(service.calls, ['exportData(false)', 'exportData(true)']);
    });

    testWidgets('a failure is logged without paths', (tester) async {
      service.transferError = const FileSystemException('Cannot open', '/data/secret');
      await pumpPage(tester);
      await tap(tester, '导出推荐数据');
      await tap(tester, '确定');
      expect(errors(), [allOf(contains('Export the data'), isNot(contains('secret')))]);
      showToasts(tester);
      service.transferError = const RecTransferException(RecTransferError.modelFailed, model: 'some_model');
      await tap(tester, '导出推荐数据');
      await tap(tester, '确定');
      expect(await takeToast(tester), contains('some_model'));
      expect(find.byType(RecommendExportedDialog), findsNothing);
    });

    Future<void> pumpExported(WidgetTester tester, File file, {required String operatingSystem, int? size}) async {
      await pumpRecommendUi(tester, Scaffold(body: RecommendExportedDialog(file: file, size: size ?? file.lengthSync(), operatingSystem: operatingSystem)));
    }

    /// The files are real ones
    Future<void> tapAndWait(WidgetTester tester, String text) async {
      await tester.runAsync(() async {
        await tester.tap(find.text(text));
        await Future.delayed(const Duration(milliseconds: 200));
      });
      await settle(tester);
    }

    testWidgets('on a desktop it is copied to where the user wants it', (tester) async {
      File file = createFile('export.zip');
      String target = p.join(file.parent.path, 'copy.zip');
      FilePicker.platform = _FakeFilePicker(service.calls, target);
      await pumpExported(tester, file, operatingSystem: 'linux', size: 100 << 20);
      expect(find.text('分享…'), findsNothing);
      await tapAndWait(tester, '保存到…');
      expect([service.calls, File(target).readAsStringSync()], [['saveFile(export.zip, null)'], 'content']);
    });

    testWidgets('on a phone the picker gets the content, unless it is too large', (tester) async {
      File file = createFile('export.zip');
      FilePicker.platform = _FakeFilePicker(service.calls, '/somewhere');
      await pumpExported(tester, file, operatingSystem: 'android', size: 64 << 20);
      await tapAndWait(tester, '保存到…');
      expect(service.calls, ['saveFile(export.zip, 7)']);

      await tester.pumpWidget(const SizedBox());
      await pumpExported(tester, file, operatingSystem: 'android', size: (64 << 20) + 1);
      expect([find.text('保存到…'), find.text('分享…')], [findsNothing, findsOneWidget]);
      expect(find.textContaining('文件太大'), findsOneWidget);
    });

    testWidgets('the user is told how a save or a share ended, and can not begin another one meanwhile', (tester) async {
      File file = createFile('export.zip');
      await pumpExported(tester, file, operatingSystem: 'android');
      showToasts(tester);
      List<bool> areEnabled() => [for (String text in ['保存到…', '分享…']) tester.widget<TextButton>(find.widgetWithText(TextButton, text)).enabled];

      Completer<void> answer = Completer();
      FilePicker.platform = _FakeFilePicker(service.calls, '/somewhere', answer: answer.future);
      await tapAndWait(tester, '保存到…');
      expect([areEnabled(), await takeToast(tester)], [[false, false], null]);
      answer.complete();
      await settle(tester);
      expect([areEnabled(), await takeToast(tester)], [[true, true], '成功']);

      /// Cancelled
      FilePicker.platform = _FakeFilePicker(service.calls, null);
      await tapAndWait(tester, '保存到…');
      expect([areEnabled(), await takeToast(tester), service.calls, errors()], [[true, true], null, hasLength(2), isEmpty]);

      FilePicker.platform = _FakeFilePicker(service.calls, null, error: const FileSystemException('No space', '/secret'));
      await tapAndWait(tester, '保存到…');
      expect([areEnabled(), await takeToast(tester)], [[true, true], '失败']);
      expect(errors(), [allOf(contains('Hand over'), contains('No space'), isNot(contains('secret')))]);

      /// The system says how a share ended, but not reliably
      const MethodChannel channel = MethodChannel('dev.fluttercommunity.plus/share');
      Object? shareError;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (_) async => shareError == null ? 'done' : throw shareError);
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
      await tapAndWait(tester, '分享…');
      expect([areEnabled(), await takeToast(tester), errors()], [[true, true], null, hasLength(1)]);
      shareError = PlatformException(code: 'x');
      await tapAndWait(tester, '分享…');
      expect([areEnabled(), await takeToast(tester), errors()], [[true, true], '失败', hasLength(2)]);
    });

    group('on iOS', () {
      late File file;
      late Directory documents;
      late File copy;
      late String original;

      setUp(() {
        file = createFile('export.zip');
        documents = Directory(p.join(file.parent.path, 'Documents'))..createSync();
        copy = File(p.join(documents.path, 'export.zip'));
        original = '/private${copy.path}';
        Directory? before = pathService.appDocDir;
        pathService.appDocDir = documents;
        addTearDown(() => pathService.appDocDir = before);
      });

      /// [target] is what the picker returns
      Future<void> save(WidgetTester tester, String? target) async {
        FilePicker.platform = _FakeFilePicker(service.calls, target, documents: documents);
        await tapAndWait(tester, '保存到…');
      }

      testWidgets('the copy the picker leaves in the documents is deleted', (tester) async {
        await pumpExported(tester, file, operatingSystem: 'ios');
        await save(tester, '/elsewhere/export.zip');
        expect(copy.existsSync(), isFalse);
        await save(tester, null);
        expect(copy.existsSync(), isFalse);

        /// Noted before it is written, in case that the app ends
        const List<String> once = ['noteSavedCopy(export.zip)', 'saveFile(export.zip, 7)', 'forgetSavedCopy'];
        expect(service.calls, [...once, ...once]);
      });

      testWidgets('also if saving fails', (tester) async {
        await pumpExported(tester, file, operatingSystem: 'ios');
        FilePicker.platform = _FakeFilePicker(service.calls, null, documents: documents, error: StateError('x'));
        await tapAndWait(tester, '保存到…');
        expect([copy.existsSync(), service.calls.last, errors()], [false, 'forgetSavedCopy', hasLength(1)]);
      });

      for (String? next in ['/elsewhere/export.zip', null]) {
        testWidgets('but not after the user has saved it there, then ${next ?? 'cancelled'}', (tester) async {
          await pumpExported(tester, file, operatingSystem: 'ios');
          await save(tester, original);
          expect(copy.existsSync(), isTrue);
          await save(tester, next);
          expect(copy.readAsStringSync(), 'content');
          expect(service.calls.where((call) => call.startsWith('saveFile')), hasLength(2));

          /// The start of the app must not delete it either
          expect(service.calls.where((call) => call.startsWith('noteSavedCopy')), hasLength(1));
        });
      }

      testWidgets('Android has no such copy', (tester) async {
        await pumpExported(tester, file, operatingSystem: 'android');
        await save(tester, '/elsewhere/export.zip');
        expect(copy.existsSync(), isTrue);
        expect(service.calls, ['saveFile(export.zip, 7)']);
      });
    });

    testWidgets('it is shared by its path, with the origin an iPad needs', (tester) async {
      const MethodChannel channel = MethodChannel('dev.fluttercommunity.plus/share');
      List<MethodCall> calls = [];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return 'done';
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
      File file = createFile('export.zip');
      await pumpExported(tester, file, operatingSystem: 'android');
      await tapAndWait(tester, '分享…');
      Map arguments = calls.single.arguments;
      expect(arguments['paths'], [file.path]);
      expect([arguments['originWidth'], arguments['originHeight']], everyElement(isPositive));
      expect(arguments['originWidth'], lessThanOrEqualTo(Get.width));
      expect(arguments['originHeight'], lessThanOrEqualTo(Get.height));
      expect(file.existsSync(), isTrue);
    });
  });

  group('import', () {
    late File picked;

    setUp(() {
      picked = createFile('x.zip');
      RecPickedFiles original = recPickedFiles;
      recPickedFiles = RecPickedFiles(operatingSystem: 'android', directories: () => [picked.parent]);
      addTearDown(() => recPickedFiles = original);
      FilePicker.platform = _FakeFilePicker(service.calls, picked.path);
      service.importSummary = const RecImportSummary(
        createdAt: 1798400000,
        app: '8.0.14+328',
        platform: 'android',
        favorites: 19000,
        covers: [(model: 'wd_vit_v3_224', count: 1200, isUsable: false), (model: 'anime_ages_mnv3_384', count: 5, isUsable: true)],
        newModels: [mobileNetV4CoverModel],
        activeModel: builtInCoverModel,
      );
    });

    testWidgets('asks with everything that matters, then the copy of the picker is deleted', (tester) async {
      await pumpPage(tester, width: 360);
      await tap(tester, '导入推荐数据');
      for (String text in [
        '导出于 ${formatRecTime(1798400000)}，版本 8.0.14+328，系统 android',
        '收藏：19,000',
        '已分析的封面：wd_vit_v3_224 1,200, anime_ages_mnv3_384 5',
        '将安装的封面模型：animetimm_mnv4s_384 (74.1 MB)',
      ]) {
        expect(find.text(text), findsOneWidget, reason: text);
      }
      expect(find.textContaining('文件里也没有的模型分析的：wd_vit_v3_224，因此无法使用。导入后会改用 anime_ages_mnv3_384'), findsOneWidget);
      expect(find.textContaining('将全部被替换'), findsOneWidget);
      expect(tester.takeException(), isNull);
      showToasts(tester);
      await tap(tester, '取消');
      expect(service.calls, ['pickFiles(any)', 'importData(${picked.path})', 'confirmed: false']);
      expect([picked.existsSync(), service.pickedExisted], [false, [true, true]]);
      expect(await takeToast(tester), isNull);

      service.calls.clear();
      service.importSummary = const RecImportSummary(
        createdAt: 1798400000, app: '?', platform: '?', favorites: 0, covers: [], newModels: [], activeModel: builtInCoverModel, //
      );
      await tap(tester, '导入推荐数据');
      expect([find.textContaining('无法使用'), find.textContaining('将安装')], everyElement(findsNothing));
      await tap(tester, '确定');
      expect(service.calls, ['pickFiles(any)', 'importData(${picked.path})', 'confirmed: true']);
      expect(await takeToast(tester), '成功');
    });

    testWidgets('a second tap while the picker opens does nothing', (tester) async {
      await pumpPage(tester);
      Completer<void> answer = Completer();
      FilePicker.platform = _FakeFilePicker(service.calls, null, answer: answer.future);
      await tap(tester, '导入推荐数据');
      await tap(tester, '导入推荐数据');
      expect(service.calls, ['pickFiles(any)']);
      answer.complete();
      await settle(tester);

      /// It works again, also after an error
      FilePicker.platform = _FakeFilePicker(service.calls, null, error: StateError('x'));
      await tap(tester, '导入推荐数据');
      FilePicker.platform = _FakeFilePicker(service.calls, null);
      await tap(tester, '导入推荐数据');
      expect(service.calls, ['pickFiles(any)', 'pickFiles(any)', 'pickFiles(any)']);
    });

    testWidgets('nothing picked, or a failure', (tester) async {
      await pumpPage(tester);
      showToasts(tester);
      FilePicker.platform = _FakeFilePicker(service.calls, null);
      await tap(tester, '导入推荐数据');
      expect(service.calls, ['pickFiles(any)']);
      expect(await takeToast(tester), isNull);

      service.calls.clear();
      FilePicker.platform = _FakeFilePicker(service.calls, picked.path);
      service.transferError = const RecTransferException(RecTransferError.damaged, detail: 'manifest');
      await tap(tester, '导入推荐数据');
      expect(service.calls, ['pickFiles(any)', 'importData(${picked.path})']);
      expect(picked.existsSync(), isFalse);
      expect(errors(), [contains('damaged, manifest')]);
      expect(await takeToast(tester), '文件已损坏，未做任何更改');
    });

    test('every error has a text', () {
      Map<RecTransferError, String> textsIn(Locale? locale) {
        Get.locale = locale;
        return {
          for (RecTransferError reason in RecTransferError.values)
            reason: describeRecTransferError(RecTransferException(reason, model: 'some_model', detail: 'secret')),
        };
      }

      addTearDown(() {
        Get.clearTranslations();
        Get.locale = null;
      });
      Get.clearTranslations();
      Map<RecTransferError, String> keys = textsIn(null);
      Get.addTranslations(LocaleText().keys);
      Map<RecTransferError, String> english = textsIn(const Locale('en', 'US'));
      Map<RecTransferError, String> chinese = textsIn(const Locale('zh', 'CN'));

      /// Without a translation it is the key, and without a Chinese one the English text
      for (RecTransferError reason in RecTransferError.values) {
        expect(english[reason], isNot(keys[reason]), reason: '$reason');
        expect(chinese[reason], isNot(anyOf(keys[reason], english[reason])), reason: '$reason');
        expect(english[reason], isNot(contains('secret')));
      }
      expect(english.values.toSet(), hasLength(RecTransferError.values.length));
      expect([english[RecTransferError.modelFailed], chinese[RecTransferError.modelFailed]], everyElement(contains('some_model')));
    });
  });

  testWidgets('needs a login', (tester) async {
    userSetting.ipbMemberId.value = null;
    FilePicker.platform = _FakeFilePicker(service.calls, '/cache/x.zip');
    await pumpPage(tester);
    await tap(tester, '导入推荐数据');
    await tap(tester, '导出推荐数据');
    expect([service.calls, find.byType(AlertDialog)], [isEmpty, findsNothing]);
  });

  testWidgets('only one thing at a time', (tester) async {
    await pumpPage(tester);
    expect([isEnabled(tester, '导出推荐数据'), isEnabled(tester, '导入推荐数据')], [true, true]);

    /// An import needs what a run uses, an export only makes a copy
    service.isRunning = true;
    service.update([RecommendService.statusId]);
    await tester.pump();
    expect([isEnabled(tester, '导出推荐数据'), isEnabled(tester, '导入推荐数据')], [true, false]);

    service.isRunning = false;
    for ((RecTransferStep, String) row in [(RecTransferStep.exporting, '正在导出'), (RecTransferStep.importing, '正在导入')]) {
      service.transferStep = row.$1;
      service.update([RecommendService.statusId]);
      await tester.pump();
      expect(find.text(row.$2), findsOneWidget);
      for (String action in ['导出推荐数据', '导入推荐数据', '立即刷新', '重新训练模型', '清空推荐数据', '测试封面模型', '比较推理后端']) {
        expect(isEnabled(tester, action), isFalse, reason: action);
      }
      expect(tester.widget<DropdownButton<RecCoverBackend>>(find.byType(DropdownButton<RecCoverBackend>)).onChanged, isNull);
    }

    /// An import that waits for a refresh says so
    service.isRunning = true;
    service.update([RecommendService.statusId]);
    await tester.pump();
    expect([find.text('等待本次刷新结束后检查'), find.text('正在导入')], [findsOneWidget, findsNothing]);
  });
}
