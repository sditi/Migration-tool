#requires -Version 5.1

[CmdletBinding()]
param(
    [string]$InputScript =
        "D:\Database_Migration\Invoke-sqlMigration.ps1",

    [string]$OutputScript =
        "D:\Database_Migration\Invoke-sqlMigration-SecurityUpdated.ps1"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

if (-not (Test-Path -LiteralPath $InputScript -PathType Leaf)) {
    throw "Input script not found: $InputScript"
}

if (
    [IO.Path]::GetFullPath($InputScript) -ieq
    [IO.Path]::GetFullPath($OutputScript)
) {
    throw "Use a different output filename. The original must remain intact."
}

if (Test-Path -LiteralPath $OutputScript) {
    throw "Output already exists. Rename it before rerunning: $OutputScript"
}

$Text = Get-Content -LiteralPath $InputScript -Raw

if ($Text.Contains("# DATABASE SECURITY RECONCILIATION V1")) {
    throw "This update is already present."
}

function Replace-One {
    param(
        [string]$Pattern,
        [string]$Replacement,
        [string]$Description
    )

    $Regex = [regex]::new($Pattern)

    if ($Regex.Matches($script:Text).Count -ne 1) {
        throw (
            "Could not uniquely locate: $Description. " +
            "No output file has been written."
        )
    }

    $LiteralReplacement = $Replacement

    $script:Text = $Regex.Replace(
        $script:Text,
        [System.Text.RegularExpressions.MatchEvaluator]{
            param($Match)
            return $LiteralReplacement
        },
        1
    )
}

# The supplied attachment is missing the closing brace
# for its final catch block.
$MissingBracePattern = '(?m)^    throw\r?\nfinally \{'

if ([regex]::Matches($Text, $MissingBracePattern).Count -eq 1) {
    Replace-One `
        -Pattern $MissingBracePattern `
        -Replacement "    throw`r`n}`r`nfinally {" `
        -Description "final catch/finally boundary"
}

# Preserve the existing post-recovery implementation.
# A wrapper below will run it and then reconcile security.
Replace-One `
    -Pattern 'function Invoke-PostRecoverySecurity \{' `
    -Replacement 'function Invoke-LegacyPostRecoverySecurity {' `
    -Description "post-recovery security function"

# Capture the baseline immediately before starting a new full backup.
Replace-One `
    -Pattern '\$Entry\.Status="FULL_BACKUP_RUNNING"\r?\n[ \t]*Save-State' `
    -Replacement @'
Set-DatabaseSecurityBaseline -Entry $Entry -Reason "BeforeFullBackup"
        $Entry.Status="FULL_BACKUP_RUNNING"
        Save-State
'@ `
    -Description "full-backup checkpoint"

# Detect security changes during the full backup.
Replace-One `
    -Pattern '(?m)^        Assert-FullBackup \$Entry\r?\n        \$Entry\.Status="FULL_BACKED_UP"' `
    -Replacement @'
        Assert-DatabaseSecurityBaselineStable -Entry $Entry
        Assert-FullBackup $Entry
        $Entry.Status="FULL_BACKED_UP"
'@ `
    -Description "completed full-backup verification"

# Capture the final source baseline before each differential backup.
Replace-One `
    -Pattern '\$e\.Status="DIFF_BACKUP_RUNNING"; Save-State' `
    -Replacement @'
Set-DatabaseSecurityBaseline -Entry $e -Reason "BeforeDifferentialBackup"
                $e.Status="DIFF_BACKUP_RUNNING"; Save-State
'@ `
    -Description "differential-backup checkpoint"

Replace-One `
    -Pattern '(?m)^                Assert-File \$e\.DiffReadPath' `
    -Replacement @'
                Assert-DatabaseSecurityBaselineStable -Entry $e
                Assert-File $e.DiffReadPath
'@ `
    -Description "completed differential-backup verification"

$Extension = @'

# DATABASE SECURITY RECONCILIATION V1
#
# Catalog comparison is not an effective-access test.
# No password hashes or credential secrets are stored here.

function Get-DatabaseSecurityCatalog {
    param(
        [ValidateSet("Source","Target")]
        [string]$Side,

        [string]$Database
    )

    $DatabaseId = Sql-Identifier $Database

    # Return semantic securable names, rather than relying on
    # matching source/target object IDs for supported scopes.
    return @(Invoke-Sql $Side @"
USE $DatabaseId;

IF ISNULL(IS_SRVROLEMEMBER(N'sysadmin'),0) <> 1
AND ISNULL(IS_MEMBER(N'db_owner'),0) <> 1
AND ISNULL(
    HAS_PERMS_BY_NAME(DB_NAME(),N'DATABASE',N'CONTROL'),0
) <> 1
BEGIN
    RAISERROR(
        'Complete security reconciliation requires CONTROL on the database, db_owner, or sysadmin.',
        16,1
    );
    RETURN;
END;

SELECT
    N'User' AS Category,
    p.name AS Name,
    CONVERT(nvarchar(128),p.type) AS Parent,
    CONVERT(nvarchar(4000),CONVERT(varchar(172),p.sid,1)) AS D1,
    CONVERT(nvarchar(4000),p.default_schema_name) AS D2,
    CAST(NULL AS nvarchar(4000)) AS D3,
    CAST(NULL AS nvarchar(4000)) AS D4,
    CAST(NULL AS nvarchar(4000)) AS D5,
    CAST(NULL AS nvarchar(4000)) AS D6
FROM sys.database_principals p
WHERE p.principal_id > 4
  AND p.type <> 'R'

UNION ALL

SELECT
    N'Role',
    p.name,
    N'',
    CONVERT(nvarchar(4000),USER_NAME(p.owning_principal_id)),
    CONVERT(nvarchar(4000),p.is_fixed_role),
    NULL,NULL,NULL,NULL
FROM sys.database_principals p
WHERE p.type='R'

UNION ALL

SELECT
    N'Membership',
    r.name,
    m.name,
    NULL,NULL,NULL,NULL,NULL,NULL
FROM sys.database_role_members rm
JOIN sys.database_principals r
    ON r.principal_id=rm.role_principal_id
JOIN sys.database_principals m
    ON m.principal_id=rm.member_principal_id

UNION ALL

SELECT
    N'Permission',
    USER_NAME(p.grantee_principal_id),
    p.class_desc,
    CONVERT(nvarchar(4000),
        CASE
            WHEN p.class=0 THEN N''
            WHEN p.class=1 AND p.major_id>0 THEN
                N'OBJECT::'
                +QUOTENAME(OBJECT_SCHEMA_NAME(p.major_id))
                +N'.'+QUOTENAME(OBJECT_NAME(p.major_id))
            WHEN p.class=3 THEN
                N'SCHEMA::'+QUOTENAME(SCHEMA_NAME(p.major_id))
            WHEN p.class=4 THEN
                N'DATABASE_PRINCIPAL::'
                +QUOTENAME(USER_NAME(p.major_id))
            ELSE
                p.class_desc+N':'
                +CONVERT(nvarchar(20),p.major_id)+N':'
                +CONVERT(nvarchar(20),p.minor_id)
        END
    ),
    CONVERT(nvarchar(4000),
        CASE WHEN p.class=1 AND p.minor_id>0
             THEN COL_NAME(p.major_id,p.minor_id)
             ELSE N'' END
    ),
    CONVERT(nvarchar(4000),p.permission_name),
    CONVERT(nvarchar(4000),p.state),
    CONVERT(nvarchar(4000),USER_NAME(p.grantor_principal_id)),
    CONVERT(nvarchar(4000),
        CASE
            WHEN p.class=0 THEN N'1'
            WHEN p.class=1 AND p.major_id>0
                 AND OBJECT_NAME(p.major_id) IS NOT NULL
                 AND (
                     p.minor_id=0
                     OR COL_NAME(p.major_id,p.minor_id) IS NOT NULL
                 )
                THEN N'1'
            WHEN p.class=3
                 AND SCHEMA_NAME(p.major_id) IS NOT NULL
                THEN N'1'
            ELSE N'0'
        END
    )
FROM sys.database_permissions p

UNION ALL

SELECT
    N'Ownership',N'database',N'DATABASE',
    CONVERT(nvarchar(4000),CONVERT(varchar(172),owner_sid,1)),
    NULL,NULL,NULL,NULL,NULL
FROM sys.databases
WHERE database_id=DB_ID()

UNION ALL

SELECT
    N'Ownership',s.name,N'SCHEMA',
    CONVERT(nvarchar(4000),USER_NAME(s.principal_id)),
    NULL,NULL,NULL,NULL,NULL
FROM sys.schemas s

UNION ALL

SELECT
    N'Ownership',
    QUOTENAME(SCHEMA_NAME(o.schema_id))+N'.'+QUOTENAME(o.name),
    N'OBJECT',
    CONVERT(nvarchar(4000),USER_NAME(o.principal_id)),
    NULL,NULL,NULL,NULL,NULL
FROM sys.objects o
WHERE o.is_ms_shipped=0
  AND o.principal_id IS NOT NULL;
"@)
}

function Get-SecurityCatalogKey {
    param($Row)

    # Permission state and grantor are compared separately.
    $Parts = @(
        [string]$Row.Category,
        [string]$Row.Name,
        [string]$Row.Parent
    )

    if ($Row.Category -eq "Permission") {
        $Parts += @(
            [string]$Row.D1,
            [string]$Row.D2,
            [string]$Row.D3
        )
    }

    return ConvertTo-Json -InputObject $Parts -Compress
}

function Get-SecurityCatalogValue {
    param($Row)

    return ConvertTo-Json -InputObject @(
        [string]$Row.D1,
        [string]$Row.D2,
        [string]$Row.D3,
        [string]$Row.D4,
        [string]$Row.D5,
        [string]$Row.D6
    ) -Compress
}

function New-SecurityCatalogIndex {
    param([object[]]$Rows)

    $Index = New-Object `
        'System.Collections.Generic.Dictionary[string,object]' `
        ([System.StringComparer]::Ordinal)

    foreach ($Row in $Rows) {
        $Key = Get-SecurityCatalogKey $Row

        if ($Index.ContainsKey($Key)) {
            throw "Duplicate security catalog key; comparison is unsafe."
        }

        $Index.Add($Key,$Row)
    }

    # Prevent enumeration of the dictionary on return.
    return ,$Index
}

function Set-DatabaseSecurityBaseline {
    param(
        $Entry,
        [string]$Reason
    )

    $Rows = @(Get-DatabaseSecurityCatalog `
        -Side Source -Database $Entry.Database)

    Set-Property $Entry DatabaseSecurityBaseline (
        [PSCustomObject]@{
            Version = 1
            Captured = (Get-Date).ToString("o")
            SourceInstance = $SourceInstance
            SourceDatabase = $Entry.Database
            Reason = $Reason
            StableAcrossBackup = $false
            Rows = $Rows
        }
    )

    Set-Property $Entry SecurityReconciliationStatus "BaselineCaptured"
    Save-State

    Report $Entry.Database "" SecurityBaseline Captured `
        "$Reason; catalog rows=$($Rows.Count)"
}

function Assert-DatabaseSecurityBaselineStable {
    param($Entry)

    $Baseline = $Entry.DatabaseSecurityBaseline

    $Before = @(
        foreach ($Row in @($Baseline.Rows)) {
            (Get-SecurityCatalogKey $Row) + "`t" +
                (Get-SecurityCatalogValue $Row)
        }
    )

    $After = @(
        foreach ($Row in @(
            Get-DatabaseSecurityCatalog Source $Entry.Database
        )) {
            (Get-SecurityCatalogKey $Row) + "`t" +
                (Get-SecurityCatalogValue $Row)
        }
    )

    $Difference = @(
        Compare-Object `
            -ReferenceObject $Before `
            -DifferenceObject $After `
            -CaseSensitive
    )

    if ($Difference.Count -gt 0) {
        $Baseline.StableAcrossBackup = $false

        Set-Property $Entry SecurityReconciliationStatus `
            "SourceSecurityChangedDuringBackup"

        Save-State

        throw (
            "Source security changed during the backup of " +
            "'$($Entry.Database)'. Do not treat this baseline " +
            "as the backup's verified security baseline. " +
            "Freeze security changes and reconcile before continuing."
        )
    }

    $Baseline.StableAcrossBackup = $true
    Save-State
}

function Test-SecurityPrincipalIdentity {
    param(
        [string]$Name,
        $SourceIndex,
        $TargetIndex
    )

    # Built-in principals are represented separately by catalog
    # memberships/permissions and ownership checks.
    if ($Name -in @("dbo","guest","INFORMATION_SCHEMA","sys","public")) {
        return $true
    }

    $SourceUsers = @(
        $SourceIndex.Values |
            Where-Object {
                $_.Category -eq "User" -and
                [string]$_.Name -ceq $Name
            }
    )

    if ($SourceUsers.Count -eq 1) {
        $Key = Get-SecurityCatalogKey $SourceUsers[0]

        if (-not $TargetIndex.ContainsKey($Key)) {
            return $false
        }

        # Never grant permissions to a different identity merely
        # because its database-user name matches.
        return (
            [string]$TargetIndex[$Key].D1 -ceq
            [string]$SourceUsers[0].D1
        )
    }

    $SourceRoles = @(
        $SourceIndex.Values |
            Where-Object {
                $_.Category -eq "Role" -and
                [string]$_.Name -ceq $Name
            }
    )

    if ($SourceRoles.Count -eq 1) {
        $Key = Get-SecurityCatalogKey $SourceRoles[0]
        return $TargetIndex.ContainsKey($Key)
    }

    return $false
}

function Test-RdsPolicyAddition {
    param($Row)

    if ($TargetType -ne "RDS") {
        return $false
    }

    if (
        $Row.Category -eq "Membership" -and
        $Row.Name -eq "db_owner" -and
        $Row.Parent -in $PreapprovedGroups
    ) {
        return $true
    }

    if (
        $Row.Category -eq "User" -and
        $Row.Parent -eq "G" -and
        $Row.Name -in $PreapprovedGroups
    ) {
        return $true
    }

    return $false
}

function Invoke-DatabaseSecurityReconciliation {
    param($Entry)

    $Problem = $false
    $Database = [string]$Entry.Database

    try {
        $BaselineProperty = (
            $Entry.PSObject.Properties["DatabaseSecurityBaseline"]
        )

        if ($null -eq $BaselineProperty) {
            # Existing migration states predate this feature.
            # Do not silently pretend a new snapshot describes
            # the already-restored backup.
            Confirm-Step @"
No saved database-security baseline exists for $Database.

Capture its CURRENT SOURCE security as a reconciliation reference?

This is not proof of what existed when the earlier backup was taken.
Approved missing memberships/grants may be applied from this reference.
Keep source security changes frozen during this operation.
"@

            Set-DatabaseSecurityBaseline `
                -Entry $Entry `
                -Reason "LiveSourceReferenceForExistingRestore"
        }

        $Baseline = $Entry.DatabaseSecurityBaseline

        if (
            $Baseline.SourceInstance -cne $SourceInstance -or
            $Baseline.SourceDatabase -cne $Database
        ) {
            throw "Saved security baseline belongs to a different source."
        }

        $IsLiveReference = (
            $Baseline.Reason -eq
            "LiveSourceReferenceForExistingRestore"
        )

        if (
            -not $IsLiveReference -and
            -not $Baseline.StableAcrossBackup
        ) {
            throw (
                "The saved security baseline was not verified stable " +
                "across its backup. Manual reconciliation is required."
            )
        }

        $SourceIndex = New-SecurityCatalogIndex @($Baseline.Rows)

        $TargetIndex = New-SecurityCatalogIndex @(
            Get-DatabaseSecurityCatalog Target $Database
        )

        $DatabaseId = Sql-Identifier $Database

        # Repair only missing memberships/permissions.
        # Missing users, roles and ownership are not guessed.
        foreach ($Row in @($Baseline.Rows)) {
            $Key = Get-SecurityCatalogKey $Row

            if ($TargetIndex.ContainsKey($Key)) {
                continue
            }

            try {
                if ($Row.Category -eq "Membership") {
                    $RoleKey = Get-SecurityCatalogKey (
                        [PSCustomObject]@{
                            Category = "Role"
                            Name = [string]$Row.Name
                            Parent = ""
                        }
                    )

                    if (-not $TargetIndex.ContainsKey($RoleKey)) {
                        throw "Target database role is missing."
                    }

                    if (-not (
                        Test-SecurityPrincipalIdentity `
                            -Name $Row.Parent `
                            -SourceIndex $SourceIndex `
                            -TargetIndex $TargetIndex
                    )) {
                        throw "Member identity is missing or differs."
                    }

                    $RoleLiteral = Sql-Literal ([string]$Row.Name)
                    $MemberLiteral = Sql-Literal ([string]$Row.Parent)

                    Invoke-Sql Target @"
USE $DatabaseId;
EXEC sys.sp_addrolemember
    @rolename=$RoleLiteral,
    @membername=$MemberLiteral;
"@ | Out-Null

                    Report $Database $Row.Parent `
                        DatabaseRoleMembership Reapplied `
                        "Role=$($Row.Name)"
                }
                elseif ($Row.Category -eq "Permission") {
                    if (
                        $Row.D6 -ne "1" -or
                        $Row.D4 -notin @("G","W","D")
                    ) {
                        throw (
                            "Permission scope/state requires a reviewed " +
                            "specialized migration; not automatically replayed."
                        )
                    }

                    if (-not (
                        Test-SecurityPrincipalIdentity `
                            -Name $Row.Name `
                            -SourceIndex $SourceIndex `
                            -TargetIndex $TargetIndex
                    )) {
                        throw "Grantee identity is missing or differs."
                    }

                    $Permission = [string]$Row.D3

                    if ($Permission -notmatch '^[A-Z0-9_ ]+$') {
                        throw "Unexpected permission-name format."
                    }

                    $Verb = "GRANT"
                    $Suffix = ""

                    if ($Row.D4 -eq "D") {
                        $Verb = "DENY"
                    }

                    if ($Row.D4 -eq "W") {
                        $Suffix = " WITH GRANT OPTION"
                    }

                    $Scope = ""

                    if ($Row.D1) {
                        $Scope = " ON " + [string]$Row.D1
                    }

                    if ($Row.D2) {
                        $Scope += " (" +
                            (Sql-Identifier ([string]$Row.D2)) + ")"
                    }

                    $Grantee = Sql-Identifier ([string]$Row.Name)

                    Invoke-Sql Target (
                        "USE $DatabaseId; " +
                        "$Verb $Permission$Scope TO $Grantee$Suffix;"
                    ) | Out-Null

                    Report $Database $Row.Name `
                        DatabasePermission Reapplied `
                        (
                            "$Verb $Permission$Scope$Suffix. " +
                            "Grantor is checked separately after replay."
                        )
                }
            }
            catch {
                $Problem = $true

                Report $Database $Row.Name `
                    DatabaseSecurityRepair ReviewRequired `
                    (
                        "$($Row.Category): " +
                        $_.Exception.Message
                    )
            }
        }

        # Always re-read after repairs.
        $TargetIndex = New-SecurityCatalogIndex @(
            Get-DatabaseSecurityCatalog Target $Database
        )

        foreach ($Row in @($Baseline.Rows)) {
            $Key = Get-SecurityCatalogKey $Row

            if (-not $TargetIndex.ContainsKey($Key)) {
                $Problem = $true

                Report $Database $Row.Name `
                    DatabaseSecurityComparison MissingOnTarget `
                    (
                        "$($Row.Category); parent=$($Row.Parent); " +
                        "scope=$($Row.D1); permission=$($Row.D3)"
                    )

                continue
            }

            $TargetRow = $TargetIndex[$Key]

            if (
                (Get-SecurityCatalogValue $Row) -cne
                (Get-SecurityCatalogValue $TargetRow)
            ) {
                $Problem = $true

                Report $Database $Row.Name `
                    DatabaseSecurityComparison Different `
                    (
                        "$($Row.Category); parent=$($Row.Parent); " +
                        "source=" + (Get-SecurityCatalogValue $Row) +
                        "; target=" + (Get-SecurityCatalogValue $TargetRow)
                    )
            }
            else {
                Report $Database $Row.Name `
                    DatabaseSecurityComparison Matched `
                    (
                        "$($Row.Category); parent=$($Row.Parent); " +
                        "scope=$($Row.D1); permission=$($Row.D3)"
                    )
            }

            if (
                $Row.Category -eq "Permission" -and
                $Row.D6 -ne "1"
            ) {
                # Specialized IDs may not be portable, even if they
                # happen to match after restore. Do not certify them.
                $Problem = $true

                Report $Database $Row.Name `
                    SpecializedPermissionScope ReviewRequired `
                    (
                        "Scope=$($Row.Parent); reference=$($Row.D1). " +
                        "Requires semantic/dependency validation."
                    )
            }
        }

        foreach ($TargetRow in @($TargetIndex.Values)) {
            $Key = Get-SecurityCatalogKey $TargetRow

            if ($SourceIndex.ContainsKey($Key)) {
                continue
            }

            if (Test-RdsPolicyAddition $TargetRow) {
                Report $Database $TargetRow.Name `
                    DatabaseSecurityComparison PolicyAddition `
                    (
                        "Configured RDS DBA profile: " +
                        "$($TargetRow.Category); parent=$($TargetRow.Parent)"
                    )

                continue
            }

            $Problem = $true

            Report $Database $TargetRow.Name `
                DatabaseSecurityComparison AdditionalOnTarget `
                (
                    "$($TargetRow.Category); parent=$($TargetRow.Parent); " +
                    "scope=$($TargetRow.D1). Not removed automatically."
                )
        }

        if ($Problem) {
            Set-Property $Entry SecurityReconciliationStatus `
                "ReviewRequired"

            $Entry.SecurityStatus = "ReviewRequired"
            $script:SecurityProblem = $true
        }
        else {
            $Status = "DatabaseCatalogMatched"

            if ($IsLiveReference) {
                $Status = "MatchedCurrentSourceReference"
            }

            Set-Property $Entry SecurityReconciliationStatus $Status
        }
    }
    catch {
        Set-Property $Entry SecurityReconciliationStatus "Error"
        $Entry.SecurityStatus = "ReviewRequired"
        $script:SecurityProblem = $true

        Report $Database "" DatabaseSecurityReconciliation Error `
            $_.Exception.Message
    }

    Save-State
}

function Invoke-PostRecoverySecurity {
    param($Entry)

    Confirm-Step @"
Validate and reconcile database security for $($Entry.Database)?

This runs the existing mapping/RDS DBA checks, then compares the saved
source catalog with the target.

Missing supported memberships and permissions may be restored.
Extra target access, identity conflicts, ownership differences,
grantor differences and specialized scopes are reported, not concealed.

Keep applications disconnected until findings are reviewed.
"@

    # Preserve the supplied script's mapping fixes, login defaults,
    # and RDS database DBA-group profile.
    Invoke-LegacyPostRecoverySecurity -Entry $Entry

    Invoke-Timed $Entry.Database "Database security reconciliation" {
        Invoke-DatabaseSecurityReconciliation -Entry $Entry
    }

    Write-Host (
        "[$($Entry.Database)] Security reconciliation: " +
        $Entry.SecurityReconciliationStatus
    )
}

'@

Replace-One `
    -Pattern '(?m)^# ---------------- MAIN ----------------' `
    -Replacement ($Extension + "`r`n# ---------------- MAIN ----------------") `
    -Description "MAIN section"

# Include the additional status in the final database table.
$OldSelection = (
    "Select-Object Database,Status,SecurityStatus,LastTaskId"
)

$NewSelection = (
    "Select-Object Database,Status,SecurityStatus," +
    "SecurityReconciliationStatus,LastTaskId"
)

$Text = $Text.Replace($OldSelection,$NewSelection)

# Parse the complete resulting script before writing anything.
$Tokens = $null
$ParseErrors = $null

[System.Management.Automation.Language.Parser]::ParseInput(
    $Text,
    [ref]$Tokens,
    [ref]$ParseErrors
) | Out-Null

if (@($ParseErrors).Count -gt 0) {
    $ParseErrors |
        Select-Object Message,
            @{Name="Line";Expression={$_.Extent.StartLineNumber}},
            @{Name="Text";Expression={$_.Extent.Text}} |
        Format-Table -Wrap |
        Out-Host

    throw "Updated script did not pass syntax validation. No file written."
}

Set-Content -LiteralPath $OutputScript -Value $Text -Encoding UTF8

Write-Host "`nUpdated script created:" -ForegroundColor Green
Write-Host $OutputScript
Write-Host "Original script was not changed."
Write-Host "PowerShell parsing passed; migration/SQL behavior is not runtime-tested."
Write-Host "No SQL connections, backups, restores or permission changes were executed."