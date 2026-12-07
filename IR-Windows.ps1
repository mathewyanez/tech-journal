<#
.SYNOPSIS
    IR-Windows.ps1 - Banana Republic Inc. (BanRepInc.local) incident response collector
.DESCRIPTION
    Read-only evidence collection for Windows hosts (BR-FS01, BR-WKS01, BR-DC01).
    Collects volatile data, persistence, Security/Sysmon/PowerShell events, SMB activity,
    writes a findings summary, then hashes everything (SHA-256) and zips it for chain of custody.
    Nothing on the host is changed except the new output folder.
.PARAMETER Hours
    How far back to pull event logs (default 24 hours).
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File C:\IR\IR-Windows.ps1 -Hours 6
.NOTES
    SYS-255 Final Project - run as a Domain Admin in an elevated PowerShell window.
#>
param([int]$Hours = 24)

# ---------- Setup ----------
$ErrorActionPreference = "SilentlyContinue"
$Host_    = $env:COMPUTERNAME
$Stamp    = Get-Date -Format "yyyy-MM-dd_HHmm"
$Root     = "C:\IR"
$OutDir   = Join-Path $Root "$($Host_)_$Stamp"
$Since    = (Get-Date).AddHours(-$Hours)
New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
Start-Transcript -Path "$OutDir\00_transcript.txt" | Out-Null

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { Write-Warning "Not running as administrator - Security log and some sections will be empty." }

Write-Host "=== Banana Republic Inc. IR Collector ===" -ForegroundColor Cyan
Write-Host "Host: $Host_   Analyst: $env:USERDOMAIN\$env:USERNAME   Window: last $Hours h"
Write-Host "Output: $OutDir`n"

# Save a section to a numbered text file; never stop the script on a failed section
function Save-Text($Name, [scriptblock]$Block) {
    Write-Host "[+] $Name"
    try   { & $Block | Out-File "$OutDir\$Name.txt" -Width 400 -Encoding utf8 }
    catch { "ERROR collecting $Name : $_" | Out-File "$OutDir\$Name.txt" }
}
# Save a section as CSV (easier to sort/filter later)
function Save-Csv($Name, [scriptblock]$Block) {
    Write-Host "[+] $Name"
    try   { & $Block | Export-Csv "$OutDir\$Name.csv" -NoTypeInformation -Encoding utf8 }
    catch { "ERROR collecting $Name : $_" | Out-File "$OutDir\$Name.error.txt" }
}
# Turn an event into a flat object with its named EventData fields
function Convert-Event($e) {
    $x = [xml]$e.ToXml()
    $o = [ordered]@{ TimeCreated = $e.TimeCreated; Id = $e.Id; Machine = $e.MachineName }
    foreach ($d in $x.Event.EventData.Data) { if ($d.Name) { $o[$d.Name] = $d.'#text' } }
    [pscustomobject]$o
}

# ---------- 1. System ----------
Save-Text "01_system_info" {
    "Collected (local): $(Get-Date)"
    "Collected (UTC):   $((Get-Date).ToUniversalTime())"
    "Time zone:         $((Get-TimeZone).Id)"
    Get-CimInstance Win32_OperatingSystem | Select-Object CSName, Caption, Version, LastBootUpTime
    Get-CimInstance Win32_ComputerSystem  | Select-Object Domain, PartOfDomain, Manufacturer, Model
    ipconfig /all
}

# ---------- 2. Users and sessions ----------
Save-Text "02_users_sessions" {
    "--- Interactive sessions (quser) ---"; quser 2>&1
    "`n--- Local Administrators ---"; Get-LocalGroupMember Administrators | Select-Object Name, ObjectClass, PrincipalSource
    "`n--- Local accounts ---"; Get-LocalUser | Select-Object Name, Enabled, LastLogon
}

# ---------- 3. SMB activity (most important on BR-FS01) ----------
Save-Text "03_smb_activity" {
    "--- Shares ---";              Get-SmbShare | Select-Object Name, Path, Description
    "`n--- Share permissions ---"; Get-SmbShare | Where-Object { $_.Name -notmatch '\$$' } | ForEach-Object { Get-SmbShareAccess -Name $_.Name } | Select-Object Name, AccountName, AccessControlType, AccessRight
    "`n--- Who is connected right now ---"; Get-SmbSession  | Select-Object ClientComputerName, ClientUserName, NumOpens, SecondsExists
    "`n--- Files open right now ---";       Get-SmbOpenFile | Select-Object ClientComputerName, ClientUserName, Path
    "`n--- Mapped drives on this host ---"; Get-SmbMapping  | Select-Object LocalPath, RemotePath, Status
}

# ---------- 4. Processes (with command line, parent and hash) ----------
Save-Csv "04_processes" {
    $procs = Get-CimInstance Win32_Process
    foreach ($p in $procs) {
        $owner = Invoke-CimMethod -InputObject $p -MethodName GetOwner
        [pscustomobject]@{
            PID         = $p.ProcessId
            ParentPID   = $p.ParentProcessId
            Name        = $p.Name
            User        = if ($owner.User) { "$($owner.Domain)\$($owner.User)" } else { "" }
            Started     = $p.CreationDate
            Path        = $p.ExecutablePath
            CommandLine = $p.CommandLine
            SHA256      = if ($p.ExecutablePath) { (Get-FileHash $p.ExecutablePath -Algorithm SHA256).Hash } else { "" }
        }
    }
}

# ---------- 5. Network ----------
Save-Csv "05_network_connections" {
    $names = @{}; Get-Process | ForEach-Object { $names[$_.Id] = $_.ProcessName }
    Get-NetTCPConnection | Select-Object LocalAddress, LocalPort, RemoteAddress, RemotePort, State,
        OwningProcess, @{n='Process';e={$names[[int]$_.OwningProcess]}}
}
Save-Text "05b_network_misc" {
    "--- ARP cache ---"; arp -a
    "`n--- DNS cache ---"; Get-DnsClientCache | Select-Object Entry, Data | Sort-Object Entry -Unique
    "`n--- Routes ---"; route print
}

# ---------- 6. Persistence ----------
Save-Csv "06_services" {
    Get-CimInstance Win32_Service | Select-Object Name, DisplayName, State, StartMode, StartName, PathName
}
Save-Csv "06b_scheduled_tasks" {
    Get-ScheduledTask | Where-Object { $_.TaskPath -notlike '\Microsoft\*' } | ForEach-Object {
        [pscustomobject]@{ Task = $_.TaskPath + $_.TaskName; State = $_.State; Author = $_.Author
                           Action = ($_.Actions | ForEach-Object { "$($_.Execute) $($_.Arguments)" }) -join ' | ' }
    }
}
Save-Text "06c_run_keys" {
    foreach ($k in 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Run',
                   'HKLM:\Software\Microsoft\Windows\CurrentVersion\RunOnce',
                   'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run',
                   'HKCU:\Software\Microsoft\Windows\CurrentVersion\RunOnce') {
        "--- $k ---"; Get-ItemProperty $k | Select-Object * -ExcludeProperty PS*
    }
}

# ---------- 7. Security log events ----------
# 4624 logon, 4625 failed logon, 4648 explicit creds, 4672 admin logon, 4720/4726 account created/deleted,
# 4740 lockout, 4663 object access, 5140 share accessed, 5145 share file access check, 1102 log cleared
$SecIds = 4624,4625,4648,4672,4720,4726,4740,4663,5140,5145,1102
Write-Host "[+] 07_security_events (this can take a minute)"
$sec = Get-WinEvent -FilterHashtable @{ LogName='Security'; Id=$SecIds; StartTime=$Since } | ForEach-Object { Convert-Event $_ }
$sec | Export-Csv "$OutDir\07_security_events.csv" -NoTypeInformation -Encoding utf8

# ---------- 8. Sysmon events ----------
# 1 process create, 3 network connection, 11 file create, 23 file delete, 26 file delete detected
Write-Host "[+] 08_sysmon_events"
$sys = Get-WinEvent -FilterHashtable @{ LogName='Microsoft-Windows-Sysmon/Operational'; Id=1,3,11,23,26; StartTime=$Since } | ForEach-Object { Convert-Event $_ }
$sys | Export-Csv "$OutDir\08_sysmon_events.csv" -NoTypeInformation -Encoding utf8

# ---------- 9. PowerShell script block logging ----------
Save-Csv "09_powershell_4104" {
    Get-WinEvent -FilterHashtable @{ LogName='Microsoft-Windows-PowerShell/Operational'; Id=4104; StartTime=$Since } |
        Select-Object TimeCreated, Id, @{n='ScriptBlock';e={ $_.Properties[2].Value }}
}

# ---------- 10. Shadow copies ----------
Save-Text "10_shadow_copies" { vssadmin list shadows }

# ---------- 11. Raw log copies (for DeepBlueCLI / Event Viewer) ----------
Write-Host "[+] 11_raw_evtx"
New-Item -ItemType Directory -Path "$OutDir\evtx" -Force | Out-Null
wevtutil epl Security "$OutDir\evtx\Security.evtx"
wevtutil epl System   "$OutDir\evtx\System.evtx"
wevtutil epl "Microsoft-Windows-Sysmon/Operational"     "$OutDir\evtx\Sysmon.evtx"
wevtutil epl "Microsoft-Windows-PowerShell/Operational" "$OutDir\evtx\PowerShell.evtx"

# ---------- 12. Findings summary ----------
Write-Host "[+] 00_SUMMARY"
$net = $sec | Where-Object { $_.Id -eq 4624 -and $_.LogonType -eq '3' -and $_.TargetUserName -notmatch '\$$' -and $_.IpAddress -notin '-','::1','127.0.0.1' }
$summary = @()
$summary += "BANANA REPUBLIC INC. - IR SUMMARY"
$summary += "Host: $Host_    Collected: $(Get-Date)    Window: last $Hours h    Analyst: $env:USERDOMAIN\$env:USERNAME"
$summary += ""
$summary += "[1] Network logons by account and source IP (4624 type 3)"
$summary += ($net | Group-Object TargetUserName, IpAddress | Sort-Object Count -Descending |
             Select-Object Count, @{n='Account, Source IP';e={$_.Name}} | Format-Table -AutoSize | Out-String)
$multi = $net | Group-Object TargetUserName | Where-Object { ($_.Group.IpAddress | Sort-Object -Unique).Count -gt 1 }
$summary += "[2] ALERT - accounts that logged on from more than one IP (possible stolen credentials)"
if ($multi) { foreach ($m in $multi) { $summary += "    $($m.Name): " + (($m.Group.IpAddress | Sort-Object -Unique) -join ', ') } }
else        { $summary += "    none" }
$summary += ""
$summary += "[3] Failed logons (4625)"
$summary += ($sec | Where-Object Id -eq 4625 | Group-Object TargetUserName, IpAddress |
             Select-Object Count, @{n='Account, Source IP';e={$_.Name}} | Format-Table -AutoSize | Out-String)
$summary += "[4] Share access DENIED (5145 audit failure)"
$denied = Get-WinEvent -FilterHashtable @{ LogName='Security'; Id=5145; Keywords=4503599627370496; StartTime=$Since } | ForEach-Object { Convert-Event $_ }
$summary += ($denied | Select-Object TimeCreated, SubjectUserName, IpAddress, ShareName, RelativeTargetName | Format-Table -AutoSize | Out-String)
$summary += "[5] Files read/changed under audit (4663)"
$summary += ($sec | Where-Object Id -eq 4663 | Select-Object TimeCreated, SubjectUserName, ObjectName, AccessList | Format-Table -AutoSize | Out-String)
$summary += "[6] Sysmon file creates/deletes on the shares (11, 23, 26)"
$summary += ($sys | Where-Object { $_.Id -in 11,23,26 -and $_.TargetFilename -like 'C:\Shares\*' } |
             Select-Object TimeCreated, Id, User, Image, TargetFilename | Format-Table -AutoSize | Out-String)
$summary += "[7] Security log cleared (1102)"
$cleared = $sec | Where-Object Id -eq 1102
$summary += $(if ($cleared) { ($cleared | Select-Object TimeCreated, SubjectUserName | Out-String) } else { "    none" })
$summary += ""
$summary += "[8] Shadow copies present: " + ((vssadmin list shadows | Select-String 'Shadow Copy ID').Count)
$summary | Out-File "$OutDir\00_SUMMARY.txt" -Width 400 -Encoding utf8

# ---------- 13. Chain of custody: hash + zip ----------
Stop-Transcript | Out-Null
Write-Host "[+] Hashing evidence (SHA-256)"
Get-ChildItem $OutDir -Recurse -File | Get-FileHash -Algorithm SHA256 |
    Select-Object Hash, @{n='File';e={ $_.Path.Replace("$OutDir\", '') }} |
    Export-Csv "$OutDir\99_manifest_sha256.csv" -NoTypeInformation -Encoding utf8
$Zip = "$OutDir.zip"
Compress-Archive -Path "$OutDir\*" -DestinationPath $Zip -Force
$ZipHash = (Get-FileHash $Zip -Algorithm SHA256).Hash
"$ZipHash  $(Split-Path $Zip -Leaf)" | Out-File "$Zip.sha256" -Encoding ascii

Write-Host "`n=== Collection complete ===" -ForegroundColor Green
Write-Host "Folder : $OutDir"
Write-Host "Zip    : $Zip"
Write-Host "SHA256 : $ZipHash"
Write-Host "Start with 00_SUMMARY.txt`n"
Get-Content "$OutDir\00_SUMMARY.txt" | Select-Object -First 40
