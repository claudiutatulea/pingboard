# Pingboard

An uptime monitor with public status pages, built as a DevOps learning project.
The app is deliberately small; the point is the infrastructure around it
(Docker, GitHub Actions, Terraform, Kubernetes, Lambda, Ansible, observability).

See [CLAUDE.md](CLAUDE.md) for the full plan and [docs/progress.md](docs/progress.md)
for what has been built so far.

## Layout

| Folder       | What it holds                                                    |
|--------------|------------------------------------------------------------------|
| `api/`       | FastAPI service: monitors CRUD, check history, `/status`, `/health` |
| `jobs/`      | One image, two commands: the **checker** (pings URLs) and the **worker** (saves results, alerts) |
| `dashboard/` | Static HTML page served by nginx                                 |
| `target/`    | Dummy nginx site to monitor (stop it to simulate an outage)      |
| `scripts/`   | Shell scripts used by CI (one script per pipeline step)          |
| `docs/`      | Progress log and notes                                           |

## Run locally (Phase 1)

```bash
cp .env.example .env
docker compose up
```
