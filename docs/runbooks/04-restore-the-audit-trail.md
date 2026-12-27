# Runbook 04 - The database of the gateway is lost

It has the audit trail and the sessions of the agents. Without it, the gateway refuses every call, because it could not write it down.

`make restore-test` does this in the local cluster, and CI repeats it with every change: it deletes the database, restores it, and checks what came back. **Nobody has tried the AWS commands below yet,** so do a [drill](#drill) before you need them.

## You need two things

- **A backup.** RDS makes one every day and also keeps the changes since then, for `db_backup_retention_period` days. They stay if somebody deletes the database, unless `db_skip_final_snapshot` is set, as in the lab example.
- **The key `GATEWAY_TRACE_KEK`** from Secrets Manager. Without it, nobody can read the records. Terraform never changes it by itself, so do not run `terraform destroy`.

## 1. Stop the gateways

```bash
python3 scripts/gateways.py stop gateway.log
```

This also saves their logs. You need them in step 4, to see what was lost. Keep the file outside of this repository.

## 2. Restore the database next to the old one

```bash
aws rds restore-db-instance-to-point-in-time \
  --source-db-instance-identifier eks-gitops-dev-postgres \
  --target-db-instance-identifier eks-gitops-dev-postgres-restored \
  --use-latest-restorable-time \
  --db-subnet-group-name eks-gitops-dev-postgres \
  --db-parameter-group-name eks-gitops-dev-postgres16 \
  --vpc-security-group-ids <the group eks-gitops-dev-rds> \
  --no-publicly-accessible --multi-az --deletion-protection \
  --enable-iam-database-authentication --copy-tags-to-snapshot
aws rds wait db-instance-available --db-instance-identifier eks-gitops-dev-postgres-restored
```

Leave none of these out. AWS would take its own defaults: another security group, only one zone, and no protection against deletion.

- **Somebody changed or deleted records?** Take a time before that: `--restore-time 2026-12-27T09:00:00Z` instead of the latest one.
- **The database was deleted?** Take its backup: `--source-dbi-resource-id` instead of the first line, with the `DbiResourceId` from `aws rds describe-db-instance-automated-backups`.

Then give it the old name, so that no setting has to change. If the old one still exists, rename it first, and keep it until you know what happened.

```bash
aws rds modify-db-instance --apply-immediately \
  --db-instance-identifier eks-gitops-dev-postgres --new-db-instance-identifier eks-gitops-dev-postgres-old
aws rds modify-db-instance --apply-immediately \
  --db-instance-identifier eks-gitops-dev-postgres-restored --new-db-instance-identifier eks-gitops-dev-postgres
```

AWS restarts it for that, and needs about 10 minutes until the name works.

## 3. Start the gateways

```bash
python3 scripts/gateways.py start
```

**This ends all sessions first, and that matters.** The backup is older than the loss. If somebody ended the session of a thief in between, the backup does not know, and the thief would be back. So every agent needs a new approval.

For the same reason, look at what else was changed since the backup: clients that somebody disabled in the table `oauth_clients` are enabled again.

## 4. Check the audit trail

```bash
kubectl -n apps exec -i deployment/mcp-oauth21-security-gateway -c gateway -- \
  /app/gateway audit -verify -log - < gateway.log
```

```text
chain 5f0c…: records 118 to 120 are missing
Checked 4210 records in 6 chains.
```

- **Records at the end of a chain are missing:** they were written after the backup. RDS saves the changes every 5 minutes, so expect to lose up to that. The lines in the log with this `chain` and `position` still say which agent used which tool, but not with what. Keep the log with your notes about the incident.
- **Commands are not in the log of the gateway.** If somebody ended a session after the backup, only the output of that command says so.
- **Anything else** (gaps in the middle, records that cannot be read) was in the backup already. [What it means](https://github.com/kpdagrt22/mcp-oauth21-security-gateway/blob/main/docs/reference.md#check-that-nothing-is-missing).

## 5. Tell Terraform

For Terraform, the restored database is another one, although it has the same name:

```bash
terraform -chdir=terraform state rm aws_db_instance.postgres
terraform -chdir=terraform import aws_db_instance.postgres eks-gitops-dev-postgres
terraform -chdir=terraform plan
```

Read the plan. It may turn on what a restore does not copy, for example the monitoring. If it wants to replace the database, stop.

## How long does it take?

In the local cluster, it took 43 seconds from the loss until an agent could work again (27 December 2026, in CI). But that database has only 34 records. It shows that the order works, and not how long yours takes.

On AWS, the copy of the data and the new name take most of the time. That depends on the size of your database, so measure it in a drill.

## Drill

Every three months, and before you rely on it: do step 2 without the renaming. Look at the size and the newest record from a machine that may reach the database, and write down how long it took. Then delete the copy, because it costs as much as the original:

```bash
aws rds modify-db-instance --apply-immediately --no-deletion-protection \
  --db-instance-identifier eks-gitops-dev-postgres-restored
aws rds delete-db-instance --skip-final-snapshot --delete-automated-backups \
  --db-instance-identifier eks-gitops-dev-postgres-restored
```
