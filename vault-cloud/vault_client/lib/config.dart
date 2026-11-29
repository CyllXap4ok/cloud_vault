import 'dart:io';

/// Адрес сервера пользователю не показывается: он задаётся один раз при сборке.
///
/// ```
/// flutter build windows --dart-define=VAULT_SERVER=https://vault.example.com
/// flutter build apk     --dart-define=VAULT_SERVER=https://vault.example.com
/// ```
const String _server = String.fromEnvironment('VAULT_SERVER');

/// Запасной адрес для локального запуска: без него отладочная сборка
/// обращается к серверу на этой же машине.
String get defaultServer {
  if (_server.isNotEmpty) return _server;
  if (Platform.isAndroid) return 'http://10.0.2.2:8080'; // эмулятор Android
  return 'http://127.0.0.1:8080';
}

const String appName = 'Сейф Облако';
const String appTagline = 'Личное хранилище для файлов и фотографий.';

/// Через сколько дней приложение попросит пароль ещё раз.
const Duration passwordAgainAfter = Duration(days: 30);
