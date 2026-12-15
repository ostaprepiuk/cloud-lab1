# =====================================================================
# Лабораторна 2, завдання 3 — дашборд CloudWatch (5 обов'язкових графіків + БД/кеш)
# =====================================================================

locals {
  ecs_dims = ["ClusterName", aws_ecs_cluster.main.name, "ServiceName", aws_ecs_service.api.name]
  alb_dim  = ["LoadBalancer", aws_lb.main.arn_suffix]
}

resource "aws_cloudwatch_dashboard" "main" {
  dashboard_name = "petfeeder-lab2"

  dashboard_body = jsonencode({
    widgets = [
      # 1. Бажана та фактична кількість інстансів
      {
        type = "metric", x = 0, y = 0, width = 12, height = 6
        properties = {
          title   = "1. Кількість задач: desired vs running"
          region  = var.aws_region
          view    = "timeSeries"
          stat    = "Average"
          period  = 60
          metrics = [
            concat(["ECS/ContainerInsights", "DesiredTaskCount"], local.ecs_dims, [{ label = "Desired" }]),
            concat(["ECS/ContainerInsights", "RunningTaskCount"], local.ecs_dims, [{ label = "Running" }]),
          ]
          yAxis = { left = { min = 0, max = 5 } }
        }
      },
      # 2. CPU з лініями цілі автоскейлінгу та порогу тривоги
      {
        type = "metric", x = 12, y = 0, width = 12, height = 6
        properties = {
          title   = "2. CPU сервісу, %"
          region  = var.aws_region
          view    = "timeSeries"
          period  = 60
          metrics = [
            concat(["AWS/ECS", "CPUUtilization"], local.ecs_dims, [{ stat = "Average", label = "Average" }]),
            concat(["AWS/ECS", "CPUUtilization"], local.ecs_dims, [{ stat = "Maximum", label = "Maximum" }]),
          ]
          yAxis = { left = { min = 0, max = 100 } }
          annotations = {
            horizontal = [
              { label = "Ціль автоскейлінгу ${var.cpu_target}%", value = var.cpu_target },
              { label = "Поріг тривоги 70%", value = 70, color = "#d62728" },
            ]
          }
        }
      },
      # 3. Запити за хвилину
      {
        type = "metric", x = 0, y = 6, width = 8, height = 6
        properties = {
          title   = "3. Запити за хвилину (ALB)"
          region  = var.aws_region
          view    = "timeSeries"
          stat    = "Sum"
          period  = 60
          metrics = [
            concat(["AWS/ApplicationELB", "RequestCount"], local.alb_dim, [{ label = "Requests/min" }]),
          ]
        }
      },
      # 4. Затримка p95 (плюс p50/p99 для порівняння)
      {
        type = "metric", x = 8, y = 6, width = 8, height = 6
        properties = {
          title   = "4. Затримка відповіді, с (p50 / p95 / p99)"
          region  = var.aws_region
          view    = "timeSeries"
          period  = 60
          metrics = [
            concat(["AWS/ApplicationELB", "TargetResponseTime"], local.alb_dim, [{ stat = "p50", label = "p50" }]),
            concat(["AWS/ApplicationELB", "TargetResponseTime"], local.alb_dim, [{ stat = "p95", label = "p95" }]),
            concat(["AWS/ApplicationELB", "TargetResponseTime"], local.alb_dim, [{ stat = "p99", label = "p99" }]),
          ]
          annotations = {
            horizontal = [{ label = "500 ms", value = 0.5 }]
          }
        }
      },
      # 5. Кількість 5xx
      {
        type = "metric", x = 16, y = 6, width = 8, height = 6
        properties = {
          title   = "5. Помилки 5xx за хвилину"
          region  = var.aws_region
          view    = "timeSeries"
          stat    = "Sum"
          period  = 60
          metrics = [
            concat(["AWS/ApplicationELB", "HTTPCode_Target_5XX_Count"], local.alb_dim, [{ label = "5xx від застосунку" }]),
            concat(["AWS/ApplicationELB", "HTTPCode_ELB_5XX_Count"], local.alb_dim, [{ label = "5xx від ALB (502/503/504)" }]),
          ]
        }
      },
      # Додатково: стан тривоги
      {
        type = "alarm", x = 0, y = 12, width = 6, height = 4
        properties = {
          title  = "Тривога CPU > 70% (2 хв)"
          alarms = [aws_cloudwatch_metric_alarm.cpu_high.arn]
        }
      },
      # Додатково (завдання 5): навантаження на БД
      {
        type = "metric", x = 6, y = 12, width = 9, height = 6
        properties = {
          title   = "БД: CPU % та з'єднання"
          region  = var.aws_region
          view    = "timeSeries"
          stat    = "Average"
          period  = 60
          metrics = [
            ["AWS/RDS", "CPUUtilization", "DBInstanceIdentifier", aws_db_instance.postgres.identifier, { label = "RDS CPU %" }],
            ["AWS/RDS", "DatabaseConnections", "DBInstanceIdentifier", aws_db_instance.postgres.identifier, { label = "Connections", yAxis = "right" }],
          ]
        }
      },
      # Додатково (завдання 5): влучання / промахи кешу
      {
        type = "metric", x = 15, y = 12, width = 9, height = 6
        properties = {
          title   = "Redis: hits / misses за хвилину"
          region  = var.aws_region
          view    = "timeSeries"
          stat    = "Sum"
          period  = 60
          metrics = [
            ["AWS/ElastiCache", "CacheHits", "CacheClusterId", aws_elasticache_cluster.redis.cluster_id, { label = "Hits" }],
            ["AWS/ElastiCache", "CacheMisses", "CacheClusterId", aws_elasticache_cluster.redis.cluster_id, { label = "Misses" }],
          ]
        }
      },
    ]
  })
}

output "dashboard_url" {
  value = "https://${var.aws_region}.console.aws.amazon.com/cloudwatch/home?region=${var.aws_region}#dashboards/dashboard/${aws_cloudwatch_dashboard.main.dashboard_name}"
}
