import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive.dart' show Archive, ArchiveFile, ZipEncoder;
import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/fork/recommend/transfer/rec_transfer.dart';
import 'package:jhentai/src/fork/recommend/transfer/rec_zip_reader.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory directory;

  setUp(() => directory = Directory.systemTemp.createTempSync('jhentai_rec_zip_test_'));
  tearDown(() => directory.deleteSync(recursive: true));

  final Random source = Random(1);
  final Uint8List random = Uint8List.fromList(List.generate(300000, (_) => source.nextInt(256)));

  Uint8List zip(Map<String, List<int>> entries, {bool isStored = false, String? comment}) {
    Archive archive = Archive()..comment = comment;
    entries.forEach((name, bytes) => archive.addFile(ArchiveFile(name, bytes.length, Uint8List.fromList(bytes))..compress = !isStored));
    return Uint8List.fromList(ZipEncoder().encode(archive)!);
  }

  T read<T>(List<int> bytes, T Function(RecZipReader reader) action) {
    File file = File(p.join(directory.path, 'a.zip'))..writeAsBytesSync(bytes);
    RecZipReader reader = RecZipReader(file.path);
    try {
      return action(reader);
    } finally {
      reader.close();
    }
  }

  Uint8List extract(RecZipReader reader, String name, {int maxSize = 1 << 20}) {
    BytesBuilder result = BytesBuilder();
    reader.extract(reader.entries.singleWhere((entry) => entry.name == name), result.add, maxSize: maxSize);
    return result.takeBytes();
  }

  test('reads what is stored and what is compressed, also with a comment', () {
    for (bool isStored in [true, false]) {
      for (String? comment in [null, 'a comment PK\x05\x06 with a signature']) {
        read(zip({'a': utf8.encode('text'), 'b/c': random, 'empty': []}, isStored: isStored, comment: comment), (reader) {
          expect(reader.entries.map((entry) => entry.name), ['a', 'b/c', 'empty']);
          expect(utf8.decode(extract(reader, 'a')), 'text');
          expect(extract(reader, 'b/c'), random);
          expect(extract(reader, 'empty'), isEmpty);
        });
      }
    }
  });

  test('no zip file is noticed at once, whatever its size', () {
    Stopwatch stopwatch = Stopwatch()..start();
    for (int size in [0, 10, 100, 5 << 20]) {
      expect(() => read(Uint8List(size), (_) {}), throwsA(isA<RecZipException>()));
    }
    expect(stopwatch.elapsed, lessThan(const Duration(seconds: 10)));
  });

  test('never more than allowed is unpacked, whatever the directory says', () {
    /// 10 MB of zeros become some KB
    Uint8List bomb = zip({'bomb': Uint8List(10000000)});
    expect(bomb.length, lessThan(100000));
    expect(() => read(bomb, (reader) => extract(reader, 'bomb', maxSize: 1000)), throwsA(isA<RecZipException>()));

    /// The size in the directory is a lie. It is at position 24 of the entry.
    int directoryStart = ByteData.sublistView(bomb).getUint32(bomb.length - 6, Endian.little);
    ByteData.sublistView(bomb).setUint32(directoryStart + 24, 1000, Endian.little);
    int written = 0;
    expect(
      () => read(bomb, (reader) => reader.extract(reader.entries.single, (bytes) => written += bytes.length, maxSize: 1000)),
      throwsA(isA<RecZipException>()),
    );
    expect(written, lessThanOrEqualTo(1000));
  });

  test('changed or missing bytes are noticed', () {
    for (bool isStored in [true, false]) {
      Uint8List bytes = zip({'a': random}, isStored: isStored);
      bytes[1000] ^= 1;
      expect(() => read(bytes, (reader) => extract(reader, 'a')), throwsA(isA<RecZipException>()));
      bytes[1000] ^= 1;
      expect(read(bytes, (reader) => extract(reader, 'a')), random);
      expect(() => read(bytes.sublist(0, bytes.length - 1), (_) {}), throwsA(isA<RecZipException>()));

      /// The beginning is gone, so nothing is where it should be
      expect(() => read(bytes.sublist(5000), (reader) => extract(reader, 'a')), throwsA(isA<RecZipException>()));
    }
  });

  test('a file that can not be read any more is no damaged one, and no full storage', () {
    File file = File(p.join(directory.path, 'a.zip'))..writeAsBytesSync(zip({'a': random}, isStored: true));
    for (String broken in ['length', 'setPosition', 'read']) {
      _BrokenFile opened = _BrokenFile(file.openSync());
      RecZipReader open() => IOOverrides.runZoned(() => RecZipReader(file.path), createFile: (_) => _FileOf(opened));
      Matcher throwsRead = throwsA(isA<RecZipReadException>());
      if (broken == 'length') {
        opened.broken = broken;
        expect(open, throwsRead);
      } else {
        /// In the middle of an entry
        RecZipReader reader = open();
        int written = 0;
        expect(
          () => reader.extract(reader.entries.single, (bytes) {
            written += bytes.length;
            opened.broken = broken;
          }, maxSize: 1 << 20),
          throwsRead,
        );
        expect(written, inExclusiveRange(0, random.length));
      }
      opened.file.closeSync();
    }
    expect(RecTransfer.isStorageError(const RecZipReadException(FileSystemException('x'))), isFalse);

    /// What can't be written gets out as it is
    read(zip({'a': random}), (reader) {
      expect(() => reader.extract(reader.entries.single, (_) => throw const FileSystemException('full'), maxSize: 1 << 20), throwsA(isA<FileSystemException>()));
    });
  });

  test('random damage never leads to anything else than this exception', () {
    Uint8List intact = zip({'a': utf8.encode('text' * 20), 'b': random.sublist(0, 200)});
    Random damage = Random(1);
    for (int i = 0; i < 3000; i++) {
      Uint8List bytes = Uint8List.fromList(intact);
      for (int j = 0; j < 3; j++) {
        bytes[damage.nextInt(bytes.length)] = damage.nextInt(256);
      }
      try {
        read(bytes, (reader) {
          for (RecZipEntry entry in reader.entries) {
            reader.extract(entry, (_) {}, maxSize: 1000);
          }
        });
      } on RecZipException {
        /// As it should be
      }
    }
  });
}

class _FileOf extends Fake implements File {
  final RandomAccessFile opened;

  _FileOf(this.opened);

  @override
  RandomAccessFile openSync({FileMode mode = FileMode.read}) => opened;
}

/// Like one on a card that was taken out
class _BrokenFile extends Fake implements RandomAccessFile {
  final RandomAccessFile file;

  /// Which call fails from now on
  String? broken;

  _BrokenFile(this.file);

  T _call<T>(String name, T Function() action) => broken == name ? throw FileSystemException('$name failed', '/secret') : action();

  @override
  int lengthSync() => _call('length', file.lengthSync);

  @override
  void setPositionSync(int position) => _call('setPosition', () => file.setPositionSync(position));

  @override
  Uint8List readSync(int count) => _call('read', () => file.readSync(count));

  @override
  void closeSync() {}
}
