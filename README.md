# urb-agents-project

Шаблон окружения проекта для работы агентов: bare-репозиторий, рабочие копии на git worktrees, команды `./project.sh`, сервисы в Docker и стенды рабочих копий.

## Инициализация агентом

Окружение может настроить агент. Передайте ему файл [AGENTS/agents/setup/agent-setup.md](AGENTS/agents/setup/agent-setup.md), например так:

```text
Прочитай AGENTS/agents/setup/agent-setup.md и выполни инструкцию.
```

Агент создаёт корневые `CLAUDE.md` и `AGENTS.md`, проверяет MCP, привязывает воркспейс задач, переносит память и в конце предлагает изучить проект.

## Документация

Стандарт окружения — [docs/README.md](docs/README.md).

| Документ | О чём |
| --- | --- |
| [docs/README.md](docs/README.md) | Разработка: окружение — директории, репозиторий и рабочие копии, стенды, сервисы |
| [docs/git.md](docs/git.md) | Настройка репозитория: deploy key, SSH, `.env` |
| [docs/commands.md](docs/commands.md) | Создание команд и проверки к ним |
| [docs/stand.md](docs/stand.md) | Стенд рабочей копии: `dev up` и `dev down` |
| [docs/docker.md](docs/docker.md) | Сервисы окружения в Docker: `env up` и `env down` |
| [docs/bench.md](docs/bench.md) | Верстак: технические эксперименты |

Каталог команд — [COMMANDS.md](COMMANDS.md).

## Быстрый старт

```bash
./project.sh                     # список команд
./project.sh repos init          # bare-клон и рабочие копии; перед этим — docs/git.md
./project.sh worktrees add <ветка>
```
