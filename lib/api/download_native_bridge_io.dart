import 'package:sqflite_common_ffi/sqflite_ffi.dart';

export 'download_service_dart.dart' show DownloadServiceDart;
export 'download_isolate.dart' show DownloadStateDart;

void initDesktopSqfliteFfi() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
}
