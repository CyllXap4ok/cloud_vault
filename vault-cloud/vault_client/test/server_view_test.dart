import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault_client/config.dart';
import 'package:vault_client/server_view.dart';
import 'package:vault_client/vault.dart';

void main() {
  Future<String?> pumpPage(
    WidgetTester tester, {
    required Future<void> Function(String) check,
    String? address,
    void Function(String)? saved,
  }) async {
    String? result;
    await tester.pumpWidget(
      MaterialApp(
        home: ServerPage(
          address: address ?? defaultServer,
          check: check,
          save: (_) async {},
          onCancel: () {},
          onSaved: (value) {
            result = value;
            saved?.call(value);
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    return result;
  }

  testWidgets('верный адрес проверяется и сохраняется', (tester) async {
    final checked = <String>[];
    String? saved;
    await pumpPage(
      tester,
      check: (address) async => checked.add(address),
      saved: (value) => saved = value,
    );

    await tester.enterText(find.byType(TextField), 'my-pc.tail1234.ts.net');
    await tester.tap(find.text('Подключиться'));
    await tester.pumpAndSettle();

    expect(checked, ['https://my-pc.tail1234.ts.net']);
    expect(saved, 'https://my-pc.tail1234.ts.net');
  });

  testWidgets('неверный адрес не сохраняется и объясняет причину', (
    tester,
  ) async {
    final checked = <String>[];
    await pumpPage(tester, check: (address) async => checked.add(address));

    await tester.enterText(find.byType(TextField), 'http://vault.example.com');
    await tester.tap(find.text('Подключиться'));
    await tester.pumpAndSettle();

    expect(checked, isEmpty);
    expect(find.textContaining('HTTPS'), findsWidgets);
  });

  testWidgets('недоступный сервер показывает ошибку', (tester) async {
    await pumpPage(
      tester,
      check: (_) async => throw const VaultError('Нет связи с сервером.'),
    );

    await tester.enterText(find.byType(TextField), '192.168.0.194');
    await tester.tap(find.text('Подключиться'));
    await tester.pumpAndSettle();

    expect(find.text('Нет связи с сервером.'), findsOneWidget);
  });

  testWidgets('поле заполнено текущим адресом', (tester) async {
    await pumpPage(
      tester,
      address: 'https://my-pc.tail1234.ts.net',
      check: (_) async {},
    );

    final field = tester.widget<TextField>(find.byType(TextField));
    expect(field.controller?.text, 'https://my-pc.tail1234.ts.net');
  });
}
