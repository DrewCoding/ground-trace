variable "aws_region" {
  type    = string
  default = "us-west-1"
}

# Must match infrastructure/aws/'s - every lookup in data.tf is built from it.
variable "project_name" {
  type    = string
  default = "ground-trace"
}

# Inside Agones 1.62's supported range (1.34-1.36) and the same as the local
# k3s cluster, so what was tested locally is what runs here. Upgrading
# Kubernetes means checking Agones' support table first: 1.37 is newer than
# Agones 1.62 supports. 1.34 left standard support on 2026-12-01, after which
# EKS bills extended support at several times the hourly rate.
variable "kubernetes_version" {
  type    = string
  default = "1.36"
}
