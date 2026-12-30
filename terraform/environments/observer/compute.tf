# Amazon Linux 2023 x86-64 AMI pinned for us-east-1, the image the dev hosts use.
# A bare Docker host. The watchers are started later, by an operator, through SSM.
resource "aws_instance" "observer" {
  ami                         = "ami-03131b864b200af53"
  instance_type               = "t3.small"
  subnet_id                   = aws_subnet.host.id
  vpc_security_group_ids      = [aws_security_group.observer.id]
  iam_instance_profile        = aws_iam_instance_profile.observer.name
  associate_public_ip_address = false

  credit_specification {
    cpu_credits = "standard"
  }

  # One hop keeps the role's credentials out of reach of the containers.
  metadata_options {
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  root_block_device {
    volume_type = "gp3"
    volume_size = 12
    encrypted   = true
  }

  user_data = <<-SCRIPT
    #!/bin/bash
    set -euo pipefail
    dnf install -y docker
    systemctl enable --now docker
  SCRIPT

  tags = {
    Name = "faraday-observer"
  }

  depends_on = [
    aws_iam_role_policy_attachment.observer_ssm,
    aws_iam_role_policy.observer,
    aws_route_table_association.host,
    aws_nat_gateway.observer,
    aws_vpc_endpoint.s3,
    aws_vpc_security_group_egress_rule.observer_https,
  ]
}
