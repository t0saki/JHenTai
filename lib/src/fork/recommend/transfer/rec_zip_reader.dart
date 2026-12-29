import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:archive/archive.dart' show getCrc32;

/// What the directory of a zip file says about an entry. [name] is there to be compared, never make a path of it.
typedef RecZipEntry = ({String name, int flags, int method, int crc32, int compressedSize, int size, int headerOffset});

/// The file isn't a zip file, is damaged, or needs something [RecZipReader] doesn't support
class RecZipException implements Exception {
  /// Contains nothing of the file
  final String message;

  const RecZipException(this.message);

  @override
  String toString() => 'RecZipException: $message';
}

/// The zip file can't be opened or read. Not a [FileSystemException] like one of the place it is unpacked to, which has nothing to do with it.
class RecZipReadException implements Exception {
  final FileSystemException cause;

  const RecZipReadException(this.cause);

  /// Without the path
  @override
  String toString() => 'RecZipReadException: ${cause.message}';
}

/// Reads single entries of a zip file that came from anywhere, piece by piece and never more than was asked for. Blocks, so use it in an isolate.
///
/// The archive package can write such files without holding them in memory, but is no good for reading them: its search for the end of a file
/// that is no zip reads up to 1 MiB for every byte, listing the entries already unpacks links, and it unpacks into memory without a limit.
///
/// Files of 4 GiB (Zip64), encrypted and split ones aren't supported.
class RecZipReader {
  static const int _stored = 0;
  static const int _deflated = 8;

  static const int _endSignature = 0x06054b50;
  static const int _directorySignature = 0x02014b50;
  static const int _localSignature = 0x04034b50;
  static const int _endLength = 22;
  static const int _directoryLength = 46;
  static const int _localLength = 30;
  static const int _maxCommentLength = 0xffff;
  static const int _maxDirectorySize = 1 << 20;
  static const int _chunkSize = 1 << 16;

  final RandomAccessFile _file;
  final int _length;
  late final List<RecZipEntry> entries;

  /// Throws a [RecZipException] if there is no directory of entries, and a [RecZipReadException] if the file can't be read. Call [close] in the
  /// end.
  RecZipReader(String path) : this._(_reading(() => File(path).openSync()));

  RecZipReader._(this._file) : _length = _reading(_file.lengthSync) {
    try {
      entries = _readDirectory();
    } catch (_) {
      _file.closeSync();
      rethrow;
    }
  }

  void close() => _file.closeSync();

  List<RecZipEntry> _readDirectory() {
    /// At the end, only followed by a comment
    int tailStart = math.max(0, _length - _endLength - _maxCommentLength);
    ByteData tail = _read(tailStart, _length - tailStart);
    int end = tail.lengthInBytes - _endLength;
    while (end >= 0 && !(tail.getUint32(end, Endian.little) == _endSignature && _uint16(tail, end + 20) == tail.lengthInBytes - _endLength - end)) {
      end--;
    }
    if (end < 0) {
      throw const RecZipException('not a zip file');
    }

    int count = _uint16(tail, end + 10);
    int size = _uint32(tail, end + 12);
    int offset = _uint32(tail, end + 16);
    if (_uint32(tail, end + 4) != 0 || size > _maxDirectorySize || offset + size > tailStart + end) {
      throw const RecZipException('unsupported directory');
    }

    ByteData directory = _read(offset, size);
    List<RecZipEntry> entries = [];
    int position = 0;
    for (int i = 0; i < count; i++) {
      if (position + _directoryLength > size || _uint32(directory, position) != _directorySignature) {
        throw const RecZipException('damaged directory');
      }
      int nameLength = _uint16(directory, position + 28);
      int next = position + _directoryLength + nameLength + _uint16(directory, position + 30) + _uint16(directory, position + 32);
      if (next > size) {
        throw const RecZipException('damaged directory');
      }
      entries.add((
        /// The names that matter are ASCII
        name: latin1.decode(Uint8List.sublistView(directory, position + _directoryLength, position + _directoryLength + nameLength)),
        flags: _uint16(directory, position + 8),
        method: _uint16(directory, position + 10),
        crc32: _uint32(directory, position + 16),
        compressedSize: _uint32(directory, position + 20),
        size: _uint32(directory, position + 24),
        headerOffset: _uint32(directory, position + 42),
      ));
      position = next;
    }
    return entries;
  }

  /// Unpacks [entry] into [write]. Throws a [RecZipException] if it isn't exactly what the directory says or larger than [maxSize], [write] has
  /// got a part of it then, but never more than [maxSize] bytes. What [write] throws gets out of here as it is.
  void extract(RecZipEntry entry, void Function(List<int> bytes) write, {required int maxSize}) {
    if (entry.size > maxSize) {
      throw const RecZipException('too large');
    }
    bool isEncrypted = entry.flags & 1 != 0;
    if (isEncrypted || (entry.method != _stored && entry.method != _deflated)) {
      throw const RecZipException('unsupported compression');
    }
    ByteData header = _read(entry.headerOffset, _localLength);
    if (_uint32(header, 0) != _localSignature) {
      throw const RecZipException('damaged entry');
    }

    _CheckedSink output = _CheckedSink(write, entry.size);
    try {
      Sink<List<int>> input = entry.method == _stored ? output : ZLibDecoder(raw: true).startChunkedConversion(output);
      int position = entry.headerOffset + _localLength + _uint16(header, 26) + _uint16(header, 28);
      int end = position + entry.compressedSize;
      while (position < end) {
        int size = math.min(_chunkSize, end - position);
        input.add(Uint8List.sublistView(_read(position, size)));
        position += size;
      }
      input.close();
    } on FormatException {
      throw const RecZipException('damaged entry');
    }
    if (output.length != entry.size || output.crc32 != entry.crc32) {
      throw const RecZipException('damaged entry');
    }
  }

  /// Exactly [size] bytes
  ByteData _read(int offset, int size) {
    if (offset + size > _length) {
      throw const RecZipException('incomplete');
    }
    Uint8List bytes = _reading(() {
      _file.setPositionSync(offset);
      return _file.readSync(size);
    });
    if (bytes.length != size) {
      throw const RecZipException('incomplete');
    }
    return ByteData.sublistView(bytes);
  }

  static T _reading<T>(T Function() action) {
    try {
      return action();
    } on FileSystemException catch (e) {
      throw RecZipReadException(e);
    }
  }

  static int _uint16(ByteData data, int offset) => data.getUint16(offset, Endian.little);

  static int _uint32(ByteData data, int offset) => data.getUint32(offset, Endian.little);
}

/// Passes on up to [limit] bytes, and throws as soon as there are more
class _CheckedSink implements Sink<List<int>> {
  final void Function(List<int> bytes) _write;
  final int limit;
  int length = 0;
  int crc32 = 0;

  _CheckedSink(this._write, this.limit);

  @override
  void add(List<int> bytes) {
    length += bytes.length;
    if (length > limit) {
      throw const RecZipException('larger than it claims to be');
    }
    crc32 = getCrc32(bytes, crc32);
    _write(bytes);
  }

  @override
  void close() {}
}
