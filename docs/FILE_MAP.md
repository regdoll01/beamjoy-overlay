# Карта файлов и точек входа

Карта охватывает локальный overlay. Путь может отсутствовать здесь, но быть в базовой игре. Ревизия форка **неизвестна** ([SOURCE_NOTES.md](../SOURCE_NOTES.md)).

## Быстрый старт

| Префикс | Путь |
|---|---|
| C | `BeamJoyClient/lua/ge/extensions/beamjoy/` |
| U | `BeamJoyClient/ui/modModules/beamjoy/windows/` |
| S | `BeamJoyServer/` |
| A | `BeamJoyClient/art/` |
| CL / SL | `BeamJoyClient/beamjoy_locales/` / `BeamJoyServer/locales/` |
| T | `tests/` |

Входы: `S/BeamJoyServer.lua` требует общие `utils/*`, DAO и сервисы (части нет в overlay); `C/main.lua` зависит от базовых расширений BeamJoy/BeamNG; `BeamJoyClient/ui/modModules/beamjoy/beamjoy.js` — от базового store/компонентов. Это зависимости базового форка. Порядок: локальный overlay → поиск символа → исходный форк только для отсутствующей зависимости. Ревизия неизвестна.

## Симптом → маршрут

| Задача | Маршрут и точные ориентиры |
|---|---|
| Football ball spawn | `U/main/football/app.js` (`BJFootballStart/Join/Ready`) → `C/football.lua` (UI handlers → `footballStart`/прочие сообщения) → `S/services/footballGrid.lua` (`footballStart`, `footballBallReady`, `bindBall`, `buildSettings`) ↔ `C/footballRunner.lua` (`ensureBall`, `spawnBallVehicle`, `footballBallReady`). Spawn limit/permission: `S/services/vehicles.lua`, client hook: `C/vehicles.lua`. Tests: `T/football_spawn_regression.lua`, `T/football_fixedball_bundling.lua` (LuaJIT). |
| Football leaderboard | `U/footballGoalsLeaderboard/app.js` (`BJFootballGoalsLeaderboardRequest`) → `C/footballRunner.lua` (тот же UI handler переводит в `footballGoalsLeaderboardRequest`) → `S/services/footballGoals.lua` → `S/dao/footballGoals.lua`. Match result: `C/footballResults.lua`; window: `U/footballGoalsLeaderboard/`. Tests: `T/football_leaderboard_ui_test.cjs` (Node), `T/football_leaderboard_regression.lua` и `T/football_leaderboard_grid_integration.lua` (LuaJIT). |
| Escort respawn / cargo | `U/main/escort/app.js` (`BJEscortStart/Ready`) → `C/escort.lua` → `S/services/escortGrid.lua` (`escortRespawnTick`, `escortCargoUpdate`, `escortCargoFinishCrossed`, `tickCargoSpeed`, `buildSettings`). Client logic/reports: `C/escortRunner.lua` (`onVehicleResetted`, `maybeReportCargoStatus`, `checkFinishCrossed`). HUD: `U/escortHud/`. Целевого теста на respawn/cargo нет; leaderboard-тесты эту игровую механику не проверяют. |
| Avalanche props | `U/main/avalanche/app.js` (`BJAvalancheCreate/Start`) → `C/avalanche.lua` (state → `avalancheRunner`, отправляет `avalanchePropsReady`) → `C/avalancheRunner.lua` (`M.apply`, `M.placeForRound`, `M.updateProps`, `spawnProp`) и каталог `C/props.lua` → `S/services/avalanche.lua` (`avalancheStart`, `avalanchePropsReady`, `loadSettings`). HUD: `U/avalancheHud/`. Арены/трассы: `A/*.json`. Avalanche-специфичного теста нет. |
| Arena editor | `U/config/arenas/app.js` выбирает Football/Escort/Avalanche → `U/config/footballArena/app.js`, `U/config/escortArena/app.js`, `U/config/avalancheArena/app.js` → `C/ui/footballEditor.lua` (`onSave` → `footballArenaSave`) / `C/ui/escortEditor.lua` (`onSave` → `escortArenaSave`) / клиентский Avalanche config handler в `C/avalanche.lua` → `S/services/football.lua`, `S/services/escort.lua`, `S/services/avalanche.lua`. Отдельных тестов редакторов нет. |
| Crew / invite | Crew state/invites: `S/services/crews.lua` (`crewStateRequest`, `crewInvite`, `crewInviteReply`, `pullIn`) и `S/services/avalancheCrew.lua` (`joinCreatedLobby`). Lobby invites: `S/services/lobbyInvites.lua` (`lobbyInviteList`, `lobbyInvite`, `isInvited`); проверки при join — в профильном Grid. Присоединение группы к матчу ищи по вызовам `pullIn` в Grid, не предполагай одинаковую поддержку режимами. Отдельных crew/invite-тестов нет. |

## Данные и общие интеграции

HUD: `U/footballHud/`, `U/escortHud/`, `U/avalancheHud/`; Football results: `C/footballResults.lua`. Локализация: `CL/en-US.json`, `CL/ru_RU.json`, `SL/en-US.json`, `SL/ru_RU.json`; ищи нужный key только в этих файлах.

| Тема | Начальный файл |
|---|---|
| Навигация и открытие окон | `C/mainNav.lua`; UI shell `BeamJoyClient/ui/modModules/beamjoy/beamjoy.js` |
| Контекст игровых ограничений | `C/context.lua` |
| Транспорт/учёт машин | `C/vehicles.lua`, `S/services/vehicles.lua` |
| Props, каталог и геометрия | `C/props.lua`; Avalanche runtime — `C/avalancheRunner.lua` |
| Права | `S/services/permissions.lua` |
| Crew и приглашения | `S/services/crews.lua`, `S/services/avalancheCrew.lua`, `S/services/lobbyInvites.lua` |
| Discord | `S/services/discord.lua`; смотри профильный вызов из сервиса/Grid |
| Leaderboards | Football: `U/footballGoalsLeaderboard/app.js` → `C/footballRunner.lua` → `S/services/footballGoals.lua` → `S/dao/footballGoals.lua`; Escort: `U/escortLeaderboard/app.js` → `S/services/escortLeaderboard.lua` → `S/dao/escortLeaderboard.lua` |
| Bundled activities | `S/bundledContent/activities/`; загрузка/посев — `S/services/football.lua`, `S/services/escort.lua` |

## Проверки

Команды — из корня overlay. Node checks — скрипты; HTML harness — ручные стенды, не игровой тест.

| Команда | Что проверяет |
|---|---|
| `node tests/football_ui_static_test.cjs` | Football UI статически |
| `node tests/football_leaderboard_ui_test.cjs` | Football leaderboard UI |
| `node tests/escort_leaderboard_ui_test.cjs` | Escort leaderboard UI |
| `luajit tests/football_spawn_regression.lua` | Football spawn |
| `luajit tests/football_fixedball_bundling.lua` | Синхронизация/переиспользование Football ball |
| `luajit tests/football_leaderboard_regression.lua` | Football leaderboard |
| `luajit tests/football_leaderboard_grid_integration.lua` | Grid + leaderboard |
| `luajit tests/escort_leaderboard_regression.lua` | Escort leaderboard |

HTML harness files: `T/football-activity-harness.html`, `T/football-leaderboard-harness.html`, `T/escort-leaderboard-layout-harness.html`, `T/leaderboards-layout-harness.html`. Они требуют браузера и не заменяют LuaJIT или игровую проверку. В overlay нет отдельного покрытия Avalanche props, Escort respawn/cargo, arena editors и crew/invites.

## Навигационная проверка и поддержка карты

Прокси полных исходников (аудит Issue #1 → карта): Football ball — 2→2 файла, 3 845→3 845 строк, 174 514→174 514 B; Football leaderboard — 4→4, 2 734→2 734, 125 119→125 119 B; Avalanche props — 3→3, 1 338→1 338, 61 939→61 939 B. По размерам исходников регрессии нет; telemetry OpenCode отсутствует, фактическое чтение/токены неизвестны.

При изменении корневых входов или маршрута режима обновляй соответствующую строку этой карты в том же поручении. Карта не заменяет историю задач (`DIARY.md`) или текущий статус (`PROGRESS.md`).
