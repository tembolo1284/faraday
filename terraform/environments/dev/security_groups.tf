resource "aws_security_group" "planck" {
  name        = "faraday-dev-planck"
  description = "Network access for the Planck matching engine"
  vpc_id      = aws_vpc.faraday.id

  tags = {
    Name = "faraday-dev-planck"
  }
}

resource "aws_security_group" "maxwell" {
  name        = "faraday-dev-maxwell"
  description = "Network access for the Maxwell market data service"
  vpc_id      = aws_vpc.faraday.id

  tags = {
    Name = "faraday-dev-maxwell"
  }
}

resource "aws_security_group" "loadgen" {
  name        = "faraday-dev-loadgen"
  description = "Network access for the Faraday load generator"
  vpc_id      = aws_vpc.faraday.id

  tags = {
    Name = "faraday-dev-loadgen"
  }
}
