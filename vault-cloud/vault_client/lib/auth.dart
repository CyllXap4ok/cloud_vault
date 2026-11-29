import 'dart:convert';

import 'package:sodium/sodium_sumo.dart';

import 'config.dart';
import 'store.dart';
import 'vault.dart';

class ServerInfo {
  const ServerInfo({
    required this.providers,
    required this.signup,
    required this.echoCodes,
    required this.mail,
  });

  final List<String> providers;
  final bool signup;
  final bool echoCodes;
  final bool mail;

  static ServerInfo fromMap(JsonMap map) => ServerInfo(
    providers: (map['providers'] as List? ?? const [])
        .map((p) => p.toString())
        .toList(growable: false),
    signup: map['signup'] == true,
    echoCodes: map['echo_codes'] == true,
    mail: map['mail'] == true,
  );
}

/// Открытое хранилище: сессия сервера и расшифрованный ключ.
class SignedIn {
  const SignedIn({
    required this.api,
    required this.vault,
    required this.login,
    required this.email,
    required this.verified,
    this.devCode,
  });

  final Api api;
  final Vault vault;
  final String login;
  final String? email;
  final bool verified;

  /// Код из письма при включённом AUTH_ECHO_CODES (только для отладки).
  final String? devCode;
}

/// Вход выполнен, но ключ хранилища ещё не разблокирован: нужен пароль
/// хранилища (или, для нового аккаунта через Google/Яндекс, придумать его).
class PendingVault {
  const PendingVault({
    required this.api,
    required this.login,
    required this.box,
    required this.hasPassword,
    required this.email,
    required this.verified,
  });

  final Api api;
  final String login;
  final JsonMap box;
  final bool hasPassword;
  final String? email;
  final bool verified;
}

/// Новое (или пересозданное) хранилище вместе с ключом восстановления,
/// который нужно показать пользователю ровно один раз.
class NewVault {
  const NewVault({required this.session, required this.recoveryKey});

  final SignedIn session;
  final String recoveryKey;
}

class OAuthStart {
  const OAuthStart({
    required this.url,
    required this.poll,
    required this.title,
  });

  final String url;
  final String poll;
  final String title;
}

class AuthService {
  AuthService(this.crypto, this.store, {String? server})
    : server = server ?? defaultServer;

  final VaultCrypto crypto;
  final SessionStore store;

  /// Адрес сервера: выбранный вручную или вшитый в сборку.
  final String server;

  Api client() => Api(server);

  Future<ServerInfo> info() async =>
      ServerInfo.fromMap(await client().sendJson('GET', '/v1/auth/providers'));

  Future<void> _persist(Api api, Vault vault, String login) async {
    final refresh = api.refreshToken;
    if (refresh == null) return;
    final raw = vault.root.extractBytes();
    try {
      await store.save(
        StoredSession(
          login: login,
          refresh: refresh,
          root: base64Encode(raw),
          savedAt: DateTime.now(),
        ),
      );
    } finally {
      wipe(raw);
    }
  }

  Future<SignedIn> _finish({
    required Api api,
    required SecureKey root,
    required String login,
    required String? email,
    required bool verified,
    String? devCode,
  }) async {
    final vault = Vault(crypto, api, root, login);
    api.reauthorize = () async {
      final refreshed = await api.sendJson(
        'POST',
        '/v1/auth/refresh',
        json: {'refresh': api.refreshToken},
      );
      api.token = refreshed['token'] as String?;
      api.refreshToken = refreshed['refresh'] as String?;
      await _persist(api, vault, login);
    };
    await _persist(api, vault, login);
    return SignedIn(
      api: api,
      vault: vault,
      login: login,
      email: email,
      verified: verified,
      devCode: devCode,
    );
  }

  /// Собирает конверт ключа и отправляет его на сервер.
  Future<JsonMap> _pushEnvelope({
    required Api api,
    required SecureKey root,
    required String login,
    required String password,
    required String recoveryKey,
  }) async {
    final recovery = crypto.importRecoveryKey(recoveryKey);
    try {
      final envelope = await crypto.createEnvelope(
        root,
        login,
        password,
        recovery,
      );
      await api.call(
        'PUT',
        '/v1/account/envelope',
        json: {'password': password, 'box': envelope},
      );
      return envelope;
    } finally {
      recovery.dispose();
    }
  }

  Future<NewVault> signUp({
    required String login,
    required String email,
    required String password,
  }) async {
    final api = client();
    final root = crypto.randomKey();
    var handed = false;
    try {
      final recoveryKey = crypto.newRecoveryKey();
      final recovery = crypto.importRecoveryKey(recoveryKey);
      late final JsonMap envelope;
      try {
        envelope = await crypto.createEnvelope(root, login, password, recovery);
      } finally {
        recovery.dispose();
      }
      final session = await api.sendJson(
        'POST',
        '/v1/auth/signup',
        json: {
          'login': login,
          'email': email,
          'password': password,
          'box': envelope,
        },
      );
      api.token = session['token'] as String?;
      api.refreshToken = session['refresh'] as String?;
      final signedIn = await _finish(
        api: api,
        root: root,
        login: session['login'] as String? ?? login,
        email: session['email'] as String? ?? email,
        verified: session['verified'] == true,
        devCode: session['dev_code'] as String?,
      );
      handed = true;
      return NewVault(session: signedIn, recoveryKey: recoveryKey);
    } finally {
      if (!handed) root.dispose();
    }
  }

  Future<SignedIn> signIn({
    required String login,
    required String password,
  }) async {
    final api = client();
    final session = await api.sendJson(
      'POST',
      '/v1/auth/login',
      json: {'login': login, 'password': password},
    );
    api.token = session['token'] as String?;
    api.refreshToken = session['refresh'] as String?;
    final account = session['login'] as String? ?? login;
    final box = Map<String, dynamic>.from(session['box'] as Map);
    if (session['has_password'] != true) {
      // Аккаунт заведён через Google/Яндекс, конверт ключа ещё не создан.
      throw const VaultError(
        'У аккаунта ещё нет пароля хранилища. Войди через Google или Яндекс '
        'и задай его.',
      );
    }
    final root = await crypto.unlockWithPassword(box, account, password);
    var handed = false;
    try {
      final signedIn = await _finish(
        api: api,
        root: root,
        login: account,
        email: session['email'] as String?,
        verified: session['verified'] == true,
      );
      handed = true;
      return signedIn;
    } finally {
      if (!handed) root.dispose();
    }
  }

  /// Восстановление доступа по ключу восстановления.
  ///
  /// Ключ никогда не отправляется на сервер: клиент присылает только
  /// одностороннее доказательство. После этого пароль и ключ восстановления
  /// заменяются новыми.
  Future<NewVault> recover({
    required String login,
    required String recoveryKey,
    required String newPassword,
  }) async {
    final recovery = crypto.importRecoveryKey(recoveryKey);
    var handed = false;
    try {
      final api = client();
      final session = await api.sendJson(
        'POST',
        '/v1/auth/recover',
        json: {
          'login': login.trim().toLowerCase(),
          'proof': crypto.recoveryProof(recovery),
        },
      );
      api.token = session['token'] as String?;
      api.refreshToken = session['refresh'] as String?;
      final account = session['login'] as String;
      final box = Map<String, dynamic>.from(session['box'] as Map);
      final root = crypto.unlockWithRecovery(box, account, recovery);
      final newKey = crypto.newRecoveryKey();
      try {
        await _pushEnvelope(
          api: api,
          root: root,
          login: account,
          password: newPassword,
          recoveryKey: newKey,
        );
        final signedIn = await _finish(
          api: api,
          root: root,
          login: account,
          email: session['email'] as String?,
          verified: session['verified'] == true,
        );
        handed = true;
        return NewVault(session: signedIn, recoveryKey: newKey);
      } finally {
        if (!handed) root.dispose();
      }
    } finally {
      recovery.dispose();
    }
  }

  /// Пароль хранилища для аккаунта, вошедшего через Google/Яндекс.
  Future<SignedIn> unlockPending(PendingVault pending, String password) async {
    final root = await crypto.unlockWithPassword(
      pending.box,
      pending.login,
      password,
    );
    var handed = false;
    try {
      final signedIn = await _finish(
        api: pending.api,
        root: root,
        login: pending.login,
        email: pending.email,
        verified: pending.verified,
      );
      handed = true;
      return signedIn;
    } finally {
      if (!handed) root.dispose();
    }
  }

  /// Первичная настройка хранилища (аккаунт создан через Google/Яндекс).
  Future<NewVault> createVault(PendingVault pending, String password) async {
    final root = crypto.randomKey();
    var handed = false;
    try {
      final recoveryKey = crypto.newRecoveryKey();
      await _pushEnvelope(
        api: pending.api,
        root: root,
        login: pending.login,
        password: password,
        recoveryKey: recoveryKey,
      );
      final signedIn = await _finish(
        api: pending.api,
        root: root,
        login: pending.login,
        email: pending.email,
        verified: pending.verified,
      );
      handed = true;
      return NewVault(session: signedIn, recoveryKey: recoveryKey);
    } finally {
      if (!handed) root.dispose();
    }
  }

  /// Смена пароля хранилища: ключ остаётся тем же, поэтому файлы не
  /// перешифровываются, а ключ восстановления выпускается заново.
  Future<String> changePassword(SignedIn session, String newPassword) async {
    final recoveryKey = crypto.newRecoveryKey();
    await _pushEnvelope(
      api: session.api,
      root: session.vault.root,
      login: session.login,
      password: newPassword,
      recoveryKey: recoveryKey,
    );
    return recoveryKey;
  }

  Future<SignedIn?> restore() async {
    final saved = await store.read();
    if (saved == null) return null;
    if (DateTime.now().difference(saved.savedAt) > passwordAgainAfter) {
      // Пришло время снова спросить пароль хранилища.
      return null;
    }
    final api = client()..refreshToken = saved.refresh;
    try {
      final session = await api.sendJson(
        'POST',
        '/v1/auth/refresh',
        json: {'refresh': saved.refresh},
      );
      api.token = session['token'] as String?;
      api.refreshToken = session['refresh'] as String?;
      if (session['login'] != saved.login) {
        await store.clear();
        return null;
      }
      final root = crypto.importKey(base64Decode(saved.root));
      try {
        return await _finish(
          api: api,
          root: root,
          login: saved.login,
          email: session['email'] as String?,
          verified: session['verified'] == true,
        );
      } catch (_) {
        root.dispose();
        rethrow;
      }
    } on VaultError catch (error) {
      if (error.status == 401 || error.status == 404) {
        await store.clear();
        return null;
      }
      rethrow;
    }
  }

  Future<void> signOut(SignedIn session) async {
    try {
      await session.api.call('DELETE', '/v1/session');
    } catch (_) {
      // Если сервер недоступен, сессия истечёт сама.
    } finally {
      session.api.token = null;
      session.api.refreshToken = null;
      await store.clear();
      session.vault.root.dispose();
    }
  }

  Future<String?> requestVerification(String email) async {
    final result = await client().sendJson(
      'POST',
      '/v1/auth/verify',
      json: {'email': email},
    );
    return result['dev_code'] as String?;
  }

  Future<void> confirmVerification(String email, String code) async {
    await client().sendJson(
      'POST',
      '/v1/auth/verify/confirm',
      json: {'email': email, 'code': code},
    );
  }

  Future<OAuthStart> startOAuth(String provider) async {
    final result = await client().sendJson('POST', '/v1/oauth/$provider/start');
    return OAuthStart(
      url: result['url'] as String,
      poll: result['poll'] as String,
      title: result['title'] as String? ?? provider,
    );
  }

  /// Возвращает аккаунт, когда пользователь завершил вход в браузере.
  Future<PendingVault?> pollOAuth(OAuthStart start) async {
    final api = client();
    final result = await api.sendJson(
      'POST',
      '/v1/oauth/poll',
      json: {'poll': start.poll},
    );
    if (result['status'] != 'ok') return null;
    api.token = result['token'] as String?;
    api.refreshToken = result['refresh'] as String?;
    return PendingVault(
      api: api,
      login: result['login'] as String,
      box: Map<String, dynamic>.from(result['box'] as Map),
      hasPassword: result['has_password'] == true,
      email: result['email'] as String?,
      verified: result['verified'] == true,
    );
  }
}
