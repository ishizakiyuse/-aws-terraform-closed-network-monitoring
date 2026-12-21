terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.0"
    }
  }
}

provider "aws" {
  region = "ap-northeast-1"
}

variable "alert_email" {
  description = "アラート通知先のメールアドレス"
  type        = string
}

# 1. VPC & シングルAZ閉域網（コスト優先で1AZ。本番は2AZ化を想定）
resource "aws_vpc" "private_vpc" {
  cidr_block           = "10.3.0.0/16"
  enable_dns_support   = true
  enable_dns_hostnames = true
  tags = { Name = "prod-closed-ops-vpc" }
}

resource "aws_subnet" "private_subnet_1a" {
  vpc_id            = aws_vpc.private_vpc.id
  cidr_block        = "10.3.1.0/24"
  availability_zone = "ap-northeast-1a"
  tags = { Name = "prod-private-subnet-1a" }
}

# 2. セキュリティグループ（最小権限通信）
resource "aws_security_group" "private_ec2_sg" {
  name        = "prod-private-ec2-sg"
  description = "Allow outbound HTTPS only within VPC"
  vpc_id      = aws_vpc.private_vpc.id
  egress {
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["10.3.0.0/16"]
  }
}

resource "aws_security_group" "vpce_sg" {
  name        = "prod-vpce-sg"
  description = "Allow HTTPS from Private EC2"
  vpc_id      = aws_vpc.private_vpc.id
  ingress {
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    security_groups = [aws_security_group.private_ec2_sg.id]
  }
}

# 3. VPCエンドポイント群（SSM x3 + Secrets Manager + CloudWatch Logs）
locals {
  endpoints = [
    "ssm",
    "ssmmessages",
    "ec2messages",
    "secretsmanager",
    "logs"
  ]
}

resource "aws_vpc_endpoint" "interface_endpoints" {
  for_each            = toset(local.endpoints)
  vpc_id              = aws_vpc.private_vpc.id
  service_name        = "com.amazonaws.ap-northeast-1.${each.key}"
  vpc_endpoint_type   = "Interface"
  subnet_ids          = [aws_subnet.private_subnet_1a.id]
  security_group_ids  = [aws_security_group.vpce_sg.id]
  private_dns_enabled = true
  tags = { Name = "vpce-${each.key}" }
}

# 4. Secrets Manager（random_passwordによりコード内の平文ハードコードを完全排除）
resource "random_password" "db_password" {
  length           = 24
  special          = true
  override_special = "!#$%&*()-_=+[]{}<>:?"
}

resource "aws_secretsmanager_secret" "db_secret" {
  name                    = "prod-db-credentials-v2"
  recovery_window_in_days = 0
}

resource "aws_secretsmanager_secret_version" "db_secret_val" {
  secret_id = aws_secretsmanager_secret.db_secret.id
  secret_string = jsonencode({
    username = "db_admin"
    password = random_password.db_password.result
  })
}

# 5. CloudWatch Logs & メトリクスフィルター & アラーム & SNS通知
resource "aws_cloudwatch_log_group" "app_log_group" {
  name              = "/prod/closed-app/batch"
  retention_in_days = 7
}

resource "aws_cloudwatch_log_metric_filter" "error_filter" {
  name           = "BatchErrorFilter"
  pattern        = "ERROR"
  log_group_name = aws_cloudwatch_log_group.app_log_group.name

  metric_transformation {
    name      = "BatchErrorCount"
    namespace = "Custom/ClosedApp"
    value     = "1"
  }
}

resource "aws_sns_topic" "alert_topic" {
  name = "prod-closed-app-alert-topic"
}

resource "aws_sns_topic_subscription" "email_sub" {
  topic_arn = aws_sns_topic.alert_topic.arn
  protocol  = "email"
  endpoint  = var.alert_email
}

resource "aws_cloudwatch_metric_alarm" "error_alarm" {
  alarm_name          = "prod-batch-error-alarm"
  comparison_operator = "GreaterThanOrEqualToThreshold"
  evaluation_periods  = 1
  metric_name         = "BatchErrorCount"
  namespace           = "Custom/ClosedApp"
  period              = 60
  statistic           = "Sum"
  threshold           = 1
  alarm_description   = "閉域網バッチサーバーでERRORログを検知しました"
  alarm_actions       = [aws_sns_topic.alert_topic.arn]
}

# 6. 最小権限IAMロール（SSM + SecretsManager読み取り + CloudWatchLogs書き込み）
resource "aws_iam_role" "closed_ec2_role" {
  name = "prod-closed-ec2-ops-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action    = "sts:AssumeRole"
      Effect    = "Allow"
      Principal = { Service = "https://amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "ssm_attach" {
  role       = aws_iam_role.closed_ec2_role.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_role_policy" "custom_ops_policy" {
  name = "SecretsAndLogsMinimalPolicy"
  role = aws_iam_role.closed_ec2_role.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["secretsmanager:GetSecretValue"]
        Resource = [aws_secretsmanager_secret.db_secret.arn]
      },
      {
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents", "logs:DescribeLogStreams"]
        Resource = ["${aws_cloudwatch_log_group.app_log_group.arn}:*"]
      }
    ]
  })
}

resource "aws_iam_instance_profile" "closed_ec2_profile" {
  name = "prod-closed-ec2-ops-profile"
  role = aws_iam_role.closed_ec2_role.name
}

data "aws_ssm_parameter" "al2023" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

# 7. 閉域網EC2インスタンス
resource "aws_instance" "private_server" {
  ami                         = data.aws_ssm_parameter.al2023.value
  instance_type               = "t3.micro"
  subnet_id                   = aws_subnet.private_subnet_1a.id
  vpc_security_group_ids      = [aws_security_group.private_ec2_sg.id]
  iam_instance_profile        = aws_iam_instance_profile.closed_ec2_profile.name
  associate_public_ip_address = false

  tags = { Name = "prod-closed-ops-server" }
}

output "private_instance_id" {
  value = aws_instance.private_server.id
}
