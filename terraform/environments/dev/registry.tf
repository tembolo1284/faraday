locals {
  application_repositories = toset(concat(
    ["maxwell", "planck"],
    var.enable_execution_test_client ? ["execution-test-client"] : [],
  ))
}

resource "aws_ecr_repository" "application" {
  for_each = local.application_repositories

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
