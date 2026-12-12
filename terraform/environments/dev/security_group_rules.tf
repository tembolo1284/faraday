locals {
  application_flows = {
    order_entry = {
      source      = aws_security_group.loadgen.id
      destination = aws_security_group.planck.id
      protocol    = "tcp"
      port        = 9000
      description = "Order entry from load generator to Planck"
    }

    market_data = {
      source      = aws_security_group.planck.id
      destination = aws_security_group.maxwell.id
      protocol    = "udp"
      port        = 9100
      description = "Market data from Planck to Maxwell"
    }

    udp_retransmission = {
      source      = aws_security_group.maxwell.id
      destination = aws_security_group.planck.id
      protocol    = "udp"
      port        = 30000
      description = "UDP retransmission from Maxwell to Planck"
    }

    tcp_recovery = {
      source      = aws_security_group.maxwell.id
      destination = aws_security_group.planck.id
      protocol    = "tcp"
      port        = 30002
      description = "TCP snapshot and replay from Maxwell to Planck"
    }

    recovery_gate_ingestion = {
      source      = aws_security_group.planck.id
      destination = aws_security_group.loadgen.id
      protocol    = "udp"
      port        = 39100
      description = "Planck market data to recovery gate"
    }

    recovery_gate_publication = {
      source      = aws_security_group.loadgen.id
      destination = aws_security_group.maxwell.id
      protocol    = "udp"
      port        = 9100
      description = "Recovery gate market data to Maxwell"
    }

    recovery_gate_requests = {
      source      = aws_security_group.maxwell.id
      destination = aws_security_group.loadgen.id
      protocol    = "tcp"
      port        = 39102
      description = "Maxwell snapshot and replay requests to recovery gate"
    }

    recovery_gate_upstream = {
      source      = aws_security_group.loadgen.id
      destination = aws_security_group.planck.id
      protocol    = "tcp"
      port        = 30002
      description = "Recovery gate snapshot and replay requests to Planck"
    }
  }
}

resource "aws_vpc_security_group_ingress_rule" "application" {
  for_each = local.application_flows

  security_group_id            = each.value.destination
  referenced_security_group_id = each.value.source
  ip_protocol                  = each.value.protocol
  from_port                    = each.value.port
  to_port                      = each.value.port
  description                  = each.value.description
}

resource "aws_vpc_security_group_egress_rule" "application" {
  for_each = local.application_flows

  security_group_id            = each.value.source
  referenced_security_group_id = each.value.destination
  ip_protocol                  = each.value.protocol
  from_port                    = each.value.port
  to_port                      = each.value.port
  description                  = each.value.description
}
