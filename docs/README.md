# Документация разработчика

[← На главную (RU)](../README.md) · [English overview](../README.en.md)

| Документ | Назначение |
| :--- | :--- |
| [AGENTS.md](../AGENTS.md) | Правила работы агентов, границы и безопасность |
| [LEAD.md](LEAD.md) | Постановка задач для Worker и контроль этапов |
| [workflow.md](workflow.md) | Ветки (`development` / `main`), задачи, PR и `scripts/task.py` |
| [verification.md](verification.md) | Офлайн-проверка `scripts/check.py`, CI и сценарии игровой приёмки |
| [FILE_MAP.md](FILE_MAP.md) | Карта файлов, точек входа и игровых маршрутов |
| [COMPATIBILITY.md](COMPATIBILITY.md) | Закреплённая база upstream, аудит совместимости и лицензия |
| [BUILD.md](BUILD.md) | Воспроизводимая сборка пакета поверх upstream |
| [DEPLOY.md](DEPLOY.md) | Ручная установка на Windows, резервная копия и откат |
| [game-acceptance/launch-and-connect.md](game-acceptance/launch-and-connect.md) | Подготовка BeamMP-среды, подключение клиента и BeamMCP |

## Полезные ссылки

- [Задачи (GitHub Issues)](https://github.com/regdoll01/beamjoy-overlay/issues) — единственный источник текущих статусов и открытых блокеров.
- [CI: офлайн-проверки и регрессии](../.github/workflows/overlay-regression.yml)
- [CI: сборка и тесты установки](../.github/workflows/overlay-package.yml)
