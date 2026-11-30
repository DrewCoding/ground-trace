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

# The one address the Kubernetes API accepts connections from - yours, as
# x.x.x.x/32 (curl https://checkip.amazonaws.com). No default, so it's a
# decision every session rather than an open endpoint by omission. Set it in
# terraform.tfvars, which is gitignored: it's your home address. When it
# changes, kubectl times out until this is updated and applied.
variable "admin_cidr" {
  type = string

  validation {
    condition     = can(cidrhost(var.admin_cidr, 0)) && var.admin_cidr != "0.0.0.0/0"
    error_message = "A CIDR such as 203.0.113.7/32 - and not 0.0.0.0/0, which opens the API server to everyone."
  }
}

# The IAM principal given cluster admin through an access entry - the
# administrator user or role, from `aws sts get-caller-identity`. Also in
# terraform.tfvars.
variable "admin_principal_arn" {
  type = string

  validation {
    # The root user can't be limited by any policy; day-to-day access goes
    # through an IAM identity instead.
    condition     = can(regex("^arn:aws:iam::[0-9]{12}:(user|role)/", var.admin_principal_arn))
    error_message = "An IAM user or role ARN (arn:aws:iam::<account>:user/<name>) - not the root user."
  }
}
