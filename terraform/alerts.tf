# =====================================================================
# Лабораторна 2, завдання 4 — сповіщення на email
# =====================================================================

resource "aws_sns_topic" "alerts" {
  name = "petfeeder-alerts"
}

# Після apply AWS надішле лист "Subscription Confirmation" — його треба підтвердити,
# інакше сповіщення не приходитимуть.
resource "aws_sns_topic_subscription" "email" {
  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = var.alert_email
}

# Умова: середній CPU сервісу > 70 % протягом 2 хвилин поспіль.
#  * 70 % вище за ціль автоскейлінгу (60 %): якщо автоскейлінг справляється,
#    CPU повертається до ~60 % і тривога не спрацьовує; якщо ні (досягнуто max
#    або нові задачі ще стартують) — отримуємо лист.
#  * 2 хвилини (2 точки по 60 с) відсікають короткі сплески й "флапання".
# alarm_actions -> лист "ALARM" (перевантаження), ok_actions -> лист "OK" (норма).
resource "aws_cloudwatch_metric_alarm" "cpu_high" {
  alarm_name          = "petfeeder-api-cpu-high"
  alarm_description   = "ECS service petfeeder-api: average CPU > 70% for 2 minutes"
  namespace           = "AWS/ECS"
  metric_name         = "CPUUtilization"
  statistic           = "Average"
  period              = 60
  evaluation_periods  = 2
  datapoints_to_alarm = 2
  threshold           = 70
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"

  dimensions = {
    ClusterName = aws_ecs_cluster.main.name
    ServiceName = aws_ecs_service.api.name
  }

  alarm_actions = [aws_sns_topic.alerts.arn]
  ok_actions    = [aws_sns_topic.alerts.arn]
}
