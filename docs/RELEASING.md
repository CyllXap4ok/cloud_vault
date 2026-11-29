# Как выпустить релиз

Релизные файлы (APK, exe, серверный набор) в git не хранятся: для них есть
`.gitignore`, а сами файлы прикрепляются к GitHub Release.

## 1. Подготовка

1. Версия в `vault-cloud/vault_client/pubspec.yaml` (`version: 0.0.1+1`) —
   она попадает в имя версии APK и в свойства exe.
2. Запись в `CHANGELOG.md` для этой версии.
3. Чистое дерево: `git status` не должен показывать изменений в коде.
4. Тесты и анализатор проходят:

```powershell
cd vault-cloud\vault_client
flutter analyze
flutter test
```

## 2. Сборка артефактов

```powershell
.\tools\make-release.ps1 -Version 0.0.1 -Server http://192.168.0.194:8080
```

Скрипт соберёт Windows-клиент и APK (для APK нужны `make`/`cmp`/`diff` из
MSYS2 или Git Bash — он сам добавляет их в `PATH`), пересоберёт переносимый
серверный набор и сложит в `dist\release\0.0.1`:

| Файл | Что внутри |
|------|------------|
| `PVault-0.0.1-Windows-x64.zip` | папка релизной сборки клиента (`PVault.exe`, dll, `data\`) |
| `PVault-0.0.1-android.apk` | APK для Android |
| `PVault-0.0.1-Server.zip` | `images.tar` с образами, `compose.yaml`, `server\`, скрипты, `.env`, инструкция |
| `SHA256SUMS.txt` | контрольные суммы этих файлов |

Если клиент уже собран и пересобирать не нужно: `-SkipBuild`.

## 3. Тег и публикация

```powershell
git tag -a v0.0.1 -m "Сейф Облако 0.0.1"
git push repo v0.0.1
git push repo master
```

Через [GitHub CLI](https://cli.github.com/) (если установлен):

```powershell
gh release create v0.0.1 `
  "dist\release\0.0.1\PVault-0.0.1-Windows-x64.zip" `
  "dist\release\0.0.1\PVault-0.0.1-android.apk" `
  "dist\release\0.0.1\PVault-0.0.1-Server.zip" `
  "dist\release\0.0.1\SHA256SUMS.txt" `
  --title "Сейф Облако 0.0.1" --notes-file CHANGELOG.md
```

Без gh — скриптом репозитория (токен берётся из `GITHUB_TOKEN` или из
хранилища учётных данных git):

```powershell
.\tools\publish-release.ps1 -Version 0.0.1
```

Скрипт создаст релиз для тега `v0.0.1`, загрузит все файлы из
`dist\release\0.0.1` (с `-Draft` — черновиком) и обновит уже существующий
релиз, если его запустить повторно.

Или вручную: Releases → «Draft a new release» → выбрать тег `v0.0.1` →
перетащить четыре файла из `dist\release\0.0.1` → опубликовать.

## 4. После релиза

* Проверить, что ссылки в README (`Releases`) ведут на новую версию.
* Обновить `CHANGELOG.md` заголовком следующей версии.
* Напомнить в тексте релиза про два правила: `ALLOW_SIGNUP=0` после регистрации
  и сохранение ключа восстановления.
