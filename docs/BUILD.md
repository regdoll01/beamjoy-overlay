# Сборка BeamJoy Overlay

## Закреплённая база

[Manifest базы](../scripts/upstream-compatibility.json) · [Сборщик](../scripts/build_overlay.py) · [Совместимость](COMPATIBILITY.md) · [Установка и откат](DEPLOY.md). Реальный пакет — только по разрешению владельца.

## Проверка сборщика и установщика на fixture

Из корня репозитория, PowerShell 7:

```powershell
python -B tests\test_build_overlay.py
pwsh -NoProfile -File .\tests\deploy_overlay_regression.ps1
```

Fixture: временные каталоги, без сети и рабочего сервера, не целевой пакет.

## Локальная тестовая сборка

По [постоянному разрешению владельца](DEPLOY.md#постоянное-разрешение-на-тестовый-сервер): чистый отдельный worktree, `git fetch origin`, сверка `git status` и HEAD с `origin/development`; расхождение или неизвестная provenance — BLOCKED. Метаданные test-only manifest ссылаются на разрешение в целевом commit.
```powershell
$sha = git rev-parse HEAD
$tree = git rev-parse "$sha^{tree}"
$compat = Get-Content .\scripts\upstream-compatibility.json -Raw | ConvertFrom-Json
$compat.compatible_overlay_commit = $sha
$compat.evidence_url = "https://github.com/regdoll01/beamjoy-overlay/blob/$sha/docs/DEPLOY.md#постоянное-разрешение-на-тестовый-сервер"
$compat.confirmed_by = 'regdoll01'
$compat.confirmed_at = '2026-12-14'
New-Item -ItemType Directory -Force .local | Out-Null
$manifest = ".local/test-compatibility-$sha.json"
$compat | ConvertTo-Json | Set-Content -Encoding utf8NoBOM $manifest
$out = ".local/artifacts/$sha"
```
Upstream commit/URL/SHA и schema/status неизменны. `confirmed` нужен валидатору; здесь это разрешение test-only, не production-совместимость. Не меняй production manifest и не коммить локальный. Общая команда ниже; сверь выходные commit/tree с `$sha`/`$tree`.

## Локальная production-сборка

По отдельному разрешению, основной manifest и соответствующее игровое дерево:
```powershell
$manifest = 'scripts/upstream-compatibility.json'
$compat = Get-Content $manifest -Raw | ConvertFrom-Json
$sha = $compat.compatible_overlay_commit
$out = 'artifacts/v2.0.1'
```
Общая команда (не смешивай параметры):
```powershell
python -B scripts\build_overlay.py --archive-url $compat.archive_url --archive-sha256 $compat.archive_sha256 --compatibility-manifest $manifest --overlay-commit $sha --output-dir $out
```

### Структура готового архива

- `BeamJoy-Overlay.zip`: `Client/BJ.zip` (содержимое BeamJoyClient в корне ZIP), `Server/BeamJoyServer/`, оригинальные `Server/BeamJoyServerHooks/` и корневые лицензии/уведомления. Overlay только в двух игровых каталогах, без удаления upstream-файлов; остальная база, updater, данные, конфиги и сторонние моды неизменны.
- `BeamJoy-Overlay.manifest.json`: commit/tree overlay отдельно, upstream commit/SHA, buildversion, изменения и хеши файлов/ZIP. Сверка состава и байтов с Git (clean-фильтры); в ZIP — проверенные blob-байты, включая CRLF/бинарные, детерминированные пути/timestamps.
- `overlay_content_sha256`: SHA-256 канонического компактного UTF-8 JSON (`ensure_ascii=False`, `separators=(",", ":")`) массива пар `[POSIX-путь, SHA-256 байтов]`, отсортированных по пути, для всех логических файлов (клиент `Client/BJ.zip/`, сервер, hooks, лицензии), кроме генерируемых `overlaybuild` и `overlayversion`; независимо от ZIP/timestamps/абсолютных путей. Оба `overlaybuild`: ровно 64 lowercase ASCII hex + LF без BOM; оба `overlayversion`: версия из `VERSION` + LF без BOM. Логи клиента/сервера показывают версию и первые 12 символов хеша.
- Сверь состав, commit/tree, upstream SHA, `package_sha256`, хеши файлов, пересчитанный digest и оба маркера с manifest; расхождение — BLOCKED. Без обхода проверок/подмены маркеров. В игре — установленные хеши и оба стартовых лога.

## Сборка через GitHub Actions

[overlay-package.yml](../.github/workflows/overlay-package.yml): PR/push в development/main — Ubuntu build fixture и Windows deploy fixture. Production — только ручной `workflow_dispatch` с main, `build_mode=production`, основной manifest и его точные URL/SHA; игровой код должен совпасть с подтверждённым commit. Artifact ZIP + manifest на 14 дней; без Release и деплоя.

## Подготовка выпуска для main

После принятия изменений в `development` запусти `python -B scripts/prepare_main_tree.py` для просмотра состава. Команда с `--apply --output .local/main-release-tree` создаёт отдельное дерево из зафиксированной `development` без внутренних документов и правил агентов (`.agents/`, `docs/`, `AGENTS.md`, `CLAUDE.md`), служебных скриптов/тестов (`task.py`, `prepare_main_tree.py`, `Session-Control.ps1`), ручных HTML-харнессов и агентских шаблонов GitHub. Существующий каталог не перезаписывается. Проверь в нём `python -B scripts/check.py --require-node --require-luajit`, затем обнови `main` через отдельный коммит/PR. Ветку `main` обратно в `development` не сливай.
