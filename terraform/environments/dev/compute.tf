# Amazon Linux 2023 x86-64 AMI pinned for us-east-1.
resource "aws_instance" "application" {
  for_each = {
    maxwell = aws_security_group.maxwell.id
    planck  = aws_security_group.planck.id
  }

  ami                         = "ami-03131b864b200af53"
  instance_type               = "m7i.large"
  subnet_id                   = aws_subnet.application.id
  vpc_security_group_ids      = [each.value]
  iam_instance_profile        = aws_iam_instance_profile.application.name
  associate_public_ip_address = false

  metadata_options {
    http_tokens = "required"
  }

  root_block_device {
    volume_type = "gp3"
    volume_size = 20
    encrypted   = true
  }

  user_data = <<-SCRIPT
    #!/bin/bash
    set -euo pipefail
    dnf install -y docker
    systemctl enable --now docker
  SCRIPT

  tags = {
    Name = "faraday-dev-${each.key}"
  }

  depends_on = [
    aws_iam_role_policy_attachment.application_ssm,
    aws_iam_role_policy.application_ecr_pull,
    aws_route_table_association.application,
    aws_vpc_endpoint.interface,
    aws_vpc_security_group_ingress_rule.service_endpoint_https,
    aws_vpc_security_group_egress_rule.service_endpoint_https,
    aws_vpc_security_group_egress_rule.s3_https,
  ]
}
