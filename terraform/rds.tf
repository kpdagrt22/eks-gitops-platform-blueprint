resource "aws_db_subnet_group" "postgres" {
  name        = "${local.name}-postgres"
  description = "Private Project 1 subnets for the gateway RDS PostgreSQL 16 instance."
  subnet_ids  = var.private_subnet_ids

  tags = merge(local.tags, { Name = "${local.name}-postgres" })
}

resource "aws_db_parameter_group" "postgres16" {
  name        = "${local.name}-postgres16"
  family      = "postgres16"
  description = "PostgreSQL 16 parameters enforcing TLS for gateway database connections."

  parameter {
    name         = "rds.force_ssl"
    value        = "1"
    apply_method = "pending-reboot"
  }

  tags = merge(local.tags, { Name = "${local.name}-postgres16" })
}

resource "aws_security_group" "rds" {
  name        = "${local.name}-rds"
  description = "Private RDS PostgreSQL security group: ingress on 5432 from EKS nodes only."
  vpc_id      = var.vpc_id

  tags = merge(local.tags, { Name = "${local.name}-rds" })
}

resource "aws_vpc_security_group_ingress_rule" "rds_from_nodes" {
  security_group_id            = aws_security_group.rds.id
  description                  = "Allow PostgreSQL from EKS node security group (gateway pods) only."
  referenced_security_group_id = module.eks.node_security_group_id
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432

  tags = merge(local.tags, { Name = "${local.name}-rds-from-nodes" })
}

resource "aws_db_instance" "postgres" {
  identifier                          = "${local.name}-postgres"
  engine                              = "postgres"
  engine_version                      = var.db_engine_version
  instance_class                      = var.db_instance_class
  allocated_storage                   = var.db_allocated_storage
  max_allocated_storage               = var.db_max_allocated_storage
  storage_type                        = "gp3"
  storage_encrypted                   = true
  kms_key_id                          = var.kms_key_arn
  db_name                             = var.db_name
  username                            = var.db_username
  password                            = random_password.db.result
  port                                = 5432
  vpc_security_group_ids              = [aws_security_group.rds.id]
  db_subnet_group_name                = aws_db_subnet_group.postgres.name
  parameter_group_name                = aws_db_parameter_group.postgres16.name
  publicly_accessible                 = false
  multi_az                            = var.db_multi_az
  backup_retention_period             = var.db_backup_retention_period
  backup_window                       = "18:00-19:00"
  maintenance_window                  = "sun:19:00-sun:20:00"
  auto_minor_version_upgrade          = true
  iam_database_authentication_enabled = true
  deletion_protection                 = var.db_deletion_protection
  monitoring_interval                 = 60
  monitoring_role_arn                 = aws_iam_role.rds_monitoring.arn
  skip_final_snapshot                 = var.db_skip_final_snapshot
  final_snapshot_identifier           = var.db_skip_final_snapshot ? null : "${local.name}-postgres-final"
  copy_tags_to_snapshot               = true
  # Otherwise AWS deletes the backups together with the database.
  delete_automated_backups        = var.db_skip_final_snapshot
  performance_insights_enabled    = true
  performance_insights_kms_key_id = var.kms_key_arn
  enabled_cloudwatch_logs_exports = ["postgresql", "upgrade"]
  apply_immediately               = var.db_apply_immediately

  tags = merge(local.tags, { Name = "${local.name}-postgres" })
}
