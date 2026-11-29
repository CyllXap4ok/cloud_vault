import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sodium/sodium_sumo.dart';
import 'package:vault_client/auth.dart';
import 'package:vault_client/store.dart';
import 'package:vault_client/vault.dart';
import 'package:vault_client/vault_view.dart';

// 1x1 PNG для проверки миниатюры.
const _png =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==';

/// Подменяет каталог и удаление: сетка рисуется настоящая.
class _FakeVault extends Vault {
  _FakeVault(super.crypto, super.api, super.root, super.login, this.entries);

  final List<VaultEntry> entries;
  final removals = <String>[];

  @override
  Future<List<VaultEntry>> catalog() async => List.of(entries);

  @override
  Future<Uint8List> thumbnail(VaultEntry entry) async => base64Decode(_png);

  @override
  Future<void> remove(VaultEntry entry) async {
    removals.add(entry.id);
    entries.removeWhere((item) => item.id == entry.id);
  }
}

final _now = DateTime.now();

final _folder = VaultEntry(
  id: 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee',
  name: 'Документы',
  parent: null,
  folder: true,
  size: 0,
  photo: false,
  hasThumb: false,
  wrappedKey: null,
  updatedAt: _now,
);

final _longFile = VaultEntry(
  id: 'bbbbbbbb-cccc-4ddd-8eee-ffffffffffff',
  name: 'Длинное название файла, которое должно обрезаться в две строки',
  parent: null,
  folder: false,
  size: 123456,
  photo: false,
  hasThumb: false,
  wrappedKey: null,
  updatedAt: _now,
);

final _photo = VaultEntry(
  id: 'cccccccc-dddd-4eee-8fff-000000000000',
  name: 'снимок.png',
  parent: null,
  folder: false,
  size: 68,
  photo: true,
  hasThumb: true,
  wrappedKey: null,
  updatedAt: _now,
);

Future<({Widget page, _FakeVault vault})> _page() async {
  final crypto = VaultCrypto(await SodiumSumoInit.init());
  final api = Api('http://127.0.0.1:8080');
  final vault = _FakeVault(crypto, api, crypto.randomKey(), 'user', [
    _folder,
    _longFile,
    _photo,
  ]);
  final session = SignedIn(
    api: api,
    vault: vault,
    login: 'user',
    email: 'user@example.com',
    verified: true,
  );
  return (
    page: MaterialApp(
      home: VaultPage(
        auth: AuthService(crypto, SessionStore()),
        session: session,
        onSignOut: () async {},
      ),
    ),
    vault: vault,
  );
}

void main() {
  testWidgets('файлы и папки показываются сеткой', (tester) async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await tester.pumpWidget((await _page()).page);
    await tester.pumpAndSettle();

    expect(find.byType(GridView), findsOneWidget);
    expect(find.text('Документы'), findsOneWidget);
    expect(find.text(_longFile.name), findsOneWidget);
    // Миниатюра фотографии отрисовалась.
    expect(find.byType(Image), findsOneWidget);
  });

  testWidgets('выбор файлов и папок, «Выбрать все» и отмена', (tester) async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await tester.pumpWidget((await _page()).page);
    await tester.pumpAndSettle();

    expect(find.byType(Checkbox), findsNothing);

    // Вход в режим выбора кнопкой в шапке.
    await tester.tap(find.byIcon(Icons.checklist));
    await tester.pumpAndSettle();

    // Отметки появились у всех карточек, ничего не выбрано.
    expect(find.byType(Checkbox), findsNWidgets(3));
    expect(find.text('Выбрано: 0'), findsOneWidget);

    await tester.tap(find.byIcon(Icons.close));
    await tester.pumpAndSettle();
    expect(find.byType(Checkbox), findsNothing);

    // Долгое нажатие на карточку тоже включает выбор.
    await tester.longPress(find.text('снимок.png'));
    await tester.pumpAndSettle();
    expect(find.text('Выбрано: 1'), findsOneWidget);
    expect(find.byType(Checkbox), findsNWidgets(3));

    await tester.tap(find.byIcon(Icons.select_all));
    await tester.pumpAndSettle();
    expect(find.text('Выбрано: 3'), findsOneWidget);
    final boxes = tester.widgetList<Checkbox>(find.byType(Checkbox));
    expect(boxes.every((box) => box.value == true), isTrue);
    expect(find.text('Скачать (3)'), findsOneWidget);

    // Повторное нажатие снимает выбор со всех видимых.
    await tester.tap(find.byIcon(Icons.deselect));
    await tester.pumpAndSettle();
    expect(find.text('Выбрано: 0'), findsOneWidget);

    // Галочка на карточке переключает один элемент (и не срабатывает дважды).
    await tester.tap(
      find.descendant(
        of: find.widgetWithText(Card, 'Документы'),
        matching: find.byType(Checkbox),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Выбрано: 1'), findsOneWidget);

    // Тап по карточке в режиме выбора отмечает её, а не открывает папку.
    await tester.tap(find.text('Документы'));
    await tester.pumpAndSettle();
    expect(find.text('Выбрано: 0'), findsOneWidget);
    expect(find.text('Мои файлы'), findsOneWidget);

    await tester.tap(find.text('Документы'));
    await tester.pumpAndSettle();
    expect(find.text('Выбрано: 1'), findsOneWidget);

    await tester.tap(find.byIcon(Icons.close));
    await tester.pumpAndSettle();
    expect(find.byType(Checkbox), findsNothing);
    expect(find.text('Добавить'), findsOneWidget);
  });

  testWidgets('выбранное удаляется сразу, после подтверждения', (tester) async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final page = await _page();
    await tester.pumpWidget(page.page);
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.checklist));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.select_all));
    await tester.pumpAndSettle();
    expect(find.text('Выбрано: 3'), findsOneWidget);

    // Отказ ничего не удаляет.
    await tester.tap(find.byIcon(Icons.delete_outline));
    await tester.pumpAndSettle();
    expect(find.text('Удалить выбранное?'), findsOneWidget);
    await tester.tap(find.text('Отмена'));
    await tester.pumpAndSettle();
    expect(page.vault.removals, isEmpty);
    expect(find.text('Выбрано: 3'), findsOneWidget);

    await tester.tap(find.byIcon(Icons.delete_outline));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Удалить'));
    await tester.pumpAndSettle();

    expect(page.vault.removals, hasLength(3));
    expect(find.text('Удалено объектов: 3.'), findsOneWidget);
    expect(find.byType(Checkbox), findsNothing);
    expect(find.text('снимок.png'), findsNothing);
    expect(find.text('Документы'), findsNothing);
  });
}
