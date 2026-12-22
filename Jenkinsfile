// The pipeline. Jenkins runs this; the GitHub Actions job only starts the
// controller, triggers the build and then asserts what came out of it.
pipeline {
    agent any

    options {
        timestamps()
        timeout(time: 40, unit: 'MINUTES')
        buildDiscarder(logRotator(numToKeepStr: '10'))
        skipDefaultCheckout(true)
    }

    environment {
        REGISTRY = 'localhost:5001'
        IMAGE_NAME = 'shortlink'
        GITOPS_BRANCH = 'gitops/dev'
        APP_NAMESPACE = 'devsecops'
        REPO_SLUG = 'AhmedBahaa244/devsecops-pipeline'
    }

    stages {
        stage('Checkout') {
            steps {
                checkout([$class: 'GitSCM',
                          branches: [[name: "*/${params.BRANCH}"]],
                          userRemoteConfigs: [[url: env.APP_REPO_URL]]])
            }
        }

        stage('Test') {
            steps {
                sh '''
                    set -eu
                    python3 -m venv .venv
                    . .venv/bin/activate
                    pip install --quiet -r app/requirements-dev.txt
                    cd app
                    mkdir -p reports
                    python -m pytest \
                        --cov=src \
                        --cov-report=xml:coverage.xml \
                        --cov-report=term-missing \
                        --cov-fail-under=90 \
                        --junitxml=reports/junit.xml
                '''
            }
            post {
                always {
                    junit allowEmptyResults: true, testResults: 'app/reports/junit.xml'
                }
            }
        }

        stage('SonarQube analysis') {
            steps {
                withSonarQubeEnv('sonarqube') {
                    sh 'sonar-scanner -Dsonar.host.url="$SONAR_HOST_URL" -Dsonar.token="$SONAR_AUTH_TOKEN" -Dsonar.projectVersion="$BUILD_NUMBER"'
                }
            }
        }

        stage('Quality gate') {
            steps {
                script {
                    try {
                        timeout(time: 5, unit: 'MINUTES') {
                            waitForQualityGate abortPipeline: true
                        }
                    } catch (err) {
                        echo 'GATE-REJECTED: the SonarQube quality gate said no'
                        throw err
                    }
                }
            }
        }

        stage('Build image') {
            steps {
                script {
                    env.TAG = sh(script: 'git rev-parse --short=7 HEAD', returnStdout: true).trim()
                }
                sh '''
                    set -eu
                    echo "tagging this image $TAG"
                    docker build -t "$REGISTRY/$IMAGE_NAME:$TAG" app/
                    docker image inspect --format '{{.Id}} {{.Size}} bytes' "$REGISTRY/$IMAGE_NAME:$TAG"
                '''
            }
        }

        stage('Trivy scan') {
            steps {
                sh '''
                    set -eu
                    target="${SCAN_IMAGE:-$REGISTRY/$IMAGE_NAME:$TAG}"
                    echo "scanning $target"
                    trivy image --severity HIGH,CRITICAL --ignore-unfixed --scanners vuln "$target" || true
                    if ! trivy image --severity HIGH,CRITICAL --ignore-unfixed --scanners vuln \
                        --exit-code 1 --quiet "$target"; then
                        echo 'SCAN-REJECTED: trivy found a fixable HIGH or CRITICAL in the image'
                        exit 1
                    fi
                '''
            }
        }

        stage('Push image') {
            steps {
                sh '''
                    set -eu
                    docker push "$REGISTRY/$IMAGE_NAME:$TAG"
                '''
            }
        }

        stage('Update the GitOps manifest') {
            steps {
                withCredentials([usernamePassword(credentialsId: 'github-token',
                                                 usernameVariable: 'GIT_USER',
                                                 passwordVariable: 'GIT_PASS')]) {
                    sh '''
                        set -eu
                        rm -rf gitops-repo
                        git clone --quiet --branch "$GITOPS_BRANCH" "https://github.com/$REPO_SLUG.git" gitops-repo
                        cd gitops-repo
                        sed -i "s|image: .*shortlink:.*|image: $REGISTRY/$IMAGE_NAME:$TAG|" gitops/dev/deployment.yaml
                        git diff --stat
                        git config user.name "jenkins"
                        git config user.email "jenkins@example.invalid"
                        git add gitops/dev/deployment.yaml
                        git commit -m "deploy shortlink $TAG, built by build $BUILD_NUMBER"
                        printf '#!/bin/sh\necho "%s"\n' "$GIT_PASS" > /tmp/askpass
                        chmod 700 /tmp/askpass
                        GIT_ASKPASS=/tmp/askpass git push --quiet origin "$GITOPS_BRANCH"
                        git --no-pager log --oneline -1
                    '''
                }
            }
        }

        stage('Wait for ArgoCD') {
            steps {
                sh '''
                    set -eu
                    for _ in $(seq 1 60); do
                        sync=$(kubectl -n argocd get application shortlink -o jsonpath='{.status.sync.status}')
                        health=$(kubectl -n argocd get application shortlink -o jsonpath='{.status.health.status}')
                        echo "argocd: sync=$sync health=$health"
                        if [ "$sync" = "Synced" ] && [ "$health" = "Healthy" ]; then
                            break
                        fi
                        sleep 5
                    done
                    kubectl -n argocd get application shortlink -o jsonpath='{.status.sync.status}/{.status.health.status}'
                    echo
                    kubectl -n "$APP_NAMESPACE" rollout status deployment/shortlink --timeout=180s
                    running=$(kubectl -n "$APP_NAMESPACE" get deployment shortlink \
                        -o jsonpath='{.spec.template.spec.containers[0].image}')
                    echo "running image: $running"
                    test "$running" = "$REGISTRY/$IMAGE_NAME:$TAG"
                '''
            }
        }

        stage('Smoke test') {
            steps {
                sh '''
                    set -eu
                    kubectl -n "$APP_NAMESPACE" exec deployment/shortlink -- \
                        python3 -c "import urllib.request;print(urllib.request.urlopen('http://127.0.0.1:8080/healthz').read().decode())"
                    kubectl -n "$APP_NAMESPACE" exec deployment/shortlink -- \
                        python3 -c "import json,urllib.request;r=urllib.request.Request('http://127.0.0.1:8080/shorten',data=json.dumps({'url':'https://example.com/from-the-cluster'}).encode(),headers={'content-type':'application/json'});print(urllib.request.urlopen(r).read().decode())"
                '''
            }
        }
    }

    post {
        always {
            archiveArtifacts artifacts: 'app/coverage.xml, app/reports/junit.xml',
                             allowEmptyArchive: true
        }
    }
}
