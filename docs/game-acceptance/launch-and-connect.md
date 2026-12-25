# Запуск BeamMP и игровая проверка

Все роли читают [AGENTS.md](../../AGENTS.md) и работают только в рамках поручения.

Параметры моделей для **Orca** (`--agent <id> --model <id> --effort <уровень>`, сверка через `orca agent models --agent <id> --json` по [workflow.md](../workflow.md#роли-и-передача-задачи)):

| Роль | Агент (`--agent`) | Model ID (`--model`) | `--effort` | Примечание |
| --- | --- | --- | --- | --- |
| GameOperator | `codex` | `gpt-6-luna` | `low` | Запуск стенда и `Verify` по скрипту |
| Tester | `codex` | `gpt-6-luna` | `high` / `xhigh` | Постоянно контролировать и подгонять (может лениться); при необходимости эскалация на `codex` / `gpt-6.2-sol` или `antigravity` / `gemini-helium` по решению владельца |

В остальных средах (вне Orca) модель и уровень усилия определяет владелец. Запуск ролей — по [workflow.md](../workflow.md#роли-и-передача-задачи) (в Antigravity — отдельные субагенты в свежем контексте с `workspace: "inherit"`).

Постоянные адреса: BeamMP — `127.0.0.1:30814`, CEF CDP (`-cefdev`) — `http://127.0.0.1:8080/json` (доступен уже в главном меню), BeamMCP — `http://127.0.0.1:23512/mcp` (может подниматься только после подключения к серверу). При штатном запуске используй их без дополнительной диагностики. Конфигурация тестового стенда (`ServerRoot`, `BackupRoot`, при необходимости `LauncherDir`) хранится в `.project-local/test-server.json` корневого checkout `development`.

## Единый оркестратор `scripts/Session-Control.ps1`

Для подготовки, запуска и проверки сессии используй [Session-Control.ps1](../../scripts/Session-Control.ps1) (PowerShell 7 `pwsh`):

- **Полный цикл (`Full`)** — деплой через [Deploy-Overlay.ps1](../../scripts/Deploy-Overlay.ps1) (при передаче `-ArtifactPath` и `-ManifestPath`), рестарт `BeamMP-Server.exe` только из `ServerRoot`, опциональная очистка кэша (`-ClearCache` — удаляет только `temp` и `cache` в user path BeamNG после остановки клиента, не затрагивая `settings`, `mods` и пользовательские файлы), запуск `BeamMP-Launcher.exe --game -gfx vk -cefdev` по умолчанию (или `-gfx dx11` при `-Renderer dx11` / `d3d11`) с `-WorkingDirectory $LauncherDir`, ожидание CDP `:8080`, опциональное автоподключение (`-AutoConnect`, при необходимости `-GuestLogin` для гостевого входа после таймаута `autoLogin()`) и финальный `Verify`:

```powershell
pwsh -NoProfile -File .\scripts\Session-Control.ps1 -Mode Full `
  -ArtifactPath .\artifacts\BeamJoy-Overlay.zip `
  -ManifestPath .\artifacts\BeamJoy-Overlay.manifest.json `
  -AutoConnect -GuestLogin -CheckCef -Json
```

- **Только сервер (`ServerOnly`)** — обновление (если переданы `-ArtifactPath` и `-ManifestPath`) и рестарт `BeamMP-Server.exe` с проверкой `Server.log` без закрытия клиента:

```powershell
pwsh -NoProfile -File .\scripts\Session-Control.ps1 -Mode ServerOnly `
  -ArtifactPath .\artifacts\BeamJoy-Overlay.zip `
  -ManifestPath .\artifacts\BeamJoy-Overlay.manifest.json -Json
```

- **Проверка готовности (`Verify`)** — ничего не перезапускает; сверяет установленные файлы и `overlaybuild` с манифестом, последнюю сессию `Server.log`, `beamng.log` (подтверждение устройства ожидаемого рендерера: по умолчанию Vulkan `GFXVulkanDevice`, либо D3D11 при `-Renderer dx11`) и состояние `BeamMCP` (`get_game_state`, `lua_eval`, при `-CheckCef` также `cef_eval`):

```powershell
pwsh -NoProfile -File .\scripts\Session-Control.ps1 -Mode Verify `
  -ManifestPath .\artifacts\BeamJoy-Overlay.manifest.json -Json
```

Скрипт возвращает `READY` (код `0`) или `BLOCKED` (код `2`) с конкретными причинами и доказательствами.

### Ожидание запуска игры (важно для агентов)

- Холодный старт BeamNG.drive (особенно с Vulkan и после `-ClearCache`) обычно занимает **30–180 секунд** (компиляция шейдеров, загрузка интерфейса CEF `:8080` и подключение к серверу).
- **Не прерывай** `Session-Control.ps1 -Mode Full` / `-Mode Launch` по короткому таймауту и **не завершай процессы** `BeamMP-Launcher.exe` / `BeamNG.drive*`, пока игра запускается. Задавай достаточный таймаут вызова команды (180–240 с) и при необходимости увеличивай `-CdpTimeoutSec` / `-AutoConnectTimeoutSec`.
- Если внешняя оболочка/инструмент всё же оборвал ожидание по таймауту, пока клиент запускается: **не перезапускай** `-Mode Launch` / `-Mode Full` повторно. Проверь живой процесс и состояние через `Session-Control.ps1 -Mode Verify -Json` (он ничего не убивает и не перезапускает) или дождись ответа `:8080/json` / `:23512/mcp`.

## Worker — координатор

1. Назначь GameOperator: передай разрешённую среду, целевую сборку, манифест и состояние очистки кэша.
2. После `READY` от GameOperator (и подтверждённого `Verify`) назначь Tester: передай сценарии, критерии, commit/tree и манифест. Постоянно контролируй и подгоняй Tester (он может лениться): требуй результат по каждому пункту плана и подтверждение его статуса с логами/доказательствами; не принимай общие отписки.
3. Проверь результаты и опубликуй отчёт в Issue. Сборка и деплой — [BUILD.md](../BUILD.md), [DEPLOY.md](../DEPLOY.md).

## GameOperator

Приводит стенд в состояние `READY` и восстанавливает сессию при сбоях, не тестируя механику.

1. Запусти `Session-Control.ps1 -Mode Full` (или `-Mode ServerOnly`, если клиент не перезапускается). При смене сборки и отсутствии подтверждения от владельца передай `-ClearCache` (очищает только `temp` и `cache` в user path BeamNG без затрагивания пользовательских настроек и модов) или выполни штатную очистку кэша в окне BeamMP Launcher («Средства поддержки» → «Очистка кэша»).
2. Убедись, что клиент запущен с `--game -gfx vk -cefdev` (по умолчанию Vulkan; при необходимости D3D11 — `-Renderer dx11` для `--game -gfx dx11 -cefdev`) и подключён к `127.0.0.1:30814` (при `-AutoConnect` проверяет `MPCoreNetwork.isMPSession()`, `world_ready`, `client_ready` и закрытие окна `<bj-login>` через `cef_eval`). Если автоподключение или CEF недоступны, используй Computer Use или запроси подключение у владельца без перезапуска проверенного сервера.
3. Зафиксируй `READY` через `Session-Control.ps1 -Mode Verify -ManifestPath ... -Json`. Без подтверждённых `Server.log`, `beamng.log`, обоих `overlaybuild` и `MPGameNetwork.launcherConnected()` статус `READY` не выдавай.

## Tester

- Перед сценариями выполни `Session-Control.ps1 -Mode Verify -ManifestPath ... -Json` (или прими подтверждённый `READY`-вывод) и проверь совпадение commit/tree, обоих полных `overlaybuild` и обоих стартовых логов.
- Выполняй игровые действия через `BeamMCP` (`get_game_state`, `lua_eval`, при доступном `:8080` — `cef_eval`, `console_logs`), при необходимости — Computer Use.
- До входа в лобби режима с машиной создай её и убедись, что игрок управляет зарегистрированной машиной.
- Верни Worker `PASS`/`FAIL`/`BLOCKED`/`NOT RUN` по сценариям, commit/tree, ID сборки, число клиентов и обезличенные доказательства ([verification.md](../verification.md)). Проверь каждый пункт плана: для `PASS`/`FAIL` приложи результат фактического прогона; при блокере останови затронутые сценарии, зафиксируй причину и доказательство для `BLOCKED`, а оставшиеся непрогнанные сценарии отметь `NOT RUN` с причиной. Один клиент не доказывает мультиплеер.

## Блокеры и ограничения

- При несовпадении рендерера в `beamng.log` (например, тихий откат на D3D11 при ожидаемом Vulkan или отсутствие `GFXVulkanDevice`) перезапусти только клиент через `Session-Control.ps1 -Mode Launch -WaitForCdp` (или с `-Renderer dx11` при явном переключении на D3D11), не перезапуская проверенный сервер.
- Параметр `-ClearCache` запрещён вместе с `-NoKillClient` и требует корректного user path BeamNG (`-BeamNgUserPath`, `Launcher.log` или родитель `-BeamNgLogPath`).
- Недоступность CEF debug endpoint (`:8080` / `cef_eval`) сама по себе не блокирует тест: переключись на `lua_eval`, Computer Use или помощь владельца, не ослабляя проверки маркеров.
- При недоступном Computer Use и невозможности автоподключения попроси владельца выполнить GUI-шаги (очистка кэша, Direct Connect, «Продолжить»), затем подтверди состояние через `-Mode Verify`. Не запускай GUI в изолированном сеансе.
- При `overlay unknown`, ошибке `BeamJoyServerHooks plugin not found` или расхождении хешей/`overlaybuild` — немедленный `BLOCKED`. Никогда не подменяй маркеры, не меняй среду и конфиги без разрешения и не публикуй локальные пути и секреты.
