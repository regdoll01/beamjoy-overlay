# Исходная база и происхождение

## Подтверждённая исходная база

Владелец подтвердил, что overlay разрабатывался на **BeamJoy-Revived v2.0.1**, client build **2752** и server build **2478**. Официальный тег [v2.0.1](https://github.com/foodcache3/BeamJoy-Revived/tree/v2.0.1) указывает на commit [`e4dee2d90e65fca9e7c30addc1709fcc6f3c5397`](https://github.com/foodcache3/BeamJoy-Revived/commit/e4dee2d90e65fca9e7c30addc1709fcc6f3c5397).

- Неизменяемый source ZIP: https://github.com/foodcache3/BeamJoy-Revived/archive/e4dee2d90e65fca9e7c30addc1709fcc6f3c5397.zip
- SHA-256 архива: `f118b5f8bd03481b222cfa13834397fb1a5acc66f44937f889e1bb79eaa27afa`

Хеш рассчитан по скачанному GitHub source ZIP этого commit. В архиве обнаружены `BeamJoyClient`, `BeamJoyServer`, `BeamJoyServerHooks` и build labels 2752/2478. Эта пара commit/hash закрепляет исходник для сравнения и сборки; полное upstream-дерево в overlay-репозитории не хранится.

## Собственные build labels overlay

В `BeamJoyClient/lua/ge/extensions/beamjoy/buildversion` и `BeamJoyServer/buildversion` записаны labels `2793` и `2511`. Владелец менял их вручную для идентификации overlay. Они не доказывают исходную ревизию и не используются для выбора базы; в собранном пакете это labels overlay.

Подтверждённая база не доказывает историческое происхождение каждого локального файла. Локальная история исходного overlay не восстановлена. Сопоставление всех файлов и пределы статической проверки описаны в [COMPATIBILITY.md](docs/COMPATIBILITY.md).

## Лицензия и авторство

Overlay частично основан на [foodcache3/BeamJoy-Revived](https://github.com/foodcache3/BeamJoy-Revived). Сохраняй GPL-3.0, upstream LICENSE/NOTICE и уведомления авторства. Не удаляй и не переписывай лицензионные материалы при сборке или изменении исходников.

- [Лицензия репозитория](LICENSE)
- [Воспроизводимая сборка](docs/BUILD.md)
- [Безопасная локальная установка и откат](docs/DEPLOY.md)

Подробности установки, резервного копирования и отката находятся только в `docs/DEPLOY.md`; этот файл фиксирует provenance, labels и лицензионные ограничения.
