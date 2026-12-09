resource "aws_ecr_repository" "application" {
  for_each = toset(["maxwell", "planck"])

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
