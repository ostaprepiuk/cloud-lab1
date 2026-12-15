# =====================================================================
# Лабораторна 2, бонус 8 — масштабування за розкладом
# Вдень (08:00–23:00 за Києвом) мінімум 2 задачі, вночі — 1.
# Вмикається: terraform apply -var enable_scheduled_scaling=true
# =====================================================================

resource "aws_appautoscaling_scheduled_action" "day" {
  count              = var.enable_scheduled_scaling ? 1 : 0
  name               = "petfeeder-day-min-2"
  service_namespace  = aws_appautoscaling_target.api.service_namespace
  resource_id        = aws_appautoscaling_target.api.resource_id
  scalable_dimension = aws_appautoscaling_target.api.scalable_dimension
  schedule           = "cron(0 8 * * ? *)"
  timezone           = "Europe/Kyiv"

  scalable_target_action {
    min_capacity = 2
    max_capacity = var.autoscaling_max
  }
}

resource "aws_appautoscaling_scheduled_action" "night" {
  count              = var.enable_scheduled_scaling ? 1 : 0
  name               = "petfeeder-night-min-1"
  service_namespace  = aws_appautoscaling_target.api.service_namespace
  resource_id        = aws_appautoscaling_target.api.resource_id
  scalable_dimension = aws_appautoscaling_target.api.scalable_dimension
  schedule           = "cron(0 23 * * ? *)"
  timezone           = "Europe/Kyiv"

  scalable_target_action {
    min_capacity = 1
    max_capacity = var.autoscaling_max
  }

  # Дві дії над одним target не можна створювати паралельно
  depends_on = [aws_appautoscaling_scheduled_action.day]
}
