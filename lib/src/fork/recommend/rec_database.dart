import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:jhentai/src/service/path_service.dart';
import 'package:path/path.dart';
import 'package:sqlite3_flutter_libs/sqlite3_flutter_libs.dart';

/// The recommender's own SQLite file, so that upstream's database and its schema version stay untouched.
///
/// Written without drift's code generation: raw SQL only, all of it in [RecDao]. Times are unix seconds, UTC.
class RecDatabase extends GeneratedDatabase {
  RecDatabase(super.executor);

  @override
  Iterable<TableInfo<Table, Object?>> get allTables => const [];

  @override
  int get schemaVersion => 1;

  @override
  MigrationStrategy get migration {
    return MigrationStrategy(
      onCreate: (Migrator m) async {
        /// The version is written after this callback: killed in between, the statements run again on the next start
        for (String statement in _schema) {
          await customStatement(statement);
        }
      },
    );
  }

  static const List<String> _schema = [
    '''
    CREATE TABLE IF NOT EXISTS rec_gallery (
      gid INTEGER PRIMARY KEY,
      token TEXT NOT NULL,
      title TEXT NOT NULL,
      title_jpn TEXT NOT NULL DEFAULT '',
      category TEXT NOT NULL,
      uploader TEXT,
      posted INTEGER NOT NULL,
      pages INTEGER NOT NULL DEFAULT 0,
      rating REAL NOT NULL DEFAULT 0,
      thumb TEXT NOT NULL DEFAULT '',
      tags TEXT NOT NULL DEFAULT '',
      root_gid INTEGER,
      fetched_at INTEGER NOT NULL
    )''',
    '''
    CREATE TABLE IF NOT EXISTS rec_favorite (
      gid INTEGER PRIMARY KEY,
      token TEXT NOT NULL,
      favcat INTEGER,
      faved_at INTEGER,
      seq INTEGER NOT NULL
    )''',
    '''
    CREATE TABLE IF NOT EXISTS rec_candidate (
      gid INTEGER PRIMARY KEY,
      source TEXT NOT NULL,
      first_seen INTEGER NOT NULL,
      state INTEGER NOT NULL DEFAULT 0,
      score REAL,
      scored_model INTEGER
    )''',
    'CREATE TABLE IF NOT EXISTS rec_weight (feature TEXT PRIMARY KEY, weight REAL NOT NULL)',
    'CREATE TABLE IF NOT EXISTS rec_kv (k TEXT PRIMARY KEY, v TEXT NOT NULL)',
    'CREATE TABLE IF NOT EXISTS rec_hh (gid INTEGER PRIMARY KEY, ts INTEGER NOT NULL, resolution TEXT NOT NULL)',
    'CREATE INDEX IF NOT EXISTS rec_candidate_state_score ON rec_candidate (state, score)',
    'CREATE INDEX IF NOT EXISTS rec_gallery_posted ON rec_gallery (posted)',
  ];
}

/// In the directory of the app's main database
File recDatabaseFile() => File(join(pathService.getVisibleDir().path, 'fork_recommend.sqlite'));

/// Opens the file on first use, SQLite runs in a background isolate
QueryExecutor openRecDatabase() {
  return LazyDatabase(() async {
    if (Platform.isAndroid) {
      await applyWorkaroundToOpenSqlite3OnOldAndroidVersions();
    }
    return NativeDatabase.createInBackground(recDatabaseFile());
  });
}
