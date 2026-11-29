import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:sodium/sodium_sumo.dart';
import 'package:vault_client/auth.dart';
import 'package:vault_client/store.dart';
import 'package:vault_client/vault.dart';

/// Интеграционный тест: работает против запущенного сервера (docker compose up).
/// Создаёт одноразовый аккаунт; без сервера тест пропускается.
const server = 'http://127.0.0.1:8080';

String hex(int value, int width) =>
    value.toRadixString(16).padLeft(width, '0').substring(0, width);

Map<String, dynamic> boxOf(dynamic raw) =>
    Map<String, dynamic>.from(raw as Map);

void main() {
  test('живой сервер: регистрация, папка, файл, восстановление', () async {
    try {
      await Api(server).sendJson('GET', '/health');
    } on VaultError {
      // ignore: avoid_print
      print('Сервер $server недоступен — тест пропущен.');
      return;
    }
    // Без TestWidgetsFlutterBinding: он подменяет HttpClient и ломает сеть.
    final sodium = await SodiumSumoInit.init();
    final crypto = VaultCrypto(sodium);
    final api = Api(server);

    // Выбранный адрес доходит до всех запросов AuthService.
    final info = await AuthService(
      crypto,
      SessionStore(),
      server: server,
    ).info();
    expect(info.signup, isTrue);
    final stamp = DateTime.now().millisecondsSinceEpoch;
    final login = 'live${stamp % 1000000}';
    const password = 'живой-пароль-123456';

    final root = crypto.randomKey();
    final recoveryKey = crypto.newRecoveryKey();
    final recovery = crypto.importRecoveryKey(recoveryKey);
    final box = await crypto.createEnvelope(root, login, password, recovery);

    final session = await api.sendJson(
      'POST',
      '/v1/auth/signup',
      json: {
        'login': login,
        'email': '$login@example.com',
        'password': password,
        'box': box,
      },
    );
    expect(session['has_password'], isTrue);
    expect(session['verified'], isFalse);
    expect(session['dev_code'], isNotNull);
    // Сервер не получает ни ключ, ни пароль в открытом виде.
    expect(boxOf(session['box']).containsKey('r'), isFalse);
    api.token = session['token'] as String;
    api.refreshToken = session['refresh'] as String;

    final vault = Vault(crypto, api, root, login);
    expect(await vault.catalog(), isEmpty);

    // Папка: объект нулевого размера с зашифрованным именем.
    final folderId = 'aaaaaaaa-bbbb-4ccc-8ddd-${hex(stamp, 12)}';
    final catalogKey = crypto.derive(root, 'catalog');
    final folderMeta = utf(
      jsonEncode({
        'v': 2,
        'kind': 'folder',
        'name': 'Документы',
        'parent': null,
      }),
    );
    final sealedFolder = base64Encode(
      crypto.seal(catalogKey, folderMeta, 'meta|$folderId'),
    );
    wipe(folderMeta);
    catalogKey.dispose();

    final start = await api.callJson(
      'PUT',
      '/v1/files/$folderId',
      json: {'size': 0, 'n': 0, 'meta': sealedFolder, 'thumb': ''},
    );
    expect(start['next'], 0);
    expect(start['ready'], isFalse);
    await api.callJson('POST', '/v1/files/$folderId/finish');

    // Файл из одного байта внутри папки.
    final fileId = 'bbbbbbbb-cccc-4ddd-8eee-${hex(stamp, 12)}';
    final fileKey = crypto.randomKey();
    final wrapping = crypto.derive(root, 'file-wrap');
    final wrapped = crypto.seal(
      wrapping,
      fileKey.extractBytes(),
      'file-key|$fileId',
    );
    expect(wrapped.length, 72);
    wrapping.dispose();

    final fileMeta = utf(
      jsonEncode({
        'v': 2,
        'kind': 'file',
        'name': 'заметка.txt',
        'parent': folderId,
        'size': 1,
        'n': 1,
        'photo': false,
        'thumb': false,
        'key': base64Encode(wrapped),
      }),
    );
    final catalogKey2 = crypto.derive(root, 'catalog');
    final sealedFile = base64Encode(
      crypto.seal(catalogKey2, fileMeta, 'meta|$fileId'),
    );
    wipe(fileMeta);
    catalogKey2.dispose();

    await api.callJson(
      'PUT',
      '/v1/files/$fileId',
      json: {'size': 1, 'n': 1, 'meta': sealedFile, 'thumb': ''},
    );
    final block = crypto.seal(fileKey, utf('7'), 'block|$fileId|0');
    expect(block.length, 41);
    await api.call('PUT', '/v1/files/$fileId/blocks/0', binary: block);
    await api.callJson('POST', '/v1/files/$fileId/finish');

    final entries = await vault.catalog();
    expect(entries.length, 2);

    final folder = entries.firstWhere((e) => e.id == folderId);
    expect(folder.folder, isTrue);
    expect(folder.name, 'Документы');
    expect(folder.parent, isNull);

    final file = entries.firstWhere((e) => e.id == fileId);
    expect(file.folder, isFalse);
    expect(file.name, 'заметка.txt');
    expect(file.parent, folderId);
    expect(file.size, 1);

    final downloaded = await vault.download(file);
    expect(utf8.decode(downloaded), '7');

    await vault.remove(file);
    await vault.remove(folder);
    expect(await vault.catalog(), isEmpty);

    // Восстановление по ключу: сервер проверяет только доказательство.
    final recoveryApi = Api(server);
    final recovered = await recoveryApi.sendJson(
      'POST',
      '/v1/auth/recover',
      json: {'login': login, 'proof': crypto.recoveryProof(recovery)},
    );
    expect(recovered['has_password'], isTrue);
    final recoveredBox = boxOf(recovered['box']);
    expect(recoveredBox['r'], isNotNull);
    final recoveredRoot = crypto.unlockWithRecovery(
      recoveredBox,
      login,
      recovery,
    );
    expect(recoveredRoot.extractBytes(), root.extractBytes());

    // Новый пароль и новый ключ восстановления поверх того же root.
    recoveryApi.token = recovered['token'] as String;
    const newPassword = 'новый-пароль-123456';
    final newKey = crypto.newRecoveryKey();
    final newRecovery = crypto.importRecoveryKey(newKey);
    final newBox = await crypto.createEnvelope(
      root,
      login,
      newPassword,
      newRecovery,
    );
    await recoveryApi.call(
      'PUT',
      '/v1/account/envelope',
      json: {'password': newPassword, 'box': newBox},
    );
    newRecovery.dispose();

    final relogin = await Api(server).sendJson(
      'POST',
      '/v1/auth/login',
      json: {'login': login, 'password': newPassword},
    );
    final reopened = await crypto.unlockWithPassword(
      boxOf(relogin['box']),
      login,
      newPassword,
    );
    expect(reopened.extractBytes(), root.extractBytes());

    // Старый пароль и чужой ключ восстановления больше не работают.
    try {
      await Api(server).sendJson(
        'POST',
        '/v1/auth/login',
        json: {'login': login, 'password': password},
      );
      fail('старый пароль должен быть отвергнут');
    } on VaultError catch (error) {
      expect(error.status, 401);
    }
    try {
      await Api(server).sendJson(
        'POST',
        '/v1/auth/recover',
        json: {'login': login, 'proof': crypto.recoveryProof(recovery)},
      );
      fail('старый ключ восстановления должен быть отвергнут');
    } on VaultError catch (error) {
      expect(error.status, 401);
    }
  }, timeout: const Timeout(Duration(minutes: 2)));
}
