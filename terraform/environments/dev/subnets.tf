resource "aws_subnet" "application" {
  vpc_id                  = aws_vpc.faraday.id
  cidr_block              = "10.42.1.0/24"
  map_public_ip_on_launch = false

  tags = {
    Name = "faraday-dev-application"
  }
}
