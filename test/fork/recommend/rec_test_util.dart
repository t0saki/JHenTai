import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/fork/recommend/rec_dao.dart';
import 'package:jhentai/src/fork/recommend/rec_database.dart';
import 'package:jhentai/src/fork/recommend/rec_item.dart';
import 'package:jhentai/src/fork/recommend/rec_request_gate.dart';
import 'package:jhentai/src/fork/recommend/rec_sync_common.dart';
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

RecGallery buildRecGallery(
  int gid, {
  int fetchedAt = 100,
  String title = '',
  String category = 'Doujinshi',
  String thumb = '',
  int posted = 0,
  List<String> tags = const [],
}) {
  return RecGallery(item: buildItem(gid, title: title, category: category, posted: posted, tags: tags), thumb: thumb, fetchedAt: fetchedAt);
}

Uint8List encodeBackground(List<Map<String, dynamic>> rows) => Uint8List.fromList(gzip.encode(utf8.encode(rows.map(jsonEncode).join('\n'))));

/// Time only passes while someone sleeps
class FakeClock {
  DateTime now = DateTime.utc(2026, 12, 28, 12);
  final List<Duration> sleeps = [];

  int get seconds => now.millisecondsSinceEpoch ~/ 1000;

  Future<void> sleep(Duration duration) async {
    sleeps.add(duration);
    now = now.add(duration);
  }

  RecRequestGate gate(RecDao dao) => RecRequestGate(dao: dao, now: () => now, sleep: sleep);
}

Matcher throwsStop(RecStopReason reason) => throwsA(isA<RecSyncException>().having((e) => e.reason, 'reason', reason));
