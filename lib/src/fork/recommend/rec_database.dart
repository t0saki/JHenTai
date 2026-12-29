import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:jhentai/src/service/path_service.dart';
import 'package:path/path.dart';
import 'package:sqlite3/sqlite3.dart' show Database, Row;
import 'package:sqlite3_flutter_libs/sqlite3_flutter_libs.dart';

/// The recommender's own SQLite file, so that upstream's database and its schema version stay untouched.
///
/// Written without drift's code generation: raw SQL only, all of it in [RecDao]. Times are unix seconds, UTC.
class RecDatabase extends GeneratedDatabase {
  RecDatabase(super.executor);

  @override
  Iterable<TableInfo<Table, Object?>> get allTables => const [];

  @override
  int get schemaVersion => currentVersion;

  static const int currentVersion = 2;

  static const List<String> tables = ['rec_gallery', 'rec_favorite', 'rec_candidate', 'rec_weight', 'rec_kv', 'rec_hh', 'rec_cover'];

  @override
  MigrationStrategy get migration {
    return MigrationStrategy(
      onCreate: (Migrator m) => _createMissing(),

      /// So far a new version only means new tables. 2: rec_cover
      onUpgrade: (Migrator m, int from, int to) => _createMissing(),
    );
  }

  /// The version is written afterwards: killed in between, the statements run again on the next start
  Future<void> _createMissing() async {
    for (String statement in _schema) {
      await customStatement(statement);
    }
  }

  static final RegExp _definition = RegExp(r'CREATE (TABLE|INDEX) IF NOT EXISTS (\w+)');

  /// Constraints and generated columns are expressions, which may take as long as they like whenever SQLite checks or reads the table
  static final RegExp _expression = RegExp(r'\b(CHECK|GENERATED|AS)\b', caseSensitive: false);

  /// Throws a [StateError] if there is anything in [database] that no version of this app has created: other tables and indexes, triggers,
  /// views, virtual tables. Doesn't notice if some are missing.
  ///
  /// How the known ones are defined isn't compared: their rows are copied into tables of this app before anything relies on that. They only must
  /// not contain expressions.
  static void _checkSchema(Database database) {
    Map<String, String> known = {
      for (String statement in _schema)
        if (_definition.firstMatch(statement) case RegExpMatch match) match.group(2)!: match.group(1)!.toLowerCase(),
    };

    /// It could not be attached to the database of the app
    if (database.select('PRAGMA encoding').single.values.single != 'UTF-8') {
      throw StateError('The database has another encoding');
    }
    for (Row row in database.select('SELECT type, name, tbl_name, sql FROM sqlite_master')) {
      String type = row['type'] as String;
      String name = row['name'] as String;
      String? sql = row['sql'] as String?;

      /// Made by SQLite itself for a primary key that is a text
      if (type == 'index' && sql == null && name.startsWith('sqlite_autoindex_') && tables.contains(row['tbl_name'])) {
        continue;
      }
      bool isExpected = sql != null &&
          known[name] == type &&
          (type == 'table' ? sql.startsWith('CREATE TABLE ') && !_expression.hasMatch(sql) : _isPlainIndex(database, name, table: '${row['tbl_name']}'));
      if (!isExpected) {
        throw StateError('The database contains something unknown');
      }
    }
  }

  /// Whether it only consists of columns of [table], for all rows
  static bool _isPlainIndex(Database database, String name, {required String table}) {
    /// A column number of -2 is an expression, -1 the row itself
    return tables.contains(table) &&
        database.select('SELECT partial FROM pragma_index_list(?) WHERE name = ?', [table, name]).single['partial'] == 0 &&
        database.select('SELECT cid FROM pragma_index_xinfo(?)', [name]).every((row) => row['cid'] as int >= -1);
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
    '''
    CREATE TABLE IF NOT EXISTS rec_cover (
      gid INTEGER PRIMARY KEY,
      model TEXT NOT NULL,
      emb BLOB,
      failed_at INTEGER,
      score REAL,
      scored_head INTEGER,
      at INTEGER NOT NULL
    )''',
    'CREATE INDEX IF NOT EXISTS rec_candidate_state_score ON rec_candidate (state, score)',
    'CREATE INDEX IF NOT EXISTS rec_gallery_posted ON rec_gallery (posted)',
  ];
}

/// In the directory of the app's main database
File recDatabaseFile() => File(join(pathService.getVisibleDir().path, 'fork_recommend.sqlite'));

/// Opens a database that came from elsewhere, or one that such a database is going to be attached to, and trusts nothing in it. With [isReadOnly]
/// nothing can change it, not even a migration.
QueryExecutor openForeignRecDatabase(File file, {required bool isReadOnly, IsolateSetup? isolateSetup}) =>
    NativeDatabase.createInBackground(file, setup: isReadOnly ? _prepareReadOnly : _prepareForeign, isolateSetup: isolateSetup);

void _prepareReadOnly(Database database) {
  database.execute('PRAGMA query_only = ON');
  _prepareForeign(database);
}

/// Before anything else happens with the database, the migration included
void _prepareForeign(Database database) {
  database.execute('PRAGMA trusted_schema = OFF');
  database.execute('PRAGMA cell_size_check = ON');
  RecDatabase._checkSchema(database);
}

/// Opens the file on first use, SQLite runs in a background isolate
QueryExecutor openRecDatabase() {
  return LazyDatabase(() async {
    if (Platform.isAndroid) {
      await applyWorkaroundToOpenSqlite3OnOldAndroidVersions();
    }
    return NativeDatabase.createInBackground(recDatabaseFile());
  });
}
