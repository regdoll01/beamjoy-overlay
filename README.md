# BeamJoy Overlay

Игровые режимы для [BeamJoy-Revived](https://github.com/foodcache3/BeamJoy-Revived) в BeamNG.drive и BeamMP: **Лавина**, **Футбол** и **Эскорт**. Игроки создают лобби и присоединяются к сессиям. Изменения выпуска описаны в [CHANGELOG.md](CHANGELOG.md).

## Установка v0.1.0

1. Установите **BeamJoy-Revived v2.0.1** на сервер BeamMP. Оверлей рассчитан именно на эту базовую версию.
2. На странице [релизов BeamJoy Overlay](https://github.com/regdoll01/beamjoy-overlay/releases) скачайте `BeamJoy-Overlay.zip` выпуска v0.1.0. Распакуйте его в отдельную временную папку.
3. Остановите сервер. Сохраните резервные копии трёх текущих компонентов из его `Resources`: `Client/BJ.zip`, `Server/BeamJoyServer/` и `Server/BeamJoyServerHooks/`. Держите копии вне папки сервера.
4. Скопируйте из распакованного архива в `Resources` ровно эти три компонента с заменой: `Client/BJ.zip`, `Server/BeamJoyServer/`, `Server/BeamJoyServerHooks/`.
5. Запустите сервер и подключитесь клиентом. В `Server.log` и `beamng.log` проверьте строки `BeamJoyServer loaded` и `BeamJoyClient loaded`: в обеих должно быть `overlay v0.1.0` и одинаковые 12 символов идентификатора сборки после версии.

Если запуск не удался, остановите сервер, верните три компонента из резервной копии на прежние места и запустите его снова. Данные и конфигурацию сервера заменять не нужно.

## Проверка исходников

Из корня репозитория запустите `python -B scripts/check.py`. Проверка исходников и тестов не заменяет проверку в игре.

## Контакты

По вопросам, замечаниям и предложениям — Discord: `regdoll`.

Основано на [BeamJoy-Revived](https://github.com/foodcache3/BeamJoy-Revived). Лицензия [GPL-3.0](LICENSE); авторство исходного проекта сохранено.
