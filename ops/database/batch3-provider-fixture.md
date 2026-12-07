# Batch 3 provider fixture

Run from a feature worktree on the Windows GNU host. The fixture owns a labeled PostgreSQL container, a loopback database relay, and an optional Rust HTTP process. It uses synthetic accounts and rows in that database. Migrations 0041–0044 are registered in the canonical platform bundle and exercised against the branch's PostgreSQL baseline.

The runner builds with two GNU jobs. When `C:/ao-cargo-target` exists, it stores the build cache in a child directory specific to the worktree. This keeps simultaneous client fixture runs from reusing each other's path-dependency fingerprints.

Pass `--target-dir` with a session-owned directory on a scratch volume when the default drive is low on space. Use the same directory for the focused router test and HTTP smoke to reuse the compiled binary.

```powershell
python ops/database/run_batch3_provider_fixture.py --disposable
python ops/database/run_batch3_provider_fixture.py --disposable --http-smoke
python ops/database/run_batch3_provider_fixture.py --disposable --serve
python ops/database/run_batch3_provider_fixture.py --disposable --migration-upgrade
```

The first command runs the focused HTTP router assertions. The second uses an OS-assigned HTTP port and checks the provider routes with real bearer and cookie sessions. It also checks bearer logout replay, continued access from a second session of the same account, and Web cookie clearing. The third starts a fixture you can use for client QA. It requires an interactive terminal. Enter a new disposable password at the hidden prompt. All three synthetic accounts use that password for this run only.

The migration command seeds synthetic rows immediately before 0041. It checks preservation and backfill, replays the in-memory candidate bundle using the canonical renderer, rejects checksum drift, and compares the catalog fingerprint. It starts no HTTP listener and writes no canonical bundle or snapshot.

| Persona | Email | Scope |
| --- | --- | --- |
| Member | `batch3-member@example.invalid` | Workspace A USER, owns Inbox and rule Events. Workspace B ADMIN. |
| Admin | `batch3-admin@example.invalid` | Workspace A ADMIN, can access redacted delivery and verified audit projections. |
| Foreign | `batch3-foreign@example.invalid` | ADMIN of a different workspace and outside A and B. |

Wait for the `BATCH3_HTTP_READY` marker with the URL, Web origin, and workspace IDs. The default serve URL is `http://127.0.0.1:3000`. To use the exact integrated Web tree, run `npm --prefix web run dev` and open `http://localhost:5173`. The checked-in Vite proxy forwards `/api/v1` to port 3000. Stop the fixture with Ctrl+C or let it expire after 45 minutes. If port 3000 is occupied, leave its owner running and use `--port 0` for API-only checks.

For an authorized Android debug emulator, use the existing TLS bridge on a separate interactive terminal. It targets port 3000 and prints the public certificate as `AUTH_LAB_CA_CERT`. Keep normal TLS hostname and certificate checks enabled. Use the member persona for Inbox and Events and the admin persona for delivery diagnostics.

```powershell
node ops/auth/local_https_proxy.mjs
```

With that terminal still running, launch from `mobile/` and use the public certificate from its ready output.

```powershell
flutter run --no-pub -d SERIAL --dart-define=AUTH_API_BASE_URL=https://10.0.2.2:8443 --dart-define=AUTH_LAB_CA_CERT=PUBLIC_DER_FROM_PROXY
```

Use the normal login screen. Web requires its exact configured Origin, session context, and CSRF. Android uses the returned bearer. Clients select workspaces by ID and send `X-Workspace-Id` on workspace routes. Profile PATCH uses the global context and both preference mutations use quoted `If-Match` revisions. To generate a visible audit entry, change a workspace push preference through the authenticated API in A and read the audit page as its Admin.

The fixture serves existing synthetic Event, Inbox, and delivery records. Audit coverage is identified by `X-Audit-Coverage: verified-batch3-http-v1` and contains only committed records from the supported typed writers. The fixture's ephemeral vault can register synthetic Android installations and admit a scoped push test. The served fixture leaves newly admitted deliveries pending. The focused fixture runs the HTTP v1 adapter with synthetic workload identity and a scripted HTTP client. It checks committed intent before the POST, bounded 503 retry, late acceptance during a new lease, zero attempts after membership revocation or below-threshold severity, and one typed wake-up after admission replay.

External dispatch requires an approved HTTPS client, a deployment-attached dedicated Google service account, the `firebase.messaging` OAuth scope, permission to send in the configured Firebase project, and a managed token vault. Event notification fanout (037), recipient realtime and Event mutations (038), legacy Audit coverage (040), and delivery to a real Android device have separate acceptance gates. See [FCM HTTP v1](https://firebase.google.com/docs/cloud-messaging/send/v1-api) and [attached service accounts for ADC](https://docs.cloud.google.com/docs/authentication/set-up-adc-attached-service-account).
