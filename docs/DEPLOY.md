# Безопасное локальное развёртывание

Скрипт ничего не развёртывает в CI и не останавливает/запускает BeamMP. Он устанавливает только три компонента в точно указанном сервере:

- `Resources/Client/BJ.zip`;
- `Resources/Server/BeamJoyServer/`;
- `Resources/Server/BeamJoyServerHooks/`.

`BeamJoyData`, конфигурация, лидерборды, другие каталоги `Resources`, моды и штатный updater не являются целями скрипта. `BackupRoot` обязан находиться вне всего `ServerRoot`; резервная копия содержит только эти три компонента. Сохранённые копии не удаляются автоматически.

## Постоянное разрешение на тестовый сервер

До отзыва владельцем разрешены локальная test-only сборка актуальной `development`, установка и откат, остановка, запуск и перезапуск только `127.0.0.1:30814` (при чистом запуске игры разрешено принудительное завершение процесса):

Абсолютные `ServerRoot` и `BackupRoot` хранятся в JSON `.project-local/test-server.json` корневого checkout `development` (общий для всех worktree, игнорируется Git). Worker создаёт файл только с путями, явно указанными владельцем: `Desktop\test server` и внешний `Desktop\backupBeamjoy` в его профиле. Не коммить, не публикуй и не меняй файл без поручения владельца. Нет файла, ключа или подтверждения путей — BLOCKED; не угадывай и не подставляй другой профиль.

Повторное согласование не требуется. Перед деплоем проверь реальные пути, назначение экземпляра, процесс/порт, commit/tree, provenance и SHA-256; выполни dry-run, штатно останови сервер и убедись в остановке перед `-Apply -ConfirmServerStopped`. После установки сверь хеши и оба маркера; стартовый лог сервера проверяет GameOperator при запуске, клиента — Tester. Несовпадение или неопределённость — BLOCKED. Откат разрешён только в этих границах.

Не распространяется на production, другие серверы, `main`, релизы, данные, конфиги, сторонние моды, системные/сетевые настройки и обход защит. Не заменяет игровую приёмку. Результаты — в целевой Issue.

## Ручная установка на Windows

Требуется **PowerShell 7 (`pwsh`)** — встроенный Windows PowerShell 5.1 не поддерживается.

1. Скачай `BeamJoy-Overlay.zip` и `BeamJoy-Overlay.manifest.json` из одного и того же успешного GitHub Actions run (или используй проверенную локальную сборку по [BUILD.md](BUILD.md)). Не используй fixture или артефакт из PR.
2. Подготовь уже существующий отдельный каталог резервных копий, например `D:\BeamJoy-Overlay-Backups`, вне папки сервера. Проверь точный путь сервера; он должен содержать `Resources\Client` и `Resources\Server`.
3. Останови именно этот сервер штатным способом и оставь остановленным до завершения команды. Скрипт проверяет `BeamMP-Server.exe` перед изменением и ещё раз под lock прямо перед первой заменой, но не управляет Windows service/процессом и не может запретить внешнему оператору запустить его между заменами.
4. Сначала выполни dry-run. Он является поведением по умолчанию и ничего не записывает:

```powershell
pwsh -NoProfile -File .\scripts\Deploy-Overlay.ps1 `
  -Action Install `
  -ServerRoot 'D:\BeamMP\Server' `
  -BackupRoot 'D:\BeamJoy-Overlay-Backups' `
  -ArtifactPath 'D:\Downloads\BeamJoy-Overlay.zip' `
  -ManifestPath 'D:\Downloads\BeamJoy-Overlay.manifest.json'
```

5. Сверь SHA-256 пакета со значением `package_sha256` в manifest, выбранный ServerRoot и перечисленные targets. Только после этого повтори команду с `-Apply -ConfirmServerStopped`:

```powershell
pwsh -NoProfile -File .\scripts\Deploy-Overlay.ps1 `
  -Action Install `
  -ServerRoot 'D:\BeamMP\Server' `
  -BackupRoot 'D:\BeamJoy-Overlay-Backups' `
  -ArtifactPath 'D:\Downloads\BeamJoy-Overlay.zip' `
  -ManifestPath 'D:\Downloads\BeamJoy-Overlay.manifest.json' `
  -Apply -ConfirmServerStopped
```

Параметр `-ConfirmServerStopped` — подтверждение фактической остановки процесса в рамках разрешения владельца (постоянного тестового или отдельного). Перед записью скрипт проверяет статус совместимости в manifest, SHA-256 пакета и каждого файла, повторную проверку staging-содержимого, состав и пути ZIP, отсутствие лишнего уровня в `BJ.zip`, все ancestor paths на junction/reparse points, внешний backup-каталог, процесс сервера и machine-wide mutex от параллельных установок в разных Windows sessions. При ошибке заменённые компоненты автоматически восстанавливаются; старые target-папки удаляются только после сверки установленных хешей. Путь созданной резервной копии выводится в консоль.

Если целевая папка или один из компонентов отсутствовали до установки, backup это фиксирует, а откат удалит появившийся компонент. Если установленный компонент изменён после deployment, откат откажется его перезаписывать.

## Откат

Останови сервер. Сначала запусти dry-run с точным путём резервной копии, который напечатал Install:

```powershell
pwsh -NoProfile -File .\scripts\Deploy-Overlay.ps1 `
  -Action Rollback `
  -ServerRoot 'D:\BeamMP\Server' `
  -BackupRoot 'D:\BeamJoy-Overlay-Backups' `
  -BackupPath 'D:\BeamJoy-Overlay-Backups\BeamJoyOverlay-<timestamp>-<id>'
```

После проверки добавь `-Apply -ConfirmServerStopped`. Скрипт проверит, что текущие три компонента всё ещё соответствуют установленному overlay, затем восстановит только прежние версии из этого backup. При повторном запуске уже откатанной копии скрипт откажет.

## Перенос запуска на телефон через GitHub

Локальный Windows runner удобен для нажатия **Run workflow** с телефона, но его нужно ограничить отдельным **private deployment repository**. Репозиторий здесь намеренно не создаётся, runner не регистрируется, и подключение публичного overlay workflow к домашнему компьютеру не настраивается.

Когда владелец будет готов настраивать этот путь:

1. Создай отдельный private deploy repository. Защити `main`, запрети deployment из PR и храни в нём только проверенный deploy workflow/скрипт.
2. Создай GitHub Environment, например `beamjoy-local`, с обязательным одобрением владельца. Workflow запускай вручную только с защищённого `main`; input пусть содержит ID успешного production run и ожидаемый SHA-256 package.
3. Забирай артефакт только из `regdoll01/beamjoy-overlay` через read-only токен GitHub App с доступом `Actions: read` к этому репозиторию. В workflow нужны только права чтения артефакта и запрос environment approval; не сохраняй общий PAT.
4. Зарегистрируй один выделенный Windows self-hosted runner в группе, доступной только private deploy repository. Запускай его от отдельной непривилегированной учётной записи Windows, с NTFS правами только на `ServerRoot`, отдельный `BackupRoot` и каталог runner; без администраторских прав и общего доступа к домашним файлам. Не выдавай путь сервера input-ом workflow: задай allowlisted локально защищённым параметром/переменной.
5. На ручной запуске через телефон владелец проверяет source run, artifact SHA и commit manifest, одобряет Environment, а затем подтверждает, что сервер остановлен. Deploy workflow вызывает локальный dry-run/проверку и выполняет `-Apply` только после approval. Не запускай код из pull request на self-hosted runner.
6. Если компьютер выключен или runner offline, установка ждёт доступности runner и ничего не устанавливает. Не включай автоматический stop/start, открытие портов или автоматический запуск после установки. Сначала отдельно проверь fixture.

Это справочное описание архитектуры удалённого запуска, а не активная настройка runner или развёртывание. Настройка отдельного deploy-репозитория, Environment и runner выполняется владельцем вручную.

## Локальные fixture тесты

На Windows из корня overlay выполни:

```powershell
pwsh -NoProfile -File .\tests\deploy_overlay_regression.ps1
```

Тест создаёт временный сервер и внешний backup-каталог, затем проверяет dry-run, запрет path traversal, отказ при повреждённом ZIP, install, сохранность посторонних файлов, `BeamJoyData` и конфигурации, параллельный lock и rollback. Он не открывает рабочую папку сервера.
