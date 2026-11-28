import 'dart:io';

import 'package:path_provider/path_provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<void> initializeDatabasePlatform() async {
  if (Platform.isWindows || Platform.isLinux) {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  } else if (Platform.isMacOS) {
    // sqflite_darwin 默认把库放在 ~/Documents，非沙盒 macOS 下会污染用户文稿目录；
    // 统一落到 ~/Library/Application Support/<BundleID>，与附件目录保持一致。
    final supportDir = await getApplicationSupportDirectory();
    if (!await supportDir.exists()) {
      await supportDir.create(recursive: true);
    }
    await databaseFactory.setDatabasesPath(supportDir.path);
  }
}
