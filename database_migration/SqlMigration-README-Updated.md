# Bridgestone | SQL Server Migration Tool
## Operator README — EC2, RDS, database recovery and instance login migration

**Status:** Operational guidance for the latest replacement script posted in this conversation. The code has not been validated against your servers. Test restore paths, authentication, security transfer and recovery on a nonproduction target before production use.

## 1. Important: identify your script version

There are two different versions in this conversation:

| Capability | Attached `Invoke-sqlMigration.txt` | Latest replacement posted before this README |
|---|---|---|
| EC2/RDS database migration | Included | Included |
| Preflight, StageFull, FullAndRecover, RecoverStaged, Cutover, RepairUsers | Included | Included |
| Instance-level login plan and creation | **Not included** | Included, with limitations below |
| `SyncLogins` phase | **Not included** | Included |
| SQL SID/password-hash transfer | **Not included** | Included where compatible and authorized |
| Preapproved DBA/sysadmin group settings | **Not implemented** | Included for eligible EC2 memberships |
| Security reporting | Database-user inventory/remapping | Instance and database security findings |

**Do not run `SyncLogins` against the attached older version.** Save the latest replacement as `Invoke-SqlMigration.ps1` to use the instance-login workflow described here. Adding JSON settings does not add functionality to the older script. This README does not modify either script.

Check supported phases without running a migration:

```powershell
Get-Help .\Invoke-SqlMigration.ps1 -Parameter Phase
Select-String -Path .\Invoke-SqlMigration.ps1 `
    -Pattern 'SyncLogins|Sync-InstanceLogins|PreapprovedSysadminGroups'
```

Back up your current script, configuration and state before replacement. Treat the latest script as a candidate implementation requiring validation, not a fully certified lift-and-shift product.

## 2. Scope and transport

### SQL Server on EC2

```text
Source SQL Server -> local folder or network share -> EC2 SQL Server
```

EC2 mode performs native SQL restore directly from a UNC share. No S3 upload or intermediate target backup-file copy is performed. Target database data/log files still need disk storage. Target data/log folders must exist and be writable by the target SQL service.

### Amazon RDS for SQL Server

```text
Source SQL Server -> local folder or network share -> S3 -> RDS
```

The script uses `rds_restore_database`, `rds_task_status` and `rds_finish_restore`. Standard RDS native restore reads from S3, not from a UNC share or mapped drive. Configure the SQLSERVER_BACKUP_RESTORE option, appropriate IAM/S3 access and supported target settings before running.

### Not a complete server/application migration

Plan separately for SQL Agent jobs, proxies, credentials/secrets, linked servers, operators, endpoints, certificates, encryption keys, server configuration, custom server roles and other external dependencies. SSIS/SSRS need application-specific migration procedures. System databases are not migrated.

## 3. Prerequisites

- Windows PowerShell 5.1 on Windows and .NET `System.Data.SqlClient`.
- No `SqlServer` PowerShell module or `Invoke-Sqlcmd` dependency.
- AWS CLI compatible with `--no-cli-pager` for RDS upload phases; no AWS CLI required for EC2.
- Windows-integrated access to source SQL Server.
- Target Windows authentication for EC2, or a prompted SQL login. This implementation requires SQL authentication for RDS connections.
- Permissions for complete login/database metadata inventory, backups/restores and the security changes being applied.
- Complete login inventory explicitly checks `VIEW ANY DEFINITION` or sysadmin. Database-user inventory checks database metadata visibility/db_owner/sysadmin. Interrupted-operation reconciliation requires server-wide request visibility, including `VIEW SERVER PERFORMANCE STATE` on SQL Server 2022+ where applicable.
- Reading SQL password hashes needs additional source privileges that vary by SQL version. Metadata visibility alone is not sufficient. Target login creation, role assignment and permission grants require corresponding privileges.
- Validate the exact SQL Server source-to-target restore upgrade path, edition features, collation implications, TDE/backup encryption prerequisites and backup format support. Source SQL Server 2008 support in the script is not a guarantee of direct restore to every modern release.
- Do not change database file layouts between staged full and differential backups; special layouts need reviewed restore mapping.

The script assumes a greenfield application target but protects existing platform/admin accounts. It will not intentionally overwrite an existing target database.

## 4. Security contexts and storage paths

| Operation | Identity |
|---|---|
| Source SQL connection | Windows context running PowerShell |
| Target SQL connection | Same Windows context, or prompted SQL login |
| PowerShell backup file checks / AWS CLI reads | Runner Windows context |
| Source backup writing to share | Source Database Engine service identity |
| EC2 restore reading from share | Target Database Engine service identity |

A successful SQL login does not grant SQL Server access to your share. Entering a SQL password does not change the service identity used for restore-file access.

For a domain-joined target running as `NT SERVICE\MSSQL$QSTRNDEV`, network access normally uses its computer account, for example `BFUSA\SQLDEV03DAWS$`. Grant the appropriate account both share and NTFS read access. The source service needs write access for backups. Verify the actual network identity with your administrators.

| Setting | Meaning |
|---|---|
| `BackupDirectory` | Path source SQL Server writes to: local folder or UNC |
| `BackupReadDirectory` | Runner path to those same files; defaults to BackupDirectory |
| `TargetBackupDirectory` | EC2 SQL Server's UNC read path to those same files; defaults to BackupDirectory |
| `TargetDataDirectory` / `TargetLogDirectory` | Target-local restored database file locations, not backup staging |

Mapped network drives are resolved to UNC in the runner's session. A mapping in another session may not be visible. Use UNC paths for scheduled execution. Mapping a share to a letter does not improve throughput.

Example: source writes `D:\SQLBackups`; runner and EC2 read `\\SourceServer\SQLBackups`. The share must expose that exact source folder. If source writes locally, EC2 needs an explicit UNC `TargetBackupDirectory`.

## 5. Configuration

Every JSON backslash must be escaped: `SERVER\\INSTANCE` in JSON represents `SERVER\INSTANCE`.

### EC2: shared backup storage

```json
{
  "SourceInstance": "SQLDEV03DNSH\\QSTRNDEV",
  "TargetType": "EC2",
  "TargetInstance": "SQLDEV03DAWS\\QSTRNDEV",
  "TargetAuthentication": "Windows",
  "BackupDirectory": "\\\\bkpsql01pakr\\Tier 1 - SQL Backups",
  "BackupReadDirectory": "\\\\bkpsql01pakr\\Tier 1 - SQL Backups",
  "TargetDataDirectory": "G:\\SQL_Data",
  "TargetLogDirectory": "L:\\SQLLogs",
  "MigrationId": "LegacyToEc2_02",
  "WorkingDirectory": ".\\MigrationWork",
  "PollSeconds": 30,
  "RestoreTimeoutHours": 24,
  "PreapprovedSysadminGroups": [],
  "ReviewedSysadminLogins": [],
  "AutoMapSameNameSqlUsers": false,
  "SqlUserMappings": []
}
```

Keep the original MigrationId and matching configuration when resuming an existing run. Use a new MigrationId for a genuinely new plan, not to bypass an existing target/checkpoint. The example DBA lists are intentionally empty; add verified real identities.

### RDS: share to S3

```json
{
  "SourceInstance": "SOURCE\\INSTANCE",
  "TargetType": "RDS",
  "TargetInstance": "target.example.us-east-1.rds.amazonaws.com",
  "TargetAuthentication": "Sql",
  "BackupDirectory": "\\\\FileServer\\SQLBackups\\Migration",
  "Bucket": "company-sql-migration",
  "Region": "us-east-1",
  "MigrationId": "LegacyToRds01",
  "WorkingDirectory": ".\\MigrationWork",
  "PollSeconds": 30,
  "RestoreTimeoutHours": 24,
  "PreapprovedSysadminGroups": [],
  "ReviewedSysadminLogins": [],
  "AutoMapSameNameSqlUsers": false,
  "SqlUserMappings": []
}
```

Replace example endpoints/bucket names. The target SQL password is prompted, not stored in JSON. AWS CLI credentials are configured separately. `RdsEndpoint` is a legacy fallback for TargetInstance.

### Optional user mapping

```json
"SqlUserMappings": [
  {
    "Database": "dbAS",
    "DatabaseUser": "ApplicationUser",
    "TargetLogin": "ApplicationLogin"
  }
]
```

`AutoMapSameNameSqlUsers: true` authorizes eligible same-name SQL-user remapping where source evidence exists. It is not needed for correctly preserved login SIDs. Explicit mappings are security decisions: they grant the selected login the database user's permissions. Windows mappings are reported, not automatically changed.

WorkingDirectory is relative to the JSON folder when not absolute. PollSeconds defaults to 30 (minimum 5). RestoreTimeoutHours defaults to 24. Many other SQL commands use no command timeout; a monitoring timeout is not proof an operation stopped.

## 6. Phases and execution order — latest replacement

| Phase | Behavior |
|---|---|
| `Preflight` | Source-instance login/role/permission inventory and selected-database user comparison. No target SQL changes; creates local reporting artifacts. |
| `SyncLogins` | Explicit confirmation, then missing instance login creation and supported security migration. Does not back up or restore databases. |
| `StageFull` | Source user inventory, login migration, regular full backup, verification and full restore with NORECOVERY. |
| `FullAndRecover` | Source user inventory, login migration, COPY_ONLY full backup, restore, recovery, user checks and managed-login default database updates. |
| `RecoverStaged` | Recover confirmed FULL_STAGED/DIFF_RESTORED entries, then check/repair users. Does not automatically run SyncLogins; run it first if needed. |
| `Cutover` | Refresh user inventory and login migration, capture all final differentials, restore all with NORECOVERY, then recover/check users sequentially. |
| `RepairUsers` | Recheck confirmed ONLINE entries, apply configured SQL-user mappings, and retry managed login defaults. Does not create missing logins or repeat restores. |

`RecoverStaged` and `RepairUsers` can use saved metadata without connecting to source SQL, but still require the configuration and migration state. Other phases require source and target connectivity.

### When logins are created

In StageFull, FullAndRecover and Cutover, login migration runs **before that phase's backup/restore operations**, after an instance security plan confirmation. Missing logins can exist before databases. Newly managed logins initially use master, then their original default database is applied once online. Matching login SIDs allow restored database users to map without ALTER USER.

## 7. Login migration policy and limitations

### Eligible accounts

The latest replacement inventories all source instance SQL/domain logins, not only dependencies of selected databases. It excludes recognized built-in/service/platform identities and source-machine local Windows identities. Review exclusions: name-based recognition is not an exhaustive detector of every environment-specific service/platform account.

New SQL logins preserve source SID/password hash where compatible and authorized; password-policy/expiration settings and disabled status are then applied. New Windows logins must resolve to the expected source SID. Failed verification is reported; created objects are not automatically rolled back.

Existing target SID/type matches are reused. Existing passwords are not overwritten or compared. Same-name/different-SID conflicts block the login sync before changes. Target-only logins are not deleted. Existing settings differences are reported rather than forcibly synchronized.

**Greenfield assumption:** the script does not reset or synchronize passwords on existing target logins, including passwords changed at source after staging. Plan a credential-change freeze or separately controlled reconciliation before cutover. It does not preserve password age/history, existing lockout state or force-password-change semantics. A password-expiration policy applied to a newly created login can have timing implications; validate application logins.

Password hashes stay out of ordinary reports/state. They remain sensitive credential material while processed in memory; protect execution privileges, dumps and any server-side auditing accordingly. Hash format/version checks are preliminary: successful tested login creation and authentication are required.

### Privileges and confirmation

One instance-level confirmation covers eligible login creation, non-sysadmin fixed-role grants and supported explicit permissions. No ordinary per-login or per-database approval prompt is required.

- `PreapprovedSysadminGroups`: exact domain groups that already belong to source sysadmin; preserve membership automatically on EC2 after identity validation.
- `ReviewedSysadminLogins`: explicit additional source sysadmins approved for membership preservation on EC2.
- Neither list elevates a principal that was not a source sysadmin.
- Unlisted source sysadmins may have their eligible login created, but sysadmin membership is held and reported.
- Existing target sysadmin membership is not removed.
- RDS does not allow customer sysadmin grants; these remain exceptions regardless of lists.

**Important:** CONTROL SERVER, securityadmin, IMPERSONATE and other permissions can confer powerful access. They are inventoried and, where in supported scope, included in the general security migration confirmation—not separately gated like sysadmin. Review the complete plan before proceeding.

### Supported versus follow-up security objects

The implementation attempts fixed server-role memberships and server/login-scoped GRANT, DENY and GRANT WITH GRANT OPTION. Unsupported RDS grants are reported. Custom server roles/memberships, endpoint/other permission scopes, credential-secret mappings and dependency-specific objects require separate work. Permission grantor chains and equivalent effective access are not guaranteed. Compare the final state independently.

Login-scoped permission dependencies may not yet exist during the first pass; a subsequent SyncLogins can retry them after all eligible logins are present. The tool is additive: it does not automatically revoke target permissions or memberships absent from source. A same-SID/different-name match does not imply every name-based permission dependency will be resolved automatically.

## 8. Command examples

Save the chosen script as Invoke-SqlMigration.ps1. Run from a controlled Windows session.

```powershell
# Inventory first: does not migrate logins.
.\Invoke-SqlMigration.ps1 -Phase Preflight `
    -ConfigFile .\migration-ec2.json -DatabaseNames "dbAS","AppDB"

# Optional standalone login migration (LATEST replacement only).
.\Invoke-SqlMigration.ps1 -Phase SyncLogins `
    -ConfigFile .\migration-ec2.json

# Stage selected databases; includes login sync in latest replacement.
.\Invoke-SqlMigration.ps1 -Phase StageFull `
    -ConfigFile .\migration-ec2.json -DatabaseNames "dbAS","AppDB"

# Or select all eligible online source user databases.
.\Invoke-SqlMigration.ps1 -Phase StageFull `
    -ConfigFile .\migration-ec2.json -AllDatabases `
    -ExcludeDatabases "SSISDB","ReportServer","ReportServerTempDB"

# Resume the SAME saved staging plan; omit selection switches.
.\Invoke-SqlMigration.ps1 -Phase StageFull `
    -ConfigFile .\migration-ec2.json -Resume

# After stopping source writes/jobs: final differential cutover.
.\Invoke-SqlMigration.ps1 -Phase Cutover `
    -ConfigFile .\migration-ec2.json

# Bring a confirmed staged copy online without taking another backup.
.\Invoke-SqlMigration.ps1 -Phase RecoverStaged `
    -ConfigFile .\migration-ec2.json -DatabaseNames "dbAS"

# Recheck/repair ONLINE users without repeating restores.
.\Invoke-SqlMigration.ps1 -Phase RepairUsers `
    -ConfigFile .\migration-ec2.json -DatabaseNames "dbAS"

# New full-only online validation copy: separate plan and absent target DB.
.\Invoke-SqlMigration.ps1 -Phase FullAndRecover `
    -ConfigFile .\validation-copy.json -DatabaseNames "dbAS"

# Resume that same full-only workflow.
.\Invoke-SqlMigration.ps1 -Phase FullAndRecover `
    -ConfigFile .\validation-copy.json -Resume
```

Stage resume processes the entire saved database list, not a new subset. Omit AllDatabases on resume; if DatabaseNames is supplied it must match the saved plan. Cutover/RecoverStaged/RepairUsers can select saved subsets; keep dependent databases grouped appropriately.

## 9. Production cutover and online validation copies

### Full plus differential

1. Validate source/target restore compatibility, encryption prerequisites, paths and security plan.
2. StageFull while normal source activity may continue.
3. Keep target RESTORING. Coordinate source full-backup jobs so another regular full does not reset the differential base. COPY_ONLY fulls do not reset that base.
4. Stop all source writes and modifying jobs for the selected group.
5. Run Cutover; it captures all selected final differentials, verifies recorded bases, restores all selected differentials, then recovers databases one by one.
6. Review security exceptions and validate applications before switching connections.
7. Reinstate target backups and verify a successful backup. Protect source from accidental writes.

Source write cessation is an operator responsibility, not automatically enforced. Recovery across databases is not atomic. No transaction-log/tail-log migration is implemented. No automatic application switch or rollback occurs.

### Full-only / application validation

FullAndRecover uses COPY_ONLY so a validation backup does not reset the source differential base. For a test copy, source writes may continue, but target is only the backup's recovery point. For production full-only migration, stop writes before the full backup starts.

RecoverStaged intentionally ends the pending differential restore sequence for that copy. To later perform the production cutover, use a separate staged target or a reviewed reset/fresh full restore. A new MigrationId alone does not permit overwriting an existing database. This script does not provide database-name remapping; for simultaneous same-name test/staging copies use separate target instances or reviewed tooling changes.

For RDS, coordinate snapshot constraints across full/differential restore. Verify the current AWS requirements for the actual target configuration.

## 10. Compression and SQL Server 2008

Compression detection uses source version and edition:

- SQL Server 2008 Enterprise-family editions: compression enabled.
- SQL Server 2008 Standard: NO_COMPRESSION.
- SQL Server 2008 R2 Standard and supported newer Standard versions: compression enabled.
- Unsupported/unrecognized editions: NO_COMPRESSION.

The script does not skip the backup because compression is unavailable. It does stop on real SQL backup errors. Compression can reduce share/S3 traffic but consumes CPU. No native direct-to-S3 backup path is implemented; SQL Server 2008 uses disk/share backup followed by upload for RDS.

## 11. Post-recovery user validation

A database left RESTORING cannot have ordinary user changes applied. Server logins can already exist; database repairs wait until recovery.

After script-controlled recovery:

- Save database status ONLINE before user validation.
- Verify target login SID/type mapping.
- Report missing/conflicting SQL and Windows principals.
- Apply explicit approved SQL-user mappings, or eligible same-name policy mappings.
- Verify the repaired SID and report per-user errors without undoing successful repairs.
- Exclude ordinary repair of contained, without-login, certificate, asymmetric-key and external principals; validate those separately.
- Attempt default database updates only for logins tracked as managed by the migration.

Correctly preserved SIDs are the primary solution, not mass ALTER USER. Database-user names can differ from login names without being orphaned. A missing direct Windows login may be legitimate when group access exists; the script does not expand AD membership or test effective access.

`RepairUsers` requires a confirmed ONLINE checkpoint in the saved plan. It does not adopt arbitrary/manual recoveries or create missing logins. Use SyncLogins for missing eligible logins, then RepairUsers. The latest replacement reports matched disabled accounts without enabling them; verify that disabled state matches your intended source behavior.

## 12. Checkpoints, resume and graceful handling

| Checkpoint | Intended handling |
|---|---|
| PLANNED | Start backup; refuse an already existing planned backup file |
| FULL_BACKUP_RUNNING | Check for active operations and a completed verified backup before offering reuse |
| FULL_BACKED_UP | Verify and reuse backup; continue transport/restore |
| FULL_UPLOAD_RUNNING | Re-upload recorded backup/key |
| FULL_UPLOADED | Continue RDS restore |
| FULL_SUBMITTING / FULL_RUNNING | Reconcile; monitor validated existing RDS task, or retry EC2 only if target absent, no operation active, backup valid and operator confirms |
| FULL_STAGED | Require actual RESTORING, then skip completed full staging |
| DIFF_* / uncertain RECOVER_* | No general automatic cutover/recovery resume; DBA reconciliation required |
| ONLINE | Verify actual ONLINE; FullAndRecover/RecoverStaged can rerun user checks; RepairUsers is the dedicated security retry |

RESTORING alone does not prove a full restore completed. Never change FULL_RUNNING to FULL_STAGED based only on database state. Inspect restore history, SQL logs, active requests and RDS task outcomes. Existing physical files are not automatically deleted, even if the database is absent.

Do not delete state or create a new MigrationId merely to bypass an error. Configuration identity settings must match saved state exactly. A per-state file lock prevents concurrent copies using that same state file; it does not prevent unrelated tools or runs with different state locations from touching the same target.

Login retries are reconciled from target inventory and managed-login intent. They do not automatically roll back partially created logins or reapply an existing password. Source credential changes after staging require separately controlled reconciliation.

A security exception can end the run with an error even when databases are ONLINE. Read the report/checkpoints before deciding what to repeat. Some unsupported/security-review findings will persist until deliberately resolved outside the automated scope.

## 13. Reports and protected artifacts

Latest replacement:

- `<MigrationId>-state.json`: workflow, backup references, LSN/GUID checkpoints, source user inventory, managed login intent/default metadata and separate security status. No password hashes.
- `<MigrationId>-state.json.previous`: previous checkpoint.
- Timestamped state backups before selected resume/login/plan operations.
- `<MigrationId>-timings.csv`: backup/restore and other timed steps; login work is primarily in the security report/transcript.
- `<MigrationId>-<Phase>-<RunId>-Security.csv`: consolidated columns Timestamp, Phase, Scope, Principal, Finding, Result, Details.
- `<MigrationId>-<Phase>-<RunId>.log`: transcript.
- A `.lock` file: an inactive leftover file is not itself an active lock.

The attached older script uses a different, database-user-oriented Security.csv schema and does not have instance ManagedLogins/LoginMetadata/InstanceSecurityStatus fields. Do not mix report schemas without checking versions.

Protect backups, configuration, state, reports and logs with appropriate access controls. Reports contain security identities and topology even when they contain no secrets. Retention and deletion are operational tasks; the script does not automatically clean up backups or S3 objects.

## 14. Troubleshooting

| Symptom | Action |
|---|---|
| JSON unrecognized escape sequence | Escape instance/path backslashes correctly; do not change SQL names themselves |
| SqlServer module missing / Invoke-Sqlcmd error | Confirm you are running the replacement .NET script, not an older file |
| Unsupported DataSource keyword | Replacement uses explicit connection-string keywords such as Data Source; confirm the correct version |
| Untrusted domain / SSPI 0x8009030C | Diagnose Windows authentication from runner to target using SQL/Windows logs; local Windows/SQL success does not prove remote authentication works |
| Password needed for Windows authentication | This version does not implement Windows-password fallback. Target Sql mode means a SQL login, not a domain password |
| File exists for you but FILELISTONLY fails | Check exact generated filename and target SQL service/computer account's share/NTFS access; OS error 2 means file not found and should not automatically be assumed permissions |
| Target login name/SID conflict | Review greenfield assumption; do not drop/replace login blindly |
| SQL password-hash transfer fails | Check source visibility privileges, supported hash format and target creation privileges/version; do not print hashes for troubleshooting |
| RDS role/permission grant fails | Review managed-service restrictions and supported alternatives; no silent sysadmin substitution |
| State already exists | Resume same saved workflow/configuration; do not delete the state |
| ONLINE with security findings | Resolve eligible logins using SyncLogins, then rerun RepairUsers; do not repeat restores |
| Restore/recovery timed out | Inspect actual running operations before submitting another request |

## 15. Handover checklist

- [ ] Correct script/version/configuration verified and backed up.
- [ ] Exact restore upgrade path and features validated.
- [ ] Keys/certificates and special dependencies handled.
- [ ] Share access tested through SQL Server, not only Explorer.
- [ ] Instance login plan, exclusions and highly privileged grants reviewed.
- [ ] DBA preapproval identities verified; RDS privilege exceptions recorded.
- [ ] Password changes after staging reconciled through a controlled process.
- [ ] Default databases and intentional disabled states verified.
- [ ] All selected database restores/recoveries confirmed complete.
- [ ] User mappings and unresolved Windows-group findings reviewed.
- [ ] Application credentials and effective authorization tested independently.
- [ ] Consistency checks and business validation completed as appropriate.
- [ ] Jobs, linked servers, credentials, SSIS/SSRS and other external dependencies validated.
- [ ] Backup coverage enabled and successful backup verified.
- [ ] Source protected against accidental writes; rollback decision documented.

**No script completion message replaces application access testing or a reviewed migration acceptance decision.**
