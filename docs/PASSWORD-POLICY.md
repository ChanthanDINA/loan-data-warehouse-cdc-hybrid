# PostgreSQL Password Policy

How `postgres-lab` enforces the Digital Loan Portal's password rules, how to operate it, and how to test it. Run every command in PowerShell from the project root.

| | |
|---|---|
| Server | `postgres-lab`, PostgreSQL 17 |
| Active since | 1 December 2026 |
| Extensions | `credcheck` (rules), `pg_cron` (timed unlock) |
| Files | `database/password_policy/` |

## 1. Rules

| Rule | Portal | PostgreSQL: people | PostgreSQL: service accounts |
|---|---|---|---|
| 14+ characters with upper, lower, number, symbol | Yes | Yes | Yes |
| Password may not contain the username | No | Yes | Yes |
| No reuse | Last 5 | 450 days, at least the last 5 | 450 days, at least the last 5 |
| Expires | 90 days | 90 days | Never, if set with `VALID UNTIL 'infinity'` |
| Locks after 3 failures | 60 minutes | 60 minutes | Never |
| Must change at first sign-in | Yes | No | No |

Service accounts are `etl_user`, `debezium_user`, `loan_demo_app`, `airflow` and `pfms_user`. They are never locked, because anyone able to reach the port could otherwise stop the portal, CDC or Airflow with three wrong passwords. The `postgres` superuser is not locked either.

The rules apply when a password is set. Passwords that existed before the policy keep working until they are changed.

## 2. Operations

Open a session as administrator:

```powershell
docker exec -it postgres-lab psql -U postgres
```

| Task | Command |
|---|---|
| Add a person | `CREATE ROLE name LOGIN PASSWORD '...';` |
| Change a person's password | `ALTER ROLE name PASSWORD '...';` |
| Change a service password | `ALTER ROLE name PASSWORD '...' VALID UNTIL 'infinity';` |
| Block an account now | `ALTER ROLE name NOLOGIN;` |
| See locked accounts | `SELECT r.rolname, b.failure_count, b.banned_date FROM pg_banned_role b JOIN pg_roles r ON r.oid = b.roleid WHERE b.banned_date IS NOT NULL;` |
| Unlock an account now | `SELECT pg_banned_role_reset('name');` |
| See expiry dates | `SELECT rolname, rolvaliduntil FROM pg_roles WHERE rolcanlogin;` |

### Rotate a service password

1. Find everything that uses the account. Only connections open at that moment are listed, so also check scheduled jobs:
   ```sql
   SELECT datname, usename, client_addr, application_name FROM pg_stat_activity WHERE usename = 'etl_user';
   ```
2. Change the password with `VALID UNTIL 'infinity'`.
3. Update every place that stores it, then recreate the containers that read it:

   | Account | Stored in | Recreate |
   |---|---|---|
   | `etl_user` | `.env`: `DATABASE_URL`, `PG_DSN`; saved DBeaver connections | `docker compose up -d --no-deps app` |
   | `loan_demo_app` | `.env`: `DEMO_PG_PASSWORD` | `docker compose up -d --no-deps app` |
   | `debezium_user` | `cdc/connect/connector-secrets.properties` | `docker compose restart connect` |

   URL-encode symbols in `DATABASE_URL` and `PG_DSN`. For example, `#` becomes `%23`.
4. Run the test script.

### Add a service account

Add its name to `credcheck.whitelist_auth_failure` in `compose.policy.yaml`, run `apply.ps1`, and set its password with `VALID UNTIL 'infinity'`.

### Apply, change or remove the policy

The server restarts, and everything using it is disconnected for about a minute. Check for running Airflow jobs first.

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\database\password_policy\apply.ps1           # apply
powershell -NoProfile -ExecutionPolicy Bypass -File .\database\password_policy\apply.ps1 -Remove   # remove
```

`apply.ps1` backs up every database to `backups/`, stops if the data volume is not the expected one, and restores the original server if verification fails.

## 3. Notes

- **Do not run `docker compose up` in the `b. postgres-db` folder.** The folder was renamed, so Compose would look for a new, empty data volume. Data is in `postgres-db_postgres_data`. Use `apply.ps1`, or add `-p postgres-db`.
- **`\password` in psql is refused.** It sends a pre-hashed password, which cannot be checked. Use `ALTER ROLE`. The server hides the password in its log, but psql may keep the command in its history, so do not run it on a shared computer.
- **Reuse relies on the 450-day interval.** `credcheck` also records rejected passwords, so with the 5-entry count alone, five failed attempts would allow an old password again.
- **Keep `credcheck.password_ignore_case` off.** When on, the upper and lower case rules stop working without warning.
- **You cannot set an expiry date in the past or within 90 days.** Use `NOLOGIN` to block an account.
- **A password change sets a 90-day expiry**, including for service accounts, unless `VALID UNTIL 'infinity'` is given. A service with an expired password stops.
- **Locks are held in memory.** A server restart clears them.
- **Connections from inside the container need no password.** This is how administrators recover, so protect access to Docker.
- **Backups made by `apply.ps1` contain password hashes.** Git ignores `backups/`; store them safely and delete old ones.

## 4. Testing

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\database\password_policy\test.ps1
```

It takes about a minute and can run while the server is in use. It creates one temporary account (`policy_test_` and a number) and removes it at the end, even after an error. Real accounts are only read. The exit code is 0 when everything passes and 1 otherwise.

| Option | Effect |
|---|---|
| `-WaitForRelease` | Waits for the automatic unlock, a little over 60 minutes |
| `-SkipServices` | Skips the portal and CDC checks |
| `-Container`, `-Network` | Test another server |

| Section | Checks |
|---|---|
| 1. Configuration | Every setting, and the unlock job |
| 2. Complexity | Each rule refuses a password that breaks it |
| 3. Reuse and expiry | Earlier and current passwords, 90 days, never-expiring service passwords |
| 4. Lockout | 2 failures allowed, 3 lock, no early release, manual unlock, nothing in the log |
| 5. Service accounts | None will expire; lists accounts that can be locked |
| 6. Services | Replication slot, portal, Debezium |

Run it after applying the policy, after rotating a password, after a PostgreSQL upgrade, and every month.

### Results

| Date | Server | Result |
|---|---|---|
| 1 Dec 2026 | `postgres-lab` | 46 passed, 0 failed |
| 1 Dec 2026 | Plain PostgreSQL 17 without the policy | 8 passed, 29 failed, as intended: the script detects a missing policy |

Not covered by the script:

- The automatic unlock after 60 minutes, unless `-WaitForRelease` is used. It was tested on a separate server with a 20-second limit.
- That service accounts are never locked. Testing it needs failed sign-ins on real accounts. It was tested on a separate server.
- Refusal of an expired password. It was tested on a separate server.

## 5. Troubleshooting

| Message or symptom | Cause | Action |
|---|---|---|
| `password length should match the configured credcheck...` | Rule not met | Choose a password that meets section 1 |
| `Cannot use this credential following the password reuse policy` | Used in the last 450 days, or rejected earlier | Choose a new password |
| `rejecting connection, user '...' has been banned` | Locked | Wait 60 minutes or unlock |
| `password authentication failed` with the right password | Expired | Set a new password |
| Accounts stay locked after 60 minutes | Unlock job failed | `SELECT * FROM cron.job_run_details ORDER BY runid DESC LIMIT 5;` |
| A service stopped after a password change | Secret not updated, or expiry not set to `infinity` | See "Rotate a service password" |
| Airflow containers unhealthy after a restart | Their health check takes about 9 of 10 allowed seconds | Wait a few minutes; raise the limit to 30 seconds |
| Server does not start after `apply.ps1` | See `docker logs postgres-lab` | `apply.ps1 -Remove` |

## 6. Open items

| Item | Needs |
|---|---|
| Rotate `etl_user`, `debezium_user` and `loan_demo_app`: they predate the policy and do not meet it | Confirmation that DBeaver is the only outside user of `etl_user`: on 1 December it was the only one connected, from the same address seen earlier on `sales_trn_db` |
| Rename `b. postgres-db` back to `postgres-db`, or set `name: postgres-db` in its Compose file | Server owner |
| Raise the Airflow health check limit | Airflow owner |
