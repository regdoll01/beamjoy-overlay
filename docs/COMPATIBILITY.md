# Исходная база и совместимость

## Закреплённая база upstream

Единственная подтверждённая база — [BeamJoy-Revived v2.0.1](https://github.com/foodcache3/BeamJoy-Revived/tree/v2.0.1). Репозиторий, точный commit, URL и SHA-256 архива, подтверждённый overlay и сведения о согласовании — в [scripts/upstream-compatibility.json](../scripts/upstream-compatibility.json). Не используй API более новых релизов без решения владельца.

## Обозначения версий overlay (`buildversion`)

Метки `buildversion` клиента и сервера — обозначения overlay, не доказательство версии upstream или совместимости.

## Источники и проверка API

- [BeamMP Server API](https://docs.beammp.com/scripting/server/latest-server-reference/) — серверные функции и события.
- [BeamMP Client API](https://docs.beammp.com/scripting/mod-reference/) — клиентский сетевой обмен.
- [BeamNG Programming](https://documentation.beamng.com/modding/programming/) — Lua и архитектура движка.

Сначала ищи контракт в локальном коде и штатных обёртках, затем в закреплённых исходниках BeamJoy и официальной документации BeamMP/BeamNG для актуальных стабильных версий. При необходимости сверяй исходники целевой версии. Проверяй сигнатуры, контекст, зависимости/экспорты, RX/TX, UI-события и ассеты в scope задачи; неподтверждённый контракт — BLOCKED. Доступ к среде — по [AGENTS.md](../AGENTS.md).

## Результаты статической сверки с v2.0.1

- [Исходный отчёт аудита в Git](https://github.com/regdoll01/beamjoy-overlay/blob/9cf68d648f4549fb579fb67a4a1caf18b36a18cab5e0f6488efc479558849885/docs/COMPATIBILITY.md) называет собственный проверенный overlay source. Это историческое доказательство, не аудит текущего HEAD.
- Подтверждённый владельцем overlay определяется полем `compatible_overlay_commit` основного manifest. Для production сверяй оба игровых каталога с этим commit и используй [BUILD.md](BUILD.md); не переноси подтверждение на изменённый код автоматически.
- Текущий HEAD и локальный тестовый manifest сами по себе не подтверждают совместимость. Новые изменения проверяй по целевой Issue.

## Границы проверки

Статическая сверка и сборка не доказывают работу физики, моделей, префабов, транспорта, CEF UI и матчей. Нужна [игровая приёмка](verification.md).

## Лицензия и авторство

Проект основан на [foodcache3/BeamJoy-Revived](https://github.com/foodcache3/BeamJoy-Revived), лицензия [GPL-3.0](../LICENSE). Сохраняй LICENSE, уведомления авторства, hooks и неизменяемые файлы upstream вне двух overlay-каталогов; полное дерево базы не добавляй в Git.
