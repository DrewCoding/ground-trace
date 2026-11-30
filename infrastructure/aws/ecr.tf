resource "aws_ecr_repository" "game_server"{
    name = "${var.project_name}-game-server"

    # A tag names one build, forever. With MUTABLE, pushing a new "latest"
    # silently replaced the old one: no way to tell which build a server ran,
    # and nothing to roll back to. scripts/push-image.sh refuses a reused tag
    # too, but only this makes it impossible. Images pushed before the switch
    # (the old "latest") are unaffected.
    image_tag_mutability = "IMMUTABLE"

    image_scanning_configuration{
        scan_on_push = true
    }
}

# Counts tagged images only - builds, not parts of builds. Each push of a
# multi-platform-style image lands as three entries: the tagged index, plus
# the untagged amd64 image and build attestation it points to. The old rule
# ("5 most recent, any status") counted those parts too, so two pushes could
# expire part of an image still in use, and the next server launch would fail
# to pull it. There is deliberately no rule for untagged images: the ones
# that matter are exactly those parts.
#
# 10 leaves room to roll back several builds. A deploy pins a tag
# (var.game_server_image_tag, the Fleet chart's image.tag), so a tag in use
# could still expire after ten newer pushes - bump the count before that's
# ever plausible.
resource "aws_ecr_lifecycle_policy" "game_server"{
    repository = aws_ecr_repository.game_server.name

    policy = <<-EOF
    {
    "rules": [
      {
        "rulePriority": 1,
        "description": "Keep the 10 most recent tagged builds; an untagged entry is part of one",
        "selection": {
          "tagStatus": "tagged",
          "tagPatternList": ["*"],
          "countType": "imageCountMoreThan",
          "countNumber": 10
        },
        "action": {
          "type": "expire"
        }
      }
    ]
  }
  EOF
}
