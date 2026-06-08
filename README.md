# Prometheus Observability Stack on AWS

![Terraform](https://img.shields.io/badge/IaC-Terraform-7B42BC?logo=terraform&logoColor=white)
![AWS EKS](https://img.shields.io/badge/Cloud-AWS%20EKS-FF9900?logo=amazonaws&logoColor=white)
![Helm](https://img.shields.io/badge/Package-Helm-0F1689?logo=helm&logoColor=white)
![Prometheus](https://img.shields.io/badge/Metrics-Prometheus-E6522C?logo=prometheus&logoColor=white)
![Grafana](https://img.shields.io/badge/Dashboards-Grafana-F46800?logo=grafana&logoColor=white)
![Kubernetes](https://img.shields.io/badge/Orchestration-Kubernetes-326CE5?logo=kubernetes&logoColor=white)

A production-grade observability stack deployed on AWS EKS, provisioned with Terraform and bootstrapped with Helm. Monitors a sample application with real-time Prometheus metrics, custom Grafana dashboards, and alerting rules that fire on error rate and availability thresholds.

---

## Architecture

```
┌─────────────────────────────────────────────────────────────────┐
│                    AWS ap-southeast-2                           │
│                                                                 │
│  ┌──────────────────────────────────────────────────────────┐   │
│  │  VPC  10.0.0.0/16                                        │   │
│  │                                                          │   │
│  │  ┌─────────────────────────────────────────────────┐     │   │
│  │  │  EKS Cluster  (Kubernetes 1.32)                 │     │   │
│  │  │                                                 │     │   │
│  │  │  ┌─────────────────┐   ┌─────────────────────┐  │     │   │
│  │  │  │ monitoring ns   │   │ default ns          │  │     │   │
│  │  │  │                 │   │                     │  │     │   │
│  │  │  │ Prometheus      │◄──│ sample-app          │  │     │   │
│  │  │  │ Grafana         │   │ ServiceMonitor      │  │     │   │
│  │  │  │ Alertmanager    │   │ PrometheusRule      │  │     │   │
│  │  │  │ node-exporter   │   └─────────────────────┘  │     │   │
│  │  │  │ kube-state-     │                            │     │   │
│  │  │  │   metrics       │                            │     │   │
│  │  │  └─────────────────┘                            │     │   │
│  │  │                                                 │     │   │
│  │  │  Node group: 2× t3.small (private subnets)      │     │   │
│  │  └─────────────────────────────────────────────────┘     │   │
│  └──────────────────────────────────────────────────────────┘   │
└─────────────────────────────────────────────────────────────────┘
        ↑
  Terraform provisions VPC + EKS
  Helm installs kube-prometheus-stack
  kubectl applies sample app + ServiceMonitor + PrometheusRules
```

---

## Tech Stack

| Layer | Technology | Purpose |
|---|---|---|
| Cloud | AWS EKS, VPC, EC2 | Managed Kubernetes cluster |
| IaC | Terraform + AWS modules | Reproducible infrastructure |
| Package manager | Helm | Install observability stack |
| Metrics | Prometheus | Scrape and store time-series data |
| Dashboards | Grafana | Visualise metrics |
| Alerting | Alertmanager | Route alerts from Prometheus rules |
| Node metrics | node-exporter | CPU, memory, disk per node |
| K8s metrics | kube-state-metrics | Deployment, pod, replica state |

---

## Project Structure

```
prometheus-aws/
├── terraform/
│   ├── versions.tf           # pinned provider versions
│   ├── variables.tf          # region, cluster name, instance type
│   ├── main.tf               # VPC module + EKS module
│   └── outputs.tf            # cluster name, endpoint, kubectl command
├── helm/
│   └── values/
│       ├── prometheus.yaml   # custom Helm values (resources, NodePort, retention)
│       └── sample-app-dashboard.json  # exportable Grafana dashboard
├── k8s/
│   ├── sample-app.yaml       # Deployment + Service
│   ├── servicemonitor.yaml   # tells Prometheus to scrape sample-app
│   └── alert-rules.yaml      # PrometheusRule: error rate, latency, availability
├── screenshots/              # Grafana dashboards, alert states
└── .github/workflows/
    └── ci.yml
```

---

## Infrastructure — Terraform

The Terraform config uses two official AWS modules to avoid reinventing standard infrastructure patterns:

```hcl
module "vpc" {
  source = "terraform-aws-modules/vpc/aws"
  # Creates: VPC, public/private subnets across 2 AZs,
  # NAT gateway, route tables, required EKS subnet tags
}

module "eks" {
  source = "terraform-aws-modules/eks/aws"
  # Creates: EKS control plane, managed node group,
  # IAM roles, security groups, access entries
  enable_cluster_creator_admin_permissions = true
}
```

**Why private subnets for worker nodes?** Nodes in private subnets aren't directly reachable from the internet. They reach outbound (to pull images) via the NAT gateway but have no inbound exposure. This is standard security practice for production EKS.

**Why `enable_cluster_creator_admin_permissions`?** EKS module v20+ introduced the Access Entry API, replacing the old `aws-auth` ConfigMap. Without this flag, even the IAM identity that created the cluster can't access it — the flag explicitly grants the Terraform caller cluster-admin access.

### Provision the cluster

```bash
cd terraform
terraform init
terraform plan    # review before spending money
terraform apply   # ~20 mins

# Configure kubectl
aws eks update-kubeconfig --region ap-southeast-2 --name prometheus-cluster

# Verify nodes
kubectl get nodes
```

**Cost:** ~$0.10/hr (control plane) + ~$0.08/hr (2× t3.small) = ~$0.18/hr total. Always destroy same session.

---

## Observability Stack — Helm

```bash
# Add chart repository
helm repo add prometheus-community \
  https://prometheus-community.github.io/helm-charts
helm repo update

# Create namespace
kubectl create namespace monitoring

# Install — one command deploys 30+ Kubernetes resources
helm install monitoring \
  prometheus-community/kube-prometheus-stack \
  --namespace monitoring \
  --values helm/values/prometheus.yaml \
  --wait
```

**What `helm install` creates:**

```bash
helm get manifest monitoring -n monitoring | grep "^kind:" | sort | uniq -c
# Deployment, DaemonSet, StatefulSet, Service, ServiceAccount,
# ClusterRole, ClusterRoleBinding, ConfigMap, Secret, CRDs...
```

Key custom values in `helm/values/prometheus.yaml`:
- Resource requests tuned for t3.small nodes (prevents OOMKill)
- Grafana exposed via NodePort :32000
- `serviceMonitorSelectorNilUsesHelmValues: false` — allows Prometheus to discover ServiceMonitors across all namespaces

---

## Sample App + Metrics Pipeline

### How Prometheus discovers the app

```
sample-app pods          expose GET /metrics (Prometheus format)
      │
sample-app Service       ClusterIP, port 8080, label: app=sample-app
      │
ServiceMonitor           matchLabels: app=sample-app
      │                  scrape interval: 15s
      ▼
Prometheus operator      watches for ServiceMonitor CRDs,
                         auto-updates Prometheus scrape config
      │
      ▼
Prometheus               pulls metrics every 15s, stores time-series
```

The ServiceMonitor CRD is the key pattern — no manual Prometheus config file editing. The operator reconciles scrape configuration automatically when a ServiceMonitor is applied.

```bash
kubectl apply -f k8s/sample-app.yaml
kubectl apply -f k8s/servicemonitor.yaml

# Verify Prometheus discovered the target
# Prometheus UI → Status → Targets → sample-app should show UP
```

---

## Alert Rules

Three alerting rules defined as a `PrometheusRule` CRD:

| Alert | Expression | Threshold | Severity |
|---|---|---|---|
| HighErrorRate | `rate(5xx) / rate(total)` | > 1% for 5m | critical |
| HighLatency | `histogram_quantile(0.99, ...)` | > 500ms for 5m | warning |
| SampleAppPodDown | `replicas_available == 0` | immediately for 1m | critical |

```bash
kubectl apply -f k8s/alert-rules.yaml

# Trigger SampleAppPodDown alert
kubectl scale deployment sample-app --replicas=0
# Prometheus UI → Alerts: inactive → pending → firing (after 1 min)

# Restore
kubectl scale deployment sample-app --replicas=2
```

**Alert state machine:**
- `inactive` — condition is false, no problem
- `pending` — condition is true but hasn't lasted the `for:` duration yet
- `firing` — condition sustained, alert sent to Alertmanager

The `for:` duration prevents flapping — a pod restarting briefly doesn't page your on-call engineer at 3am.

---

## Grafana Dashboards

Access Grafana:
```bash
kubectl port-forward service/monitoring-grafana 3000:80 -n monitoring
# http://localhost:3000 — admin / devops-portfolio-2026
```

**Pre-built dashboards** (from kube-prometheus-stack):
- Kubernetes / Nodes — CPU, memory, disk per node
- Kubernetes / Pods — resource usage per pod
- Kubernetes / Compute Resources / Cluster — cluster-wide overview

**Custom dashboard** (sample-app-dashboard.json):

| Panel | PromQL | What it shows |
|---|---|---|
| Request Rate | `sum(rate(http_requests_total[5m]))` | Throughput (req/sec) |
| Error Rate | `rate(5xx) / rate(total) * 100` | % of failing requests |
| p99 Latency | `histogram_quantile(0.99, ...)` | Worst-case response time |
| Available Replicas | `kube_deployment_status_replicas_available` | Availability at a glance |

Import the dashboard: Dashboards → Import → Upload `helm/values/sample-app-dashboard.json`

---

## Key Debugging Encountered

**EKS 401 Unauthorized after `update-kubeconfig`**
EKS module v20+ doesn't automatically grant the cluster creator access. Fixed by adding `enable_cluster_creator_admin_permissions = true` to the EKS module, and manually via `aws eks create-access-entry` + `associate-access-policy` for the immediate fix. Root cause: EKS now uses the Access Entry API instead of `aws-auth` ConfigMap — IAM verifies identity, access entries control what that identity can do in the cluster.

**Pods stuck in Pending (Insufficient memory)**
t3.small nodes have 2GB RAM. Default kube-prometheus-stack resource requests exceed available memory after system pods. Fixed by explicitly setting lower resource requests in `helm/values/prometheus.yaml`. Key learning: always right-size resource requests to actual workload — picking a bigger instance is not the right first instinct.

**Alert stuck in inactive after scaling to 0**
Original rule used `replicas_available < spec_replicas`. When scaled to 0, both metrics become 0 — so `0 < 0` is false and the alert never fires. Fixed by changing the expression to `replicas_available == 0`. Key learning: verify alert expressions by querying the metrics directly in Prometheus before assuming the rule is correct.

**Node version AMI not supported**
EKS 1.29 AMIs are being retired by AWS. Fixed by bumping `cluster_version` to `1.32`. Key learning: always use a currently supported Kubernetes version — EKS standard support is 14 months post-release.

---

## Key Concepts Demonstrated

**Terraform modules** — using `terraform-aws-modules/vpc` and `terraform-aws-modules/eks` instead of raw resources. Modules encode best practices (subnet tagging for EKS, IAM role structure) that would take hundreds of lines to replicate manually.

**Helm chart vs values separation** — the chart defines structure, your `values.yaml` defines config. You never modify the chart itself — upgrades (`helm upgrade`) apply cleanly because your customisations live separately.

**Operator pattern** — the Prometheus operator watches for ServiceMonitor and PrometheusRule CRDs and automatically reconciles Prometheus configuration. No manual config file editing or pod restarts required.

**CRDs as extension points** — ServiceMonitor, PrometheusRule, Alertmanager are not built-in Kubernetes types. They're custom resources installed by the Helm chart that extend the Kubernetes API for observability use cases.

**Alert state machine** — inactive → pending → firing. The `for:` duration is not a delay before alerting — it's a flap prevention mechanism that requires the condition to be continuously true before paging anyone.

**IAM + EKS auth separation** — two distinct layers: IAM verifies who you are, EKS access entries control what you can do in the cluster. Valid AWS credentials don't automatically grant cluster access.

---

## Teardown

```bash
# Remove Helm release first
helm uninstall monitoring -n monitoring

# Destroy all AWS infrastructure
cd terraform
terraform destroy
# Always run this — EKS costs ~$0.18/hr even when idle
```