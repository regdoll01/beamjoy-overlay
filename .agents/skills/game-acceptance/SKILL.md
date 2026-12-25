---
name: game-acceptance
description: >-
  Подготовка локального тестового стенда BeamMP (127.0.0.1:30814) и проведение
  игровой приёмки BeamJoy Overlay в BeamNG.drive / BeamMP. Используй при
  деплое на тестовый сервер, запуске или проверке клиента/сервера через
  Session-Control.ps1, проверке overlaybuild и прогоне игровых сценариев.
---

# Игровая приёмка и стенд BeamMP

Первоисточники: [docs/game-acceptance/launch-and-connect.md](../../../docs/game-acceptance/launch-and-connect.md), [docs/DEPLOY.md](../../../docs/DEPLOY.md), [docs/verification.md](../../../docs/verification.md), [docs/BUILD.md](../../../docs/BUILD.md), [scripts/Session-Control.ps1](../../../scripts/Session-Control.ps1).

## Перед стартом

1. Работай только в границах постоянного разрешения владельца (`127.0.0.1:30814`, пути берутся из `.project-local/test-server.json` корневого checkout `development`). Нет файла, ключа или подтверждения путей — немедленный `BLOCKED`; пути не угадывай.
2. Сверь целевой `commit`/`tree`, test-only manifest и `package_sha256` перед деплоем ([docs/BUILD.md](../../../docs/BUILD.md)). Расхождение или неизвестное происхождение сборки — `BLOCKED`.
3. Помни про два этапа: сначала готовность стенда (`READY` / `Verify`), затем игровые сценарии.

## Управление стендом (`Session-Control.ps1`, PowerShell 7)

- **Полный цикл (деплой + сервер + клиент + автоподключение + Verify):**
  ```powershell
  pwsh -NoProfile -File .\scripts\Session-Control.ps1 -Mode Full `
    -ArtifactPath <zip> -ManifestPath <manifest.json> `
    -AutoConnect -GuestLogin -CheckCef -Json
  ```
- **Только сервер** (клиент не перезапускается): `-Mode ServerOnly` с `-ArtifactPath` и `-ManifestPath`.
- **Только проверка готовности** (ничего не перезапускает):
  ```powershell
  pwsh -NoProfile -File .\scripts\Session-Control.ps1 -Mode Verify -ManifestPath <manifest.json> -Json
  ```
- По умолчанию используется Vulkan (`-gfx vk`); переключение на D3D11 — только явным `-Renderer dx11`.
- `-ClearCache` допустим при смене сборки без подтверждения владельца, но **запрещён вместе с `-NoKillClient`**.

## Правила ожидания и проверки

- **Холодный старт BeamNG.drive (особенно с Vulkan и после `-ClearCache`) занимает 30–180 секунд.** Задавай таймаут вызова 180–240 с и не убивай `BeamMP-Launcher.exe` / `BeamNG.drive*`, пока идёт загрузка.
- Если внешний инструмент оборвал ожидание по таймауту — **не перезапускай** `-Mode Full` / `-Mode Launch` поверх живого клиента; сначала проверь состояние через `-Mode Verify -Json`.
- Статус `READY` выдавай только при подтверждённых: `Server.log`, `beamng.log` (ожидаемый рендерер), обоих полных `overlaybuild` (совпадающих с manifest) и подключении клиента к `127.0.0.1:30814`.
- При `overlay unknown`, ошибке `BeamJoyServerHooks plugin not found` или расхождении хешей — немедленный `BLOCKED`.

## Игровые сценарии и отчёт

- Сценарии и матрицы проверок бери из целевой Issue и [docs/verification.md](../../../docs/verification.md).
- Перед входом в лобби режима с машиной создай и зарегистрируй машину.
- Один реальный клиент **не доказывает** мультиплеер — честно отмечай число клиентов.
- По каждому пункту плана фиксируй `PASS` / `FAIL` / `BLOCKED` / `NOT RUN`, ожидание и факт, точный `commit`/`tree`, ID сборки и обезличенные доказательства. При блокере останавливай затронутые сценарии, а непрогнанные помечай `NOT RUN` с причиной.

## Ограничения

- Не трогай production, другие серверы, `BeamJoyData`, конфиги сервера, сторонние моды, системные/сетевые настройки и секреты.
- Не публикуй в GitHub локальные домашние пути, токены и конфиги.
- Никогда не подменяй маркеры и не выдавай офлайн-тесты/моки за живую игровую приёмку.
