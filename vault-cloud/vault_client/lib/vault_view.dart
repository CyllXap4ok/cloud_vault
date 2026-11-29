import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'auth.dart';
import 'export.dart';
import 'vault.dart';

enum SortField { name, date, size }

class _SortChoice {
  const _SortChoice(this.field, this.ascending);

  final SortField field;
  final bool ascending;

  @override
  bool operator ==(Object other) =>
      other is _SortChoice &&
      other.field == field &&
      other.ascending == ascending;

  @override
  int get hashCode => Object.hash(field, ascending);
}

class _UploadStats {
  int files = 0;
  int folders = 0;
  int skipped = 0;
}

class VaultPage extends StatefulWidget {
  const VaultPage({
    super.key,
    required this.auth,
    required this.session,
    required this.onSignOut,
    this.onChangeServer,
  });

  final AuthService auth;
  final SignedIn session;
  final Future<void> Function() onSignOut;

  /// Открывает настройку адреса сервера; null — пункт не показывается.
  final VoidCallback? onChangeServer;

  @override
  State<VaultPage> createState() => _VaultPageState();
}

class _VaultPageState extends State<VaultPage> {
  final _search = TextEditingController();
  final _previews = <String, Future<Uint8List>>{};

  List<VaultEntry> _entries = [];
  String? _folder;
  String _query = '';
  SortField _sortField = SortField.date;
  bool _sortAsc = false;
  bool _busy = false;
  bool _dragging = false;
  bool _selecting = false;
  final _selected = <String>{};
  String? _status;

  static final bool _canDrop =
      Platform.isWindows || Platform.isLinux || Platform.isMacOS;

  Vault get _vault => widget.session.vault;

  @override
  void initState() {
    super.initState();
    _refresh().catchError((Object error) {
      if (!mounted) return;
      _notice(
        error is VaultError
            ? error.message
            : 'Не удалось загрузить каталог. Проверь связь.',
      );
    });
  }

  @override
  void dispose() {
    for (final future in _previews.values) {
      future
          .then<void>((bytes) => MemoryImage(bytes).evict())
          .catchError((Object _) {});
    }
    _previews.clear();
    _search.dispose();
    super.dispose();
  }

  void _notice(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _work(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _status = null;
    });
    try {
      await action();
    } on VaultError catch (error) {
      _notice(error.message);
    } on FileSystemException {
      _notice('Не удалось прочитать или сохранить файл.');
    } catch (_) {
      _notice('Не удалось выполнить действие. Проверь соединение и повтори.');
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _status = null;
        });
      }
    }
  }

  Future<void> _refresh() async {
    final updated = await _vault.catalog();
    if (!mounted) return;
    final alive = updated.map((entry) => entry.id).toSet();
    _previews.removeWhere((id, _) => !alive.contains(id));
    _selected.removeWhere((id) => !alive.contains(id));
    setState(() {
      _entries = updated;
      if (_folder != null && _find(_folder!) == null) _folder = null;
    });
  }

  VaultEntry? _find(String id) {
    for (final entry in _entries) {
      if (entry.id == id) return entry;
    }
    return null;
  }

  void _startSelection([VaultEntry? entry]) => setState(() {
    _selecting = true;
    if (entry != null) _selected.add(entry.id);
  });

  void _stopSelection() => setState(() {
    _selecting = false;
    _selected.clear();
  });

  void _toggleSelected(VaultEntry entry) => setState(() {
    _selecting = true;
    if (!_selected.remove(entry.id)) _selected.add(entry.id);
  });

  /// Выделяет всё видимое сейчас или снимает выделение, если выбрано всё.
  void _toggleSelectAll(List<VaultEntry> items, bool allSelected) =>
      setState(() {
        _selecting = true;
        final ids = items.map((entry) => entry.id);
        if (allSelected) {
          _selected.removeAll(ids);
        } else {
          _selected.addAll(ids);
        }
      });

  List<VaultEntry> get _selectedEntries => _entries
      .where((entry) => _selected.contains(entry.id))
      .toList(growable: false);

  List<VaultEntry> get _children => _entries
      .where((entry) => entry.parent == _folder)
      .toList(growable: false);

  List<VaultEntry> get _searchResults {
    if (_query.isEmpty) return _children;
    return _entries
        .where((entry) => entry.name.toLowerCase().contains(_query))
        .toList(growable: false);
  }

  List<VaultEntry> _sorted(List<VaultEntry> items) {
    final list = [...items];
    list.sort((a, b) {
      if (a.folder != b.folder) return a.folder ? -1 : 1;
      final compare = switch (_sortField) {
        SortField.name => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
        SortField.size => a.size.compareTo(b.size),
        SortField.date => a.updatedAt.compareTo(b.updatedAt),
      };
      return _sortAsc ? compare : -compare;
    });
    return list;
  }

  List<VaultEntry> get _trail {
    final trail = <VaultEntry>[];
    var id = _folder;
    while (id != null) {
      final found = _find(id);
      if (found == null) break;
      trail.insert(0, found);
      id = found.parent;
    }
    return trail;
  }

  String _pathOf(VaultEntry entry) {
    final parts = <String>[];
    var parent = entry.parent;
    while (parent != null) {
      final found = _find(parent);
      if (found == null) break;
      parts.insert(0, found.name);
      parent = found.parent;
    }
    parts.add(entry.name);
    return parts.join(' / ');
  }

  void _open(VaultEntry entry) => setState(() {
    _folder = entry.id;
    _search.clear();
    _query = '';
    _selecting = false;
    _selected.clear();
  });

  void _up() {
    final trail = _trail;
    setState(() {
      _query = '';
      _search.clear();
      _selecting = false;
      _selected.clear();
      _folder = trail.length >= 2 ? trail[trail.length - 2].id : null;
    });
  }

  Future<void> _newFolder() async {
    final controller = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Новая папка'),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLength: 120,
          decoration: const InputDecoration(labelText: 'Имя папки'),
          onSubmitted: (value) => Navigator.of(dialogContext).pop(value),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('Отмена'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(controller.text),
            child: const Text('Создать'),
          ),
        ],
      ),
    );
    controller.dispose();
    final trimmed = name?.trim() ?? '';
    if (trimmed.isEmpty) return;
    await _work(() async {
      await _vault.createFolder(trimmed, _folder);
      await _refresh();
    });
  }

  Future<void> _delete(VaultEntry entry) async {
    if (!await _confirmDelete([entry])) return;
    await _work(() async {
      await _removeEntries([entry]);
    });
  }

  Future<void> _deleteSelected() async {
    final entries = _selectedEntries;
    if (entries.isEmpty) return;
    if (!await _confirmDelete(entries)) return;
    await _work(() async {
      final removed = await _removeEntries(entries);
      if (!mounted) return;
      _stopSelection();
      _notice('Удалено объектов: $removed.');
    });
  }

  Future<bool> _confirmDelete(List<VaultEntry> entries) async {
    final single = entries.length == 1;
    final folders = entries.where((entry) => entry.folder).length;
    final title = single
        ? (entries.first.folder ? 'Удалить папку?' : 'Удалить файл?')
        : 'Удалить выбранное?';
    final text = single
        ? (entries.first.folder
              ? 'Папка «${entries.first.name}» будет удалена вместе со всем содержимым.'
              : 'Файл «${entries.first.name}» будет удалён без возможности восстановления.')
        : 'Будет удалено объектов: ${entries.length}'
              '${folders > 0 ? ' (папок: $folders — вместе с содержимым)' : ''}. '
              'Действие необратимо.';

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(title),
        content: Text(text),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Отмена'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Удалить'),
          ),
        ],
      ),
    );
    return confirmed == true;
  }

  /// Удаляет объекты в безопасном порядке: сначала содержимое папок, потом сами папки.
  Future<int> _removeEntries(List<VaultEntry> selection) async {
    final order = deleteOrder(selection, _entries);
    var done = 0;
    for (final entry in order) {
      await _vault.remove(entry);
      done++;
      if (mounted && order.length > 1) {
        setState(() => _status = 'Удаляем: $done из ${order.length}');
      }
    }
    await _refresh();
    return done;
  }

  Future<void> _changePassword() async {
    final password = TextEditingController();
    final confirm = TextEditingController();
    final accepted = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Сменить пароль'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              'Файлы не перешифровываются: новый пароль защищает тот же '
              'ключ хранилища. Остальные устройства попросят пароль заново.',
            ),
            const SizedBox(height: 12),
            TextField(
              controller: password,
              obscureText: true,
              autofocus: true,
              decoration: const InputDecoration(
                labelText: 'Новый пароль',
                helperText: 'От 12 до 128 символов',
              ),
            ),
            TextField(
              controller: confirm,
              obscureText: true,
              decoration: const InputDecoration(labelText: 'Повторите пароль'),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Отмена'),
          ),
          FilledButton(
            onPressed: () {
              if (password.text.length < 12 || password.text.length > 128) {
                _notice('Пароль должен быть от 12 до 128 символов.');
                return;
              }
              if (password.text != confirm.text) {
                _notice('Пароли не совпадают.');
                return;
              }
              Navigator.of(dialogContext).pop(true);
            },
            child: const Text('Сохранить'),
          ),
        ],
      ),
    );
    final value = password.text;
    password.dispose();
    confirm.dispose();
    if (accepted != true) return;
    await _work(() async {
      final key = await widget.auth.changePassword(widget.session, value);
      if (!mounted) return;
      await _showRecoveryKey(key);
      _notice('Пароль изменён, ключ восстановления обновлён.');
    });
  }

  Future<void> _showRecoveryKey(String key) => showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (dialogContext) => AlertDialog(
      title: const Text('Новый ключ восстановления'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text(
            'Старый ключ больше не действует. Без этого ключа и пароля '
            'доступ не восстановит никто — ни сервер, ни владелец сервера.',
          ),
          const SizedBox(height: 12),
          SelectableText(
            key,
            style: const TextStyle(fontFamily: 'monospace', fontSize: 15),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              TextButton.icon(
                onPressed: () async {
                  await Clipboard.setData(ClipboardData(text: key));
                  if (mounted) _notice('Ключ скопирован в буфер обмена.');
                },
                icon: const Icon(Icons.copy_all_outlined, size: 18),
                label: const Text('Копировать'),
              ),
              TextButton.icon(
                onPressed: () async {
                  final bytes = utf(
                    'Сейф Облако — ключ восстановления\n\n$key\n\n'
                    'Без него и без пароля доступ к файлам восстановить '
                    'невозможно.\n',
                  );
                  try {
                    await FilePicker.saveFile(
                      dialogTitle: 'Сохранить ключ восстановления',
                      fileName: 'vault-recovery-key.txt',
                      bytes: bytes,
                    );
                  } finally {
                    wipe(bytes);
                  }
                },
                icon: const Icon(Icons.save_alt_outlined, size: 18),
                label: const Text('В файл'),
              ),
            ],
          ),
        ],
      ),
      actions: [
        FilledButton(
          onPressed: () => Navigator.of(dialogContext).pop(),
          child: const Text('Готово'),
        ),
      ],
    ),
  );

  Future<void> _pickFiles() async {
    final selected = await FilePicker.pickFiles();
    if (!mounted || selected.isEmpty) return;
    final parent = _folder;
    await _work(() async {
      final skipped = <String>[];
      var queued = 0;
      for (final picked in selected) {
        if (!mounted) return;
        try {
          await _stagePicked(picked, parent);
          queued++;
          if (mounted && queued % 3 == 0) {
            setState(() => _status = 'Подготовлено файлов: $queued');
          }
        } on VaultError catch (error) {
          skipped.add('${picked.name}: ${error.message}');
        } on FileSystemException {
          skipped.add('${picked.name}: не удалось прочитать файл.');
        }
      }
      if (queued > 0) {
        if (mounted) setState(() => _status = 'Отправляем $queued файлов…');
        await _sync();
      }
      if (skipped.isNotEmpty) {
        final details = skipped.take(2).join('\n');
        final more = skipped.length > 2
            ? '\nИ ещё: ${skipped.length - 2}.'
            : '';
        _notice(
          'Не удалось подготовить файлов: ${skipped.length}.\n'
          '$details$more',
        );
      }
    });
  }

  Future<void> _stagePicked(PlatformFile picked, String? parent) async {
    final size = await picked.length();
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
        final photo = _isPhoto(picked.name);
        if (photo && bytes.isNotEmpty && mounted) {
          try {
            thumbnail = await _makeThumbnail(bytes);
          } catch (_) {
            // Оригинал можно загрузить и без миниатюры.
          }
        }
        await _vault.stage(
          picked.name,
          bytes,
          photo: photo,
          thumb: thumbnail,
          parent: parent,
        );
      } finally {
        wipe(bytes);
      }
    } finally {
      wipe(buffer.takeBytes());
      final thumb = thumbnail;
      if (thumb != null) wipe(thumb);
    }
  }

  Future<void> _pickFolder() async {
    final path = await FilePicker.getDirectoryPath(
      dialogTitle: 'Выберите папку для загрузки',
    );
    if (path == null || !mounted) return;
    final parent = _folder;
    final stats = _UploadStats();
    await _work(() async {
      final root = await _vault.createFolder(_baseName(path), parent);
      stats.folders++;
      await _uploadDirectory(Directory(path), root, stats);
      if (!mounted) return;
      setState(() => _status = 'Отправляем файлы: ${stats.files}');
      await _sync();
      _notice(
        'Загружено файлов: ${stats.files}, папок: ${stats.folders}.'
        '${stats.skipped > 0 ? ' Пропущено (больше 32 МиБ): ${stats.skipped}.' : ''}',
      );
    });
  }

  Future<void> _uploadDirectory(
    Directory directory,
    String? parent,
    _UploadStats stats,
  ) async {
    final files = <File>[];
    final folders = <Directory>[];
    await for (final item in directory.list(followLinks: false)) {
      if (item is File) {
        files.add(item);
      } else if (item is Directory) {
        folders.add(item);
      }
    }
    files.sort((a, b) => a.path.compareTo(b.path));
    folders.sort((a, b) => a.path.compareTo(b.path));

    for (final file in files) {
      if (!mounted) return;
      await _stageFile(file, parent, stats, <String>[]);
    }

    for (final folder in folders) {
      if (!mounted) return;
      final id = await _vault.createFolder(_baseName(folder.path), parent);
      stats.folders++;
      await _uploadDirectory(folder, id, stats);
    }
  }

  /// Шифрует и ставит в очередь один файл с диска (перетаскивание, загрузка папки).
  Future<void> _stageFile(
    File file,
    String? parent,
    _UploadStats stats,
    List<String> skipped,
  ) async {
    final name = _baseName(file.path);
    try {
      final size = await file.length();
      if (size > maxFileSize) {
        stats.skipped++;
        skipped.add('$name: больше 32 МиБ');
        return;
      }
      final bytes = await file.readAsBytes();
      Uint8List? thumbnail;
      try {
        final photo = _isPhoto(name);
        if (photo && bytes.isNotEmpty && mounted) {
          try {
            thumbnail = await _makeThumbnail(bytes);
          } catch (_) {
            // Без миниатюры файл всё равно загрузится.
          }
        }
        await _vault.stage(
          name,
          bytes,
          photo: photo,
          thumb: thumbnail,
          parent: parent,
        );
        stats.files++;
        if (mounted && stats.files % 3 == 0) {
          setState(() => _status = 'Подготовлено файлов: ${stats.files}');
        }
      } on VaultError catch (error) {
        stats.skipped++;
        skipped.add('$name: ${error.message}');
      } finally {
        wipe(bytes);
        final thumb = thumbnail;
        if (thumb != null) wipe(thumb);
      }
    } on FileSystemException {
      stats.skipped++;
      skipped.add('$name: не удалось прочитать файл');
    }
  }

  /// Файлы и папки, брошенные на окно приложения.
  Future<void> _dropItems(List<DropItem> items) async {
    if (items.isEmpty) return;
    final parent = _folder;
    final folderName = _trail.isEmpty ? 'Мои файлы' : _trail.last.name;
    final stats = _UploadStats();
    final skipped = <String>[];
    await _work(() async {
      for (final item in items) {
        if (!mounted) return;
        final path = item.path;
        if (path.isEmpty) continue;
        final type = await FileSystemEntity.type(path, followLinks: true);
        if (type == FileSystemEntityType.directory) {
          final id = await _vault.createFolder(_baseName(path), parent);
          stats.folders++;
          await _uploadDirectory(Directory(path), id, stats);
        } else if (type == FileSystemEntityType.file) {
          await _stageFile(File(path), parent, stats, skipped);
        } else {
          skipped.add('${_baseName(path)}: не файл и не папка');
        }
      }
      if (!mounted) return;
      setState(() => _status = 'Отправляем файлы: ${stats.files}');
      await _sync();
      if (!mounted) return;
      final tail = stats.skipped > 0 ? ' Пропущено: ${stats.skipped}.' : '';
      _notice(
        'Добавлено в «$folderName»: файлов ${stats.files}, папок ${stats.folders}.$tail',
      );
      if (skipped.isNotEmpty) {
        final details = skipped.take(2).join('\n');
        final more = skipped.length > 2
            ? '\nИ ещё: ${skipped.length - 2}.'
            : '';
        _notice(
          'Не удалось подготовить файлов: ${skipped.length}.\n$details$more',
        );
      }
    });
  }

  String _baseName(String path) {
    final parts = path.split(RegExp(r'[\\/]'))
      ..removeWhere((part) => part.isEmpty);
    return parts.isEmpty ? path : parts.last;
  }

  Future<void> _sync() async {
    await _vault.resumeUploads();
    await _refresh();
  }

  bool _isPhoto(String name) => RegExp(
    r'\.(png|jpe?g|webp|gif|bmp)$',
    caseSensitive: false,
  ).hasMatch(name);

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
            final png = await frame.image.toByteData(
              format: ui.ImageByteFormat.png,
            );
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

  Future<void> _openEntry(VaultEntry entry) async {
    if (entry.folder) {
      _open(entry);
      return;
    }
    if (entry.photo) {
      await _work(() => _viewPhoto(entry));
      return;
    }
    await _work(() async {
      await _export(entry);
    });
  }

  /// Скачивает один файл или папку: папка сохраняется zip-архивом.
  Future<void> _saveEntry(VaultEntry entry) =>
      _work(() => _saveEntries([entry]));

  Future<void> _saveSelected() {
    final entries = _selectedEntries;
    if (entries.isEmpty) return Future<void>.value();
    return _work(() => _saveEntries(entries));
  }

  /// Сохраняет выбранные файлы и папки: одна папка или несколько файлов — архивом.
  Future<void> _saveEntries(List<VaultEntry> entries) async {
    if (entries.isEmpty) return;
    if (entries.length == 1 && !entries.first.folder) {
      if (await _export(entries.first) && mounted) _stopSelection();
      return;
    }

    final single = entries.length == 1;
    final base = single
        ? safeName(entries.first.name)
        : (_trail.isEmpty ? 'Мои файлы' : safeName(_trail.last.name));
    if (mounted) setState(() => _status = 'Собираем архив…');

    final file = await buildVaultZip(
      vault: _vault,
      all: _entries,
      selection: entries,
      onProgress: (done, total) {
        if (!mounted) return;
        setState(() => _status = 'Скачиваем файлы: $done из $total');
      },
    );

    try {
      final bytes = await file.readAsBytes();
      try {
        if (!mounted) return;
        setState(() => _status = 'Сохраняем архив…');
        final destination = await FilePicker.saveFile(
          dialogTitle: 'Сохранить архив',
          fileName: '$base.zip',
          mimeType: 'application/zip',
          bytes: bytes,
        );
        if (destination == null) return;
        final saved = destination.pathSegments.isEmpty
            ? '$base.zip'
            : destination.pathSegments.last;
        _notice(
          single ? 'Папка сохранена архивом «$saved».' : 'Сохранено: $saved',
        );
      } finally {
        wipe(bytes);
      }
    } finally {
      if (await file.exists()) await file.delete();
    }
    if (mounted) _stopSelection();
  }

  /// Сохраняет расшифрованную копию одного файла.
  /// Возвращает true, если файл записан.
  Future<bool> _export(VaultEntry entry) async {
    final bytes = await _vault.download(entry);
    try {
      if (!mounted) return false;
      final destination = await FilePicker.saveFile(
        dialogTitle: 'Сохранить расшифрованную копию',
        fileName: safeName(entry.name),
        bytes: bytes,
      );
      if (destination == null) return false;
      _notice('Копия сохранена.');
      return true;
    } finally {
      wipe(bytes);
    }
  }

  Future<void> _viewPhoto(VaultEntry entry) async {
    final bytes = await _vault.download(entry);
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
                  title: Text(
                    entry.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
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

  String _formatSize(int bytes) {
    const units = ['Б', 'КБ', 'МБ', 'ГБ', 'ТБ'];
    if (bytes < 1000) return '$bytes Б';
    var size = bytes.toDouble();
    var unit = 0;
    while (size >= 1000 && unit < units.length - 1) {
      size /= 1000;
      unit++;
    }
    final text = size
        .toStringAsFixed(2)
        .replaceFirst(RegExp(r'\.?0+$'), '')
        .replaceAll('.', ',');
    return '$text ${units[unit]}';
  }

  String _formatDate(DateTime value) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(value.day)}.${two(value.month)}.${value.year} '
        '${two(value.hour)}:${two(value.minute)}';
  }

  Widget _preview(VaultEntry entry) {
    final colors = Theme.of(context).colorScheme;
    final icon = Icon(
      entry.folder
          ? Icons.folder_outlined
          : entry.photo
          ? Icons.image_outlined
          : Icons.insert_drive_file_outlined,
      size: 38,
      color: entry.folder
          ? colors.onSecondaryContainer
          : colors.onSurfaceVariant,
    );
    final placeholder = Center(child: icon);
    if (entry.folder || !entry.hasThumb) return placeholder;
    return Padding(
      padding: const EdgeInsets.all(6),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: FutureBuilder<Uint8List>(
          future: _previews.putIfAbsent(
            entry.id,
            () => _vault.thumbnail(entry),
          ),
          builder: (context, snapshot) {
            final data = snapshot.data;
            if (data == null || data.isEmpty) return placeholder;
            return Image.memory(
              data,
              fit: BoxFit.cover,
              errorBuilder: (_, _, _) => placeholder,
            );
          },
        ),
      ),
    );
  }

  Widget _emptyState(bool searching) {
    final colors = Theme.of(context).colorScheme;
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Card(
          color: colors.surface,
          elevation: 0,
          margin: EdgeInsets.zero,
          child: Padding(
            padding: const EdgeInsets.all(32),
            child: Column(
              children: [
                Icon(
                  Icons.folder_open_outlined,
                  size: 36,
                  color: colors.primary,
                ),
                const SizedBox(height: 12),
                Text(
                  searching
                      ? 'Ничего не найдено.'
                      : _entries.isEmpty
                      ? 'Здесь появятся загруженные файлы'
                      : 'В этой папке пока пусто.',
                  textAlign: TextAlign.center,
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _breadcrumb(List<VaultEntry> trail) {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: [
          TextButton(
            onPressed: _folder == null
                ? null
                : () => setState(() {
                    _folder = null;
                    _search.clear();
                    _query = '';
                  }),
            child: const Text('Мои файлы'),
          ),
          for (final entry in trail) ...[
            const Text('/'),
            TextButton(
              onPressed: () => setState(() {
                _folder = entry.id;
                _search.clear();
                _query = '';
              }),
              child: Text(entry.name, overflow: TextOverflow.ellipsis),
            ),
          ],
        ],
      ),
    );
  }

  Widget _sortMenu() {
    const choices = <(String, _SortChoice)>[
      ('Имя (А–Я)', _SortChoice(SortField.name, true)),
      ('Имя (Я–А)', _SortChoice(SortField.name, false)),
      ('Дата (сначала новые)', _SortChoice(SortField.date, false)),
      ('Дата (сначала старые)', _SortChoice(SortField.date, true)),
      ('Размер (большие сначала)', _SortChoice(SortField.size, false)),
      ('Размер (меньшие сначала)', _SortChoice(SortField.size, true)),
    ];
    final current = _SortChoice(_sortField, _sortAsc);
    return PopupMenuButton<_SortChoice>(
      tooltip: 'Сортировка',
      icon: const Icon(Icons.sort),
      onSelected: (choice) => setState(() {
        _sortField = choice.field;
        _sortAsc = choice.ascending;
      }),
      itemBuilder: (context) => [
        for (final (label, choice) in choices)
          PopupMenuItem(
            value: choice,
            child: Row(
              children: [
                Icon(choice == current ? Icons.check : null, size: 18),
                const SizedBox(width: 8),
                Text(label),
              ],
            ),
          ),
      ],
    );
  }

  Future<void> _showActions() async {
    final action = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.create_new_folder_outlined),
              title: const Text('Создать папку'),
              onTap: () => Navigator.of(sheetContext).pop('folder'),
            ),
            ListTile(
              leading: const Icon(Icons.upload_file_outlined),
              title: const Text('Загрузить файлы'),
              onTap: () => Navigator.of(sheetContext).pop('files'),
            ),
            ListTile(
              leading: const Icon(Icons.drive_folder_upload_outlined),
              title: const Text('Загрузить папку'),
              onTap: () => Navigator.of(sheetContext).pop('tree'),
            ),
          ],
        ),
      ),
    );
    switch (action) {
      case 'folder':
        await _newFolder();
        break;
      case 'files':
        await _pickFiles();
        break;
      case 'tree':
        await _pickFolder();
        break;
    }
  }

  Widget _entryMenu(VaultEntry entry) {
    final colors = Theme.of(context).colorScheme;
    return Material(
      type: MaterialType.transparency,
      child: PopupMenuButton<String>(
        tooltip: 'Действия',
        padding: EdgeInsets.zero,
        iconSize: 18,
        icon: Container(
          padding: const EdgeInsets.all(4),
          decoration: BoxDecoration(
            color: colors.surface.withValues(alpha: 0.82),
            shape: BoxShape.circle,
          ),
          child: const Icon(Icons.more_vert, size: 18),
        ),
        onSelected: (value) {
          if (value == 'download') {
            _saveEntry(entry);
          } else if (value == 'select') {
            _startSelection(entry);
          } else if (value == 'delete') {
            _delete(entry);
          }
        },
        itemBuilder: (context) => [
          PopupMenuItem(
            value: 'download',
            child: Text(entry.folder ? 'Скачать архивом' : 'Скачать'),
          ),
          const PopupMenuItem(value: 'select', child: Text('Выбрать')),
          const PopupMenuItem(value: 'delete', child: Text('Удалить')),
        ],
      ),
    );
  }

  /// Отметка выбора поверх миниатюры.
  Widget _checkBox(VaultEntry entry) {
    final colors = Theme.of(context).colorScheme;
    final checked = _selected.contains(entry.id);
    return Material(
      color: colors.surface.withValues(alpha: 0.85),
      shape: const CircleBorder(),
      clipBehavior: Clip.antiAlias,
      child: SizedBox(
        width: 34,
        height: 34,
        child: Transform.scale(
          scale: 0.85,
          child: Checkbox(
            value: checked,
            visualDensity: VisualDensity.compact,
            materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
            onChanged: _busy ? null : (_) => _toggleSelected(entry),
          ),
        ),
      ),
    );
  }

  Widget _card(VaultEntry entry, bool searching) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final checked = _selected.contains(entry.id);
    final subtitle = searching
        ? _pathOf(entry)
        : entry.folder
        ? 'Папка'
        : '${_formatSize(entry.size)} · ${_formatDate(entry.updatedAt)}';

    return Card(
      margin: EdgeInsets.zero,
      elevation: 0,
      clipBehavior: Clip.antiAlias,
      color: checked ? colors.primaryContainer : colors.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(
          color: checked ? colors.primary : colors.outlineVariant,
          width: checked ? 2 : 1,
        ),
      ),
      child: InkWell(
        onTap: _busy
            ? null
            : () => _selecting ? _toggleSelected(entry) : _openEntry(entry),
        onLongPress: _busy || _selecting ? null : () => _startSelection(entry),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(
              height: 122,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  ColoredBox(
                    color: entry.folder
                        ? colors.secondaryContainer
                        : colors.surfaceContainerHighest,
                    child: _preview(entry),
                  ),
                  if (_selecting)
                    Positioned(top: 4, left: 4, child: _checkBox(entry))
                  else
                    Positioned(top: 4, right: 4, child: _entryMenu(entry)),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Tooltip(
                    message: entry.name,
                    // Долгое нажатие занято выбором карточки.
                    triggerMode: TooltipTriggerMode.manual,
                    child: Text(
                      entry.name,
                      style: theme.textTheme.titleSmall,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: colors.onSurfaceVariant,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _dropOverlay() {
    final colors = Theme.of(context).colorScheme;
    final folderName = _trail.isEmpty ? 'Мои файлы' : _trail.last.name;
    return Positioned.fill(
      child: IgnorePointer(
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: colors.primary.withValues(alpha: 0.10),
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: colors.primary, width: 2),
            ),
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.download_rounded, size: 44, color: colors.primary),
                  const SizedBox(height: 12),
                  Text(
                    'Отпустите, чтобы загрузить',
                    style: Theme.of(context).textTheme.titleMedium
                        ?.copyWith(fontWeight: FontWeight.w700),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'в «$folderName»',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final trail = _trail;
    final searching = _query.isNotEmpty;
    final items = _sorted(searching ? _searchResults : _children);
    final allSelected =
        items.isNotEmpty &&
        items.every((entry) => _selected.contains(entry.id));
    final title = searching
        ? 'Поиск'
        : trail.isEmpty
        ? 'Мои файлы'
        : trail.last.name;
    final textScaler = MediaQuery.textScalerOf(context);
    // Сетка выше при крупном системном шрифте, чтобы название влезало в две строки.
    final extraHeight =
        (textScaler.scale(16) - 16).clamp(0.0, 64.0).toDouble() * 2;

    return PopScope(
      canPop: _folder == null && _query.isEmpty && !_selecting,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_selecting) {
          _stopSelection();
        } else if (_query.isNotEmpty) {
          setState(() {
            _search.clear();
            _query = '';
          });
        } else {
          _up();
        }
      },
      child: DropTarget(
        // На Windows (и других десктопах) файлы и папки можно перетащить в окно.
        enable: _canDrop && !_busy,
        onDragEntered: (_) {
          if (!_dragging) setState(() => _dragging = true);
        },
        onDragExited: (_) {
          if (_dragging) setState(() => _dragging = false);
        },
        onDragDone: (details) {
          if (_dragging) setState(() => _dragging = false);
          _dropItems(details.files);
        },
        child: Stack(
          children: [
            Scaffold(
              backgroundColor: colors.surfaceContainerLow,
              appBar: AppBar(
                backgroundColor: colors.surfaceContainerLow,
                leading: _selecting
                    ? IconButton(
                        tooltip: 'Отменить выбор',
                        onPressed: _busy ? null : _stopSelection,
                        icon: const Icon(Icons.close),
                      )
                    : _folder == null
                    ? null
                    : IconButton(
                        tooltip: 'На уровень выше',
                        onPressed: _busy ? null : _up,
                        icon: const Icon(Icons.arrow_back),
                      ),
                title: Text(
                  _selecting ? 'Выбрано: ${_selected.length}' : title,
                  overflow: TextOverflow.ellipsis,
                ),
                actions: _selecting
                    ? [
                        IconButton(
                          tooltip: allSelected ? 'Снять выбор' : 'Выбрать все',
                          onPressed: _busy || items.isEmpty
                              ? null
                              : () => _toggleSelectAll(items, allSelected),
                          icon: Icon(
                            allSelected ? Icons.deselect : Icons.select_all,
                          ),
                        ),
                        IconButton(
                          tooltip: 'Скачать выбранное',
                          onPressed: _busy || _selected.isEmpty
                              ? null
                              : _saveSelected,
                          icon: const Icon(Icons.download_outlined),
                        ),
                        IconButton(
                          tooltip: 'Удалить выбранное',
                          onPressed: _busy || _selected.isEmpty
                              ? null
                              : _deleteSelected,
                          icon: const Icon(Icons.delete_outline),
                        ),
                      ]
                    : [
                        IconButton(
                          tooltip: 'Обновить',
                          onPressed: _busy ? null : () => _work(_refresh),
                          icon: const Icon(Icons.refresh),
                        ),
                        IconButton(
                          tooltip: 'Выбрать файлы',
                          onPressed: _busy ? null : _startSelection,
                          icon: const Icon(Icons.checklist),
                        ),
                        _sortMenu(),
                        PopupMenuButton<String>(
                          tooltip: 'Ещё',
                          onSelected: (value) {
                            if (value == 'sync') {
                              _work(_sync);
                            } else if (value == 'server') {
                              widget.onChangeServer?.call();
                            } else if (value == 'logout') {
                              widget.onSignOut();
                            } else if (value == 'password') {
                              _changePassword();
                            }
                          },
                          itemBuilder: (context) => [
                            const PopupMenuItem(
                              value: 'sync',
                              child: Text('Повторить загрузки'),
                            ),
                            if (widget.onChangeServer != null)
                              const PopupMenuItem(
                                value: 'server',
                                child: Text('Адрес сервера'),
                              ),
                            const PopupMenuItem(
                              value: 'password',
                              child: Text('Сменить пароль'),
                            ),
                            const PopupMenuItem(
                              value: 'logout',
                              child: Text('Выйти'),
                            ),
                          ],
                        ),
                      ],
              ),
              floatingActionButton: _selecting
                  ? FloatingActionButton.extended(
                      onPressed: _busy || _selected.isEmpty
                          ? null
                          : _saveSelected,
                      icon: const Icon(Icons.download),
                      label: Text('Скачать (${_selected.length})'),
                    )
                  : FloatingActionButton.extended(
                      onPressed: _busy ? null : _showActions,
                      icon: const Icon(Icons.add),
                      label: const Text('Добавить'),
                    ),
              body: SafeArea(
                top: false,
                child: Column(
                  children: [
                    if (_busy) const LinearProgressIndicator(minHeight: 2),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          TextField(
                            controller: _search,
                            onChanged: (value) => setState(
                              () => _query = value.trim().toLowerCase(),
                            ),
                            decoration: InputDecoration(
                              hintText: 'Поиск по файлам и папкам',
                              prefixIcon: const Icon(Icons.search),
                              suffixIcon: _query.isEmpty
                                  ? null
                                  : IconButton(
                                      tooltip: 'Очистить',
                                      icon: const Icon(Icons.close),
                                      onPressed: () {
                                        _search.clear();
                                        setState(() => _query = '');
                                      },
                                    ),
                              isDense: true,
                              filled: true,
                              fillColor: colors.surface,
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(14),
                                borderSide: BorderSide(
                                  color: colors.outlineVariant,
                                ),
                              ),
                              enabledBorder: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(14),
                                borderSide: BorderSide(
                                  color: colors.outlineVariant,
                                ),
                              ),
                            ),
                          ),
                          if (!searching) _breadcrumb(trail),
                          if (_status != null)
                            Padding(
                              padding: const EdgeInsets.only(bottom: 4),
                              child: Text(
                                _status!,
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: colors.onSurfaceVariant,
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                    Expanded(
                      child: items.isEmpty
                          ? _emptyState(searching)
                          : RefreshIndicator(
                              onRefresh: () => _work(_refresh),
                              child: GridView.builder(
                                padding: const EdgeInsets.fromLTRB(
                                  12,
                                  4,
                                  12,
                                  96,
                                ),
                                gridDelegate:
                                    SliverGridDelegateWithMaxCrossAxisExtent(
                                      maxCrossAxisExtent: 210,
                                      crossAxisSpacing: 12,
                                      mainAxisSpacing: 12,
                                      mainAxisExtent: 210 + extraHeight,
                                    ),
                                itemCount: items.length,
                                itemBuilder: (context, index) =>
                                    _card(items[index], searching),
                              ),
                            ),
                    ),
                  ],
                ),
              ),
            ),
            if (_dragging) _dropOverlay(),
          ],
        ),
      ),
    );
  }
}
