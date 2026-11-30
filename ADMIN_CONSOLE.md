# Admin Console

The FastAPI web interface includes an Admin Console tab visible only to users with the `ADMIN` role.

## Features
- Create users with username, temporary password and one of four roles.
- List accounts, current role, active/inactive status and last login.
- Change a user's role.
- Activate/deactivate accounts.
- Reset a user's password.
- Review the latest 100 authentication audit events.

## Access
Sign in with the bootstrap administrator configured by `APP_BOOTSTRAP_USERNAME` and `APP_BOOTSTRAP_PASSWORD`. The initial account is created as ADMIN on first application startup. Open **Admin Console** in the left navigation.

## Password policy
User creation and password resets require at least 14 characters. Use unique passwords and deliver temporary credentials through a secure channel. The application stores only PBKDF2-HMAC-SHA256 password hashes.

## Authorization
The Admin Console is a convenience UI; authorization is enforced by FastAPI on every admin API endpoint. Hiding the navigation item is not the security boundary. Non-admin users receive HTTP 403 for administrative endpoints.

## Operational caveat
This version has no forced password change on first login, MFA, SSO, lockout/throttling, or token revocation list. Use only in a trusted development/staging environment until those controls and HTTPS/rate limiting are added.
