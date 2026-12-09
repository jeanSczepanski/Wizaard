# Offline Maester VBR assessment

## Validation status

**End-to-end testing is not possible in the current development environment. All
commits for this integration are synthetic/offline-only at the current state.**
Template linting and mocked runner tests do not establish that deployment,
certificate binding, authentication, rotation, or S3 uploads work against live
AWS/Veeam. Do not treat this feature as production-qualified. No live deployment,
Veeam mutation, or credential rotation was performed during development.

The assessment uses the community
[VBR pack](https://github.com/soulemike/maester-pack-veeam-backup-replication),
not Veeam Backup for AWS. It reads REST evidence; it does not run backups,
restores, the Security & Compliance Analyzer, or remediation. Rotation is a
separate, explicitly approved credential-management operation.

## Architecture and defaults

`VeeamWizzard - Latest version.yaml` conditionally deploys
`templates/maester-assessment.yaml` as a nested stack. It attaches narrowly scoped
permissions to the existing EC2 role; it does not replace the instance profile.
The add-on creates a private Secrets Manager interface endpoint using the existing
endpoint security group. No inbound instance rules, NAT, or Internet Gateway are added.

SSM executes a custom document as SYSTEM. Its Windows PowerShell wrapper verifies
the offline ZIP and the PowerShell MSI signature, installs PowerShell 7, creates
the certificate artifact, and launches a fresh `pwsh.exe` process. The outer
process imposes a 30-minute runner timeout and terminates its own process tree
on failure. A separate install mutex and shared assessment/rotation mutex prevent
overlap. Installation and execution errors are reported without exception payloads.

| Parameter | Default / purpose |
| --- | --- |
| `AssessmentEnabled` | `true`; set `false` to opt out entirely |
| `AssessmentTemplateUrl` | HTTPS S3 URL of the staged nested template |
| `AssessmentBundleKey` | Reviewed ZIP key in the existing installer bucket |
| `AssessmentBundleSha256` | Trusted SHA256 of that ZIP |
| `AssessmentMode` | `Recurring`, alternatively `Once` |
| `AssessmentSchedule` | `cron(0 2 * * ? *)`, daily 02:00 UTC |
| `AssessmentEndpoint` | `https://localhost`; specify `:9419` if required |
| `AssessmentSecretArn` | Blank creates an unseeded, retained secret; or use an existing same-region secret |
| `AssessmentSecretKmsKeyArn` | Optional customer-managed secret encryption key |
| `AssessmentReportBucket` | Required existing private same-region SSE-S3 bucket |
| `AssessmentReportPrefix` | `maester-vbr` |
| `AssessmentLocalAccountName` | `maester-vbr`, for supported pre-13.2 targets |
| `AssessmentRotationEnabled` | `false`; permissions/checks only, still requires operator approval |
| `AssessmentRotationDays` | `30` |
| `AssessmentAllowLoopbackFallback` | `true`; certificate-failure fallback only for verified loopback |

The four staging/report parameters are required when enabled. The template does
not download code from GitHub/PSGallery inside the isolated environment. Schedule
syntax is **AWS SSM cron**, not Unix five-field cron; use only
[association-supported expressions](https://docs.aws.amazon.com/systems-manager/latest/userguide/reference-cron-and-rate-expressions.html).

A provision association runs immediately and every 30 minutes to tolerate the
AWS CLI/bootstrap race; after installation it only refreshes nonsecret configuration.
Recurring assessment runs at the cron interval. `Once` polls every 30 minutes
until manual installation is ready and a complete assessment uploads its reports.
Only then is a completion marker written. Failed controls do not prevent completion;
execution errors or partial uploads do. Changing configuration/bundle re-arms the
one-time assessment. Instance replacement loses local markers and runs again.
There is no CloudFormation readiness wait or compliance deployment gate.

## Prepare an approved offline bundle

On a trusted connected **Windows PowerShell 7** preparation host:

1. Use a new, empty project and a dedicated `MAESTER_PACK_HOME` directory.
2. Save Maester **3.0.0** and its full dependency closure into a dedicated modules
   directory. Also save explicitly selected versions of `AWS.Tools.Common`,
   `AWS.Tools.SecretsManager`, `AWS.Tools.S3`, and their dependency closure.
   Inspect manifests rather than assuming Maester needs only Pester.
3. Import that Maester version and install only the VBR pack into the new project:
   `Install-MtPack -Source 'soulemike/maester-pack-veeam-backup-replication/pack' -Scope Project`.
   Review the code, provenance, risk and approval prompt. Cooldown exceptions
   require a deliberate separate decision; do not disable Maester policy or
   automatically accept high risk. Check `Get-MtPack` for the selected commit.
4. Keep the generated `maester-config.json`, `maester-packs.lock.json`, and the
   **entire dedicated pack home**, including store, module closure and signed
   blocklist cache. Do not hand-edit locks or use external module paths. Inspect
   the pack's transport: it must disable redirects and proxies. This integration
   relies on those protections when using loopback certificate fallback.
5. Acquire a signed x64 PowerShell **7.4+** MSI and verify its vendor checksum.
6. Package with the included script:

```powershell
./scripts/New-AssessmentBundle.ps1 `
    -PreparedProject './prepared-project' -PackHome './prepared-pack-home' `
    -ModulesPath './prepared-modules' -PowerShellMsi './PowerShell.msi' `
    -PowerShellMsiSha256 '<approved-vendor-sha256>' `
    -Destination './assessment.zip' -ReviewedAndApproved
```

The script does not perform downloads or approve a pack. It includes hidden
files, records a file-hash manifest, and outputs the ZIP checksum. Inspect the
final archive for credentials, transcripts, reports and unrelated code. The
checksum must come from your approved preparation process, not a sidecar beside
an untrusted mutable ZIP. Protect S3 write access and use immutable/versioned keys.

Maester's `MAESTER_PACK_HOME` and project lock are carried together. The runtime
sets that environment variable and uses the copied project without a network
restore or a fresh approval bypass. Lock/digest checks remain Maester's responsibility.
Portability of the prepared store and blocklist cache must be verified in a real
isolated deployment; stale/unavailable policy must not be weakened to force a run.

Upload both artifacts using an operator identity outside the isolated instance:

```sh
aws s3 cp assessment.zip s3://INSTALLER_BUCKET/maester/assessment-VERSION.zip
aws s3 cp templates/maester-assessment.yaml s3://INSTALLER_BUCKET/maester/maester-assessment-VERSION.yaml
```

Supply the corresponding HTTPS S3 template URL, bundle key, checksum and report
bucket to the main stack. Use the actual deployment region consistently with
the existing template's `AWSRegion` parameter. The bundle bucket should use
SSE-S3; customer-managed encryption for the bundle/report buckets is not configured
by this add-on. Secret KMS keys need an appropriate key policy as well as IAM.

Use a private report bucket with Block Public Access, TLS-only bucket policy,
SSE-S3, and an operator-selected lifecycle/retention rule. This feature uploads
only under the selected prefix and creates no notifications. Existing bucket or
endpoint policy denies can still override the added permissions.

## Manual Veeam installation and identity setup

Retain the existing manual Veeam installation workflow. Confirm the REST service
`VeeamBackupRESTSvc` is running and the chosen listener is available. No readiness
check starts the service or grants a Veeam role automatically.

The local installed service binary selects authentication:

- VBR **13.2.0.193+**: application authentication and REST `1.3-rev3`.
  Register a dedicated application manually and assign an approved role, normally
  **Backup Viewer** for reader assessment. Applications cannot receive built-in
  Backup Administrator; administrator-only evidence can remain Investigate.
- Supported VBR **13.1.2.57+ within 13.1**: username/password, REST `1.3-rev2`,
  using the dedicated local Windows account. Configure its Veeam role and approved
  service-account/MFA exception manually. Do not disable human MFA globally.
- Older versions and unqualified early 13.2 builds fail closed.

Seed the stack output `AssessmentCredentialSecretArn` through the approved
Secrets Manager operator workflow. The JSON schema is:

```json
{"authentication":"Application","username":"<VBR-client-id>","password":"<VBR-client-secret>"}
```

For 13.1, use `"authentication":"Password"` and
`"username":"WINDOWS_HOSTNAME\\maester-vbr"`. The Windows hostname is not the EC2
instance ID. Do not place credentials in CloudFormation parameters, shell
arguments/history, SSM document parameters, logs or saved Maester configuration.
The unseeded placeholder is not a usable credential.

For a new 13.1 local identity, the operator can explicitly run
`scripts/Initialize-LocalAccount.ps1 -ConfigPath <installed-config.json>` in the
protected bundle directory. It retrieves the seeded password in memory and
creates the local account. It refuses to overwrite an existing account and does
not grant Windows administrator membership or a Veeam role.

Local password expiry follows Windows policy (commonly 42 days). With rotation
disabled, operators must arrange timely manual renewal in Windows and Secrets
Manager. An explicitly approved `-PasswordNeverExpires` switch is available only
during creation of this dedicated account; it does not change global policy.

Secret-bearing scripts reject enforced PowerShell transcription/module logging
in WindowsPowerShell/PowerShellCore policy paths. Do not disable organization
logging automatically: obtain an approved execution context. Local ad-hoc
transcripts or third-party monitoring still require operator review. Plaintext
cannot be guaranteed erased from .NET process memory.

## Certificate creation, binding and fallback

Provisioning generates a one-year, non-exportable RSA-3072/SHA256 server certificate
in `LocalMachine\My`, with SANs for `localhost`, `127.0.0.1`, and `::1`. Only that
locally generated public certificate is imported into `LocalMachine\Root`.
The protected state directory contains its thumbprint and public `.cer` file.
**It is not automatically bound to Veeam.** The manual installer may choose a
different certificate; creation alone does not prove the REST listener uses it.

After installing Veeam, configure the generated certificate for the actual REST
listener through the version-supported Veeam/Windows administration procedure.
Do not blindly replace an HTTP.sys binding, assume an application ID, or confuse
the backup-infrastructure certificate with the REST listener certificate. Preserve
an existing approved certificate. Confirm the certificate the service actually
presents from SYSTEM's assessment context. Binding is unverified by synthetic tests.

The default localhost target is resolved exclusively to loopback and then pinned
to a literal address. HTTP redirects and proxies are disabled in the validated
pack transport. A strict unauthenticated TLS check runs first. Only a certificate
authentication failure may activate the default loopback fallback; DNS, connection
and timeout errors do not. Remote targets never receive a bypass. The execution
report explicitly labels fallback as **UNVERIFIED LOOPBACK**; it is not verified
TLS and cannot satisfy the rotation gate. For remote targets, use a trusted
certificate with matching SAN and approved network connectivity; this add-on
does not open remote assessment access.

Certificate expiry/missing state requires operator renewal. The script never
silently creates a replacement certificate or rewrites an existing binding.

Use a dedicated, single-tenant VBR host: loopback bypass does not protect against
an untrusted local user impersonating the REST listener. Prefer strict TLS.

## Rotation: 30 days, only after validation

There is intentionally no generic Secrets Manager Lambda rotation resource:
a remote Lambda cannot call this instance's localhost REST endpoint. Instead,
`AssessmentRotationEnabled=true` conditionally grants secret-write permissions
and creates an on-instance SSM rotation check daily at 03:00 UTC. The actual
rotation interval is 30 days by default and starts from the first verified run.

Before enabling it, an authorized operator must validate strict-TLS authentication,
report upload, and the recovery procedure in the real target environment. After
enabling the parameter and another successful strict assessment, write the SHA256
of the current installed `config.json` into
`C:\ProgramData\WizaardAssessment\state\rotation-approved.txt` using the approved
administration workflow. The runner independently checks both matching validation
receipt and approval marker. Configuration updates invalidate both gates.
Synthetic tests cannot grant this approval.

Rotation has a SYSTEM/Administrators-only, DPAPI LocalMachine encrypted journal:

- **Local password:** generate and journal a new password, stage AWSPENDING,
  update only the configured dedicated local Windows account, test REST login,
  and promote AWSCURRENT. Never rotate a domain account or unrelated local user.
- **Application:** authenticate strictly, durably mark the irreversible request,
  call Veeam's own-secret endpoint, journal the raw returned body before parsing,
  stage/test/promote it in Secrets Manager. Initial application secret expiration
  must exceed the rotation interval with an operational margin (at least 37 days
  for the default interval); replacement expiration is interval plus seven days.

**Application rotation is not atomic:** Veeam generates the new value, returns it
only once, and invalidates the old one immediately. A crash or lost response
before durable capture cannot be automatically repaired. The journal deliberately
blocks repeated irreversible POSTs in this uncertain state. An authorized Veeam
administrator must issue a replacement application secret and securely reconcile
Secrets Manager, then verify authentication before retiring the journal.

Captured-response/S3-independent AWS failures retry from the same journal/request
token on subsequent checks. Concurrent external secret rotation fails closed.
Recovery of an existing journal bypasses new-run fingerprint/approval gates, but
still requires enabled permissions, strict loopback TLS, and the same secret,
username, endpoint and local-account binding. A rejected/uncertain request is
cleared only after new authentication using the old credential succeeds;
otherwise administrator recovery is required. A parsing failure retains the raw
encrypted response for administrator interpretation.
Assessment is blocked while a journal remains. Preserve the journal and instance
for recovery; do not update the identity, replace/delete the instance, disable
rotation, or delete the state directory during an outstanding transaction.
Avoid stack/bundle/schedule updates until any pending transaction is resolved.
If an instance is lost, use the separately maintained administrator break-glass
workflow—DPAPI state does not survive instance replacement. A retained secret
does not retain a Veeam application or local Windows account on a replaced instance.

The current development environment cannot perform the required live recovery
validation. **Leave rotation disabled/unapproved here.**

## Reports, statuses and local retention

Reports are uploaded as
`s3://BUCKET/PREFIX/INSTANCE_ID/UTC_TIMESTAMP-RUN_ID/FILE` after native HTML and
JSON are generated. A canary-style check blocks artifacts containing the raw,
HTML-encoded or JSON-encoded credential value. Native result content is not
modified to manufacture passing controls. The execution summary records transport
verification and the integration's synthetic-only validation limitation.

Failed/Investigate/Skipped findings are expected. The current pack documents 34
controls, including seven Windows-host placeholders that always skip; these are
not host validation. Incomplete/error or empty assessments are execution failures.
No notification, restore, backup or remediation is triggered.

Local bundle releases, reports and transaction state are protected under
`C:\ProgramData\WizaardAssessment`. Local reports/releases are intentionally
retained for troubleshooting; operators must manage disk usage and remove only
completed, obsolete report/release directories. Never remove transaction state.
Generated Secrets Manager resources are retained on stack deletion. Existing
secrets/buckets remain operator-owned; decommission identities separately.

## Offline verification

```sh
cfn-lint 'VeeamWizzard - Latest version.yaml' templates/maester-assessment.yaml
python3 -m unittest discover -s tests -p 'test_*.py' -v
pwsh -NoProfile -File tests/Invoke-SyntheticTests.ps1
```

The Python checks require PyYAML. PowerShell tests use built-in assertions and
mock environmental boundaries, not live AWS or Veeam. Rotation transaction tests
are limited to structural checks, authentication serialization and mocked raw-response capture; Windows DPAPI,
account mutation, and application-secret recovery need live qualification.
