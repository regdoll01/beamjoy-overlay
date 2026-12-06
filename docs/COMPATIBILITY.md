# Исходная база и совместимость

## Закреплённая база upstream

Overlay собирается поверх неизменяемого снимка **BeamJoy-Revived v2.0.1** (client build `2752`, server build `2478`). Параметры закреплены в [scripts/upstream-compatibility.json](../scripts/upstream-compatibility.json):

- Репозиторий: [`foodcache3/BeamJoy-Revived`](https://github.com/foodcache3/BeamJoy-Revived)
- Тег и commit: [`v2.0.1`](https://github.com/foodcache3/BeamJoy-Revived/tree/v2.0.1) (`e4dee2d90e65fca9e7c30addc1709fcc6f3c5397`)
- Архив: <https://github.com/foodcache3/BeamJoy-Revived/archive/e4dee2d90e65fca9e7c30addc1709fcc6f3c5397.zip>
- SHA-256 архива: `f118b5f8bd03481b222cfa13834397fb1a5acc66f44937f889e1bb79eaa27afa`

Полное дерево upstream в этот репозиторий не добавляется. Сборщик [scripts/build_overlay.py](../scripts/build_overlay.py) скачивает закреплённый архив, проверяет SHA-256, сохраняет все базовые файлы, `BeamJoyServerHooks` и лицензии, и накладывает поверх только `BeamJoyClient/` и `BeamJoyServer/`.

## Обозначения версий overlay (`buildversion`)

В `BeamJoyClient/lua/ge/extensions/beamjoy/buildversion` и `BeamJoyServer/buildversion` записаны метки `2793` и `2511`. Это пользовательские обозначения самого overlay; они не определяют версию upstream-базы и не считаются доказательством совместимости. Базовая версия определяется исключительно тегом, commit и SHA-256 архива выше.

## Источники и проверка API

- [BeamMP Server API](https://docs.beammp.com/scripting/server/latest-server-reference/) — серверные функции и события.
- [BeamMP Client API](https://docs.beammp.com/scripting/mod-reference/) — клиентский сетевой обмен.
- [BeamNG Programming](https://documentation.beamng.com/modding/programming/) — Lua и архитектура движка (не полный справочник API).

Для BeamJoy используй только закреплённую базу, для BeamMP и BeamNG — актуальные стабильные версии без фиксации номеров. Сначала ищи нужный контракт в локальном коде и штатных обёртках, затем в исходниках соответствующей базы и официальной документации. Если документации недостаточно, сверяй доступные исходники целевой версии. Проверяй сигнатуры, контекст выполнения и события только в пределах задачи; неподтверждённый контракт обозначай как блокер, не реализуй его на предположениях. Доступ к локальным исходникам и среде — в пределах разрешений AGENTS.md.

## Результаты статической сверки с v2.0.1

Все `107` файлов overlay (`72` новых, `34` заменённых, `1` совпадающий с upstream) сопоставлены с деревом `BeamJoy-Revived v2.0.1` (файлы upstream не удаляются, штатный updater не изменяется):

- **Серверные модули:** все `122` объявленные зависимости Lua-модулей и `232` вызова `services_*`/`dao_*` разрешаются в базовом `v2.0.1` или overlay.
- **Клиентские модули:** все `75` зависимостей `beamjoy_*` в `main.lua` и `429` межмодульных вызовов ведут к существующим экспортам; среди `34` общих Lua-модулей нет удалённых экспортов `M.*`.
- **Сетевые и UI-события:** обработчики RX/TX, Crew relay и UI listeners замыкаются через транспорт `v2.0.1`, включая цепочку Escort leaderboard:
  `escortLeaderboard/app.js` (`BJEscortLeaderboardRequest`) → `client/escort.lua` → `server/services/escortLeaderboard.lua` (`escortLeaderboardRequest` / `escortLeaderboard`) → `client/escort.lua` → Angular (`BJEscortLeaderboard`).
- **BeamMP API и ассеты:** вызываемые `MP.RegisterEvent`, `MP.CreateEventTimer`, `MP.GetPlayerName` и `MP.GetPositionRaw` присутствуют в `v2.0.1`; ссылки на клиентские ассеты режимов `football`, `escort` и `avalanche` разрешаются.

## Границы проверки

Статическая сверка подтверждает согласованность файлов, импортов и контрактов событий для сборки пакета поверх `v2.0.1`. Она **не заменяет** проверку в запущенных BeamNG.drive, BeamMP-сервере и CEF UI — живая работа физики, моделей, префабов, сетевого транспорта и матчей подтверждается игровой приёмкой ([verification.md](verification.md)).

## Лицензия и авторство

Проект основан на [foodcache3/BeamJoy-Revived](https://github.com/foodcache3/BeamJoy-Revived) и распространяется по лицензии [GPL-3.0](../LICENSE). При любых правках и сборке сохраняй `LICENSE`, исходные уведомления авторства и неизменяемые файлы базы за пределами `BeamJoyClient/` и `BeamJoyServer/`.
