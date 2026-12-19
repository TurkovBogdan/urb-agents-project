# Стенд рабочей копии: dev up и dev down

> Когда читать: пишешь или меняешь команды `dev up` и `dev down` проекта — запуск и остановку стенда рабочей копии — или проверки к ним. Общий стандарт — [README.md](README.md).

Стенд рабочей копии — процессы, с которыми работают человек и агент: бэкенд, dev-сервер фронтенда, воркер. У каждой копии свой стенд на своих портах, поэтому копии работают рядом и не мешают друг другу. Стенд поднимает `./project.sh dev up [<копия>]`, останавливает `./project.sh dev down [<копия>]`.

По умолчанию обе команды — заготовки: отказывают и ничего не меняют, пока проект не заполнил `commands/dev/up` и `commands/dev/down`.

## Как устроен стенд

- Часть стенда — процесс в своей группе процессов (`setsid`): остановка доходит до всех его потомков, а стенд переживает оболочку, которая его подняла.
- У каждой части pid-файл и лог в папке стенда. Папку выбирает проект — внутри копии, в каталоге, который игнорирует её `.gitignore`: иначе стенд виден в `git status`, а `worktrees rm` отказывает.
- Часть узнают по pid-файлу, рабочей папке и маркеру — куску её командной строки (`src/app.py`, `web dev`). pid-файл, оставшийся после сбоя или перезагрузки, и pid, который с тех пор занял чужой процесс, читаются как «не работает».
- Порты — из `.env` копии.

## Что делает `dev up`

- До изменений проверяет `.env` копии, порты в нём и нужные программы. Отказ называет, что не так, и что копия не изменилась.
- Работает под блокировкой стенда: два запуска рядом не поднимают части дважды. Части блокировку не наследуют.
- Часть, которая уже работает, остаётся. Порт, который держит чужой процесс, — отказ до запуска.
- Ждёт готовности каждой части по её собственной проверке: адрес здоровья должен сказать, что приложение работает, — одного ответа 200 мало.
- Часть, которая упала или не готова в срок, — отказ с хвостом её лога. То, что поднял этот запуск, останавливается: полуподнятого стенда не остаётся.
- Печатает строку на часть — `started` или `already running`, адрес, pid — и последней строкой папку логов.

## Что делает `dev down`

- Останавливает каждую часть по её группе процессов: TERM, затем KILL, когда истёк бюджет остановки. Бюджет — время мягкой остановки приложения из `.env` и несколько секунд сверху, чтобы не оборвать работу на середине.
- Печатает строку на часть — `stopped` или `not running`. Остановка остановленного стенда — не ошибка.

## Помощники `commands/lib.sh`

| Помощник | Что делает |
| --- | --- |
| `stand_select <папка>` | задаёт папку стенда внутри копии; после `worktree_select` |
| `stand_lock` | держит блокировку стенда до конца команды |
| `stand_pid <часть> <маркер>` | pid части, если она жива и это всё ещё она |
| `stand_start <часть> <маркер> <команда…>` | запускает часть в копии в фоне; возвращается, когда часть узнаётся по маркеру |
| `stand_wait <часть> <маркер> <секунды> <проверка…>` | ждёт, пока проверка части пройдёт; упавшая или не готовая в срок часть снимает поднятое этим запуском |
| `stand_abort <сообщение>` | останавливает поднятое этим запуском и отказывает |
| `stand_state <часть>` | `started`, если часть поднял этот запуск, иначе `already running` |
| `stand_stop <часть> <маркер> <секунды>` | останавливает часть с бюджетом и печатает строку о ней |
| `port_taken <порт>` | слушает ли порт какой-нибудь процесс |

`$stand_dir` — папка стенда, `$stand_started` — части, которые поднял этот запуск.

## Пример

Бэкенд и Vite. `commands/dev/up` после разбора аргументов:

```bash
worktree_select
stand_select runtime/stand
backend_port="$(env_value "$worktree/.env" SERVER_PORT)"
web_port="$(env_value "$worktree/.env" SERVER_VITE_PORT)"
# … проверки .env и программ: отказ кончается «worktrees/$worktree_name is unchanged»

stand_lock
backend_pid="$(stand_pid backend src/app.py)"
web_pid="$(stand_pid web 'web dev')"
[[ -n $backend_pid ]] || ! port_taken "$backend_port" \
  || die "port $backend_port (SERVER_PORT) is taken by another process; nothing started"
[[ -n $web_pid ]] || ! port_taken "$web_port" \
  || die "port $web_port (SERVER_VITE_PORT) is taken by another process; nothing started"

[[ -n $backend_pid ]] || stand_start backend src/app.py uv run python src/app.py
[[ -n $web_pid ]] || stand_start web 'web dev' pnpm --dir web dev

backend_ready() { [[ $(curl -fsS --max-time 2 "http://127.0.0.1:$backend_port/health") == *'"ok"'* ]]; }
web_ready() { curl -fsS -o /dev/null --max-time 2 "http://127.0.0.1:$web_port/"; }
stand_wait backend src/app.py 120 backend_ready
stand_wait web 'web dev' 60 web_ready

echo "backend: $(stand_state backend), http://127.0.0.1:$backend_port (pid $(<"$stand_dir/backend.pid"))"
echo "web: $(stand_state web), http://127.0.0.1:$web_port (pid $(<"$stand_dir/web.pid"))"
echo "logs: $stand_dir"
```

`commands/dev/down`:

```bash
worktree_select
stand_select runtime/stand
stand_lock
grace="$(env_value "$worktree/.env" SHUTDOWN_GRACE_SECONDS)"
stand_stop web 'web dev' 10
stand_stop backend src/app.py "$(( ${grace:-30} + 7 ))"
```

Вывод `dev up`:

```text
backend: started, http://127.0.0.1:<порт> (pid <pid>)
web: started, http://127.0.0.1:<порт> (pid <pid>)
logs: <корень окружения>/worktrees/<копия>/runtime/stand
```

## Проверки

Помощники проверяет раздел `stand` в `commands/test.sh`: пробная команда поднимает в песочнице стенд из поддельных частей. Каждая часть отвечает 200 на свой порт, а флаг-файлы в копии заставляют её упасть, не стать готовой или не слышать TERM. Проверки своих `dev up` и `dev down` проект пишет так же: части — поддельные программы в `$sb/bin`, проверка смотрит на порты и pid-файлы, а не только на вывод.
