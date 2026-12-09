resource "aws_iam_role" "application" {
  name = "faraday-dev-application"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRole"
      Principal = { Service = "ec2.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "application_ssm" {
  role       = aws_iam_role.application.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_role_policy" "application_ecr_pull" {
  name = "faraday-dev-ecr-pull"
  role = aws_iam_role.application.name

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
          aws_ecr_repository.application["planck"].arn,
          aws_ecr_repository.application["maxwell"].arn,
        ]
      },
    ]
  })
}

resource "aws_iam_instance_profile" "application" {
  name = "faraday-dev-application"
  role = aws_iam_role.application.name
}
