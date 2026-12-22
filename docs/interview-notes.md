# Interview notes

The questions this project invites, answered the way I would answer them out loud.

**Why Jenkins when GitHub Actions already runs this repository?**
Actions is the machine that starts things here: it boots the controller, triggers the build, and asserts the outcome. Jenkins is the thing under test, because Jenkins is what the jobs I am applying for run. Having both is honest: the pipeline is a Jenkinsfile, and the repository's CI proves that Jenkinsfile works.

**The controller is thrown away after every run. What does that change?**
Everything that would normally live in the controller's memory has to live in git instead: the job definition, the credentials wiring, the pipeline itself. That is configuration as code, and it is also why the run is reproducible. The cost is that there is no build history across runs and no persistent agents, which I list as a limit rather than pretend about.

**Why bake the plugins into the image instead of installing them at start?**
An update center outage or a plugin version change would fail a build for reasons that have nothing to do with the code. Baking them pins the versions, so a green build means the code is good, not that the internet was up.

**Why a custom quality gate instead of "Sonar way"?**
"Sonar way" is a reasonable default, but for this project I wanted the gate to be a short list of numbers I can explain: new code coverage at least 80%, duplicated lines on new code at most 3%, zero blocker issues, zero critical issues. If someone asks why a build failed, the answer is one of four numbers.

**Why "new code" and not the whole project?**
The gate should judge the change in front of it, not the project's entire history. On a real codebase, gating on overall coverage means a team that inherits 20% coverage can never merge anything. That is why the pipeline sets the project version on every build: it makes "new code" mean "what this build changed".

**How does the pipeline actually wait for the gate?**
`waitForQualityGate abortPipeline: true`. Without it the pipeline carries on and the gate is decoration. The Jenkins plugin learns the result from a SonarQube webhook back to the controller, and polls the compute engine task while it waits.

**Why does the pipeline run Trivy twice?**
Once to print the whole table into the log, so a human can see what is in the image, and once with `--exit-code 1`, which is the gate. The report is for the eye, the gate is for the decision.

**Why `--ignore-unfixed`?**
A vulnerability with no published fix is not a decision I can make; there is nothing to upgrade to. The gate fails on what has a fix, and the README says that in those words so nobody reads "the scan passed" as "there are no vulnerabilities".

**What is the difference between SAST, SCA and image scanning?**
SAST reads my code for patterns that are wrong regardless of dependencies. SCA reads the dependency list for known-vulnerable versions. Image scanning reads the layers that will actually run, which includes the OS packages and the installed Python packages. Trivy here is the third one, SonarQube is closest to the first.

**Why does Jenkins write to git instead of running `kubectl apply`?**
Because then the cluster matches a branch, and the deploy history is the repository history. Rolling back is reverting a commit, not remembering what was running at 3am. It also means the thing that built the image is not the thing that has cluster admin.

**Why is the image tag the build number?**
So the running image maps to one build. `latest` makes rollbacks and audits guesswork, and the kubelet may not even pull a new image when the tag has not changed.

**How do you know ArgoCD deployed it and not something else?**
Two checks. The Deployment carries the `argocd.argoproj.io/tracking-id` annotation, which ArgoCD adds and `kubectl apply` does not. And the pipeline compares the image running in the cluster with the exact image reference it built and pushed. If they differ, the build is red.

**How do you know the gates actually work?**
Because the CI fails them on purpose. One build runs against a branch with a module that has no tests: overall coverage stays above the pytest floor, so the build reaches the quality gate and gets rejected there. Another build scans a known-old image and must be rejected by Trivy. The proof asserts both failures happened at the right stage, so a gate that quietly stops working turns the build red.

**What would you add before calling this production-ready?**
A persistent controller with agents and TLS, a SonarQube with history and branches, an image registry with signing and an admission controller that refuses unsigned images, secret scanning in the pipeline, and separate environments with an approval before production. The README lists these as limits, and none of them is pretended to exist.

**What is the weakest part of this setup?**
The ephemeral SonarQube. It has no history, so "new code" only works because every build sets a new version. On a real team the server persists and the gate is configured once, centrally, which is also what makes it trustworthy.
