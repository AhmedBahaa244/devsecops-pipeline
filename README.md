# devsecops-pipeline

[![ci](https://github.com/AhmedBahaa244/devsecops-pipeline/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/AhmedBahaa244/devsecops-pipeline/actions/workflows/ci.yml)
[![license: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

A small URL shortener and the pipeline that has to approve it before it reaches a cluster. Jenkins runs the pipeline, SonarQube holds a quality gate, Trivy scans the image, and ArgoCD is the only thing that deploys.

I built this because my CV lists Jenkins and SonarQube and I had only met them in a lab, where somebody else had already set them up. Here I set them up, the job comes from a file in the repo, and the build goes red when the gates are unhappy. Every sentence below is something the CI asserts; if the behaviour changes, the build fails.

The last run that went through all of it is [51027690795](https://github.com/AhmedBahaa244/devsecops-pipeline/actions/runs/51027690795): four jobs, all green, and inside them the three builds described further down.

## What a push does

GitHub Actions is the machine that starts things. It boots a Jenkins controller, triggers the build, and then checks what came out. The pipeline itself is the `Jenkinsfile`, and it runs on that controller in this order:

1. checks out the branch
2. runs the tests and needs 90% coverage before it continues
3. sends the analysis to SonarQube
4. waits for the quality gate, and stops if the gate says no
5. builds the image
6. scans the image with Trivy, and stops if the scan finds something it can fix
7. pushes the image to a registry
8. writes the new tag into `gitops/dev/deployment.yaml` and commits it to the `gitops/dev` branch
9. waits for ArgoCD to sync that commit
10. checks the image running in the cluster is the exact image it just built, then calls the app from inside the pod

Steps 5 to 10 only happen if the gate passed. That ordering is the whole point of the project.

## The app

A URL shortener: `POST /shorten` gives you a code, `GET /<code>` redirects, `GET /stats` counts. Flask, gunicorn, and a dictionary in memory behind a lock.

It is small because the pipeline is the subject. It still has to be real enough that a test can fail, an image can be scanned, and a pod can be unhealthy.

The image runs as uid 10001 with a read-only root filesystem. That last part broke gunicorn the first time: it writes a temporary file, and with a read-only `/tmp` it dies. There is an `emptyDir` mounted on `/tmp` now, which is a nicer thing to have learned from a crash than from a blog post.

## The pipeline in this repo

```
Jenkinsfile              the pipeline itself
jenkins/Dockerfile       the controller: plugins, trivy, sonar-scanner, kubectl, docker cli
jenkins/casc.yaml        the job, the credentials and the SonarQube server, as code
jenkins/plugins.txt      the plugins, pinned in the image
sonar-project.properties where the sources and the coverage report are
scripts/pipeline-proof.sh    starts everything, runs the build, asserts the result
scripts/sonar-quality-gate.sh    creates the gate and its four conditions
gitops/application.yaml  ArgoCD's view of the deployment
gitops/dev/              what ArgoCD applies: namespace, deployment, service
docs/guide-ar.md         the Arabic walkthrough, phase by phase
docs/interview-notes.md  the questions this invites, answered
```

The controller is built from the Dockerfile on every run and thrown away after it. Nothing is clicked in a browser, so nothing exists only in one machine's memory.

## The gates, and why they have numbers

The quality gate is mine, not the default one. It asks for coverage of at least 95% across the project, no more than 3% duplicated lines, zero blocker issues and zero critical issues, and it also looks at the coverage of new code when a build adds some. A gate without numbers cannot fail, and a gate that cannot fail is a line in a log.

The pipeline passes the build number as the project version, so each build is a version of the project and the server can compare it with the one before it.

Trivy runs twice. Once with the full table in the log so a human can read it, once with `--exit-code 1` so the build can fail. It fails on HIGH and CRITICAL that have a fix. Vulnerabilities with no published fix do not fail the build, and the README says that in those words because "the scan passed" would otherwise read as "there are no vulnerabilities".

## Why ArgoCD and not kubectl

Jenkins does not have cluster admin here. It writes a tag into git, and ArgoCD, which is watching that branch, applies it. Two consequences I wanted: rolling back is reverting a commit, and the thing that built the image is not the thing that can change the cluster.

You can check it did the work rather than assume it: the Deployment carries `argocd.argoproj.io/tracking-id`, which ArgoCD adds and `kubectl apply` does not. The pipeline also compares the image in the cluster with the image it built, and fails if they differ.

## Proving the gates actually fail

A gate nobody has seen fail is a guess. So the proof runs three builds:

- build 1 on `main`: has to end green, with the gate OK and the cluster running the image it built
- build 2 on the `gate-fail` branch, which has one module and no tests for it: coverage lands at 94.1%, above the 90% the tests demand and below the 95% the gate demands, so the build reaches the quality gate and is rejected there
- build 3 with `SCAN_IMAGE=python:3.8-slim`: an image that is old enough to have fixable HIGH vulnerabilities, so Trivy has to reject it

The proof checks that each of those failures happened at the right stage. If a gate quietly stops working, the CI job goes red, which is the only way I trust it.

## What went wrong on the way

The first version of the image ran gunicorn with two workers. The store is a dictionary in the process, so each worker had its own copy: a code shortened on one worker returned 404 on the other. The test that caught it was the one that follows the redirect over HTTP, and it failed about half the time. One worker with threads now, and the deployment is one replica for the same reason.

The Trivy install step died on a 404: the release asset for the version I pinned no longer exists at that path. Pinned to a version that does.

`curl` reads the square brackets in `?tree=jobs[name]` as a glob and exits with "URL malformed". The brackets are percent-encoded now.

## What the CI proves

Four jobs.

**Lint** runs yamllint, hadolint on the Dockerfile, shellcheck on the scripts, and compiles the Python.

**Tests and the image** runs pytest with the 90% floor, builds the image, starts it, and talks to it over HTTP: the health endpoint answers, a URL is shortened, following the code returns a 302 to the original address, the hit is counted, and the container is not running as root.

**Image scan** runs Trivy over the image and fails on any fixable HIGH or CRITICAL.

**Jenkins pipeline and quality gate** starts a registry, a kind cluster with ArgoCD, a SonarQube and a Jenkins controller, runs the three builds above, and asserts the build results, the failed stage of each, the quality gate read from SonarQube, the image in the cluster, the ArgoCD tracking annotation, and the app answering from inside the pod.

## What it does not do

- The controller is ephemeral. It lives for one run, on HTTP, with a password generated per run. No agents, no persistence, no single sign-on.
- SonarQube is ephemeral too. No history across runs, no branches, no trend.
- The registry is local to the runner and plain HTTP. No image signing, no SBOM, no admission control## Run it locally

Every step the CI runs can be run on one machine. The commands below are the
ones in `.github/workflows/ci.yml`, in the same order, so a green run here and a
green run there mean the same thing.

### The app on its own

```bash
cd app
python3 -m pip install -r requirements-dev.txt
python3 -m pytest --cov=src --cov-report=term-missing --cov-fail-under=90
```

The 90% coverage floor is the CI's own; the step fails below it.

```bash
docker build -t shortlink:local .
docker run -d --name shortlink -p 8080:8080 shortlink:local

curl -fsS http://localhost:8080/healthz

code=$(curl -fsS -X POST http://localhost:8080/shorten \
  -H 'content-type: application/json' \
  -d '{"url":"https://example.com/a-long-path?q=1"}' | jq -r .code)

curl -s -o /dev/null -w '%{http_code}\n' "http://localhost:8080/$code"   # 302
curl -s -D - -o /dev/null "http://localhost:8080/$code" | tr -d '\r' | grep -i '^location:'
curl -fsS http://localhost:8080/stats

docker run --rm --entrypoint id shortlink:local -u    # 10001, not 0

docker logs shortlink
docker rm -f shortlink
```

### The scan, with the same gate

```bash
curl -sSfL https://raw.githubusercontent.com/aquasecurity/trivy/main/contrib/install.sh \
  | sudo sh -s -- -b /usr/local/bin v0.77.0

# the readable table the log shows
trivy image --severity HIGH,CRITICAL --ignore-unfixed --scanners vuln shortlink:local

# the gate: a non-zero exit on a fixable HIGH or CRITICAL
trivy image --severity HIGH,CRITICAL --ignore-unfixed --scanners vuln \
  --exit-code 1 --quiet shortlink:local
```

### The linters

```bash
python3 -m pip install --quiet yamllint==1.35.1
yamllint -c .yamllint.yaml .github/workflows/ app/

curl -sSLo /tmp/hadolint https://github.com/hadolint/hadolint/releases/download/v2.12.0/hadolint-Linux-x86_64
chmod +x /tmp/hadolint
/tmp/hadolint --failure-threshold warning app/Dockerfile

for f in scripts/*.sh; do shellcheck "$f"; done
python3 -m compileall -q app/src app/tests
```

### Jenkins, the quality gate and the cluster

Needs Docker, kind and kubectl.

```bash
bash scripts/pipeline-proof.sh
```

It starts a local registry, a kind cluster with ArgoCD, a SonarQube and a
Jenkins controller, runs the three builds, prints the transcript and exits
non-zero if any assertion fails. The controller is left running on
`http://localhost:8080` (user `ci`, password in the first lines of the
transcript) if you want to click through it.

## Toolchain and pinned versions

A version that moves under you is a build that fails for a reason you did not
cause. Everything the pipeline depends on is pinned, and bumping one is a commit
that says so.

| Tool | Version | Pinned in |
| --- | --- | --- |
| Python for the tests | 3.12 | `.github/workflows/ci.yml` |
| Python for the image | `3.12-slim-bookworm` | `app/Dockerfile` |
| Coverage floor | 90% | `ci.yml`, `--cov-fail-under=90` |
| yamllint | 1.35.1 | `ci.yml` |
| hadolint | v2.12.0 | `ci.yml` |
| shellcheck | the runner's package | `ci.yml`, `apt-get install shellcheck` |
| Trivy | v0.77.0 | `ci.yml` (`env.TRIVY_VERSION`) and `jenkins/Dockerfile` (`ARG TRIVY_VERSION`) |
| Jenkins controller | `jenkins/jenkins:lts-jdk21` | `jenkins/Dockerfile` |
| Jenkins plugins | the pinned list | `jenkins/plugins.txt` |
| sonar-scanner CLI | 8.5.0.16571 | `jenkins/Dockerfile` |
| SonarQube | `sonarqube:lts-community` | `scripts/pipeline-proof.sh` |
| ArgoCD | v3.6.7 | `scripts/pipeline-proof.sh` (`ARGOCD_VERSION`) |
| kind | v0.33.0 | `ci.yml` |
| kubectl | v1.33.4 | `ci.yml` and `jenkins/Dockerfile` |
| Docker CLI in the controller | 27.5.1 | `jenkins/Dockerfile` |
| local registry | `registry:2.8` | `scripts/pipeline-proof.sh` |

The image tag the pipeline writes into `gitops/dev/deployment.yaml` is the short
commit SHA, so the cluster ends up running the commit that was built, and the
pipeline compares the two before it calls the build green.
