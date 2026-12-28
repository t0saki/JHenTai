import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:jhentai/src/fork/recommend/rec_dao.dart';
import 'package:jhentai/src/fork/recommend/rec_database.dart';
import 'package:jhentai/src/fork/recommend/rec_item.dart';
import 'package:sqlite3/open.dart';

/// The test host only has the versioned library name
void useHostSqlite() {
  open.overrideFor(OperatingSystem.linux, () => DynamicLibrary.open('libsqlite3.so.0'));

  /// Every test opens its own database
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
}

RecDao openMemoryDao() {
  useHostSqlite();
  return RecDao(RecDatabase(NativeDatabase.memory()));
}

RecItem buildItem(
  int gid, {
  String title = '',
  String titleJpn = '',
  String category = 'Doujinshi',
  String? uploader,
  int posted = 0,
  int pages = 0,
  List<String> tags = const [],
  int? rootGid,
}) {
  return RecItem(
    gid: gid,
    token: 'token$gid',
    title: title,
    titleJpn: titleJpn,
    category: category,
    uploader: uploader,
    posted: posted,
    pages: pages,
    tags: tags,
    rootGid: rootGid,
  );
}

RecGallery buildRecGallery(int gid, {int fetchedAt = 100, String category = 'Doujinshi', String thumb = '', int posted = 0, List<String> tags = const []}) {
  return RecGallery(item: buildItem(gid, category: category, posted: posted, tags: tags), thumb: thumb, fetchedAt: fetchedAt);
}

Uint8List encodeBackground(List<Map<String, dynamic>> rows) => Uint8List.fromList(gzip.encode(utf8.encode(rows.map(jsonEncode).join('\n'))));
