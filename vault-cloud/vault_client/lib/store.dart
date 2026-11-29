import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Сохранённый вход: приложение помнит аккаунт и ключ хранилища,
/// поэтому пароль нужен только при первом входе и после истечения срока.
class StoredSession {
  const StoredSession({
    required this.login,
    required this.refresh,
    required this.root,
    required this.savedAt,
  });

  final String login;
  final String refresh;
  final String root;
  final DateTime savedAt;
}

class SessionStore {
  static const _key = 'vault.session.v1';
  static const _storage = FlutterSecureStorage();

  Future<StoredSession?> read() async {
    try {
      final raw = await _storage.read(key: _key);
      if (raw == null) return null;
      final map = jsonDecode(raw) as Map<String, dynamic>;
      final login = map['login'];
      final refresh = map['refresh'];
      final root = map['root'];
      final savedAt = DateTime.tryParse(map['saved_at'] as String? ?? '');
      if (login is! String ||
          refresh is! String ||
          root is! String ||
          savedAt == null) {
        await clear();
        return null;
      }
      return StoredSession(
        login: login,
        refresh: refresh,
        root: root,
        savedAt: savedAt,
      );
    } catch (_) {
      await clear();
      return null;
    }
  }

  Future<void> save(StoredSession session) => _storage.write(
    key: _key,
    value: jsonEncode({
      'login': session.login,
      'refresh': session.refresh,
      'root': session.root,
      'saved_at': session.savedAt.toIso8601String(),
    }),
  );

  Future<void> clear() async {
    try {
      await _storage.delete(key: _key);
    } catch (_) {
      // Если системное хранилище недоступно, вход просто потребуется снова.
    }
  }
}
