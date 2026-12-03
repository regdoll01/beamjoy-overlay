# Сборка BeamJoy с overlay

## Закреплённая база

Проект собирается только поверх официального исходного архива BeamJoy-Revived v2.0.1, commit `e4dee2d90e65fca9e7c30addc1709fcc6f3c5397`. SHA-256 архива: `f118b5f8bd03481b222cfa13834397fb1a5acc66f44937f889e1bb79eaa27afa`. Владелец подтвердил upstream builds 2752/2478. Подробное сравнение overlay с точной базой и пределы проверки записаны в [отчёте совместимости](COMPATIBILITY.md) и [SOURCE_NOTES.md](../SOURCE_NOTES.md).

Client/server buildversion overlay `2793/2511` были вручную изменены владельцем и не использовались как признак исходной ревизии. В пакете они остаются обозначениями самого overlay; manifest сохраняет эти значения отдельно от точного upstream commit/hash.

Совместимость кода с v2.0.1 подтверждена статически. Это разрешает упаковку, но не означает приёмку в игре: Issues #8/#9 требуют отдельной проверки на BeamNG/BeamMP. Исходная база остаётся неизменённой. Штатный updater, его команды и источник обновления не изменяются.

## Fixture проверки

Из корня репозитория:

```powershell
python tests/test_build_overlay.py
pwsh -NoProfile -File .\tests\deploy_overlay_regression.ps1
```

Первая команда создаёт временное upstream дерево и проверяет наложение новых/заменённых файлов, сохранение остальных файлов, hooks и лицензии, структуру ZIP, хеши, отказ для неверной базы и опасного архива. Вторая проверяет dry-run, установку и откат на временной копии Resources, валидацию путей/архива и блокировку параллельного запуска. Ни один fixture не обращается к игровому серверу.

## Локальная production-сборка

Manifest `scripts/upstream-compatibility.json` закрепляет официальный архив и commit overlay, на runtime-деревьях которого выполнен аудит совместимости. Собери пакет командой:

```powershell
python scripts/build_overlay.py `
  --archive-url https://github.com/foodcache3/BeamJoy-Revived/archive/e4dee2d90e65fca9e7c30addc1709fcc6f3c5397.zip `
  --archive-sha256 f118b5f8bd03481b222cfa13834397fb1a5acc66f44937f889e1bb79eaa27afa `
  --compatibility-manifest scripts/upstream-compatibility.json `
  --overlay-commit 9cf68d648f4549fb579fb67a4a1caf18b36a18cab5e0f6488efc479558849885 `
  --output-dir artifacts/v2.0.1
```

Скрипт скачивает только URL commit из manifest, проверяет SHA-256, применяет `BeamJoyClient/` и `BeamJoyServer/`, отказывает при удалении или изменении upstream-файлов вне этих каталогов и строит `BeamJoy-Overlay.zip` с `BeamJoy-Overlay.manifest.json`. Полное дерево upstream не попадает в репозиторий.

Архив имеет структуру:

```text
Client/BJ.zip                    # содержимое BeamJoyClient в корне ZIP
Server/BeamJoyServer/            # наложенный BeamJoyServer
Server/BeamJoyServerHooks/       # оригинальные hooks
LICENSE / NOTICE / ...           # корневые upstream-файлы лицензии, если есть
```

Manifest содержит upstream commit и SHA-256, commit исходного overlay-кода, build labels overlay, список новых/заменённых файлов, количество сохранённых upstream-файлов, все package file hashes и SHA-256 готового ZIP. ZIP создаётся с фиксированными timestamps и сортированными путями для повторяемой упаковки.

## GitHub Actions

Workflow `Overlay package` запускает fixture-проверки на pull request и push в `main`. Его ручной режим `fixture` запускает те же проверки, а `production` разрешён только с `main` после review manifest. Production job загружает указанный commit из manifest, сверяет с ним содержимое `BeamJoyClient/` и `BeamJoyServer/`, проверяет официальный архивный URL и SHA-256 и публикует ZIP/manifest как Actions artifact на 14 дней. Workflow не создаёт Release, не содержит игровую базу в Git и не запускает deploy.

## Формат и границы

Формат установки сверялся по официальной структуре BeamJoy-пакетов согласно Issue #25. Более новые upstream API или игровой код не переносились. Workflow и локальная сборка используют только закреплённый v2.0.1. Ни сборщик, ни install/rollback script не читают или не меняют `BeamJoyData`, серверную конфигурацию, таблицы лидербордов, арены, сторонние моды или штатный updater. Локальная установка описана отдельно в [DEPLOY.md](DEPLOY.md); фактический live deploy в эту задачу не входит.
