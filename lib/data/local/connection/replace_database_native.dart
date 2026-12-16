import 'dart:io';
import 'dart:typed_data';

import 'package:sqlite3/sqlite3.dart';

/// Writes [bytes] (a new `transit.sqlite`) to [targetPath], keeping the
/// user's own tables from the database it replaces.
Future<void> installTransitDatabase(String targetPath, Uint8List bytes) async {
  final incoming = File('$targetPath.incoming');
  await incoming.writeAsBytes(bytes, flush: true);
  replaceTransitDatabase(targetPath: targetPath, incomingPath: incoming.path);
}

/// Swaps the schedule database at [targetPath] for the one at
/// [incomingPath].
///
/// Schedules and the user's data share one file, so a plain overwrite would
/// wipe the saved trips every time the timetable is updated. Before the swap
/// every `user_*` table (schema, indexes and rows) is copied from the old
/// file into the new one. If the old file cannot be read (missing or
/// corrupt) the swap still happens: the timetable matters more than a
/// broken file.
void replaceTransitDatabase({
  required String targetPath,
  required String incomingPath,
}) {
  final target = File(targetPath);
  if (target.existsSync() && target.lengthSync() > 0) {
    final db = sqlite3.open(incomingPath);
    try {
      db.execute('ATTACH DATABASE ? AS old', [targetPath]);
      final objects = db.select(
        r"SELECT type, name, sql FROM old.sqlite_master WHERE tbl_name LIKE 'user\_%' "
            r"ESCAPE '\' AND sql IS NOT NULL ORDER BY type = 'index'",
      );
      db.execute('BEGIN');
      for (final o in objects) {
        final name = o['name'] as String;
        if (o['type'] == 'table') {
          db.execute('DROP TABLE IF EXISTS main."$name"');
          db.execute(o['sql'] as String);
          db.execute('INSERT INTO main."$name" SELECT * FROM old."$name"');
        } else if (o['type'] == 'index') {
          db.execute('DROP INDEX IF EXISTS main."$name"');
          db.execute(o['sql'] as String);
        }
      }
      db.execute('COMMIT');
    } on SqliteException {
      if (db.autocommit == false) db.execute('ROLLBACK');
    } finally {
      db.dispose();
    }
  }
  for (final suffix in ['-wal', '-shm', '-journal']) {
    final f = File('$targetPath$suffix');
    if (f.existsSync()) f.deleteSync();
  }
  File(incomingPath).renameSync(targetPath);
}
