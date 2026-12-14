#requires -Version 5.1
[CmdletBinding(DefaultParameterSetName="Selected")]
param(
    [Parameter(Mandatory=$true)]
    [ValidateSet(
        "Preflight","SyncLogins","StageFull","FullAndRecover",
        "RecoverStaged","Cutover","RepairUsers"
    )]
    [string]$Phase,

    [Parameter(Mandatory=$true)]
    [string]$ConfigFile,

    [switch]$Resume,

    [Parameter(ParameterSetName="Selected")]
    [string[]]$DatabaseNames,

    [Parameter(Mandatory=$true,ParameterSetName="All")]
    [switch]$AllDatabases,

    [Parameter(ParameterSetName="All")]
    [string[]]$ExcludeDatabases=@()
)

Set-StrictMode -Version Latest
$ErrorActionPreference="Stop"
Add-Type -AssemblyName System.Data

# ---------------- CONFIGURATION ----------------

function Get-Setting {
    param([string]$Name,[object]$Default=$null,[switch]$Required)
    $p=$Config.PSObject.Properties[$Name]
    if ($null -eq $p -or $null -eq $p.Value -or
        [string]::IsNullOrWhiteSpace([string]$p.Value)) {
        if ($Required) { throw "Missing configuration: $Name" }
        return $Default
    }
    return $p.Value
}

function Set-Property {
    param($Object,[string]$Name,$Value)
    $Object | Add-Member NoteProperty $Name $Value -Force
}

function Join-StoragePath {
    param([string]$Directory,[string]$FileName)
    return $Directory.TrimEnd('\')+"\"+$FileName
}

function Resolve-StoragePath {
    param([string]$Path,[string]$Name,[switch]$RequireUNC)
    $v=[Environment]::ExpandEnvironmentVariables($Path)
    if ($v -match '^\\\\[^\\]+\\[^\\]+(?:\\.*)?$') {
        return $v.TrimEnd('\')
    }
    if ($v -notmatch '^[A-Za-z]:\\') {
        throw "$Name must be an absolute Windows path or UNC."
    }

    $letter=$v.Substring(0,1)
    $device=$v.Substring(0,2)
    $tail=$v.Substring(3)
    $root=$null
    $drive=Get-PSDrive -Name $letter -PSProvider FileSystem `
        -ErrorAction SilentlyContinue

    if ($null -ne $drive) {
        $display=$drive.PSObject.Properties["DisplayRoot"]
        if ($null -ne $display -and [string]$display.Value -like '\\*') {
            $root=[string]$display.Value
        } elseif ([string]$drive.Root -like '\\*') {
            $root=[string]$drive.Root
        }
    }

    if (-not $root) {
        $disk=Get-CimInstance Win32_LogicalDisk `
            -Filter "DeviceID='$device'" -ErrorAction Stop
        if ($null -ne $disk -and [int]$disk.DriveType -eq 4) {
            $root=[string]$disk.ProviderName
            if (-not $root) { throw "Use the UNC path for $Name." }
        }
    }

    if ($root) {
        if ($tail) { return $root.TrimEnd('\')+"\"+$tail.TrimEnd('\') }
        return $root.TrimEnd('\')
    }

    if ($null -ne $drive -and [string]$drive.Root -ine "$device\") {
        throw "$Name uses a PowerShell drive alias. Use its real path."
    }
    if ($RequireUNC) { throw "$Name must resolve to a UNC share." }
    if ($v.Length -gt 3) { return $v.TrimEnd('\') }
    return $v
}

if (-not (Test-Path -LiteralPath $ConfigFile -PathType Leaf)) {
    throw "Configuration not found: $ConfigFile"
}
$ConfigPath=(Resolve-Path -LiteralPath $ConfigFile).ProviderPath
try {
    $Config=Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
} catch {
    throw "Cannot read JSON: $($_.Exception.Message)"
}

$SourceInstance=[string](Get-Setting SourceInstance -Required)
$TargetType=([string](Get-Setting TargetType -Required)).ToUpperInvariant()
if ($TargetType -notin @("EC2","RDS")) { throw "Invalid TargetType." }

$TargetInstance=[string](Get-Setting TargetInstance "")
if (-not $TargetInstance -and $TargetType -eq "RDS") {
    $TargetInstance=[string](Get-Setting RdsEndpoint -Required)
}
if (-not $TargetInstance) { throw "TargetInstance is required." }

$defaultAuth="Windows"
if ($TargetType -eq "RDS") { $defaultAuth="Sql" }
$TargetAuthentication=(
    [string](Get-Setting TargetAuthentication $defaultAuth)
).ToUpperInvariant()

if ($TargetAuthentication -notin @("WINDOWS","SQL")) {
    throw "TargetAuthentication must be Windows or Sql."
}
if ($TargetType -eq "RDS" -and $TargetAuthentication -ne "SQL") {
    throw "This implementation uses SQL authentication for RDS."
}

$BackupDirectory=Resolve-StoragePath `
    ([string](Get-Setting BackupDirectory -Required)) BackupDirectory
$BackupReadDirectory=Resolve-StoragePath `
    ([string](Get-Setting BackupReadDirectory $BackupDirectory)) `
    BackupReadDirectory

$TargetBackupDirectory=""
$TargetDataDirectory=""
$TargetLogDirectory=""
$Bucket=""
$Region=""

if ($TargetType -eq "EC2") {
    $TargetBackupDirectory=Resolve-StoragePath `
        ([string](Get-Setting TargetBackupDirectory $BackupDirectory)) `
        TargetBackupDirectory -RequireUNC
    $TargetDataDirectory=[string](Get-Setting TargetDataDirectory -Required)
    $TargetLogDirectory=[string](Get-Setting TargetLogDirectory -Required)
    foreach ($v in @($TargetDataDirectory,$TargetLogDirectory)) {
        if ($v -notmatch '^[A-Za-z]:\\') {
            throw "Target data/log paths must be target-local absolute paths."
        }
    }
} else {
    $Bucket=[string](Get-Setting Bucket -Required)
    $Region=[string](Get-Setting Region -Required)
    if ($Bucket -match '[/\\:]') { throw "Use a bucket name, not a URI." }
}

$MigrationId=[string](Get-Setting MigrationId -Required)
if ($MigrationId -notmatch '^[A-Za-z0-9_-]+$') {
    throw "Invalid MigrationId."
}
$WorkingDirectory=[string](Get-Setting WorkingDirectory -Required)
if (-not [IO.Path]::IsPathRooted($WorkingDirectory)) {
    $WorkingDirectory=[IO.Path]::Combine(
        (Split-Path -Parent $ConfigPath),$WorkingDirectory
    )
}
$WorkingDirectory=[IO.Path]::GetFullPath($WorkingDirectory)
New-Item -ItemType Directory -Path $WorkingDirectory -Force | Out-Null

$PollSeconds=5
$hours=0
if (-not [int]::TryParse(
    [string](Get-Setting PollSeconds 30),[ref]$PollSeconds
) -or $PollSeconds -lt 5) { throw "Invalid PollSeconds." }

if (-not [int]::TryParse(
    [string](Get-Setting RestoreTimeoutHours 24),[ref]$hours
) -or $hours -lt 1 -or ([long]$hours*3600) -gt [int]::MaxValue) {
    throw "Invalid RestoreTimeoutHours."
}
$RestoreTimeoutSeconds=[int]([long]$hours*3600)

$AutoMap=Get-Setting AutoMapSameNameSqlUsers $false
if ($AutoMap -isnot [bool]) { throw "AutoMapSameNameSqlUsers must be boolean." }

$Mappings=@(Get-Setting SqlUserMappings @())
$PreapprovedGroups=@(Get-Setting PreapprovedSysadminGroups @())
$ReviewedSysadmins=@(Get-Setting ReviewedSysadminLogins @())

foreach ($m in $Mappings) {
    foreach ($n in @("Database","DatabaseUser","TargetLogin")) {
        $p=$m.PSObject.Properties[$n]
        if ($null -eq $p -or -not [string]$p.Value) {
            throw "Every SqlUserMappings entry needs $n."
        }
    }
}
foreach ($n in @($PreapprovedGroups+$ReviewedSysadmins)) {
    if ([string]::IsNullOrWhiteSpace([string]$n)) {
        throw "Sysadmin lists cannot contain empty entries."
    }
}

if ($Resume -and $Phase -notin @("StageFull","FullAndRecover")) {
    throw "-Resume supports StageFull and FullAndRecover."
}
if ($AllDatabases -and $Phase -notin @(
    "Preflight","StageFull","FullAndRecover"
)) { throw "-AllDatabases is invalid for this phase." }

if ($PSBoundParameters.ContainsKey("DatabaseNames")) {
    if ($DatabaseNames.Count -eq 0 -or @(
        $DatabaseNames | Where-Object {
            [string]::IsNullOrWhiteSpace($_)
        }
    ).Count -gt 0) { throw "Empty DatabaseNames entry." }
}

$RunId=Get-Date -Format "yyyyMMdd-HHmmss-fff"
$StatePath=[IO.Path]::Combine($WorkingDirectory,"$MigrationId-state.json")
$LogPath=[IO.Path]::Combine(
    $WorkingDirectory,"$MigrationId-$Phase-$RunId.log"
)
$TimingPath=[IO.Path]::Combine($WorkingDirectory,"$MigrationId-timings.csv")
$ReportPath=[IO.Path]::Combine(
    $WorkingDirectory,"$MigrationId-$Phase-$RunId-Security.csv"
)

$Identity=[ordered]@{
    MigrationId=$MigrationId
    SourceInstance=$SourceInstance
    TargetType=$TargetType
    TargetInstance=$TargetInstance
    TargetAuthentication=$TargetAuthentication
    BackupDirectory=$BackupDirectory
    BackupReadDirectory=$BackupReadDirectory
    TargetBackupDirectory=$TargetBackupDirectory
    TargetDataDirectory=$TargetDataDirectory
    TargetLogDirectory=$TargetLogDirectory
    Bucket=$Bucket
    Region=$Region
}

$script:State=$null
$script:TargetCredential=$null
$script:LoginPlan=@()
$script:RolePlan=@()
$script:PermissionPlan=@()
$script:TargetLogins=@()
$script:SecurityProblem=$false
$script:LoginBlocking=$false
$Lock=$null
$TranscriptStarted=$false

# ---------------- SQL / REPORT HELPERS ----------------

function Sql-Literal {
    param([string]$Value)
    return "N'"+$Value.Replace("'","''")+"'"
}
function Sql-Identifier {
    param([string]$Value)
    return "["+$Value.Replace("]","]]")+"]"
}
function Confirm-Step {
    param([string]$Message)
    Write-Host "`n$Message" -ForegroundColor Yellow
    $a=Read-Host "Proceed? [yes/no]"
    if ($a.Trim() -notmatch
        '^(y|yes|ok|okay|proceed|approved|go ahead|do it|looks good)$') {
        throw "Stopped by user; existing state/files are preserved."
    }
}
function Report {
    param(
        [string]$Scope,[string]$Principal,[string]$Finding,
        [string]$Result,[string]$Details
    )
    [PSCustomObject]@{
        Timestamp=(Get-Date).ToString("o")
        Phase=$Phase
        Scope=$Scope
        Principal=$Principal
        Finding=$Finding
        Result=$Result
        Details=$Details
    } | Export-Csv -LiteralPath $ReportPath -NoTypeInformation `
        -Append -Encoding UTF8
}
function Invoke-Sql {
    param(
        [ValidateSet("Source","Target")][string]$Side,
        [string]$Query,
        [int]$Timeout=0,
        [hashtable]$Parameters=@{},
        [switch]$Sensitive
    )
    $server=$SourceInstance
    if ($Side -eq "Target") { $server=$TargetInstance }
    $c=New-Object System.Data.SqlClient.SqlConnection
    $cmd=$null
    $reader=$null
    $password=$null
    try {
        $b=New-Object System.Data.SqlClient.SqlConnectionStringBuilder
        $b["Data Source"]=$server
        $b["Initial Catalog"]="master"
        $b["Connect Timeout"]=30
        $b["Application Name"]="SQL Migration"
        if ($Side -eq "Target" -and $TargetAuthentication -eq "SQL") {
            $b["Integrated Security"]=$false
            $c.ConnectionString=$b.get_ConnectionString()
            $password=$script:TargetCredential.Password.Copy()
            $password.MakeReadOnly()
            $c.Credential=[System.Data.SqlClient.SqlCredential]::new(
                $script:TargetCredential.UserName,$password
            )
        } else {
            $b["Integrated Security"]=$true
            $c.ConnectionString=$b.get_ConnectionString()
        }
        $c.Open()
        $cmd=$c.CreateCommand()
        $cmd.CommandText=$Query
        $cmd.CommandTimeout=$Timeout
        foreach ($key in $Parameters.Keys) {
            $value=$Parameters[$key]
            if ($value -is [byte[]]) {
                $p=$cmd.Parameters.Add(
                    $key,[System.Data.SqlDbType]::VarBinary,-1
                )
                $p.Value=$value
            } else {
                $p=$cmd.Parameters.Add(
                    $key,[System.Data.SqlDbType]::NVarChar,-1
                )
                $p.Value=[string]$value
            }
        }
        $reader=$cmd.ExecuteReader()
        $rows=New-Object 'System.Collections.Generic.List[object]'
        do {
            if ($reader.FieldCount -gt 0) {
                while ($reader.Read()) {
                    $row=[ordered]@{}
                    for ($i=0;$i -lt $reader.FieldCount;$i++) {
                        $n=$reader.GetName($i)
                        if (-not $n) { $n="Column$i" }
                        while ($row.Contains($n)) { $n+="_$i" }
                        if ($reader.IsDBNull($i)) { $row[$n]=$null }
                        else { $row[$n]=$reader.GetValue($i) }
                    }
                    $rows.Add([PSCustomObject]$row)
                }
            }
        } while ($reader.NextResult())
        return $rows.ToArray()
    } catch {
        if ($Sensitive) {
            throw "Sensitive login operation failed on '$server'. Details suppressed to protect password hashes. Review compatibility and permissions securely."
        }
        throw [System.InvalidOperationException]::new(
    "SQL failure on '$server': $($_.Exception.Message)",
    $_.Exception
)
    } finally {
        if ($null -ne $reader) { $reader.Dispose() }
        if ($null -ne $cmd) { $cmd.Dispose() }
        $c.Dispose()
        if ($null -ne $password) { $password.Dispose() }
    }
}
function Invoke-Timed {
    param([string]$Database,[string]$Step,[scriptblock]$Action)
    $start=Get-Date
    $result="FAILED"
    Write-Host "`n[$Database] $Step" -ForegroundColor Cyan
    try {
        & $Action | Out-Host
        $result="SUCCESS"
    } finally {
        [PSCustomObject]@{
            MigrationId=$MigrationId
            Phase=$Phase
            Database=$Database
            Step=$Step
            Started=$start.ToString("o")
            Minutes=[math]::Round(((Get-Date)-$start).TotalMinutes,2)
            Status=$result
        } | Export-Csv $TimingPath -NoTypeInformation -Append
    }
}

# ---------------- STATE ----------------

function Save-State {
    $tmp="$StatePath.tmp"
    $script:State | ConvertTo-Json -Depth 25 |
        Set-Content -LiteralPath $tmp -Encoding UTF8
    if ([IO.File]::Exists($StatePath)) {
        [IO.File]::Replace($tmp,$StatePath,"$StatePath.previous")
    } else { [IO.File]::Move($tmp,$StatePath) }
}
function Initialize-SecurityState {
    if ($null -eq $script:State.PSObject.Properties["ManagedLogins"]) {
        Set-Property $script:State ManagedLogins @()
    }
    if ($null -eq $script:State.PSObject.Properties["LoginMetadata"]) {
        Set-Property $script:State LoginMetadata @()
    }
    if ($null -eq $script:State.PSObject.Properties["InstanceSecurityStatus"]) {
        Set-Property $script:State InstanceSecurityStatus "NotChecked"
    }
}
function Read-State {
    if (-not (Test-Path -LiteralPath $StatePath -PathType Leaf)) {
        throw "No migration state: $StatePath"
    }
    $script:State=Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json
    if ($null -eq $script:State.PSObject.Properties["SchemaVersion"] -or
        [int]$script:State.SchemaVersion -ne 2) {
        throw "Unsupported state schema."
    }
    foreach ($k in $Identity.Keys) {
        $p=$script:State.Configuration.PSObject.Properties[$k]
        if ($null -eq $p -or [string]$p.Value -cne [string]$Identity[$k]) {
            throw "Configuration differs from saved state: $k"
        }
    }
    Initialize-SecurityState
    foreach ($e in $script:State.Databases) {
        foreach ($p in @("SecurityStatus","LastSecurityReport","SourceUsers")) {
            if ($null -eq $e.PSObject.Properties[$p]) {
                if ($p -eq "SourceUsers") { Set-Property $e $p @() }
                else { Set-Property $e $p "" }
            }
        }
    }
}
function Get-Workflow {
    if ($null -ne $script:State.PSObject.Properties["Workflow"]) {
        return [string]$script:State.Workflow
    }
    return "Differential"
}
function Get-Entries {
    $entries=@($script:State.Databases)
    foreach ($n in @($DatabaseNames)) {
        if ($n -notin @($entries.Database)) { throw "Not in saved plan: $n" }
    }
    if ($DatabaseNames) {
        $entries=@($entries | Where-Object { $_.Database -in $DatabaseNames })
    }
    return $entries
}
function Get-Selection {
    if (-not $DatabaseNames -and -not $AllDatabases) {
        throw "Specify -DatabaseNames or -AllDatabases."
    }
    $r=@(Invoke-Sql Source @"
SELECT name FROM sys.databases
WHERE database_id>4 AND source_database_id IS NULL
AND state_desc='ONLINE' AND name<>N'rdsadmin';
"@)
    $available=@($r | ForEach-Object { [string]$_.name })
    if ($AllDatabases) {
        $selected=@($available | Where-Object {
            $_ -notin $ExcludeDatabases
        } | Sort-Object -Unique)
    } else {
        $selected=@($DatabaseNames | Sort-Object -Unique)
        foreach ($n in $selected) {
            if ($n -notin $available) { throw "Not an online source DB: $n" }
        }
    }
    if ($selected.Count -eq 0) { throw "No databases selected." }
    foreach ($n in $selected) {
        if ($n -ieq "SSISDB" -or $n -imatch '^ReportServer') {
            throw "$n needs a separate application migration workflow."
        }
    }
    return $selected
}
function Set-BackupPaths {
    param($Entry,[string]$Kind,[string]$File)
    $Entry."${Kind}Path"=Join-StoragePath $BackupDirectory $File
    $Entry."${Kind}ReadPath"=Join-StoragePath $BackupReadDirectory $File
    if ($TargetType -eq "EC2") {
        $Entry."${Kind}TargetPath"=Join-StoragePath $TargetBackupDirectory $File
    } else { $Entry."${Kind}Key"="$($Entry.Prefix)/$File" }
}
function New-Plan {
    param([string[]]$Names,[string]$Workflow)
    $entries=@()
    foreach ($n in $Names) {
        $token=[guid]::NewGuid().ToString("N")
        $safe=$n -replace '[^A-Za-z0-9_-]','_'
        if ($safe.Length -gt 60) { $safe=$safe.Substring(0,60) }
        $e=[PSCustomObject]@{
            Database=$n; FileToken="$safe-$token"
            Prefix="migration/$MigrationId/$safe-$token"
            FullPath=""; FullReadPath=""; FullTargetPath=""; FullKey=""
            DiffPath=""; DiffReadPath=""; DiffTargetPath=""; DiffKey=""
            FullCheckpointLsn=""; DatabaseGuid=""; LastTaskId=0
            Status="PLANNED"; SecurityStatus="NotChecked"
            LastSecurityReport=""; SourceUsers=@()
        }
        Set-BackupPaths $e Full "$safe-$token-Full.bak"
        $entries+=$e
    }
    $script:State=[PSCustomObject]@{
        SchemaVersion=2; Workflow=$Workflow
        Configuration=[PSCustomObject]$Identity
        Created=(Get-Date).ToString("o")
        Databases=$entries
        ManagedLogins=@()
        LoginMetadata=@()
        InstanceSecurityStatus="NotChecked"
    }
    Save-State
}

# ---------------- INSTANCE LOGIN MIGRATION ----------------

function Get-Logins {
    param([string]$Side)
    return @(Invoke-Sql $Side @"
IF ISNULL(IS_SRVROLEMEMBER('sysadmin'), 0) <> 1
AND NOT EXISTS (
    SELECT 1
    FROM sys.fn_my_permissions(NULL, 'SERVER')
    WHERE UPPER(permission_name) IN (
        'CONTROL SERVER',
        'ALTER ANY LOGIN',
        'VIEW ANY DEFINITION',
        'VIEW ANY SECURITY DEFINITION'
    )
)
BEGIN
    RAISERROR(
        'Login inventory requires an effective server permission such as ALTER ANY LOGIN or VIEW ANY DEFINITION. Check sys.fn_my_permissions.',
        16, 1
    );
    RETURN;
END;
SELECT p.name,p.type,p.is_disabled,p.default_database_name,
 p.default_language_name,CONVERT(varchar(172),p.sid,1) AS SidText,
 p.principal_id,
 ISNULL(s.is_policy_checked,0) AS PolicyChecked,
 ISNULL(s.is_expiration_checked,0) AS ExpirationChecked,
 ISNULL(IS_SRVROLEMEMBER('sysadmin',p.name),0) AS IsSysadmin,
 CASE WHEN s.credential_id IS NULL THEN 0 ELSE 1 END AS HasCredential
FROM sys.server_principals p
LEFT JOIN sys.sql_logins s ON s.principal_id=p.principal_id
WHERE p.type IN ('S','U','G');
"@)
}
function Build-LoginPlan {
    $script:LoginBlocking=$false
    $script:LoginPlan=@()
    $script:TargetLogins=@(Get-Logins Target)
    $source=@(Get-Logins Source)
    $machine=@(Invoke-Sql Source @"
SELECT CONVERT(nvarchar(128),SERVERPROPERTY('MachineName')) AS MachineName;
"@)
    $local=[string]$machine[0].MachineName

    $script:RolePlan=@(Invoke-Sql Source @"
SELECT m.name AS MemberName,r.name AS RoleName,r.is_fixed_role
FROM sys.server_role_members rm
JOIN sys.server_principals m ON m.principal_id=rm.member_principal_id
JOIN sys.server_principals r ON r.principal_id=rm.role_principal_id;
"@)
    $script:PermissionPlan=@(Invoke-Sql Source @"
SELECT g.name AS Grantee,p.class,p.state,p.permission_name,
 t.name AS TargetPrincipal
FROM sys.server_permissions p
JOIN sys.server_principals g ON g.principal_id=p.grantee_principal_id
LEFT JOIN sys.server_principals t
 ON p.class=101 AND t.principal_id=p.major_id
WHERE g.type IN ('S','U','G');
"@)

    foreach ($s in $source) {
        $exclude=""
        if ($s.SidText -eq "0x01" -or
            $s.name -imatch '^(##|NT SERVICE\\|NT AUTHORITY\\|BUILTIN\\)' -or
            $s.name -ieq "rdsadmin") {
            $exclude="Built-in/system/service/platform account"
        } elseif ($s.type -in @("U","G")) {
            $prefix=([string]$s.name -split '\\',2)[0]
            if ($s.name -notmatch '\\' -or
                $prefix -ieq $local -or
                $prefix -in @(".","BUILTIN","NT AUTHORITY","NT SERVICE")) {
                $exclude="Source-local or unresolved Windows identity"
            }
        }

        $sameName=@($script:TargetLogins | Where-Object { $_.name -ieq $s.name })
        $sameSid=@($script:TargetLogins | Where-Object {
            $_.SidText -eq $s.SidText -and $_.type -eq $s.type
        })
        $action="Create"
        if ($exclude) { $action="Excluded" }
        elseif ($sameSid.Count -eq 1) { $action="Exists" }
       elseif ($sameName.Count -gt 0) {
    $action = "SkipExisting"

    Report Instance $s.name ExistingTargetLogin Skipped `
        (
            "Target login name already exists with a different SID " +
            "or type. Left unchanged. Source database-user mapping " +
            "requires review after restore."
        )
}

        $script:LoginPlan+=[PSCustomObject]@{
            Name=[string]$s.name; Type=[string]$s.type
            Sid=[string]$s.SidText; Action=$action
            Disabled=[int]$s.is_disabled
            DefaultDatabase=[string]$s.default_database_name
            DefaultLanguage=[string]$s.default_language_name
            Policy=[int]$s.PolicyChecked
            Expiration=[int]$s.ExpirationChecked
            IsSysadmin=[int]$s.IsSysadmin
            HasCredential=[int]$s.HasCredential
        }
        Report "Instance" $s.name "LoginPlan" $action `
            "$exclude; Source SID=$($s.SidText); Source sysadmin=$($s.IsSysadmin)"
    }

    foreach ($r in $script:RolePlan) {
        if ([int]$r.is_fixed_role -eq 0) {
            Report "Instance" $r.MemberName "CustomServerRole" "ReviewRequired" `
                "Custom role membership not automatically migrated: $($r.RoleName)"
        }
    }
    foreach ($p in $script:PermissionPlan) {
        Report "Instance" $p.Grantee "SourceServerPermission" "Inventory" `
            "$($p.state) $($p.permission_name); class=$($p.class); target=$($p.TargetPrincipal)"
    }

    $script:LoginPlan | Group-Object Action |
        Select-Object Name,Count | Format-Table -AutoSize | Out-Host
    Write-Host "Login/security plan: $ReportPath"
}

function Test-SysadminApproved {
    param($Login)
    return (
        ($Login.Type -eq "G" -and $Login.Name -in $PreapprovedGroups) -or
        $Login.Name -in $ReviewedSysadmins
    )
}

function Save-LoginMetadata {
    $metadata=@(
        foreach ($l in $script:LoginPlan) {
            if ($l.Action -ne "Excluded") {
                [PSCustomObject]@{
                    Name=$l.Name; Sid=$l.Sid; Type=$l.Type
                    DefaultDatabase=$l.DefaultDatabase
                    DefaultLanguage=$l.DefaultLanguage
                    Disabled=$l.Disabled
                }
            }
        }
    )
    $script:State.LoginMetadata=$metadata
    Save-State
}

function Sync-InstanceLogins {
    Build-LoginPlan
    if ($script:LoginBlocking) {
        throw "Target login name/SID conflicts found. No login changes applied."
    }
    Confirm-Step @"
Migrate the eligible SOURCE INSTANCE logins to ${TargetInstance}?

This includes logins beyond the selected databases.
Create missing logins with original SQL SIDs/password hashes where supported.
Do not overwrite existing passwords or replace conflicting identities.
Preserve non-sysadmin fixed roles and supported server/login permissions.
Non-preapproved sysadmin grants are held.
Other highly privileged roles/permissions are included and listed in the report.
Custom roles, credential mappings and unsupported scopes need follow-up.

Preapproved sysadmin groups: $($PreapprovedGroups -join ', ')
Explicitly reviewed sysadmin logins: $($ReviewedSysadmins -join ', ')
Report: $ReportPath
"@

    Save-LoginMetadata
    $failed=$false
    $review=$false

    foreach ($l in $script:LoginPlan) {
        if ($l.Action -eq "Excluded") { continue }
        try {if ($l.Action -eq "Excluded") {
    continue
}

if ($l.Action -eq "SkipExisting") {
    $review = $true

    Write-Warning (
        "Keeping existing target login '$($l.Name)' unchanged. " +
        "Source SID/type differs; database-user access requires review."
    )

    continue
}
            $id=Sql-Identifier $l.Name
            $managed=@($script:State.ManagedLogins | Where-Object {
                $_.Name -ieq $l.Name -and $_.Sid -eq $l.Sid
            })
            if ($l.Action -eq "Create") {
                # Persist intent before creating anything; contains no hash.
                if ($managed.Count -eq 0) {
                    $script:State.ManagedLogins=@($script:State.ManagedLogins)+@(
                        [PSCustomObject]@{Name=$l.Name;Sid=$l.Sid;Type=$l.Type}
                    )
                    Save-State
                }

                $lang=Sql-Identifier $l.DefaultLanguage
                if ($l.Type -eq "S") {
                    $hashRows=@()
                    try {
                        $hashRows=@(Invoke-Sql Source @"
SELECT password_hash AS PasswordHash
FROM sys.sql_logins WHERE name=@name;
"@ -Parameters @{ "@name"=$l.Name } -Sensitive)

                        if ($hashRows.Count -ne 1 -or
                            $null -eq $hashRows[0].PasswordHash) {
                            throw "Password hash unavailable; source privileges may be insufficient."
                        }

                        [byte[]]$hash=$hashRows[0].PasswordHash
                        $prefix=[BitConverter]::ToString($hash,0,[Math]::Min(2,$hash.Length))
                        $targetVersion=@(Invoke-Sql Target @"
SELECT CONVERT(varchar(128),SERVERPROPERTY('ProductVersion')) AS V;
"@)
                        $major=([version][string]$targetVersion[0].V).Major
                        if (($prefix -eq "02-00" -and $major -lt 11) -or
                            ($prefix -eq "03-00" -and $major -lt 17) -or
                            $prefix -notin @("01-00","02-00","03-00")) {
                            throw "Unsupported source password-hash format for target."
                        }

                   # Convert the source SID from hexadecimal text to bytes
# BEFORE constructing the parameter hashtable.
$SidText = [string]$l.Sid

if (
    $SidText -notmatch '^0x[0-9A-Fa-f]+$' -or
    (($SidText.Length - 2) % 2) -ne 0
) {
    throw "Invalid source SID format for login '$($l.Name)'."
}

$SidHex = $SidText.Substring(2)
$SidBytes = [byte[]]::new(
    [int]($SidHex.Length / 2)
)

for ($SidIndex = 0; $SidIndex -lt $SidBytes.Length; $SidIndex++) {
    $SidBytes[$SidIndex] = [Convert]::ToByte(
        $SidHex.Substring($SidIndex * 2, 2),
        16
    )
}

# Password hash stays in a SQL parameter, not ordinary logs/state.
$LoginParameters = @{
    "@name" = [string]$l.Name
    "@hash" = $hash
    "@sid"  = $SidBytes
    "@lang" = [string]$l.DefaultLanguage
}

Invoke-Sql Target @"
DECLARE @sql nvarchar(max);

SET @sql =
    N'CREATE LOGIN ' + QUOTENAME(@name)
    + N' WITH PASSWORD=' + CONVERT(nvarchar(max), @hash, 1)
    + N' HASHED, SID=' + CONVERT(nvarchar(max), @sid, 1)
    + N', DEFAULT_DATABASE=[master], DEFAULT_LANGUAGE='
    + QUOTENAME(@lang)
    + N', CHECK_POLICY=OFF, CHECK_EXPIRATION=OFF;';

EXEC(@sql);
"@ -Parameters $LoginParameters -Sensitive | Out-Null
                    } finally {
                        $hashRows=@()
                        if (Get-Variable hash -ErrorAction SilentlyContinue) {
                            $hash=$null
                        }
                    }
                } else {
                    Invoke-Sql Target @"
CREATE LOGIN $id FROM WINDOWS
WITH DEFAULT_DATABASE=[master],DEFAULT_LANGUAGE=$lang;
"@ | Out-Null
                }
            }

            $current=@(Get-Logins Target | Where-Object {
                $_.SidText -eq $l.Sid -and $_.type -eq $l.Type
            })
            if ($current.Count -ne 1) {
    $SameNameTarget = @(
        Get-Logins Target | Where-Object {
            $_.name -ieq $l.Name
        }
    )

    if (
        $SameNameTarget.Count -eq 1 -and
        $l.Type -in @("U", "G") -and
        $SameNameTarget[0].type -eq $l.Type -and
        $SameNameTarget[0].SidText -ne $l.Sid
    ) {
        $review = $true

        Write-Warning (
            "Skipping Windows login '$($l.Name)': " +
            "target SID differs from source. " +
            "The target login will be left unchanged."
        )

        Report Instance $l.Name WindowsIdentityMismatch Skipped `
            (
                "Source SID=$($l.Sid); " +
                "Target SID=$($SameNameTarget[0].SidText). " +
                "No further roles, permissions or user mappings " +
                "will be applied to this identity by this login step."
            )

        continue
    }

    throw "Post-create identity/SID verification failed."
}
            $targetName=[string]$current[0].name
            $targetId=Sql-Identifier $targetName

            $managed=@($script:State.ManagedLogins | Where-Object {
                $_.Name -ieq $l.Name -and $_.Sid -eq $l.Sid
            })
            if ($managed.Count -eq 1) {
                if ($l.Type -eq "S") {
                    $policy="OFF"; $expiration="OFF"
                    if ($l.Policy) { $policy="ON" }
                    if ($l.Expiration) { $expiration="ON" }
                    Invoke-Sql Target @"
ALTER LOGIN $targetId WITH CHECK_POLICY=$policy,CHECK_EXPIRATION=$expiration;
"@ | Out-Null
                }
                # ENABLE/DISABLE is supported for individual logins,
# but not Windows GROUP logins.
if ($l.Type -ne "G") {
    $verb = "ENABLE"

    if ($l.Disabled) {
        $verb = "DISABLE"
    }

    Invoke-Sql Target "ALTER LOGIN $targetId $verb;" | Out-Null
}
else {
    Report Instance $l.Name WindowsGroupStatus Checked `
        (
            "ENABLE/DISABLE does not apply to Windows groups. " +
            "Explicit source CONNECT SQL permissions are " +
            "processed separately."
        )
}
            } elseif (
                [int]$current[0].is_disabled -ne $l.Disabled -or
                ($l.Type -eq "S" -and (
                    [int]$current[0].PolicyChecked -ne $l.Policy -or
                    [int]$current[0].ExpirationChecked -ne $l.Expiration
                ))
            ) {
                $review=$true
                Report Instance $l.Name ExistingLoginSettings ReviewRequired `
                    "Existing target settings differ; not overwritten."
            }

            if ($l.HasCredential) {
                $review=$true
                Report Instance $l.Name CredentialMapping ReviewRequired `
                    "Credential/secret dependency must be migrated separately."
            }

            foreach ($r in @($script:RolePlan | Where-Object {
                $_.MemberName -ieq $l.Name
            })) {
                if ([int]$r.is_fixed_role -eq 0) {
                    $review=$true
                    continue
                }
                if ($r.RoleName -ieq "sysadmin") {
                    if ($TargetType -eq "RDS" -or
                        -not (Test-SysadminApproved $l)) {
                        $review=$true
                        Report Instance $l.Name SysadminGrant Held `
                            "Not granted: requires configured review or is unsupported on RDS. Existing target membership is not removed."
                        continue
                    }
                }
                $role=Sql-Literal ([string]$r.RoleName)
                $member=Sql-Literal $targetName
                try {
                    # Compatible with SQL Server 2008 targets.
                    Invoke-Sql Target @"
IF ISNULL(IS_SRVROLEMEMBER($role,$member),0)<>1
 EXEC master.dbo.sp_addsrvrolemember @loginame=$member,@rolename=$role;
"@ | Out-Null
                    Report Instance $l.Name ServerRole Applied $r.RoleName
                } catch {
                    $review=$true
                    Report Instance $l.Name ServerRole Error $_.Exception.Message
                }
            }

            foreach ($p in @($script:PermissionPlan | Where-Object {
                $_.Grantee -ieq $l.Name
            })) {
                if ([int]$p.class -notin @(100,101) -or
                    $p.state -notin @("G","W","D")) {
                    $review=$true
                    Report Instance $l.Name ServerPermission ReviewRequired `
                        "Unsupported scope/state: class=$($p.class); $($p.permission_name)"
                    continue
                }
                $scope=""
                if ([int]$p.class -eq 101) {
                    $dest=@(Get-Logins Target | Where-Object {
                        $_.name -ieq $p.TargetPrincipal
                    })
                    if ($dest.Count -ne 1) {
                        $review=$true
                        Report Instance $l.Name ServerPermission ReviewRequired `
                            "Referenced login unavailable: $($p.TargetPrincipal)"
                        continue
                    }
                    $scope=" ON LOGIN::$(Sql-Identifier ([string]$dest[0].name))"
                }
                $verb="GRANT"; $suffix=""
                if ($p.state -eq "D") { $verb="DENY" }
                if ($p.state -eq "W") { $suffix=" WITH GRANT OPTION" }

                # Permission name comes from SQL metadata, not config.
                $permission=[string]$p.permission_name
                if ($permission -notmatch '^[A-Z0-9_ ]+$') {
                    throw "Unexpected permission-name format."
                }
                try {
                    Invoke-Sql Target (
                        "$verb $permission$scope TO $targetId$suffix;"
                    ) | Out-Null
                    Report Instance $l.Name ServerPermission Applied `
                        "$verb $permission$scope$suffix"
                } catch {
    $review = $true

    $PermissionDetails = (
        "Attempted: {0} {1}{2} TO {3}{4}. Error: {5}" -f
        $verb,
        $permission,
        $scope,
        $targetId,
        $suffix,
        $_.Exception.Message
    )

    Report Instance $l.Name ServerPermission Error `
        $PermissionDetails
}
            }
            Report Instance $l.Name LoginMigration Checked `
                "Target SID verified. Existing password not changed."
        } catch {
    $LoginException = $_.Exception
    $WindowsAccountNotFound = $false
    $CurrentException = $LoginException

    # Inspect the underlying SQL errors, including exceptions
    # wrapped by PowerShell's method invocation.
    while ($null -ne $CurrentException) {
        if (
            $CurrentException -is
            [System.Data.SqlClient.SqlException]
        ) {
            foreach ($SqlError in $CurrentException.Errors) {
                if ($SqlError.Number -eq 15401) {
                    $WindowsAccountNotFound = $true
                }
            }
        }

        $CurrentException = $CurrentException.InnerException
    }

    if (
        $l.Type -in @("U", "G") -and
        $WindowsAccountNotFound
    ) {
        Write-Warning (
            "Skipping Windows login '$($l.Name)': " +
            "the target could not resolve the Windows account."
        )

        Report Instance $l.Name WindowsLogin Skipped `
            (
                "SQL error 15401: Windows account could not be " +
                "resolved. Login was not migrated. " +
                "This does not prove the AD account was deleted."
            )

        # Continue with the next source login.
        # Do not mark the login batch as failed for this condition.
        continue
    }

    $failed = $true

    Report Instance $l.Name LoginMigration Error `
        $LoginException.Message
}
    }

    $script:TargetLogins=@(Get-Logins Target)
    $script:State.InstanceSecurityStatus="Checked"
    if ($review) { $script:State.InstanceSecurityStatus="ReviewRequired" }
    if ($failed) { $script:State.InstanceSecurityStatus="Error" }
    Save-State

    if ($failed) {
        throw "Some logins could not be migrated. Fix findings and rerun SyncLogins; database operations have not started."
    }
    if ($review) { $script:SecurityProblem=$true }

    # RDS: apply the configured DBA groups' server/msdb profile.
if ($TargetType -eq "RDS") {
    Confirm-Step @"
Apply the RDS DBA server/msdb permission profile to:
$($PreapprovedGroups -join ', ')

This includes powerful permissions such as ALTER ANY LOGIN
and ALTER ANY SERVER ROLE. Individual unsupported grants
will be reported. No sysadmin membership will be granted.
"@

    $ProfileSucceeded = Set-RdsDbaPermissions

    Set-Property $script:State RdsDbaProfileStatus "Applied"

    if (-not $ProfileSucceeded) {
        Set-Property $script:State RdsDbaProfileStatus "ReviewRequired"
        $script:State.InstanceSecurityStatus = "ReviewRequired"
    }

    Save-State
}
}

function Set-LoginDefaults {
    # Only identities recorded as managed by this migration are altered.
    foreach ($m in $script:State.ManagedLogins) {
        $meta=@($script:State.LoginMetadata | Where-Object {
            $_.Sid -eq $m.Sid -and $_.Type -eq $m.Type
        })
        if ($meta.Count -ne 1) { continue }
        $l=$meta[0]
        try {
            $db=Sql-Literal ([string]$l.DefaultDatabase)
            $exists=@(Invoke-Sql Target @"
SELECT name FROM sys.databases WHERE name=$db AND state_desc='ONLINE';
"@)
            if ($exists.Count -ne 1) {
                Report Instance $l.Name DefaultDatabase Deferred `
                    "Keeping temporary default until online: $($l.DefaultDatabase)"
                continue
            }
            $current=@(Get-Logins Target | Where-Object {
                $_.SidText -eq $m.Sid -and $_.type -eq $m.Type
            })
            if ($current.Count -ne 1) { throw "Managed login identity changed." }
            $id=Sql-Identifier ([string]$current[0].name)
            $dbid=Sql-Identifier ([string]$l.DefaultDatabase)
            Invoke-Sql Target "ALTER LOGIN $id WITH DEFAULT_DATABASE=$dbid;" |
                Out-Null
            Report Instance $l.Name DefaultDatabase Applied $l.DefaultDatabase
        } catch {
            $script:SecurityProblem=$true
            Report Instance $m.Name DefaultDatabase Error $_.Exception.Message
        }
    }
}

# ---------------- DATABASE USER INVENTORY / REPAIR ----------------

function Get-DatabaseState {
    param([string]$Database)
    $d=Sql-Literal $Database
    $r=@(Invoke-Sql Target "SELECT state_desc FROM sys.databases WHERE name=$d;")
    if ($r.Count -eq 0) { return "ABSENT" }
    return [string]$r[0].state_desc
}
function Get-Users {
    param([string]$Side,[string]$Database)
    $db=Sql-Identifier $Database
    $v=@(Invoke-Sql $Side @"
SELECT CONVERT(varchar(128),SERVERPROPERTY('ProductVersion')) AS V;
"@)
    $auth="CAST(-1 AS int)"
    if (([version][string]$v[0].V).Major -ge 11) {
        $auth="p.authentication_type"
    }
    return @(Invoke-Sql $Side @"
USE $db;
IF ISNULL(IS_MEMBER('db_owner'),0)<>1
AND ISNULL(IS_SRVROLEMEMBER('sysadmin'),0)<>1
AND ISNULL(HAS_PERMS_BY_NAME(DB_NAME(),'DATABASE','VIEW DEFINITION'),0)<>1
BEGIN
 RAISERROR('VIEW DEFINITION required for complete user inventory.',16,1);
 RETURN;
END;
SELECT p.name AS UserName,p.type AS UserType,
 CONVERT(varchar(172),p.sid,1) AS SidText,
 $auth AS AuthenticationType,s.name AS ExistingLogin
FROM sys.database_principals p
LEFT JOIN sys.server_principals s
 ON s.sid=p.sid AND s.type IN ('S','U','G')
WHERE p.principal_id>4 AND p.type IN ('S','U','G','C','K','E','X');
"@)
}
function Invoke-DatabasePreflight {
    param([string[]]$Names,[switch]$SaveInventory)
    foreach ($n in $Names) {
        $users=@(Get-Users Source $n)
        if ($SaveInventory) {
            $entry=@($script:State.Databases | Where-Object { $_.Database -eq $n })
            if ($entry.Count -eq 1) {
                $entry[0].SourceUsers=$users
                Save-State
            }
        }
        foreach ($u in $users) {
            if ($u.UserType -notin @("S","U","G") -or
                ($u.UserType -eq "S" -and
                 [int]$u.AuthenticationType -in @(0,2))) { continue }
            $matched=@($script:TargetLogins | Where-Object {
                $_.SidText -eq $u.SidText -and $_.type -eq $u.UserType
            })
            $finding="MissingTargetSid"
            if ($matched.Count -eq 1) { $finding="TargetSidPresent" }
            Report $n $u.UserName UserPreflight $finding `
                "Source login=$($u.ExistingLogin); SID=$($u.SidText)"
        }
    }
}
function Invoke-LegacyPostRecoverySecurity {
    param($Entry)
    $Entry.SecurityStatus="Checking"
    $Entry.LastSecurityReport=$ReportPath
    Save-State
    $review=$false
    try {
        if ((Get-DatabaseState $Entry.Database) -ne "ONLINE") {
            throw "Database is not ONLINE."
        }
        $script:TargetLogins=@(Get-Logins Target)
        $users=@(Get-Users Target $Entry.Database)
        foreach ($u in $users) {
            if ($u.UserType -notin @("S","U","G") -or
                ($u.UserType -eq "S" -and
                 [int]$u.AuthenticationType -in @(0,2))) {
                Report $Entry.Database $u.UserName UserMapping Excluded `
                    "Contained/without-login/certificate/external principal."
                continue
            }
            $sid=@($script:TargetLogins | Where-Object {
                $_.SidText -eq $u.SidText -and $_.type -eq $u.UserType
            })
            $explicit=@($Mappings | Where-Object {
                $_.Database -ieq $Entry.Database -and
                $_.DatabaseUser -ieq $u.UserName
            })
            if ($explicit.Count -gt 1) { throw "Duplicate user mapping." }

            if ($sid.Count -eq 1 -and $explicit.Count -eq 0) {
                Report $Entry.Database $u.UserName UserMapping SidMatched `
                    "Login=$($sid[0].name); disabled=$($sid[0].is_disabled)"
                # Intentionally disabled source logins are not enabled.
                continue
            }
            if ($u.UserType -in @("U","G")) {
                $review=$true
                Report $Entry.Database $u.UserName WindowsMapping ReviewRequired `
                    "No direct verified SID mapping; group access requires review."
                continue
            }

            $candidate=@()
            if ($explicit.Count -eq 1) {
                $candidate=@($script:TargetLogins | Where-Object {
                    $_.name -ieq $explicit[0].TargetLogin -and $_.type -eq "S"
                })
            } elseif ($AutoMap) {
                $source=@($Entry.SourceUsers | Where-Object {
                    $_.SidText -eq $u.SidText -and $_.UserName -eq $u.UserName
                })
                if ($source.Count -eq 1 -and $source[0].ExistingLogin) {
                    $candidate=@($script:TargetLogins | Where-Object {
                        $_.name -ieq $u.UserName -and $_.type -eq "S"
                    })
                }
            }
            if ($candidate.Count -ne 1) {
                $review=$true
                Report $Entry.Database $u.UserName SqlMapping ReviewRequired `
                    "Missing/conflicting login. No automatic remapping authorization."
                continue
            }
            try {
                $db=Sql-Identifier $Entry.Database
                $user=Sql-Identifier $u.UserName
                $login=Sql-Identifier ([string]$candidate[0].name)
                Invoke-Sql Target "USE $db; ALTER USER $user WITH LOGIN=$login;" |
                    Out-Null
                $after=@(Get-Users Target $Entry.Database | Where-Object {
                    $_.UserName -eq $u.UserName
                })
                if ($after.Count -ne 1 -or
                    $after[0].SidText -ne $candidate[0].SidText) {
                    throw "Post-remap SID verification failed."
                }
                Report $Entry.Database $u.UserName SqlMapping Repaired `
                    "Mapped to $($candidate[0].name)"
            } catch {
                $review=$true
                Report $Entry.Database $u.UserName SqlMapping Error `
                    $_.Exception.Message
            }
        }
        $Entry.SecurityStatus="MappingsChecked"
        if ($review) { $Entry.SecurityStatus="ReviewRequired" }
    } catch {
        $review=$true
        $Entry.SecurityStatus="Error"
        Report $Entry.Database "" UserValidation Error $_.Exception.Message
    }
    Save-State
    if ($review) { $script:SecurityProblem=$true }
    Set-LoginDefaults
    # RDS: add the configured DBA groups to this database's db_owner role.
if ($TargetType -eq "RDS") {
    $ProfileSucceeded = Set-RdsDbaPermissions `
        -Database $Entry.Database

    Set-Property $Entry RdsDbaProfileStatus "Applied"

    if (-not $ProfileSucceeded) {
        Set-Property $Entry RdsDbaProfileStatus "ReviewRequired"
        $Entry.SecurityStatus = "ReviewRequired"
    }

    Save-State
}
}

# ---------------- BACKUP / AWS / RESTORE ----------------

function Get-Compression {
    $r=@(Invoke-Sql Source @"
SELECT CONVERT(varchar(128),SERVERPROPERTY('ProductVersion')) AS V,
 CONVERT(nvarchar(128),SERVERPROPERTY('Edition')) AS E,
 CONVERT(int,SERVERPROPERTY('EngineEdition')) AS EE;
"@)
    $v=[version][string]$r[0].V
    if ($v.Major -lt 10) { throw "SQL Server 2008 or newer required." }
    if ([int]$r[0].EE -eq 3 -or
        ([string]$r[0].E -match '^Standard\b' -and
         ($v.Major -gt 10 -or ($v.Major -eq 10 -and $v.Minor -ge 50)))) {
        return "COMPRESSION"
    }
    return "NO_COMPRESSION"
}
function Assert-File {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Backup not readable: $Path"
    }
    if ((Get-Item -LiteralPath $Path).Length -le 0) { throw "Empty backup: $Path" }
}
function Get-BackupMetadata {
    param($Entry,[string]$Kind)
    $db=Sql-Literal $Entry.Database
    $path=Sql-Literal ([string]$Entry."${Kind}Path")
    $r=@(Invoke-Sql Source @"
SELECT TOP(1) b.type AS BackupType,
 CONVERT(varchar(40),b.checkpoint_lsn) AS CheckpointLsn,
 CONVERT(varchar(40),b.database_backup_lsn) AS DatabaseBackupLsn,
 CONVERT(varchar(36),b.database_guid) AS DatabaseGuid,
 b.is_copy_only AS IsCopyOnly
FROM msdb.dbo.backupset b
JOIN msdb.dbo.backupmediafamily m ON m.media_set_id=b.media_set_id
WHERE b.database_name=$db AND m.physical_device_name=$path
AND b.backup_finish_date IS NOT NULL ORDER BY b.backup_set_id DESC;
"@)
    if ($r.Count -ne 1) { throw "No completed $Kind backup history." }
    return $r[0]
}
function Assert-FullBackup {
    param($Entry)
    Assert-File $Entry.FullReadPath
    $m=Get-BackupMetadata $Entry Full
    $copy=0
    if ((Get-Workflow) -eq "FullOnly") { $copy=1 }
    if ($m.BackupType -ne "D" -or [int]$m.IsCopyOnly -ne $copy) {
        throw "Full-backup policy mismatch."
    }
    if (($Entry.FullCheckpointLsn -and
         $Entry.FullCheckpointLsn -ne $m.CheckpointLsn) -or
        ($Entry.DatabaseGuid -and $Entry.DatabaseGuid -ne $m.DatabaseGuid)) {
        throw "Backup identity/LSN mismatch."
    }
    $path=Sql-Literal $Entry.FullPath
    Invoke-Timed $Entry.Database "Verify full" {
        Invoke-Sql Source "RESTORE VERIFYONLY FROM DISK=$path WITH FILE=1,CHECKSUM;"
    }
    $Entry.FullCheckpointLsn=[string]$m.CheckpointLsn
    $Entry.DatabaseGuid=[string]$m.DatabaseGuid
}
function Assert-NoActiveOperation {
    param([string]$Side)
    $r=@(Invoke-Sql $Side @"
DECLARE @v int;
SET @v=CONVERT(int,PARSENAME(
 CONVERT(varchar(128),SERVERPROPERTY('ProductVersion')),4));
IF ISNULL(IS_SRVROLEMEMBER('sysadmin'),0)<>1
BEGIN
 IF @v>=16
 BEGIN
  IF ISNULL(HAS_PERMS_BY_NAME(NULL,'SERVER','VIEW SERVER PERFORMANCE STATE'),0)<>1
  BEGIN RAISERROR('Server-wide request visibility required.',16,1); RETURN; END
 END
 ELSE
 BEGIN
  IF ISNULL(HAS_PERMS_BY_NAME(NULL,'SERVER','VIEW SERVER STATE'),0)<>1
  BEGIN RAISERROR('VIEW SERVER STATE required.',16,1); RETURN; END
 END
END;
SELECT session_id,command,percent_complete FROM sys.dm_exec_requests
WHERE session_id<>@@SPID
AND (command LIKE 'BACKUP%' OR command LIKE 'RESTORE%');
"@)
    if ($r.Count -gt 0) {
        $r | Format-Table -AutoSize | Out-Host
        throw "$Side has active backup/restore work."
    }
}
function Invoke-Aws {
    param([string[]]$Arguments)
    $r=& aws @Arguments
    if ($LASTEXITCODE -ne 0) { throw "AWS CLI failed." }
    return $r
}
function Send-S3 {
    param($Entry,[string]$Kind)
    $path=[string]$Entry."${Kind}ReadPath"
    $key=[string]$Entry."${Kind}Key"
    Assert-File $path
    Invoke-Aws -Arguments @(
        "s3","cp",$path,"s3://$Bucket/$key","--region",$Region,
        "--only-show-errors","--no-cli-pager"
    ) | Out-Null
    $json=Invoke-Aws -Arguments @(
        "s3api","head-object","--bucket",$Bucket,"--key",$key,
        "--region",$Region,"--output","json","--no-cli-pager"
    )
    $obj=($json -join "`n") | ConvertFrom-Json
    if ([long]$obj.ContentLength -ne (Get-Item -LiteralPath $path).Length) {
        throw "S3 object-size mismatch."
    }
}
function Wait-Rds {
    param([int]$TaskId)
    $deadline=(Get-Date).AddSeconds($RestoreTimeoutSeconds)
    while ($true) {
        $r=@(Invoke-Sql Target "EXEC msdb.dbo.rds_task_status @task_id=$TaskId;")
        if ($r.Count -ne 1) { throw "Cannot identify RDS task $TaskId." }
        $s=([string]$r[0].lifecycle).Trim()
        Write-Host "RDS task $TaskId : $s"
        if ($s -eq "SUCCESS") { return }
        if ($s -in @("ERROR","CANCELLED","CANCELED")) {
            $r | Format-List * | Out-Host
            throw "RDS task failed."
        }
        if ((Get-Date) -gt $deadline) {
            throw "Monitoring timed out; RDS task may still run."
        }
        Start-Sleep $PollSeconds
    }
}
function Get-Moves {
    param($Entry)
    $path=Sql-Literal $Entry.FullTargetPath
    $files=@(Invoke-Sql Target `
        "RESTORE FILELISTONLY FROM DISK=$path WITH FILE=1;" `
        $RestoreTimeoutSeconds)
    if ($files.Count -eq 0) { throw "FILELISTONLY returned no files." }
    $dn=0; $ln=0
    foreach ($f in $files) {
        switch (([string]$f.Type).Trim()) {
            "D" {
                $dn++; $ext=".ndf"
                if ($dn -eq 1) { $ext=".mdf" }
                $dest=Join-StoragePath $TargetDataDirectory `
                    "$($Entry.FileToken)-data-$dn$ext"
            }
            "L" {
                $ln++
                $dest=Join-StoragePath $TargetLogDirectory `
                    "$($Entry.FileToken)-log-$ln.ldf"
            }
            default { throw "Special file layout needs custom mapping." }
        }
        "MOVE $(Sql-Literal ([string]$f.LogicalName)) TO $(Sql-Literal $dest)"
    }
}
function Invoke-Restore {
    param($Entry,[ValidateSet("FULL","DIFFERENTIAL","RECOVER")][string]$Operation)
    $actual=Get-DatabaseState $Entry.Database
    if ($Operation -eq "FULL") {
        if ($actual -ne "ABSENT") { throw "Target already exists." }
    } elseif ($actual -ne "RESTORING") { throw "Target must be RESTORING." }

    $db=Sql-Identifier $Entry.Database
    if ($TargetType -eq "RDS") {
        $literal=Sql-Literal $Entry.Database
        if ($Operation -eq "RECOVER") {
            $query="EXEC msdb.dbo.rds_finish_restore @db_name=$literal;"
        } else {
            $key=$Entry.FullKey
            if ($Operation -eq "DIFFERENTIAL") { $key=$Entry.DiffKey }
            $arn=Sql-Literal "arn:aws:s3:::$Bucket/$key"
            $query=@"
EXEC msdb.dbo.rds_restore_database
 @restore_db_name=$literal,@s3_arn_to_restore_from=$arn,
 @type='$Operation',@with_norecovery=1;
"@
        }
        $Entry.LastTaskId=0
    } else {
        if ($Operation -eq "FULL") {
            # FILELISTONLY failure leaves the prior checkpoint unchanged.
            $moves=@(Get-Moves $Entry) -join ",`n"
            $path=Sql-Literal $Entry.FullTargetPath
            $query="RESTORE DATABASE $db FROM DISK=$path WITH FILE=1,NORECOVERY,CHECKSUM,STATS=10,$moves;"
        } elseif ($Operation -eq "DIFFERENTIAL") {
            $path=Sql-Literal $Entry.DiffTargetPath
            $query="RESTORE DATABASE $db FROM DISK=$path WITH FILE=1,NORECOVERY,CHECKSUM,STATS=10;"
        } else { $query="RESTORE DATABASE $db WITH RECOVERY;" }
    }

    $Entry.Status="${Operation}_SUBMITTING"
    Save-State
    if ($TargetType -eq "RDS") {
        $r=@(Invoke-Sql Target $query)
        $tasks=@($r | Where-Object {
            $null -ne $_.PSObject.Properties["task_id"]
        })
        if ($tasks.Count -ne 1) { throw "Unknown RDS submission outcome." }
        $Entry.LastTaskId=[int]$tasks[0].task_id
        $Entry.Status="${Operation}_RUNNING"
        Save-State
        Wait-Rds $Entry.LastTaskId
    } else {
        $Entry.Status="${Operation}_RUNNING"
        Save-State
        Invoke-Sql Target $query $RestoreTimeoutSeconds | Out-Null
    }
}
function Repair-StageCheckpoint {
    param($Entry)
    if ($Entry.Status -eq "FULL_BACKUP_RUNNING") {
        Assert-NoActiveOperation Source
        Assert-FullBackup $Entry
        Confirm-Step "Reuse completed verified backup for $($Entry.Database)?"
        $Entry.Status="FULL_BACKED_UP"
        Save-State
    }
    if ($Entry.Status -in @("FULL_SUBMITTING","FULL_RUNNING")) {
        if ($TargetType -eq "RDS") {
            if ($Entry.Status -ne "FULL_RUNNING" -or $Entry.LastTaskId -le 0) {
                throw "Unknown RDS submission outcome; inspect task status."
            }
            $id=[int]$Entry.LastTaskId
            $t=@(Invoke-Sql Target "EXEC msdb.dbo.rds_task_status @task_id=$id;")
            if ($t.Count -ne 1 -or
                $t[0].database_name -ine $Entry.Database -or
                $t[0].task_type -notin @(  "RESTORE_DB", "RESTORE_DB_NORECOVERY") ){
                throw "Saved task cannot be validated."
            }
            Wait-Rds $id
            if ((Get-DatabaseState $Entry.Database) -ne "RESTORING") {
                throw "Target not RESTORING."
            }
            $Entry.Status="FULL_STAGED"
            Save-State
            return
        }
        Assert-NoActiveOperation Target
        if ((Get-DatabaseState $Entry.Database) -ne "ABSENT") {
            throw "Uncertain/partial target restore. Review history; no automatic drop or recovery."
        }
        Assert-FullBackup $Entry
        Confirm-Step "Target absent and no restore active. Retry full restore for $($Entry.Database)?"
        $Entry.Status="FULL_BACKED_UP"
        Save-State
    }
}
function Invoke-Stage {
    param($Entry)
    Repair-StageCheckpoint $Entry
    if ($Entry.Status -eq "FULL_STAGED") {
        if ((Get-DatabaseState $Entry.Database) -ne "RESTORING") {
            throw "Staged checkpoint conflicts with target state."
        }
        return
    }
    if ($Entry.Status -notin @(
        "PLANNED","FULL_BACKED_UP","FULL_UPLOAD_RUNNING","FULL_UPLOADED"
    )) { throw "Cannot stage checkpoint $($Entry.Status)." }
    if ((Get-DatabaseState $Entry.Database) -ne "ABSENT") {
        throw "Unexpected existing target."
    }
    if ($Entry.Status -eq "PLANNED") {
        if (Test-Path -LiteralPath $Entry.FullReadPath) {
            throw "Backup already exists; no append/overwrite attempted."
        }
        $db=Sql-Identifier $Entry.Database
        $path=Sql-Literal $Entry.FullPath
        $copy=""
        if ((Get-Workflow) -eq "FullOnly") { $copy="COPY_ONLY," }
        Set-DatabaseSecurityBaseline -Entry $Entry -Reason "BeforeFullBackup"
        $Entry.Status="FULL_BACKUP_RUNNING"
        Save-State
        Invoke-Timed $Entry.Database "Full backup" {
            Invoke-Sql Source "BACKUP DATABASE $db TO DISK=$path WITH $copy$Compression,CHECKSUM,STATS=10;"
        }
        Assert-DatabaseSecurityBaselineStable -Entry $Entry
        Assert-FullBackup $Entry
        $Entry.Status="FULL_BACKED_UP"
        Save-State
    } else { Assert-FullBackup $Entry }

    if ($TargetType -eq "RDS") {
        if ($Entry.Status -in @("FULL_BACKED_UP","FULL_UPLOAD_RUNNING")) {
            $Entry.Status="FULL_UPLOAD_RUNNING"; Save-State
            Invoke-Timed $Entry.Database "Upload full" { Send-S3 $Entry Full }
            $Entry.Status="FULL_UPLOADED"; Save-State
        }
    } elseif ($Entry.Status -ne "FULL_BACKED_UP") {
        throw "Unexpected S3 checkpoint on EC2."
    }
    Invoke-Timed $Entry.Database "Restore full NORECOVERY" {
        Invoke-Restore $Entry FULL
    }
    if ((Get-DatabaseState $Entry.Database) -ne "RESTORING") {
        throw "Expected RESTORING."
    }
    $Entry.Status="FULL_STAGED"
    Save-State
}
function Invoke-RecoverAndRepair {
    param($Entry)
    if ($Entry.Status -eq "ONLINE") {
        if ((Get-DatabaseState $Entry.Database) -ne "ONLINE") {
            throw "ONLINE checkpoint conflicts with target."
        }
        Invoke-PostRecoverySecurity $Entry
        return
    }
    if ($Entry.Status -notin @("FULL_STAGED","DIFF_RESTORED")) {
        throw "Uncertain recovery checkpoint: $($Entry.Status)"
    }
    Invoke-Timed $Entry.Database "Recover" { Invoke-Restore $Entry RECOVER }
    if ((Get-DatabaseState $Entry.Database) -ne "ONLINE") {
        throw "Target not ONLINE after recovery."
    }
    $Entry.Status="ONLINE"; $Entry.SecurityStatus="Pending"; Save-State
    Invoke-PostRecoverySecurity $Entry
}

function Set-RdsDbaPermissions {
    param(
        # Leave empty for server/msdb permissions.
        # Supply a database name for db_owner membership.
        [string]$Database
    )

    if ($TargetType -ne "RDS") {
        return $true
    }

    $Succeeded = $true
    $Scope = "RDS server/msdb"

    if ($Database) {
        $Scope = $Database
    }

    $Groups = @($PreapprovedGroups | Sort-Object -Unique)

    if ($Groups.Count -eq 0) {
        Report $Scope "" RdsDbaPermissions Error `
            "No PreapprovedSysadminGroups configured."

        $script:SecurityProblem = $true
        return $false
    }

    foreach ($Group in $Groups) {
        $Group = [string]$Group
        $GroupId = Sql-Identifier $Group
        $GroupLiteral = Sql-Literal $Group

        try {
            # Login migration must have created or verified this group.
            $Login = @(Invoke-Sql Target @"
SELECT name, type
FROM sys.server_principals
WHERE name = $GroupLiteral;
"@)

            if ($Login.Count -ne 1 -or $Login[0].type -ne "G") {
                throw "DBA group login is missing or is not a Windows group."
            }

            $Operations = @()

            if ($Database) {
                if ((Get-DatabaseState $Database) -ne "ONLINE") {
                    throw "Database must be ONLINE before adding db_owner."
                }

                $DatabaseId = Sql-Identifier $Database

                $Operations += [PSCustomObject]@{
                    Name = "Database db_owner"
                    Query = @"
USE $DatabaseId;

IF DATABASE_PRINCIPAL_ID($GroupLiteral) IS NULL
BEGIN
    CREATE USER $GroupId FOR LOGIN $GroupId;
END;

IF NOT EXISTS (
    SELECT 1
    FROM sys.database_principals dp
    JOIN sys.server_principals sp ON sp.sid = dp.sid
    WHERE dp.name = $GroupLiteral
      AND sp.name = $GroupLiteral
      AND sp.type = 'G'
)
BEGIN
    RAISERROR('DBA database user does not match the group login SID.',16,1);
    RETURN;
END;

IF NOT EXISTS (
    SELECT 1
    FROM sys.database_role_members rm
    JOIN sys.database_principals r
      ON r.principal_id = rm.role_principal_id
    JOIN sys.database_principals m
      ON m.principal_id = rm.member_principal_id
    WHERE r.name = N'db_owner'
      AND m.name = $GroupLiteral
)
BEGIN
    ALTER ROLE [db_owner] ADD MEMBER $GroupId;
END;
"@
                }
            }
            else {
                foreach ($Role in @("setupadmin", "processadmin")) {
                    $RoleId = Sql-Identifier $Role
                    $RoleLiteral = Sql-Literal $Role

                    $Operations += [PSCustomObject]@{
                        Name = "Server role: $Role"
                        Query = @"
IF ISNULL(IS_SRVROLEMEMBER($RoleLiteral,$GroupLiteral),0) <> 1
BEGIN
    ALTER SERVER ROLE $RoleId ADD MEMBER $GroupId;
END;
"@
                    }
                }

                foreach ($Permission in @(
                    "ADMINISTER BULK OPERATIONS"
                    "ALTER ANY CONNECTION"
                    "ALTER ANY CREDENTIAL"
                    "ALTER ANY EVENT SESSION"
                    "ALTER ANY LINKED SERVER"
                    "ALTER ANY LOGIN"
                    "ALTER ANY SERVER AUDIT"
                    "ALTER ANY SERVER ROLE"
                    "ALTER SERVER STATE"
                    "ALTER TRACE"
                    "CONNECT SQL"
                    "CREATE ANY DATABASE"
                    "VIEW ANY DATABASE"
                    "VIEW ANY DEFINITION"
                    "VIEW SERVER STATE"
                )) {
                    $Operations += [PSCustomObject]@{
                        Name = "Server grant: $Permission"
                        Query = "GRANT $Permission TO $GroupId;"
                    }
                }

                $Operations += [PSCustomObject]@{
                    Name = "msdb user and SQLAgentOperatorRole"
                    Query = @"
USE [msdb];

IF DATABASE_PRINCIPAL_ID($GroupLiteral) IS NULL
BEGIN
    CREATE USER $GroupId FOR LOGIN $GroupId;
END;

IF NOT EXISTS (
    SELECT 1
    FROM sys.database_principals dp
    JOIN sys.server_principals sp ON sp.sid = dp.sid
    WHERE dp.name = $GroupLiteral
      AND sp.name = $GroupLiteral
      AND sp.type = 'G'
)
BEGIN
    RAISERROR('msdb DBA user does not match the group login SID.',16,1);
    RETURN;
END;

IF NOT EXISTS (
    SELECT 1
    FROM sys.database_role_members rm
    JOIN sys.database_principals r
      ON r.principal_id = rm.role_principal_id
    JOIN sys.database_principals m
      ON m.principal_id = rm.member_principal_id
    WHERE r.name = N'SQLAgentOperatorRole'
      AND m.name = $GroupLiteral
)
BEGIN
    ALTER ROLE [SQLAgentOperatorRole] ADD MEMBER $GroupId;
END;
"@
                }

                foreach ($Procedure in @(
                    "rds_backup_database"
                    "rds_restore_database"
                    "sp_delete_database_backuphistory"
                    "rds_task_status"
                    "rds_cdc_disable_db"
                    "rds_cdc_enable_db"
                )) {
                    $ProcedureId = Sql-Identifier $Procedure

                    $Operations += [PSCustomObject]@{
                        Name = "msdb EXECUTE: $Procedure"
                        Query = @"
USE [msdb];
GRANT EXECUTE ON OBJECT::[dbo].$ProcedureId TO $GroupId;
"@
                    }
                }
            }

            # Attempt every operation independently.
            foreach ($Operation in $Operations) {
                try {
                    Invoke-Sql Target $Operation.Query | Out-Null

                    Report $Scope $Group RdsDbaPermissions Applied `
                        $Operation.Name
                }
                catch {
                    $Succeeded = $false

                    Report $Scope $Group RdsDbaPermissions Error `
                        ($Operation.Name + ": " + $_.Exception.Message)
                }
            }
        }
        catch {
            $Succeeded = $false

            Report $Scope $Group RdsDbaPermissions Error `
                $_.Exception.Message
        }
    }

    if (-not $Succeeded) {
        $script:SecurityProblem = $true
    }

    return $Succeeded
}

function Show-MigrationTimingSummary {
    param(
        [datetime]$RunStarted,
        [string]$CsvPath
    )

    $RunFinished = Get-Date

    Write-Host "`n========== RUN TIMING SUMMARY ==========" `
        -ForegroundColor Cyan

    Write-Host ("Phase:   {0}" -f $Phase)
    Write-Host ("Started: {0}" -f $RunStarted.ToString("yyyy-MM-dd HH:mm:ss"))
    Write-Host ("Ended:   {0}" -f $RunFinished.ToString("yyyy-MM-dd HH:mm:ss"))
    Write-Host (
        "Elapsed: {0:N2} minutes" -f
        ($RunFinished - $RunStarted).TotalMinutes
    )

    if (-not (Test-Path -LiteralPath $CsvPath -PathType Leaf)) {
        Write-Host "No timed steps were recorded."
        return
    }

    $CurrentRunRows = @(
        foreach ($Row in @(Import-Csv -LiteralPath $CsvPath)) {
            $Started = [datetime]::MinValue

            if (
                [datetime]::TryParse(
                    [string]$Row.Started,
                    [ref]$Started
                )
            ) {
                if (
                    $Started -ge $RunStarted -and
                    $Started -le $RunFinished
                ) {
                    $Row
                }
            }
        }
    )

    if ($CurrentRunRows.Count -eq 0) {
        Write-Host "No timed steps were recorded for this run."
        return
    }

    Write-Host "`nStep durations:" -ForegroundColor Cyan

    $CurrentRunRows |
        Select-Object Database, Step, Status, Minutes |
        Format-Table -AutoSize -Wrap |
        Out-Host

    Write-Host "Totals by database:" -ForegroundColor Cyan

    $CurrentRunRows |
        Group-Object Database |
        ForEach-Object {
            $TotalMinutes = (
                $_.Group |
                    ForEach-Object {
                        [double]::Parse(
                            [string]$_.Minutes,
                            [Globalization.CultureInfo]::InvariantCulture
                        )
                    } |
                    Measure-Object -Sum
            ).Sum

            [PSCustomObject]@{
                Database = $_.Name
                TimedSteps = $_.Count
                FailedSteps = @(
                    $_.Group |
                        Where-Object { $_.Status -eq "FAILED" }
                ).Count
                Minutes = [math]::Round($TotalMinutes, 2)
            }
        } |
        Format-Table -AutoSize |
        Out-Host

    Write-Host (
        "Elapsed time includes prompts and untimed work; " +
        "database totals include only recorded timed steps."
    )

    Write-Host "Timing CSV: $CsvPath"
}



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
    CONVERT(nvarchar(128),p.type) COLLATE DATABASE_DEFAULT AS Parent,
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
    m.name COLLATE DATABASE_DEFAULT,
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
    p.class_desc COLLATE DATABASE_DEFAULT,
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
    Set-SourceOwnerAccessAsDbOwner -Entry $Entry

    Write-Host (
        "[$($Entry.Database)] Security reconciliation: " +
        $Entry.SecurityReconciliationStatus
    )
}

function Set-SourceOwnerAccessAsDbOwner {
    param($Entry)

    $Database = [string]$Entry.Database

    try {
        # Use the saved baseline, not an assumption about the
        # current source database owner.
        $BaselineProperty = (
            $Entry.PSObject.Properties["DatabaseSecurityBaseline"]
        )

        if ($null -eq $BaselineProperty) {
            throw (
                "No source security baseline exists. " +
                "Owner-access migration cannot be verified."
            )
        }

        $OwnerRows = @(
            $Entry.DatabaseSecurityBaseline.Rows |
                Where-Object {
                    $_.Category -eq "Ownership" -and
                    $_.Parent -eq "DATABASE"
                }
        )

        if ($OwnerRows.Count -ne 1) {
            throw "Cannot identify one source database-owner SID."
        }

        $OwnerSid = [string]$OwnerRows[0].D1

        if ($OwnerSid -notmatch '^0x([0-9A-Fa-f]{2})+$') {
            throw "The recorded source-owner SID is invalid."
        }

        # Resolve the recorded owner SID to a source login.
        $SourceLogins = @(Invoke-Sql Source @"
SELECT
    p.name,
    p.type,
    CONVERT(nvarchar(128),SERVERPROPERTY('MachineName')) AS MachineName
FROM sys.server_principals AS p
WHERE p.sid = CONVERT(varbinary(85), @OwnerSid, 1)
  AND p.type IN ('S','U','G');
"@ -Parameters @{ "@OwnerSid" = $OwnerSid })

        if ($SourceLogins.Count -ne 1) {
            throw (
                "Recorded source owner has no unique visible " +
                "SQL/Windows login. No access was granted."
            )
        }

        $SourceLogin = $SourceLogins[0]
        $LoginName = [string]$SourceLogin.name
        $LoginType = [string]$SourceLogin.type

        # Do not translate excluded system/local identities.
        $Excluded = (
            $OwnerSid -eq "0x01" -or
            $LoginName -imatch
                '^(##|NT SERVICE\\|NT AUTHORITY\\|BUILTIN\\)' -or
            $LoginName -in @("rdsadmin", "rdsa")
        )

        if ($LoginType -in @("U", "G")) {
            $Prefix = ($LoginName -split '\\', 2)[0]

            if (
                $LoginName -notmatch '\\' -or
                $Prefix -ieq [string]$SourceLogin.MachineName -or
                $Prefix -eq "."
            ) {
                $Excluded = $true
            }
        }

        $ExclusionSetting = $Config.PSObject.Properties["ExcludedLogins"]

        if (
            $null -ne $ExclusionSetting -and
            $LoginName -in @($ExclusionSetting.Value)
        ) {
            $Excluded = $true
        }

        if ($Excluded) {
            throw (
                "Source owner '$LoginName' is an excluded identity. " +
                "An approved replacement is required."
            )
        }

        # Find the target login by SID/type, not just by name.
        $TargetLogins = @(Invoke-Sql Target @"
SELECT name, type
FROM sys.server_principals
WHERE sid = CONVERT(varbinary(85), @OwnerSid, 1)
  AND type = @LoginType;
"@ -Parameters @{
            "@OwnerSid" = $OwnerSid
            "@LoginType" = $LoginType
        })

        if ($TargetLogins.Count -ne 1) {
            throw (
                "Source owner '$LoginName' has no unique matching " +
                "target login SID/type. No access was granted."
            )
        }

        if ((Get-DatabaseState $Database) -ne "ONLINE") {
            throw "Target database must be ONLINE."
        }

        $TargetLoginName = [string]$TargetLogins[0].name
        $DatabaseId = Sql-Identifier $Database

        $Results = @(Invoke-Sql Target @"
USE $DatabaseId;

DECLARE @ExpectedSid varbinary(85);
DECLARE @UserName sysname;
DECLARE @Sql nvarchar(max);
DECLARE @OwnerBefore varbinary(85);

SET @ExpectedSid = CONVERT(varbinary(85), @OwnerSid, 1);

SELECT @OwnerBefore = owner_sid
FROM sys.databases
WHERE database_id = DB_ID();

-- Already the target owner: no replacement grant is needed.
IF @OwnerBefore = @ExpectedSid
BEGIN
    SELECT N'AlreadyTargetOwner' AS Outcome;
    RETURN;
END;

IF (
    SELECT COUNT(*)
    FROM sys.database_principals
    WHERE sid = @ExpectedSid
      AND type = @LoginType
) > 1
BEGIN
    RAISERROR('Multiple database users match the owner SID.',16,1);
    RETURN;
END;

SELECT @UserName = name
FROM sys.database_principals
WHERE sid = @ExpectedSid
  AND type = @LoginType;

IF @UserName IS NULL
BEGIN
    IF DATABASE_PRINCIPAL_ID(@TargetLoginName) IS NOT NULL
    BEGIN
        RAISERROR(
            'Target database-user name belongs to another identity.',
            16,1
        );
        RETURN;
    END;

    SET @Sql =
        N'CREATE USER ' + QUOTENAME(@TargetLoginName)
        + N' FOR LOGIN ' + QUOTENAME(@TargetLoginName) + N';';

    EXEC sys.sp_executesql @Sql;
    SET @UserName = @TargetLoginName;
END;

IF NOT EXISTS (
    SELECT 1
    FROM sys.database_role_members AS rm
    JOIN sys.database_principals AS r
        ON r.principal_id = rm.role_principal_id
    JOIN sys.database_principals AS m
        ON m.principal_id = rm.member_principal_id
    WHERE r.name = N'db_owner'
      AND m.name = @UserName
      AND m.sid = @ExpectedSid
)
BEGIN
    EXEC sys.sp_addrolemember
        @rolename = N'db_owner',
        @membername = @UserName;
END;

IF NOT EXISTS (
    SELECT 1
    FROM sys.database_role_members AS rm
    JOIN sys.database_principals AS r
        ON r.principal_id = rm.role_principal_id
    JOIN sys.database_principals AS m
        ON m.principal_id = rm.member_principal_id
    WHERE r.name = N'db_owner'
      AND m.name = @UserName
      AND m.sid = @ExpectedSid
)
BEGIN
    RAISERROR('db_owner membership verification failed.',16,1);
    RETURN;
END;

IF EXISTS (
    SELECT 1
    FROM sys.databases
    WHERE database_id = DB_ID()
      AND owner_sid <> @OwnerBefore
)
BEGIN
    RAISERROR('Target ownership changed unexpectedly.',16,1);
    RETURN;
END;

SELECT N'SourceOwnerAccessPreservedAsDbOwner' AS Outcome;
"@ -Parameters @{
            "@OwnerSid" = $OwnerSid
            "@LoginType" = $LoginType
            "@TargetLoginName" = $TargetLoginName
        })

        if ($Results.Count -ne 1) {
            throw "Owner-access verification returned an unexpected result."
        }

        Set-Property $Entry SourceOwnerAccessStatus `
            ([string]$Results[0].Outcome)

        Report $Database $TargetLoginName SourceOwnerAccess Applied `
            (
                "$($Results[0].Outcome). " +
                "Verified by SID. Target ownership was not changed."
            )
    }
    catch {
        Set-Property $Entry SourceOwnerAccessStatus "ReviewRequired"
        $Entry.SecurityStatus = "ReviewRequired"
        $script:SecurityProblem = $true

        Report $Database "" SourceOwnerAccess Error `
            $_.Exception.Message
    }

    Save-State
}

# ---------------- MAIN ----------------
$RunStarted = Get-Date

try {
    try {
        $Lock=[IO.File]::Open(
            "$StatePath.lock",[IO.FileMode]::OpenOrCreate,
            [IO.FileAccess]::ReadWrite,[IO.FileShare]::None
        )
    } catch { throw "Cannot acquire migration lock; another run may be active." }

    Start-Transcript -Path $LogPath | Out-Null
    $TranscriptStarted=$true

    if ($TargetAuthentication -eq "SQL") {
        $script:TargetCredential=Get-Credential -Message "SQL login for $TargetInstance"
        if ($null -eq $script:TargetCredential) { throw "Credentials cancelled." }
    }

    $wi=[Security.Principal.WindowsIdentity]::GetCurrent()
    try { Write-Host "Windows context: $($wi.Name)" }
    finally { $wi.Dispose() }

    if ($Phase -notin @("RecoverStaged","RepairUsers")) {
        $s=@(Invoke-Sql Source @"
SELECT CONVERT(nvarchar(128),SERVERPROPERTY('ServerName')) AS N;
"@)
        $t=@(Invoke-Sql Target @"
SELECT CONVERT(nvarchar(128),SERVERPROPERTY('ServerName')) AS N;
"@)
        if ($s.Count -ne 1 -or $t.Count -ne 1 -or
            -not $s[0].N -or -not $t[0].N -or $s[0].N -ieq $t[0].N) {
            throw "Invalid or identical source/target identities."
        }
    }

    if ($Phase -in @("StageFull","FullAndRecover","Cutover")) {
        if (-not (Test-Path -LiteralPath $BackupReadDirectory -PathType Container)) {
            throw "Runner cannot read backup folder."
        }
        $Compression=Get-Compression
        if ($TargetType -eq "RDS") {
            Get-Command aws -ErrorAction Stop | Out-Null
        }
    }

    switch ($Phase) {
        "Preflight" {
            Build-LoginPlan
            $names=@(Get-Selection)
            Invoke-DatabasePreflight $names
            Write-Host "Report only; no target changes: $ReportPath"
        }
        "SyncLogins" {
            if (Test-Path -LiteralPath $StatePath) {
                Read-State
                Copy-Item -LiteralPath $StatePath `
                    -Destination "$StatePath.before-logins-$RunId.bak"
            } else {
                # Standalone instance migration; no database plan yet.
                $script:State=[PSCustomObject]@{
                    SchemaVersion=2
                    Configuration=[PSCustomObject]$Identity
                    Created=(Get-Date).ToString("o")
                    Databases=@()
                    ManagedLogins=@()
                    LoginMetadata=@()
                    InstanceSecurityStatus="NotChecked"
                }
                Save-State
            }
            Sync-InstanceLogins
            Set-LoginDefaults
        }
        { $_ -in @("StageFull","FullAndRecover") } {
            $workflow="Differential"
            if ($Phase -eq "FullAndRecover") { $workflow="FullOnly" }

            if (Test-Path -LiteralPath $StatePath) {
                Read-State
                if (@($script:State.Databases).Count -eq 0) {
                    if ($Resume) { throw "No database staging plan to resume." }
                    $names=@(Get-Selection)
                    foreach ($n in $names) {
                        if ((Get-DatabaseState $n) -ne "ABSENT") {
                            throw "Target already exists: $n"
                        }
                    }
                    # Preserve instance login intent/default metadata.
                    $managed=@($script:State.ManagedLogins)
                    $meta=@($script:State.LoginMetadata)
                    Copy-Item -LiteralPath $StatePath `
                        -Destination "$StatePath.before-plan-$RunId.bak"
                    Confirm-Step "Create database plan for $($names -join ', ')?"
                    New-Plan $names $workflow
                    $script:State.ManagedLogins=$managed
                    $script:State.LoginMetadata=$meta
                    Save-State
                } else {
                    if (-not $Resume) {
                        Confirm-Step "Existing state found. Resume saved staging plan?"
                    }
                    if ((Get-Workflow) -ne $workflow) {
                        throw "Saved workflow differs from requested phase."
                    }
                    if ($AllDatabases) { throw "Omit -AllDatabases on resume." }
                    if ($DatabaseNames) {
                        $diff=@(Compare-Object `
                            @($script:State.Databases.Database | Sort-Object -Unique) `
                            @($DatabaseNames | Sort-Object -Unique))
                        if ($diff.Count) { throw "Resume selection differs." }
                    }
                    Copy-Item -LiteralPath $StatePath `
                        -Destination "$StatePath.before-resume-$RunId.bak"
                }
            } else {
                if ($Resume) { throw "No state exists to resume." }
                $names=@(Get-Selection)
                foreach ($n in $names) {
                    if ((Get-DatabaseState $n) -ne "ABSENT") {
                        throw "Target already exists: $n"
                    }
                }
                Confirm-Step @"
Create $workflow migration plan for: $($names -join ', ')?

Confirm restore-version compatibility, encryption prerequisites,
source/target service-account share access and target data/log storage.
Keep file layouts stable through differential cutover.
For production FullAndRecover, source writes must already be stopped.
No target will be dropped or intentionally overwritten.
"@
                New-Plan $names $workflow
            }

            # Validate source users before changing target logins.
            $script:TargetLogins=@(Get-Logins Target)
            Invoke-DatabasePreflight @($script:State.Databases.Database) `
                -SaveInventory
            Sync-InstanceLogins

            Confirm-Step @"
Continue database migration after reviewing ${ReportPath}?

Login creation is complete except reported exclusions/review items.
StageFull leaves databases RESTORING.
FullAndRecover creates ONLINE copies and ends differential staging.
For RDS coordinate snapshots so none interrupt the full/diff sequence.
"@
            foreach ($e in $script:State.Databases) {
                if ($Phase -eq "FullAndRecover" -and $e.Status -eq "ONLINE") {
                    Invoke-RecoverAndRepair $e
                    continue
                }
                Invoke-Stage $e
                if ($Phase -eq "FullAndRecover") { Invoke-RecoverAndRepair $e }
            }
        }
        "RecoverStaged" {
            Read-State
            $entries=@(Get-Entries)
            if ($entries.Count -eq 0) { throw "No staged databases." }
            foreach ($e in $entries) {
                if ($e.Status -notin @("FULL_STAGED","DIFF_RESTORED","ONLINE")) {
                    throw "Uncertain checkpoint: $($e.Status)"
                }
            }
            Confirm-Step @"
Recover $($entries.Database -join ', ') and validate users?

Once ONLINE, a staged full cannot receive its pending differential
without restarting from the full restore.
If logins have not been migrated, run SyncLogins first.
Applications must remain disconnected until validation is complete.
"@
            foreach ($e in $entries) { Invoke-RecoverAndRepair $e }
        }
        "RepairUsers" {
            Read-State
            $entries=@(Get-Entries)
            if ($entries.Count -eq 0) { throw "No databases in saved plan." }
            Confirm-Step "Validate/repair configured user mappings without repeating restores?"
            foreach ($e in $entries) {
                if ($e.Status -ne "ONLINE" -or
                    (Get-DatabaseState $e.Database) -ne "ONLINE") {
                    throw "Requires confirmed ONLINE checkpoint: $($e.Database)"
                }
                Invoke-PostRecoverySecurity $e
            }
        }
        "Cutover" {
            Read-State
            if ((Get-Workflow) -ne "Differential") {
                throw "FullOnly workflow cannot use Cutover."
            }
            $entries=@(Get-Entries)
            if ($entries.Count -eq 0) { throw "No staged databases." }
            foreach ($e in $entries) {
                if ($e.Status -ne "FULL_STAGED" -or
                    (Get-DatabaseState $e.Database) -ne "RESTORING") {
                    throw "Cutover requires confirmed FULL_STAGED/RESTORING."
                }
            }
            $script:TargetLogins=@(Get-Logins Target)
            Invoke-DatabasePreflight @($entries.Database) -SaveInventory
            Sync-InstanceLogins

            Confirm-Step @"
CUTOVER: $($entries.Database -join ', ')

ALL source application writes and modifying jobs must be stopped.
Keep them stopped through validation and the recovery/rollback decision.
Full-backup differential bases and file layouts must be unchanged.
Coordinate RDS snapshots throughout full/differential restore.
Review $ReportPath.
Recovery is sequential, not atomic. Keep target applications disconnected.
"@
            foreach ($e in $entries) {
                $token=[guid]::NewGuid().ToString("N")
                Set-BackupPaths $e Diff "$($e.FileToken)-$token-Diff.bak"
                if (Test-Path -LiteralPath $e.DiffReadPath) {
                    throw "Differential backup already exists."
                }
                Set-DatabaseSecurityBaseline -Entry $e -Reason "BeforeDifferentialBackup"
                $e.Status="DIFF_BACKUP_RUNNING"; Save-State
                $db=Sql-Identifier $e.Database
                $path=Sql-Literal $e.DiffPath
                Invoke-Timed $e.Database "Differential backup" {
                    Invoke-Sql Source "BACKUP DATABASE $db TO DISK=$path WITH DIFFERENTIAL,$Compression,CHECKSUM,STATS=10;"
                }
                Assert-DatabaseSecurityBaselineStable -Entry $e
                Assert-File $e.DiffReadPath
                $m=Get-BackupMetadata $e Diff
                if ($m.BackupType -ne "I" -or
                    $m.DatabaseBackupLsn -ne $e.FullCheckpointLsn -or
                    $m.DatabaseGuid -ne $e.DatabaseGuid) {
                    throw "Differential identity/base mismatch."
                }
                $e.Status="DIFF_BACKED_UP"; Save-State
            }
            foreach ($e in $entries) {
                if ($TargetType -eq "RDS") {
                    $e.Status="DIFF_UPLOAD_RUNNING"; Save-State
                    Invoke-Timed $e.Database "Upload differential" {
                        Send-S3 $e Diff
                    }
                    $e.Status="DIFF_UPLOADED"; Save-State
                }
                Invoke-Timed $e.Database "Restore differential NORECOVERY" {
                    Invoke-Restore $e DIFFERENTIAL
                }
                if ((Get-DatabaseState $e.Database) -ne "RESTORING") {
                    throw "Expected RESTORING after differential."
                }
                $e.Status="DIFF_RESTORED"; Save-State
            }
            foreach ($e in $entries) { Invoke-RecoverAndRepair $e }
        }
    }

    if ($null -ne $script:State) {
        $script:State.Databases |
            Select-Object Database,Status,SecurityStatus,SecurityReconciliationStatus,LastTaskId |
            Format-Table -AutoSize | Out-Host
        Write-Host "Instance security: $($script:State.InstanceSecurityStatus)"
        if ($script:State.InstanceSecurityStatus -in @("ReviewRequired","Error")) {
            $script:SecurityProblem=$true
        }
    }
    Write-Host "State: $StatePath"
    Write-Host "Report: $ReportPath"
    Write-Host "Log: $LogPath"
    if ($script:SecurityProblem) {
        throw "Operations completed to the recorded checkpoints, but security findings remain. Review the report. Do not repeat restores to fix logins."
    }
    Write-Host "Phase complete. Validate effective application access separately." `
        -ForegroundColor Green
} catch {
    Write-Warning @"
Migration paused/stopped. State and backup files are preserved.

Do not delete state, drop databases or recover targets just to clear an error.
SyncLogins can retry login migration without repeating database restores.
StageFull/FullAndRecover support guarded -Resume.
Uncertain restores/recoveries and interrupted Cutover require DBA reconciliation.
RESTORING alone does not prove a restore completed.
A timed-out request or RDS task may still be running.
ONLINE security issues can be addressed with SyncLogins / RepairUsers.

Keep source writes stopped after production cutover starts until a deliberate
validation/recovery/rollback decision is made.

State: $StatePath
Report: $ReportPath
Log: $LogPath
"@
    throw
}
finally {
    try {
        # Print before stopping the transcript so the summary
        # is included in the execution log.
        if ($TranscriptStarted) {
            Show-MigrationTimingSummary `
                -RunStarted $RunStarted `
                -CsvPath $TimingPath
        }
    }
    catch {
        Write-Warning (
            "Could not display the timing summary: " +
            $_.Exception.Message
        )
    }
    finally {
        try {
            if ($TranscriptStarted) {
                Stop-Transcript | Out-Null
            }
        }
        finally {
            if ($null -ne $Lock) {
                $Lock.Dispose()
            }
        }
    }
}
