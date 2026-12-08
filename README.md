# Kubernetes + ArgoCD Portfolio Project

A small, hands-on project demonstrating Terraform, Kubernetes, GitOps via ArgoCD,
and a security-first CI pipeline — built end to end, AI assisted.

## What it does

A Flask application (AI-assisted), deployed to a local Kubernetes cluster, that queries the
cluster's own API (using RBAC-scoped permissions) and displays live pod and node
status on a simple dashboard. The entire deployment is managed via ArgoCD using
GitOps — changes flow through git, not manual `kubectl apply`.

## Architecture

```
Pull request ──► GitHub Actions: commit lint, image build, Trivy scan
                                   │ (merge to main)
                                   ▼
                 GitHub Actions: build, scan again, push to ghcr.io (tag = commit SHA)
                                   │ (PR bumps the image tag in k8s/)
                                   ▼
Terraform ──► kind cluster (local Kubernetes in Docker)
                    │
                    ├── ArgoCD (watches this repo's k8s/ folder)
                    │       │
                    │       ▼
                    └── dashboard-app namespace  (Pod Security: restricted)
                            ├── ServiceAccount (read-only RBAC: list nodes
                            │     cluster-wide, list pods in 2 namespaces)
                            ├── Deployment (non-root, read-only root filesystem,
                            │     all capabilities dropped, requests/limits set)
                            ├── Service (exposes the app internally)
                            └── NetworkPolicies (default deny; allow only
                                  labelled clients in, DNS + API out)
```

**Architecture:**
- **Terraform** provisions the cluster itself — infrastructure as code, not a
  manually-run `kind create cluster` command, highly customizable.
- **RBAC is read-only and scoped to exactly the API calls the app makes**
  (`list` only, no `get`):
  - **Nodes** are cluster-scoped (not namespaced), so listing them needs a
    `ClusterRole` + `ClusterRoleBinding`.
  - **Pods** are only listed in the namespaces the dashboard shows
    (`dashboard-app` and `argocd`). One reusable `ClusterRole` defines
    "list pods", and a `RoleBinding` grants it in each of those namespaces only.
  - Verified with `kubectl auth can-i` as the app's ServiceAccount:

| Check | Result |
|---|---|
| list nodes | yes |
| list pods in `argocd` | yes |
| list pods in `kube-system` | **no** |
| get pods (unused verb) | **no** |

- **ArgoCD manages the application via GitOps**: git is the source of truth for
  what should be running. `syncPolicy.automated.selfHeal: true` means manual
  changes made directly to the cluster are automatically reverted —
  this was tested live by manually scaling the deployment to 3 replicas and
  watching ArgoCD revert it back to the 1 replica defined in git.
- **Images are built by the pipeline and tagged with the commit SHA**
  (`ghcr.io/joaoe3/dashboard-app:<sha>`, never `latest`), so every running image
  traces back to an exact commit, and deploying a new version is a real,
  trackable git change that ArgoCD picks up and rolls out automatically.

## Security

### CI/CD pipeline
**On every pull request:**
- **Commit lint** enforces Conventional Commit PR titles.
- **Image build** proves the image builds on every change to `app/`.
- **Trivy image scan** fails the PR on any HIGH or CRITICAL vulnerability that
  has a fix available.
- **The scanner itself is pinned by commit SHA**, not by tag. In March 2026 the
  Trivy GitHub Action's version tags were hijacked in a supply-chain attack
  (GHSA-69fq-xp46-6x23); a tag can be moved, a commit SHA cannot.
- **Least-privilege CI token**: the workflow runs with `permissions: contents: read`.
- **Exceptions are documented, not silenced**: `.trivyignore` holds a single,
  justified, expiring exception (a setuptools CVE that only matches pip's
  vendored `pkg_resources`, not the vulnerable code path).

**On merge to `main`** (`publish-image.yml`):
- Builds the image, **scans it again**, and only then pushes it to **GitHub
  Container Registry**, so a vulnerable image never reaches the registry.
- Authenticates with the short-lived, per-run `GITHUB_TOKEN`
  (`permissions: packages: write` only), using `docker login --password-stdin`:
  no stored credentials and no third-party login action.
- A PR then bumps the image tag in `k8s/deployment.yaml`; ArgoCD syncs it and
  Kubernetes performs a rolling update, pulling the image from GHCR.

### Dependencies
- `app/requirements.in` lists only the direct dependencies (`flask`,
  `kubernetes`); `pip-compile` generates the fully pinned `requirements.txt`,
  with a `# via` note explaining why each package is there.
- The image patches OS packages and pip's bundled libraries at build time.

### Workload hardening
- The image runs as an **unprivileged user** (`USER 10001`).
- The pod runs with `runAsNonRoot`, `allowPrivilegeEscalation: false`, a
  **read-only root filesystem** (with an `emptyDir` for `/tmp`), **all Linux
  capabilities dropped**, and the `RuntimeDefault` seccomp profile.
- The namespace **enforces the Pod Security Standard `restricted`**, so the
  cluster itself rejects workloads that don't meet it:

```
$ kubectl run evil --image=nginx -n dashboard-app --privileged
Error from server (Forbidden): pods "evil" is forbidden: violates PodSecurity "restricted:latest":
privileged (container "evil" must not set securityContext.privileged=true),
allowPrivilegeEscalation != false (...), unrestricted capabilities (...),
runAsNonRoot != true (...), seccompProfile (...)
```

### Network isolation
- The namespace starts from **default deny** for both ingress and egress.
- **Ingress:** only pods labelled `access: dashboard` (from any namespace) may
  reach the app, and only on its port (5000).
- **Egress:** the app may only reach **DNS** (CoreDNS, port 53 UDP/TCP) and the
  **Kubernetes API** (443/6443). Forgetting DNS is the classic mistake when
  locking down egress.
- **Verified, not assumed** (a NetworkPolicy is silently ignored if the CNI
  doesn't enforce it):

| Test | Result |
|---|---|
| Pod **without** the label calls the dashboard | `000` (blocked) |
| Pod **with** `access=dashboard` calls the dashboard | `200` |
| Dashboard still lists pods and nodes | works (DNS + API egress allowed) |

  The first run still returned `200`: kindnet couldn't reach the API server
  after a slow cluster start, so it had never loaded the policies. Reading its
  logs found the cause; restarting it made enforcement take effect.

### Secrets hygiene
- The generated kubeconfig is git-ignored (it was once committed by mistake
  and has since been untracked).

## Components

```
terraform/cluster/     # Terraform config provisioning the local kind cluster
app/                    # Flask application, Dockerfile, requirements.in / .txt
k8s/                    # Kubernetes manifests: namespace (Pod Security labels),
                        #   ServiceAccount, RBAC (rbac.yaml),
                        #   Deployment, Service, NetworkPolicies
argocd/                 # ArgoCD Application manifest
scripts/                # Health-check script, fix-after-boot.sh recovery script
.github/workflows/      # CI: commit lint, PR build + Trivy scan, publish to GHCR
.trivyignore            # Documented, expiring scanner exceptions
```

## Requirements

- Docker
- Terraform
- kubectl
- kind

## Running it locally

```bash
# 1. Provision the cluster
cd terraform/cluster
terraform init
terraform apply

# 2. The app image is built and published by CI to ghcr.io (public),
#    so the cluster pulls it directly; nothing to build locally.

# 3. Install ArgoCD
cd ../..
kubectl create namespace argocd
kubectl create -n argocd -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml

# 4. Point ArgoCD at this repo
kubectl apply -f argocd/application.yaml

# ArgoCD will now provision the namespace, RBAC, Deployment and Service
# automatically from the k8s/ folder — no manual kubectl apply needed for the app itself.

# 5. Access the dashboard
kubectl port-forward -n dashboard-app svc/dashboard-app-service 8080:80
# visit http://localhost:8080

# 6. Verify health
python3 scripts/healthcheck.py
```

**After a restart of your machine:** if Argo CD shows `Unknown` or NetworkPolicies
stop being enforced, the cluster's network was still settling while components
started. `./scripts/fix-after-boot.sh` restarts the affected components in order.

**Updating dependencies:** edit `app/requirements.in`, then run
`pip-compile --strip-extras -o app/requirements.txt app/requirements.in`
(add `--upgrade` to bump everything).

## What I'd add with more time

- Open the image-tag bump PR automatically after each publish
- Image signing (cosign) and admission control (Kyverno) so only signed images run
- Prometheus and Grafana for metrics
- TLS/ingress instead of port-forwarding for access

## What this demonstrates

- Infrastructure as code (Terraform) provisioning real infrastructure, not just
  application config
- Kubernetes fundamentals: namespaces, RBAC least-privilege, resource
  requests/limits, Services/label selectors
- Kubernetes security in practice: non-root workloads, `securityContext`
  hardening, Pod Security Standards enforced by the cluster, and default-deny
  NetworkPolicies verified with real traffic tests
- Shift-left security: vulnerability scanning as a merge gate, supply-chain
  awareness (SHA-pinned actions), and documented exceptions instead of ignored findings
- End-to-end delivery: PR checks → scanned image published to a registry →
  GitOps deployment with a zero-downtime rolling update
- GitOps in practice via ArgoCD, including verified drift detection and
  self-healing, not just installation
- Image versioning and reproducibility, and why `latest` tags are a real
  operational problem, learned by hitting the actual issue mid-build
- A working, genuinely useful supporting script with proper error handling