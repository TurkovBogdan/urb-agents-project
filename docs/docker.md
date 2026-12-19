# Сервисы окружения в Docker

> Когда читать: добавляешь в окружение сервис в Docker — перехватчик писем, базу, очередь — или меняешь его либо команды `env up` и `env down`. Общий стандарт — [README.md](README.md).

Сервисы окружения — то, что нужно стендам рядом с кодом: перехватчик писем, база, очередь. Они работают в Docker и описаны одним compose-проектом в `docker/compose.yml` корня окружения. Набор сервисов один на окружение, его делят все рабочие копии.

## Без автозапуска

На машине живут десятки окружений, и контейнеры работают только у тех, в которых сейчас идёт работа:

- у сервиса нет политики перезапуска — `restart: "no"`: он не стартует вместе с Docker и после перезагрузки;
- окружение поднимает `./project.sh env up`, а останавливает `./project.sh env down`.

По умолчанию обе команды — заготовки: отказывают и ничего не меняют, пока проект не описал свои сервисы и не заполнил `commands/env/up` и `commands/env/down`.

## Как добавить сервис

1. Описать сервис в `docker/compose.yml`:
   - образ с закреплённым тегом, не `latest`;
   - `restart: "no"`;
   - порты только на `127.0.0.1`, номера — из `.env` окружения в виде `${ПЕРЕМЕННАЯ:?…}`: без значения compose отказывает и называет переменную;
   - данные — в именованном томе.
2. Записать порты в `.env` окружения. Они не пересекаются с портами других окружений машины и лежат вне `PROJECT_PORTS` — слота, из которого порты получают рабочие копии: порт остановленного сервиса выглядит свободным, и рабочая копия могла бы его занять.
3. Добавить сервис в `env up` и `env down` — что они делают, описано ниже.
4. Пересобрать каталог — `./project.sh docs generate`, добавить проверки в `commands/test.sh` и прогнать набор. Docker в проверках поддельный, как ssh, и есть в каждой песочнице: каждый вызов — строка в `$FAKE_DOCKER_DIR/calls`, состояние — файлы рядом. Файл `running` — сервисы работают: его создаёт `compose up`, удаляет `compose down`; пока он есть, `compose ps` печатает id контейнера, а `compose port <сервис> <порт>` — содержимое файла `port.<сервис>.<порт>`, который пишет проверка. Флаг-файлы: `daemon_down` — демон не отвечает, `fail_up` — `compose up` падает на занятом порту, `recreate` — `compose up` сообщает, что пересоздал контейнер.
5. Проверить вживую: `env up`, повтор, `env down`, повтор, снова `env up` — данные сервиса на месте.

## Что делает `env up`

- До изменений проверяет compose-файл, наличие `docker`, ответ демона, порты в `.env` и что порты свободны. Порт, который уже публикует работающий контейнер сервиса (`docker compose port`), считается своим. Любой другой занятый порт — отказ: иначе compose сначала снимет работающий контейнер, а потом упадёт на привязке нового.
- Меняет окружение под блокировкой `docker/.project.sh.lock`: два запуска рядом не сталкиваются на сети и контейнерах.
- Поднимает сервисы `docker compose up --detach --wait` и ждёт, пока их healthcheck не скажет «готов».
- Печатает по строке на сервис — `started`, `already running` или `recreated`, если изменились `docker/compose.yml` или `.env`, — и адреса сервиса.
- При сбое выводит то, что сказал compose, и как посмотреть логи.

## Что делает `env down`

- Проверяет compose-файл, `docker` и демон; работает под той же блокировкой.
- Запускает `docker compose down --remove-orphans`: контейнеры и сеть удаляются, тома остаются.
- Печатает по строке на сервис — `stopped` или `not running`: остановка остановленного окружения не ошибка.

Данные сервисов удаляет только явный `docker compose -f docker/compose.yml down -v`.

## Пример: перехватчик писем

Mailpit — сервис окружения; его полная настройка описана в отдельном руководстве по Mailpit.

`docker/compose.yml`:

```yaml
name: <проект>

services:
  mailpit:
    image: axllent/mailpit:v1.34
    restart: "no"
    ports:
      - 127.0.0.1:${MAILPIT_UI_PORT:?set MAILPIT_UI_PORT in .env}:8025
      - 127.0.0.1:${MAILPIT_SMTP_PORT:?set MAILPIT_SMTP_PORT in .env}:1025
    environment:
      MP_DATABASE: /data/mailpit.db
    volumes:
      - mailpit-data:/data

volumes:
  mailpit-data:
```

`.env` окружения:

```text
MAILPIT_UI_PORT=<порт>
MAILPIT_SMTP_PORT=<порт>
```

Основа `commands/env/up` после проверок:

```bash
compose() { docker compose -f "$root/docker/compose.yml" "$@"; }

exec 8>"$root/docker/.project.sh.lock"
flock 8

running="$(compose ps --status running --quiet mailpit 2>/dev/null || true)"
out="$(compose up --detach --wait --wait-timeout 60 2>&1)" \
  || die "the services did not come up — compose said:
$out"
if [[ -z $running ]]; then echo "mailpit: started"; else echo "mailpit: already running"; fi
echo "mailpit ui: http://127.0.0.1:$MAILPIT_UI_PORT"
echo "mailpit smtp: 127.0.0.1:$MAILPIT_SMTP_PORT"
```

Вывод:

```text
mailpit: started
mailpit ui: http://127.0.0.1:<порт>
mailpit smtp: 127.0.0.1:<порт>
```
