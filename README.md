# deploy-workflows

Общий GitHub Actions workflow для деплоя проектов на мои серверы. Он
собирает образы проекта, кладёт их в ghcr.io и передаёт деплой
deploy-gate на сервере. Сервер устроен в репозитории
[infra](https://github.com/bdumitrua/infra) (приватный), там же контракт:
разделы «Как подключить проект» и «deploy-gate».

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

Каждый образ уходит в `ghcr.io/<владелец>/<project>-<name>:<полный SHA
коммита>`, только `linux/amd64`. В `docker-compose.prod.yml` проекта он
указан как `image: ghcr.io/bdumitrua/<project>-<name>:${TAG:?}`. Несколько
сервисов могут брать один образ (например, `backend` и `scheduler`).

Секреты проекта (GitHub → Settings → Secrets and variables → Actions) и
как их получить: README infra, «Секреты в репозитории проекта».

## Что делает workflow

1. Берёт коммит запуска (`github.sha`).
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

«Re-run all jobs» у запуска с нужным коммитом: workflow не пересобирает
образы, а выкатывает уже лежащие в ghcr.io, файлы берутся из того же
коммита. Повторный деплой тега даёт тот же результат.

GitHub даёт перезапустить запуск только в течение 30 дней. Откат на более
старый коммит делается руками из клона проекта (README infra, раздел
«deploy-gate»). Образы с SHA-тегами из ghcr.io не удалять: если образа
нет, повторный запуск соберёт его заново, уже не тем же.

## Версии

Проекты вызывают `@v1`. Совместимое изменение: влить в `main`, затем
передвинуть тег:

```bash
git tag -f v1 && git push -f origin v1
```

Несовместимое (новые обязательные входы, другие имена образов): тег `v2`,
проекты переходят на него сами.

## Проверки

```bash
scripts/check.sh                  # actionlint (с shellcheck для run:), shfmt, shellcheck
scripts/check.sh --fix <файлы>    # сначала отформатировать эти shell-файлы
```

Всё запускается в одноразовых Docker-контейнерах. Тот же скрипт гоняет CI
этого репозитория. Сборку, push и вызов gate проверяет только живой деплой.
