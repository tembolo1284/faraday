variable "enable_execution_test_client" {
  description = "Create a private EC2 client for the Ferrumdesk execution test."
  type        = bool
  default     = false
}

resource "aws_instance" "execution_test_client" {
  count = var.enable_execution_test_client ? 1 : 0

  ami                         = aws_instance.application["planck"].ami
  instance_type               = "t3.micro"
  subnet_id                   = aws_subnet.application.id
  vpc_security_group_ids      = [aws_security_group.loadgen.id]
  iam_instance_profile        = aws_iam_instance_profile.application.name
  associate_public_ip_address = false

  credit_specification {
    cpu_credits = "standard"
  }

  metadata_options {
    http_tokens = "required"
  }

  root_block_device {
    volume_type = "gp3"
    volume_size = 12
    encrypted   = true
  }

  user_data = aws_instance.application["planck"].user_data

  tags = {
    Name = "faraday-dev-execution-test-client"
  }

  depends_on = [
    aws_vpc_security_group_egress_rule.application["order_entry"],
    aws_vpc_security_group_ingress_rule.application["order_entry"],
  ]
}
