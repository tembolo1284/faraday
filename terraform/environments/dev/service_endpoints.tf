locals {
  interface_endpoint_services = toset(["ecr.api", "ecr.dkr", "ssm", "ssmmessages"])

  application_security_group_ids = {
    loadgen = aws_security_group.loadgen.id
    maxwell = aws_security_group.maxwell.id
    planck  = aws_security_group.planck.id
  }
}

resource "aws_security_group" "service_endpoints" {
  name        = "faraday-dev-service-endpoints"
  description = "HTTPS access to AWS interface endpoints"
  vpc_id      = aws_vpc.faraday.id

  tags = {
    Name = "faraday-dev-service-endpoints"
  }
}

resource "aws_vpc_security_group_ingress_rule" "service_endpoint_https" {
  for_each = local.application_security_group_ids

  security_group_id            = aws_security_group.service_endpoints.id
  referenced_security_group_id = each.value
  ip_protocol                  = "tcp"
  from_port                    = 443
  to_port                      = 443
  description                  = "HTTPS from ${each.key} to AWS interface endpoints"
}

resource "aws_vpc_security_group_egress_rule" "service_endpoint_https" {
  for_each = local.application_security_group_ids

  security_group_id            = each.value
  referenced_security_group_id = aws_security_group.service_endpoints.id
  ip_protocol                  = "tcp"
  from_port                    = 443
  to_port                      = 443
  description                  = "HTTPS to AWS interface endpoints"
}

resource "aws_vpc_security_group_egress_rule" "s3_https" {
  for_each = local.application_security_group_ids

  security_group_id = each.value
  prefix_list_id    = aws_vpc_endpoint.s3.prefix_list_id
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  description       = "HTTPS to regional S3 through the gateway endpoint"
}

resource "aws_vpc_endpoint" "interface" {
  for_each = local.interface_endpoint_services

  vpc_id              = aws_vpc.faraday.id
  service_name        = "com.amazonaws.${var.aws_region}.${each.key}"
  vpc_endpoint_type   = "Interface"
  private_dns_enabled = true
  subnet_ids          = [aws_subnet.application.id]
  security_group_ids  = [aws_security_group.service_endpoints.id]

  tags = {
    Name = "faraday-dev-${replace(each.key, ".", "-")}"
  }
}
