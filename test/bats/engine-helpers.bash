# shellcheck shell=bash
# Helpers of the engine propagation bats (engine-sync.bats, engine-notify.bats). Every name in the fixtures is neutral (example-org, consumer-a,
# example-engine): this repository is public.

# dig <letter>: a well-formed sha256 digest made of one repeated hex letter (dig a -> sha256:aaaa...)
dig() { printf 'sha256:%s' "$(printf "$1%.0s" {1..64})"; }

# out <name>: the last value written to GITHUB_OUTPUT under that name
out() { grep "^$1=" "$GITHUB_OUTPUT" | tail -n 1 | cut -d= -f2-; }

# refute_grep <grep args>: fails the test when the pattern IS found (a bare `! grep` in the middle of a bats test never fails it)
refute_grep() {
  if grep -q "$@"; then
    echo "unexpected match: $*"
    return 1
  fi
}

# refute_leak <text>: the text carries no token, no ARN and no account id (G17)
refute_leak() {
  local t=$1 bad
  for bad in 'ghs_FAKE' 'arn:aws' "$(printf '%012d' 7)" 'example-secret-role'; do
    if [[ $t == *"$bad"* ]]; then
      echo "leaked '$bad' in: $t"
      return 1
    fi
  done
}

# images <tags=letter>...: the fake ECR repository. 'latest,0.2.0=b' is one image with two tags and the digest of the letter b; '=c' has no tag.
images() {
  local arr='[]' spec tags letter
  for spec in "$@"; do
    tags="${spec%%=*}"
    letter="${spec##*=}"
    arr="$(jq -c --arg t "$tags" --arg d "$(dig "$letter")" '. + [({imageDigest: $d, repositoryName: "example-engine"} + (if $t == "" then {} else {imageTags: ($t | split(","))} end))]' <<<"$arr")"
  done
  jq -n --argjson a "$arr" '{imageDetails: $a}' >"$BATS_TEST_TMPDIR/images.json"
  export FAKE_ECR_IMAGES="$BATS_TEST_TMPDIR/images.json"
}

# write_data <version> <digest letter>: a data file that meets the contract (one version line, one digest line)
write_data() {
  mkdir -p "$(dirname "$DATA")"
  printf "export const engine = {\n  version: '%s',\n  digest: '%s',\n} as const;\n" "$1" "$(dig "$2")" >"$DATA"
}

# sync_env: a valid call of lego-engine-sync with the defaults of its contract
sync_env() {
  ACCT="$(printf '%012d' 7)"
  ROLE="arn:aws:iam::${ACCT}:role/example-secret-role"
  export INPUT_DATA_FILE=infra/engine.ts INPUT_ECR_REPOSITORY=example-engine INPUT_AWS_REGION=us-east-2 INPUT_ROLE_ARN="$ROLE"
  export INPUT_BRANCH=develop INPUT_VERIFY_COMMAND=true INPUT_EXCLUDE_VERSIONS='[]' INPUT_DEPLOY_WORKFLOW=ci.yml INPUT_RELEASED_VERSION=""
  export INPUT_REGISTRY_ROLE_ARN="" INPUT_CODEARTIFACT_DOMAIN="" INPUT_CODEARTIFACT_DOMAIN_OWNER="" INPUT_CODEARTIFACT_REPOSITORY="" INPUT_REGISTRY_SCOPE=""
  export GITHUB_REPOSITORY=example-org/consumer-a GITHUB_SERVER_URL=https://git.example.com GITHUB_RUN_ID=42
  export GH_TOKEN=ghs_FAKEFAKEFAKEFAKEFAKEFAKEFAKEFAKE0001
}
