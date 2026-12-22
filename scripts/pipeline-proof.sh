#!/usr/bin/env bash
# Prove the pipeline on this machine, end to end.
#
# It starts what the pipeline needs (a local registry, a real kind cluster with
# ArgoCD, a real SonarQube, a real Jenkins controller), runs the repository's
# Jenkinsfile on that controller, and then asserts what came out: the build
# result, the quality gate, the image the cluster is running, and that ArgoCD is
# the thing that put it there. Everything started here dies with the job.
#
# Called by .github/workflows/ci.yml. The transcript lands in docs/proof/ and is
# uploaded as an artifact.
set -euo pipefail

REPO_SLUG="${REPO_SLUG:-AhmedBahaa244/devsecops-pipeline}"
REPO_URL="${REPO_URL:-https://github.com/${REPO_SLUG}.git}"
SONAR_URL="http://localhost:9000"
JENKINS_URL="http://localhost:8080"
JENKINS_USER="ci"
PROJECT_KEY="shortlink"
REGISTRY="localhost:5001"
IMAGE="shortlink"
# the pipeline tags the image with the short commit, so the proof knows what to expect
CLUSTER="ci"
ARGOCD_VERSION="${ARGOCD_VERSION:-v3.6.7}"
COMMIT_TAG="$(git rev-parse --short=7 HEAD)"

mkdir -p docs/proof
LOG="docs/proof/pipeline-$(date -u +%Y%m%dT%H%M%SZ).log"
exec > >(tee -a "$LOG") 2>&1

say() { printf '\n=== %s ===\n' "$*"; }
random_password() {
  python3 -c 'import secrets, string; print("".join(secrets.choice(string.ascii_letters + string.digits) for _ in range(24)))'
}
jqget() { jq -r "$1" 2>/dev/null || true; }

JENKINS_PASSWORD="$(random_password)"
SONAR_ADMIN_PASSWORD="$(random_password)"

cleanup() {
  say "containers at the end"
  docker ps --format '{{.Names}}\t{{.Status}}' || true
}
trap cleanup EXIT

say "the machine"
docker version --format 'docker server {{.Server.Version}}'
kind version
nproc
free -g | head -2

# ---------------------------------------------------------------- the registry
say "a registry the cluster can pull from, and one the daemon can push to"
docker rm -f kind-registry >/dev/null 2>&1 || true
docker run -d --name kind-registry -p "${REGISTRY#localhost:}:5000" registry:2.8 >/dev/null
for _ in $(seq 1 30); do
  if curl -fsS "http://$REGISTRY/v2/" >/dev/null 2>&1; then break; fi
  sleep 1
done
curl -s "http://$REGISTRY/v2/" && echo

# ------------------------------------------------------------------- the cluster
say "a kind cluster that knows the registry by name"
cat > /tmp/kind-config.yaml <<'KIND'
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
containerdConfigPatches:
  - |-
    [plugins."io.containerd.grpc.v1.cri".registry.mirrors."localhost:5001"]
      endpoint = ["http://kind-registry:5000"]
    [plugins."io.containerd.cri.v1.images".registry.mirrors."localhost:5001"]
      endpoint = ["http://kind-registry:5000"]
KIND
kind delete cluster --name "$CLUSTER" >/dev/null 2>&1 || true
kind create cluster --name "$CLUSTER" --config /tmp/kind-config.yaml --wait 180s
docker network connect kind kind-registry
kubectl get nodes -o wide

# --------------------------------------------------------------------- argocd
say "ArgoCD, and a faster reconciliation so the proof does not wait three minutes"
kubectl create namespace argocd --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -n argocd --server-side --force-conflicts -f "https://raw.githubusercontent.com/argoproj/argo-cd/${ARGOCD_VERSION}/manifests/install.yaml" >/dev/null
kubectl -n argocd rollout status deployment/argocd-redis --timeout=300s
kubectl -n argocd rollout status deployment/argocd-repo-server --timeout=300s
kubectl -n argocd rollout status deployment/argocd-server --timeout=300s
kubectl -n argocd rollout status deployment/argocd-applicationset-controller --timeout=300s || true
kubectl -n argocd patch configmap argocd-cm --type merge -p '{"data":{"timeout.reconciliation":"15s"}}'
kubectl -n argocd get pods

say "tell ArgoCD about this repository's gitops branch"
kubectl apply -f gitops/application.yaml
sleep 5
kubectl -n argocd get application shortlink -o jsonpath='{.spec.source.targetRevision} on {.spec.source.path}{"\n"}'

# ------------------------------------------------------------------ sonarqube
say "SonarQube"
docker rm -f sonarqube >/dev/null 2>&1 || true
docker run -d --name sonarqube -p 9000:9000 \
  --add-host=host.docker.internal:host-gateway \
  -e SONAR_ES_BOOTSTRAP_CHECKS_DISABLE=true \
  sonarqube:lts-community >/dev/null

sonar_up=""
for _ in $(seq 1 100); do
  state=$(curl -s "$SONAR_URL/api/system/status" | jqget '.status // "starting"' 2>/dev/null || echo starting)
  printf 'sonarqube: %s\n' "$state"
  if [ "$state" = "UP" ]; then
    sonar_up=yes
    break
  fi
  sleep 6
done
if [ -z "$sonar_up" ]; then
  docker logs sonarqube 2>&1 | tail -40
  echo "SonarQube did not come up, so nothing after this would mean anything"
  exit 1
fi

say "the admin password, a scanner token, the gate and the webhook"
curl -s -u admin:admin -X POST "$SONAR_URL/api/users/change_password" \
  --data-urlencode "login=admin" \
  --data-urlencode "previousPassword=admin" \
  --data-urlencode "password=$SONAR_ADMIN_PASSWORD" >/dev/null || true
auth="admin:$SONAR_ADMIN_PASSWORD"

curl -s -u "$auth" -X POST "$SONAR_URL/api/user_tokens/generate" \
  --data-urlencode "name=jenkins" | jqget '.token // empty' > /tmp/sonar-token
if [ ! -s /tmp/sonar-token ]; then
  echo "no scanner token, the API refused the request"
  exit 1
fi
echo "scanner token: $(wc -c < /tmp/sonar-token) bytes, the value is never printed"

bash scripts/sonar-quality-gate.sh "$SONAR_URL" "$auth"

curl -s -u "$auth" -X POST "$SONAR_URL/api/webhooks/create" \
  --data-urlencode "name=jenkins" \
  --data-urlencode "url=http://host.docker.internal:8080/sonarqube-webhook/" \
  | jq -c '{webhook: .webhook.name, url: .webhook.url}'

# -------------------------------------------------------------------- jenkins
say "build and start the controller"
docker build -t devsecops-jenkins:ci jenkins/
# the runner's kubeconfig is 0600 and the controller runs as another uid, so hand it a readable copy
install -m 0644 "$HOME/.kube/config" /tmp/kubeconfig
docker rm -f jenkins >/dev/null 2>&1 || true
docker run -d --name jenkins --network host \
  --group-add "$(stat -c '%g' /var/run/docker.sock)" \
  -v /var/run/docker.sock:/var/run/docker.sock \
  -v "$PWD/jenkins/casc.yaml:/var/jenkins_home/casc.yaml:ro" \
  -v /tmp/kubeconfig:/var/jenkins_home/.kube/config:ro \
  -e CASC_JENKINS_CONFIG=/var/jenkins_home/casc.yaml \
  -e KUBECONFIG=/var/jenkins_home/.kube/config \
  -e JENKINS_ADMIN_PASSWORD="$JENKINS_PASSWORD" \
  -e SONAR_TOKEN="$(cat /tmp/sonar-token)" \
  -e GITHUB_TOKEN="${GITHUB_TOKEN:-}" \
  -e APP_REPO_URL="$REPO_URL" \
  devsecops-jenkins:ci >/dev/null

jenkins_up=""
for _ in $(seq 1 90); do
  code=$(curl -s -o /dev/null -w '%{http_code}' -u "$JENKINS_USER:$JENKINS_PASSWORD" \
    "$JENKINS_URL/api/json" 2>/dev/null || echo 000)
  printf 'jenkins: %s\n' "$code"
  if [ "$code" = "200" ]; then
    jenkins_up=yes
    break
  fi
  sleep 5
done
if [ -z "$jenkins_up" ]; then
  docker logs jenkins 2>&1 | tail -60
  echo "the controller did not come up"
  exit 1
fi

say "the controller built its job from jenkins/casc.yaml"
job_found=""
for _ in $(seq 1 24); do
  curl -s -u "$JENKINS_USER:$JENKINS_PASSWORD" "$JENKINS_URL/api/json?tree=jobs%5Bname%5D" | jq -c .
  if curl -sf -o /dev/null -u "$JENKINS_USER:$JENKINS_PASSWORD" "$JENKINS_URL/job/shortlink/api/json"; then
    job_found=yes
    break
  fi
  sleep 5
done
if [ -z "$job_found" ]; then
  echo "the job was not created; the configuration as code did not apply"
  docker logs jenkins 2>&1 | grep -i -A10 'configuration-as-code' | tail -40
  exit 1
fi

jenkins_trigger() {
  local query="$1" code
  # the crumb belongs to the session that asked for it, so both calls share a cookie jar
  crumb_json=$(curl -s -c /tmp/jar -b /tmp/jar -u "$JENKINS_USER:$JENKINS_PASSWORD" \
    "$JENKINS_URL/crumbIssuer/api/json")
  crumb_field=$(echo "$crumb_json" | jqget '.crumbRequestField // empty')
  crumb_value=$(echo "$crumb_json" | jqget '.crumb // empty')
  echo "crumb: ${crumb_field:-none}"
  code=$(curl -s -c /tmp/jar -b /tmp/jar -o /tmp/trigger.txt -w '%{http_code}' \
    -u "$JENKINS_USER:$JENKINS_PASSWORD" \
    -H "${crumb_field:-X-No-Crumb}: ${crumb_value:-none}" \
    -X POST "$JENKINS_URL/job/shortlink/buildWithParameters?$query")
  echo "buildWithParameters $code"
  if [ "$code" -ge 300 ]; then
    echo "the trigger was refused, and this is what the controller said:"
    head -20 /tmp/trigger.txt
    exit 1
  fi
}

jenkins_wait() {
  local label="$1" previous="$2" number="" building result
  for _ in $(seq 1 60); do
    number=$(curl -s -u "$JENKINS_USER:$JENKINS_PASSWORD" \
      "$JENKINS_URL/job/shortlink/api/json?tree=lastBuild%5Bnumber%5D" | jqget '.lastBuild.number // empty')
    if [ -n "$number" ] && [ "$number" != "$previous" ]; then
      break
    fi
    sleep 5
  done
  if [ -z "$number" ] || [ "$number" = "$previous" ]; then
    echo "no new build started for: $label"
    exit 1
  fi
  echo "$label: build number $number"
  BUILD_NUMBER_RESULT=""
  for _ in $(seq 1 150); do
    state=$(curl -s -u "$JENKINS_USER:$JENKINS_PASSWORD" \
      "$JENKINS_URL/job/shortlink/$number/api/json?tree=building,result")
    building=$(echo "$state" | jqget '.building')
    result=$(echo "$state" | jqget '.result // empty')
    printf '%s build %s: building=%s result=%s\n' "$label" "$number" "$building" "$result"
    if [ "$building" = "false" ]; then
      BUILD_NUMBER_RESULT="$result"
      break
    fi
    sleep 10
  done
  BUILD_NUMBER_LAST="$number"
}

# what a failing stage says in the log, since the stage api needs another plugin
log_has() {
  curl -s -u "$JENKINS_USER:$JENKINS_PASSWORD" \
    "$JENKINS_URL/job/shortlink/$1/consoleText" | grep -c "$2" || true
}

say "build 1: the pipeline on main, which has to end green"
previous=$(curl -s -u "$JENKINS_USER:$JENKINS_PASSWORD" \
  "$JENKINS_URL/job/shortlink/api/json?tree=lastBuild%5Bnumber%5D" | jqget '.lastBuild.number // empty')
jenkins_trigger "BRANCH=main"
jenkins_wait "build 1" "$previous"
build_number="$BUILD_NUMBER_LAST"
result="$BUILD_NUMBER_RESULT"

say "the build log"
curl -s -u "$JENKINS_USER:$JENKINS_PASSWORD" \
  "$JENKINS_URL/job/shortlink/$build_number/consoleText" | tail -120

say "make the project judge the change, not the whole history"
curl -s -u "$auth" -X POST "$SONAR_URL/api/new_code_periods/set" \
  --data-urlencode "project=$PROJECT_KEY" \
  --data-urlencode "type=PREVIOUS_VERSION" -o /tmp/newcode.json -w 'new code period: %{http_code}\n'
cat /tmp/newcode.json

say "what the build says about itself"
curl -s -u "$JENKINS_USER:$JENKINS_PASSWORD" \
  "$JENKINS_URL/job/shortlink/$build_number/api/json?tree=result,stages%5Bname,status%5D" \
  | jq -c '{result: .result, stages: [(.stages // [])[] | {name, status}]}'

say "the quality gate, read from SonarQube rather than from the build"
gate_status=$(curl -s -u "$auth" "$SONAR_URL/api/qualitygates/project_status?projectKey=$PROJECT_KEY" | jqget '.projectStatus.status // empty')
echo "quality gate status: $gate_status"
curl -s -u "$auth" "$SONAR_URL/api/qualitygates/project_status?projectKey=$PROJECT_KEY" \
  | jq -r '.projectStatus.conditions[] | "  \(.metricKey): \(.actualValue) \(.comparator) \(.errorThreshold) -> \(.status)"'
curl -s -u "$auth" "$SONAR_URL/api/measures/component?component=$PROJECT_KEY&metricKeys=coverage,bugs,vulnerabilities,code_smells,duplicated_lines_density" \
  | jq -r '.component.measures[] | "  \(.metric): \(.value)"'

say "what the cluster is running, and who put it there"
kubectl -n devsecops get all
running_image=$(kubectl -n devsecops get deployment shortlink -o jsonpath='{.spec.template.spec.containers[0].image}')
echo "deployment image: $running_image"
tracking=$(kubectl -n devsecops get deployment shortlink -o jsonpath='{.metadata.annotations.argocd\.argoproj\.io/tracking-id}')
echo "argocd tracking annotation: ${tracking:-none}"
kubectl -n argocd get application shortlink -o jsonpath='{.status.sync.status}/{.status.health.status}{"\n"}'
kubectl -n argocd get application shortlink -o jsonpath='{.status.sync.revision}{"\n"}'
kubectl -n devsecops rollout status deployment/shortlink --timeout=120s
kubectl -n devsecops exec deployment/shortlink -- python3 -c "import urllib.request;print(urllib.request.urlopen('http://127.0.0.1:8080/healthz').read().decode())"

say "build 2: the quality gate has to reject untested code"
previous="$build_number"
jenkins_trigger "BRANCH=gate-fail"
jenkins_wait "build 2" "$previous"
gate_build="$BUILD_NUMBER_LAST"
gate_build_result="$BUILD_NUMBER_RESULT"
gate_rejected=$(log_has "$gate_build" "GATE-REJECTED")
echo "build 2 ended as $gate_build_result, and said GATE-REJECTED $gate_rejected time(s)"
curl -s -u "$JENKINS_USER:$JENKINS_PASSWORD" "$JENKINS_URL/job/shortlink/$gate_build/consoleText" | tail -120

say "what SonarQube thinks of that analysis"
curl -s -u "$auth" "$SONAR_URL/api/qualitygates/project_status?projectKey=$PROJECT_KEY" \
  | jq -c '{status: .projectStatus.status, conditions: [.projectStatus.conditions[] | {metricKey, actualValue, status}]}'
curl -s -u "$auth" "$SONAR_URL/api/measures/component?component=$PROJECT_KEY&metricKeys=coverage,new_coverage,lines_to_cover,uncovered_lines" \
  | jq -c '[.component.measures[] | {metric, value}]'

say "build 3: the Trivy gate has to reject a known-old image"
previous="$gate_build"
jenkins_trigger "BRANCH=main&SCAN_IMAGE=python:3.8-slim"
jenkins_wait "build 3" "$previous"
scan_build="$BUILD_NUMBER_LAST"
scan_build_result="$BUILD_NUMBER_RESULT"
scan_rejected=$(log_has "$scan_build" "SCAN-REJECTED")
echo "build 3 ended as $scan_build_result, and said SCAN-REJECTED $scan_rejected time(s)"
curl -s -u "$JENKINS_USER:$JENKINS_PASSWORD" "$JENKINS_URL/job/shortlink/$scan_build/consoleText" | tail -25

say "the quality gate after the last analysis of main"
gate_status=$(curl -s -u "$auth" "$SONAR_URL/api/qualitygates/project_status?projectKey=$PROJECT_KEY" | jqget '.projectStatus.status // empty')
echo "quality gate status: $gate_status"

say "the verdict"
failed=0
fail() { echo "FAIL: $*"; failed=1; }
[ "$result" = "SUCCESS" ] || fail "the build ended as '$result', not SUCCESS"
[ "$gate_status" = "OK" ] || fail "the quality gate is '$gate_status', not OK"
[ "$running_image" = "$REGISTRY/$IMAGE:$COMMIT_TAG" ] || fail "the cluster runs '$running_image', the pipeline built '$REGISTRY/$IMAGE:$COMMIT_TAG'"
[ -n "${tracking:-}" ] || fail "the deployment has no ArgoCD tracking annotation, so something else applied it"
[ "$gate_build_result" = "FAILURE" ] || fail "the build on untested code ended as '$gate_build_result', it should have been rejected"
[ "$gate_rejected" != "0" ] || fail "the build on untested code did not report a rejected quality gate"
[ "$scan_build_result" = "FAILURE" ] || fail "the build that scanned an old image ended as '$scan_build_result', it should have been rejected"
[ "$scan_rejected" != "0" ] || fail "the old-image build did not report a rejected scan"
if [ "$failed" -ne 0 ]; then
  echo "the pipeline did not do what this repository says it does"
  exit 1
fi
echo "PASS: the pipeline ran on a real controller, the gate passed on good code and failed on untested code, the scan failed on an old image, and ArgoCD deployed the image the pipeline built"
