import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:path_provider/path_provider.dart';

import 'vault.dart';

/// Имя, пригодное для файловой системы и zip-архива.
String safeName(String name) {
  final cleaned = name
      .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1f]'), '_')
      .replaceFirst(RegExp(r'[. ]+$'), '')
      .trim();
  return cleaned.isEmpty ? 'файл' : cleaned;
}

/// Одно имя в пределах папки архива не должно повторяться.
String _unique(String name, Set<String> used) {
  if (used.add(name.toLowerCase())) return name;
  final dot = name.lastIndexOf('.');
  final base = dot > 0 ? name.substring(0, dot) : name;
  final ext = dot > 0 ? name.substring(dot) : '';
  for (var i = 2; ; i++) {
    final candidate = '$base ($i)$ext';
    if (used.add(candidate.toLowerCase())) return candidate;
  }
}

class _Plan {
  final folders = <String>[];
  final files = <(String, VaultEntry)>[];
}

/// Убирает из выбора то, что уже войдёт в выбранную папку
/// (например, файл, отмеченный внутри отмеченной папки).
List<VaultEntry> topLevelOnly(
  List<VaultEntry> selection,
  List<VaultEntry> all,
) {
  final parentOf = {for (final entry in all) entry.id: entry.parent};
  final selectedFolders = {
    for (final entry in selection)
      if (entry.folder) entry.id,
  };
  if (selectedFolders.isEmpty) return selection;

  return selection
      .where((entry) {
        var parent = parentOf[entry.id];
        var guard = 0;
        while (parent != null && guard++ < 1000) {
          if (selectedFolders.contains(parent)) return false;
          parent = parentOf[parent];
        }
        return true;
      })
      .toList(growable: false);
}

void _walk(VaultEntry folder, String path, List<VaultEntry> all, _Plan plan) {
  plan.folders.add('$path/');
  final used = <String>{};
  final children =
      all.where((entry) => entry.parent == folder.id).toList(growable: false)
        ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
  for (final child in children) {
    final name = _unique(safeName(child.name), used);
    if (child.folder) {
      _walk(child, '$path/$name', all, plan);
    } else {
      plan.files.add(('$path/$name', child));
    }
  }
}

_Plan _planFor(List<VaultEntry> selection, List<VaultEntry> all) {
  final plan = _Plan();
  final used = <String>{};
  for (final entry in topLevelOnly(selection, all)) {
    final name = _unique(safeName(entry.name), used);
    if (entry.folder) {
      _walk(entry, name, all, plan);
    } else {
      plan.files.add((name, entry));
    }
  }
  return plan;
}

/// Порядок удаления: сначала содержимое папок, потом сами папки.
/// Иначе сервер останется с объектами, у которых удалён родитель.
List<VaultEntry> deleteOrder(List<VaultEntry> selection, List<VaultEntry> all) {
  final seen = <String>{};
  final order = <VaultEntry>[];

  void walk(VaultEntry entry) {
    if (!seen.add(entry.id)) return;
    for (final child in all.where((item) => item.parent == entry.id)) {
      walk(child);
    }
    order.add(entry);
  }

  for (final root in topLevelOnly(selection, all)) {
    walk(root);
  }
  return order;
}

/// Расшифровывает выбранные файлы и папки в zip-архив во временной папке.
///
/// Файлы скачиваются по одному, поэтому память занята не всем архивом сразу.
Future<File> buildVaultZip({
  required Vault vault,
  required List<VaultEntry> all,
  required List<VaultEntry> selection,
  Directory? directory,
  void Function(int done, int total)? onProgress,
}) async {
  final plan = _planFor(selection, all);
  if (plan.files.isEmpty && plan.folders.isEmpty) {
    throw const VaultError('Нечего скачивать: выбранные папки пусты.');
  }

  final temp = directory ?? await getTemporaryDirectory();
  final dir = Directory('${temp.path}/vault-export');
  await dir.create(recursive: true);
  final file = File('${dir.path}/${DateTime.now().microsecondsSinceEpoch}.zip');

  final encoder = ZipFileEncoder();
  encoder.create(file.path);
  var closed = false;
  try {
    for (final folder in plan.folders) {
      encoder.addArchiveFile(ArchiveFile.directory(folder));
    }

    var done = 0;
    onProgress?.call(done, plan.files.length);
    for (final (path, entry) in plan.files) {
      final bytes = await vault.download(entry);
      try {
        final item = ArchiveFile.stream(path, InputMemoryStream(bytes));
        item.lastModTime = entry.updatedAt.millisecondsSinceEpoch ~/ 1000;
        // Содержимое пишется в архив сразу, поэтому буфер можно обнулять.
        encoder.addArchiveFile(item);
      } finally {
        wipe(bytes);
      }
      done++;
      onProgress?.call(done, plan.files.length);
    }

    await encoder.close();
    closed = true;
    return file;
  } catch (_) {
    if (!closed) {
      try {
        await encoder.close();
      } catch (_) {
        // Архив всё равно удаляется ниже.
      }
    }
    if (await file.exists()) await file.delete();
    rethrow;
  }
}
