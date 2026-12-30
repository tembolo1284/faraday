# ============================================================
# View-only desk observer
#
# A root of its own, so it can be created and destroyed without
# touching the dev paper stack. It reads Coinbase with a
# View-only key. It accepts no inbound connection and has no
# trading authority.
# ============================================================

resource "aws_vpc" "observer" {
  cidr_block           = "10.43.0.0/16"
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = {
    Name = "faraday-observer"
  }
}

resource "aws_internet_gateway" "observer" {
  vpc_id = aws_vpc.observer.id

  tags = {
    Name = "faraday-observer"
  }
}

# Holds the NAT gateway and nothing else.
resource "aws_subnet" "egress" {
  vpc_id                  = aws_vpc.observer.id
  cidr_block              = "10.43.255.0/28"
  map_public_ip_on_launch = false

  tags = {
    Name = "faraday-observer-egress"
  }
}

resource "aws_route_table" "egress" {
  vpc_id = aws_vpc.observer.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.observer.id
  }

  tags = {
    Name = "faraday-observer-egress"
  }
}

resource "aws_route_table_association" "egress" {
  subnet_id      = aws_subnet.egress.id
  route_table_id = aws_route_table.egress.id
}

resource "aws_eip" "nat" {
  domain = "vpc"

  tags = {
    Name = "faraday-observer-nat"
  }
}

resource "aws_nat_gateway" "observer" {
  allocation_id = aws_eip.nat.id
  subnet_id     = aws_subnet.egress.id

  tags = {
    Name = "faraday-observer"
  }

  depends_on = [aws_internet_gateway.observer]
}

# Holds the observer host. No public address. Same zone as the NAT gateway.
resource "aws_subnet" "host" {
  vpc_id                  = aws_vpc.observer.id
  cidr_block              = "10.43.1.0/24"
  availability_zone       = aws_subnet.egress.availability_zone
  map_public_ip_on_launch = false

  tags = {
    Name = "faraday-observer-host"
  }
}

resource "aws_route_table" "host" {
  vpc_id = aws_vpc.observer.id

  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.observer.id
  }

  tags = {
    Name = "faraday-observer-host"
  }
}

resource "aws_route_table_association" "host" {
  subnet_id      = aws_subnet.host.id
  route_table_id = aws_route_table.host.id
}

# Package, image layer and snapshot traffic stays off the NAT gateway.
resource "aws_vpc_endpoint" "s3" {
  vpc_id            = aws_vpc.observer.id
  service_name      = "com.amazonaws.${var.aws_region}.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = [aws_route_table.host.id]

  tags = {
    Name = "faraday-observer-s3"
  }
}
