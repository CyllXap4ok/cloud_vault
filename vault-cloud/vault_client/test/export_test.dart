import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sodium/sodium_sumo.dart';
import 'package:vault_client/export.dart';
import 'package:vault_client/vault.dart';

/// Каталог подменён, расшифровка не нужна: содержимое зависит от имени.
class _StubVault extends Vault {
  _StubVault(super.crypto, super.api, super.root, super.login);

  @override
  Future<Uint8List> download(VaultEntry entry) async =>
      Uint8List.fromList(utf8.encode('содержимое:${entry.name}'));
}

VaultEntry _entry(
  String id,
  String name, {
  String? parent,
  bool folder = false,
}) => VaultEntry(
  id: id,
  name: name,
  parent: parent,
  folder: folder,
  size: folder ? 0 : 12,
  photo: false,
  hasThumb: false,
  wrappedKey: null,
  updatedAt: DateTime(2026, 11, 29, 12, 30),
);

void main() {
  late Vault vault;
  late Directory dir;
  final folder = _entry(
    'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
    'Папка',
    folder: true,
  );
  final nested = _entry(
    'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb',
    'Подпапка',
    parent: folder.id,
    folder: true,
  );
  final nestedFile = _entry(
    'cccccccc-cccc-4ccc-8ccc-cccccccccccc',
    'вложенный.txt',
    parent: folder.id,
  );
  final deepFile = _entry(
    'dddddddd-dddd-4ddd-8ddd-dddddddddddd',
    'файл.txt',
    parent: nested.id,
  );
  final topFile = _entry('eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee', 'корень.txt');
  final entries = [folder, nested, nestedFile, deepFile, topFile];

  setUpAll(() async {
    final crypto = VaultCrypto(await SodiumSumoInit.init());
    vault = _StubVault(
      crypto,
      Api('http://127.0.0.1:8080'),
      crypto.randomKey(),
      'user',
    );
  });

  setUp(() {
    dir = Directory.systemTemp.createTempSync('vault-zip-test');
  });

  tearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  Archive decode(File file) => ZipDecoder().decodeBytes(file.readAsBytesSync());

  test('папка скачивается архивом со всей структурой', () async {
    final file = await buildVaultZip(
      vault: vault,
      all: entries,
      selection: [folder],
      directory: dir,
    );
    final archive = decode(file);

    expect(archive.findFile('Папка/')!.isDirectory, isTrue);
    expect(archive.findFile('Папка/Подпапка/')!.isDirectory, isTrue);
    expect(
      utf8.decode(archive.findFile('Папка/вложенный.txt')!.readBytes()!),
      'содержимое:вложенный.txt',
    );
    expect(
      utf8.decode(archive.findFile('Папка/Подпапка/файл.txt')!.readBytes()!),
      'содержимое:файл.txt',
    );
    expect(archive.findFile('корень.txt'), isNull);
  });

  test('несколько выбранных файлов и папок попадают в один архив', () async {
    final file = await buildVaultZip(
      vault: vault,
      all: entries,
      selection: [topFile, folder],
      directory: dir,
    );
    final archive = decode(file);

    expect(archive.findFile('корень.txt'), isNotNull);
    expect(archive.findFile('Папка/Подпапка/файл.txt'), isNotNull);
  });

  test('файл внутри выбранной папки не дублируется', () async {
    final file = await buildVaultZip(
      vault: vault,
      all: entries,
      selection: [folder, nestedFile],
      directory: dir,
    );
    final names = decode(file).files.map((f) => f.name).toList();

    expect(names.where((name) => name.endsWith('вложенный.txt')), hasLength(1));
    expect(names, isNot(contains('вложенный.txt')));
  });

  test('одноимённые файлы в архиве не перетирают друг друга', () async {
    final first = _entry('11111111-1111-4111-8111-111111111111', 'фото.png');
    final second = _entry('22222222-2222-4222-8222-222222222222', 'фото.png');
    final file = await buildVaultZip(
      vault: vault,
      all: [first, second],
      selection: [first, second],
      directory: dir,
    );
    final names = decode(file).files.map((f) => f.name).toList();

    expect(names, containsAll(['фото.png', 'фото (2).png']));
  });

  test('запрещённые в имени символы заменяются', () async {
    final weird = _entry(
      '33333333-3333-4333-8333-333333333333',
      'отчёт: 1/2?.txt',
    );
    final file = await buildVaultZip(
      vault: vault,
      all: [weird],
      selection: [weird],
      directory: dir,
    );

    expect(decode(file).findFile('отчёт_ 1_2_.txt'), isNotNull);
  });

  test('удаление идёт от содержимого папок к самим папкам', () {
    final order = deleteOrder([folder], entries);
    final ids = order.map((entry) => entry.name).toList();

    expect(ids.last, 'Папка');
    expect(ids.indexOf('вложенный.txt'), lessThan(ids.indexOf('Папка')));
    expect(ids.indexOf('файл.txt'), lessThan(ids.indexOf('Подпапка')));
    expect(ids.indexOf('Подпапка'), lessThan(ids.indexOf('Папка')));
    // Невыбранный сосед не должен попасть под удаление.
    expect(ids, isNot(contains('корень.txt')));
  });

  test('выбранный файл внутри выбранной папки удаляется один раз', () {
    final order = deleteOrder([folder, nestedFile], entries);
    final ids = order.map((entry) => entry.id).toList();

    expect(ids, hasLength(4));
    expect(ids.where((id) => id == nestedFile.id), hasLength(1));
  });

  test('пустой выбор — понятная ошибка', () async {
    await expectLater(
      buildVaultZip(vault: vault, all: entries, selection: [], directory: dir),
      throwsA(isA<VaultError>()),
    );
  });
}
