# Сборка BeamJoy Overlay

## Закреплённая база

Используй [scripts/upstream-compatibility.json](../scripts/upstream-compatibility.json) и штатный [build_overlay.py](../scripts/build_overlay.py). База и границы совместимости — [COMPATIBILITY.md](COMPATIBILITY.md). Реальный пакет собирай только по разрешению владельца; установка и откат — [DEPLOY.md](DEPLOY.md).

## Проверка сборщика и установщика на fixture

Из корня репозитория, PowerShell 7:

```powershell
python -B tests\test_build_overlay.py
pwsh -NoProfile -File .\tests\deploy_overlay_regression.ps1
```

Fixture работают во временных каталогах без сети и рабочего сервера; это не целевой пакет.

## Локальная тестовая сборка

Только в пределах [разрешения владельца на тестовую среду](https://github.com/regdoll01/beamjoy-overlay/issues/47). В чистом отдельном worktree после `git fetch origin` сверь `git status`, HEAD и `origin/development`; при расхождении или неизвестной provenance — BLOCKED. Задай `$permissionDate` (YYYY-MM-DD) из действующего разрешения владельца. Не меняй production manifest.
```powershell
$sha = git rev-parse HEAD
$tree = git rev-parse "$sha^{tree}"
$compat = Get-Content .\scripts\upstream-compatibility.json -Raw | ConvertFrom-Json
$compat.compatible_overlay_commit = $sha
$compat.evidence_url = 'https://github.com/regdoll01/beamjoy-overlay/issues/47'
$compat.confirmed_by = 'regdoll01'
$compat.confirmed_at = $permissionDate
New-Item -ItemType Directory -Force .local | Out-Null
$manifest = ".local/test-compatibility-$sha.json"
$compat | ConvertTo-Json | Set-Content -Encoding utf8NoBOM $manifest
$out = ".local/artifacts/$sha"
```
Сохраняются закреплённый upstream, его URL/SHA-256 и schema/status: `confirmed` требуется валидатором, но здесь означает только разрешение test-only, не production-совместимость. Не коммить локальный manifest. Выполни общую команду ниже; сверь `overlay_commit` с $sha и `overlay_tree` с $tree в выходном манифесте.

## Локальная production-сборка

Только по отдельному разрешению владельца, с основным manifest и соответствующим ему игровым деревом:
```powershell
$manifest = 'scripts/upstream-compatibility.json'
$compat = Get-Content $manifest -Raw | ConvertFrom-Json
$sha = $compat.compatible_overlay_commit
$out = 'artifacts/v2.0.1'
```
Общая команда для выбранного выше manifest (не смешивай параметры):
```powershell
python -B scripts\build_overlay.py --archive-url $compat.archive_url --archive-sha256 $compat.archive_sha256 --compatibility-manifest $manifest --overlay-commit $sha --output-dir $out
```

### Структура готового архива

- `BeamJoy-Overlay.zip`: `Client/BJ.zip` (содержимое BeamJoyClient в корне ZIP), `Server/BeamJoyServer/`, оригинальные `Server/BeamJoyServerHooks/` и корневые лицензии/уведомления. Накладываются только два игровых каталога; upstream-файлы не удаляются, остальные файлы базы не меняются. Updater, данные, конфиги и сторонние моды не затрагиваются.
- `BeamJoy-Overlay.manifest.json`: отдельные commit/tree overlay, upstream commit/SHA-256, buildversion, добавления/замены, хеши файлов и ZIP. Сборщик сверяет рабочие файлы с Git (учитывая clean-фильтры), упаковывает проверенные blob-байты, включая CRLF и бинарные данные; пути и timestamps ZIP детерминированы.
- `overlay_content_sha256`: SHA-256 канонического компактного UTF-8 JSON (`ensure_ascii=False`, `separators=(",", ":")`) массива пар `[POSIX-путь, SHA-256 байтов]`, отсортированных по пути, для всех логических файлов пакета (клиент под `Client/BJ.zip/`, сервер, hooks, лицензии), кроме двух генерируемых `overlaybuild`. Не зависит от ZIP-контейнера, timestamps или абсолютных путей. Оба маркера: ровно 64 lowercase ASCII hex + LF, без BOM; клиент/сервер логируют первые 12 символов.
- Перед использованием сверяй состав, commit/tree, upstream SHA, `package_sha256`, хеши файлов, пересчитанный digest и оба полных маркера с манифестом; несовпадение — BLOCKED. Не обходи проверки и не подменяй маркеры. Для игры дополнительно проверь установленные хеши и оба стартовых лога.

## Сборка через GitHub Actions

[overlay-package.yml](../.github/workflows/overlay-package.yml): PR/push в development/main — Ubuntu build fixture и Windows deploy fixture. Production — только ручной `workflow_dispatch` с main, `build_mode=production`, основной manifest и его точные URL/SHA; игровой код должен совпасть с подтверждённым commit. Artifact ZIP + manifest на 14 дней; без Release и деплоя.
