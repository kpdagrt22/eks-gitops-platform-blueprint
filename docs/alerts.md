# Alerts for security events

What each alert means, and what to do. They all arrive in Alertmanager, and the dashboard "Security" in Grafana shows the numbers behind them.

Nobody gets a message yet. [Say where to send them](#send-them-to-somebody) first.

| Alert | In short |
| --- | --- |
| [StolenTokenUsed](#stolentokenused) | Somebody used an old token of an agent |
| [AgentRefused](#agentrefused) | An agent wants something that its policy forbids |
| [ToolChanged](#toolchanged) | A tool is not the one that you approved |
| [SignInsRefused](#signinsrefused) | Somebody may be guessing the password of an approver |
| [AuditRecordFailed](#auditrecordfailed) | The gateway could not write to the audit trail |
| [PodRefused](#podrefused) | A policy kept a pod from starting |
| [TrafficBlocked](#trafficblocked) | A network policy blocked a connection |
| [Alerts from Falco](#alerts-from-falco) | A shell in a container, the read of a secret, and others |
| [SecurityAlertsBlind](#securityalertsblind) | Some of these alerts do not work |

Alerts contain no names of agents or tools, because Prometheus is not made for that. The audit trail of the gateway has them. This function reads it, and is used below:

```bash
audit() { kubectl -n apps exec deployment/mcp-oauth21-security-gateway -c gateway -- /app/gateway audit "$@"; }
```

All gateways write into the same audit trail, so this also shows what happened at the servers of [`mcp-servers/`](../mcp-servers).

## StolenTokenUsed

A refresh token works only once. This one was used a second time, so two parties have it: the agent and a thief. The gateway cannot know which one came first, so it has already ended the session for both.

```bash
audit -since 1h -type oauth.refresh_token.reuse | jq '{agent_id, occurred_at, trace}'
```

1. **Look at what the session did before:** `audit -since 24h | jq 'select(.trace.session_id == "<session>")'`.
2. **Find out how the token got away.** It is on the machine of the client, often in a file. Until you know, do not approve the client again.
3. If a call did damage, go on with the [runbook of the gateway](https://github.com/kpdagrt22/mcp-oauth21-security-gateway/blob/main/docs/runbook.md).

*No attack:* you ended a session yourself, and its client tried to go on. Or the client did not get the answer to its last refresh, and tried again.

## AgentRefused

The gateway refused more than one call in 10 minutes. The calls did not reach the MCP server.

```bash
audit -since 1h -type mcp.tool.denied |
  jq -r '[.agent_id, .trace.tool, .trace.reason] | @tsv' | sort | uniq -c
```

- **A tool that the agent should not know, or data of somebody else:** something that it read may have told it to. Look at the calls just before, and [end its session](https://github.com/kpdagrt22/mcp-oauth21-security-gateway/blob/main/docs/runbook.md#1-stop-it).
- **The same harmless call again and again:** the policy is too narrow, or the agent has wrong instructions.
- **`tool_changed`:** see the next alert.

## ToolChanged

The MCP server offers a tool with another description or other arguments than the approved ones in [`tools.json`](../apps/gateway/tools.json) or in its file in [`mcp-servers/`](../mcp-servers). A description is text for the model, so whoever writes it can give orders to your agents. They cannot use the tool until you approve it.

```bash
audit -since 24h -type mcp.tool.changed | jq .trace
```

1. **Was there an update of the MCP server?** If nobody knows about one, treat the server as broken into.
2. **Read the new description** like a text from a stranger.
3. **Approve it:** `make mcp-tools SERVER=<name>` for a file in `mcp-servers/`, otherwise [step 5](../apps/README.md#use-your-own-mcp-server).

## SignInsRefused

Five sign-ins of approvers failed in 10 minutes. After 10 tries for a name, the gateway only allows one every 10 seconds.

```bash
audit -since 1h -type oauth.authorize.sign_in_failed | jq -r '[.occurred_at, .trace.approver, .trace.reason] | @tsv'
```

- **One name:** ask that person. If it was not them, somebody knows the name. Change the password if it is not a long random one.
- **`(unknown)`:** somebody tries names. Check who can reach the sign-in page at all.
- Better than passwords: the [company login](https://github.com/kpdagrt22/mcp-oauth21-security-gateway/blob/main/docs/reference.md#company-login) with a second factor.

## AuditRecordFailed

The gateway could not encrypt or save a record. If it cannot record a call before it starts, it refuses the call. So this can also mean that agents do not work.

```bash
kubectl -n apps logs --selector app.kubernetes.io/name=mcp-oauth21-security-gateway --since=15m | grep -i error
```

Mostly the database is full, down or refuses the password. If it is gone, [restore it](runbooks/04-restore-the-audit-trail.md). When it works again, check that [nothing is missing](https://github.com/kpdagrt22/mcp-oauth21-security-gateway/blob/main/docs/reference.md#check-that-nothing-is-missing).

## PodRefused

Somebody or something wanted to start a pod in `apps`, or next to a server of `mcp-servers/`, that breaks a [rule](../platform/workload-policies/values.yaml). It did not start.

```bash
kubectl get events --all-namespaces --field-selector reason=PolicyViolation
```

- **`verify-origin-gateway`:** the image is not one that the gateway's repository released. Take this seriously.
- **`allowed-registries`:** a new image from another place. If you want it, add its registry.
- **Who was it?** Argo CD if the change is in Git. Otherwise the audit log of the Kubernetes API has the user.

## TrafficBlocked

Something wanted to open a connection that no [network policy](../platform/network-policies) allows. The alert names both sides. It only watches connections from and to `apps` and the namespaces of `mcp-servers/`, the dashboard shows the others too.

- **From an MCP server to the outside:** `apps/mcp-upstream` does not need that, and the others only need the hosts under `mayReach` in their file. Somebody may be sending data away, so look for alerts from Falco at the same time.
- **To an MCP server:** something wants to go around the gateway.
- **Right after you installed something:** it probably needs a policy. Allow only what it needs.

A look-up of a name outside of the cluster is blocked too, but does not raise this alert.

## Alerts from Falco

They have the name of the rule, for example `Shell in a container`, and the label `source=falco`. The label `k8s_pod_name` has the pod, and the description has the command. [What each rule means, and what to do](https://github.com/kpdagrt22/k8s-runtime-supplychain-hardening/blob/main/falco-rules/README.md#when-an-alert-comes).

Falco reports an event once and never says that it is over. So the alert ends after 10 minutes. That does not mean that the attacker is gone.

## SecurityAlertsBlind

Prometheus has no data from the gateway, Kyverno, Cilium or Falco for 10 minutes. The alerts above then stay silent, whatever happens.

```bash
kubectl -n security get pods
kubectl -n apps get pods
kubectl -n observability port-forward service/kube-prometheus-stack-prometheus 9090:9090
# then open http://127.0.0.1:9090/targets
```

## Send them to somebody

Alertmanager knows Slack, PagerDuty, e-mail and [many others](https://prometheus.io/docs/alerting/latest/configuration/#receiver-integration-settings). This sends only the security alerts to Slack. Add it to [`values.yaml`](../platform/observability/kube-prometheus-stack/values.yaml):

```yaml
alertmanager:
  alertmanagerSpec:
    # A Secret in the namespace observability with the key `url`: whoever has the
    # address of the webhook can write to your channel.
    secrets: [slack-webhook]
  config:
    route:
      receiver: "null"
      group_by: [alertname]
      routes:
        - matchers: [area="security"]
          receiver: slack
    receivers:
      - name: "null"
      - name: slack
        slack_configs:
          - api_url_file: /etc/alertmanager/secrets/slack-webhook/url
            send_resolved: true
            title: "{{ .CommonLabels.alertname }}"
            text: "{{ range .Alerts }}{{ .Annotations.description }} {{ .Annotations.runbook_url }}\n{{ end }}"
```

The pods in `observability` may not reach the internet yet, so also allow port 443 for Alertmanager in [the network policies](../platform/network-policies/observability).

## Limits

- **They come up to a minute late.** Prometheus asks every 30 seconds.
- **After Prometheus moves to another machine,** it forgets the past, and may report an older event once more. The audit trail has the real time.
- **A break-in without a trace here is possible.** The alerts know the ways that [the replayed attack](attack.md) takes, not every way.
