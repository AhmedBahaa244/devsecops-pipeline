# devsecops-pipeline

An end-to-end DevSecOps pipeline for one small service: Jenkins runs the
pipeline, SonarQube holds a quality gate that can fail it, Trivy scans the image
and can fail it again, and ArgoCD deploys what passed to a real Kubernetes
cluster.

I am building this because my CV lists Jenkins, SonarQube and Trivy and I have
only touched them in a lab. Here they run for real, and every claim in this
README is asserted by CI that fails when the behaviour does not happen.

Status: phase 1 of 5. The service, its tests, the image, the lint jobs and the
image scan are in and green. Jenkins, SonarQube, ArgoCD and the negative proofs
come next, and the README will describe them once they exist rather than before.

## What is in it

```
app/
  src/shortlink/         the service: a URL shortener, Flask, no database
  tests/                 pytest, coverage enforced by CI
  Dockerfile             python:3.12-slim, runs as uid 10001, gunicorn
.github/workflows/ci.yml lint, tests and image, Trivy scan
.yamllint.yaml           the YAML lint rules
```

The service keeps links in memory. It is small on purpose: the subject of this
repository is the pipeline, and the app exists to give the pipeline something
real to test, scan and deploy.

## Running it

```bash
python3 -m venv .venv && . .venv/bin/activate
pip install -r app/requirements-dev.txt
cd app && pytest --cov=src --cov-report=term-missing

docker build -t shortlink:dev app/
docker run -p 8080:8080 shortlink:dev
curl -X POST localhost:8080/shorten -H 'content-type: application/json' \
  -d '{"url":"https://example.com/a-long-path?q=1"}'
```

## What the CI proves

**Lint** lints the YAML, lints the Dockerfile with hadolint, shellchecks the
scripts, and compiles the Python.

**Tests and the image** runs pytest with a coverage floor of 90%, builds the
image, starts it, and then talks to it over HTTP: the health endpoint answers, a
URL is shortened, following the code returns a 302 to the original address, and
the hit is counted. A separate step asserts the container does not run as root.

**Image scan** runs Trivy over the image twice: once printing the full table to
the log, then again as a gate that fails the build on any fixable HIGH or
CRITICAL vulnerability. Vulnerabilities with no published fix do not fail the
build, and that is the only thing the gate ignores.

## What it does not do

- Nothing runs on a managed cluster.
- The scan covers the image's operating system packages and the Python packages
  in it. It does not scan the source tree for secrets or misconfiguration yet.
- There is no SonarQube gate yet, no Jenkins job yet, and nothing is deployed
  yet. Those are the next phases and this section will say what they do not do
  when they are in.
