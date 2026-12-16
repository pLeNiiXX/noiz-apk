import 'dart:io';

import 'package:bizkaia_transit/data/local/connection/replace_database_native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  late Directory dir;
  late String target;
  late String incoming;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('noiz_db_');
    target = '${dir.path}/transit.sqlite';
    incoming = '${dir.path}/transit.sqlite.part';
  });
  tearDown(() => dir.deleteSync(recursive: true));

  void makeTimetable(String path, String stopName) {
    sqlite3.open(path)
      ..execute('CREATE TABLE stops (stop_id TEXT PRIMARY KEY, stop_name TEXT)')
      ..execute("INSERT INTO stops VALUES ('m:7', '$stopName')")
      ..dispose();
  }

  test('a new timetable keeps the saved trips', () {
    makeTimetable(target, 'Abando (viejo)');
    sqlite3.open(target)
      ..execute('CREATE TABLE user_saved_trips (id TEXT PRIMARY KEY, name TEXT NOT NULL)')
      ..execute('CREATE INDEX idx_user_saved_trips_name ON user_saved_trips (name)')
      ..execute("INSERT INTO user_saved_trips VALUES ('t1', 'Casa'), ('t2', 'Trabajo')")
      ..dispose();
    makeTimetable(incoming, 'Abando');

    replaceTransitDatabase(targetPath: target, incomingPath: incoming);

    final db = sqlite3.open(target);
    addTearDown(db.dispose);
    expect(File(incoming).existsSync(), isFalse);
    expect(db.select('SELECT stop_name FROM stops').single['stop_name'], 'Abando');
    expect(
      db.select('SELECT name FROM user_saved_trips ORDER BY id').map((r) => r['name']),
      ['Casa', 'Trabajo'],
    );
    expect(
      db.select("SELECT name FROM sqlite_master WHERE type = 'index' "
          "AND name = 'idx_user_saved_trips_name'"),
      hasLength(1),
    );
    // Still a real primary key: a duplicate id is rejected.
    expect(
      () => db.execute("INSERT INTO user_saved_trips VALUES ('t1', 'Otra')"),
      throwsA(isA<SqliteException>()),
    );
  });

  test('first install, with no previous database', () {
    makeTimetable(incoming, 'Abando');
    replaceTransitDatabase(targetPath: target, incomingPath: incoming);
    final db = sqlite3.open(target);
    addTearDown(db.dispose);
    expect(db.select('SELECT stop_name FROM stops').single['stop_name'], 'Abando');
  });

  test('a corrupt old file does not block the update', () {
    File(target).writeAsStringSync('esto no es una base de datos');
    makeTimetable(incoming, 'Abando');
    replaceTransitDatabase(targetPath: target, incomingPath: incoming);
    final db = sqlite3.open(target);
    addTearDown(db.dispose);
    expect(db.select('SELECT stop_name FROM stops').single['stop_name'], 'Abando');
  });
}
