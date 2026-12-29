import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/fork/recommend/page/recommend_picked_file.dart';
import 'package:jhentai/src/service/path_service.dart';
import 'package:path/path.dart' as p;

import '../filter_test_util.dart';

void main() {
  setUpLog();

  late Directory root;
  late Directory temp;
  late Directory cache;

  setUp(() {
    root = Directory.systemTemp.createTempSync('jhentai_rec_picked_test_');
    addTearDown(() => root.deleteSync(recursive: true));
    temp = Directory(p.join(root.path, 'tmp'))..createSync();
    cache = Directory(p.join(root.path, 'cache'))..createSync();
  });

  File create(String path) => File(p.join(root.path, path))
    ..createSync(recursive: true)
    ..writeAsStringSync('x');

  RecPickedFiles build(String operatingSystem) =>
      RecPickedFiles(operatingSystem: operatingSystem, directories: () => [Directory(p.join(root.path, 'missing')), temp, cache]);

  for (String operatingSystem in ['android', 'ios']) {
    test('$operatingSystem: exactly the copy is deleted', () {
      File inTemp = create('tmp/a.zip');
      File inCache = create('cache/file_picker/123/a.zip');
      File other = create('tmp/other');
      File sibling = create('cache/file_picker/123/b.zip');
      build(operatingSystem).deleteCopy(inTemp.path);
      build(operatingSystem).deleteCopy(inCache.path);
      expect([inTemp, inCache, other, sibling].map((file) => file.existsSync()), [false, false, true, true]);
    });

    test('$operatingSystem: a file elsewhere is never deleted', () {
      File document = create('documents/a.zip');
      File similar = create('tmp2/a.zip');
      Link link = Link(p.join(temp.path, 'link'))..createSync(document.path);
      for (String path in [document.path, similar.path, p.join(temp.path, '..', 'documents', 'a.zip'), link.path, temp.path, p.join(temp.path, 'gone')]) {
        build(operatingSystem).deleteCopy(path);
      }
      expect([document.existsSync(), similar.existsSync(), temp.existsSync()], [true, true, true]);
    });
  }

  test('ios: another path of the same directory counts', () {
    File file = create('tmp/a.zip');
    Link(p.join(root.path, 'alias')).createSync(temp.path);
    RecPickedFiles(operatingSystem: 'ios', directories: () => [Directory(p.join(root.path, 'alias'))]).deleteCopy(file.path);
    expect(file.existsSync(), isFalse);
  });

  test('a path that leads into the directory by another name counts', () {
    File file = create('tmp/a.zip');
    Link(p.join(root.path, 'alias')).createSync(temp.path);
    build('ios').deleteCopy(p.join(root.path, 'alias', 'a.zip'));
    expect(file.existsSync(), isFalse);
  });

  test('the directories are temporary ones, never those of the user or of the data', () {
    Directory documents = Directory(p.join(root.path, 'container', 'Documents'));
    pathService.tempDir = cache;
    pathService.appDocDir = documents;
    pathService.appSupportDir = documents;
    List<String> of(String operatingSystem) => RecPickedFiles(operatingSystem: operatingSystem).directories.map((directory) => directory.path).toList();
    expect(of('android'), [cache.path]);
    expect(of('ios'), [cache.path, Directory.systemTemp.path, p.join(root.path, 'container', 'tmp')]);

    /// The database and the models lie there
    expect(pathService.getVisibleDir().path, documents.path);
    for (String directory in [...of('android'), ...of('ios')]) {
      expect(p.equals(directory, documents.path) || p.isWithin(directory, documents.path) && directory != Directory.systemTemp.path, isFalse);
    }
  });

  for (String operatingSystem in ['linux', 'windows', 'macos']) {
    test('$operatingSystem: the file of the user is never deleted', () {
      File file = create('tmp/a.zip');
      build(operatingSystem).deleteCopy(file.path);
      expect(file.existsSync(), isTrue);
    });
  }
}
