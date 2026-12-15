variable "aws_region" {
  default = "eu-central-1"
}

variable "db_password" {
  description = "Password for PostgreSQL"
  type        = string
  sensitive   = true
}

# ---------------- Лабораторна 2 ----------------
variable "image_tag" {
  description = "Тег образу в ECR (CI пушить також :latest)"
  type        = string
  default     = "latest"
}

variable "alert_email" {
  description = "Email для сповіщень CloudWatch (потрібно підтвердити підписку з листа AWS)"
  type        = string
}

variable "autoscaling_min" {
  type    = number
  default = 1
}

variable "autoscaling_max" {
  description = "Максимум задач — за умовою лаби не більше 4"
  type        = number
  default     = 4

  validation {
    condition     = var.autoscaling_max <= 4
    error_message = "За умовою лабораторної максимум — 4 інстанси."
  }
}

variable "cpu_target" {
  description = "Цільове середнє завантаження CPU для target tracking, %"
  type        = number
  default     = 60
}

variable "cache_enabled" {
  description = "Увімкнути cache-aside у Redis (для порівняння прогонів з кешем і без)"
  type        = bool
  default     = true
}

variable "cache_ttl_seconds" {
  type    = number
  default = 45
}

variable "enable_scheduled_scaling" {
  description = "Бонус 8: різний мінімум вдень (2) і вночі (1). Вимкнено на час навантажувальних тестів"
  type        = bool
  default     = false
}
