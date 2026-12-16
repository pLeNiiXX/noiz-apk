import 'dart:typed_data';

/// The browser build keeps the database in memory and never swaps files.
Future<void> installTransitDatabase(String targetPath, Uint8List bytes) =>
    throw UnsupportedError('No database files in the browser build');

void replaceTransitDatabase({
  required String targetPath,
  required String incomingPath,
}) =>
    throw UnsupportedError('No database files in the browser build');
