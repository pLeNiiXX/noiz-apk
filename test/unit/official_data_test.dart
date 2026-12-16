// SQL fixtures are split across adjacent string literals for readability.
// ignore_for_file: no_adjacent_strings_in_list, prefer_single_quotes, missing_whitespace_between_adjacent_strings

import 'dart:io';

import 'package:bizkaia_transit/data/adapters/transit_repository_impl.dart';
import 'package:bizkaia_transit/data/live/gtfs_rt_alerts.dart';
import 'package:bizkaia_transit/data/local/app_database.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

/// Same layout as tools/build_gtfs/build_transit_db.py: trips point at a
/// shared stop pattern and `stop_times` is a view.
const _schema = [
  'CREATE TABLE stops (stop_id TEXT PRIMARY KEY, operator_id TEXT, stop_name TEXT, '
      'stop_lat REAL, stop_lon REAL, zone_id TEXT, parent_station TEXT, territory TEXT)',
  'CREATE TABLE routes (route_id TEXT PRIMARY KEY, operator_id TEXT, route_short_name TEXT, '
      'route_long_name TEXT, route_type INTEGER, route_color TEXT, territory TEXT)',
  'CREATE TABLE trips (trip_id TEXT PRIMARY KEY, route_id TEXT, service_id TEXT, '
      'trip_headsign TEXT, direction_id INTEGER, inferred_line TEXT, pattern_id INTEGER, start_s INTEGER)',
  'CREATE TABLE pattern_stops (pattern_id INTEGER, stop_sequence INTEGER, stop_id TEXT, '
      'arr_off INTEGER, dep_off INTEGER, PRIMARY KEY (pattern_id, stop_sequence))',
  'CREATE TABLE calendar (service_id TEXT PRIMARY KEY, monday INTEGER, tuesday INTEGER, '
      'wednesday INTEGER, thursday INTEGER, friday INTEGER, saturday INTEGER, sunday INTEGER, '
      'start_date TEXT, end_date TEXT)',
  'CREATE TABLE calendar_dates (service_id TEXT, date TEXT, exception_type INTEGER)',
  "CREATE VIEW stop_times AS SELECT t.trip_id, ps.stop_id, ps.stop_sequence, "
      "printf('%02d:%02d:%02d', (t.start_s + ps.arr_off) / 3600, (t.start_s + ps.arr_off) / 60 % 60, "
      "(t.start_s + ps.arr_off) % 60) AS arrival_time, "
      "printf('%02d:%02d:%02d', (t.start_s + ps.dep_off) / 3600, (t.start_s + ps.dep_off) / 60 % 60, "
      "(t.start_s + ps.dep_off) % 60) AS departure_time "
      'FROM trips t JOIN pattern_stops ps ON ps.pattern_id = t.pattern_id',
  "INSERT INTO stops VALUES ('m:7','metro','Abando',43.26,-2.93,NULL,NULL,'bizkaia'),"
      "('m:8','metro','Moyua',43.26,-2.94,NULL,NULL,'bizkaia')",
  "INSERT INTO routes VALUES ('m:MB:L1','metro','L1','Plentzia - Etxebarri',1,'#E8590C','bizkaia')",
  "INSERT INTO pattern_stops VALUES (1,1,'m:7',0,0),(1,2,'m:8',120,140)",
  // Tuesday 15 Dec service: a trip at 24:20 (00:20 on Wednesday).
  "INSERT INTO trips VALUES ('a','m:MB:L1','tue','Plentzia',0,'L1',1,87600)",
  // Wednesday 16 Dec service: trips at 08:00 and 23:50.
  "INSERT INTO trips VALUES ('b','m:MB:L1','wed','Plentzia',0,'L1',1,28800),"
      "('c','m:MB:L1','wed','Plentzia',0,'L1',1,85800)",
  "INSERT INTO calendar_dates VALUES ('tue','20261215',1),('wed','20261216',1)",
];

void main() {
  test('GTFS-RT alert feed: Spanish text, stops and effect', () {
    final feed = parseAlertFeed(
      File('test/fixtures/metro_alerts_sample.pb').readAsBytesSync(),
    );
    expect(feed.alerts, hasLength(1));
    final a = feed.alerts.single;
    expect(a.header, 'ASCENSOR AVERIADO'); // es, not the eu translation
    expect(a.description, 'ANDEN: SANTURTZI');
    expect(a.effect, 11);
    expect(a.entities.map((e) => e.stopId), ['41.0', '42.0']);
  });

  group('Official timetable departures', () {
    late AppDatabase db;
    late TransitRepositoryImpl repo;

    setUp(() async {
      final executor = NativeDatabase.memory(setup: (raw) {
        for (final sql in _schema) {
          raw.execute(sql);
        }
      });
      db = AppDatabase(executor: executor);
      repo = TransitRepositoryImpl(database: db);
    });

    test('times past 24:00 belong to the previous service day', () async {
      final deps = await repo.getDepartures(
        stopId: 'm:7',
        atTime: DateTime(2026, 12, 16, 0, 10),
      );
      expect(deps.first.tripId, 'a');
      expect(deps.first.scheduledTimeFormatted, '00:20');
      expect(deps.first.minutesRemaining, 10);
      expect(deps.map((d) => d.tripId), ['a', 'b', 'c']);
    });

    test('route search matches exact stop ids only', () async {
      final route = await db.findDirectRoute('m:7', 'm:8');
      expect(route, isNotNull);
      expect(await db.findDirectRoute('m:8', 'm:7'), isNull);
    });
  });
}
