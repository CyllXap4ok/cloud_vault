import 'package:material_ui/material_ui.dart';

import 'config.dart';
import 'server.dart';
import 'vault.dart';

/// Проверка, что по адресу действительно отвечает сервер хранилища.
Future<void> checkServer(String address) async {
  final api = Api(address);
  await api.sendJson('GET', '/health');
}

/// Сохраняет адрес на устройстве.
Future<void> saveServerAddress(String address) => ServerStore().save(address);

/// Экран выбора адреса сервера: ввод, проверка связи и сохранение.
///
/// Нужен для Tailscale (`https://имя-пк.xxxx.ts.net`) и для локальной сети
/// (`http://192.168.0.10:8080`) — без пересборки приложения.
class ServerPage extends StatefulWidget {
  const ServerPage({
    super.key,
    required this.address,
    required this.onSaved,
    this.onCancel,
    this.check = checkServer,
    this.save = saveServerAddress,
  });

  /// Текущий адрес, который подставляется в поле.
  final String address;

  /// Вызывается после успешной проверки — адрес уже сохранён.
  final ValueChanged<String> onSaved;

  /// Вызывается при отказе, если экран открыт как отдельная страница.
  final VoidCallback? onCancel;

  /// Проверка доступности (подменяется в тестах).
  final Future<void> Function(String address) check;

  /// Сохранение выбранного адреса (подменяется в тестах).
  final Future<void> Function(String address) save;

  @override
  State<ServerPage> createState() => _ServerPageState();
}

class _ServerPageState extends State<ServerPage> {
  late final TextEditingController _address = TextEditingController(
    text: widget.address,
  );
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _address.dispose();
    super.dispose();
  }

  Future<void> _connect() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final address = normalizeServer(_address.text);
      await widget.check(address);
      await widget.save(address);
      if (!mounted) return;
      _address.text = address;
      widget.onSaved(address);
    } on VaultError catch (error) {
      if (mounted) setState(() => _error = error.message);
    } catch (_) {
      if (mounted) {
        setState(() => _error = 'Сервер не ответил. Проверь адрес и связь.');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _reset() async {
    await ServerStore().clear();
    if (!mounted) return;
    setState(() => _address.text = defaultServer);
    widget.onSaved(defaultServer);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Адрес сервера'),
        leading: widget.onCancel == null
            ? null
            : IconButton(
                tooltip: 'Назад',
                onPressed: widget.onCancel,
                icon: const Icon(Icons.arrow_back),
              ),
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
          children: [
            Text(
              'Приложение обращается к одному серверу хранилища.',
              style: theme.textTheme.bodyMedium,
            ),
            const SizedBox(height: 12),
            Card(
              elevation: 0,
              color: colors.surfaceContainerHighest,
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Домашняя сеть', style: theme.textTheme.titleSmall),
                    const SizedBox(height: 2),
                    SelectableText(
                      'http://192.168.0.10:8080',
                      style: theme.textTheme.bodySmall,
                    ),
                    const SizedBox(height: 10),
                    Text(
                      'Tailscale (из любой сети)',
                      style: theme.textTheme.titleSmall,
                    ),
                    const SizedBox(height: 2),
                    SelectableText(
                      'https://имя-пк.xxxx.ts.net',
                      style: theme.textTheme.bodySmall,
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: _address,
              autocorrect: false,
              enableSuggestions: false,
              keyboardType: TextInputType.url,
              onSubmitted: (_) => _connect(),
              decoration: InputDecoration(
                labelText: 'Адрес',
                hintText: 'https://имя-пк.xxxx.ts.net',
                prefixIcon: const Icon(Icons.dns_outlined),
                helperText: 'Схему и порт можно не писать',
                errorText: _error,
                errorMaxLines: 3,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(14),
                ),
              ),
            ),
            const SizedBox(height: 16),
            FilledButton.icon(
              onPressed: _busy ? null : _connect,
              icon: _busy
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.check),
              label: Text(_busy ? 'Проверяем…' : 'Подключиться'),
            ),
            const SizedBox(height: 8),
            if (widget.address != defaultServer ||
                _address.text != defaultServer)
              TextButton(
                onPressed: _busy ? null : _reset,
                child: Text('Вернуть встроенный адрес ($defaultServer)'),
              ),
            if (widget.onCancel != null)
              TextButton(
                onPressed: _busy ? null : widget.onCancel,
                child: const Text('Отмена'),
              ),
            const SizedBox(height: 8),
            Text(
              'Адрес хранится на этом устройстве в защищённом хранилище. '
              'Ключ хранилища остаётся в приложении: смена сервера его не '
              'трогает, но вход на новом сервере может потребоваться заново.',
              style: theme.textTheme.bodySmall?.copyWith(
                color: colors.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
