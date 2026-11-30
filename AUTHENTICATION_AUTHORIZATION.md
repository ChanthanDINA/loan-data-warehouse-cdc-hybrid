# Identity management and RBAC — Professional V1.2

## What is implemented
- PostgreSQL-backed `app_users` accounts; password hashes use PBKDF2-HMAC-SHA256 (310,000 iterations, per-user random salt).
- PostgreSQL-backed `app_auth_audit` records successful/failed login and administrator user changes.
- Signed JWT access tokens (HS256), default 30-minute expiry.
- API checks account active status and current role on every authenticated request, so disabling an account or changing its role takes effect for subsequent requests.
- Bootstrap administrator is created on application startup only if the configured username does not already exist.
- Admin APIs create users, change roles, reset passwords, activate/deactivate accounts, list users, and view authentication audit events.
- Existing lending/CDC/warehouse tables are not modified. Identity tables are additive.

## Bootstrap configuration
Set in local `.env`:
```dotenv
JWT_SECRET_KEY=GENERATE_A_RANDOM_SECRET_OF_AT_LEAST_32_CHARACTERS
ACCESS_TOKEN_MINUTES=30
APP_BOOTSTRAP_USERNAME=platform_admin
APP_BOOTSTRAP_PASSWORD=UNIQUE_RANDOM_PASSWORD_AT_LEAST_14_CHARACTERS
```
Generate the signing secret:
```powershell
python -c "import secrets; print(secrets.token_urlsafe(48))"
```
Bootstrap role is always SUPERADMIN (`APP_BOOTSTRAP_ROLE` is not used). On first startup the bootstrap account is created. Changing `APP_BOOTSTRAP_PASSWORD` later does not reset an existing account password; use the admin user update endpoint.

## Roles
| Capability | ADMIN | LOAN_OFFICER | ANALYST | DEMO |
|---|---:|---:|---:|---:|
| Read products and loans | Yes | Yes | Yes | Yes |
| Create loan applications | Yes | Yes | No | Yes |
| Approve, reject, disburse | Yes (not own) | No | No | No |
| Cancel application | Yes | Yes | No | No |
| View OLAP analytics | Yes | No | Yes | No |
| Execute ETL | Yes | No | No | No |
| Manage users and inspect auth audit | Yes | No | No | No |

Two further built-in roles are seeded: CREDIT_MANAGER (approve or reject) and LOAN_OPERATIONS (disburse). LOAN_OFFICER can cancel but not approve or disburse. ADMIN and SUPERADMIN are also bound per person: see `docs/SOP-LOAN-PROCESSING.md`.

Custom roles (created by SUPERADMIN) are enforced for `loans` (view, create, edit, delete, approve, disburse), `products` (view) and `analytics` (view). Administration and ETL always require a built-in role.

## API usage
1. Sign in: `POST /api/auth/login` with `{"username":"platform_admin","password":"..."}`.
2. Send `Authorization: Bearer <access_token>` on protected API requests.
3. Current identity: `GET /api/auth/me`.
4. Admin user management:
   - `GET /api/admin/users`
   - `POST /api/admin/users` with `{"username":"analyst1","password":"...minimum 14 chars...","role":"ANALYST"}`
   - `PATCH /api/admin/users/{user_id}` with any of `username`, `email`, `role`, `is_active`, or `password` on its own. Returns 202: the change is applied only after a different administrator approves it
   - `GET /api/admin/auth-audit?limit=100`

## First deployment
- Back up the working directory and `.env`.
- Merge the V1.2 files into a staging copy first.
- Preserve existing `DATABASE_URL`, `PG_DSN`, ClickHouse credentials, network names and volume names.
- Add JWT and bootstrap variables to `.env`.
- Build only the FastAPI app image and recreate only that service.
- Verify `/health`, login, `/api/auth/me`, each role's 403/200 behavior, and admin user management before promotion.

The application automatically creates the identity tables at startup. `database/identity_management_setup.sql` is also provided for explicit DBA review/application. It is safe to run repeatedly and only creates new identity tables/indexes.

## Security limitations / production checklist
This is a useful local/professional baseline, not a complete enterprise IAM service:
- JWT is stateless; logout clears the browser token but does not revoke a stolen token. Changing or resetting a password invalidates every earlier token. Account deactivation/role changes are enforced by DB lookup on every request.
- No MFA, SSO/OIDC, refresh-token rotation, IP/device or risk scoring yet. Accounts lock for 60 minutes after 3 failed sign-ins (a Superadmin can unlock sooner: `POST /api/admin/users/{user_id}/unlock` with a `reason`), and password recovery uses emailed single-use links.
- Add TLS at a reverse proxy before any non-local deployment; keep API ports private behind that proxy.
- Add rate limiting at the edge and operational alerting for repeated login failures.
- Restrict DB permissions for the application account to required tables and operations.
- Streamlit dashboard and Kafka UI have their own access-control surfaces and are not secured by this FastAPI login.
