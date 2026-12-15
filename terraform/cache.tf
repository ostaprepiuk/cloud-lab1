# =====================================================================
# Лабораторна 2, завдання 5 — Redis (ElastiCache) для cache-aside
# =====================================================================

resource "aws_security_group" "redis" {
  name        = "petfeeder-redis-sg"
  description = "Allow Redis access from ECS tasks only"
  vpc_id      = aws_vpc.main.id

  ingress {
    from_port       = 6379
    to_port         = 6379
    protocol        = "tcp"
    security_groups = [aws_security_group.ecs_tasks.id]
  }
}

resource "aws_elasticache_subnet_group" "redis" {
  name       = "petfeeder-redis-subnets"
  subnet_ids = [aws_subnet.private_1.id, aws_subnet.private_2.id]
}

# Найменший вузол (~0.017 $/год). ВАЖЛИВО: після захисту — terraform destroy.
resource "aws_elasticache_cluster" "redis" {
  cluster_id           = "petfeeder-redis"
  engine               = "redis"
  engine_version       = "7.1"
  node_type            = "cache.t3.micro"
  num_cache_nodes      = 1
  parameter_group_name = "default.redis7"
  port                 = 6379
  subnet_group_name    = aws_elasticache_subnet_group.redis.name
  security_group_ids   = [aws_security_group.redis.id]
}
