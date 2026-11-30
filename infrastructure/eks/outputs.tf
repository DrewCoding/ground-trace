# Connect kubectl with:
#   aws eks update-kubeconfig --name $(terraform output -raw cluster_name) \
#     --region us-west-1 --alias eks
output "cluster_name" {
  value = aws_eks_cluster.main.name
}

output "cluster_endpoint" {
  value = aws_eks_cluster.main.endpoint
}

output "node_group_name" {
  value = aws_eks_node_group.main.node_group_name
}

# The lookups from data.tf, kept as a quick check they found the right things.

output "vpc_id" {
  value = data.aws_vpc.main.id
}

output "public_subnet_ids" {
  value = data.aws_subnets.public.ids
}

output "game_server_repository_arn" {
  value = data.aws_ecr_repository.game_server.arn
}

output "game_server_repository_url" {
  value = data.aws_ecr_repository.game_server.repository_url
}
