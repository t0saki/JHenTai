import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_backend.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_branch.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_encoder.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_model_store.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_spec.dart';
import 'package:jhentai/src/fork/recommend/rec_constants.dart';
import 'package:jhentai/src/fork/recommend/rec_dao.dart';
import 'package:jhentai/src/fork/recommend/recommend_service.dart';
import 'package:jhentai/src/fork/recommend/recommend_setting.dart';
import 'package:path/path.dart' as p;

import '../../filter_test_util.dart';
import '../rec_test_util.dart';
import 'rec_cover_test_util.dart';

void main() {
  setUpLog();
  setUpCoverSettings();

  late RecDao dao;
  late RecCoverModelStore models;
  late Directory downloads;
  late RecCoverBranch branch;

  /// Every encoder that was made, with its model, its file and its backend
  late List<({String model, String? path, RecCoverRuntime runtime, FakeCoverEncoder encoder})> encoders;
  late void Function(RecCoverRuntime runtime, FakeCoverEncoder encoder) onCreate;

  setUp(() {
    dao = openMemoryDao();
    models = buildModelStore();
    downloads = Directory.systemTemp.createTempSync('jhentai_rec_cover_download_');
    encoders = [];
    onCreate = (_, __) {};
    branch = RecCoverBranch(
      dao: dao,
      models: models,
      source: FakeCoverSource(),
      createEncoder: (spec, file, runtime) {
        FakeCoverEncoder encoder = FakeCoverEncoder();
        encoders.add((model: spec.id, path: file?.path, runtime: runtime, encoder: encoder));
        onCreate(runtime, encoder);
        return encoder;
      },
      decode: fakeDecodeCover,
      loadAsset: loadTestAsset,
    );
  });
  tearDown(() async {
    downloads.deleteSync(recursive: true);
    await dao.close();
  });

  File download(String content) => File(p.join(downloads.path, 'model.onnx'))..writeAsStringSync(content);

  File installed(RecCoverModelSpec model) => models.fileOf(model)!;

  /// Everything in the directory of the models
  List<String> stored() {
    Directory directory = installed(importableTestSpec).parent;
    return directory.existsSync() ? ([for (FileSystemEntity file in directory.listSync()) p.basename(file.path)]..sort()) : [];
  }

  Matcher throwsInstall(RecCoverInstallError reason) => throwsA(isA<RecCoverInstallException>().having((e) => e.reason, 'reason', reason));

  group('registry', () {
    test('is complete', () {
      expect(recCoverModels.map((model) => model.id), ['anime_ages_mnv3_384', 'animetimm_mnv4s_384', 'animetimm_mnv3l_384', 'wd_vit_v3_224']);
      expect(recCoverModels.map((model) => model.isBuiltIn), [true, false, false, false]);
      expect(recCoverModels.map((model) => model.origin?.needsToken), [null, true, true, false]);
      expect(recCoverModels.map((model) => model.isBgr), [false, false, false, true]);
      expect(recCoverModels.map((model) => model.origin?.sha256).toSet(), hasLength(4));
      for (RecCoverModelSpec model in recCoverModels) {
        expect([model.mean, model.std], everyElement(hasLength(3)));
        expect(File(model.selfTestVectorAsset).lengthSync(), model.dimension * 4);

        /// The size of a PNG is at the same place in every file
        ByteData png = ByteData.sublistView(File(model.selfTestImageAsset).readAsBytesSync());
        expect([png.getUint32(16), png.getUint32(20)], [model.inputSize, model.inputSize]);

        RecCoverModelOrigin? origin = model.origin;
        if (origin != null) {
          expect(origin.sha256, matches(RegExp(r'^[0-9a-f]{64}$')));
          expect(Uri.parse(origin.url).scheme, 'https');

          /// The token goes to this host only
          expect(Uri.parse(origin.url).host == 'huggingface.co', origin.needsToken);
          expect(origin.url, startsWith(origin.needsToken ? '${origin.page}/resolve/' : 'https://github.com/t0saki/JHenTai/releases/download/'));
        }
      }
    });

    test('the files lie next to the database', () {
      RecCoverModelStore store = RecCoverModelStore();
      expect(store.fileOf(builtInCoverModel), isNull);
      expect(p.split(store.fileOf(wdVitCoverModel)!.path).reversed.take(2), ['wd_vit_v3_224.onnx', 'fork_cover_model']);
      expect(store.active, same(builtInCoverModel));
    });

    test('files are recognized by their hash', () async {
      expect(await models.identify(download(importableTestBytes)), same(importableTestSpec));
      expect(await models.identify(download(otherTestBytes)), same(otherTestSpec));
      expect(await models.identify(download('$importableTestBytes ')), isNull);
      expect(await models.identify(download('')), isNull);
      await expectLater(models.identify(File(p.join(downloads.path, 'none'))), throwsA(isA<FileSystemException>()));
    });
  });

  group('the model in use', () {
    late RecCoverModelStore store;

    setUp(() => store = RecCoverModelStore(directory: () => Directory(p.join(downloads.path, 'models'))));

    void put(RecCoverModelSpec model) => store.fileOf(model)!
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('');

    test('is the chosen one as long as its file is there', () async {
      put(wdVitCoverModel);
      put(mobileNetV3CoverModel);
      expect(store.active, same(builtInCoverModel));
      await store.activate(wdVitCoverModel);
      expect(store.active, same(wdVitCoverModel));
      store.fileOf(wdVitCoverModel)!.deleteSync();
      expect(store.active, same(builtInCoverModel));
      put(wdVitCoverModel);
      expect(store.active, same(wdVitCoverModel));

      recommendSetting.coverModel.value = 'from another version';
      expect(store.active, same(builtInCoverModel));
    });

    test('is the imported one of an installation that has no setting for it yet', () async {
      put(mobileNetV4CoverModel);
      expect(store.active, same(mobileNetV4CoverModel));

      /// Chosen by the user, so the file doesn't matter any more
      await store.activate(builtInCoverModel);
      expect(store.active, same(builtInCoverModel));
    });

    test('does not change by installing one, not even that one', () async {
      put(wdVitCoverModel);
      File partial = await store.createPartialFile(mobileNetV4CoverModel, isDownload: true)
        ..writeAsStringSync('');
      await store.install(partial, mobileNetV4CoverModel);
      expect([store.isInstalled(mobileNetV4CoverModel), store.active], [true, same(builtInCoverModel)]);
    });

    test('does not change by installing the one of the setting again, whose file was gone', () async {
      await store.activate(wdVitCoverModel);
      expect(store.active, same(builtInCoverModel));
      File partial = await store.createPartialFile(wdVitCoverModel, isDownload: true)
        ..writeAsStringSync('');
      await store.install(partial, wdVitCoverModel);
      expect([store.isInstalled(wdVitCoverModel), store.active], [true, same(builtInCoverModel)]);

      /// But the one in use stays it
      await store.activate(wdVitCoverModel);
      partial = await store.createPartialFile(wdVitCoverModel, isDownload: true)
        ..writeAsStringSync('');
      await store.install(partial, wdVitCoverModel);
      expect(store.active, same(wdVitCoverModel));
    });

    test('is the built-in one after deleting it, others are left alone', () async {
      put(wdVitCoverModel);
      put(mobileNetV3CoverModel);
      await store.activate(wdVitCoverModel);
      await store.delete(mobileNetV3CoverModel);
      expect([store.active, store.isInstalled(mobileNetV3CoverModel)], [same(wdVitCoverModel), false]);
      await store.delete(wdVitCoverModel);
      expect([store.active, recommendSetting.coverModel.value], [same(builtInCoverModel), builtInCoverModel.id]);
    });

    test('partial files are deleted, and never count', () async {
      put(mobileNetV3CoverModel);
      for (bool isDownload in [true, false]) {
        (await store.createPartialFile(mobileNetV4CoverModel, isDownload: isDownload)).writeAsStringSync('half');
      }
      expect(store.active, same(builtInCoverModel));
      await store.deletePartialFiles();
      expect(store.fileOf(mobileNetV3CoverModel)!.parent.listSync().map((file) => p.basename(file.path)), ['animetimm_mnv3l_384.onnx']);
    });
  });

  group('import', () {
    test('an unknown file is refused before anything is copied', () async {
      await expectLater(branch.importModel(download('something else')), throwsInstall(RecCoverInstallError.unknownFile));
      expect([models.active, stored(), encoders], [same(testCoverSpec), isEmpty, isEmpty]);
    });

    test('a known file that works is installed, and used when the user says so', () async {
      File file = download(importableTestBytes);
      expect(await branch.importModel(file), same(importableTestSpec));
      expect(await branch.importModel(download(otherTestBytes)), same(otherTestSpec));
      expect([models.active, stored()], [same(testCoverSpec), ['imported.onnx', 'other.onnx']]);
      expect([installed(importableTestSpec).readAsStringSync(), file.existsSync()], [importableTestBytes, true]);

      /// Tested before it got its name, and not kept
      expect((encoders.first.model, encoders.first.path), ('imported', '${installed(importableTestSpec).path}.import.part'));
      expect(encoders.map((e) => e.encoder.releases), [1, 1]);

      await branch.useModel(importableTestSpec);
      await branch.selfTest();
      expect((encoders.last.model, encoders.last.path, encoders.length), ('imported', installed(importableTestSpec).path, 3));
      expect((await branch.loadStats()).model, same(importableTestSpec));

      await branch.deleteModel(importableTestSpec);
      expect([models.active, stored()], [same(testCoverSpec), ['other.onnx']]);
      await expectLater(branch.useModel(importableTestSpec), throwsA(isA<RecCoverModelMissingException>()));
    });

    test('one that gives something else, or can not be loaded, is refused and deleted', () async {
      for (Float32List output in [
        Float32List.fromList([0.5, -0.2, 1]),
        Float32List.fromList([double.nan, 0, 0]),
        Float32List(3),
      ]) {
        onCreate = (_, encoder) => encoder.output = (_) => output;
        await expectLater(branch.importModel(download(importableTestBytes)), throwsInstall(RecCoverInstallError.selfTestFailed));
        expect([models.active, stored(), encoders.last.encoder.releases], [same(testCoverSpec), isEmpty, 1]);
      }
      onCreate = (_, encoder) => encoder.onLoad = () => throw StateError('bad graph');
      await expectLater(branch.importModel(download(importableTestBytes)), throwsStateError);
      expect(stored(), isEmpty);
    });

    test('is tested on the CPU, whatever is chosen, and does not cost a working file', () async {
      await branch.importModel(download(importableTestBytes));
      recommendSetting.coverBackend.value = RecCoverBackend.nnapi;
      recommendSetting.coverThreads.value = 4;
      onCreate = (_, encoder) => encoder.onLoad = () => throw StateError('no memory');
      await expectLater(branch.importModel(download(importableTestBytes)), throwsStateError);
      expect(encoders.last.runtime, (backend: RecCoverBackend.cpu, threads: 4));
      expect(stored(), ['imported.onnx']);
    });
  });

  test('embeddings, scores and head of the other model do not count after a switch', () async {
    await dao.upsertFavorites([for (int i = 0; i < 100; i++) RecFavorite(gid: 10001 + i * 2, token: 't', seq: i)]);
    await dao.upsertGalleries([for (int i = 0; i < 100; i++) buildRecGallery(10001 + i * 2, thumb: 'https://ehgt.org/${10001 + i * 2}.webp')]);
    await dao.insertCandidates([for (int gid = 20000; gid < 20300; gid++) buildRecGallery(gid, thumb: 'https://ehgt.org/$gid.webp')], source: 'feed', now: 0);
    await dao.updateScores({for (int gid = 20000; gid < 20300; gid++) gid: 1}, modelVersion: 1);
    Future<void> run(int budget) => branch.run(budget: budget, now: 1000, check: () {});

    await run(600);
    expect((await branch.loadStats()).head!.model, testModelId);
    expect(await branch.loadScores(), hasLength(300));

    await branch.importModel(download(importableTestBytes));
    expect(await branch.loadScores(), hasLength(300));
    await branch.useModel(importableTestSpec);
    RecCoverStats stats = await branch.loadStats();
    expect([stats.embeddedFavorites, stats.embeddedCandidates, stats.head], [0, 0, null]);
    expect(await branch.loadScores(), isEmpty);

    /// Replaced step by step
    await run(150);
    stats = await branch.loadStats();
    expect([stats.embeddedFavorites, stats.embeddedCandidates, stats.head], [75, 75, null]);
    await run(600);
    stats = await branch.loadStats();
    expect([stats.embeddedFavorites, stats.embeddedCandidates, stats.head!.model, stats.head!.version], [100, 300, 'imported', 2]);
    expect(await branch.loadScores(), hasLength(300));

    /// Another backend or number of threads changes none of that
    await branch.selectBackend(RecCoverBackend.xnnpack);
    recommendSetting.coverThreads.value = 4;
    int count = encoders.length;
    await run(600);
    expect([await branch.loadScores(), encoders.length], [hasLength(300), count]);

    await branch.useModel(testCoverSpec);
    expect([(await branch.loadStats()).head, await branch.loadScores()], [null, isEmpty]);
  });

  test('the service forgets the error of the other model and reads the state again', () async {
    RecommendService service = RecommendService(dao: dao, gate: FakeClock().gate(dao), coverBranch: branch, memberId: () => 1);
    await service.reloadState();
    await dao.setKv(RecKvKeys.coverLastError, 'x');
    await expectLater(service.importCoverModel(download('?').path), throwsInstall(RecCoverInstallError.unknownFile));

    int rankings = 0;
    service.addListenerId(RecommendService.rankingId, () => rankings++);
    await service.importCoverModel(download(importableTestBytes).path);
    expect([await dao.getKv(RecKvKeys.coverLastError), rankings], ['x', 0]);
    expect(service.coverModels.map((entry) => entry.state), [RecCoverModelState.inUse, RecCoverModelState.installed, RecCoverModelState.notInstalled]);

    await service.useCoverModel(importableTestSpec);
    expect([service.stats.covers.model, service.stats.covers.lastError, rankings], [same(importableTestSpec), null, 1]);
    expect(service.coverModels.map((entry) => entry.state), [RecCoverModelState.installed, RecCoverModelState.inUse, RecCoverModelState.notInstalled]);
    await service.deleteCoverModel(importableTestSpec);
    expect([service.stats.covers.model, rankings], [same(testCoverSpec), 2]);
  });

  group('backend', () {
    const RecCoverBackend cpu = RecCoverBackend.cpu;
    const RecCoverBackend xnnpack = RecCoverBackend.xnnpack;
    const RecCoverBackend nnapi = RecCoverBackend.nnapi;
    Future<({RecCoverBackend backend, RecCoverBackendProblem problem, bool isGivenUp})?> problem() async => (await branch.loadStats()).backendProblem;

    /// What a crash leaves behind
    Future<void> crash(RecCoverBackend backend) => dao.setKv(RecKvKeys.coverStarting, backend.name);

    /// XNNPACK works, NNAPI computes nonsense
    void breakNnapi() => onCreate = (runtime, encoder) {
          if (runtime.backend == nnapi) {
            encoder.output = (_) => Float32List.fromList([0, 1, 0]);
          }
        };

    Future<void> addFavorites(int count) async {
      await dao.upsertFavorites([for (int i = 0; i < count; i++) RecFavorite(gid: 10001 + i * 2, token: 't', seq: i)]);
      await dao.upsertGalleries([for (int i = 0; i < count; i++) buildRecGallery(10001 + i * 2, thumb: 'https://ehgt.org/${10001 + i * 2}.webp')]);
    }

    Future<void> run() => branch.run(budget: 100, now: 1000, check: () {});

    test('is only kept if the self-test passes with it', () async {
      breakNnapi();
      await expectLater(branch.selectBackend(nnapi), throwsInstall(RecCoverInstallError.selfTestFailed));
      expect(recommendSetting.coverBackend.value, cpu);

      recommendSetting.coverThreads.value = 4;
      await branch.selectBackend(xnnpack);
      expect(recommendSetting.coverBackend.value, xnnpack);
      expect(encoders.last.runtime, (backend: xnnpack, threads: 4));
      await expectLater(branch.selectBackend(nnapi), throwsInstall(RecCoverInstallError.selfTestFailed));
      expect(recommendSetting.coverBackend.value, xnnpack);

      onCreate = (runtime, encoder) => encoder.onLoad = () => throw RecCoverBackendUnavailableException(runtime.backend, 'x');
      await expectLater(branch.selectBackend(nnapi), throwsA(isA<RecCoverBackendUnavailableException>()));
      expect(recommendSetting.coverBackend.value, xnnpack);

      /// Needs no test
      int count = encoders.length;
      await branch.selectBackend(cpu);
      expect([recommendSetting.coverBackend.value, encoders.length], [cpu, count]);
      expect(encoders.map((e) => e.encoder.releases), everyElement(1));
    });

    test('comparison', () async {
      onCreate = (runtime, encoder) => encoder.onLoad = () => switch (runtime.backend) {
            RecCoverBackend.cpu => null,
            RecCoverBackend.xnnpack => throw const RecCoverBackendUnavailableException(xnnpack, 'not in this build'),
            _ => throw StateError('driver'),
          };
      recommendSetting.coverThreads.value = 4;
      List<RecCoverBackendResult> results = await branch.compareBackends();
      expect(results.map((result) => (result.backend, result.isAvailable, result.result == null)), [(cpu, true, false), (xnnpack, false, true), (nnapi, true, true)]);
      expect(results.first.result!.cosine, closeTo(1, 1e-6));
      expect([results[1].error, results[2].error], [contains('not in this build'), contains('driver')]);
      expect(encoders.map((e) => e.runtime), [for (RecCoverBackend backend in [cpu, xnnpack, nnapi]) (backend: backend, threads: 4)]);
      expect([recommendSetting.coverBackend.value, await problem()], [cpu, null]);
    });

    test('those of another platform are not offered, and not compared', () async {
      const List<RecCoverBackend> apple = [cpu, xnnpack, RecCoverBackend.coreMlProgram, RecCoverBackend.coreMlNeuralNetwork];
      for ((String, List<RecCoverBackend>) row in [
        ('android', [cpu, xnnpack, nnapi]), ('ios', apple), ('macos', apple), ('linux', [cpu, xnnpack]), ('windows', [cpu, xnnpack]), //
      ]) {
        recommendSetting = RecommendSetting(operatingSystem: row.$1);
        expect(recommendSetting.coverBackendOptions, row.$2);
        expect((await branch.compareBackends()).map((result) => result.backend), row.$2);

        /// A setting that came from another platform is the CPU
        for (RecCoverBackend backend in RecCoverBackend.values) {
          recommendSetting.applyBeanConfig('{"coverBackend": "${backend.name}"}');
          expect(recommendSetting.coverBackend.value, row.$2.contains(backend) ? backend : cpu, reason: '${row.$1} ${backend.name}');
        }
      }
    });

    test('Core ML is guarded like the others', () async {
      recommendSetting = RecommendSetting(operatingSystem: 'ios');
      await addFavorites(3);
      await branch.selectBackend(RecCoverBackend.coreMlProgram);
      expect(recommendSetting.coverBackend.value, RecCoverBackend.coreMlProgram);
      await crash(RecCoverBackend.coreMlProgram);
      await branch.noteUnfinishedStart();
      expect([recommendSetting.coverBackend.value, await problem()], [cpu, (backend: RecCoverBackend.coreMlProgram, problem: RecCoverBackendProblem.crashed, isGivenUp: true)]);

      onCreate = (runtime, encoder) => encoder.onLoad = () => runtime.backend == RecCoverBackend.coreMlNeuralNetwork ? throw StateError('') : null;
      recommendSetting.coverBackend.value = RecCoverBackend.coreMlNeuralNetwork;
      await run();
      expect([(await branch.loadStats()).embeddedFavorites, recommendSetting.coverBackend.value], [3, cpu]);
      expect(await problem(), (backend: RecCoverBackend.coreMlNeuralNetwork, problem: RecCoverBackendProblem.failed, isGivenUp: true));
    });

    test('every test is recorded with its backend while it goes on', () async {
      List<String?> recorded = [];
      onCreate = (_, encoder) => encoder.onEmbed = () async => encoder.embeds == 5 ? recorded.add(await dao.getKv(RecKvKeys.coverStarting)) : null;
      await branch.compareBackends();
      await branch.selectBackend(nnapi);
      await branch.selfTest();
      await branch.importModel(download(importableTestBytes));
      expect(recorded, ['cpu', 'xnnpack', 'nnapi', 'nnapi', 'nnapi', 'install']);
      expect(await dao.getKv(RecKvKeys.coverStarting), isNull);
    });

    test('after a crash it is the CPU at once, which does not count towards the pause', () async {
      recommendSetting.coverBackend.value = nnapi;
      await crash(nnapi);
      await branch.noteUnfinishedStart();
      expect([recommendSetting.coverBackend.value, await problem()], [cpu, (backend: nnapi, problem: RecCoverBackendProblem.crashed, isGivenUp: true)]);
      expect([await dao.getKv(RecKvKeys.coverUnfinishedStarts), await dao.getKv(RecKvKeys.coverStarting)], [null, null]);

      /// Not forgotten by a run that works, but by the next choice
      await addFavorites(2);
      await run();
      expect(encoders.map((e) => e.runtime.backend), [cpu]);
      expect(await problem(), isNotNull);
      await branch.selectBackend(xnnpack);
      expect(await problem(), isNull);
    });

    test('also if it crashed while it was only tried', () async {
      await crash(xnnpack);
      await branch.selfTest();
      expect([recommendSetting.coverBackend.value, await problem()], [cpu, (backend: xnnpack, problem: RecCoverBackendProblem.crashed, isGivenUp: false)]);
    });

    test('a crash of another one during the comparison leaves the one in use alone', () async {
      recommendSetting.coverBackend.value = xnnpack;
      await crash(nnapi);
      await branch.noteUnfinishedStart();
      expect([recommendSetting.coverBackend.value, await problem()], [xnnpack, (backend: nnapi, problem: RecCoverBackendProblem.crashed, isGivenUp: false)]);
      await crash(xnnpack);
      await branch.noteUnfinishedStart();
      expect([recommendSetting.coverBackend.value, await problem()], [cpu, (backend: xnnpack, problem: RecCoverBackendProblem.crashed, isGivenUp: true)]);
    });

    test('a crash while a model was tested to be installed has no consequences', () async {
      recommendSetting.coverBackend.value = xnnpack;
      for (int i = 0; i < 3; i++) {
        await dao.setKv(RecKvKeys.coverStarting, 'install');
        await branch.noteUnfinishedStart();
      }
      RecCoverStats stats = await branch.loadStats();
      expect([stats.isPaused, stats.backendProblem, recommendSetting.coverBackend.value], [false, null, xnnpack]);
      expect([await dao.getKv(RecKvKeys.coverStarting), await dao.getKv(RecKvKeys.coverUnfinishedStarts)], [null, null]);
    });

    test('everything it does in a run is recorded, but not the downloads', () async {
      await addFavorites(3);
      List<String> steps = [];
      Future<void> note(String step) async => steps.add('$step ${await dao.getKv(RecKvKeys.coverStarting)}');
      (branch.source as FakeCoverSource).onLoad = (_) => note('download');
      onCreate = (_, encoder) => encoder
        ..onLoad = (() => note('load'))
        ..onEmbed = (() => note('embed'))
        ..onRelease = (() => note('release'));
      recommendSetting.coverBackend.value = nnapi;
      await run();
      expect(steps, [
        'load nnapi', 'embed nnapi', // the reference picture
        for (int i = 0; i < 3; i++) ...['download null', 'embed nnapi'],
        'release nnapi',
      ]);
      expect(await dao.getKv(RecKvKeys.coverStarting), isNull);

      /// The CPU has proven itself with the first one
      steps.clear();
      recommendSetting.coverBackend.value = cpu;
      await addFavorites(5);
      await run();
      expect(steps, ['load cpu', 'download null', 'embed cpu', 'download null', 'embed null', 'release null']);
    });

    test('the next model is not loaded before the previous one is freed', () async {
      List<String> steps = [];
      onCreate = (runtime, encoder) => encoder
        ..onLoad = (() => steps.add('load ${runtime.backend.name}'))
        ..onRelease = () async {
          await Future.delayed(const Duration(milliseconds: 5));
          steps.add('freed ${runtime.backend.name} ${await dao.getKv(RecKvKeys.coverStarting)}');
        };
      await branch.compareBackends();
      expect(steps, ['load cpu', 'freed cpu null', 'load xnnpack', 'freed xnnpack xnnpack', 'load nnapi', 'freed nnapi nnapi']);

      steps.clear();
      await addFavorites(1);
      recommendSetting.coverBackend.value = nnapi;
      void Function(RecCoverRuntime, FakeCoverEncoder) noteSteps = onCreate;
      onCreate = (runtime, encoder) {
        noteSteps(runtime, encoder);
        encoder.output = (nchw) => runtime.backend == nnapi ? Float32List.fromList([0, 1, 0]) : FakeCoverEncoder().output(nchw);
      };
      await run();
      expect(steps, ['load nnapi', 'freed nnapi nnapi', 'load cpu', 'freed cpu null']);
    });

    test('forgetting crashes does not hide one that is still possible', () async {
      await dao.setKvInt(RecKvKeys.coverUnfinishedStarts, 2);
      List<String?> recorded = [];
      onCreate = (_, encoder) => encoder.onLoad = () async {
            await branch.forgetCrashes();
            recorded.addAll([await dao.getKv(RecKvKeys.coverStarting), await dao.getKv(RecKvKeys.coverUnfinishedStarts)]);
          };
      recommendSetting.coverBackend.value = nnapi;
      await branch.selfTest();
      expect(recorded, ['nnapi', null]);
      expect(await dao.getKv(RecKvKeys.coverStarting), isNull);
      await crash(nnapi);
      await branch.forgetCrashes();
      expect(await dao.getKv(RecKvKeys.coverStarting), isNull);
    });

    test('crashes on the CPU are counted as before, also those of the previous version', () async {
      await crash(cpu);
      await branch.noteUnfinishedStart();
      await dao.setKvInt(RecKvKeys.coverStarting, 1);
      await branch.noteUnfinishedStart();
      expect([await dao.getKvInt(RecKvKeys.coverUnfinishedStarts), await problem()], [2, null]);
    });

    test('the app start notes a crash and deletes partial files', () async {
      recommendSetting.coverBackend.value = xnnpack;
      await dao.setKvInt(RecKvKeys.memberId, 1);
      await crash(xnnpack);
      (await models.createPartialFile(importableTestSpec, isDownload: true)).writeAsStringSync('half');
      RecommendService service =
          RecommendService(dao: dao, gate: FakeClock().gate(dao), coverBranch: branch, memberId: () => 1, autoRefreshDelay: const Duration(days: 1));
      await service.doAfterBeanReady();
      expect([recommendSetting.coverBackend.value, service.stats.covers.backendProblem?.backend, stored()], [cpu, xnnpack, isEmpty]);
      await service.setUseCovers(true);
      expect(service.stats.covers.backendProblem, isNull);
    });

    test('a run proves it with the reference picture before it is used', () async {
      await addFavorites(3);
      recommendSetting.coverBackend.value = xnnpack;
      await run();
      expect(encoders.map((e) => (e.runtime.backend, e.encoder.embeds, e.encoder.releases)), [(xnnpack, 4, 1)]);
      expect([(await branch.loadStats()).embeddedFavorites, recommendSetting.coverBackend.value], [3, xnnpack]);
    });

    test('and goes on with the CPU if it gives nonsense or fails', () async {
      await addFavorites(3);
      breakNnapi();
      recommendSetting.coverBackend.value = nnapi;
      await run();
      expect(encoders.map((e) => (e.runtime.backend, e.encoder.embeds, e.encoder.releases)), [(nnapi, 1, 1), (cpu, 3, 1)]);
      expect([(await branch.loadStats()).embeddedFavorites, recommendSetting.coverBackend.value], [3, cpu]);
      expect(await problem(), (backend: nnapi, problem: RecCoverBackendProblem.failed, isGivenUp: true));

      await addFavorites(4);
      onCreate = (runtime, encoder) => encoder.onLoad = () => runtime.backend == xnnpack ? throw StateError('') : null;
      recommendSetting.coverBackend.value = xnnpack;
      await run();
      expect([(await branch.loadStats()).embeddedFavorites, recommendSetting.coverBackend.value], [4, cpu]);
    });

    test('a missing model is not its fault', () async {
      await addFavorites(3);
      recommendSetting.coverBackend.value = xnnpack;
      onCreate = (_, encoder) => encoder.onLoad = () => throw const RecCoverModelMissingException('x');
      await expectLater(run(), throwsA(isA<RecCoverModelMissingException>()));
      expect([recommendSetting.coverBackend.value, await problem(), encoders.length], [xnnpack, null, 1]);
    });

    test('a model that does not work with it is used on the CPU', () async {
      await branch.importModel(download(importableTestBytes));
      recommendSetting.coverBackend.value = xnnpack;
      await branch.useModel(importableTestSpec);
      expect(recommendSetting.coverBackend.value, xnnpack);

      recommendSetting.coverBackend.value = nnapi;
      breakNnapi();
      await branch.useModel(testCoverSpec);
      expect([models.active, recommendSetting.coverBackend.value], [same(testCoverSpec), cpu]);
      expect(await problem(), (backend: nnapi, problem: RecCoverBackendProblem.failed, isGivenUp: true));
    });
  });
}
