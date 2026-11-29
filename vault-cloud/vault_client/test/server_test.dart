import 'package:flutter_test/flutter_test.dart';
import 'package:vault_client/config.dart';
import 'package:vault_client/server.dart';
import 'package:vault_client/vault.dart';

void main() {
  group('адрес сервера приводится к одному виду', () {
    test('Tailscale-имя без схемы становится https', () {
      expect(
        normalizeServer('my-pc.tail1234.ts.net'),
        'https://my-pc.tail1234.ts.net',
      );
      expect(
        normalizeServer('  my-pc.tail1234.ts.net/  '),
        'https://my-pc.tail1234.ts.net',
      );
      expect(
        normalizeServer('https://my-pc.tail1234.ts.net'),
        'https://my-pc.tail1234.ts.net',
      );
    });

    test('локальный IP получает http и порт 8080', () {
      expect(normalizeServer('192.168.0.194'), 'http://192.168.0.194:8080');
      expect(
        normalizeServer('192.168.0.194:8080'),
        'http://192.168.0.194:8080',
      );
      expect(
        normalizeServer('192.168.0.194:9000'),
        'http://192.168.0.194:9000',
      );
      expect(normalizeServer('127.0.0.1'), 'http://127.0.0.1:8080');
      expect(normalizeServer('10.0.2.2'), 'http://10.0.2.2:8080');
    });

    test('явные схема и порт сохраняются', () {
      expect(
        normalizeServer('https://my-pc.ts.net:8443'),
        'https://my-pc.ts.net:8443',
      );
      expect(
        normalizeServer('http://192.168.0.5:8081/'),
        'http://192.168.0.5:8081',
      );
    });

    test('внешний адрес без схемы — https с обычным портом', () {
      expect(normalizeServer('vault.example.com'), 'https://vault.example.com');
      expect(
        normalizeServer('vault.example.com:8443'),
        'https://vault.example.com:8443',
      );
    });

    test('вшитый адрес уже нормализован', () {
      expect(normalizeServer(defaultServer), defaultServer);
    });
  });

  group('неверный адрес — понятная ошибка', () {
    void expectError(String input, String part) {
      expect(
        () => normalizeServer(input),
        throwsA(
          isA<VaultError>().having(
            (error) => error.message,
            'message',
            contains(part),
          ),
        ),
      );
    }

    test('пустой ввод', () => expectError('   ', 'Введи адрес'));

    test(
      'чужая схема',
      () => expectError('ftp://my-pc.ts.net', 'http:// или https://'),
    );

    test('HTTP без шифрования для внешнего адреса', () {
      expectError('http://vault.example.com', 'HTTPS');
    });

    test('путь в адресе', () {
      expectError('https://my-pc.ts.net/vault', 'без пути');
    });

    test('лишние параметры', () {
      expectError('https://my-pc.ts.net?token=1', 'параметров');
    });
  });
}
