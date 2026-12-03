# Как проверяется проект

Проверка идёт в два слоя: автоматическая офлайн-проверка (локально и в GitHub Actions) и ручная игровая приёмка в BeamNG.drive / BeamMP. Зелёный CI и офлайн-тесты проверяют исходники и моки, но **не подтверждают работу режимов в игре**.

## 1. Офлайн-проверка

Из корня репозитория:

```sh
python -B scripts/check.py
git diff --check
```

В GitHub Actions (`.github/workflows/overlay-regression.yml`) запускается строгий режим, требующий наличия Node.js и LuaJIT:

```sh
python3 -B scripts/check.py --require-node --require-luajit
```

На Windows без локального `luajit` команда `python -B scripts/check.py` автоматически выполняет все проверки гигиены, Python и Node UI, честно помечая пропуск LuaJIT-блока (LuaJIT проверяется в CI). Дополнительно на Windows в PowerShell 7 проверяется установщик:

```powershell
pwsh -NoProfile -File .\tests\deploy_overlay_regression.ps1
```

### Что проверяет `scripts/check.py`

1. Все файлы, видимые Git: отсутствие симлинков, запрещённых каталогов (`.local`, `.venv`, `__pycache__`, `node_modules`, `BeamJoyData`), секретов (`.env*` кроме `.env.example`, `.codex/config.toml`, `.codex/auth.json`, `*.key`, `*.pem`) и домашних путей пользователя.
2. Кодировку UTF-8 без BOM и переводы строк LF во всей инфраструктуре, скриптах, тестах и документации.
3. Синтаксис всех `.py`, всех `.lua` (`luajit -bl`) и всех `.js`/`.cjs` (`node --check`).
4. Разбор всех JSON, NDJSON (`*.prefab.json`) и клиентских локализаций JSONC (`BeamJoyClient/beamjoy_locales/*.json`), а также контракт `scripts/upstream-compatibility.json`.
5. Целостность всех относительных ссылок в Markdown-документах.
6. Все автоматические тесты в `tests/`:

| Группа | Файлы | Что проверяют |
| :--- | :--- | :--- |
| Python (`test_*.py`) | `test_build_overlay.py`, `test_check.py`, `test_task.py` | Сборка overlay поверх fixture upstream, офлайн-проверщик и ограничители `task.py` |
| Node UI (`*_test.cjs`) | `football_ui_static_test.cjs`, `football_leaderboard_ui_test.cjs`, `escort_leaderboard_ui_test.cjs` | Статические и контроллерные проверки UI Football и Escort leaderboard (включая event bridge) |
| LuaJIT (`*.lua`) | `football_spawn_regression.lua`, `football_fixedball_bundling.lua`, `football-regression-2779.lua`, `football_resetreason_regression.lua`, `football_leaderboard_regression.lua`, `football_leaderboard_grid_integration.lua`, `football_multisession_regression.lua`, `escort_leaderboard_regression.lua`, `avalanche_lifecycle_regression.lua`, `avalanche_runner_spatial_regression.lua` | Серверная и клиентская логика режимов Football, Escort и Avalanche на моках BeamNG/BeamMP |
| PowerShell 7 (Windows) | `deploy_overlay_regression.ps1` | Dry-run, валидация путей и хешей, блокировка параллельного запуска, установка и откат |

### Ручные браузерные харнессы

В `tests/` также лежат ручные HTML-файлы для визуальной проверки вёрстки в браузере (в CI и в игре не запускаются):
`football-activity-harness.html`, `football-leaderboard-harness.html`, `football-ui-test.html`, `escort-leaderboard-layout-harness.html`, `leaderboards-layout-harness.html`, `leaderboards-layout-test.html`.

## 2. Игровая приёмка в BeamNG.drive / BeamMP

Игровые изменения считаются полностью принятыми только после проверки на тестовом BeamMP-сервере с живыми игроками.

### Базовый цикл Avalanche (минимум 2 игрока)

- Создание лобби игроком, присоединение второго игрока, старт, спавн трассы и синхронизация падающих препятствий.
- Выход владельца (host) во время обратного отсчёта и во время активной гонки: передача прав, возврат в лобби и повторный старт новым владельцем.
- Финиш, таблица результатов, полная очистка объектов после выхода последнего игрока и при смене карты.

### Мультисессионность Football и Avalanche (две группы игроков)

- **Football:** две группы запускают матчи на аренах с разнесёнными границами. Каждая забивает гол, затем владелец мяча в одном матче выходит. Проверить независимость счёта, таймеров и передачи мяча. Завершить один матч и открыть его арену снова при идущем втором. Попытка занять пересекающуюся или очищающуюся площадку должна отклоняться; арена без границ или с неоценимыми пропами доступна только для одиночной сессии.
- **Avalanche:** две группы запускают `Bumps` и `Straight Up`, затем два экземпляра одной трассы. Проверить старты, коллизии, координаты триггеров на смещённой трассе (`X +2600 м`), синхронизированные препятствия и результаты. Отключить владельца посреди отсчёта и посреди гонки, затем перезапустить лобби. Завершить одну сессию, войти во вторую и проверить очистку объектов и смену карты.
- **Общее:** проверить приглашения Crew, отказ при пересечении резервируемых зон и повторное использование слота. Сессии работают в общем мире BeamMP, поэтому произвольное перемещение игроков между площадками остаётся возможным, а две трассы Avalanche требуют совместимой геометрии карты.
