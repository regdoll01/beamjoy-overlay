<h1 align="center">BEAMJOY OVERLAY</h1>
<p align="center"><strong>Больше игровых режимов. Один мир BeamMP.</strong></p>
<p align="center">
  <img alt="BeamMP" src="https://img.shields.io/badge/Platform-BeamMP-EE6B36?style=flat-square">
  <img alt="Lua and JavaScript" src="https://img.shields.io/badge/Code-Lua%20%2F%20JS-4356A5?style=flat-square">
  <a href="LICENSE"><img alt="GPL-3.0" src="https://img.shields.io/badge/License-GPL--3.0-238636?style=flat-square"></a>
</p>
<p align="center"><strong>Русский</strong> · <a href="README.en.md">English</a></p>
<p align="center">
  <a href="#игровые-режимы">Режимы</a> ·
  <a href="#проверка">Проверка</a> ·
  <a href="docs/README.md">Для разработчиков</a>
</p>

---

**BeamJoy Overlay** — расширение [BeamJoy-Revived](https://github.com/foodcache3/BeamJoy-Revived) для BeamNG.drive и BeamMP. Репозиторий хранит только клиентские и серверные изменения overlay (`BeamJoyClient/` и `BeamJoyServer/`), тесты, сборщик и скрипты безопасной установки без копирования полного дерева upstream.

Рабочая ветка — `development`, выпускная — `main`. Правила для агентов — [AGENTS.md](AGENTS.md), живой статус задач — в [GitHub Issues](https://github.com/regdoll01/beamjoy-overlay/issues).

## Игровые режимы

| Режим | Суть |
| :--- | :--- |
| ⚽ **Football** | Автомобильный футбол: забивайте голы, выигрывайте матчи и поднимайтесь в таблице лидеров. |
| 🚚 **Escort** | Командное сопровождение груза: защищайте его или пытайтесь остановить соперников. |
| 🏔️ **Avalanche** | Доберитесь до финиша, уклоняясь от падающих препятствий. |

## Особенности

- Игроки сами создают лобби и присоединяются к сессиям.
- Разные режимы для командной игры и соревнований поверх базового BeamJoy-Revived.
- Воспроизводимая сборка поверх закреплённого архива upstream и безопасная установка с резервной копией и откатом.

## Проверка

Из корня репозитория:

```sh
python -B scripts/check.py
git diff --check
```

На Windows дополнительно проверяется установщик:

```powershell
pwsh -NoProfile -File .\tests\deploy_overlay_regression.ps1
```

Подробнее о слоях проверки и ручной игровой приёмке — в [docs/verification.md](docs/verification.md).

## Документация

- [Оглавление документации разработчика](docs/README.md)
- [Порядок работы: ветки, Issues, PR и `task.py`](docs/workflow.md)
- [Карта файлов и точек входа](docs/FILE_MAP.md)
- [Исходная база и совместимость](docs/COMPATIBILITY.md)
- [Сборка пакета](docs/BUILD.md) и [локальная установка и откат](docs/DEPLOY.md)
- [Запуск игровой среды и подключение BeamMP/BeamMCP](docs/game-acceptance/launch-and-connect.md)

---

<p align="center">
  Основано на <a href="https://github.com/foodcache3/BeamJoy-Revived">BeamJoy-Revived</a> · <a href="LICENSE">GPL-3.0</a><br>
  Авторство и исходные лицензии сохранены.
</p>
