# Карта файлов и точек входа

Карта локального overlay. Сведения о закреплённой базе upstream и совместимости находятся в [COMPATIBILITY.md](COMPATIBILITY.md), список проверок и игровых сценариев — в [verification.md](verification.md).

## Префиксы путей

| Префикс | Путь |
| :--- | :--- |
| `C` | `BeamJoyClient/lua/ge/extensions/beamjoy/` |
| `U` | `BeamJoyClient/ui/modModules/beamjoy/windows/` |
| `S` | `BeamJoyServer/` |
| `A` | `BeamJoyClient/art/` |
| `CL` / `SL` | `BeamJoyClient/beamjoy_locales/` / `BeamJoyServer/locales/` |
| `T` | `tests/` |

Корневые точки входа: `S/BeamJoyServer.lua` (утилиты, DAO и сервисы), `C/main.lua` (клиентские расширения BeamJoy/BeamNG), `BeamJoyClient/ui/modModules/beamjoy/beamjoy.js` (UI store и компоненты). Часть зависимостей живёт в базовом BeamJoy-Revived; сначала ищи символ локально и только при отсутствии сверяй закреплённый тег upstream.

## Симптом → маршрут

| Задача | Маршрут и ключевые символы |
| :--- | :--- |
| Football ball spawn | `U/main/football/app.js` (`BJFootballStart`, `BJFootballJoin`, `BJFootballReady`) → `C/football.lua` → `S/services/footballGrid.lua` (`footballStart`, `footballBallReady`, `bindBall`, `buildSettings`) ↔ `C/footballRunner.lua` (`ensureBall`, `spawnBallVehicle`, `footballBallReady`). Границы: `S/utils/activityBounds.lua`. Права/лимит спавна: `S/services/vehicles.lua`, клиентский хук `C/vehicles.lua`. Тесты: `T/football_spawn_regression.lua`, `T/football_fixedball_bundling.lua`, `T/football_multisession_regression.lua`. |
| Football leaderboard | `U/footballGoalsLeaderboard/app.js` (`BJFootballGoalsLeaderboardRequest`) → `C/footballRunner.lua` (`footballGoalsLeaderboardRequest`) → `S/services/footballGoals.lua` → `S/dao/footballGoals.lua`. Результаты: `C/footballResults.lua`, окно `U/footballGoalsLeaderboard/`. Тесты: `T/football_leaderboard_ui_test.cjs`, `T/football_leaderboard_regression.lua`, `T/football_leaderboard_grid_integration.lua`. |
| Escort respawn / cargo | `U/main/escort/app.js` (`BJEscortStart`, `BJEscortReady`) → `C/escortRunner.lua` (`escortStart`, `escortReady`) → `S/services/escortGrid.lua` (`escortRespawnTick`, `escortCargoUpdate`, `escortCargoFinishCrossed`, `tickCargoSpeed`, `buildSettings`). Клиент: `C/escortRunner.lua` (`onVehicleResetted`, `maybeReportCargoStatus`, `checkFinishCrossed`). HUD: `U/escortHud/`. |
| Escort leaderboard | `U/escortLeaderboard/app.js` (`BJEscortLeaderboardRequest`) → `C/escort.lua` → `S/services/escortLeaderboard.lua` (`escortLeaderboardRequest`) → `S/dao/escortLeaderboard.lua` → `escortLeaderboard` → `C/escort.lua` → `BJEscortLeaderboard`. Тесты: `T/escort_leaderboard_ui_test.cjs`, `T/escort_leaderboard_regression.lua`. |
| Avalanche leaderboard | `U/main/leaderboards/app.html` → `U/avalancheLeaderboard/app.js` (`BJAvalancheLeaderboardRequest`) → `C/avalanche.lua` → `S/services/avalancheLeaderboard.lua` (`avalancheLeaderboardRequest`) → `S/dao/avalancheLeaderboard.lua`; запись из `S/services/avalancheGrid.lua` при принятом финише. Ответ: `avalancheLeaderboard` → `C/avalanche.lua` → `BJAvalancheLeaderboard`. Тесты: `T/avalanche_leaderboard_regression.lua`, `T/avalanche_leaderboard_grid_integration.lua`, `T/avalanche_leaderboard_ui_test.cjs`. |
| Escort HUD | `C/escortRunner.lua` (`BJEscortHud`: ожидание, отсчёт, штраф возрождения, результаты) → `U/escortHud/app.js` и `U/escortHud/app.html`; `BJEscortCountdown` питает таймер вкладки `U/main/escort/app.js`. `U/notices/app.js` открывает `U/escortInfo/results/`, которое получает `BJEscortInfo` из Runner. Тест: `T/escort_hud_ui_test.cjs`. |
| Avalanche | `U/main/avalanche/app.js` → `C/avalanche.lua` (сетевые события и HUD) → `C/avalancheRunner.lua` (геометрия трассы, размещение и возврат машины, диагностика). `C/avalanchePropPool.lua` ведёт пул, спавнит через `core_vehicles.spawnNewVehicle` с проверками `C/vehicles.lua`, управляет ghost-защитой, импульсом, сбросом и ACK. На сервере `S/services/avalancheGrid.lua` ведёт фазы, прогресс, снапшоты, слоты и билеты очистки, а `S/services/avalanchePropPool.lua` строит план и учитывает native-регистрацию по каталогу. Загрузка в `C/main.lua` и `S/BeamJoyServer.lua`. Трассы лежат в `A/Bumps.*`, `A/Straight Up.*`, `A/Avalanche Spirals.*`, `A/avalancheTrack1.*`. |
| Проверки Avalanche | `T/test_avalanche_loaders.py` (регистрация), `T/test_build_overlay.py` (файлы в пакете), `T/avalanche_lifecycle_regression.lua` (раунд, слоты, очистка), `T/avalanche_runner_spatial_regression.lua` (геометрия, спавн, ACK цикла), `T/avalanche_prop_pool_contract.lua` (запоздалая регистрация и повторное использование VID), `T/avalanche_hud_ui_test.cjs` (HUD). |
| Редакторы арен | `U/config/arenas/app.js` → `U/config/footballArena/`, `U/config/escortArena/`, `U/config/avalancheArena/` → `C/ui/footballEditor.lua` (`footballArenaSave`), `C/ui/escortEditor.lua` (`escortArenaSave`), `C/avalanche.lua` (`BJAvalancheConfigSave`) → `S/services/football.lua`, `S/services/escort.lua`, `S/services/avalanche.lua`. |
| Crew и приглашения | `S/services/crews.lua` (`crewStateRequest`, `crewInvite`, `crewInviteReply`, `pullIn`), `S/services/avalancheCrew.lua` (`joinCreatedLobby`). Приглашения в лобби: `C/notices.lua` (`BJLobbyInviteList`, `BJLobbyInvite`) → `S/services/lobbyInvites.lua` (`lobbyInviteList`, `lobbyInvite`). |

## Общие интеграции

HUD: `U/footballHud/`, `U/escortHud/`, `U/avalancheHud/`. Локализации: `CL/en-US.json`, `CL/ru_RU.json`, `SL/en-US.json`, `SL/ru_RU.json`.

| Тема | Начальный файл |
| :--- | :--- |
| Навигация и окна | `C/mainNav.lua`, UI shell `BeamJoyClient/ui/modModules/beamjoy/beamjoy.js` |
| Ghost Traffic | `S/services/traffic.lua` → `S/services/ghostTraffic.lua` (хост, AOI, запрет режимов) → `C/ghostTraffic.lua` (управление), `C/ghostTrafficRoads.lua`, `C/ghostTrafficSim.lua`, `C/ghostTrafficRender.lua` и `C/ghostTrafficBake.lua`. `S/services/ghostTrafficPool.lua` распределяет слоты и разрешает переходы, `C/ghostTrafficPool.lua` создаёт, паркует и переиспользует реальные машины. Снимки идут событием `BJGhostTrafficSnap`, настройки находятся в `U/config/general/traffic/`. |
| Контекст ограничений | `C/context.lua` |
| Учёт и спавн транспорта | `C/vehicles.lua`, `S/services/vehicles.lua` |
| Props и каталог | `C/props.lua`, пул Avalanche — `C/avalanchePropPool.lua` и `S/services/avalanchePropPool.lua`, профиль и конфигурации — `S/services/avalancheCatalog.lua` |
| Права | `S/services/permissions.lua` |
| Discord | `S/services/discord.lua`, UI `U/config/general/discord/` |
| Встроенные активности | `S/bundledContent/activities/` (посев в `S/services/football.lua` и `S/services/escort.lua`) |

## Поддержка карты

При изменении корневых точек входа или маршрута режима обновляй соответствующую строку этой карты в том же PR. Полный перечень автоматических и игровых проверок ведётся в [verification.md](verification.md).
