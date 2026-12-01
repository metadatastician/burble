#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# Consumer policy for this non-release signing experiment. The source commit,
# run ID and artifact ID must come from the caller run, independently of the bundle.
set -euo pipefail
[[ $# == 5 ]] || { echo 'usage: bash verify-otp-canary.sh ARCHIVE BUNDLE SOURCE_COMMIT RUN_ID ARTIFACT_ID' >&2; exit 2; }
archive=$1 bundle=$2 source_commit=$3 run_id=$4 artifact_id=$5
subject=burble-otp-canary-linux-amd64.tar.gz
[[ -f "$archive" && -s "$bundle" && ${archive##*/} == "$subject" ]]
[[ "$source_commit" =~ ^[0-9a-f]{40}$ && "$run_id" =~ ^[1-9][0-9]*$ && "$artifact_id" =~ ^[1-9][0-9]*$ ]]
source_ref=refs/heads/canary/burble-otp-signing
signer=hyperpolymath/proven-cicd-and-workflows/.github/workflows/burble-otp-signing-canary.yml
signer_commit=d72bdb8b9d261ea2ba914e139ac0e7946840415a
predicate_type=https://github.com/metadatastician/burble/attestations/otp-canary/v1
digest=$(sha256sum < "$archive")
gh attestation verify "$archive" --bundle "$bundle" --repo metadatastician/burble \
  --signer-workflow "$signer" --signer-digest "$signer_commit" \
  --source-ref "$source_ref" --source-digest "$source_commit" \
  --predicate-type "$predicate_type" --deny-self-hosted-runners --format json |
  jq -e --arg name "$subject" --arg sha "${digest%% *}" --arg source "$source_commit" \
    --arg run "$run_id" --arg artifact "$artifact_id" '
    length == 1 and (.[0].verificationResult.statement |
      .subject == [{name:$name,digest:{sha256:$sha}}] and
      .predicate.purpose == "non-release OTP signing trial" and
      .predicate.run_attempt == "1" and .predicate.run_id == $run and
      .predicate.artifact_id == $artifact and .predicate.source_commit == $source)' >/dev/null
printf 'Verified %s SHA-256 %s, source %s, run %s, artifact %s\n' "$subject" "${digest%% *}" "$source_commit" "$run_id" "$artifact_id"
