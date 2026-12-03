# Аудит совместимости с BeamJoy-Revived v2.0.1

## Проверенная пара исходников

- Upstream: [`foodcache3/BeamJoy-Revived` v2.0.1, commit `e4dee2d90e65fca9e7c30addc1709fcc6f3c5397`](https://github.com/foodcache3/BeamJoy-Revived/commit/e4dee2d90e65fca9e7c30addc1709fcc6f3c5397).
- Исходный архив этого commit: [GitHub source ZIP](https://github.com/foodcache3/BeamJoy-Revived/archive/e4dee2d90e65fca9e7c30addc1709fcc6f3c5397.zip), SHA-256 `f118b5f8bd03481b222cfa13834397fb1a5acc66f44937f889e1bb79eaa27afa`.
- Overlay source: commit [`4ca84c2dbf7b146cd00e793f336c41861f500566da7217f4298bd3cfbc9dd938`](https://github.com/regdoll01/beamjoy-overlay/commit/4ca84c2dbf7b146cd00e793f336c41861f500566da7217f4298bd3cfbc9dd938). Текущие runtime-файлы `BeamJoyClient/` и `BeamJoyServer/` совпадают с этим commit; изменения Issue #25 касаются документации, сборки и проверок.

Владелец подтвердил, что исходной базой проекта был v2.0.1, client/server builds 2752/2478. Overlay labels 2793/2511 были вручную изменены и не использовались как доказательство происхождения. Сопоставление ниже подтверждает совместимость кода со снимком v2.0.1; оно не восстанавливает историю происхождения каждого файла overlay.

## Сравнение деревьев и API

Сверены все файлы `BeamJoyClient/` и `BeamJoyServer/` overlay с соответствующими каталогами точного v2.0.1. Overlay содержит 107 файлов: 72 новых, 34 заменённых и один совпадающий с upstream. Ни один файл upstream не удаляется. Сборщик дополнительно проверяет сохранность всех upstream-файлов, включая файлы вне двух каталогов overlay, и копирует оригинальные `BeamJoyServerHooks` и корневые файлы лицензии.

Для загрузчиков и межмодульных вызовов:

- Все 122 объявленные зависимости серверных Lua-модулей разрешаются в исходном upstream или overlay. Динамическая загрузка через `BeamJoyServer.lua` охватывает сервисы, DAO и зависимости модулей.
- Проверены 232 вызова `services_*`/`dao_*`: вызываемые функции экспортируются соответствующим базовым или overlay-модулем.
- Все 75 зависимостей `beamjoy_*` клиентского `main.lua` разрешаются в v2.0.1 + overlay; 427 проверенных межмодульных ссылок ведут к существующим экспортам.
- Среди 34 общих Lua-модулей не найдено удалённых экспортов `M.*`; найденные различия добавляют 7 экспортов в трёх файлах и не меняют существующий контракт upstream.

Для сетевых и UI-событий прослежены server RX handlers, прямые client send-вызовы, обобщённые Crew relay и UI listeners, включая one-use handlers. Имена событий и обработчики замыкаются через транспорт v2.0.1. В частности, Escort leaderboard проходит по цепочке:

```text
escortLeaderboard/app.js
  BJEscortLeaderboardRequest → client escort.lua
  escortLeaderboardRequest → server services/escortLeaderboard.lua
  escortLeaderboard → client escort.lua
  BJEscortLeaderboard → Angular controller
```

`toast` обрабатывается upstream `uiHelpers.lua`, а события подтверждения arena-save обслуживаются one-use API коммуникаций. Эти маршруты учтены в проверке.

Overlay вызывает BeamMP API `MP.RegisterEvent`, `MP.CreateEventTimer`, `MP.GetPlayerName` и `MP.GetPositionRaw`; все четыре имени доступны в v2.0.1. `MP.RegisterEvent` и `MP.CreateEventTimer` также применяются самим upstream загрузчиком и API. Используемые overlay client hooks и UI integration points сопоставлены с базовыми механизмами v2.0.1. Ссылки на новые overlay art assets существуют; обязательные `football`, `escort` и `avalanche` файлы присутствуют.

Независимый read-only ревьюер отдельно проверил серверную загрузку сервисов и DAO, функцию коммуникаций и UI-маршруты, hooks BeamMP, лидерборды и ссылки на новые ресурсы. Подтверждённых статических несовместимостей он не нашёл.

## Вывод и предел проверки

**Статическая совместимость overlay с исходным BeamJoy-Revived v2.0.1 подтверждена.** Можно собирать пакет поверх указанного неизменённого архива. Производственная упаковка не меняет upstream за пределами наложения двух overlay-каталогов; штатный updater, его команды и источник, а также игровые правила не менялись.

Пакет собран из этого source ZIP 2026-12-03: локальный `artifacts/v2.0.1/BeamJoy-Overlay.zip` имеет SHA-256 `29eeb179870c30c3a0e2579f6d68cee9011434dca779a626324ea5faed91961a`. Его manifest `artifacts/v2.0.1/BeamJoy-Overlay.manifest.json` указывает исходный overlay commit, SHA-256 upstream-архива, labels overlay `2793/2511`, 34 замены, 72 новых файла и сохранение всех 581 файлов исходного дерева. Артефакт находится в локальной рабочей копии; он не опубликован как Release и не развёртывался.

Это не является игровой приёмкой. В этой задаче не запускались BeamNG.drive, BeamMP server или CEF UI. Фактическую работу моделей/prefab, сетевого транспорта, игровых hooks и матчей нужно подтвердить на стороне владельца; игровая приёмка Issues #8/#9 остаётся незавершённой. Package artifact не устанавливался и не развёртывался на live-сервер.
