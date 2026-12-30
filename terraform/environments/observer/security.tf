resource "aws_security_group" "observer" {
  name        = "faraday-observer"
  description = "Outbound HTTPS only for the view-only desk observer"
  vpc_id      = aws_vpc.observer.id

  tags = {
    Name = "faraday-observer"
  }
}

# The only rule. There is no inbound rule of any kind.
resource "aws_vpc_security_group_egress_rule" "observer_https" {
  security_group_id = aws_security_group.observer.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  description       = "HTTPS to Coinbase and to AWS service endpoints"
}
