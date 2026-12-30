import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:jhentai/src/fork/recommend/transfer/rec_data_check.dart';
import 'package:jhentai/src/fork/recommend/transfer/rec_transfer_limits.dart';

/// Checks what SQLite would read of [file] as soon as it opens it, whatever it is asked then: the list of tables, and the statistics if there are
/// any. A file can make both endless, or say gigabytes with a few bytes. Returns what `PRAGMA user_version` would.
///
/// So the list must be as simple as that of a real file: all of it on the first page, and small. Throws a [RecDataException] otherwise.
///
/// See https://sqlite.org/fileformat2.html
Future<int> readRecDatabaseHeader(File file, RecTransferLimits limits) async {
  const int maxPageSize = 1 << 16;
  BytesBuilder start = BytesBuilder(copy: false);
  await for (List<int> bytes in file.openRead(0, maxPageSize)) {
    start.add(bytes);
  }
  Uint8List bytes = start.takeBytes();
  try {
    return _readHeader(bytes, limits);
  } on RangeError {
    /// Something leads out of the page
    throw const RecDataException('list of tables');
  }
}

int _readHeader(Uint8List start, RecTransferLimits limits) {
  /// The header of the file, then that of the page
  const int pageStart = 100;
  if (start.length <= pageStart || latin1.decode(start.sublist(0, 16)) != 'SQLite format 3\x00') {
    throw const RecDataException('not a database');
  }
  ByteData data = ByteData.sublistView(start);
  int version = data.getInt32(60);

  /// 1 stands for 65536, which doesn't fit
  int pageSize = data.getUint16(16) == 1 ? 1 << 16 : data.getUint16(16);
  data = ByteData.sublistView(start, 0, pageSize);

  /// UTF-8. Another one could not be attached to the database of the app, and the names below would not be found.
  bool isUtf8 = data.getUint32(56) == 1;

  /// Another type of page leads to further ones, and those may lead to each other
  const int leafOfTable = 0x0d;
  int rows = data.getUint16(pageStart + 3);
  if (!isUtf8 || data.getUint8(pageStart) != leafOfTable || rows > limits.schemaRows) {
    throw const RecDataException('list of tables');
  }

  /// A larger row goes on on other pages, which many rows could share
  int maxRowSize = pageSize - start[20] - 35;
  int size = 0;
  for (int i = 0; i < rows; i++) {
    int position = data.getUint16(pageStart + 8 + 2 * i);
    int readNumber() {
      int value = 0;
      for (int j = 0; j < 8; j++) {
        int byte = data.getUint8(position++);
        value = value << 7 | byte & 0x7f;
        if (byte < 0x80) {
          return value;
        }
      }

      /// The ninth byte would count as a whole. Neither the size nor the number of a row is that large.
      throw const RecDataException('list of tables');
    }

    int rowSize = readNumber();
    readNumber();
    size += rowSize;
    if (rowSize > maxRowSize || size > limits.schemaSize) {
      throw const RecDataException('list of tables');
    }

    /// Tables with this name hold the statistics. No version of this app has made any.
    if (latin1.decode(Uint8List.sublistView(data, position, position + rowSize)).toLowerCase().contains('sqlite_stat')) {
      throw const RecDataException('statistics');
    }
  }
  return version;
}
