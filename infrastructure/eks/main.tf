# The session EKS cluster (Module 7) - created for a play session and
# destroyed after it, never left running.
#
# A root module of its own rather than more files in infrastructure/aws/:
#   - `terraform destroy` here can only remove EKS resources. The matchmaker,
#     DynamoDB and the Fargate path live in the other state and are untouched.
#   - CI never applies it. The workflow triggers on infrastructure/aws/**
#     only, so no push can create a cluster that bills by the hour; it's run
#     locally, deliberately, for a session.
#   - A mistake in this plan can't reach anything outside it.
#
# The always-on stack is found by name (data.tf), not by reading its state:
# this only needs the VPC and the repository to exist.
#
#   cd infrastructure/eks && terraform init && terraform plan
terraform {
  required_version = "~> 1.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }

  # Same bucket as infrastructure/aws/, its own state file - so each stack
  # locks, plans and destroys independently. Backend blocks can't reference
  # variables, hence the literals.
  backend "s3" {
    bucket       = "ground-trace-tfstate-970208041269"
    key          = "eks/terraform.tfstate"
    region       = "us-west-1"
    encrypt      = true
    use_lockfile = true
  }
}

provider "aws" {
  region = var.aws_region

  # Everything this stack creates is tagged with where it came from, so a
  # leftover found in the console after a session is easy to trace - and to
  # find, if a destroy ever fails partway.
  default_tags {
    tags = {
      Project = var.project_name
      Stack   = "eks"
    }
  }
}
