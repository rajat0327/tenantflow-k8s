# TenantFlow — Production Kubernetes on Apple Silicon

A fully automated multi-tenant Kubernetes platform provisioned from zero using
Ansible and Jenkins CI/CD, running on local Multipass VMs (Apple M2).

## Architecture

```
GitHub push → Jenkins webhook → Multistage pipeline → Multipass VMs → k8s cluster
                                      ↓
                               Slack notifications
```

```
Cluster layout:

  Ingress Controller
       │
  ┌────┴────────────────────────┐
  │  namespace: tenant-a        │  namespace: tenant-b  │
  │  - API pods (2 replicas)    │  - API pods            │
  │  - Worker pods              │  - Worker pods         │
  │  - PostgreSQL StatefulSet   │  - PostgreSQL          │
  │  NodeAffinity → worker1     │  NodeAffinity → worker2│
  └─────────────────────────────┘────────────────────────┘
              │                              │
       Taint: tenant-a               Taint: tenant-b
           worker1                       worker2
```

## Tech Stack

| Layer | Technology |
|---|---|
| Virtualisation | Multipass (ARM64, Apple Silicon native) |
| Provisioning | Ansible (single `site.yml` with tagged plays) |
| Container runtime | containerd |
| CNI | Flannel |
| CI/CD | Jenkins (Docker) + Blue Ocean |
| Notifications | Slack |
| k8s version | v1.29 |

## Repository Structure

```
rajat0327/tenantflow-k8s/
├── Jenkinsfile          # Multistage pipeline with Slack notifications
├── site.yml             # Consolidated Ansible playbook (7 tagged plays)
├── cluster.sh           # Local cluster manager (start/stop/rebuild/status)
├── inventory.ini        # Ansible inventory (auto-generated on rebuild)
└── ansible.cfg          # Ansible config (host key checking off)
```

## Pipeline Stages

```
Preflight → Destroy → Provision VMs → Inject SSH + Inventory →
Common Prerequisites → Static IP → Master Init → Worker Join →
TLS Certificate Fix → Session 1 Resources → Cluster Verification
```

Each stage maps to a tagged play in `site.yml` — stages can be run
independently via the `RUN_MODE` parameter.

## What This Demonstrates

**Infrastructure as Code**
- Full cluster lifecycle managed by Ansible — idempotent, repeatable
- Inventory auto-generated from VM IPs at provision time
- Static IPs locked via netplan MAC-address matching

**Production Kubernetes Concepts**
- Multi-tenant namespace isolation with ResourceQuota + LimitRange
- NodeAffinity + Taints/Tolerations for deterministic pod placement
- PodSecurity admission (baseline enforce, restricted warn)
- TLS certificate management with kubeadm

**CI/CD**
- Jenkins pipeline triggered by GitHub webhook on push to main
- Blue Ocean stage visualization
- Parameterized builds (full / provision-only / k8s-only / session1-only / destroy)
- Slack notifications on start, success, failure, and abort
- Artifact archiving (inventory.ini, join_command.sh)

**Operational Runbook**
- Graceful drain → cordon → stop on shutdown
- Uncordon → wait for Ready → kubeconfig refresh on startup
- Automatic IP change detection and TLS cert regeneration

## Quick Start

### Local (no Jenkins)

```bash
# Full rebuild from scratch
./cluster.sh rebuild

# Day-to-day
./cluster.sh stop    # end of day
./cluster.sh start   # next morning
./cluster.sh status  # health check
```

### Via Jenkins

1. Start Jenkins: `docker run -d -p 8080:8080 jenkins/jenkins:lts-jdk17`
2. Install plugins: Blue Ocean, AnsiColor, GitHub Integration, Slack Notification
3. Create pipeline pointing to this repo's Jenkinsfile
4. Configure GitHub webhook: `http://localhost:8080/github-webhook/`
5. Push to main → pipeline triggers automatically

### Run individual Ansible stages

```bash
ansible-playbook -i inventory.ini site.yml --tags common
ansible-playbook -i inventory.ini site.yml --tags static-ip
ansible-playbook -i inventory.ini site.yml --tags master
ansible-playbook -i inventory.ini site.yml --tags workers
ansible-playbook -i inventory.ini site.yml --tags tls
ansible-playbook -i inventory.ini site.yml --tags session1
```

## Cluster Credentials

| Node | IP | Role |
|---|---|---|
| master | 192.168.2.2 | control-plane |
| worker1 | 192.168.2.4 | tenant-a workloads |
| worker2 | 192.168.2.3 | tenant-b workloads |

```bash
# SSH into any node
ssh -i ~/.ssh/multipass_k8s ubuntu@192.168.2.2
```

## Known Operational Notes

- Node taints do not persist across VM restarts — `cluster.sh start` reminds you to re-apply
- Flannel requires `kube-flannel` namespace to be labelled `privileged` for PodSecurity
- Jenkins runs on the Mac host — it calls `multipass` and `ansible` directly, no Docker-in-Docker needed

## Roadmap

- [ ] Session 2: RBAC + ServiceAccounts + PodSecurity restricted enforcement
- [ ] Session 3: NetworkPolicy tenant isolation
- [ ] Session 4: StatefulSet PostgreSQL with PVCs
- [ ] Session 5: HPA + PodDisruptionBudgets
- [ ] Session 6: Production chaos incidents
