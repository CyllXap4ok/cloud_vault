import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'config.dart';
import 'vault.dart';

/// Порт локального сервера, если адрес введён без порта.
const int localServerPort = 8080;

/// Приводит введённый адрес к виду `scheme://host[:port]`.
///
/// Без схемы подставляется `https` для внешних адресов и `http` для адресов
/// локальной сети; у `http` без порта подставляется 8080.
/// Бросает [VaultError] с понятным текстом, если адрес не подходит.
String normalizeServer(String raw) {
  var value = raw.trim();
  if (value.isEmpty) {
    throw const VaultError('Введи адрес сервера.');
  }

  if (!value.contains('://')) {
    final host = value.split('/').first.split(':').first;
    value = '${Api.isLocalHost(host) ? 'http' : 'https'}://$value';
  }

  final Uri uri;
  try {
    uri = Uri.parse(value);
  } on FormatException {
    throw const VaultError('Не похоже на адрес сервера.');
  }

  if (uri.host.isEmpty) {
    throw const VaultError('В адресе нет имени сервера.');
  }
  if (uri.scheme != 'https' && uri.scheme != 'http') {
    throw const VaultError('Нужен адрес http:// или https://.');
  }
  if (uri.userInfo.isNotEmpty) {
    throw const VaultError('Убери логин и пароль из адреса.');
  }
  if (uri.hasQuery || uri.hasFragment) {
    throw const VaultError('Адрес не должен содержать параметров.');
  }
  if (uri.pathSegments.any((part) => part.isNotEmpty)) {
    throw const VaultError('Нужен только адрес сервера, без пути.');
  }

  final host = uri.host.contains(':') ? '[${uri.host}]' : uri.host;
  final port = uri.hasPort
      ? ':${uri.port}'
      : (uri.scheme == 'http' ? ':$localServerPort' : '');
  final address = '${uri.scheme}://$host$port';

  // Те же правила, что применяет клиент: http допустим только в локальной сети.
  Api(address);
  return address;
}

/// Адрес сервера, выбранный вручную и сохранённый на этом устройстве.
class ServerStore {
  static const _key = 'vault.server.v1';
  static const _storage = FlutterSecureStorage();

  Future<String?> read() async {
    try {
      final value = (await _storage.read(key: _key))?.trim();
      return (value == null || value.isEmpty) ? null : value;
    } catch (_) {
      return null;
    }
  }

  Future<void> save(String address) async {
    try {
      await _storage.write(key: _key, value: address);
    } catch (_) {
      // Без системного хранилища адрес придётся вводить снова.
    }
  }

  Future<void> clear() async {
    try {
      await _storage.delete(key: _key);
    } catch (_) {
      // Ничего не поделать: адрес просто останется прежним.
    }
  }
}

/// Адрес для работы приложения: сохранённый вручную или вшитый в сборку.
Future<String> resolveServer(ServerStore store) async {
  final saved = await store.read();
  if (saved == null) return defaultServer;
  try {
    return normalizeServer(saved);
  } on VaultError {
    await store.clear();
    return defaultServer;
  }
}
