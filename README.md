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
  <a href="#установка">Установка</a> ·
  <a href="#проверка">Проверка</a> ·
  <a href="#контакты">Контакты</a>
</p>

---

**BeamJoy Overlay** — расширение [BeamJoy-Revived](https://github.com/foodcache3/BeamJoy-Revived) для BeamNG.drive и BeamMP. Репозиторий хранит только клиентские и серверные изменения overlay (`BeamJoyClient/` и `BeamJoyServer/`), тесты, сборщик и скрипты безопасной установки без копирования полного дерева upstream.

Актуальные изменения — в [CHANGELOG.md](CHANGELOG.md), задачи — в [GitHub Issues](https://github.com/regdoll01/beamjoy-overlay/issues).

## Игровые режимы

| Режим | Суть |
| :--- | :--- |
| ⚽ **Футбол** | Автомобильный футбол: забивайте голы, выигрывайте матчи и поднимайтесь в таблице лидеров. |
| 🚚 **Эскорт** | Командное сопровождение груза: защищайте его или пытайтесь остановить соперников. |
| 🏔️ **Лавина** | Доберитесь до финиша, уклоняясь от падающих препятствий. |

## Особенности

- Игроки сами создают лобби и присоединяются к сессиям.
- Разные режимы для командной игры и соревнований поверх базового BeamJoy-Revived.
- Воспроизводимая сборка поверх закреплённого архива upstream и безопасная установка с резервной копией и откатом.

## Установка

1. Установите **BeamJoy-Revived v2.0.1** на сервер BeamMP. Оверлей рассчитан именно на эту базовую версию.
2. На странице [релизов BeamJoy Overlay](https://github.com/regdoll01/beamjoy-overlay/releases) скачайте `BeamJoy-Overlay.zip` (последний выпуск — **v0.1.0**). Распакуйте его в отдельную временную папку.
3. Остановите сервер. Сохраните резервные копии трёх текущих компонентов из `Resources`: `Client/BJ.zip`, `Server/BeamJoyServer/` и `Server/BeamJoyServerHooks/`. Держите копии вне папки сервера.
4. Скопируйте из распакованного архива в `Resources` ровно эти три компонента с заменой: `Client/BJ.zip`, `Server/BeamJoyServer/`, `Server/BeamJoyServerHooks/`.
5. Запустите сервер и подключитесь клиентом. В `Server.log` и `beamng.log` проверьте строки `BeamJoyServer loaded` и `BeamJoyClient loaded`: в обеих должно быть `overlay v0.1.0` и одинаковые 12 символов идентификатора сборки после версии.

Если запуск не удался, остановите сервер, верните три компонента из резервной копии на прежние места и запустите его снова. Данные и конфигурацию сервера заменять не нужно.

## Проверка

Из корня репозитория запустите `python -B scripts/check.py`. Проверка исходников и тестов не заменяет проверку в игре.

## Контакты

По вопросам, замечаниям и предложениям — Discord: `regdoll`.

---

<p align="center">
  Основано на <a href="https://github.com/foodcache3/BeamJoy-Revived">BeamJoy-Revived</a> · <a href="LICENSE">GPL-3.0</a><br>
  Авторство и исходные лицензии сохранены.
</p>
