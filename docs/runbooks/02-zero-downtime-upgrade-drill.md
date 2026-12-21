# Runbook 02 - Zero-Downtime Kubernetes Upgrade Drill

- **Audience:** platform operator / on-call engineer
- **Scope:** `eks-gitops-dev` EKS `1.36` baseline, Cilium `1.20.6`, Karpenter
  `1.15.5`, Argo CD `10.20.12`, and the gateway/observability workloads
- **CKA alignment:** cluster upgrades, version skew, node draining, taints and
  tolerations, PDBs, control-plane and kubelet compatibility
- **Related:** [ADR-002](../adr/ADR-002-cilium-karpenter-and-gitops-platform.md),
  [ADR-003](../adr/ADR-003-gitops-secrets-and-observability.md),
  [Runbook 03](03-pod-troubleshooting-playbook.md)

> **Drill rule:** this runbook is an operator procedure, not CI automation. No
> `terraform apply`, `aws eks update-cluster-version`, or node drain is executed
> by this repository or its GitHub Actions. Rehearse in a disposable lab account
> and record every command/output in the change ticket.

## 1. Upgrade model and version-skew rules

- **Control plane:** EKS upgrades kube-apiserver, etcd, and control-plane
  components in place. Minor upgrades are one minor version at a time
  (`1.36 -> 1.37`); downgrades are not supported. The EKS control plane stays
  available, but Kubernetes API behavior can change between minors.
- **kubelet / nodes:** kubelet may be up to **3 minor versions older** than the
  API server, never newer. Replace nodes soon after the control plane upgrade.
- **kubectl:** keep within one minor version of the API server.
- **Add-ons:** Cilium, Karpenter, AWS Load Balancer Controller, metrics-server,
  ESO, and Argo CD each publish supported Kubernetes-version matrices. **Check
  the Cilium `1.20.6` compatibility matrix and Karpenter `1.15.5` release notes
  before changing the EKS minor version**; if the pinned chart does not yet list
  `1.37`, upgrade Cilium/Karpenter in a separate reviewed PR first or defer
  `1.37`. The pinned `1.36` baseline is the approved target for this repo.
- **Controlled components (EKS-managed):** the EKS control-plane components
  (`kube-apiserver`, `etcd`, `kube-scheduler`, `kube-controller-manager`) are
  not scrapeable directly; `kubeEtcd`, `kubeControllerManager`,
  `kubeScheduler`, and `kubeProxy` ServiceMonitors are intentionally disabled
  in `platform/observability/kube-prometheus-stack/values.yaml`.

## 2. Pre-flight checklist

Complete before scheduling the upgrade window:

1. **Record the deployed baseline.**
   ```bash
   git -C eks-gitops-platform-blueprint log -1 --oneline
   aws eks describe-cluster --name eks-gitops-dev \
     --query 'cluster.{version:version,status:status,platformVersion:platformVersion,upgradePolicy:upgradePolicy}'
   ```
2. **Check upstream compatibility** for the target minor: Cilium chart/version,
   Karpenter, LBC, ESO, metrics-server, Argo CD, and `kube-prometheus-stack`;
   update pinned versions in a reviewed PR if needed.
3. **Read the Kubernetes changelog and deprecation guide** for the target minor;
   check API removals with:
   ```bash
   kubectl api-resources --verbs=list -o name | sort > /tmp/api-resources-before.txt
   kubectl get --raw /metrics | grep apiserver_requested_deprecated_apis || true
   ```
4. **Verify cluster health.**
   ```bash
   kubectl get nodes -o wide
   kubectl get pods -A -o wide | grep -Ev 'Running|Completed' || true
   kubectl -n argocd get applications
   kubectl -n kube-system get pods -l k8s-app=cilium
   kubectl get nodepools.karpenter.sh,nodeclaims.karpenter.sh
   ```
5. **Confirm workload resilience.**
   - Gateway `replicaCount: 2`, `PodDisruptionBudget` `minAvailable: 1`,
     `maxUnavailable: 0` rolling strategy, `/readyz` readiness probe, and HPA
     CPU/memory targets. Karpenter NodePool toleration
     `dedicated=workloads:NoSchedule` lets gateway replicas move to new nodes.
   - For a truly zero-downtime **node** roll, run at least two nodes across two
     AZs (bootstrap node group desired capacity or Karpenter NodePool capacity).
     On the single-node disposable lab, draining the only node is a maintenance
     window even though the control plane itself stays up.
   - Observability single-replica components (Prometheus, Alertmanager, Loki,
     Alloy, Grafana, KSM) have no PDB; a node drain may briefly interrupt
     metrics/logs. Alerting continues only if the Alertmanager pod is running;
     account for this in the maintenance plan.
6. **Capture a baseline for comparison.**
   ```bash
   kubectl get pods -A -o wide > /tmp/pods-before.txt
   kubectl -n apps get deployment,pdb,hpa,servicemonitor -o wide
   ```
7. **Announce the window and rollback criteria.** Rollback criteria: sustained
   gateway 5xx > 5%, p95 latency alert, API server timeouts, Cilium health
   failures, or Argo CD `OutOfSync`/`Degraded` beyond the window.

## 3. Rehearsal phases

### Phase A - GitOps and workload pre-checks

1. Confirm `main` CI is green and Argo CD is `Synced`/`Healthy` for all
   Applications.
2. Verify ESO secrets and the gateway before touching nodes:
   ```bash
   kubectl -n apps get externalsecret gateway-runtime-secrets
   kubectl -n observability get externalsecret grafana-admin
   kubectl -n apps rollout status deployment/mcp-oauth21-security-gateway --timeout=120s
   ```
3. Confirm a load-test or synthetic probe against the gateway is running (for
   example, port-forwarded `/healthz` plus MCP/OAuth requests, or an ALB target if
   ingress is enabled). Record the baseline success rate and latency for
   comparison after every phase.

### Phase B - Control-plane upgrade (`1.36 -> 1.37` example)

1. Change `kubernetes_version = "1.37"` in the operator's ignored
   `terraform/terraform.tfvars` (after compatibility confirmation). Review:
   ```bash
   terraform -chdir=terraform plan -out=tfplan-upgrade
   ```
   Confirm the plan only changes the EKS cluster version (and any expected
   `aws_eks_addon` version attributes), and does not replace RDS, VPC endpoints,
   or IAM roles.
2. Apply the reviewed plan from the operator workstation (never CI) or use
   `aws eks update-cluster-version --name eks-gitops-dev --kubernetes-version 1.37`.
3. Watch until `ACTIVE`:
   ```bash
   aws eks wait cluster-active --name eks-gitops-dev
   aws eks describe-update --name eks-gitops-dev --update-id <update-id>
   ```
4. Verify the API server, nodes, add-ons, and pods:
   ```bash
   kubectl version
   kubectl get nodes
   kubectl get pods -A -o wide
   kubectl -n kube-system get pods -l k8s-app=cilium
   kubectl -n argocd get applications
   ```
5. **Do not upgrade nodes and control plane blind:** if Cilium/Karpenter health
   degrades or workloads cannot reach the API, pause before node rotation.

### Phase C - Node rotation with Karpenter (blue/green)

Karpenter `NodePool`s use `WhenEmptyOrUnderutilized` consolidation with 10%
disruption budgets and workload taint `dedicated=workloads:NoSchedule`.

1. Check available capacity: ensure the NodePools can launch fresh nodes before
   draining old ones (limits in `platform/karpenter/nodepools/`).
2. Prefer **surge/blue-green**: keep existing nodes until replacements are Ready.
   - Create replacement capacity by scaling the gateway/HPA or using a temporary
     workload, or set a NodePool limit increase in Git if Spot capacity is
     constrained.
   - Cordon old nodes first, then drain one at a time:
     ```bash
     kubectl cordon <node>
     kubectl drain <node> --ignore-daemonsets --delete-emptydir-data --timeout=5m
     kubectl get pods -A -o wide --field-selector spec.nodeName=<node>
     ```
   - Watch gateway availability and PDBs during each drain:
     ```bash
     kubectl -n apps get pods -o wide -w
     kubectl -n apps get pdb
     kubectl -n apps get hpa
     ```
   - Do not drain a second workload node until the gateway has two Ready pods
     again and the synthetic probe is error-free.
3. **Managed bootstrap node group:** the minimal bootstrap node group runs
   `Cilium`/`Karpenter`/system pods. If the node group is rotated (EKS managed
   node group update), set `max_unavailable`/rollout via Terraform or use a
   blue/green node group rename; verify Cilium agents are Ready on the new node
   and operator leader election has moved before removing the old node.
4. **Old instances launched by Karpenter:** deleting/terminating old nodes is
   normally handled by Karpenter after cordon/drain + consolidation. Verify no
   `NodeClaim` remains and no orphan EC2 instances carry
   `karpenter.sh/nodepool`:
   ```bash
   kubectl get nodeclaims.karpenter.sh
   aws ec2 describe-instances --filters "Name=tag-key,Values=karpenter.sh/nodepool" \
     "Name=instance-state-name,Values=pending,running,stopping,stopped" \
     --query 'Reservations[].Instances[].{Id:InstanceId,State:State.Name}'
   ```
5. **Zero-downtime evidence:** synthetic probe success stays at 100% (or within
   the agreed SLO), no `MCPGatewayHigh5xxRate`/p95 alert fires, Argo CD remains
   `Synced`/`Healthy`, and gateway pods are Ready on the new nodes before old
   ones are removed.

### Phase D - Cilium phased CNI migration toggle drill

This is a separate drill from the Kubernetes minor upgrade; do not combine both
in one change window. Reference: [ADR-002](../adr/ADR-002-cilium-karpenter-and-gitops-platform.md).

1. Pre-check Cilium health and IPAM mode:
   ```bash
   kubectl -n kube-system get pods -l k8s-app=cilium -o wide
   kubectl -n kube-system exec ds/cilium -- cilium-dbg status --all-health
   kubectl -n kube-system exec ds/cilium -- cilium-dbg ipam list | head
   kubectl get pods -A -o custom-columns='NS:.metadata.namespace,NAME:.metadata.name,IP:.status.podIP' | grep '10.244.'
   ```
2. Confirm Cilium replaces kube-proxy and overlay routing is healthy
   (`cilium-dbg status | grep -E 'KubeProxyReplacement|Routing|Tunnel'`).
3. With both bootstrap toggles still `true`, switch one toggle at a time only
   after all workloads are confirmed on Cilium overlay IPs. Review Terraform
   plan, apply the toggle change in a maintenance window, then restart/replace
   any bootstrap-group pods that were still on VPC CNI.
4. **Rollback:** re-enable the bootstrap add-on (`vpc-cni` or `kube-proxy`) through
   Terraform, wait for the add-on to become `ACTIVE`, then replace affected
   nodes one at a time using the Phase C drain procedure. Never mix VPC CNI and
   Cilium IPAM assumptions on the same node without a roll plan.

### Phase E - Add-on and controller verification

```bash
kubectl -n kube-system get deployment -l app.kubernetes.io/name=aws-load-balancer-controller
kubectl -n kube-system get deployment -l app.kubernetes.io/name=karpenter
kubectl -n external-secrets get deployment
kubectl -n argocd get applications
kubectl -n observability get pods -o wide
kubectl -n apps rollout status deployment/mcp-oauth21-security-gateway
```

Check that Argo CD is not fighting immutable fields (for example, an upgrade
that changes CRD schema may require a reviewed `ServerSideApply` conflict
resolution). Confirm Prometheus targets for the gateway, KSM, Cilium, Hubble,
and Karpenter are `UP`, and dashboards show fresh metrics.

## 4. Rollback and stop conditions

- **Control-plane minor upgrade cannot be downgraded.** Stop before Phase B if
  compatibility is uncertain, and keep the previous node capacity until the
  control plane is verified `ACTIVE` and workloads are healthy.
- **Node replacement is reversible:** create a fresh node from the previous
  compatible AMI/NodePool configuration, uncordon it, and rotate workloads back
  if the new nodes are unhealthy.
- **Workload rollback:** revert the offending Git commit; Argo CD self-heals the
  previous ReplicaSet/config. Use the `RollingUpdate` history only as a
  break-glass measure, then reconcile Git.
- **Abort criteria:** API server errors/timeouts beyond 2 minutes, Cilium agents
  not Ready on replacement nodes, gateway 5xx > 5% for 5 minutes, gateway p95
  > 1.5s for 10 minutes, ESO sync failures, or two or more consecutive node
  drains with any probe failure. Pause, uncordon healthy nodes, and escalate.

## 5. Post-drill record

Record in the change ticket:

- Before/after `kubectl version`, `aws eks describe-cluster` version/platform
  version, and Terraform plan/apply summary.
- Before/after node inventory, Karpenter NodePool/NodeClaim counts, and Cilium
  status output.
- Synthetic probe availability and p95 latency, plus any alerts fired.
- Any temporary steps or drift corrected in Git; confirm `git status` is clean
  and Argo CD reports `Synced`/`Healthy`.
