resource "aws_vpc" "faraday" {
  cidr_block           = "10.42.0.0/16"
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = {
    Name = "faraday-dev"
  }
}
