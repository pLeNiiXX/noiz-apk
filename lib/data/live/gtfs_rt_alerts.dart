import 'dart:convert';
import 'dart:typed_data';

/// Official service-alert feeds (GTFS Realtime, Alerts) of the operators that
/// publish them. All CC BY 4.0; see docs/licencias-datos.md.
class AlertFeed {
  const AlertFeed(this.operatorId, this.url);
  final String operatorId;
  final String url;
}

const officialAlertFeeds = [
  AlertFeed('metro',
      'https://ctb-gtfs-rt.s3.eu-south-2.amazonaws.com/metro-bilbao-service-alerts.pb'),
  AlertFeed('bizkaibus',
      'https://baliabideak.bizkaia.eus/Bizkaibus/GTFSRealTime/FeedAlerts.pb'),
  AlertFeed('euskotren',
      'https://opendata.euskadi.eus/transport/moveuskadi/euskotren/gtfsrt_euskotren_alerts.pb'),
  AlertFeed('renfe', 'https://gtfsrt.renfe.com/alerts.pb'),
];

/// One `informed_entity` of an alert.
class RtInformedEntity {
  RtInformedEntity({this.agencyId, this.routeId, this.stopId});
  final String? agencyId;
  final String? routeId;
  final String? stopId;
}

/// One alert as published, before any app-specific clean-up.
class RtAlert {
  RtAlert({
    required this.id,
    required this.header,
    required this.description,
    required this.effect,
    required this.periods,
    required this.entities,
  });
  final String id;
  final String header;
  final String description;
  final int effect;
  final List<(int?, int?)> periods; // (start, end) in Unix seconds
  final List<RtInformedEntity> entities;

  bool activeAt(int nowSeconds) =>
      periods.isEmpty ||
      periods.any((p) => (p.$1 ?? 0) <= nowSeconds && nowSeconds <= (p.$2 ?? 1 << 62));
}

class RtAlertFeed {
  RtAlertFeed(this.timestamp, this.alerts);
  final int? timestamp;
  final List<RtAlert> alerts;
}

/// Minimal protobuf reader: only the GTFS-RT fields alerts need.
class _Reader {
  _Reader(this.bytes, [int? start, int? end])
      : pos = start ?? 0,
        end = end ?? bytes.length;
  final Uint8List bytes;
  int pos;
  final int end;

  bool get done => pos >= end;

  int varint() {
    var result = 0;
    var shift = 0;
    while (true) {
      if (pos >= end) throw const FormatException('Truncated varint');
      final b = bytes[pos++];
      result |= (b & 0x7f) << shift;
      if (b < 0x80) return result;
      shift += 7;
      if (shift > 63) throw const FormatException('Varint too long');
    }
  }

  /// Next field: (field number, wire type).
  (int, int) tag() {
    final t = varint();
    return (t >> 3, t & 7);
  }

  _Reader sub() {
    final len = varint();
    if (len < 0 || pos + len > end) throw const FormatException('Bad length');
    final r = _Reader(bytes, pos, pos + len);
    pos += len;
    return r;
  }

  String string() {
    final r = sub();
    return utf8.decode(Uint8List.sublistView(bytes, r.pos, r.end), allowMalformed: true);
  }

  void skip(int wire) {
    switch (wire) {
      case 0:
        varint();
      case 1:
        pos += 8;
      case 2:
        sub();
      case 5:
        pos += 4;
      default:
        throw FormatException('Unsupported wire type $wire');
    }
  }
}

/// Picks the Spanish translation, else the first one.
String _translated(_Reader r) {
  String? first;
  String? es;
  while (!r.done) {
    final (f, w) = r.tag();
    if (f == 1 && w == 2) {
      final t = r.sub();
      String? text;
      String? lang;
      while (!t.done) {
        final (tf, tw) = t.tag();
        if (tf == 1 && tw == 2) {
          text = t.string();
        } else if (tf == 2 && tw == 2) {
          lang = t.string();
        } else {
          t.skip(tw);
        }
      }
      if (text == null || text.trim().isEmpty) continue;
      first ??= text;
      if (lang != null && lang.toLowerCase().startsWith('es')) es ??= text;
    } else {
      r.skip(w);
    }
  }
  return (es ?? first ?? '').trim();
}

RtAlert _alert(String id, _Reader r) {
  var header = '';
  var description = '';
  var effect = 0;
  final periods = <(int?, int?)>[];
  final entities = <RtInformedEntity>[];
  while (!r.done) {
    final (f, w) = r.tag();
    switch ((f, w)) {
      case (1, 2):
        final p = r.sub();
        int? start;
        int? end;
        while (!p.done) {
          final (pf, pw) = p.tag();
          if (pf == 1 && pw == 0) {
            start = p.varint();
          } else if (pf == 2 && pw == 0) {
            end = p.varint();
          } else {
            p.skip(pw);
          }
        }
        periods.add((start, end));
      case (5, 2):
        final e = r.sub();
        String? agency;
        String? route;
        String? stop;
        while (!e.done) {
          final (ef, ew) = e.tag();
          if (ef == 1 && ew == 2) {
            agency = e.string();
          } else if (ef == 2 && ew == 2) {
            route = e.string();
          } else if (ef == 5 && ew == 2) {
            stop = e.string();
          } else {
            e.skip(ew);
          }
        }
        entities.add(RtInformedEntity(agencyId: agency, routeId: route, stopId: stop));
      case (7, 0):
        effect = r.varint();
      case (10, 2):
        header = _translated(r.sub());
      case (11, 2):
        description = _translated(r.sub());
      default:
        r.skip(w);
    }
  }
  return RtAlert(
    id: id,
    header: header,
    description: description,
    effect: effect,
    periods: periods,
    entities: entities,
  );
}

/// Parses a GTFS-RT FeedMessage and returns its alerts.
RtAlertFeed parseAlertFeed(Uint8List bytes) {
  final r = _Reader(bytes);
  int? timestamp;
  final alerts = <RtAlert>[];
  while (!r.done) {
    final (f, w) = r.tag();
    if (f == 1 && w == 2) {
      final h = r.sub();
      while (!h.done) {
        final (hf, hw) = h.tag();
        if (hf == 3 && hw == 0) {
          timestamp = h.varint();
        } else {
          h.skip(hw);
        }
      }
    } else if (f == 2 && w == 2) {
      final e = r.sub();
      var id = '';
      var deleted = false;
      RtAlert? alert;
      while (!e.done) {
        final (ef, ew) = e.tag();
        if (ef == 1 && ew == 2) {
          id = e.string();
        } else if (ef == 2 && ew == 0) {
          deleted = e.varint() != 0;
        } else if (ef == 5 && ew == 2) {
          alert = _alert(id, e.sub());
        } else {
          e.skip(ew);
        }
      }
      if (alert != null && !deleted) {
        alerts.add(RtAlert(
          id: id,
          header: alert.header,
          description: alert.description,
          effect: alert.effect,
          periods: alert.periods,
          entities: alert.entities,
        ));
      }
    } else {
      r.skip(w);
    }
  }
  return RtAlertFeed(timestamp, alerts);
}
