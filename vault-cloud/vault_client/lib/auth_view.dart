import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import 'auth.dart';
import 'config.dart';
import 'vault.dart';

final _loginPattern = RegExp(r'^[a-z0-9_]{3,32}$');
final _emailPattern = RegExp(r'^[^@\s]{1,64}@[^@\s]{1,190}\.[A-Za-z]{2,24}$');

enum _Mode { signIn, signUp }

enum _Step { form, recoveryKey, code, recover, oauthPassword }

class AuthPage extends StatefulWidget {
  const AuthPage({
    super.key,
    required this.auth,
    required this.onSignedIn,
    this.onChangeServer,
    this.initialMessage,
  });

  final AuthService auth;
  final void Function(SignedIn) onSignedIn;

  /// Открывает настройку адреса сервера; null — кнопка не показывается.
  final VoidCallback? onChangeServer;
  final String? initialMessage;

  @override
  State<AuthPage> createState() => _AuthPageState();
}

class _AuthPageState extends State<AuthPage> {
  final _login = TextEditingController();
  final _password = TextEditingController();
  final _confirm = TextEditingController();
  final _email = TextEditingController();
  final _code = TextEditingController();
  final _recoveryKey = TextEditingController();

  ServerInfo? _info;
  _Mode _mode = _Mode.signIn;
  _Step _step = _Step.form;
  bool _busy = false;
  String? _error;
  String? _hint;

  NewVault? _newVault;
  bool _keySaved = false;
  PendingVault? _pending;
  bool _creatingVault = false;
  String? _codeEmail;
  String? _waitingFor;

  @override
  void initState() {
    super.initState();
    _error = widget.initialMessage;
    _loadInfo();
  }

  @override
  void dispose() {
    for (final c in [
      _login,
      _password,
      _confirm,
      _email,
      _code,
      _recoveryKey,
    ]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _loadInfo() async {
    try {
      final info = await widget.auth.info();
      if (mounted) setState(() => _info = info);
    } catch (_) {
      // Вход по паролю работает и без этой информации.
    }
  }

  void _notice(String message, {bool error = false}) {
    if (!mounted) return;
    setState(() {
      _error = error ? message : null;
      _hint = error ? null : message;
    });
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
      _hint = null;
    });
    try {
      await action();
    } on VaultError catch (error) {
      _notice(error.message, error: true);
    } catch (_) {
      _notice(
        'Не удалось выполнить действие. Проверь соединение.',
        error: true,
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _switch(_Mode mode) => setState(() {
    _mode = mode;
    _step = _Step.form;
    _error = null;
    _hint = null;
    _password.clear();
    _confirm.clear();
  });

  bool _validPassword(String value, {required bool silent}) {
    if (value.length >= 12 && value.length <= 128) return true;
    if (!silent) {
      _notice(
        'Пароль хранилища должен быть от 12 до 128 символов.',
        error: true,
      );
    }
    return false;
  }

  Future<void> _submit() => _run(() async {
    final login = _login.text.trim().toLowerCase();
    final password = _password.text;

    if (_mode == _Mode.signUp) {
      final email = _email.text.trim().toLowerCase();
      if (!_loginPattern.hasMatch(login)) {
        _notice('Логин: от 3 до 32 латинских букв, цифр или _.', error: true);
        return;
      }
      if (!_emailPattern.hasMatch(email)) {
        _notice(
          'Укажи рабочую почту — на неё придёт код подтверждения.',
          error: true,
        );
        return;
      }
      if (!_validPassword(password, silent: false)) return;
      if (password != _confirm.text) {
        _notice('Пароли не совпадают.', error: true);
        return;
      }
      final created = await widget.auth.signUp(
        login: login,
        email: email,
        password: password,
      );
      if (!mounted) return;
      _password.clear();
      _confirm.clear();
      setState(() {
        _newVault = created;
        _keySaved = false;
        _codeEmail = created.session.email ?? email;
        _step = _Step.recoveryKey;
      });
      return;
    }

    if (login.isEmpty) {
      _notice('Введи логин или почту.', error: true);
      return;
    }
    if (password.isEmpty) {
      _notice('Введи пароль хранилища.', error: true);
      return;
    }
    final session = await widget.auth.signIn(login: login, password: password);
    if (!mounted) return;
    _password.clear();
    widget.onSignedIn(session);
  });

  Future<void> _continueFromKey() async {
    final created = _newVault;
    if (created == null) return;
    final session = created.session;
    if (!_keySaved) {
      _notice(
        'Сохрани ключ восстановления, иначе доступ будет не вернуть.',
        error: true,
      );
      return;
    }
    if (session.verified) {
      widget.onSignedIn(session);
      return;
    }
    setState(() {
      _step = _Step.code;
      if (session.devCode != null) _code.text = session.devCode!;
    });
    _notice('Код подтверждения отправлен на $_codeEmail.');
  }

  Future<void> _confirmCode() async {
    final session = _newVault?.session;
    final email = _codeEmail;
    if (session == null || email == null) return;
    await _run(() async {
      final code = _code.text.trim();
      if (code.length != 6) {
        _notice('Код состоит из 6 цифр.', error: true);
        return;
      }
      await widget.auth.confirmVerification(email, code);
      widget.onSignedIn(
        SignedIn(
          api: session.api,
          vault: session.vault,
          login: session.login,
          email: session.email,
          verified: true,
        ),
      );
    });
  }

  Future<void> _resendCode() async {
    final email = _codeEmail;
    if (email == null) return;
    await _run(() async {
      final code = await widget.auth.requestVerification(email);
      if (code != null && mounted) {
        _code.text = code;
        _notice('Тестовый режим: код подставлен автоматически.');
      } else {
        _notice('Код отправлен повторно.');
      }
    });
  }

  Future<void> _recover() => _run(() async {
    final account = _login.text.trim().toLowerCase();
    final code = _recoveryKey.text.trim();
    final password = _password.text;
    if (account.isEmpty) {
      _notice('Введи логин или почту.', error: true);
      return;
    }
    if (code.isEmpty) {
      _notice('Введи ключ восстановления.', error: true);
      return;
    }
    if (!_validPassword(password, silent: false)) return;
    if (password != _confirm.text) {
      _notice('Пароли не совпадают.', error: true);
      return;
    }
    final restored = await widget.auth.recover(
      login: account,
      recoveryKey: code,
      newPassword: password,
    );
    if (!mounted) return;
    _password.clear();
    _confirm.clear();
    _recoveryKey.clear();
    setState(() {
      _newVault = restored;
      _keySaved = false;
      _step = _Step.recoveryKey;
    });
  });

  Future<void> _submitOAuthPassword() => _run(() async {
    final pending = _pending;
    if (pending == null) return;
    final password = _password.text;
    if (_creatingVault) {
      if (!_validPassword(password, silent: false)) return;
      if (password != _confirm.text) {
        _notice('Пароли не совпадают.', error: true);
        return;
      }
      final created = await widget.auth.createVault(pending, password);
      if (!mounted) return;
      _password.clear();
      _confirm.clear();
      setState(() {
        _pending = null;
        _newVault = created;
        _keySaved = false;
        _step = _Step.recoveryKey;
      });
      return;
    }
    if (password.isEmpty) {
      _notice('Введи пароль хранилища.', error: true);
      return;
    }
    final session = await widget.auth.unlockPending(pending, password);
    if (!mounted) return;
    _password.clear();
    setState(() => _pending = null);
    widget.onSignedIn(session);
  });

  Future<void> _oauth(String provider) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
      _hint = null;
      _waitingFor = provider;
    });
    try {
      final start = await widget.auth.startOAuth(provider);
      final opened = await launchUrl(
        Uri.parse(start.url),
        mode: LaunchMode.externalApplication,
      );
      if (!opened) {
        _notice('Не удалось открыть браузер.', error: true);
        return;
      }
      if (mounted) setState(() => _waitingFor = start.title);
      final deadline = DateTime.now().add(const Duration(minutes: 5));
      while (mounted &&
          _waitingFor != null &&
          DateTime.now().isBefore(deadline)) {
        final pending = await widget.auth.pollOAuth(start);
        if (pending != null) {
          if (!mounted) return;
          setState(() {
            _waitingFor = null;
            _pending = pending;
            _creatingVault = !pending.hasPassword;
            _step = _Step.oauthPassword;
            _password.clear();
            _confirm.clear();
          });
          _notice(
            pending.hasPassword ? 'Осталось ввести пароль хранилища.' : 'Задай пароль хранилища: он шифрует файлы и не покидает устройство.',
          );
          return;
        }
        await Future.delayed(const Duration(seconds: 2));
      }
      if (mounted && _waitingFor != null) {
        _notice('Браузер не подтвердил вход. Попробуй ещё раз.', error: true);
      }
    } on VaultError catch (error) {
      _notice(error.message, error: true);
    } catch (_) {
      _notice('Не удалось начать вход через браузер.', error: true);
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _waitingFor = null;
        });
      }
    }
  }

  Widget _field(
    TextEditingController controller,
    String label,
    IconData icon, {
    bool hidden = false,
    String? helper,
    TextInputType? keyboardType,
    List<TextInputFormatter>? formatters,
    bool autofocus = false,
    ValueChanged<String>? onSubmitted,
  }) {
    final colors = Theme.of(context).colorScheme;
    OutlineInputBorder border(Color color, [double width = 1]) =>
        OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: BorderSide(color: color, width: width),
        );
    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: TextField(
        controller: controller,
        enabled: !_busy,
        obscureText: hidden,
        autocorrect: false,
        enableSuggestions: false,
        autofocus: autofocus,
        keyboardType: keyboardType,
        inputFormatters: formatters,
        onSubmitted: onSubmitted,
        decoration: InputDecoration(
          labelText: label,
          prefixIcon: Icon(icon),
          helperText: helper,
          helperMaxLines: 2,
          filled: true,
          fillColor: colors.surfaceContainerLow,
          border: border(colors.outlineVariant),
          enabledBorder: border(colors.outlineVariant),
          focusedBorder: border(colors.primary, 2),
        ),
      ),
    );
  }

  Widget _submitButton(String label, VoidCallback? onPressed) => FilledButton(
    style: FilledButton.styleFrom(minimumSize: const Size(0, 52)),
    onPressed: _busy ? null : onPressed,
    child: Text(_busy ? 'Подождите…' : label),
  );

  Widget _message() {
    final error = _error;
    final hint = _hint;
    if (error == null && hint == null) return const SizedBox.shrink();
    final colors = Theme.of(context).colorScheme;
    final isError = error != null;
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: isError ? colors.errorContainer : colors.secondaryContainer,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              isError ? Icons.error_outline : Icons.info_outline,
              size: 18,
              color: isError
                  ? colors.onErrorContainer
                  : colors.onSecondaryContainer,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                error ?? hint!,
                style: TextStyle(
                  color: isError
                      ? colors.onErrorContainer
                      : colors.onSecondaryContainer,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _keyBody() {
    final theme = Theme.of(context);
    final key = _newVault?.recoveryKey ?? '';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'Ключ восстановления',
          style: theme.textTheme.titleLarge?.copyWith(
            fontWeight: FontWeight.w700,
          ),
        ),
        const SizedBox(height: 8),
        const Text(
          'Это единственный способ вернуть доступ, если пароль забыт. '
          'Сервер не может восстановить ключ: без пароля и этого кода данные '
          'не прочитает никто, включая владельца сервера.',
        ),
        const SizedBox(height: 16),
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: theme.colorScheme.surfaceContainerHigh,
            borderRadius: BorderRadius.circular(12),
          ),
          child: SelectableText(
            key,
            style: const TextStyle(fontFamily: 'monospace', fontSize: 15),
          ),
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            TextButton.icon(
              onPressed: _busy
                  ? null
                  : () async {
                      await Clipboard.setData(ClipboardData(text: key));
                      if (mounted) _notice('Ключ скопирован в буфер обмена.');
                    },
              icon: const Icon(Icons.copy_all_outlined, size: 18),
              label: const Text('Копировать'),
            ),
            TextButton.icon(
              onPressed: _busy ? null : () => _saveKeyFile(key),
              icon: const Icon(Icons.save_alt_outlined, size: 18),
              label: const Text('В файл'),
            ),
          ],
        ),
        CheckboxListTile(
          value: _keySaved,
          onChanged: _busy
              ? null
              : (value) => setState(() => _keySaved = value ?? false),
          contentPadding: EdgeInsets.zero,
          controlAffinity: ListTileControlAffinity.leading,
          title: const Text('Я сохранил ключ в надёжном месте'),
        ),
        const SizedBox(height: 4),
        _message(),
        _submitButton('Продолжить', _continueFromKey),
      ],
    );
  }

  Future<void> _saveKeyFile(String key) async {
    try {
      final bytes = utf(
        'Сейф Облако — ключ восстановления\n\n$key\n\n'
        'Храни этот файл отдельно от облака. Без него и без пароля\n'
        'доступ к файлам восстановить невозможно.\n',
      );
      final destination = await FilePicker.saveFile(
        dialogTitle: 'Сохранить ключ восстановления',
        fileName: 'vault-recovery-key.txt',
        bytes: bytes,
      );
      if (destination == null) return;
      _notice('Файл с ключом сохранён. Убери его из облака.');
    } on VaultError catch (error) {
      _notice(error.message, error: true);
    } catch (_) {
      _notice('Не удалось сохранить файл.', error: true);
    }
  }

  Widget _codeBody() {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'Подтверждение почты',
          style: theme.textTheme.titleLarge?.copyWith(
            fontWeight: FontWeight.w700,
          ),
        ),
        const SizedBox(height: 8),
        Text('Введи код из письма, отправленного на $_codeEmail.'),
        const SizedBox(height: 20),
        _field(
          _code,
          'Код из письма',
          Icons.mark_email_read_outlined,
          keyboardType: TextInputType.number,
          formatters: [FilteringTextInputFormatter.digitsOnly],
          autofocus: true,
        ),
        _message(),
        _submitButton('Подтвердить', _confirmCode),
        const SizedBox(height: 4),
        Row(
          children: [
            TextButton(
              onPressed: _busy ? null : _resendCode,
              child: const Text('Отправить снова'),
            ),
            const Spacer(),
            TextButton(
              onPressed: _busy
                  ? null
                  : () {
                      final session = _newVault?.session;
                      if (session != null) widget.onSignedIn(session);
                    },
              child: const Text('Позже'),
            ),
          ],
        ),
      ],
    );
  }

  Widget _recoverBody() {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'Восстановление по ключу',
          style: theme.textTheme.titleLarge?.copyWith(
            fontWeight: FontWeight.w700,
          ),
        ),
        const SizedBox(height: 8),
        const Text(
          'Ключ восстановления можно использовать один раз. После входа '
          'приложение выдаст новый.',
        ),
        const SizedBox(height: 20),
        _field(_login, 'Логин или почта', Icons.person_outline),
        _field(
          _recoveryKey,
          'Ключ восстановления',
          Icons.vpn_key_outlined,
          helper: 'Начинается с SV1-',
        ),
        _field(
          _password,
          'Новый пароль хранилища',
          Icons.lock_outline,
          hidden: true,
          helper: 'От 12 до 128 символов',
        ),
        _field(_confirm, 'Повторите пароль', Icons.lock_outline, hidden: true),
        _message(),
        _submitButton('Восстановить доступ', _recover),
        TextButton(
          onPressed: _busy
              ? null
              : () => setState(() {
                  _step = _Step.form;
                  _password.clear();
                  _confirm.clear();
                  _recoveryKey.clear();
                }),
          child: const Text('Назад ко входу'),
        ),
      ],
    );
  }

  Widget _oauthPasswordBody() {
    final theme = Theme.of(context);
    final login = _pending?.login ?? '';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          _creatingVault ? 'Новый пароль хранилища' : 'Пароль хранилища',
          style: theme.textTheme.titleLarge?.copyWith(
            fontWeight: FontWeight.w700,
          ),
        ),
        const SizedBox(height: 8),
        Text('Аккаунт $login'),
        const SizedBox(height: 4),
        Text(
          _creatingVault
              ? 'Придумай пароль: он шифрует файлы на устройстве и не '
                    'отправляется на сервер.'
              : 'Файлы расшифровываются этим паролем на устройстве.',
          style: theme.textTheme.bodySmall,
        ),
        const SizedBox(height: 20),
        _field(
          _password,
          'Пароль хранилища',
          Icons.lock_outline,
          hidden: true,
          helper: _creatingVault ? 'От 12 до 128 символов' : null,
          autofocus: true,
          onSubmitted: (_) => _submitOAuthPassword(),
        ),
        if (_creatingVault)
          _field(
            _confirm,
            'Повторите пароль',
            Icons.lock_outline,
            hidden: true,
          ),
        _message(),
        _submitButton(
          _creatingVault ? 'Создать хранилище' : 'Открыть хранилище',
          _submitOAuthPassword,
        ),
        TextButton(
          onPressed: _busy
              ? null
              : () => setState(() {
                  _step = _Step.form;
                  _pending = null;
                  _password.clear();
                  _confirm.clear();
                }),
          child: const Text('Отмена'),
        ),
      ],
    );
  }

  Widget _formBody() {
    final theme = Theme.of(context);
    final signUp = _mode == _Mode.signUp;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          signUp ? 'Создание аккаунта' : 'Вход в хранилище',
          style: theme.textTheme.titleLarge?.copyWith(
            fontWeight: FontWeight.w700,
          ),
        ),
        const SizedBox(height: 20),
        _field(
          _login,
          signUp ? 'Логин' : 'Логин или почта',
          Icons.person_outline,
        ),
        if (signUp)
          _field(
            _email,
            'Почта',
            Icons.alternate_email,
            keyboardType: TextInputType.emailAddress,
            helper: 'Пришлём код подтверждения',
          ),
        _field(
          _password,
          'Пароль хранилища',
          Icons.lock_outline,
          hidden: true,
          helper: signUp ? 'От 12 до 128 символов' : null,
          onSubmitted: (_) => _submit(),
        ),
        if (signUp)
          _field(
            _confirm,
            'Повторите пароль',
            Icons.lock_outline,
            hidden: true,
          ),
        _message(),
        _submitButton(signUp ? 'Создать аккаунт' : 'Войти', _submit),
        if (!signUp)
          Align(
            alignment: Alignment.centerRight,
            child: TextButton(
              onPressed: _busy
                  ? null
                  : () => setState(() {
                      _step = _Step.recover;
                      _error = null;
                      _hint = null;
                      _password.clear();
                      _confirm.clear();
                    }),
              child: const Text('Забыли пароль?'),
            ),
          ),
        const SizedBox(height: 4),
        TextButton(
          onPressed: _busy
              ? null
              : () => _switch(signUp ? _Mode.signIn : _Mode.signUp),
          child: Text(signUp ? 'Вернуться ко входу' : 'Создать аккаунт'),
        ),
        if (widget.onChangeServer != null)
          TextButton.icon(
            onPressed: _busy ? null : widget.onChangeServer,
            icon: const Icon(Icons.dns_outlined, size: 18),
            label: const Text('Адрес сервера'),
          ),
        _oauthBlock(),
      ],
    );
  }

  Widget _oauthBlock() {
    final info = _info;
    final waiting = _waitingFor;
    if (info == null || info.providers.isEmpty) return const SizedBox.shrink();
    if (waiting != null) {
      return Padding(
        padding: const EdgeInsets.only(top: 16),
        child: Card(
          margin: EdgeInsets.zero,
          elevation: 0,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text('Завершите вход в браузере: $waiting'),
                const SizedBox(height: 8),
                TextButton(
                  onPressed: () => setState(() => _waitingFor = null),
                  child: const Text('Отмена'),
                ),
              ],
            ),
          ),
        ),
      );
    }
    return Column(
      children: [
        const SizedBox(height: 16),
        Row(
          children: [
            const Expanded(child: Divider()),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Text('или', style: Theme.of(context).textTheme.bodySmall),
            ),
            const Expanded(child: Divider()),
          ],
        ),
        const SizedBox(height: 12),
        for (final provider in info.providers)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: OutlinedButton.icon(
              style: OutlinedButton.styleFrom(minimumSize: const Size(0, 50)),
              onPressed: _busy ? null : () => _oauth(provider),
              icon: Icon(
                provider == 'google' ? Icons.g_mobiledata : Icons.language,
              ),
              label: Text(
                provider == 'google'
                    ? 'Продолжить с Google'
                    : 'Продолжить с Яндекс',
              ),
            ),
          ),
      ],
    );
  }

  Widget _bodyForStep() {
    switch (_step) {
      case _Step.recoveryKey:
        return _keyBody();
      case _Step.code:
        return _codeBody();
      case _Step.recover:
        return _recoverBody();
      case _Step.oauthPassword:
        return _oauthPasswordBody();
      case _Step.form:
        return _formBody();
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final wide = MediaQuery.sizeOf(context).width >= 840;

    final intro = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: colors.primaryContainer,
            borderRadius: BorderRadius.circular(20),
          ),
          child: Icon(
            Icons.lock_outline,
            size: 32,
            color: colors.onPrimaryContainer,
          ),
        ),
        const SizedBox(height: 16),
        Text(
          appName,
          style: theme.textTheme.headlineLarge?.copyWith(
            fontWeight: FontWeight.w800,
          ),
        ),
        const SizedBox(height: 8),
        Text(
          appTagline,
          style: theme.textTheme.bodyLarge?.copyWith(
            color: colors.onSurfaceVariant,
          ),
        ),
      ],
    );

    final panel = Card(
      margin: EdgeInsets.zero,
      elevation: 0,
      color: colors.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(24),
        side: BorderSide(color: colors.outlineVariant),
      ),
      child: Padding(padding: const EdgeInsets.all(20), child: _bodyForStep()),
    );

    return Scaffold(
      backgroundColor: colors.surfaceContainerLow,
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: EdgeInsets.all(wide ? 32 : 16),
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: wide ? 960 : 480),
              child: wide
                  ? Row(
                      children: [
                        Expanded(child: intro),
                        const SizedBox(width: 48),
                        Expanded(child: panel),
                      ],
                    )
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [intro, const SizedBox(height: 24), panel],
                    ),
            ),
          ),
        ),
      ),
    );
  }
}
