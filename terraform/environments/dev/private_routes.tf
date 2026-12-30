resource "aws_route_table" "application" {
  vpc_id = aws_vpc.faraday.id

  tags = {
    Name = "faraday-dev-application"
  }
}

resource "aws_route_table_association" "application" {
  subnet_id      = aws_subnet.application.id
  route_table_id = aws_route_table.application.id
}

resource "aws_vpc_endpoint" "s3" {
  vpc_id            = aws_vpc.faraday.id
  service_name      = "com.amazonaws.${var.aws_region}.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = concat([aws_route_table.application.id], aws_route_table.observer[*].id)

  tags = {
    Name = "faraday-dev-s3"
  }
}
