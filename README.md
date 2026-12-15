# Pet Feeder API — хмарні технології, лабораторні 1–2

FastAPI + PostgreSQL (RDS) + Redis (ElastiCache) на AWS ECS Fargate за Application Load Balancer. Уся інфраструктура — Terraform (`terraform/`), деплой — GitHub Actions.

## API

| Метод | Шлях | Опис |
|---|---|---|
| GET | `/health` | health check для ALB |
| POST | `/pets` | створити улюбленця ("автор") |
| GET | `/pets/{id}` | дані улюбленця (кеш) |
| POST | `/schedules` | створити розклад годування ("пост"); підтримує `Idempotency-Key` |
| GET | `/schedules?limit=20` | останні розклади (кеш) |
| GET | `/schedules/{id}` | розклад за id (кеш) |
| GET | `/stats` | службова статистика: SQL-запити інстансу, лічильники Postgres |

Локально: `docker compose up --build` → http://localhost:8000/docs. Тести: `pytest -v`.

## Лабораторна 2 — що де

| Завдання | Код | Документ |
|---|---|---|
| 1. Автомасштабування | `terraform/autoscaling.tf`, правки `terraform/main.tf` | `docs/AUTOSCALING.md` |
| 2. Навантажувальний тест | `loadtest/script.js`, `loadtest/run.ps1` | `docs/LOADTEST.md` |
| 3. Дашборд | `terraform/monitoring.tf` | `docs/AUTOSCALING.md` |
| 4. Сповіщення | `terraform/alerts.tf` | `docs/ALERTS.md` |
| 5. Кеш | `main.py`, `terraform/cache.tf` | `docs/CACHE.md` |
| Бонус 7. Idempotency-Key | `main.py`, `tests/test_api.py` | `docs/IDEMPOTENCY.md` |
| Бонус 8. Розклад | `terraform/schedule.tf` | `docs/SCHEDULE.md` |

## Порядок запуску лаби 2

```powershell
cd terraform
# у terraform.tfvars додати alert_email (див. terraform.tfvars.example)
terraform init
terraform apply                       # створює Redis, дашборд, тривогу, автоскейлінг
# підтвердити підписку з листа "AWS Notification - Subscription Confirmation"
```

1. Запушити код у `main` → GitHub Actions збере новий образ (теги `<sha>` і `latest`) і задеплоїть.
2. Прогін **без кешу**: `terraform apply -var cache_enabled=false`, дочекатись деплою, `.\loadtest\run.ps1 -Tag cache-off`.
3. Дочекатись, поки задач знову стане 1 (~15–20 хв).
4. Прогін **з кешем**: `terraform apply -var cache_enabled=true`, `.\loadtest\run.ps1 -Tag cache-on`.
5. Скріншоти дашборда й обох листів → `docs/img/`, цифри → таблиці в `docs/*.md` (місця позначені `⟨заповнити⟩`).
6. **Після захисту: `terraform destroy`** (ElastiCache, RDS, ALB і зайві задачі платні).
