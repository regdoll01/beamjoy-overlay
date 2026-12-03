# Аудит совместимости с BeamJoy-Revived v2.0.1

## Проверенная пара исходников

- Upstream: [`foodcache3/BeamJoy-Revived` v2.0.1, commit `e4dee2d90e65fca9e7c30addc1709fcc6f3c5397`](https://github.com/foodcache3/BeamJoy-Revived/commit/e4dee2d90e65fca9e7c30addc1709fcc6f3c5397).
- Исходный архив этого commit: [GitHub source ZIP](https://github.com/foodcache3/BeamJoy-Revived/archive/e4dee2d90e65fca9e7c30addc1709fcc6f3c5397.zip), SHA-256 `f118b5f8bd03481b222cfa13834397fb1a5acc66f44937f889e1bb79eaa27afa`.
- Overlay source: compatibility review pins commit [`9cf68d648f4549fb579fb67a4a1caf18b36a18cab5e0f6488efc479558849885`](https://github.com/regdoll01/beamjoy-overlay/commit/9cf68d648f4549fb579fb67a4a1caf18b36a18cab5e0f6488efc479558849885). Он включает весь runtime-код исходного overlay commit `4ca84c2dbf7b146cd00e793f336c41861f500566da7217f4298bd3cfbc9dd938` и явную client-маршрутизацию двух сообщений Escort leaderboard в `escort.lua`, проверенную в этом аудите.

Владелец подтвердил, что исходной базой проекта был v2.0.1, client/server builds 2752/2478. Overlay labels 2793/2511 были вручную изменены и не использовались как доказательство происхождения. Сопоставление ниже подтверждает совместимость кода со снимком v2.0.1; оно не восстанавливает историю происхождения каждого файла overlay.

## Сравнение деревьев и API

Сверены все файлы `BeamJoyClient/` и `BeamJoyServer/` overlay с соответствующими каталогами точного v2.0.1. Overlay содержит 107 файлов: 72 новых, 34 заменённых и один совпадающий с upstream. Ни один файл upstream не удаляется. Сборщик дополнительно проверяет сохранность всех upstream-файлов, включая файлы вне двух каталогов overlay, и копирует оригинальные `BeamJoyServerHooks` и корневые файлы лицензии.

Для загрузчиков и межмодульных вызовов:

- Все 122 объявленные зависимости серверных Lua-модулей разрешаются в исходном upstream или overlay. Динамическая загрузка через `BeamJoyServer.lua` охватывает сервисы, DAO и зависимости модулей.
- Проверены 232 вызова `services_*`/`dao_*`: вызываемые функции экспортируются соответствующим базовым или overlay-модулем.
- Все 75 зависимостей `beamjoy_*` клиентского `main.lua` разрешаются в v2.0.1 + overlay; 429 проверенных межмодульных ссылок ведут к существующим экспортам, включая два вызова нового Escort event bridge.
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

Независимая read-only сверка подтвердила серверную загрузку сервисов/DAO, BeamMP hooks и ресурсные ссылки, а также выявила отсутствующий client bridge Escort leaderboard. Bridge добавлен в runtime commit и покрыт регрессионным утверждением для обоих направлений сообщений. Финальный review PR #35 на snapshot `f78c86995a3dd542e87c19b7f1664479b41305d55300572467422e6e0a0e2ee5` не нашёл блокирующих замечаний. Ревьюер проверял read-only локальный снимок; в его сессии API GitHub вернул 404 при повторном получении PR diff. Это статическое ревью, не игровая проверка.

## Вывод и предел проверки

**Статическая совместимость overlay с исходным BeamJoy-Revived v2.0.1 подтверждена.** Можно собирать пакет поверх указанного неизменённого архива. Производственная упаковка не меняет upstream за пределами наложения двух overlay-каталогов; штатный updater, его команды и источник, а также игровые правила не менялись.

После финальной правки мостов пакет собран 2026-12-03 из этого source ZIP с compatibility commit `9cf68d648f4549fb579fb67a4a1caf18b36a18cab5e0f6488efc479558849885`. Локальный `artifacts/v2.0.1/BeamJoy-Overlay.zip` имеет SHA-256 `29eeb179870c30c3a0e2579f6d68cee9011434dca779a626324ea5faed91961a`; проверено, что вложенный `Client/BJ.zip` содержит оба моста Escort leaderboard. Внешний manifest `artifacts/v2.0.1/BeamJoy-Overlay.manifest.json` указывает этот compatibility commit, SHA-256 upstream-архива, labels overlay `2793/2511`, 34 замены, 72 новых файла и сохранение всех 581 файлов исходного дерева. Артефакт находится в локальной рабочей копии; он не опубликован как Release и не развёртывался.

Этот статический аудит не является игровой приёмкой: во время него не запускались BeamNG.drive, BeamMP server или CEF UI. Работа моделей/prefab, сетевого транспорта, игровых hooks и матчей здесь не подтверждена. Отчёт не устанавливает последующий статус игрового теста; актуальная запись о нём находится в [PROGRESS.md](../PROGRESS.md). Пакет не устанавливался и не развёртывался на live-сервер.
