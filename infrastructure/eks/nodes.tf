# The node group (Module 7c): one EC2 instance that runs everything - EKS's
# system pods, Agones, Argo CD and the game servers. About $0.08/hour on top
# of the control plane, gone with the rest on `terraform destroy`.

# --- The node's identity ----------------------------------------------------
#
# Least privilege: only what a node needs to join the cluster, network its
# pods and pull its images - nothing a pod could use to reach other AWS
# services. And pods can't borrow it anyway (the launch template's IMDS
# settings below); a pod that ever needs AWS gets its own role through EKS
# Pod Identity, never this one.

resource "aws_iam_role" "node" {
  name = "${var.project_name}-eks-node"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

# Join the cluster and describe itself to it.
resource "aws_iam_role_policy_attachment" "node_worker" {
  role       = aws_iam_role.node.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKSWorkerNodePolicy"
}

# The VPC CNI (the aws-node pod) gives every pod a real VPC address by
# attaching network interfaces to this instance, using these permissions.
# aws-node runs on the host network, so it still reaches the instance's
# credentials with the hop limit at 1 - ordinary pods don't.
resource "aws_iam_role_policy_attachment" "node_cni" {
  role       = aws_iam_role.node.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKS_CNI_Policy"
}

# Pull-only, from exactly the repositories this node pulls from - rather than
# the managed AmazonEC2ContainerRegistryReadOnly, which reads every
# repository in the account.
resource "aws_iam_role_policy" "node_ecr_pull" {
  name = "ecr-pull"
  role = aws_iam_role.node.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        # Exchanges the node's AWS credentials for a registry token. AWS
        # doesn't allow scoping this action to a repository.
        Sid      = "RegistryLogin"
        Effect   = "Allow"
        Action   = "ecr:GetAuthorizationToken"
        Resource = "*"
      },
      {
        Sid    = "PullImages"
        Effect = "Allow"
        Action = [
          "ecr:BatchGetImage",
          "ecr:GetDownloadUrlForLayer",
          "ecr:BatchCheckLayerAvailability",
        ]
        Resource = [
          # Our game server.
          data.aws_ecr_repository.game_server.arn,
          # EKS's own components - aws-node, kube-proxy, CoreDNS - come from
          # AWS's registry account for this region, not ours. Leave this out
          # and the node comes up with no pod networking and never turns
          # Ready. (Agones and Argo CD pull from public registries, which
          # need no AWS permissions at all.)
          "arn:aws:ecr:${var.aws_region}:602401143452:repository/*",
        ]
      },
    ]
  })
}

# --- Network ------------------------------------------------------------------

# What players reach game servers on: each GameServer's host port, from
# Agones' 7000-8000 range, straight to the node's public IP - the same
# control-plane/data-plane split as Fargate, no load balancer in the path.
# Plus the allocator's NodePort, which the matchmaker Lambda calls.
#
# No egress rule, and that's fine: Terraform strips the default allow-all
# egress from groups it creates, but a node's security groups combine, and
# the EKS cluster group it also carries allows all outbound - ECR pulls, the
# API server, everything. Replies to players' packets need no rule either;
# security groups track connections, so return traffic is always allowed.
resource "aws_security_group" "game_servers" {
  name        = "${var.project_name}-eks-game-servers"
  description = "Agones game server ports on the EKS nodes"
  vpc_id      = data.aws_vpc.main.id
}

resource "aws_vpc_security_group_ingress_rule" "game_udp" {
  security_group_id = aws_security_group.game_servers.id
  description       = "Agones GameServer host ports"
  ip_protocol       = "udp"
  from_port         = 7000
  to_port           = 8000
  cidr_ipv4         = "0.0.0.0/0"
}

# The Agones allocator, on the node itself (k8s/agones/values-eks.yaml) - no
# load balancer. Open to everyone because the matchmaker runs in Lambda, which
# has no fixed address to allow. Mutual TLS is the real gate: a client
# without the matchmaker's certificate is refused during the handshake,
# before a byte of HTTP is read.
resource "aws_vpc_security_group_ingress_rule" "allocator" {
  security_group_id = aws_security_group.game_servers.id
  description       = "Agones allocator NodePort (mTLS)"
  ip_protocol       = "tcp"
  from_port         = 30443
  to_port           = 30443
  cidr_ipv4         = "0.0.0.0/0"
}

# --- The instance -------------------------------------------------------------

resource "aws_launch_template" "node" {
  name = "${var.project_name}-eks-node"

  # IMDSv2 only, and a hop limit of 1. A token request from a pod crosses
  # one more network hop than one from the node itself, so it gets no
  # answer: pods can't obtain the node role's credentials and act as it.
  # kubelet and the host-network system pods sit on the node and are
  # unaffected. Nothing else here needs AWS credentials.
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  network_interfaces {
    device_index = 0

    # These subnets don't assign public IPs themselves (Fargate asks per
    # task). Without one the node can't reach ECR - there's no NAT gateway -
    # and players can't reach its game servers.
    associate_public_ip_address = true
    delete_on_termination       = true

    # Defining the interface here means EKS no longer attaches its cluster
    # security group by itself. Without it the node can't talk to the
    # control plane and never joins - so both are listed.
    security_groups = [
      aws_eks_cluster.main.vpc_config[0].cluster_security_group_id,
      aws_security_group.game_servers.id,
    ]
  }

  # Everything else - the AMI, the instance type, user data that joins the
  # node to the cluster - is left to the managed node group.
}

resource "aws_eks_node_group" "main" {
  cluster_name    = aws_eks_cluster.main.name
  node_group_name = "${var.project_name}-nodes"
  node_role_arn   = aws_iam_role.node.arn
  subnet_ids      = data.aws_subnets.public.ids

  ami_type = "AL2023_x86_64_STANDARD"

  # Not t3.medium: with the VPC CNI it fits at most 17 pods, and EKS system
  # (~4), Agones (3), Argo CD (5) and 1-3 game servers come to ~15 before
  # anything else is added. t3.large fits 35, with 8GB for Unity servers.
  instance_types = ["t3.large"]

  # On-demand, not Spot: Spot is ~70% cheaper, but a reclaimed instance gets
  # two minutes' warning and every match on it ends.
  capacity_type = "ON_DEMAND"

  # One node, fixed. The FleetAutoscaler sizes the warm pool inside it; a
  # second node would need the Cluster Autoscaler, which this doesn't run.
  scaling_config {
    desired_size = 1
    min_size     = 1
    max_size     = 1
  }

  launch_template {
    id      = aws_launch_template.node.id
    version = aws_launch_template.node.latest_version
  }

  # The role must keep its policies until the node group is gone: removed
  # first, the instances can't deregister cleanly and the destroy hangs.
  depends_on = [
    aws_iam_role_policy_attachment.node_worker,
    aws_iam_role_policy_attachment.node_cni,
    aws_iam_role_policy.node_ecr_pull,
  ]
}
