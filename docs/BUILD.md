# Сборка BeamJoy с overlay

## Статус совместимости

Сборка не выбирает `latest` и не принимает совпадение `buildversion` за доказательство совместимости. `AGENTS.md` закрепляет upstream `v2.0.1` (`e4dee2d90e65fca9e7c30addc1709fcc6f3c5397`); сборщик принимает только этот полный commit. `SOURCE_NOTES.md` фиксирует, что происхождение overlay с client/server builds 2793/2511 и совместимость его файлов с `v2.0.1` не установлены, поэтому production build пока заблокирован.

В рамках формата упаковки, как требует Issue #25, сверены [официальный релиз `v2.1.1`](https://github.com/foodcache3/BeamJoy-Revived/releases/tag/v2.1.1), инструкции по [установке](https://beamjoy.net/docs/install/), [совместимости](https://beamjoy.net/docs/compatibility/) и [обновлению](https://beamjoy.net/docs/updating/), а также [updater на теге `v2.1.1`](https://github.com/foodcache3/BeamJoy-Revived/blob/v2.1.1/BeamJoyServer/services/updater.lua). Структура пакета и назначение трёх компонентов использованы только как форматный справочник; API и код новой upstream-версии не переносились. Рабочая база остаётся закреплённой на `v2.0.1`. Updater, команды и источник обновления здесь не изменяются.

Поэтому production сборка сейчас намеренно заблокирована. Сборщик и развёртывание проверяются на временных fixture; fixture-архив не является BeamJoy сборкой и не предназначен для игры или сервера.

## Подтвердить исходный снимок

Владелец должен передать проверенный source snapshot или архив и манифест, включающий:

- `schema_version: 1`, `repository: foodcache3/BeamJoy-Revived` и полный `upstream_commit`;
- SHA-256 именно исходного архива и его точный URL (для GitHub Actions — source ZIP этого commit);
- `compatible_overlay_commit` — полный commit overlay, к которому относятся проверки;
- `compatibility_status: confirmed`, ссылку на проверяемые evidence, имя подтвердившего владельца и дату.

Подтверждение должно установить происхождение/совместимость деревьев client и server, а также API, ассетов Football/Escort/Avalanche, BeamMP и лидербордов. Потребуются отдельные игровые проверки по Issue #8/#9. Один только upstream release, build number, тест fixture или статическая сборка не заменяют это подтверждение. До него не добавляй подтверждённый манифест и не запускай production режим.

Пример формы манифеста (значения `example` не являются подтверждением):

```json
{
  "schema_version": 1,
  "repository": "foodcache3/BeamJoy-Revived",
  "upstream_commit": "<40-char commit>",
  "archive_url": "https://github.com/foodcache3/BeamJoy-Revived/archive/<commit>.zip",
  "archive_sha256": "<64-char sha256>",
  "compatible_overlay_commit": "<40-char overlay commit>",
  "compatibility_status": "unconfirmed",
  "evidence_url": "<reviewable evidence>",
  "confirmed_by": "<owner>",
  "confirmed_at": "YYYY-MM-DD"
}
```

## Fixture проверки

Запусти Python 3.12 из корня репозитория:

```powershell
python tests/test_build_overlay.py
```

Тесты создают крошечное временное upstream дерево, накладывают заменённые и новые файлы, собирают пакет, проверяют сохранение исходных файлов/hooks/licenses, структуру обоих ZIP, хеши и отказ для неизвестной базы и опасного архива. В рабочий репозиторий тестовая база не копируется.

GitHub Actions `Overlay package` запускает те же тесты на pull request и дополнительно тестирует установку/откат на Windows fixture. Ручной режим `fixture` повторяет эти проверки. Он не публикует игровую сборку.

## Production сборка

Только после подтверждения совместимости добавь проверенный файл `scripts/upstream-compatibility.json` в `main`, проверь его через review и открой **Actions → Overlay package → Run workflow**. Выбери `production`, укажи URL архивного ZIP, который соответствует полному commit из манифеста, SHA-256 архива и путь манифеста. Workflow разрешает production только с `main`, заново проверяет манифест, хеш и исходное дерево, затем создаёт artifact с `BeamJoy-Overlay.zip` и `BeamJoy-Overlay.manifest.json` на 14 дней.

Сборщик скачивает базу во временный каталог, накладывает только `BeamJoyClient/` и `BeamJoyServer/`, сверяет сохранность всех файлов исходного дерева и создаёт структуру:

```text
Client/BJ.zip                    # содержимое BeamJoyClient в корне ZIP
Server/BeamJoyServer/            # с наложенным BeamJoyServer
Server/BeamJoyServerHooks/       # оригинальные hooks
LICENSE / NOTICE / ...           # если присутствуют в корне upstream
```

ZIP имеет воспроизводимые записи; manifest фиксирует upstream commit/hash, overlay commit, версии клиента/сервера, заменённые/добавленные файлы, SHA-256 всех файлов пакета и хеш самого пакета. Полное upstream дерево не попадает в overlay Git. Workflow использует только GitHub-hosted runner, `contents: read`, не публикует Release и не запускает deploy. `/bjupdate` и его источник не меняются.
