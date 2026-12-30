# A name only. The key is put there by hand and never by Terraform,
# so it is in no plan and no state file.
resource "aws_secretsmanager_secret" "coinbase" {
  name                    = "faraday/observer/coinbase-view-only"
  description             = "Coinbase View-only key for the desk observer. Set by hand, never by Terraform."
  recovery_window_in_days = 0
}

resource "aws_iam_role" "observer" {
  name = "faraday-observer"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRole"
      Principal = { Service = "ec2.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "observer_ssm" {
  role       = aws_iam_role.observer.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

# Pull two images, read one secret, read the limits file, write the snapshot.
resource "aws_iam_role_policy" "observer" {
  name = "faraday-observer"
  role = aws_iam_role.observer.name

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
        Resource = aws_secretsmanager_secret.coinbase.arn
      },
      {
        Effect   = "Allow"
        Action   = "s3:GetObject"
        Resource = "${aws_s3_bucket.snapshot.arn}/config/*"
      },
      {
        Effect   = "Allow"
        Action   = "s3:PutObject"
        Resource = "${aws_s3_bucket.snapshot.arn}/snapshot/*"
      },
    ]
  })
}

resource "aws_iam_instance_profile" "observer" {
  name = "faraday-observer"
  role = aws_iam_role.observer.name
}
