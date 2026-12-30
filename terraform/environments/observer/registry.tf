resource "aws_ecr_repository" "desk" {
  for_each = toset(["desk-observer", "desk-exposure"])

  name                 = "faraday/${each.key}"
  image_tag_mutability = "IMMUTABLE"
  force_delete         = false

  encryption_configuration {
    encryption_type = "AES256"
  }

  tags = {
    Name = "faraday-observer-${each.key}"
  }
}
