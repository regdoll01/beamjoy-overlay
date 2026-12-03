# Карта файлов и точек входа

Карта локального overlay. Для текущей совместимости закреплён [BeamJoy-Revived v2.0.1](https://github.com/foodcache3/BeamJoy-Revived/tree/v2.0.1); commit и SHA-256 исходного архива записаны в [SOURCE_NOTES.md](../SOURCE_NOTES.md). Статическая проверка — в [COMPATIBILITY.md](COMPATIBILITY.md).

## Быстрый старт

| Префикс | Путь |
|---|---|
| C | `BeamJoyClient/lua/ge/extensions/beamjoy/` |
| U | `BeamJoyClient/ui/modModules/beamjoy/windows/` |
| S | `BeamJoyServer/` |
| A | `BeamJoyClient/art/` |
| CL / SL | `BeamJoyClient/beamjoy_locales/` / `BeamJoyServer/locales/` |
| T | `tests/` |

Входы: `S/BeamJoyServer.lua` → utils, DAO и сервисы; `C/main.lua` → расширения BeamJoy/BeamNG; `BeamJoyClient/ui/modModules/beamjoy/beamjoy.js` → store и компоненты. Часть зависимостей в базовом форке. Поиск: локальный overlay → символ → базовый форк только для отсутствующей зависимости.

## Симптом → маршрут

| Задача | Маршрут и точные ориентиры |
|---|---|
| Football ball spawn | `U/main/football/app.js` (`BJFootballStart`, `BJFootballJoin`, `BJFootballReady`) → `C/football.lua` (UI handlers → `footballStart`/прочие сообщения) → `S/services/footballGrid.lua` (`footballStart`, `footballBallReady`, `bindBall`, `buildSettings`) ↔ `C/footballRunner.lua` (`ensureBall`, `spawnBallVehicle`, `footballBallReady`). Границы: `S/utils/activityBounds.lua`. Spawn limit/permission: `S/services/vehicles.lua`, client hook: `C/vehicles.lua`. Tests: `T/football_spawn_regression.lua`, `T/football_fixedball_bundling.lua`, `T/football_multisession_regression.lua` (LuaJIT). |
| Football leaderboard | `U/footballGoalsLeaderboard/app.js` (`BJFootballGoalsLeaderboardRequest`) → `C/footballRunner.lua` (тот же UI handler переводит в `footballGoalsLeaderboardRequest`) → `S/services/footballGoals.lua` → `S/dao/footballGoals.lua`. Match result: `C/footballResults.lua`; window: `U/footballGoalsLeaderboard/`. Tests: `T/football_leaderboard_ui_test.cjs` (Node), `T/football_leaderboard_regression.lua` и `T/football_leaderboard_grid_integration.lua` (LuaJIT). |
| Escort respawn / cargo | `U/main/escort/app.js` (`BJEscortStart`, `BJEscortReady`) → `C/escortRunner.lua` (`escortStart`, `escortReady`) → `S/services/escortGrid.lua` (`escortRespawnTick`, `escortCargoUpdate`, `escortCargoFinishCrossed`, `tickCargoSpeed`, `buildSettings`). Client logic/reports: `C/escortRunner.lua` (`onVehicleResetted`, `maybeReportCargoStatus`, `checkFinishCrossed`). HUD: `U/escortHud/`. Целевого теста на respawn/cargo нет. |
| Avalanche props | `U/main/avalanche/app.js` (`BJAvalancheCreate`, `BJAvalancheStart`) → `C/avalanche.lua` (личный `avalancheState` → `avalancheRunner`, отдельный список `avalancheLobbies`, `avalanchePropsReady`) → `C/avalancheRunner.lua` (`M.apply`, `M.placeForRound`, `M.updateProps`, `spawnProp`) и каталог `C/props.lua` → `S/services/avalanche.lua` (настройки) / `S/services/avalancheGrid.lua` (`avalancheStart`, `avalanchePropsReady`, `avalancheStartReady`, `avalancheFinish`). HUD: `U/avalancheHud/`. Пример трассы: `A/Bumps.*`, `A/Straight Up.*`; настройки — `avalancheSettings` в DAO активности. LuaJIT: `T/avalanche_lifecycle_regression.lua`, `T/avalanche_runner_spatial_regression.lua`. |
| Arena editor | `U/config/arenas/app.js` выбирает Football/Escort/Avalanche → `U/config/footballArena/app.js`, `U/config/escortArena/app.js`, `U/config/avalancheArena/app.js` → `C/ui/footballEditor.lua` (`onSave` → `footballArenaSave`) / `C/ui/escortEditor.lua` (`onSave` → `escortArenaSave`) / `BJAvalancheConfigSave` в `C/avalanche.lua` → `S/services/football.lua`, `S/services/escort.lua`, `S/services/avalanche.lua`. Отдельных тестов редакторов нет. |
| Crew / invite | Crew state/invites: `S/services/crews.lua` (`crewStateRequest`, `crewInvite`, `crewInviteReply`, `pullIn`) и `S/services/avalancheCrew.lua` (`joinCreatedLobby`). Lobby invites: `C/notices.lua` (`BJLobbyInviteList`, `BJLobbyInvite`) → `S/services/lobbyInvites.lua` (`lobbyInviteList`, `lobbyInvite`). Автовступление: `pullIn` у Football/Escort, `joinCreatedLobby` у Avalanche. Отдельных crew/invite-тестов нет. |

## Данные и общие интеграции

HUD: `U/footballHud/`, `U/escortHud/`, `U/avalancheHud/`. Результаты: `C/footballResults.lua`, `U/escortInfo/results/`. Локализация: `CL/en-US.json`, `CL/ru_RU.json`, `SL/en-US.json`, `SL/ru_RU.json`.

| Тема | Начальный файл |
|---|---|
| Навигация и открытие окон | `C/mainNav.lua`; UI shell `BeamJoyClient/ui/modModules/beamjoy/beamjoy.js` |
| Контекст игровых ограничений | `C/context.lua` |
| Транспорт/учёт машин | `C/vehicles.lua`, `S/services/vehicles.lua` |
| Props, каталог и геометрия | `C/props.lua`; Avalanche runtime — `C/avalancheRunner.lua` |
| Права | `S/services/permissions.lua` |
| Crew и приглашения | `S/services/crews.lua`, `S/services/avalancheCrew.lua`, `S/services/lobbyInvites.lua` |
| Discord | `S/services/discord.lua`; смотри профильный вызов из сервиса/Grid |
| Leaderboards | Football: `U/footballGoalsLeaderboard/app.js` → `C/footballRunner.lua` → `S/services/footballGoals.lua` → `S/dao/footballGoals.lua`; Escort: `U/escortLeaderboard/app.js` (`BJEscortLeaderboardRequest`) → `C/escort.lua` → `S/services/escortLeaderboard.lua` (`escortLeaderboardRequest`) → `S/dao/escortLeaderboard.lua`; ответ `escortLeaderboard` возвращается через `C/escort.lua` в `BJEscortLeaderboard`. Тесты: `T/escort_leaderboard_ui_test.cjs`, `T/escort_leaderboard_regression.lua`. |
| Bundled activities | `S/bundledContent/activities/`; загрузка/посев — `S/services/football.lua`, `S/services/escort.lua` |

## Проверки

Команды запускаются из корня overlay. GitHub Actions workflow `.github/workflows/overlay-regression.yml` выполняет три Node CJS проверки на Node.js 22 и восемь Lua regression tests на LuaJIT в Ubuntu 24.04 при каждом PR и push в `main`. Ошибка любой команды делает соответствующую job неуспешной.

| Команда | Что проверяет |
|---|---|
| `node tests/football_ui_static_test.cjs` | Football UI статически |
| `node tests/football_leaderboard_ui_test.cjs` | Football leaderboard UI |
| `node tests/escort_leaderboard_ui_test.cjs` | Escort leaderboard UI |
| `luajit tests/football_spawn_regression.lua` | Football spawn |
| `luajit tests/football_fixedball_bundling.lua` | Фиксированный мяч и bundled arenas |
| `luajit tests/football-regression-2779.lua` | Регрессия Football 2779 |
| `luajit tests/football_resetreason_regression.lua` | Причины сброса и совместимость HUD |
| `luajit tests/football_leaderboard_regression.lua` | Football leaderboard |
| `luajit tests/football_leaderboard_grid_integration.lua` | Grid + leaderboard |
| `luajit tests/escort_leaderboard_regression.lua` | Escort leaderboard |
| `luajit tests/avalanche_lifecycle_regression.lua` | Avalanche lifecycle, host handoff, stable start slots and stale round events |

Node checks use built-in Node modules; Lua regression scripts use LuaJIT and mocks for BeamNG/BeamMP globals while loading local overlay files. They are automated regression checks, not in-game validation. HTML harness files `T/football-activity-harness.html`, `T/football-leaderboard-harness.html`, `T/escort-leaderboard-layout-harness.html`, and `T/leaderboards-layout-harness.html` require a browser and are manual, not CI/game tests. No additional base-fork files were identified as CI prerequisites; overlay code outside the tests remains dependent on the installed BeamJoy base at runtime.

## Поддержка карты

При изменении корневых входов или маршрута режима обновляй соответствующую строку этой карты в том же поручении.

## Игровая проверка мультисессионности

- Football. Две группы создают матчи на аренах с разнесёнными границами. Каждая забивает гол, затем владелец мяча в одном матче покидает сессию. Проверить счёт, таймеры и передачу владельца мяча отдельно в каждом матче. Завершить одну игру и заново открыть её арену, пока другая продолжается. Попытка создать матч на занятой или пересекающейся площадке должна отклоняться. Арена без границ или с пропами, чьи коллизии сервер не может оценить, доступна только для одиночной сессии. Повторное использование площадки откладывается на время очистки объектов.
- Avalanche. Две группы создают Bumps и Straight Up, затем повторяют сценарий с двумя экземплярами одной трассы. Проверить старты, коллизии и координаты обоих триггеров на трассе с X +2600 м, движение синхронизированных препятствий и результаты. Отключить владельца посреди обратного отсчёта и посреди гонки, затем перезапустить его лобби. Завершить одну сессию, присоединиться к другой после освобождения места и проверить удаление прежних объектов и смену карты.
- Обе игры. Проверить приглашение Crew, отказ при пересечении резервируемых областей, повторное использование слота и существующие арены Football без границ при единственной сессии. Сессии работают в общем мире BeamMP. Произвольное перемещение игроков между площадками остаётся возможным. Две трассы Avalanche требуют совместимой геометрии карты и совпадения фактического положения spline и триггеров с расчётом.
