# ============================================================
# View-only desk observer
#
# Everything in this file is created only when
# enable_desk_observer is true. With the default, a plan of
# this environment is unchanged.
#
# The observer reads Coinbase with a View-only key. It needs
# outbound HTTPS, one secret, one bucket and two images. It
# accepts no inbound connection and has no trading authority.
# ============================================================

variable "enable_desk_observer" {
  description = "Create the network path, bucket, secret, registry and role of the view-only desk observer."
  type        = bool
  default     = false
}

locals {
  desk_observer     = var.enable_desk_observer ? 1 : 0
  desk_repositories = toset(var.enable_desk_observer ? ["desk-observer", "desk-exposure"] : [])
}

# ------------------------------------------------------------
# Network: one private subnet behind a NAT gateway
# ------------------------------------------------------------

resource "aws_internet_gateway" "observer" {
  count = local.desk_observer

  vpc_id = aws_vpc.faraday.id

  tags = {
    Name = "faraday-dev-observer"
  }
}

# Holds the NAT gateway and nothing else.
resource "aws_subnet" "observer_egress" {
  count = local.desk_observer

  vpc_id                  = aws_vpc.faraday.id
  cidr_block              = "10.42.255.0/28"
  availability_zone       = aws_subnet.application.availability_zone
  map_public_ip_on_launch = false

  tags = {
    Name = "faraday-dev-observer-egress"
  }
}

resource "aws_route_table" "observer_egress" {
  count = local.desk_observer

  vpc_id = aws_vpc.faraday.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.observer[0].id
  }

  tags = {
    Name = "faraday-dev-observer-egress"
  }
}

resource "aws_route_table_association" "observer_egress" {
  count = local.desk_observer

  subnet_id      = aws_subnet.observer_egress[0].id
  route_table_id = aws_route_table.observer_egress[0].id
}

resource "aws_eip" "observer_nat" {
  count = local.desk_observer

  domain = "vpc"

  tags = {
    Name = "faraday-dev-observer-nat"
  }
}

resource "aws_nat_gateway" "observer" {
  count = local.desk_observer

  allocation_id = aws_eip.observer_nat[0].id
  subnet_id     = aws_subnet.observer_egress[0].id

  tags = {
    Name = "faraday-dev-observer"
  }

  depends_on = [aws_internet_gateway.observer]
}

# Holds the observer host. No public address.
resource "aws_subnet" "observer" {
  count = local.desk_observer

  vpc_id                  = aws_vpc.faraday.id
  cidr_block              = "10.42.2.0/24"
  availability_zone       = aws_subnet.application.availability_zone
  map_public_ip_on_launch = false

  tags = {
    Name = "faraday-dev-observer"
  }
}

resource "aws_route_table" "observer" {
  count = local.desk_observer

  vpc_id = aws_vpc.faraday.id

  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.observer[0].id
  }

  tags = {
    Name = "faraday-dev-observer"
  }
}

resource "aws_route_table_association" "observer" {
  count = local.desk_observer

  subnet_id      = aws_subnet.observer[0].id
  route_table_id = aws_route_table.observer[0].id
}

# ------------------------------------------------------------
# Security group: outbound HTTPS only
# ------------------------------------------------------------

resource "aws_security_group" "observer" {
  count = local.desk_observer

  name        = "faraday-dev-desk-observer"
  description = "Outbound HTTPS only for the view-only desk observer"
  vpc_id      = aws_vpc.faraday.id

  tags = {
    Name = "faraday-dev-desk-observer"
  }
}

resource "aws_vpc_security_group_egress_rule" "observer_https" {
  count = local.desk_observer

  security_group_id = aws_security_group.observer[0].id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  description       = "HTTPS to Coinbase through the NAT gateway and to AWS endpoints"
}

resource "aws_vpc_security_group_ingress_rule" "observer_service_endpoint_https" {
  count = local.desk_observer

  security_group_id            = aws_security_group.service_endpoints.id
  referenced_security_group_id = aws_security_group.observer[0].id
  ip_protocol                  = "tcp"
  from_port                    = 443
  to_port                      = 443
  description                  = "HTTPS from the desk observer to AWS interface endpoints"
}

# ------------------------------------------------------------
# Registry: the two watcher images
# ------------------------------------------------------------

resource "aws_ecr_repository" "desk" {
  for_each = local.desk_repositories

  name                 = "faraday/${each.key}"
  image_tag_mutability = "IMMUTABLE"
  force_delete         = false

  encryption_configuration {
    encryption_type = "AES256"
  }

  tags = {
    Name = "faraday-dev-${each.key}"
  }
}

# ------------------------------------------------------------
# Snapshot bucket: private, encrypted, emptied on teardown
# ------------------------------------------------------------

resource "aws_s3_bucket" "desk_snapshot" {
  count = local.desk_observer

  bucket_prefix = "faraday-dev-desk-snapshot-"
  force_destroy = true
}

resource "aws_s3_bucket_public_access_block" "desk_snapshot" {
  count = local.desk_observer

  bucket = aws_s3_bucket.desk_snapshot[0].id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "desk_snapshot" {
  count = local.desk_observer

  bucket = aws_s3_bucket.desk_snapshot[0].id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_policy" "desk_snapshot" {
  count = local.desk_observer

  bucket = aws_s3_bucket.desk_snapshot[0].id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "DenyInsecureTransport"
      Effect    = "Deny"
      Principal = "*"
      Action    = "s3:*"
      Resource = [
        aws_s3_bucket.desk_snapshot[0].arn,
        "${aws_s3_bucket.desk_snapshot[0].arn}/*",
      ]
      Condition = {
        Bool = { "aws:SecureTransport" = "false" }
      }
    }]
  })

  depends_on = [aws_s3_bucket_public_access_block.desk_snapshot]
}

# ------------------------------------------------------------
# Secret: a name only. The key is put there by hand.
# ------------------------------------------------------------

resource "aws_secretsmanager_secret" "desk_observer" {
  count = local.desk_observer

  name                    = "faraday/dev/desk-observer/coinbase-view-only"
  description             = "Coinbase View-only key for the desk observer. Set by hand, never by Terraform."
  recovery_window_in_days = 0
}

# ------------------------------------------------------------
# Role: read that secret, write that bucket, pull those images
# ------------------------------------------------------------

resource "aws_iam_role" "desk_observer" {
  count = local.desk_observer

  name = "faraday-dev-desk-observer"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRole"
      Principal = { Service = "ec2.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "desk_observer_ssm" {
  count = local.desk_observer

  role       = aws_iam_role.desk_observer[0].name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_role_policy" "desk_observer" {
  count = local.desk_observer

  name = "faraday-dev-desk-observer"
  role = aws_iam_role.desk_observer[0].name

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = "ecr:GetAuthorizationToken"
        Resource = "*"
      },
      {
        Effect = "Allow"
        Action = [
          "ecr:BatchCheckLayerAvailability",
          "ecr:BatchGetImage",
          "ecr:GetDownloadUrlForLayer",
        ]
        Resource = [
          for repository in aws_ecr_repository.desk : repository.arn
        ]
      },
      {
        Effect   = "Allow"
        Action   = "secretsmanager:GetSecretValue"
        Resource = aws_secretsmanager_secret.desk_observer[0].arn
      },
      {
        Effect   = "Allow"
        Action   = "s3:PutObject"
        Resource = "${aws_s3_bucket.desk_snapshot[0].arn}/*"
      },
    ]
  })
}

resource "aws_iam_instance_profile" "desk_observer" {
  count = local.desk_observer

  name = "faraday-dev-desk-observer"
  role = aws_iam_role.desk_observer[0].name
}

# ------------------------------------------------------------
# Outputs: null or empty while the observer is off
# ------------------------------------------------------------

output "desk_snapshot_bucket" {
  description = "Bucket the desk observer publishes snapshots to."
  value       = one(aws_s3_bucket.desk_snapshot[*].id)
}

output "desk_observer_secret_arn" {
  description = "Secret that holds the Coinbase View-only key."
  value       = one(aws_secretsmanager_secret.desk_observer[*].arn)
}

output "desk_repository_urls" {
  description = "Registry addresses of the two watcher images."
  value       = { for name, repository in aws_ecr_repository.desk : name => repository.repository_url }
}
