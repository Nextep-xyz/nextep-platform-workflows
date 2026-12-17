#!/usr/bin/env bash
# The image tag of ecs-deploy-mode=register-image: <resolved prefix><commit sha, cut to the requested length>. ONE definition: validate-inputs.sh
# runs it with a filler sha (to reject a bad input before anything runs) and the deploy-ecs composite runs it with the real commit.
# Env: COMMIT_SHA (40 hex) IMAGE_TAG_PREFIX (template, may be empty) IMAGE_TAG_SHA_LENGTH (0 or empty = the full sha, otherwise 7..40)
#      TPL_PROJECT TPL_STAGE TPL_ENV TPL_REGION (the placeholders of the prefix, see resolve-template.sh)
# Output (stdout): the tag, which must match what build-push-image.sh accepts.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$here/lib/common.sh"
require_env COMMIT_SHA
[[ $COMMIT_SHA =~ ^[0-9a-f]{40}$ ]] || die "ecs-image-tag: COMMIT_SHA must be a full 40-hex commit sha"

length="${IMAGE_TAG_SHA_LENGTH:-0}"
length_ok=false
if [[ $length =~ ^(0|[1-9][0-9]*)$ ]] && ((length == 0 || (length >= 7 && length <= 40))); then length_ok=true; fi
[[ $length_ok == true ]] || die "input 'ecs-image-tag-sha-length' must be 0 (the full sha) or a whole number from 7 to 40 (got '$length')"
((length > 0)) || length=40

prefix="$("$here/resolve-template.sh" ecs-image-tag-prefix "${IMAGE_TAG_PREFIX-}")"
tag="$prefix${COMMIT_SHA:0:length}"
[[ $tag =~ ^[A-Za-z0-9_][A-Za-z0-9._-]{0,127}$ ]] ||
  die "input 'ecs-image-tag-prefix' produces the image tag '$tag', which is not valid (^[A-Za-z0-9_][A-Za-z0-9._-]{0,127}\$)"
printf '%s\n' "$tag"
