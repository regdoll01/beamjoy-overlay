# Исходная база и происхождение

## Подтверждённая исходная база

Владелец подтвердил исходную базу **BeamJoy-Revived v2.0.1**, client build **2752**, server build **2478**. Официальный тег [`v2.0.1`](https://github.com/foodcache3/BeamJoy-Revived/tree/v2.0.1) указывает на commit [`e4dee2d90e65fca9e7c30addc1709fcc6f3c5397`](https://github.com/foodcache3/BeamJoy-Revived/commit/e4dee2d90e65fca9e7c30addc1709fcc6f3c5397). Архив этого commit:

- URL: <https://github.com/foodcache3/BeamJoy-Revived/archive/e4dee2d90e65fca9e7c30addc1709fcc6f3c5397.zip>
- SHA-256: `f118b5f8bd03481b222cfa13834397fb1a5acc66f44937f889e1bb79eaa27afa`

SHA-256 вычислен по скачанному GitHub source ZIP; распакованный архив сообщает client/server builds 2752/2478 и содержит оригинальные `BeamJoyClient`, `BeamJoyServer` и `BeamJoyServerHooks`. Эти исходники использованы как неизменяемая база для сравнения и упаковки. Полное дерево upstream в overlay-репозиторий не добавлено.

## Build labels overlay

В overlay в файлах `BeamJoyClient/lua/ge/extensions/beamjoy/buildversion` и `BeamJoyServer/buildversion` указаны `2793` и `2511`. Владелец подтвердил, что ранее вручную менял эти обозначения для идентификации. Поэтому они не использовались для установления исходной ревизии и не считаются доказательством совместимости или несовместимости. Они остаются build labels overlay в собираемом пакете; upstream-база определяется только commit и SHA-256 выше.

Подтверждение версии базы не доказывает, что каждый файл overlay исторически получен именно из этого upstream commit: локальная история исходного overlay не восстановлена. Для Issue #25 проведено отдельное сравнение всего дерева overlay с точным исходником v2.0.1. Статический результат, проверенные контракты и ограничения записаны в [отчёте совместимости](docs/COMPATIBILITY.md).

## Лицензия

Часть overlay основана на [foodcache3/BeamJoy-Revived](https://github.com/foodcache3/BeamJoy-Revived). Сохраняй GPL-3.0, исходные LICENSE/NOTICE и уведомления авторства. Сборщик сохраняет исходные файлы базы, hooks и корневые лицензионные файлы; он изменяет только содержимое `BeamJoyClient/` и `BeamJoyServer/` при наложении overlay.

Подробности воспроизводимой упаковки, fixture-проверок и локального deploy/rollback находятся в [docs/BUILD.md](docs/BUILD.md) и [docs/DEPLOY.md](docs/DEPLOY.md). Штатный updater, его источник обновлений, команды, игровая логика, live-сервер и база не менялись.
