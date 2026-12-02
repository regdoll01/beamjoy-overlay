# Карта файлов и точек входа

Карта локального overlay. Базовый форк — [BeamJoy-Revived](https://github.com/foodcache3/BeamJoy-Revived), точная ревизия [не установлена](../SOURCE_NOTES.md).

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
| Football ball spawn | `U/main/football/app.js` (`BJFootballStart`, `BJFootballJoin`, `BJFootballReady`) → `C/football.lua` (UI handlers → `footballStart`/прочие сообщения) → `S/services/footballGrid.lua` (`footballStart`, `footballBallReady`, `bindBall`, `buildSettings`) ↔ `C/footballRunner.lua` (`ensureBall`, `spawnBallVehicle`, `footballBallReady`). Spawn limit/permission: `S/services/vehicles.lua`, client hook: `C/vehicles.lua`. Tests: `T/football_spawn_regression.lua`, `T/football_fixedball_bundling.lua`, `T/football_multisession_regression.lua` (LuaJIT). Live sessions are keyed by sessionId; different arena IDs may run concurrently, but a live arena ID is reserved. |
| Football leaderboard | `U/footballGoalsLeaderboard/app.js` (`BJFootballGoalsLeaderboardRequest`) → `C/footballRunner.lua` (тот же UI handler переводит в `footballGoalsLeaderboardRequest`) → `S/services/footballGoals.lua` → `S/dao/footballGoals.lua`. Match result: `C/footballResults.lua`; window: `U/footballGoalsLeaderboard/`. Tests: `T/football_leaderboard_ui_test.cjs` (Node), `T/football_leaderboard_regression.lua` и `T/football_leaderboard_grid_integration.lua` (LuaJIT). |
| Escort respawn / cargo | `U/main/escort/app.js` (`BJEscortStart`, `BJEscortReady`) → `C/escortRunner.lua` (`escortStart`, `escortReady`) → `S/services/escortGrid.lua` (`escortRespawnTick`, `escortCargoUpdate`, `escortCargoFinishCrossed`, `tickCargoSpeed`, `buildSettings`). Client logic/reports: `C/escortRunner.lua` (`onVehicleResetted`, `maybeReportCargoStatus`, `checkFinishCrossed`). HUD: `U/escortHud/`. Целевого теста на respawn/cargo нет. |
| Avalanche props | `U/main/avalanche/app.js` (`BJAvalancheCreate`, `BJAvalancheStart`) → `C/avalanche.lua` (state → `avalancheRunner`, отправляет `avalanchePropsReady`) → `C/avalancheRunner.lua` (`M.apply`, `M.placeForRound`, `M.updateProps`, `spawnProp`) и каталог `C/props.lua` → `S/services/avalanche.lua` (`avalancheStart`, `avalanchePropsReady`, `loadSettings`). HUD: `U/avalancheHud/`. Пример трассы: `A/avalancheTrack1.json`, `A/avalancheTrack1.prefab.json`; настройки — `avalancheSettings` в DAO активности. Lifecycle regression: `T/avalanche_lifecycle_regression.lua` (LuaJIT). |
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
| Leaderboards | Football: `U/footballGoalsLeaderboard/app.js` → `C/footballRunner.lua` → `S/services/footballGoals.lua` → `S/dao/footballGoals.lua`; Escort: `U/escortLeaderboard/app.js` (`BJEscortLeaderboardRequest`); клиентский Lua-обработчик в overlay не найден. Сервер: `S/services/escortLeaderboard.lua` (`escortLeaderboardRequest`) → `S/dao/escortLeaderboard.lua`. Тесты: `T/escort_leaderboard_ui_test.cjs`, `T/escort_leaderboard_regression.lua`. |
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
| `luajit tests/avalanche_lifecycle_regression.lua` | Avalanche lifecycle, host handoff and stale countdown callback |
| `luajit tests/football_multisession_regression.lua` | Football same-arena reservation, two simultaneous PLAY sessions, session-scoped goals, wrong-session rejection, owner leave and isolated cleanup |

Node checks use built-in Node modules; Lua regression scripts use LuaJIT and mocks for BeamNG/BeamMP globals while loading local overlay files. They are automated regression checks, not in-game validation. HTML harness files `T/football-activity-harness.html`, `T/football-leaderboard-harness.html`, `T/escort-leaderboard-layout-harness.html`, and `T/leaderboards-layout-harness.html` require a browser and are manual, not CI/game tests. No additional base-fork files were identified as CI prerequisites; overlay code outside the tests remains dependent on the installed BeamJoy base at runtime.

## Мультисессионность

Football использует отдельное состояние, маршрутизацию событий и таймеры по sessionId; regression test запускает два матча в PLAY на разных arenaId, проверяет независимые голы/счёт, wrong sessionId, уход владельца мяча, очистку одной сессии и повторное использование арены после FINISHED. Это повторяет контракт upstream Derby, который блокирует повторное использование того же arenaId. ArenaId должен соответствовать отдельной физической площадке; перекрывающиеся пользовательские определения разных арен автоматически не распознаются.

Avalanche остаётся single-session. Server хранит один session, client Runner — один текущий runtime, а track prefab создаётся в общей позиции `0 0 0`. Для безопасной конкуренции нужны отдельные физические координаты/allocator, runtime и prop ownership per sessionId, маршрутизация snapshots и изолированная очистка. Пока эти части не реализованы, не запускать несколько Avalanche-сессий одновременно.

## Поддержка карты

При изменении корневых входов или маршрута режима обновляй соответствующую строку этой карты в том же поручении.
