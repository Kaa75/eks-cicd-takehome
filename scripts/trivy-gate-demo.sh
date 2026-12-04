#!/usr/bin/env bash
# Shows what the image gate in pr.yml / deploy.yml does, on this machine:
#   1. the app image passes (no CRITICAL with a fix available)
#   2. an image with a known, fixable CRITICAL fails (exit code 1)
#   3. the app image WITHOUT --ignore-unfixed: shows whether the flag hides anything
# Same Trivy version and flags as CI. Needs Docker only.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

TRIVY="aquasec/trivy:0.77.0"
PYTHON_IMAGE=$(sed -n 's/^ARG PYTHON_IMAGE=//p' app/Dockerfile)

trivy_run() {
  MSYS_NO_PATHCONV=1 docker run --rm \
    -v /var/run/docker.sock:/var/run/docker.sock \
    -v trivy-cache:/root/.cache "$TRIVY" image --quiet "$@"
}

# Download the vulnerability database first (cached in the Docker volume
# trivy-cache), so a slow download is never mistaken for a failed gate below.
if ! trivy_run --download-db-only --timeout 30m; then
  echo "could not download the Trivy vulnerability database" >&2
  exit 2
fi
trivy() { trivy_run --skip-db-update --scanners vuln "$@"; }

docker build -q -t takehome-app:gate-demo app/ >/dev/null

# Deliberately vulnerable: PyYAML 5.3.1 has CVE-2020-14343 (CRITICAL, fixed in 5.4).
docker build -q -t takehome-vuln-demo:latest - >/dev/null <<DOCKERFILE
FROM $PYTHON_IMAGE
RUN pip install --no-cache-dir pyyaml==5.3.1
DOCKERFILE

echo "=== 1. App image, CI gate (CRITICAL, fixable only, exit code 1) ==="
trivy --severity CRITICAL --ignore-unfixed --exit-code 1 takehome-app:gate-demo
echo ">>> exit code: $?  (0 = pipeline continues)"

echo
echo "=== 2. Vulnerable image, same gate ==="
trivy --severity CRITICAL --ignore-unfixed --exit-code 1 takehome-vuln-demo:latest
echo ">>> exit code: $?  (1 = pipeline fails, PR cannot merge)"

echo
echo "=== 3. App image WITHOUT --ignore-unfixed (CRITICAL with no fix yet) ==="
trivy --severity CRITICAL --exit-code 0 takehome-app:gate-demo
echo ">>> anything listed here has no fixed version yet: reported in CI, not blocking."
echo ">>> nothing listed = the --ignore-unfixed flag hides nothing today."
