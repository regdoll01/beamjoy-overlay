---
name: release-main
description: >-
  Процедура выпуска чистого публичного дерева из development в main для
  BeamJoy Overlay. Используй, когда владелец прямо просит подготовить релиз,
  синхронизировать main из development или проверить готовность ветки main
  к выпуску и production-сборке.
---

# Выпуск в `main`

Первоисточники: [docs/BUILD.md](../../../docs/BUILD.md), [docs/workflow.md](../../../docs/workflow.md), [scripts/prepare_main_tree.py](../../../scripts/prepare_main_tree.py), [scripts/upstream-compatibility.json](../../../scripts/upstream-compatibility.json).

Выпуск, публикация релиза, создание тега и изменения защиты веток выполняются **только по прямой просьбе владельца**.

## Шаги

1. **Проверить базу (`development`):**
   - `git fetch origin --prune`, убедиться, что рабочее дерево чистое и `HEAD` совпадает с `origin/development`.
   - Проверить Git-автора: `git config --get user.name` и `git config --get user.email` — не должно быть тестовой заглушки.
   - Убедиться, что нет незакрытых блокеров и целевых открытых PR для этого выпуска.

2. **Проверить метаданные выпуска в `development`:**
   - [VERSION](../../../VERSION) содержит актуальный номер версии (LF, без BOM).
   - [CHANGELOG.md](../../../CHANGELOG.md): нужные пункты перенесены из `## [Unreleased]` в секцию выпускаемой версии.
   - [upstream-compatibility.json](../../../scripts/upstream-compatibility.json): поле `compatible_overlay_commit` указывает на подтверждённый коммит с тем же игровым кодом (`BeamJoyClient/`, `BeamJoyServer/`), что и выпускаемая `development`; `evidence_url` не ведёт на временную ветку.

3. **Подготовить и проверить чистое дерево для `main`:**
   - Просмотр состава (dry-run):
     ```powershell
     python -B scripts/prepare_main_tree.py --ref origin/development
     ```
     Скрипт сам упадёт, если `BeamJoyClient/` или `BeamJoyServer/` расходятся с `compatible_overlay_commit`.
   - Выгрузка во временный каталог под `.local/`:
     ```powershell
     python -B scripts/prepare_main_tree.py --ref origin/development --apply --output .local/main-release-tree
     ```
   - Полная строгая проверка внутри выгруженного дерева:
     ```powershell
     python -B scripts/check.py --require-node --require-luajit
     ```
   - Убедиться, что внутренние файлы (`docs/`, `AGENTS.md`, `CLAUDE.md`, `.agents/`, `scripts/task.py`, `scripts/prepare_main_tree.py`, `scripts/Session-Control.ps1`, `tests/manual/`, шаблоны GitHub) не попали в дерево.

4. **Обновить `main`:**
   - Синхронизировать проверенное содержимое в отдельный worktree ветки `main` (не трогая корневой checkout `development`), проверить `git status`, `git diff --stat`, `git diff --check`.
   - Закоммитить явными путями и отправить в `origin/main` без `--force`.
   - Ветку `main` обратно в `development` не сливать.
   - Удалить временный каталог `.local/main-release-tree` и временный worktree штатным `git worktree remove`.

5. **Подтвердить CI и честно зафиксировать статус:**
   - Дождаться зелёных `Overlay regression checks` и `Overlay package` на новом коммите `main`.
   - Для production-пакета через GitHub Actions запускать `workflow_dispatch` с `main`, `build_mode=production` и точными URL/SHA из `upstream-compatibility.json`.
   - Если игровая приёмка в BeamNG.drive / BeamMP не проводилась — прямо указать `NOT RUN` в описании релиза и отчёте.

## Ограничения

- Не переписывай историю `main`/`development` и опубликованные теги без отдельной прямой команды владельца.
- Не обходи Ruleset `Protect main and development` и проверки branch protection.
- Не клади собранные ZIP и логи в Git.
