# Источник исходников и лицензия

Часть файлов взята из форка [foodcache3/BeamJoy-Revived](https://github.com/foodcache3/BeamJoy-Revived) или основана на нём. Это справочный источник, не remote нашего репозитория. Сохраняй условия GPL-3.0 и исходные уведомления авторства в производных файлах.

Владелец указал базу BeamJoy 2.0.1. Upstream-тег [v2.0.1](https://github.com/foodcache3/BeamJoy-Revived/releases/tag/v2.0.1) разрешается в commit `e4dee2d90e65fca9e7c30addc1709fcc6f3c5397` (client 2752, server 2478). Это подтверждает upstream-ревизию релиза, но не доказывает, что локальная копия overlay была снята именно с неё: исходная история локальной копии не сохранена, а commit для каждого файла не установлен.

На 2026-12-03 последний опубликованный upstream-релиз — [v2.1.1](https://github.com/foodcache3/BeamJoy-Revived/releases/tag/v2.1.1), commit `cbf92ff985349f13166fc2e9fd289bbbdf426ad9` (client 2785, server 2497). По сравнению с v2.0.1 upstream указывает 32 commit и 143 изменённых файла (+12 967/−350 строк); обновление затрагивает и клиент, и сервер. В release notes заявлены BeamNG.drive 0.40, новые гоночные фазы и стартовые типы, pit stops, исправления производительности и расширение plugin API. Сравнение затрагивает, среди прочего, client `raceRunner.lua`, `races.lua`, `pits.lua`, `pluginUi.lua`, server `BeamJoyAPI.lua`, `services/api.lua`, `services/racePhases.lua` и новые сервисы pit stops. В списке сравнения нет очевидного lock-файла/манифеста runtime-зависимостей; release notes не сообщают о новой runtime-зависимости. Это не заменяет проверку способа установки и требований релиза. v2.1.1 — кандидат для последующего переноса, а не подтверждённая совместимая цель для overlay.

## Предварительная карта выборочного переноса

Эти группы определены по текущей структуре репозитория и нужны для будущей классификации. Из-за отсутствия исходной истории их нельзя считать доказанным списком файлов, изменённых относительно 2.0.1.

| Группа | Пути overlay | Решение при восстановлении базы |
| --- | --- | --- |
| Общие точки интеграции клиента | `BeamJoyClient/lua/ge/extensions/beamjoy/main.lua`, `mainNav.lua`, `vehicles.lua`, `context.lua`, `props.lua`, общие UI shell/windows и локали | Сопоставить с v2.1.1 по одному файлу. Сначала сохранить исправления upstream, затем вручную перенести только необходимые хуки и интеграцию режимов. |
| Общие точки интеграции сервера | `BeamJoyServer/BeamJoyServer.lua`, `services/crews.lua`, `services/permissions.lua`, `services/vehicles.lua`, локали | Сверить загрузку, права, Crew routing, vehicle API и API вызовов; не заменять целиком. |
| Режимы и связанные данные overlay | клиентские `football*`, `escort*`, `avalanche*` Lua/UI; серверные `football*`, `escort*`, `avalanche*` services/DAO/Grid; `BeamJoyClient/art/*`, bundled activities | Сохранить как overlay-функциональность. Переносить только изменения совместимости, необходимые после сравнения API; отдельно проверять ассеты, форматы и сетевую синхронизацию. |
| Тесты и рабочие документы | `tests/*`, `.github/workflows/overlay-regression.yml`, `AGENTS.md`, `docs/*`, `SOURCE_NOTES.md`, `PROGRESS.md`, `DIARY.md` | Сохранить собственные тесты и документацию; обновлять их вместе с переносимыми контрактами и проверками. |

## Решение и безопасные следующие шаги

Слепой перенос не выполнялся: сопоставление семи общих ключевых файлов не установило их исходные версии. Поэтому API и структуру v2.1.1 удалось оценить на уровне release notes и списка изменённых upstream-файлов, но проверить конкретную совместимость каждого локального вызова нельзя. Сначала нужно восстановить базовую копию или происхождение файлов; затем проверить загрузчики и client/server API, версии и конфигурацию зависимостей, а также провести file-by-file сравнение. Переносить только необходимые изменения, сохраняя локальные режимы, исправления upstream, GPL-3.0 и авторские уведомления. До этого версия локальной базы и совместимость переноса остаются неподтверждёнными.

## Текущий upstream и пределы установления исходной ревизии

Срез сверён 2026-12-03 по upstream refs, release notes и файлам buildversion. Подтверждённые теги v2.0.1 и v2.1.1, их commits и builds, а также сравнение 32 commits/143 файлов остаются в разделе выше.

- Текущий upstream [main на `bdbf1fc5c38c38dc8361bcd874dbde21db38eb73`](https://github.com/foodcache3/BeamJoy-Revived/commit/bdbf1fc5c38c38dc8361bcd874dbde21db38eb73) сообщает client/server 2785/2498 и находится на 7 commits и 6 файлах дальше стабильного v2.1.1. Это текущая ветка разработки, не более новый опубликованный стабильный релиз.
- Upstream [`development` на `1b0aaa740c3890a4c9ba4a857608909537ac568a`](https://github.com/foodcache3/BeamJoy-Revived/tree/1b0aaa740c3890a4c9ba4a857608909537ac568a) содержит [`RELEASE_NOTES.md`](https://github.com/foodcache3/BeamJoy-Revived/blob/1b0aaa740c3890a4c9ba4a857608909537ac568a/RELEASE_NOTES.md) для 2.2.0 с client/server builds 2797/2507; это не опубликованный стабильный релиз.

Текущий overlay сообщает client/server builds 2793/2511 в [`BeamJoyClient/lua/ge/extensions/beamjoy/buildversion`](https://github.com/regdoll01/beamjoy-overlay/blob/main/BeamJoyClient/lua/ge/extensions/beamjoy/buildversion) и [`BeamJoyServer/buildversion`](https://github.com/regdoll01/beamjoy-overlay/blob/main/BeamJoyServer/buildversion). Upstream commit [`c50ddb09b61efc3aa02dc7cae403070ddbe1f0d6`](https://github.com/foodcache3/BeamJoy-Revived/commit/c50ddb09b61efc3aa02dc7cae403070ddbe1f0d6) также сообщает client 2793, но server 2505. Совпадение client build и расхождение server build не доказывают, что этот commit был базой overlay.

В предыдущем аудите семь общих файлов overlay сравнили с v2.0.1 после нормализации переносов строк. Полных совпадений нет:

- client `BeamJoyClient/lua/ge/extensions/beamjoy/main.lua`;
- client UI `BeamJoyClient/ui/modModules/beamjoy/beamjoy.js`;
- server `BeamJoyServer/BeamJoyServer.lua`;
- server `BeamJoyServer/services/crews.lua`;
- server `BeamJoyServer/services/permissions.lua`;
- server `BeamJoyServer/services/vehicles.lua`;
- client `BeamJoyClient/lua/ge/extensions/beamjoy/vehicles.lua`.

Этот результат не подтверждает и не опровергает происхождение от v2.0.1 или иной ревизии. Build numbers и отдельные сравнения недостаточны для восстановления исходного дерева.

### Данные, необходимые для продолжения

Нужно предоставить pre-upload снимок client/server исходников или архив, соответствующий overlay builds 2793/2511, SHA-256 каждого переданного исходного файла и архива и манифест по файлам с путём, upstream commit/tree и сведениями о локальном patch/provenance. Исходный Git commit и метаданные экспорта полезны, если доступны. После восстановления базы отдельно проверить совместимость Football, Escort, Avalanche, UI, лидербордов и BeamMP с выбранным стабильным upstream.

До получения этих доказательств не менять базу и не переносить upstream-код. Ветка development 2.2.0 и кандидат v2.1.1 не объявляются совместимой целью. Это дополнение меняет только документацию; безопасный откат — revert документационного PR, без миграции исходников.