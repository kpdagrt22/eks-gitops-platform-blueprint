# Observability Namespace (Mega-PR #3)

This namespace is created in Mega-PR #2 with a default-deny NetworkPolicy
baseline. Mega-PR #3 adds:

- `kube-prometheus-stack` `96.9.1` (Prometheus Operator, Prometheus, Grafana,
  Alertmanager) in this namespace.
- Loki `7.7.0` with the approved storage/collector design.
- Gateway ServiceMonitor and custom latency/auth-denial Grafana dashboard.
- ServiceMonitor and Grafana `observability` egress/ingress refinements once the
  monitoring CRDs exist.

No observability workloads or ServiceMonitors are applied in PR #2 because the
`monitoring.coreos.com` CRDs are introduced in PR #3. Cilium Hubble and agent
metrics endpoints are enabled in `platform/cilium/values.yaml` in preparation.
