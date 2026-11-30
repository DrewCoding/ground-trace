#!/usr/bin/env bash
# Push a locally built game server image to ECR, under the same tag.
#
#   bash scripts/push-image.sh dev2
#
# Build first, from the game repo (Official-Game-Template):
#   docker build -f Dockerfile.server -t game-server:<tag> .
#
# One image serves both paths. AgonesLifecycle only switches on when the Fleet
# sets ORCHESTRATOR=agones, so on Fargate the same build behaves like the
# pre-Agones server.
#
# Tags are never reused. A tag that names two different builds over time
# makes "which build is running?" unanswerable and rollback impossible - the
# reason every local build got a new tag from dev1 on. This refuses one that
# already exists, which matters until the repository is IMMUTABLE and ECR
# refuses it too.
set -euo pipefail

TAG="${1:-}"
REGION="${AWS_REGION:-us-west-1}"
PROJECT="${PROJECT_NAME:-ground-trace}"
LOCAL_IMAGE="${LOCAL_IMAGE:-game-server}"
REPO_NAME="${PROJECT}-game-server"

if [ -z "$TAG" ]; then
  echo "usage: $0 <tag>    e.g. $0 dev3 - a tag that has never been pushed" >&2
  exit 1
fi

# latest is the one tag guaranteed to be reused - by definition it moves.
if [ "$TAG" = "latest" ]; then
  echo "Refusing 'latest': it names a different build after every push. Use a new tag." >&2
  exit 1
fi

if ! docker image inspect "${LOCAL_IMAGE}:${TAG}" >/dev/null 2>&1; then
  echo "No local image ${LOCAL_IMAGE}:${TAG} - build it first (see the top of this script)." >&2
  exit 1
fi

# Also the credentials check: an expired session fails here with AWS's own
# message ("run aws login"), before anything is tagged or pushed.
ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
REGISTRY="${ACCOUNT}.dkr.ecr.${REGION}.amazonaws.com"
REMOTE="${REGISTRY}/${REPO_NAME}:${TAG}"

# describe-images exits non-zero with ImageNotFoundException when the tag is
# free. Any other failure (no repository, no permission) is reported as what
# it is rather than read as "free".
if EXISTING=$(aws ecr describe-images --region "$REGION" --repository-name "$REPO_NAME" \
    --image-ids imageTag="$TAG" --query 'imageDetails[0].imagePushedAt' --output text 2>&1); then
  echo "Tag ${TAG} is already in ${REPO_NAME} (pushed ${EXISTING}). Use a new tag." >&2
  exit 1
elif ! grep -q ImageNotFoundException <<<"$EXISTING"; then
  echo "Could not check ${REPO_NAME} for tag ${TAG}:" >&2
  echo "$EXISTING" >&2
  exit 1
fi

echo "Logging Docker in to ${REGISTRY}..."
# The token is a password valid for 12 hours, piped over stdin so it never
# appears in the process list or shell history.
aws ecr get-login-password --region "$REGION" \
  | docker login --username AWS --password-stdin "$REGISTRY"

echo "Pushing ${LOCAL_IMAGE}:${TAG} -> ${REMOTE}"
docker tag "${LOCAL_IMAGE}:${TAG}" "$REMOTE"
docker push "$REMOTE"

# The digest is the build's real identity: the tag is a name pointing at it.
DIGEST=$(aws ecr describe-images --region "$REGION" --repository-name "$REPO_NAME" \
  --image-ids imageTag="$TAG" --query 'imageDetails[0].imageDigest' --output text)

echo
echo "Pushed ${REMOTE}"
echo "  digest: ${DIGEST}"
echo "Fargate runs it once game_server_image_tag is ${TAG} (Module 6b);"
echo "the Fleet once its values file's image.tag and repository point here (Module 7)."
