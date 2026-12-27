resource "random_id" "jwt_seed" {
  byte_length = 32
}

resource "random_id" "trace_kek" {
  byte_length = 32
}

resource "random_password" "db" {
  length = 32
  # special = false keeps GATEWAY_DATABASE_URL URL-safe without percent-encoding.
  special = false
}

resource "random_password" "gateway_approver" {
  length  = 32
  special = false
}

resource "random_password" "grafana_admin" {
  length  = 32
  special = false
}

resource "aws_secretsmanager_secret" "database_url" {
  #checkov:skip=CKV2_AWS_57:Lab database URL secret is generated per stack; production should add a rotation Lambda that updates the RDS master password and secret version together.
  name                    = "${local.name}/gateway/database-url"
  description             = "PostgreSQL 16 connection URL for the gateway RDS instance."
  kms_key_id              = var.kms_key_arn
  recovery_window_in_days = var.secret_recovery_window_in_days

  tags = merge(local.tags, { Name = "${local.name}-gateway-database-url" })
}

resource "aws_secretsmanager_secret_version" "database_url" {
  secret_id = aws_secretsmanager_secret.database_url.id
  secret_string = format(
    "postgres://%s:%s@%s/%s?sslmode=require",
    var.db_username,
    random_password.db.result,
    aws_db_instance.postgres.endpoint,
    var.db_name,
  )
}

resource "aws_secretsmanager_secret" "jwt_private_key" {
  #checkov:skip=CKV2_AWS_57:Ed25519 signing seed is generated per stack; rotating it requires a coordinated gateway redeploy and token rollover, not an ad-hoc Lambda.
  name                    = "${local.name}/gateway/jwt-private-key"
  description             = "Ed25519 seed (unpadded base64url, 32 bytes) for gateway access-token signing."
  kms_key_id              = var.kms_key_arn
  recovery_window_in_days = var.secret_recovery_window_in_days

  tags = merge(local.tags, { Name = "${local.name}-gateway-jwt-private-key" })
}

resource "aws_secretsmanager_secret_version" "jwt_private_key" {
  secret_id     = aws_secretsmanager_secret.jwt_private_key.id
  secret_string = random_id.jwt_seed.b64_url
}

resource "aws_secretsmanager_secret" "trace_kek" {
  #checkov:skip=CKV2_AWS_57:Trace envelope KEK is generated per stack; rotating it requires a planned audit re-encryption migration rather than an automated ad-hoc Lambda.
  name                    = "${local.name}/gateway/trace-kek"
  description             = "AES-256 trace envelope KEK (unpadded base64url, 32 bytes) for the gateway local KeyWrapper."
  kms_key_id              = var.kms_key_arn
  recovery_window_in_days = var.secret_recovery_window_in_days

  tags = merge(local.tags, { Name = "${local.name}-gateway-trace-kek" })
}

resource "aws_secretsmanager_secret_version" "trace_kek" {
  secret_id     = aws_secretsmanager_secret.trace_kek.id
  secret_string = random_id.trace_kek.b64_url
}

resource "aws_secretsmanager_secret" "approvers" {
  #checkov:skip=CKV2_AWS_57:The approver password is generated per stack and only its bcrypt hash is stored here; rotate it with terraform apply -replace=random_password.gateway_approver and a gateway restart.
  name                    = "${local.name}/gateway/approvers"
  description             = "JSON list of the people who may approve agents in the gateway, with bcrypt password hashes."
  kms_key_id              = var.kms_key_arn
  recovery_window_in_days = var.secret_recovery_window_in_days

  tags = merge(local.tags, { Name = "${local.name}-gateway-approvers" })
}

resource "aws_secretsmanager_secret_version" "approvers" {
  secret_id = aws_secretsmanager_secret.approvers.id
  secret_string = jsonencode([{
    username      = "platform-admin"
    password_hash = random_password.gateway_approver.bcrypt_hash
    agents        = var.gateway_approver_agents
  }])
}

# For the gateways of mcp-servers/. Each one only gets the approvers of its own agents.
resource "aws_secretsmanager_secret" "mcp_server_approvers" {
  #checkov:skip=CKV2_AWS_57:The same approver as above, see there.
  name                    = "${local.name}/mcp-servers/approvers"
  description             = "JSON list of the people who may approve the agents of mcp-servers/, with bcrypt password hashes."
  kms_key_id              = var.kms_key_arn
  recovery_window_in_days = var.secret_recovery_window_in_days

  tags = merge(local.tags, { Name = "${local.name}-mcp-server-approvers" })
}

resource "aws_secretsmanager_secret_version" "mcp_server_approvers" {
  secret_id = aws_secretsmanager_secret.mcp_server_approvers.id
  secret_string = jsonencode([{
    username      = "platform-admin"
    password_hash = random_password.gateway_approver.bcrypt_hash
    agents        = var.mcp_server_approver_agents
  }])
}

resource "aws_secretsmanager_secret" "grafana_admin" {
  #checkov:skip=CKV2_AWS_57:Grafana lab admin credential is generated per stack and synced by External Secrets; production should use SSO and a documented rotation runbook rather than an ad-hoc Lambda.
  name                    = "${local.name}/grafana/admin"
  description             = "Grafana local admin credential JSON (admin-user and admin-password) consumed by External Secrets Operator."
  kms_key_id              = var.kms_key_arn
  recovery_window_in_days = var.secret_recovery_window_in_days

  tags = merge(local.tags, { Name = "${local.name}-grafana-admin" })
}

resource "aws_secretsmanager_secret_version" "grafana_admin" {
  secret_id = aws_secretsmanager_secret.grafana_admin.id
  secret_string = jsonencode({
    admin-user     = "admin"
    admin-password = random_password.grafana_admin.result
  })
}
