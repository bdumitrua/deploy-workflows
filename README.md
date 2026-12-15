# deploy-workflows

Общий GitHub Actions workflow для деплоя проектов на мои серверы. Он
собирает образы проекта, кладёт их в ghcr.io и передаёт деплой
deploy-gate на сервере. Сервер устроен в репозитории
[infra](https://github.com/bdumitrua/infra) (приватный), там же контракт:
разделы «Как подключить проект» и «deploy-gate». Второй workflow,
`rollback.yml`, откатывает прод на прошлый релиз (раздел «Откат»).

Репозиторий публичный, потому что workflow из приватного репозитория
нельзя вызвать из публичного. Секретов здесь нет, только логика; секреты
лежат в репозиториях проектов.

## Подключить проект

`.github/workflows/deploy.yml` в проекте:

```yaml
name: deploy

on:
  push:
    branches: [main]
  workflow_dispatch:

jobs:
  deploy:
    uses: bdumitrua/deploy-workflows/.github/workflows/deploy.yml@v1
    permissions:
      contents: read
      packages: write
    with:
      project: pibblechess
      images: |
        [
          {"name": "web", "context": "backend", "target": "web",
           "contexts": {"caddy": "docker/caddy"}},
          {"name": "app", "context": "backend", "target": "prod",
           "contexts": {"openings": "frontend/src/lib/openings/data"}},
          {"name": "engine", "context": "backend", "target": "engine",
           "contexts": {"openings": "frontend/src/lib/openings/data"}},
          {"name": "frontend", "context": "frontend", "target": "prod",
           "args": {"SITE_URL": "https://pibblechess.com"}}
        ]
    secrets:
      DEPLOY_HOST: ${{ secrets.DEPLOY_HOST }}
      DEPLOY_PORT: ${{ secrets.DEPLOY_PORT }}
      DEPLOY_KEY: ${{ secrets.DEPLOY_KEY }}
      DEPLOY_KNOWN_HOSTS: ${{ secrets.DEPLOY_KNOWN_HOSTS }}
```

Входы:

- `project`: имя папки проекта на сервере (`/srv/projects/<project>`),
  подходит под `^[a-z0-9][a-z0-9-]{0,62}$`.
- `images`: JSON-массив образов. Поля каждого:
  - `name` (обязательно): часть имени образа, строчные буквы, цифры и `-`;
  - `context` (обязательно): папка сборки относительно корня репозитория;
  - `file`: Dockerfile относительно `context`, по умолчанию `Dockerfile`;
  - `target`: стадия Dockerfile;
  - `args`: build-args, объект строк. Попадают в образ, поэтому только
    несекретные значения.
  - `contexts`: именованные контексты сборки (`COPY --from=<имя>`), объект
    «имя: папка относительно корня репозитория».
- `ref`: полный SHA уже выкаченного коммита. С ним workflow ничего не
  собирает и отдаёт gate образы и файлы этого коммита. Его передаёт откат
  (`rollback.yml`), в проекте он не нужен.

Каждый образ уходит в `ghcr.io/<владелец>/<project>-<name>:<полный SHA
коммита>`, только `linux/amd64`. В `docker-compose.prod.yml` проекта он
указан как `image: ghcr.io/bdumitrua/<project>-<name>:${TAG:?}`. Несколько
сервисов могут брать один образ (например, `backend` и `scheduler`).

Секреты проекта (GitHub → Settings → Secrets and variables → Actions) и
как их получить: README infra, «Секреты в репозитории проекта».

## Что делает workflow

1. Берёт коммит запуска (`github.sha`), а если задан `ref`, то его и сразу
   переходит к шагу 4.
2. Входит в ghcr.io через `GITHUB_TOKEN`.
3. Собирает и пушит с тегом SHA только те образы, которых с этим тегом
   ещё нет в ghcr.io: повторный запуск ничего не пересобирает. Сборка идёт
   параллельно (`docker buildx bake`, кэш в кэше GitHub Actions). Если
   ghcr.io ответил непонятной ошибкой, запуск падает, а не собирает заново.
4. Собирает несжатый tar из того же коммита (`git archive`):
   `docker-compose.prod.yml` и deploy/remote.sh, если он есть.
5. `ssh -p $DEPLOY_PORT deploy@$DEPLOY_HOST deploy <project> <sha>`,
   архив на stdin. Ключ сервера проверяется только по
   `DEPLOY_KNOWN_HOSTS`. Вывод gate попадает в лог, ошибка gate роняет
   запуск.

Два деплоя одного проекта не идут одновременно: job стоит в группе
`concurrency` `deploy-<project>` от сборки до ответа gate. Из ожидающих
запусков GitHub оставляет только последний.

Секреты передаются только в шаг ssh, и он удаляет файлы ключа и
known_hosts при выходе, так что завершающие шаги других actions их не
найдут. Это не изоляция:
все шаги идут на одной машине под одним пользователем, поэтому сторонние
actions (checkout, login, buildx) прибиты к SHA коммита.

## Откат

Кнопка: Actions → `rollback` → «Run workflow». Откатывает последний
деплой, зелёный он или красный, на релиз перед ним и открывает PR, который
отменяет в ветке деплоя всё, что было между ними.

### Подключить

`.github/workflows/rollback.yml` в проекте:

```yaml
name: rollback

on:
  workflow_dispatch:
    inputs:
      to:
        description: "Commit to roll back to (empty: the release before the last deploy)"
        required: false

jobs:
  rollback:
    uses: bdumitrua/deploy-workflows/.github/workflows/rollback.yml@v1
    permissions:
      actions: read
      contents: write
      packages: write
      pull-requests: write
    with:
      project: pibblechess
      to: ${{ inputs.to }}
    secrets:
      DEPLOY_HOST: ${{ secrets.DEPLOY_HOST }}
      DEPLOY_PORT: ${{ secrets.DEPLOY_PORT }}
      DEPLOY_KEY: ${{ secrets.DEPLOY_KEY }}
      DEPLOY_KNOWN_HOSTS: ${{ secrets.DEPLOY_KNOWN_HOSTS }}
```

И один раз в настройках репозитория проекта: Settings → Actions → General
→ Workflow permissions → «Allow GitHub Actions to create and approve pull
requests». Без этой галочки GitHub не даст workflow открыть PR.

`packages: write` нужен только потому, что его запрашивает `deploy.yml`;
при откате ничего не пушится.

Входы:

- `project`: как у деплоя.
- `to`: коммит одного из прошлых успешных деплоев, полный или короткий SHA.
  Пусто: релиз перед последним деплоем.

Что выкатывалось, откат узнаёт по истории запусков `deploy.yml` проекта:
workflow деплоя в проекте называется именно так.

### Что делает

1. Находит последний запуск деплоя. Его и откатывает, успешный или
   упавший. Отменённые и пропущенные запуски не в счёт: до сервера они не
   дошли. Если деплой ещё идёт или ждёт очереди, откат отказывается.
2. Выбирает, куда откатиться: `to` или последний успешный деплой до
   откатываемого с другим коммитом. Релизы, которые уже откатывали,
   целью не бывают.
3. Выкатывает этот коммит через `deploy.yml` с `ref`: образы уже в ghcr.io,
   сборки нет. Если образа нет, gate падает на `pull` до перезапуска
   контейнеров.
4. Помечает тегом `rolled-back/<sha>` в репозитории проекта каждый релиз,
   выкаченный после цели: по этим тегам следующий откат их пропустит.
5. Открывает PR из ветки `rollback/<sha>` в ветку откатываемого деплоя
   (`main`, `production`, любую). В нём один коммит, который отменяет
   изменения между целью и откатываемым релизом. Коммиты, попавшие в
   ветку после деплоя, остаются. Если они правят те же строки, PR не
   откроется: прод уже откачен, а команда для отката ветки руками будет в
   логе.

Файлы в `.github/workflows` откат не трогает: GitHub не даёт workflow их
менять, а их откат мог бы удалить саму кнопку отката. Проверки на PR не
запускаются: GitHub не стартует workflow от изменений, сделанных через
`GITHUB_TOKEN`.

PR открывается через REST API. Сразу после push GitHub иногда отвечает
ошибкой сервера, поэтому шаг ждёт, ищет PR (он мог открыться несмотря на
ошибку) и, если его нет, пробует ещё раз.

Повторный запуск ничего не удваивает: тот же релиз выкатывается ещё раз,
второго тега и второго PR не будет. Если PR уже влит, закрыт или ветку
откатили руками, новый не открывается. Если тот же релиз уже откатывали
на другую цель (например, сначала на прошлый релиз, потом через `to`
дальше) и тот PR влит или открыт, нового PR не будет: запуск упадёт, и в
логе будет команда, чтобы докатить ветку руками, или совет закрыть старый
PR и перезапустить job.

### Что нужно знать

- Миграции не откатываются: старый код работает с новой схемой базы.
  Поэтому миграция не удаляет и не переименовывает то, чем пользуется
  текущий код. Сначала релиз, где код перестал использовать колонку,
  удаление колонки следующим релизом.
- Миграцию, которая уже выполнилась на проде, не исправлять в её файле:
  исправленная версия не запустится. Исправлять новой миграцией.
- Вернуть откаченные изменения: `git revert` коммита отката, затем
  исправление поверх. Повторное слияние той же ветки их не вернёт: git
  считает её коммиты уже влитыми.
- «Re-run all jobs» у старого запуска деплоя тоже выкатывает его коммит
  без сборки, но для отката это новый деплой: следующий откат отменит
  именно его.
- Образы с SHA-тегами из ghcr.io не удалять: без образа откат на этот
  коммит невозможен.
- Без GitHub Actions откат делается руками из клона проекта (README infra,
  раздел «deploy-gate»).

## Версии

Проекты вызывают `@v1`. Совместимое изменение: влить в `main`, затем
передвинуть тег:

```bash
git tag -f v1 && git push -f origin v1
```

Несовместимое (новые обязательные входы, другие имена образов): тег `v2`,
проекты переходят на него сами. `rollback.yml` вызывает `deploy.yml@v1`:
в `v2` эту ссылку тоже поменять.

## Проверки

```bash
scripts/check.sh                  # actionlint (с shellcheck для run:), shfmt, shellcheck, тест отката
scripts/check.sh --fix <файлы>    # сначала отформатировать эти shell-файлы
```

Всё запускается в одноразовых Docker-контейнерах. Тот же скрипт гоняет CI
этого репозитория. Тест отката (`tests/rollback.test.sh`) вырезает шаги
выбора релиза и открытия PR из `rollback.yml` и гоняет их на поддельном
`gh` и временных git-репозиториях. Сборку, push, вызов gate, теги и сам PR
в GitHub проверяет только живой запуск.
