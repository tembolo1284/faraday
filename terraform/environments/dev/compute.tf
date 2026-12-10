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
    %{if each.key == "maxwell"~}
    (
      echo "=== FARADAY SSM DIAGNOSTICS ==="
      rpm -q amazon-ssm-agent || true
      systemctl status amazon-ssm-agent --no-pager || true
      journalctl -u amazon-ssm-agent -b --no-pager -n 60 || true
      if command -v ssm-cli >/dev/null 2>&1; then
        timeout 90s ssm-cli get-diagnostics --output table || true
      else
        echo "ssm-cli was not found"
      fi
      echo "=== END FARADAY SSM DIAGNOSTICS ==="
    ) >/dev/console 2>&1
    %{endif~}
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
