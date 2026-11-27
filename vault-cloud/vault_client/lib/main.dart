import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:sodium/sodium_sumo.dart';

import 'vault.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  try {
    final sodium = await SodiumSumoInit.init();
    runApp(VaultApp(crypto: VaultCrypto(sodium)));
  } catch (_) {
    runApp(const MaterialApp(
      home: Scaffold(
        body: Center(child: Text('Не удалось запустить библиотеку шифрования.')),
      ),
    ));
  }
}

class VaultApp extends StatelessWidget {
  const VaultApp({super.key, required this.crypto});
  final VaultCrypto crypto;

  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'Сейф Облако',
        theme: ThemeData(
          colorSchemeSeed: Colors.indigo,
          useMaterial3: true,
        ),
        darkTheme: ThemeData(
          colorSchemeSeed: Colors.indigo,
          brightness: Brightness.dark,
          useMaterial3: true,
        ),
        home: VaultPage(crypto: crypto),
      );
}

class VaultPage extends StatefulWidget {
  const VaultPage({super.key, required this.crypto});
  final VaultCrypto crypto;

  @override
  State<VaultPage> createState() => _VaultPageState();
}

class _VaultPageState extends State<VaultPage> {
  final address = TextEditingController(
    text: Platform.isAndroid ? 'http://10.0.2.2:8080' : 'http://127.0.0.1:8080',
  );
  final login = TextEditingController();
  final password = TextEditingController();
  final secret = TextEditingController();

  Vault? vault;
  List<VaultFile> files = [];
  final previews = <String, Future<Uint8List>>{};
  bool busy = false;
  int category = 0;

  @override
  void dispose() {
    vault?.root.dispose();
    address.dispose();
    login.dispose();
    password.dispose();
    secret.dispose();
    super.dispose();
  }

  void notice(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> work(Future<void> Function() action) async {
    if (busy) return;
    setState(() => busy = true);
    try {
      await action();
    } on VaultError catch (e) {
      notice(e.message);
    } on FormatException {
      notice('Неверный формат кода восстановления или данных сервера.');
    } on FileSystemException {
            notice('Не удалось прочитать или сохранить файл.');
    } catch (_) {
      notice('Не удалось выполнить действие. Проверь соединение и повтори.');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _signIn({required bool signup}) async {
    final account = login.text.trim().toLowerCase();
    final pass = password.text;
    final phrase = secret.text;

    if (!RegExp(r'^[a-z0-9_]{3,32}$').hasMatch(account)) {
      throw const VaultError('Логин: от 3 до 32 латинских букв, цифр или знаков _.');
    }
    if (pass.length < 12 || pass.length > 128 || phrase.trim().isEmpty) {
      throw const VaultError('Введи пароль аккаунта и фразу или код хранилища.');
    }
    if (signup &&
        (phrase.trim().length < 20 ||
            phrase.trim() == pass.trim() ||
            phrase.trim().startsWith('V1-'))) {
      throw const VaultError(
        'Придумай отдельную фразу от 20 символов. Она не должна начинаться с V1-.',
      );
    }

    final api = Api(address.text);
    final crypto = widget.crypto;
    final credentials = <String, dynamic>{
      'login': account,
      'password': pass,
    };

    SecureKey? root;
    String? recovery;
    var installed = false;

    try {
      if (signup) {
        final code = crypto.newRecoveryCode();
        recovery = code;
        final generated = crypto.importKey(crypto.sodium.randombytes.buf(32));
        root = generated;
        credentials['box'] = await crypto.createBox(
          generated, account, phrase, code,
        );
      }

      final response = readMap(await api.request(
        'POST',
        signup ? '/v1/signup' : '/v1/login',
        json: credentials,
      ));
      api.token = response['token'] as String;
      final opened = root ?? await crypto.unlock(
        Map<String, dynamic>.from(response['box'] as Map),
        account,
        phrase,
      );
      root = opened;
      if (!mounted) return;

      password.clear();
      secret.clear();
      final current = Vault(crypto, api, opened, account);
      setState(() {
        vault = current;
        files = [];
        category = 0;
      });
      installed = true;

      final code = recovery;
      if (code != null) {
        await showDialog<void>(
          context: context,
          barrierDismissible: false,
          builder: (dialogContext) => AlertDialog(
            title: const Text('Сохрани код восстановления'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Сохрани его отдельно от этого облака, например в менеджере '
                  'паролей. Сервер не сможет восстановить фразу или код.',
                ),
                const SizedBox(height: 16),
                SelectableText(code),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(),
                child: const Text('Закрыть'),
              ),
            ],
          ),
        );
      }
      if (mounted) await _refresh(current);
    } finally {
      if (!installed) {
        root?.dispose();
        if (api.token != null) {
          try {
            await api.request('DELETE', '/v1/session');
          } catch (_) {
            // Если сервер недоступен, сессия истечёт сама.
          }
          api.token = null;
        }
      }
    }
  }

  Future<void> _refresh(Vault current) async {
    final updated = await current.catalog();
    if (!mounted || !identical(vault, current)) return;
    setState(() => files = updated);
  }

    Future<void> _retireKey(Vault current) async {
    final pending = previews.values.toList(growable: false);
    previews.clear();

    try {
      await Future.wait(pending.map((future) async {
        try {
          final bytes = await future;
          await MemoryImage(bytes).evict();
        } catch (_) {
          // A failed thumbnail must not block key cleanup.
        }
      }));
    } finally {
      current.root.dispose();
    }
  }


  Future<void> _signOut(Vault current) async {
    setState(() {
      vault = null;
      files = [];
      category = 0;
    });
    _retireKey(current);
    try {
      await current.api.request('DELETE', '/v1/session');
    } catch (_) {
      notice('Хранилище закрыто. Сервер не подтвердил завершение сессии.');
    } finally {
      current.api.token = null;
    }
  }

  bool _isPhoto(String name) =>
      RegExp(r'\.(png|jpe?g|webp|gif|bmp)$', caseSensitive: false).hasMatch(name);

  Future<Uint8List?> _makeThumbnail(Uint8List bytes) async {
    final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    try {
      final descriptor = await ui.ImageDescriptor.encoded(buffer);
      try {
        final scale = math.min(
          1.0,
          160 / math.max(descriptor.width, descriptor.height),
        );
        final codec = await descriptor.instantiateCodec(
          targetWidth: math.max(1, (descriptor.width * scale).round()),
          targetHeight: math.max(1, (descriptor.height * scale).round()),
        );
        try {
          final frame = await codec.getNextFrame();
          try {
            final png = await frame.image.toByteData(format: ui.ImageByteFormat.png);
            if (png == null || png.lengthInBytes > maxThumbSize) return null;
            return png.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes);
          } finally {
            frame.image.dispose();
          }
        } finally {
          codec.dispose();
        }
      } finally {
        descriptor.dispose();
      }
    } finally {
      buffer.dispose();
    }
  }

  Future<void> _upload(Vault current) async {
    final picked = await FilePicker.pickFile();
    if (!mounted || picked == null) return;

    final size = await picked.length();
    if (!mounted) return;

    if (size != null && size > maxFileSize) {
      throw const VaultError('Выбери файл размером до 32 МиБ.');
    }

    final stream = picked.readAsByteStream();
    final buffer = BytesBuilder(copy: false);
    Uint8List? thumbnail;
    try {
      await for (final chunk in stream) {
        if (buffer.length + chunk.length > maxFileSize) {
          throw const VaultError('Файл превышает 32 МиБ.');
        }
        buffer.add(chunk);
      }
      final bytes = buffer.takeBytes();
      try {
        if (!mounted) return;
        final photo = _isPhoto(picked.name);
        if (photo && bytes.isNotEmpty) {
          try {
            thumbnail = await _makeThumbnail(bytes);
          } catch (_) {
            // Оригинал можно загрузить и без миниатюры.
          }
        }
        if (!mounted) return;
        await current.stage(picked.name, bytes, photo: photo, thumb: thumbnail);
      } finally {
        wipe(bytes);
      }
    } finally {
      wipe(buffer.takeBytes());
      final thumb = thumbnail;
      if (thumb != null) wipe(thumb);
    }

    await _sync(current);
  }

  Future<void> _sync(Vault current) async {
    try {
      await current.resumeUploads();
    } on VaultError catch (e) {
      throw VaultError('${e.message} После восстановления связи нажми «Повторить загрузки».');
    }
    await _refresh(current);
  }

  Future<void> _viewPhoto(Vault current, VaultFile file) async {
    final bytes = await current.download(file);
    final image = MemoryImage(bytes);
    try {
      if (!mounted) return;
      final route = DialogRoute<void>(
        context: context,
        builder: (dialogContext) => Dialog(
          child: SizedBox(
            width: 760,
            height: 540,
            child: Column(
              children: [
                ListTile(
                  title: Text(file.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                  trailing: IconButton(
                    tooltip: 'Закрыть',
                    onPressed: () => Navigator.of(dialogContext).pop(),
                    icon: const Icon(Icons.close),
                  ),
                ),
                Expanded(
                  child: InteractiveViewer(
                    child: Image(
                      image: image,
                      fit: BoxFit.contain,
                      errorBuilder: (_, _, _) => const Center(
                        child: Text('Не удалось отобразить это изображение.'),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await Navigator.of(context).push(route);
      await route.completed;
    } finally {
      await image.evict();
      wipe(bytes);
    }
  }

  Future<void> _export(Vault current, VaultFile file) async {
    final bytes = await current.download(file);
    try {
      if (!mounted) return;
      final safeName = file.name
          .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1f]'), '_')
          .replaceFirst(RegExp(r'[. ]+$'), '');
      final name = safeName.isEmpty ? 'download' : safeName;
      final destination = await FilePicker.saveFile(
        dialogTitle: 'Сохранить расшифрованную копию',
        fileName: name,
        bytes: bytes,
      );
      if (destination == null) return;

      notice('Расшифрованная копия сохранена.');
    } finally {
      wipe(bytes);
    }
  }

  Widget _loginForm() => Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: AutofillGroup(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _field(address, 'Адрес сервера'),
                  _field(login, 'Логин'),
                  _field(password, 'Пароль аккаунта', hidden: true),
                  _field(secret, 'Фраза хранилища или код восстановления', hidden: true),
                  const SizedBox(height: 8),
                  FilledButton(
                    onPressed: busy ? null : () => work(() => _signIn(signup: false)),
                    child: const Text('Войти'),
                  ),
                  OutlinedButton(
                    onPressed: busy ? null : () => work(() => _signIn(signup: true)),
                    child: const Text('Создать аккаунт'),
                  ),
                ],
              ),
            ),
          ),
        ),
      );

  Widget _field(TextEditingController controller, String label, {bool hidden = false}) =>
      Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: TextField(
          controller: controller,
          decoration: InputDecoration(
            labelText: label,
            border: const OutlineInputBorder(),
          ),
          enabled: !busy,
          obscureText: hidden,
          autocorrect: false,
          enableSuggestions: false,
        ),
      );

  Widget _leading(Vault current, VaultFile file) {
    if (!file.hasThumb) {
      return Icon(file.photo ? Icons.image_outlined : Icons.insert_drive_file_outlined);
    }
    final future = previews.putIfAbsent(file.id, () => current.thumbnail(file));
    return SizedBox(
      width: 48,
      height: 48,
      child: FutureBuilder<Uint8List>(
        future: future,
        builder: (context, snapshot) {
          final data = snapshot.data;
          if (data == null) return const Icon(Icons.image_outlined);
          return ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: Image.memory(
              data,
              width: 48,
              height: 48,
              fit: BoxFit.cover,
              errorBuilder: (_, _, _) => const Icon(Icons.broken_image_outlined),
            ),
          );
        },
      ),
    );
  }

  Widget _catalog(Vault current) {
    const categories = ['Все', 'Фотографии', 'Файлы'];
    final visible = files
        .where((f) => category == 0 || (category == 1 ? f.photo : !f.photo))
        .toList(growable: false);

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.all(12),
          child: Wrap(
            spacing: 8,
            runSpacing: 8,
            children: List.generate(
              categories.length,
              (i) => ChoiceChip(
                label: Text(categories[i]),
                selected: category == i,
                onSelected: busy ? null : (_) => setState(() => category = i),
              ),
            ),
          ),
        ),
        Expanded(
          child: visible.isEmpty
              ? const Center(child: Text('В этой категории пока нет файлов.'))
              : ListView.builder(
                  padding: const EdgeInsets.only(bottom: 88),
                  itemCount: visible.length,
                  itemBuilder: (context, index) {
                    final file = visible[index];
                    return ListTile(
                      leading: _leading(current, file),
                      title: Text(file.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                      subtitle: Text('${file.size} байт'),
                      onTap: busy || !file.photo
                          ? null
                          : () => work(() => _viewPhoto(current, file)),
                      trailing: IconButton(
                        tooltip: 'Сохранить расшифрованную копию',
                        icon: const Icon(Icons.download_outlined),
                        onPressed: busy ? null : () => work(() => _export(current, file)),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final current = vault;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Сейф Облако'),
        actions: [
          if (current != null) ...[
            IconButton(
              tooltip: 'Обновить каталог',
              onPressed: busy ? null : () => work(() => _refresh(current)),
              icon: const Icon(Icons.refresh),
            ),
            IconButton(
              tooltip: 'Повторить загрузки',
              onPressed: busy ? null : () => work(() => _sync(current)),
              icon: const Icon(Icons.cloud_upload_outlined),
            ),
            IconButton(
              tooltip: 'Выйти и закрыть хранилище',
              onPressed: busy ? null : () => work(() => _signOut(current)),
              icon: const Icon(Icons.logout),
            ),
          ],
        ],
        bottom: busy
            ? const PreferredSize(
                preferredSize: Size.fromHeight(4),
                child: LinearProgressIndicator(),
              )
            : null,
      ),
      body: current == null ? _loginForm() : _catalog(current),
      floatingActionButton: current == null || busy
          ? null
          : FloatingActionButton.extended(
              onPressed: () => work(() => _upload(current)),
              icon: const Icon(Icons.add),
              label: const Text('Загрузить'),
            ),
    );
  }
}
