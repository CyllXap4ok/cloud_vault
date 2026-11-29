import 'package:flutter_test/flutter_test.dart';
import 'package:sodium/sodium_sumo.dart';
import 'package:vault_client/vault.dart';

void main() {
  late VaultCrypto crypto;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    crypto = VaultCrypto(await SodiumSumoInit.init());
  });

  test('ключ хранилища открывается паролем и ключом восстановления', () async {
    final root = crypto.randomKey();
    final recoveryKey = crypto.newRecoveryKey();
    expect(recoveryKey.startsWith('SV1-'), isTrue);
    final recovery = crypto.importRecoveryKey(recoveryKey);

    final box = await crypto.createEnvelope(
      root,
      'pavel',
      'правильный-пароль-1',
      recovery,
    );
    expect((box['salt'] as String).length, 24);
    expect((box['p'] as String).length, 96);
    expect((box['r'] as String).length, 96);
    expect((box['v'] as String).length, 44);

    final viaPassword = await crypto.unlockWithPassword(
      box,
      'pavel',
      'правильный-пароль-1',
    );
    expect(viaPassword.extractBytes(), root.extractBytes());

    final viaRecovery = crypto.unlockWithRecovery(box, 'pavel', recovery);
    expect(viaRecovery.extractBytes(), root.extractBytes());

    // Доказательство детерминировано: по нему сервер проверяет ключ,
    // но не может вывести ни ключ, ни пароль.
    expect(crypto.recoveryProof(recovery), box['v']);

    await expectLater(
      crypto.unlockWithPassword(box, 'pavel', 'чужой-пароль-123'),
      throwsA(isA<VaultError>()),
    );
    await expectLater(
      crypto.unlockWithPassword(box, 'другой', 'правильный-пароль-1'),
      throwsA(isA<VaultError>()),
    );

    final stranger = crypto.importRecoveryKey(crypto.newRecoveryKey());
    expect(
      () => crypto.unlockWithRecovery(box, 'pavel', stranger),
      throwsA(isA<VaultError>()),
    );
    expect(
      () => crypto.importRecoveryKey('SV1-не-ключ'),
      throwsA(isA<VaultError>()),
    );
  });

  test('шифрование привязано к метке', () {
    final key = crypto.randomKey();
    final box = crypto.seal(key, utf('секрет'), 'meta|id');
    expect(crypto.open(key, box, 'meta|id'), utf('секрет'));
    expect(
      () => crypto.open(key, box, 'meta|other'),
      throwsA(isA<VaultError>()),
    );
  });
}
