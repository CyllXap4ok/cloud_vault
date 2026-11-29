import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';
import 'package:sodium/sodium_sumo.dart';

const blockSize = 1024 * 1024;
const maxFileSize = 32 * blockSize;
const maxThumbSize = 128 * 1024 - 40;
const catalogLimit = 32 * blockSize;

typedef JsonMap = Map<String, dynamic>;

class VaultError implements Exception {
  const VaultError(this.message, {this.status});

  final String message;
  final int? status;

  @override
  String toString() => message;
}

Uint8List utf(String value) => Uint8List.fromList(utf8.encode(value));

JsonMap readMap(Uint8List bytes) =>
    Map<String, dynamic>.from(jsonDecode(utf8.decode(bytes)) as Map);

void wipe(Uint8List bytes) => bytes.fillRange(0, bytes.length, 0);

int partsFor(int size) => (size + blockSize - 1) ~/ blockSize;

final _idPattern = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
);

String _uuid(Sodium sodium) {
  final bytes = sodium.randombytes.buf(16);
  bytes[6] = (bytes[6] & 15) | 64;
  bytes[8] = (bytes[8] & 63) | 128;
  final h = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  return '${h.substring(0, 8)}-${h.substring(8, 12)}-'
      '${h.substring(12, 16)}-${h.substring(16, 20)}-${h.substring(20)}';
}

class Api {
  Api(String address) : base = _validated(address);

  final Uri base;
  String? token;
  String? refreshToken;

  /// Вызывается, когда срок действия токена истёк: обновляет его
  /// и сохраняет новую пару токенов.
  Future<void> Function()? reauthorize;

  static bool isLocalHost(String host) =>
      host == 'localhost' ||
      host == '127.0.0.1' ||
      host == '::1' ||
      host == '10.0.2.2' ||
      host.startsWith('192.168.') ||
      host.startsWith('10.') ||
      host.startsWith('172.16.');

  static Uri _validated(String address) {
    final uri = Uri.tryParse(address.trim());
    if (uri == null ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        (uri.path.isNotEmpty && uri.path != '/')) {
      throw const VaultError('Сервер не настроен: неверный адрес в сборке.');
    }
    if (uri.scheme != 'https' && !isLocalHost(uri.host)) {
      throw const VaultError('Для этого адреса нужен HTTPS.');
    }
    return uri.replace(path: '');
  }

  /// Запрос без автоматического обновления токена.
  Future<Uint8List> send(
    String method,
    String path, {
    JsonMap? json,
    Uint8List? binary,
    int limit = 3 * blockSize,
  }) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 12)
      ..autoUncompress = false;

    try {
      return await (() async {
        final req = await client.openUrl(method, base.replace(path: path));
        req.followRedirects = false;
        final session = token;
        if (session != null) {
          req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $session');
        }

        if (json != null) {
          req.headers.contentType = ContentType.json;
          req.add(utf(jsonEncode(json)));
        } else if (binary != null) {
          req.headers.contentType = ContentType.binary;
          req.add(binary);
        } else {
          req.contentLength = 0;
        }

        final res = await req.close();
        final status = res.statusCode;
        if (status < 200 || status >= 300) {
          await res.drain<void>();
          throw VaultError(switch (status) {
            400 => 'Код не подошёл или устарел. Запроси новый.',
            401 =>
              session == null
                  ? 'Неверный логин или пароль.'
                  : 'Сессия закончилась. Войди снова.',
            403 => 'Сервер не разрешил действие. Для регистрации проверь ALLOW_SIGNUP.',
            404 => 'Не найдено на сервере.',
            409 => 'Конфликт: логин или почта уже заняты.',
            413 => 'Превышен допустимый размер или квота сервера.',
            422 => 'Проверь правильность заполнения полей.',
            429 => 'Слишком много попыток. Подожди минуту и повтори.',
            503 => 'Сервер не настроен для этого способа входа.',
            _ => 'Сервер вернул HTTP $status.',
          }, status: status);
        }

        if (res.contentLength > limit) {
          throw const VaultError('Ответ сервера слишком большой.');
        }
        final output = BytesBuilder(copy: false);
        await for (final chunk in res) {
          if (output.length + chunk.length > limit) {
            throw const VaultError('Ответ сервера слишком большой.');
          }
          output.add(chunk);
        }
        return output.takeBytes();
      })().timeout(const Duration(seconds: 75));
    } on TimeoutException {
      throw const VaultError('Сервер не ответил вовремя. Проверь связь.');
    } on HandshakeException {
      throw const VaultError('Не удалось проверить HTTPS-сертификат сервера.');
    } on SocketException {
      throw const VaultError('Нет связи с сервером. Проверь сеть.');
    } finally {
      client.close(force: true);
    }
  }

  /// Запрос с автоматическим обновлением сессии по refresh-токену.
  Future<Uint8List> call(
    String method,
    String path, {
    JsonMap? json,
    Uint8List? binary,
    int limit = 3 * blockSize,
    bool retry = true,
  }) async {
    try {
      return await send(method, path, json: json, binary: binary, limit: limit);
    } on VaultError catch (error) {
      final renew = reauthorize;
      if (error.status != 401 || renew == null || !retry) rethrow;
      await renew();
      return send(method, path, json: json, binary: binary, limit: limit);
    }
  }

  Future<JsonMap> callJson(
    String method,
    String path, {
    JsonMap? json,
    int limit = 3 * blockSize,
  }) async => readMap(await call(method, path, json: json, limit: limit));

  Future<JsonMap> sendJson(String method, String path, {JsonMap? json}) async =>
      readMap(await send(method, path, json: json));
}

// Argon2id работает в отдельном изоляте, чтобы не задерживать интерфейс.
Future<Uint8List> _deriveSecret(String secret, Uint8List salt) =>
    Isolate.run(() async {
      final sodium = await SodiumSumoInit.init();
      final passwordBytes = Uint8List.fromList(utf8.encode(secret));

      try {
        final key = sodium.crypto.pwhash.call(
          outLen: 32,
          password: Int8List.sublistView(passwordBytes),
          salt: salt,
          opsLimit: 3,
          memLimit: 64 * blockSize,
          alg: CryptoPwhashAlgorithm.argon2id13,
        );

        try {
          return key.extractBytes();
        } finally {
          key.dispose();
        }
      } finally {
        wipe(passwordBytes);
      }
    });

class VaultCrypto {
  VaultCrypto(this.sodium);
  final Sodium sodium;

  Uint8List seal(SecureKey key, Uint8List bytes, String label) {
    final aead = sodium.crypto.aeadXChaCha20Poly1305IETF;
    final nonce = sodium.randombytes.buf(24);
    final cipher = aead.encrypt(
      message: bytes,
      nonce: nonce,
      key: key,
      additionalData: utf('vault-v1|$label'),
    );
    return Uint8List(nonce.length + cipher.length)
      ..setAll(0, nonce)
      ..setAll(nonce.length, cipher);
  }

  Uint8List open(SecureKey key, Uint8List box, String label) {
    if (box.length < 40) {
      throw const VaultError('Повреждённый зашифрованный пакет.');
    }
    try {
      return sodium.crypto.aeadXChaCha20Poly1305IETF.decrypt(
        cipherText: Uint8List.sublistView(box, 24),
        nonce: Uint8List.sublistView(box, 0, 24),
        key: key,
        additionalData: utf('vault-v1|$label'),
      );
    } on SodiumException {
      throw const VaultError(
        'Не удалось расшифровать данные или проверить их целостность.',
      );
    }
  }

  SecureKey importKey(Uint8List bytes) {
    try {
      if (bytes.length != 32) throw const VaultError('Неверный размер ключа.');
      return sodium.secureCopy(bytes);
    } finally {
      wipe(bytes);
    }
  }

  SecureKey randomKey() => importKey(sodium.randombytes.buf(32));

  SecureKey derive(SecureKey root, String label) => importKey(
    sodium.crypto.genericHash(
      message: utf('vault-v1|$label'),
      outLen: 32,
      key: root,
    ),
  );

  /// Новый ключ восстановления: 32 случайных байта в виде текста.
  String newRecoveryKey() {
    final bytes = sodium.randombytes.buf(32);
    try {
      return 'SV1-${base64UrlEncode(bytes).replaceAll('=', '')}';
    } finally {
      wipe(bytes);
    }
  }

  SecureKey importRecoveryKey(String code) {
    final value = code.trim();
    if (!value.toUpperCase().startsWith('SV1-')) {
      throw const VaultError('Ключ восстановления должен начинаться с SV1-.');
    }
    try {
      return importKey(
        base64Url.decode(base64Url.normalize(value.substring(4))),
      );
    } on FormatException {
      throw const VaultError('Ключ восстановления повреждён.');
    }
  }

  /// Доказательство знания ключа восстановления. Сервер хранит только его хеш
  /// и не может вывести из него ни ключ, ни пароль.
  String recoveryProof(SecureKey recoveryKey) {
    final key = derive(recoveryKey, 'recovery-proof');
    try {
      return base64Encode(key.extractBytes());
    } finally {
      key.dispose();
    }
  }

  /// Конверт ключа: root запечатан паролем и ключом восстановления.
  /// Ни то, ни другое не покидает устройство.
  Future<JsonMap> createEnvelope(
    SecureKey root,
    String login,
    String password,
    SecureKey recoveryKey,
  ) async {
    final salt = sodium.randombytes.buf(16);
    final passKey = importKey(await _deriveSecret(password, salt));
    try {
      final raw = root.extractBytes();
      try {
        return {
          'salt': base64Encode(salt),
          'p': base64Encode(seal(passKey, raw, 'password|$login')),
          'r': base64Encode(seal(recoveryKey, raw, 'recovery|$login')),
          'v': recoveryProof(recoveryKey),
        };
      } finally {
        wipe(raw);
      }
    } finally {
      passKey.dispose();
    }
  }

  Future<SecureKey> unlockWithPassword(
    JsonMap box,
    String login,
    String password,
  ) async {
    final salt = base64Decode(box['salt'] as String);
    if (salt.length != 16) throw const VaultError('Повреждена копия ключа.');
    final key = importKey(await _deriveSecret(password, salt));
    try {
      return importKey(
        open(key, base64Decode(box['p'] as String), 'password|$login'),
      );
    } on VaultError {
      throw const VaultError('Неверный пароль хранилища.');
    } finally {
      key.dispose();
    }
  }

  /// Расшифровывает ключ хранилища ключом восстановления.
  SecureKey unlockWithRecovery(
    JsonMap box,
    String login,
    SecureKey recoveryKey,
  ) {
    final sealed = box['r'];
    if (sealed is! String) {
      throw const VaultError('У этого аккаунта нет ключа восстановления.');
    }
    try {
      return importKey(
        open(recoveryKey, base64Decode(sealed), 'recovery|$login'),
      );
    } on VaultError {
      throw const VaultError('Ключ восстановления не подходит к хранилищу.');
    }
  }
}

class VaultEntry {
  const VaultEntry({
    required this.id,
    required this.name,
    required this.parent,
    required this.folder,
    required this.size,
    required this.photo,
    required this.hasThumb,
    required this.wrappedKey,
    required this.updatedAt,
  });

  final String id;
  final String name;
  final String? parent;
  final bool folder;
  final int size;
  final bool photo;
  final bool hasThumb;
  final Uint8List? wrappedKey;
  final DateTime updatedAt;

  bool get isFile => !folder;
}

class Vault {
  Vault(this.crypto, this.api, this.root, this.login);

  final VaultCrypto crypto;
  final Api api;
  final SecureKey root;
  final String login;

  VaultEntry _readMeta(String id, String encoded, DateTime updatedAt) {
    if (!_idPattern.hasMatch(id) || encoded.length > 4096) {
      throw const VaultError('Получена запись неподдерживаемого формата.');
    }
    final key = crypto.derive(root, 'catalog');
    try {
      final bytes = crypto.open(key, base64Decode(encoded), 'meta|$id');
      final meta = readMap(bytes);
      final name = meta['name'];
      final version = meta['v'];
      if (name is! String ||
          name.isEmpty ||
          utf8.encode(name).length > 255 ||
          (version != 1 && version != 2)) {
        throw const VaultError('Повреждено имя или формат записи.');
      }
      final parent = meta['parent'];
      if (parent != null &&
          (parent is! String || !_idPattern.hasMatch(parent))) {
        throw const VaultError('Повреждена папка записи.');
      }

      if (meta['kind'] == 'folder') {
        return VaultEntry(
          id: id,
          name: name,
          parent: parent as String?,
          folder: true,
          size: 0,
          photo: false,
          hasThumb: false,
          wrappedKey: null,
          updatedAt: updatedAt,
        );
      }

      final size = meta['size'];
      if (size is! int ||
          size < 0 ||
          size > maxFileSize ||
          meta['n'] != partsFor(size)) {
        throw const VaultError('Неверный размер или формат файла.');
      }
      final wrappedKey = meta['key'];
      if (wrappedKey is! String) {
        throw const VaultError('Повреждён ключ файла.');
      }
      final wrapped = base64Decode(wrappedKey);
      if (wrapped.length != 72) {
        throw const VaultError('Повреждён ключ файла.');
      }
      return VaultEntry(
        id: id,
        name: name,
        parent: parent as String?,
        folder: false,
        size: size,
        photo: meta['photo'] == true,
        hasThumb: meta['thumb'] == true,
        wrappedKey: wrapped,
        updatedAt: updatedAt,
      );
    } finally {
      key.dispose();
    }
  }

  SecureKey _fileKey(VaultEntry f) {
    final wrapped = f.wrappedKey;
    if (wrapped == null) throw const VaultError('У папки нет файлового ключа.');
    final wrapping = crypto.derive(root, 'file-wrap');
    try {
      return crypto.importKey(
        crypto.open(wrapping, wrapped, 'file-key|${f.id}'),
      );
    } finally {
      wrapping.dispose();
    }
  }

  Future<List<VaultEntry>> catalog() async {
    final raw = await api.call('GET', '/v1/files', limit: catalogLimit);
    return (jsonDecode(utf8.decode(raw)) as List)
        .map((row) {
          final map = Map<String, dynamic>.from(row as Map);
          final updated = DateTime.tryParse(map['touched_at'] as String? ?? '');
          return _readMeta(
            map['id'] as String,
            map['meta'] as String,
            (updated ?? DateTime.now()).toLocal(),
          );
        })
        .toList(growable: false);
  }

  Future<Uint8List> thumbnail(VaultEntry f) async {
    final data = await api.call(
      'GET',
      '/v1/files/${f.id}/thumb',
      limit: 128 * 1024,
    );
    final key = _fileKey(f);
    try {
      return crypto.open(key, data, 'thumb|${f.id}');
    } finally {
      key.dispose();
    }
  }

  Future<Uint8List> download(VaultEntry f) async {
    final key = _fileKey(f);
    final output = Uint8List(f.size);
    try {
      for (var i = 0; i < partsFor(f.size); i++) {
        final start = i * blockSize;
        final length = math.min(blockSize, f.size - start);
        final box = await api.call(
          'GET',
          '/v1/files/${f.id}/blocks/$i',
          limit: length + 40,
        );
        if (box.length != length + 40) {
          throw const VaultError('Размер скачанного блока не совпал.');
        }
        final plain = crypto.open(key, box, 'block|${f.id}|$i');
        try {
          output.setAll(start, plain);
        } finally {
          wipe(plain);
        }
      }
      return output;
    } catch (_) {
      wipe(output);
      rethrow;
    } finally {
      key.dispose();
    }
  }

  Future<void> remove(VaultEntry entry) async {
    await api.call('DELETE', '/v1/files/${entry.id}');
  }

  Future<Directory> _queueDir() async {
    final support = await getApplicationSupportDirectory();
    final hash = crypto.sodium.crypto.genericHash(
      message: utf('vault-v1|queue|${api.base}|$login'),
      outLen: 16,
      key: root,
    );
    final tag = hash.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return Directory('${support.path}/vault-queue/$tag');
  }

  /// Готовит объект к отправке: шифрует и кладёт в очередь.
  Future<String> stage(
    String name,
    Uint8List data, {
    required bool photo,
    required Uint8List? thumb,
    String? parent,
  }) async {
    if (name.isEmpty ||
        utf8.encode(name).length > 255 ||
        data.length > maxFileSize ||
        (thumb != null && (thumb.isEmpty || thumb.length > maxThumbSize))) {
      throw const VaultError('Недопустимый размер файла, имени или миниатюры.');
    }

    final queue = await _queueDir();
    await queue.create(recursive: true);
    final id = _uuid(crypto.sodium);
    final temp = await Directory('${queue.path}/$id.tmp').create();

    try {
      final key = crypto.randomKey();
      try {
        final wrapping = crypto.derive(root, 'file-wrap');
        late final Uint8List wrapped;
        try {
          final raw = key.extractBytes();
          try {
            wrapped = crypto.seal(wrapping, raw, 'file-key|$id');
          } finally {
            wipe(raw);
          }
        } finally {
          wrapping.dispose();
        }

        final n = partsFor(data.length);
        final meta = utf(
          jsonEncode({
            'v': 2,
            'kind': 'file',
            'name': name,
            'parent': parent,
            'size': data.length,
            'n': n,
            'photo': photo,
            'thumb': thumb != null,
            'key': base64Encode(wrapped),
          }),
        );
        final catalogKey = crypto.derive(root, 'catalog');
        late final String encryptedMeta;
        try {
          encryptedMeta = base64Encode(
            crypto.seal(catalogKey, meta, 'meta|$id'),
          );
        } finally {
          wipe(meta);
          catalogKey.dispose();
        }

        for (var i = 0; i < n; i++) {
          final start = i * blockSize;
          final end = math.min(start + blockSize, data.length);
          final box = crypto.seal(
            key,
            Uint8List.sublistView(data, start, end),
            'block|$id|$i',
          );
          await File('${temp.path}/$i.bin').writeAsBytes(box, flush: true);
        }

        final spec = {
          'size': data.length,
          'n': n,
          'meta': encryptedMeta,
          'thumb': thumb == null
              ? ''
              : base64Encode(crypto.seal(key, thumb, 'thumb|$id')),
        };
        await File('${temp.path}/manifest.json')
            .writeAsString(jsonEncode(spec), flush: true);
      } finally {
        key.dispose();
      }

      // В очередь попадает только полностью записанный объект.
      await temp.rename('${queue.path}/$id');
      return id;
    } catch (_) {
      if (await temp.exists()) await temp.delete(recursive: true);
      rethrow;
    }
  }

  /// Папка — это объект нулевого размера с зашифрованным именем.
  Future<String> stageFolder(String name, String? parent) async {
    if (name.isEmpty || utf8.encode(name).length > 255) {
      throw const VaultError('Недопустимое имя папки.');
    }
    final queue = await _queueDir();
    await queue.create(recursive: true);
    final id = _uuid(crypto.sodium);
    final temp = await Directory('${queue.path}/$id.tmp').create();
    try {
      final meta = utf(
        jsonEncode({'v': 2, 'kind': 'folder', 'name': name, 'parent': parent}),
      );
      final catalogKey = crypto.derive(root, 'catalog');
      late final String encryptedMeta;
      try {
        encryptedMeta = base64Encode(crypto.seal(catalogKey, meta, 'meta|$id'));
      } finally {
        wipe(meta);
        catalogKey.dispose();
      }
      await File('${temp.path}/manifest.json').writeAsString(
        jsonEncode({'size': 0, 'n': 0, 'meta': encryptedMeta, 'thumb': ''}),
        flush: true,
      );
      await temp.rename('${queue.path}/$id');
      return id;
    } catch (_) {
      if (await temp.exists()) await temp.delete(recursive: true);
      rethrow;
    }
  }

  Future<void> _push(Directory item, String id) async {
    final spec = readMap(
      await File('${item.path}/manifest.json').readAsBytes(),
    );
    final path = '/v1/files/$id';
    final state = await api.callJson('PUT', path, json: spec);
    final n = spec['n'] as int;
    final next = state['next'];
    final ready = state['ready'];

    if (next is! int ||
        next < 0 ||
        next > n ||
        ready is! bool ||
        (ready && next != n)) {
      throw const VaultError('Сервер вернул неверное состояние загрузки.');
    }

    if (!ready) {
      for (var i = next; i < n; i++) {
        final bytes = await File('${item.path}/$i.bin').readAsBytes();
        await api.call('PUT', '$path/blocks/$i', binary: bytes);
      }
      final result = await api.callJson('POST', '$path/finish');
      if (result['ready'] != true) {
        throw const VaultError('Сервер не подтвердил загрузку файла.');
      }
    }
  }

  /// Создаёт папку прямо сейчас и возвращает её идентификатор.
  Future<String> createFolder(String name, String? parent) async {
    final id = await stageFolder(name, parent);
    final item = Directory('${(await _queueDir()).path}/$id');
    await _push(item, id);
    if (await item.exists()) await item.delete(recursive: true);
    return id;
  }

  Future<void> resumeUploads() async {
    final queue = await _queueDir();
    if (!await queue.exists()) return;

    await for (final item in queue.list(followLinks: false)) {
      if (item is! Directory) continue;
      final id = item.uri.pathSegments.where((s) => s.isNotEmpty).last;
      if (!_idPattern.hasMatch(id)) continue;
      await _push(item, id);
      await item.delete(recursive: true);
    }
  }
}
