# =====================================================================
# Лабораторна 2, завдання 1 — горизонтальне автомасштабування ECS-сервісу
# =====================================================================

resource "aws_appautoscaling_target" "api" {
  service_namespace  = "ecs"
  resource_id        = "service/${aws_ecs_cluster.main.name}/${aws_ecs_service.api.name}"
  scalable_dimension = "ecs:service:DesiredCount"
  min_capacity       = var.autoscaling_min # 1
  max_capacity       = var.autoscaling_max # 4 (обмеження лаби)
}

# Target tracking: AWS сам створює дві CloudWatch-тривоги (high/low) і
# підбирає кількість задач так, щоб середній CPU сервісу тримався біля цілі.
resource "aws_appautoscaling_policy" "cpu_target" {
  name               = "petfeeder-cpu-target-tracking"
  policy_type        = "TargetTrackingScaling"
  service_namespace  = aws_appautoscaling_target.api.service_namespace
  resource_id        = aws_appautoscaling_target.api.resource_id
  scalable_dimension = aws_appautoscaling_target.api.scalable_dimension

  target_tracking_scaling_policy_configuration {
    predefined_metric_specification {
      predefined_metric_type = "ECSServiceAverageCPUUtilization"
    }

    target_value = var.cpu_target # 60 %

    # Після масштабування вгору — 60 с не додаємо нових задач, поки щойно
    # запущені не почнуть приймати трафік і не вплинуть на середній CPU.
    scale_out_cooldown = 60

    # Після масштабування вниз — 300 с паузи, щоб уникнути "флапання"
    # (прибрали задачу -> CPU підскочив -> знову додали).
    scale_in_cooldown = 300

    disable_scale_in = false
  }
}
