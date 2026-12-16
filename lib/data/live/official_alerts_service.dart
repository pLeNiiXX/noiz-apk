import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show kIsWeb;

import 'package:bizkaia_transit/data/live/gtfs_rt_alerts.dart';

/// Thrown when the official feeds cannot be read from this platform.
class AlertsUnavailableOnWeb implements Exception {
  const AlertsUnavailableOnWeb();
  @override
  String toString() =>
      'Los operadores no permiten leer sus avisos desde el navegador.';
}

/// An official alert, cleaned up but not yet tied to the local schedule DB.
class OfficialAlert {
  OfficialAlert({
    required this.id,
    required this.operatorId,
    required this.title,
    required this.body,
    required this.severity,
    required this.end,
    required this.routeIds,
    required this.stopIds,
    required this.networkWide,
    this.namesEuskadiRoute = false,
  });
  final String id;
  final String operatorId;
  final String title;
  final String body;
  final String severity; // info | warning | severe
  final DateTime? end;

  /// Route and stop ids in the local DB's format (`b:651`, `m:7`…).
  final List<String> routeIds;
  final List<String> stopIds;
  final bool networkWide;

  /// Renfe only: the alert names a Bilbao (60T) or San Sebastián (61T) line.
  final bool namesEuskadiRoute;
}

/// Result of one refresh: the alerts plus the operators whose feed failed,
/// so the UI never shows "no incidents" for a feed it could not read.
class OfficialAlertsResult {
  OfficialAlertsResult(this.alerts, this.failedOperators);
  final List<OfficialAlert> alerts;
  final List<String> failedOperators;
}

/// Reads the operators' GTFS-RT service alerts (Metro Bilbao, Bizkaibus,
/// Euskotren and Renfe Cercanías). Native only: the feeds send no CORS
/// headers, so a browser cannot read them.
class OfficialAlertsService {
  OfficialAlertsService({Dio? dio})
      : _dio = dio ??
            Dio(BaseOptions(
              connectTimeout: const Duration(seconds: 10),
              receiveTimeout: const Duration(seconds: 15),
              responseType: ResponseType.bytes,
            ));

  final Dio _dio;
  OfficialAlertsResult? _cache;
  DateTime? _cachedAt;

  static const _staleAfter = Duration(hours: 6);
  static const _maxStops = 8;
  static const _small = {
    'de', 'del', 'la', 'las', 'el', 'los', 'y', 'a', 'en', 'e', 'o', 'al',
    'por', 'con',
  };

  // GTFS-RT Alert.Effect → app severity.
  static String _severity(int effect) => switch (effect) {
        1 => 'severe', // NO_SERVICE
        2 || 3 || 4 || 6 => 'warning', // reduced, delays, detour, modified
        _ => 'info',
      };

  // Stop/route id prefixes used by tools/build_gtfs/build_transit_db.py.
  static const _prefix = {
    'metro': 'm',
    'bizkaibus': 'b',
    'euskotren': 'e',
    'renfe': 'r',
  };

  Future<OfficialAlertsResult> fetch({bool force = false}) async {
    if (kIsWeb) throw const AlertsUnavailableOnWeb();
    final cachedAt = _cachedAt;
    if (!force &&
        _cache != null &&
        cachedAt != null &&
        DateTime.now().difference(cachedAt) < const Duration(minutes: 1)) {
      return _cache!;
    }
    final now = DateTime.now();
    final results = await Future.wait(
      officialAlertFeeds.map((f) => _collect(f, now).then<List<OfficialAlert>?>(
            (a) => a,
            onError: (Object _) => null,
          )),
    );
    final alerts = <OfficialAlert>[];
    final failed = <String>[];
    for (var i = 0; i < results.length; i++) {
      final r = results[i];
      if (r == null) {
        failed.add(officialAlertFeeds[i].operatorId);
      } else {
        alerts.addAll(r);
      }
    }
    const rank = {'severe': 0, 'warning': 1, 'info': 2};
    alerts.sort((a, b) => rank[a.severity]!.compareTo(rank[b.severity]!));
    _cache = OfficialAlertsResult(alerts, failed);
    _cachedAt = now;
    return _cache!;
  }

  Future<List<OfficialAlert>> _collect(AlertFeed feed, DateTime now) async {
    final res = await _dio.get<List<int>>(feed.url);
    final feedMsg = parseAlertFeed(Uint8List.fromList(res.data ?? const []));
    final nowS = now.millisecondsSinceEpoch ~/ 1000;
    if (feedMsg.timestamp != null &&
        nowS - feedMsg.timestamp! > _staleAfter.inSeconds) {
      return const [];
    }
    final p = _prefix[feed.operatorId]!;
    final merged = <String, OfficialAlert>{};

    for (final a in feedMsg.alerts) {
      if (!a.activeAt(nowS)) continue;
      // Renfe's feed is national: keep only the Euskadi networks
      // (60T Bilbao, 61T San Sebastián).
      // Alerts that only name stations are kept here; the repository drops
      // those whose stations are not in the Euskadi schedule.
      if (feed.operatorId == 'renfe' &&
          !a.entities.any((e) =>
              RegExp('^6[01]T').hasMatch(e.routeId ?? '') ||
              (e.stopId ?? '').isNotEmpty)) {
        continue;
      }

      var title = a.header;
      var body = a.description;
      // Bizkaibus titles every alert "Incidencia"; the real title is the
      // first clause of the description.
      if ((title.isEmpty || title.toLowerCase() == 'incidencia') && body.contains(':')) {
        final i = body.indexOf(':');
        title = body.substring(0, i);
        body = body.substring(i + 1);
      } else if (title.isEmpty && body.isNotEmpty) {
        // Renfe leaves the header empty: use the first sentence as title.
        final m = RegExp(r'^(.{8,90}?)[.!](\s|$)').firstMatch(body.trim());
        if (m != null) {
          title = m.group(1)!;
          body = body.trim().substring(m.end).trim();
        }
      }
      title = _tidy(title);
      body = _tidy(body);
      if (title.isEmpty) title = 'Incidencia';

      final routes = <String>{};
      final stops = <String>{};
      for (final e in a.entities) {
        if (e.routeId != null && e.routeId!.isNotEmpty) {
          routes.add('$p:${_cleanId(e.routeId!)}');
        }
        if (e.stopId != null && e.stopId!.isNotEmpty) {
          stops.add('$p:${_stopId(feed.operatorId, e.stopId!)}');
        }
      }

      final ends = a.periods.map((x) => x.$2).whereType<int>().toList()..sort();
      final key = '${feed.operatorId}|$title|$body';
      final prev = merged[key];
      if (prev != null) {
        prev.routeIds.addAll(routes.where((r) => !prev.routeIds.contains(r)));
        prev.stopIds.addAll(stops.where((s) => !prev.stopIds.contains(s)));
        continue;
      }
      merged[key] = OfficialAlert(
        id: '${feed.operatorId}:${a.id}',
        operatorId: feed.operatorId,
        title: title,
        body: body,
        severity: _severity(a.effect),
        end: ends.isEmpty ? null : DateTime.fromMillisecondsSinceEpoch(ends.last * 1000),
        routeIds: routes.toList(),
        stopIds: stops.toList(),
        networkWide: false,
        namesEuskadiRoute: a.entities.any((e) => RegExp('^6[01]T').hasMatch(e.routeId ?? '')),
      );
    }

    return merged.values.map((a) {
      if (a.operatorId != 'metro' || a.stopIds.length <= _maxStops) return a;
      // Too many stops to be specific (Metro marks the whole network):
      // treat it as network-wide.
      return OfficialAlert(
        id: a.id,
        operatorId: a.operatorId,
        title: a.title,
        body: a.body,
        severity: a.severity,
        end: a.end,
        routeIds: a.routeIds,
        stopIds: const [],
        networkWide: true,
        namesEuskadiRoute: a.namesEuskadiRoute,
      );
    }).toList();
  }

  static String _cleanId(String id) => id
      .replaceFirst(RegExp('^ES:Euskotren:(StopPlace|Quay|Place|Line|Service):'), '')
      .replaceFirst(RegExp(r':$'), '');

  // Metro publishes platforms ("7.0"); the DB stores the station ("7").
  static String _stopId(String op, String id) =>
      op == 'metro' ? id.split('.').first : _cleanId(id);

  /// Shouty feeds ("TRASLADO PARADA EN BERMEO") become sentence-ish title
  /// case with small words lower; mixed-case text is kept as published.
  static String _tidy(String raw) {
    final s = raw.replaceAll(RegExp(r'\s+'), ' ').replaceAllMapped(
          RegExp(r':(?=\S)'),
          (_) => ': ',
        ).trim();
    if (s.isEmpty || s != s.toUpperCase()) return s;
    final words = s.toLowerCase().split(' ');
    return [
      for (var i = 0; i < words.length; i++)
        i > 0 && _small.contains(words[i]) || words[i].isEmpty
            ? words[i]
            : words[i][0].toUpperCase() + words[i].substring(1),
    ].join(' ');
  }
}
