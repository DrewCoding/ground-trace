# For now these only prove the lookups in data.tf found the right things.
# Later steps add the cluster's name and endpoint.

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
