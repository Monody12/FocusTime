import 'dart:convert';
import 'dart:typed_data';

import 'package:hashlib/hashlib.dart';

/// 原生平台（Windows/Android/Linux/VM 测试）：hashlib 优化版 Argon2id。
///
/// v1.12.1 修复：密码统一使用 UTF-8 编码，与 Web 端（hash-wasm）一致。
/// 旧版本错误地使用 `password.codeUnits`（Dart UTF-16 码元），导致
/// 包含非 ASCII 字符的口令在 Web↔原生客户端之间不通用。
Future<Uint8List> deriveArgon2id({
  required String password,
  required Uint8List salt,
  required int iterations,
  required int memoryKiB,
  required int lanes,
  required int length,
}) async {
  final digest = Argon2(
    type: Argon2Type.argon2id,
    version: Argon2Version.v13,
    parallelism: lanes,
    memorySizeKB: memoryKiB,
    iterations: iterations,
    hashLength: length,
    salt: salt,
  ).convert(utf8.encode(password));
  return Uint8List.fromList(digest.bytes);
}

/// 旧版原生 KDF：使用 Dart `String.codeUnits`（UTF-16 码元）作为密码输入。
///
/// 仅用于迁移：当 [deriveArgon2id]（UTF-8 编码）无法解锁旧锁时，
/// 回退到此函数尝试用旧编码解锁，成功后由调用方用新编码重包装。
/// ASCII-only 密码的 codeUnits 与 UTF-8 完全一致，此时返回 null 以跳过
/// 冗余的派生计算。Web 端始终使用 UTF-8，其后端同样返回 null。
Future<Uint8List?> deriveArgon2idLegacyCodeUnits({
  required String password,
  required Uint8List salt,
  required int iterations,
  required int memoryKiB,
  required int lanes,
  required int length,
}) async {
  // ASCII-only 密码的 codeUnits 与 UTF-8 编码完全一致，不需要回退。
  if (password.codeUnits.every((c) => c < 128)) return null;
  final digest = Argon2(
    type: Argon2Type.argon2id,
    version: Argon2Version.v13,
    parallelism: lanes,
    memorySizeKB: memoryKiB,
    iterations: iterations,
    hashLength: length,
    salt: salt,
  ).convert(password.codeUnits);
  return Uint8List.fromList(digest.bytes);
}
