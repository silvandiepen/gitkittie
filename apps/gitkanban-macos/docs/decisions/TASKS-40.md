---
id: TASKS-40
title: Use GitPont as the sole git-host gateway for native Tasks
date: 2026-11-29
status: accepted
---

# TASKS-40. Use GitPont as the sole git-host gateway for native Tasks

**Context.** GITKITTIE-034 establishes GitPont as the provider boundary. The native Tasks file, repository, issue, account and webhook paths already called GitPont. Card browser links still built a GitHub URL in the app model. The shared GitKittieKit package also contained the macOS GitHub sign-in and repository picker transports and an unused sync client.

**Decision.** Get card links through the active provider-backed source, including its repository, branch and path. Delegate the shared sign-in and repository picker calls to GitPont and remove the unused sync client. Use GitPont's master branch, shared by the consuming manifests. Keep the Tasks GitPont transports in place until PR #119's shared `ProviderHTTPClient` reaches main. CI checks production Swift source for provider API hosts, routes and headers. The Bud pull request service is a bounded legacy exception pending its review API migration.

**Rationale.** GitPont owns URL encoding, endpoint selection and provider response handling. The card link follows the same source as the card, which also enables links for GitLab boards. The checked legacy exception lets CI reject new direct calls while Bud still depends on its review workflows.

**Status.** Accepted. This audit covers the native Tasks apps and the shared Swift packages. The web and relay services are outside this job's scope.
