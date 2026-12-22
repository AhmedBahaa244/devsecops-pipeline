#!/usr/bin/env bash
# Start a real SonarQube and a real Jenkins controller on this machine, run the
# repository's Jenkinsfile on that controller, then assert what the build and the
# quality gate produced. Everything started here is thrown away with the job.
#
# Called by .github/workflows/ci.yml. The transcript is written to docs/proof/
# and uploaded as an artifact.
set -euo pipefail

REPO_URL="${REPO_URL:-https://github.com/AhmedBahaa244/devsecops-pipeline.git}"
SONAR_URL="http://localhost:9000"
JENKINS_URL="http://localhost:8080"
JENKINS_USER="ci"
PROJECT_KEY="shortlink"

mkdir -p docs/proof
LOG="docs/proof/jenkins-$(date -u +%Y%m%dT%H%M%SZ).log"
exec > >(tee -a "$LOG") 2>&1

say() { printf '\n=== %s ===\n' "$*"; }
random_password() {
  python3 -c 'import secrets, string; print("".join(secrets.choice(string.ascii_letters + string.digits) for _ in range(24)))'
}

JENKINS_PASSWORD="$(random_password)"
SONAR_ADMIN_PASSWORD="$(random_password)"

cleanup() {
  say "containers on this machine at the end"
  docker ps --format '{{.Names}}\t{{.Status}}' || true
}
trap cleanup EXIT

say "docker"
docker version --format '{{.Server.Version}}'
docker network create ci >/dev/null 2>&1 || true

say "start SonarQube"
docker rm -f sonarqube >/dev/null 2>&1 || true
docker run -d --name sonarqube --network ci -p 9000:9000 \
  -e SONAR_ES_BOOTSTRAP_CHECKS_DISABLE=true \
  sonarqube:lts-community >/dev/null

sonar_up=""
for _ in $(seq 1 100); do
  state=$(curl -s "$SONAR_URL/api/system/status" | jq -r '.status // "starting"' 2>/dev/null || echo starting)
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

say "set the admin password and mint a scanner token"
curl -s -u admin:admin -X POST "$SONAR_URL/api/users/change_password" \
  --data-urlencode "login=admin" \
  --data-urlencode "previousPassword=admin" \
  --data-urlencode "password=$SONAR_ADMIN_PASSWORD" >/dev/null || true
auth="admin:$SONAR_ADMIN_PASSWORD"

curl -s -u "$auth" -X POST "$SONAR_URL/api/user_tokens/revoke" \
  --data-urlencode "name=jenkins" >/dev/null || true
curl -s -u "$auth" -X POST "$SONAR_URL/api/user_tokens/generate" \
  --data-urlencode "name=jenkins" | jq -r '.token // empty' > /tmp/sonar-token
if [ ! -s /tmp/sonar-token ]; then
  echo "no scanner token, the API refused the request"
  exit 1
fi
echo "scanner token: $(wc -c < /tmp/sonar-token) bytes, the value is never printed"

say "create the quality gate"
bash scripts/sonar-quality-gate.sh "$SONAR_URL" "$auth"

say "point the SonarQube webhook at the controller"
curl -s -u "$auth" -X POST "$SONAR_URL/api/webhooks/create" \
  --data-urlencode "name=jenkins" \
  --data-urlencode "url=http://jenkins:8080/sonarqube-webhook/" \
  | jq -c '{name: .webhook.name, url: .webhook.url}'

say "build the controller image"
docker build -t devsecops-jenkins:ci jenkins/

say "start the controller"
docker rm -f jenkins >/dev/null 2>&1 || true
docker run -d --name jenkins --network ci -p 8080:8080 \
  -v /var/run/docker.sock:/var/run/docker.sock \
  -v "$PWD/jenkins/casc.yaml:/var/jenkins_home/casc.yaml:ro" \
  -e CASC_JENKINS_CONFIG=/var/jenkins_home/casc.yaml \
  -e JENKINS_ADMIN_PASSWORD="$JENKINS_PASSWORD" \
  -e SONAR_TOKEN="$(cat /tmp/sonar-token)" \
  -e GITHUB_TOKEN="${GITHUB_TOKEN:-}" \
  -e APP_REPO_URL="$REPO_URL" \
  devsecops-jenkins:ci >/dev/null

jenkins_up=""
for _ in $(seq 1 80); do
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
curl -s -u "$JENKINS_USER:$JENKINS_PASSWORD" "$JENKINS_URL/api/json?tree=jobs[name]" | jq -c .
if ! curl -sf -o /dev/null -u "$JENKINS_USER:$JENKINS_PASSWORD" "$JENKINS_URL/job/shortlink/api/json"; then
  echo "the job was not created; the configuration as code did not apply"
  docker logs jenkins 2>&1 | grep -i -A5 'configuration-as-code' | tail -40
  exit 1
fi

say "trigger a build with parameters"
crumb_field=$(curl -s -u "$JENKINS_USER:$JENKINS_PASSWORD" "$JENKINS_URL/crumbIssuer/api/json" | jq -r '.crumbRequestField // empty')
crumb_value=$(curl -s -u "$JENKINS_USER:$JENKINS_PASSWORD" "$JENKINS_URL/crumbIssuer/api/json" | jq -r '.crumb // empty')
curl -s -o /dev/null -w 'buildWithParameters: %{http_code}\n' \
  -u "$JENKINS_USER:$JENKINS_PASSWORD" \
  -H "${crumb_field:-X-No-Crumb}: ${crumb_value:-none}" \
  -X POST "$JENKINS_URL/job/shortlink/buildWithParameters?BRANCH=main"

build_number=""
for _ in $(seq 1 60); do
  number=$(curl -s -u "$JENKINS_USER:$JENKINS_PASSWORD" \
    "$JENKINS_URL/job/shortlink/lastBuild/api/json?tree=number" | jq -r '.number // empty')
  if [ -n "$number" ]; then
    build_number="$number"
    break
  fi
  sleep 5
done
if [ -z "$build_number" ]; then
  echo "no build started"
  exit 1
fi
echo "build number: $build_number"

result=""
for _ in $(seq 1 180); do
  state=$(curl -s -u "$JENKINS_USER:$JENKINS_PASSWORD" \
    "$JENKINS_URL/job/shortlink/$build_number/api/json?tree=building,result")
  building=$(echo "$state" | jq -r '.building')
  result=$(echo "$state" | jq -r '.result // empty')
  printf 'build %s: building=%s result=%s\n' "$build_number" "$building" "$result"
  if [ "$building" = "false" ]; then
    break
  fi
  sleep 10
done

say "the build log"
curl -s -u "$JENKINS_USER:$JENKINS_PASSWORD" "$JENKINS_URL/job/shortlink/$build_number/consoleText" | tail -80

say "what the build says about itself"
curl -s -u "$JENKINS_USER:$JENKINS_PASSWORD" \
  "$JENKINS_URL/job/shortlink/$build_number/api/json?tree=result,stages[name,status]" \
  | jq -c '{result: .result, stages: [.stages[] | {name, status}]}'

say "the quality gate, read from SonarQube rather than from the build"
gate_status=$(curl -s -u "$auth" "$SONAR_URL/api/qualitygates/project_status?projectKey=$PROJECT_KEY" \
  | jq -r '.projectStatus.status // empty')
echo "quality gate status: $gate_status"
curl -s -u "$auth" "$SONAR_URL/api/qualitygates/project_status?projectKey=$PROJECT_KEY" \
  | jq -r '.projectStatus.conditions[] | "  \(.metricKey): \(.actualValue) \(.comparator) \(.errorThreshold) -> \(.status)"'
curl -s -u "$auth" "$SONAR_URL/api/measures/component?component=$PROJECT_KEY&metricKeys=coverage,new_coverage,bugs,vulnerabilities,code_smells,duplicated_lines_density" \
  | jq -r '.component.measures[] | "  \(.metric): \(.value)"'

say "the verdict"
failed=0
if [ "$result" != "SUCCESS" ]; then
  echo "FAIL: the build did not succeed, it ended as '$result'"
  failed=1
fi
if [ "$gate_status" != "OK" ]; then
  echo "FAIL: the quality gate is '$gate_status'"
  failed=1
fi
if ! curl -s -u "$JENKINS_USER:$JENKINS_PASSWORD" \
  "$JENKINS_URL/job/shortlink/$build_number/consoleText" | grep -q 'Quality gate'; then
  echo "FAIL: the build log has no quality gate stage"
  failed=1
fi
if [ "$failed" -ne 0 ]; then
  exit 1
fi
echo "PASS: the pipeline ran on a real Jenkins controller and the quality gate it waited on is OK"
