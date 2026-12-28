import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_branch.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_model_store.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_spec.dart';
import 'package:jhentai/src/fork/recommend/rec_constants.dart';
import 'package:jhentai/src/fork/recommend/rec_dao.dart';
import 'package:jhentai/src/fork/recommend/recommend_service.dart';
import 'package:path/path.dart' as p;

import '../../filter_test_util.dart';
import '../rec_test_util.dart';
import 'rec_cover_test_util.dart';

void main() {
  setUpLog();

  late RecDao dao;
  late RecCoverModelStore models;
  late Directory downloads;
  late RecCoverBranch branch;

  /// Every encoder that was made, with its model and its file
  late List<({String model, String? path, FakeCoverEncoder encoder})> encoders;
  late void Function(FakeCoverEncoder encoder) onCreate;

  setUp(() {
    dao = openMemoryDao();
    models = buildModelStore();
    downloads = Directory.systemTemp.createTempSync('jhentai_rec_cover_download_');
    encoders = [];
    onCreate = (_) {};
    branch = RecCoverBranch(
      dao: dao,
      models: models,
      source: FakeCoverSource(),
      createEncoder: (spec, file) {
        FakeCoverEncoder encoder = FakeCoverEncoder();
        encoders.add((model: spec.id, path: file?.path, encoder: encoder));
        onCreate(encoder);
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

  File imported() => models.fileOf(importableTestSpec)!;

  /// Everything in the directory of the imported models
  List<String> stored() => imported().parent.existsSync() ? [for (FileSystemEntity file in imported().parent.listSync()) p.basename(file.path)] : [];

  Matcher throwsImport({required bool isUnknownFile}) =>
      throwsA(isA<RecCoverImportException>().having((e) => e.isUnknownFile, 'isUnknownFile', isUnknownFile));

  test('registry', () {
    expect(recCoverModels.map((model) => model.id).toSet(), hasLength(recCoverModels.length));
    expect(recCoverModels.map((model) => model.isImported), [false, true]);
    expect(importableCoverModel.importSha256, matches(RegExp(r'^[0-9a-f]{64}$')));
    expect([importableCoverModel.importFileName, importableCoverModel.importPage], everyElement(isNotEmpty));
    for (RecCoverModelSpec model in recCoverModels) {
      expect(File(model.selfTestImageAsset).existsSync(), isTrue);
      expect(File(model.selfTestVectorAsset).lengthSync(), model.dimension * 4);
    }
  });

  test('lies next to the database', () {
    RecCoverModelStore store = RecCoverModelStore();
    expect(store.fileOf(builtInCoverModel), isNull);
    expect(p.split(store.fileOf(importableCoverModel)!.path).reversed.take(2), ['animetimm_mnv4s_384.onnx', 'fork_cover_model']);
    expect(store.active, same(builtInCoverModel));
  });

  test('files are recognized by their hash', () async {
    expect(await models.identify(download(importableTestBytes)), same(importableTestSpec));
    expect(await models.identify(download('$importableTestBytes ')), isNull);
    expect(await models.identify(download('')), isNull);
    await expectLater(models.identify(File(p.join(downloads.path, 'none'))), throwsA(isA<FileSystemException>()));
  });

  test('an unknown file is refused before anything is copied', () async {
    await expectLater(branch.importModel(download('something else')), throwsImport(isUnknownFile: true));
    expect([models.active, stored(), encoders], [same(testCoverSpec), isEmpty, isEmpty]);
  });

  test('a known file that works is used from then on', () async {
    File file = download(importableTestBytes);
    await branch.importModel(file);

    expect(models.active, same(importableTestSpec));
    expect(stored(), ['imported.onnx']);
    expect([imported().readAsStringSync(), file.existsSync()], [importableTestBytes, true]);

    /// Tested before it got its name, and not kept
    expect(encoders.map((e) => (e.model, e.path)), [('imported', '${imported().path}.part')]);
    expect(encoders.single.encoder.releases, 1);

    await branch.selfTest();
    expect((encoders.last.model, encoders.last.path, encoders.length), ('imported', imported().path, 2));
    expect((await branch.loadStats()).model, same(importableTestSpec));
  });

  test('one that gives something else is refused and deleted, the current one stays', () async {
    for (Float32List output in [
      Float32List.fromList([0.5, -0.2, 1]),
      Float32List.fromList([double.nan, 0, 0]),
      Float32List(3),
    ]) {
      onCreate = (encoder) => encoder.output = (_) => output;
      await expectLater(branch.importModel(download(importableTestBytes)), throwsImport(isUnknownFile: false));
      expect([models.active, stored()], [same(testCoverSpec), isEmpty]);
      expect(encoders.last.encoder.releases, 1);
    }
  });

  test('so is one that can not be loaded, and an import again does not cost the working one', () async {
    onCreate = (encoder) => encoder.onLoad = () => throw StateError('bad graph');
    await expectLater(branch.importModel(download(importableTestBytes)), throwsStateError);
    expect([models.active, stored()], [same(testCoverSpec), isEmpty]);

    onCreate = (_) {};
    await branch.importModel(download(importableTestBytes));
    onCreate = (encoder) => encoder.onLoad = () => throw StateError('no memory');
    await expectLater(branch.importModel(download(importableTestBytes)), throwsStateError);
    expect([models.active, stored()], [same(importableTestSpec), ['imported.onnx']]);
  });

  test('a copy an app that was killed left behind does not count', () async {
    imported().parent.createSync(recursive: true);
    File('${imported().path}.part').writeAsStringSync('half');
    expect(models.active, same(testCoverSpec));
    await branch.importModel(download(importableTestBytes));
    expect(stored(), ['imported.onnx']);
  });

  test('back to the built-in one', () async {
    await branch.importModel(download(importableTestBytes));
    await branch.selfTest();
    await branch.useBuiltInModel();
    expect([models.active, stored(), encoders.last.encoder.releases], [same(testCoverSpec), isEmpty, 1]);
    await branch.selfTest();
    expect((encoders.last.model, encoders.last.path), (testModelId, null));

    /// Nothing to go back from
    await branch.useBuiltInModel();
    expect(models.active, same(testCoverSpec));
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

    await branch.useBuiltInModel();
    expect([(await branch.loadStats()).head, await branch.loadScores()], [null, isEmpty]);
  });

  test('the service forgets the error of the other model and reads the state again', () async {
    RecommendService service = RecommendService(dao: dao, gate: FakeClock().gate(dao), coverBranch: branch, memberId: () => 1);
    await service.reloadState();
    await dao.setKv(RecKvKeys.coverLastError, 'x');
    await expectLater(service.importCoverModel(download('?').path), throwsImport(isUnknownFile: true));
    expect(await dao.getKv(RecKvKeys.coverLastError), 'x');

    int rankings = 0;
    service.addListenerId(RecommendService.rankingId, () => rankings++);
    await service.importCoverModel(download(importableTestBytes).path);
    expect([service.stats.covers.model, service.stats.covers.lastError, rankings], [same(importableTestSpec), null, 1]);
    await service.useBuiltInCoverModel();
    expect([service.stats.covers.model, rankings], [same(testCoverSpec), 2]);
  });
}
