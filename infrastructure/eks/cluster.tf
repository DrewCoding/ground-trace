# The EKS control plane (Module 7b). About $0.10/hour from the moment it
# exists - with no nodes and nobody playing - which is why this stack is
# created for a session and destroyed after it:
#
#   terraform apply      # ~10 minutes
#   ...
#   terraform destroy    # always, at the end of the session
#
# Access is two locks: the API server only accepts connections from
# var.admin_cidr, and only var.admin_principal_arn is authorised once
# connected. Nothing else needs the Kubernetes API - the matchmaker Lambda
# talks to the Agones allocator, never to Kubernetes.

# What EKS itself assumes to manage AWS resources on the cluster's behalf -
# not yours, and not the nodes' (that's the node role, Module 7c).
resource "aws_iam_role" "cluster" {
  name = "${var.project_name}-eks-cluster"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "eks.amazonaws.com" }
      # TagSession lets EKS pass the cluster's tags into the sessions it
      # starts, which current EKS features expect alongside AssumeRole.
      Action = ["sts:AssumeRole", "sts:TagSession"]
    }]
  })
}

resource "aws_iam_role_policy_attachment" "cluster" {
  role       = aws_iam_role.cluster.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKSClusterPolicy"
}

resource "aws_eks_cluster" "main" {
  name     = "${var.project_name}-eks"
  version  = var.kubernetes_version
  role_arn = aws_iam_role.cluster.arn

  vpc_config {
    # EKS places the control plane's network interfaces in these - two
    # Availability Zones, as it requires.
    subnet_ids = data.aws_subnets.public.ids

    # Reachable over the internet, but from one address only. The private
    # endpoint lets nodes reach the API server inside the VPC rather than
    # through that allowlist, which they aren't on.
    endpoint_public_access  = true
    endpoint_private_access = true
    public_access_cidrs     = [var.admin_cidr]
  }

  access_config {
    # Access entries only - the old aws-auth ConfigMap is ignored, so who can
    # use the cluster is always visible in Terraform, never edited inside it.
    authentication_mode = "API"

    # Otherwise whoever ran `terraform apply` becomes cluster admin
    # invisibly, with no access entry to show for it. Admin access is the
    # explicit entry below instead.
    bootstrap_cluster_creator_admin_permissions = false
  }

  upgrade_policy {
    # When a version leaves standard support, EKS would otherwise move the
    # cluster to extended support - billed at about six times the hourly rate
    # - without asking. STANDARD makes it upgrade instead.
    support_type = "STANDARD"
  }

  # The role must keep its policy until the cluster is gone: deleting the
  # attachment first leaves EKS unable to clean up after itself, and the
  # destroy hangs.
  depends_on = [aws_iam_role_policy_attachment.cluster]
}

# Admin access for one IAM principal - the administrator identity, never the
# root user (variables.tf rejects that).
resource "aws_eks_access_entry" "admin" {
  cluster_name  = aws_eks_cluster.main.name
  principal_arn = var.admin_principal_arn
}

resource "aws_eks_access_policy_association" "admin" {
  cluster_name  = aws_eks_cluster.main.name
  principal_arn = aws_eks_access_entry.admin.principal_arn
  policy_arn    = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"

  access_scope {
    type = "cluster"
  }
}
