# Сборка BeamJoy Overlay

## Закреплённая база

Пакет собирается поверх официального исходного архива `BeamJoy-Revived v2.0.1`, закреплённого в [scripts/upstream-compatibility.json](../scripts/upstream-compatibility.json) (подробности и ограничения проверки — в [COMPATIBILITY.md](COMPATIBILITY.md)). Полное дерево upstream в репозиторий не добавляется; штатный updater, `BeamJoyData`, серверная конфигурация и сторонние моды сборщиком не затрагиваются.

## Проверка сборщика и установщика на fixture

Из корня репозитория:

```powershell
python -B tests\test_build_overlay.py
pwsh -NoProfile -File .\tests\deploy_overlay_regression.ps1
```

Обе команды работают только во временных каталогах, не обращаются к сети и не трогают рабочий сервер.

## Локальная production-сборка

Значения `--archive-url`, `--archive-sha256` и `--overlay-commit` берутся из [scripts/upstream-compatibility.json](../scripts/upstream-compatibility.json):

```powershell
$compat = Get-Content .\scripts\upstream-compatibility.json -Raw | ConvertFrom-Json
python -B scripts\build_overlay.py `
  --archive-url $compat.archive_url `
  --archive-sha256 $compat.archive_sha256 `
  --compatibility-manifest scripts\upstream-compatibility.json `
  --overlay-commit $compat.compatible_overlay_commit `
  --output-dir artifacts\v2.0.1
```

Сборщик скачивает только URL закреплённого коммита, проверяет SHA-256 архива, накладывает `BeamJoyClient/` и `BeamJoyServer/`, отказывает при изменении или пропаже upstream-файлов вне этих каталогов и создаёт `BeamJoy-Overlay.zip` вместе с `BeamJoy-Overlay.manifest.json`.

### Структура готового архива

```text
Client/BJ.zip                    # содержимое BeamJoyClient в корне ZIP
Server/BeamJoyServer/            # наложенный BeamJoyServer
Server/BeamJoyServerHooks/       # оригинальные hooks из upstream
LICENSE / NOTICE / ...           # корневые файлы лицензии из upstream
```

Архив пакуется с фиксированными метками времени и отсортированными путями для воспроизводимости. Сборщик сверяет список файлов `BeamJoyClient/` и `BeamJoyServer/` с Git commit. Для каждого файла он сначала сравнивает байты рабочего дерева с Git blob. Если байты различаются, сборщик применяет к прочитанным байтам clean-фильтры Git для этого пути и сверяет полученный идентификатор blob с коммитом. Это учитывает преобразования `core.autocrlf` при checkout. В пакет идут байты из проверенного коммита, в том числе исходные CRLF и бинарные данные. Манифест хранит отдельно проверенный `overlay_commit` и его Git `overlay_tree`, upstream commit и SHA-256, метки `buildversion`, список добавленных/заменённых файлов и SHA-256 каждого файла и итогового ZIP.

`overlay_content_sha256` строится по логическому составу готового пакета: клиентские файлы под `Client/BJ.zip/`, серверные файлы под `Server/BeamJoyServer/`, hooks под `Server/BeamJoyServerHooks/` и корневые файлы лицензий. Канонический компактный UTF-8 JSON содержит отсортированные POSIX-пути и SHA-256 байтов каждого файла; учитывается содержимое, а не ZIP-контейнер, timestamps или абсолютные пути. Исключаются только два генерируемых маркера `overlaybuild`, поэтому digest не зависит от ZIP, в который записан сам digest. Значения из исходного overlay не используются. Полный digest записывается в оба маркера и манифест. Байты каждого маркера строго равны 64 lowercase ASCII hex-символам и одному LF (`0A`), без BOM, пробелов и иных завершающих байтов. Клиент и сервер открывают маркеры в бинарном режиме и проверяют этот формат побайтно. Клиент и сервер выводят первые 12 символов digest при загрузке, а установщик сверяет маркеры с манифестом и друг с другом.

## Сборка через GitHub Actions

Workflow [overlay-package.yml](../.github/workflows/overlay-package.yml):
- на PR и push в `development` / `main` выполняет fixture-проверки сборки (Ubuntu) и установки/отката (Windows);
- при ручном запуске `workflow_dispatch` в режиме `production` (разрешён только с ветки `main`) сверяет `BeamJoyClient/` и `BeamJoyServer/` с `compatible_overlay_commit`, проверяет официальный архив по SHA-256 и загружает `BeamJoy-Overlay.zip` и манифест как artifact на 14 дней.

Workflow не публикует GitHub Release и не запускает установку на сервер. Порядок ручной установки и отката описан в [DEPLOY.md](DEPLOY.md).
