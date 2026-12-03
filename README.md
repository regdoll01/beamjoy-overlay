<h1 align="center">BEAMJOY OVERLAY</h1>
<p align="center"><strong>Больше игровых режимов. Один мир BeamMP.</strong></p>
<p align="center">
  <img alt="BeamMP" src="https://img.shields.io/badge/Platform-BeamMP-EE6B36?style=flat-square">
  <img alt="Lua and JavaScript" src="https://img.shields.io/badge/Code-Lua%20%2F%20JS-4356A5?style=flat-square">
  <a href="LICENSE"><img alt="GPL-3.0" src="https://img.shields.io/badge/License-GPL--3.0-238636?style=flat-square"></a>
</p>
<p align="center">
  <a href="#игровые-режимы">Режимы</a> ·
  <a href="#состояние-проекта">Статус</a> ·
  <a href="#документация">Документация</a> ·
  <a href="https://github.com/regdoll01/beamjoy-overlay/issues">Задачи</a>
</p>

---

**BeamJoy Overlay** — расширение [BeamJoy-Revived](https://github.com/foodcache3/BeamJoy-Revived) для мультиплеера BeamNG.drive через BeamMP. Проект добавляет собственные режимы и интерфейсы поверх оригинальных клиентских и серверных исходников, сохраняя подходы базового проекта.

## Игровые режимы

| Режим | Суть |
| :--- | :--- |
| ⚽ **Football** | Автомобильный футбол: матчи на аренах, голы, счёт и таблица лидеров. |
| 🚚 **Escort** | Командный режим сопровождения груза с противоборствующими сторонами. |
| 🏔️ **Avalanche** | Заезды по трассе с падающими препятствиями, где важны скорость и выживание. |

Игроки сами создают лобби и присоединяются к игровым сессиям. Независимые матчи, отдельные арены и корректная очистка объектов — важные направления разработки.

## Состояние проекта

Проект в разработке: автоматические регрессионные проверки не заменяют игровую приёмку. Актуальный статус, включая оставшиеся проверки мультисессионности, указан в [PROGRESS.md](PROGRESS.md).

- [Автоматические проверки (GitHub Actions)](https://github.com/regdoll01/beamjoy-overlay/actions/workflows/overlay-regression.yml)
- [Сборка и развёртывание — Issue #25](https://github.com/regdoll01/beamjoy-overlay/issues/25)
- [Обновление базовой версии — Issue #10](https://github.com/regdoll01/beamjoy-overlay/issues/10)

## Документация

| Документ | Назначение |
| :--- | :--- |
| [AGENTS.md](AGENTS.md) | Правила работы и текущая версия совместимости |
| [PROGRESS.md](PROGRESS.md) | Текущий статус |
| [FILE_MAP.md](docs/FILE_MAP.md) | Карта исходников |
| [SOURCE_NOTES.md](SOURCE_NOTES.md) | Источник кода и сведения о базовой версии |
| [DIARY.md](DIARY.md) | История изменений |
| [BUILD.md](docs/BUILD.md) | Воспроизводимая сборка после подтверждения базы |
| [DEPLOY.md](docs/DEPLOY.md) | Ручная установка и безопасный откат |

### Работа с проектом

Перед задачей прочитай AGENTS.md, PROGRESS.md и поручение. Изучай только нужные файлы и запускай только относящиеся к изменению проверки.

---

<p align="center">
  Основано на <a href="https://github.com/foodcache3/BeamJoy-Revived">BeamJoy-Revived</a> · <a href="LICENSE">GPL-3.0</a><br>
  Авторство и исходные лицензии сохранены.
</p>
