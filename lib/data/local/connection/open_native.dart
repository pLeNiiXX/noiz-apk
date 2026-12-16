import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../../core/constants/transit_constants.dart';
import 'replace_database_native.dart';

/// Opens `transit.sqlite` from the documents directory.
///
/// The bundled asset is installed when there is no database yet, or when the
/// app ships a different bundled timetable than the one installed last time
/// (tracked by its SHA-256 in `transit_bundle.sha256`). A timetable that
/// `ScheduleSyncService` downloaded later is left alone, and the user's saved
/// trips are carried over on every install.
QueryExecutor openTransitDatabase({File? file}) {
  if (file != null) {
    return NativeDatabase.createInBackground(file);
  }
  return LazyDatabase(() async {
    final docs = await getApplicationDocumentsDirectory();
    final dbFile = File(p.join(docs.path, TransitConstants.sqliteDbFileName));
    final stampFile = File(p.join(docs.path, 'transit_bundle.sha256'));
    try {
      final data = await rootBundle.load('assets/db/transit.sqlite');
      final bytes = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
      final hash = sha256.convert(bytes).toString();
      final installed = stampFile.existsSync() ? stampFile.readAsStringSync().trim() : null;
      if (!dbFile.existsSync() || dbFile.lengthSync() < 1024 || installed != hash) {
        await installTransitDatabase(dbFile.path, bytes);
        stampFile.writeAsStringSync(hash, flush: true);
      }
    } catch (_) {
      // No usable asset: open whatever is on disk.
    }
    return NativeDatabase.createInBackground(dbFile);
  });
}
