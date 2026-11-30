# The always-on stack in infrastructure/aws/, looked up by name. If any of
# these finds nothing, that stack isn't applied - and plan fails here, before
# anything is created.

# The VPC the Fargate game servers already use. Public and private subnets
# in two Availability Zones, and no NAT gateway (which would bill about
# $0.045/hour whether or not anything used it).
data "aws_vpc" "main" {
  tags = {
    Name = "${var.project_name}-vpc"
  }
}

# Nodes go in the public subnets: game servers must be reachable from the
# internet on their own UDP ports anyway, and with no NAT gateway a node in a
# private subnet couldn't reach ECR to pull its images. EKS requires subnets
# in at least two Availability Zones - these are us-west-1a and us-west-1c.
#
# Note these subnets don't hand out public IPs by themselves
# (MapPublicIpOnLaunch is false - Fargate asks for one per task). The node
# group has to request one explicitly (Module 7c).
data "aws_subnets" "public" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.main.id]
  }

  filter {
    name   = "tag:Name"
    values = ["${var.project_name}-vpc-public-*"]
  }
}

# The node role's ECR permissions are scoped to this one repository's ARN
# (Module 7c), rather than the managed read-only policy, which can read every
# repository in the account.
data "aws_ecr_repository" "game_server" {
  name = "${var.project_name}-game-server"
}
