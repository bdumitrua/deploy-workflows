#!/usr/bin/env bash
# Every check of this repository, each in a one-off container.
#   scripts/check.sh                  check everything
#   scripts/check.sh --fix <files>    format these shell files first, then check everything
set -euo pipefail
cd "$(dirname "$0")/.."

actionlint_image=rhysd/actionlint:1.7.12
shfmt_image=mvdan/shfmt:v3.14.1
shellcheck_image=koalaman/shellcheck:v0.11.0
test_image=alpine:3.24.3
mount=(-v "$PWD:/mnt" -w /mnt)

if [[ ${1:-} == --fix ]]; then
    shift
    if (($#)); then
        docker run --rm --user "$(id -u):$(id -g)" "${mount[@]}" "$shfmt_image" -i 4 -ci -w "$@"
    fi
fi

# actionlint also runs shellcheck on every run: block.
echo "== actionlint"
docker run --rm "${mount[@]}" "$actionlint_image" -color

echo "== shfmt"
docker run --rm "${mount[@]}" "$shfmt_image" -i 4 -ci -d .

echo "== shellcheck"
mapfile -t files < <(docker run --rm "${mount[@]}" "$shfmt_image" -f .)
docker run --rm "${mount[@]}" "$shellcheck_image" "${files[@]}"

# The rollback steps run as written in the workflow; they need git and jq
echo "== rollback test"
docker run --rm -v "$PWD:/src:ro" "$test_image" \
    sh -c 'apk add -q --no-cache bash git jq >/dev/null && bash /src/tests/rollback.test.sh'
