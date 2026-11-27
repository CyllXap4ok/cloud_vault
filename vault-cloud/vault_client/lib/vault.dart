import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sodium/sodium_sumo.dart';

const blockSize = 1024 * 1024;
const maxFileSize = 32 * blockSize;
const maxThumbSize = 128 * 1024 - 40;

typedef JsonMap = Map<String, dynamic>;

class VaultError implements Exception {
  const VaultError(this.message);
  final String message;

  @override
  String toString() => message;
}

Uint8List utf(String value) => Uint8List.fromList(utf8.encode(value));
Uint8List decodeRecovery(String value) =>
    base64Url.decode(base64Url.normalize(value.trim().substring(3)));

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

  static Uri _validated(String address) {
    final uri = Uri.tryParse(address.trim());
    if (uri == null ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        (uri.path.isNotEmpty && uri.path != '/')) {
      throw const VaultError(
        'Укажи адрес сервера без пути, например HTTPS-адрес.',
      );
    }

    final localDebug =
        kDebugMode &&
        uri.scheme == 'http' &&
        (uri.host == '127.0.0.1' ||
            (Platform.isAndroid && uri.host == '10.0.2.2'));

    if (uri.scheme != 'https' && !localDebug) {
      throw const VaultError('Для этого адреса нужен HTTPS.');
    }
    return uri.replace(path: '');
  }

  Future<Uint8List> request(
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
          throw VaultError(switch (status) {
            401 =>
              session == null
                  ? 'Проверь логин и пароль аккаунта.'
                  : 'Сессия закончилась. Выйди и войди снова.',
            403 => 'Сервер не разрешил действие. Для регистрации проверь ALLOW_SIGNUP.',
            409 => 'Конфликт: логин занят или состояние загрузки изменилось.',
            413 => 'Превышен допустимый размер или квота сервера.',
            429 => 'Слишком много попыток входа. Подожди немного и повтори.',
            _ => 'Сервер вернул HTTP $status.',
          });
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
      throw const VaultError('Нет связи с сервером. Проверь его адрес и сеть.');
    } finally {
      client.close(force: true);
    }
  }
}

// Argon2id работает в отдельном изоляте, чтобы не задерживать интерфейс.
Future<Uint8List> _phraseBytes(String phrase, Uint8List salt) =>
    Isolate.run(() async {
      final sodium = await SodiumSumoInit.init();
      final passwordBytes = Uint8List.fromList(utf8.encode(phrase));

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

  SecureKey derive(SecureKey root, String label) => importKey(
    sodium.crypto.genericHash(
      message: utf('vault-v1|$label'),
      outLen: 32,
      key: root,
    ),
  );

  Future<JsonMap> createBox(
    SecureKey root,
    String login,
    String phrase,
    String recovery,
  ) async {
    final salt = sodium.randombytes.buf(16);
    final p = importKey(await _phraseBytes(phrase, salt));
    try {
      final r = importKey(decodeRecovery(recovery));
      try {
        final raw = root.extractBytes();
        try {
          return {
            'salt': base64Encode(salt),
            'p': base64Encode(seal(p, raw, 'phrase|$login')),
            'r': base64Encode(seal(r, raw, 'recovery|$login')),
          };
        } finally {
          wipe(raw);
        }
      } finally {
        r.dispose();
      }
    } finally {
      p.dispose();
    }
  }

  Future<SecureKey> unlock(JsonMap box, String login, String secret) async {
    final recovery = secret.trim().startsWith('V1-');
    final salt = base64Decode(box['salt'] as String);
    if (salt.length != 16) throw const VaultError('Повреждена копия ключа.');

    final key = recovery
        ? importKey(decodeRecovery(secret))
        : importKey(await _phraseBytes(secret, salt));
    try {
      final part = recovery ? 'r' : 'p';
      final label = recovery ? 'recovery' : 'phrase';
      return importKey(
        open(key, base64Decode(box[part] as String), '$label|$login'),
      );
    } finally {
      key.dispose();
    }
  }

  String newRecoveryCode() {
    final bytes = sodium.randombytes.buf(32);
    try {
      return 'V1-${base64UrlEncode(bytes).replaceAll('=', '')}';
    } finally {
      wipe(bytes);
    }
  }
}

class VaultFile {
  const VaultFile({
    required this.id,
    required this.name,
    required this.size,
    required this.photo,
    required this.hasThumb,
    required this.wrappedKey,
  });

  final String id;
  final String name;
  final int size;
  final bool photo;
  final bool hasThumb;
  final Uint8List wrappedKey;
}

class Vault {
  Vault(this.crypto, this.api, this.root, this.login);

  final VaultCrypto crypto;
  final Api api;
  final SecureKey root;
  final String login;

  VaultFile _readMeta(String id, String encoded) {
    if (!_idPattern.hasMatch(id) || encoded.length > 4096) {
      throw const VaultError('Получена запись неподдерживаемого формата.');
    }
    final key = crypto.derive(root, 'catalog');
    try {
      final bytes = crypto.open(key, base64Decode(encoded), 'meta|$id');
      final meta = readMap(bytes);
      final size = meta['size'] as int;
      if (meta['v'] != 1 ||
          size < 0 ||
          size > maxFileSize ||
          meta['n'] != partsFor(size)) {
        throw const VaultError('Неверный размер или формат файла.');
      }
      final wrapped = base64Decode(meta['key'] as String);
      if (wrapped.length != 72) {
        throw const VaultError('Повреждён ключ файла.');
      }
      return VaultFile(
        id: id,
        name: meta['name'] as String,
        size: size,
        photo: meta['photo'] as bool,
        hasThumb: meta['thumb'] as bool,
        wrappedKey: wrapped,
      );
    } finally {
      key.dispose();
    }
  }

  SecureKey _fileKey(VaultFile f) {
    final wrapping = crypto.derive(root, 'file-wrap');
    try {
      return crypto.importKey(
        crypto.open(wrapping, f.wrappedKey, 'file-key|${f.id}'),
      );
    } finally {
      wrapping.dispose();
    }
  }

  Future<List<VaultFile>> catalog() async {
    final raw = await api.request('GET', '/v1/files');
    return (jsonDecode(utf8.decode(raw)) as List)
        .map((row) => _readMeta(row['id'] as String, row['meta'] as String))
        .toList(growable: false);
  }

  Future<Uint8List> thumbnail(VaultFile f) async {
    final data = await api.request(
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

  Future<Uint8List> download(VaultFile f) async {
    final key = _fileKey(f);
    final output = Uint8List(f.size);
    try {
      for (var i = 0; i < partsFor(f.size); i++) {
        final start = i * blockSize;
        final length = math.min(blockSize, f.size - start);
        final box = await api.request(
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

  Future<void> stage(
    String name,
    Uint8List data, {
    required bool photo,
    required Uint8List? thumb,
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
      final key = crypto.importKey(crypto.sodium.randombytes.buf(32));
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
            'v': 1,
            'name': name,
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
    } catch (_) {
      if (await temp.exists()) await temp.delete(recursive: true);
      rethrow;
    }
  }

  Future<void> resumeUploads() async {
    final queue = await _queueDir();
    if (!await queue.exists()) return;

    await for (final item in queue.list(followLinks: false)) {
      if (item is! Directory) continue;
      final id = item.uri.pathSegments.where((s) => s.isNotEmpty).last;
      if (!_idPattern.hasMatch(id)) continue;

      final spec = readMap(
        await File('${item.path}/manifest.json').readAsBytes(),
      );
      final path = '/v1/files/$id';
      final state = readMap(await api.request('PUT', path, json: spec));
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
          await api.request('PUT', '$path/blocks/$i', binary: bytes);
        }
        final result = readMap(await api.request('POST', '$path/finish'));
        if (result['ready'] != true) {
          throw const VaultError('Сервер не подтвердил загрузку файла.');
        }
      }

      await item.delete(recursive: true);
    }
  }
}
