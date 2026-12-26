# Simulation test for .github/workflows/rdp.yml.
# Each step's script runs against fake Windows commands and a fake clock:
# nothing on the machine changes, no tunnel opens, and 6 hours take seconds.
param([string]$Workflow = "$PSScriptRoot\.github\workflows\rdp.yml")

$ErrorActionPreference = 'Stop'
Import-Module Microsoft.PowerShell.LocalAccounts   # for MemberExistsException

# ---------- read the steps out of the workflow ----------
$lines = Get-Content -Path $Workflow
$steps = [ordered]@{}
$name = $null
$inRun = $false
foreach ($line in $lines) {
    if ($line -match '^      - name: (.+)$') {
        $name = $Matches[1]; $steps[$name] = @{ Run = @(); If = '' }; $inRun = $false
    } elseif ($name -and $line -match '^        if: (.+)$') {
        $steps[$name].If = $Matches[1]
    } elseif ($name -and $line -match '^        run: \|\s*$') {
        $inRun = $true
    } elseif ($name -and $line -match '^        run: (.+)$') {
        $steps[$name].Run = @($Matches[1])
    } elseif ($inRun -and ($line -match '^          ' -or $line.Trim() -eq '')) {
        $steps[$name].Run += ($line -replace '^          ', '')
    } else {
        $inRun = $false
    }
}

# ---------- fake machine ----------
function Reset-Machine {
    $script:m = @{
        Users = @{ Administrator = $true }; Admins = @('Administrator'); Password = @{}; Enabled = @()
        Registry = @{}; Firewall = @(); Installed = $false; Status = 'Stopped'; Startup = 'Automatic'
        Installs = 0; Stops = 0; Starts = 0; Config = @(); ConfigValid = $true; TunnelUp = $true
        Now = [datetime]'2027-01-01T00:00:00'; Sleeps = @(); Output = @(); DropServiceAfter = 0
    }
    $env:RDP_USERNAME = 'Administrator'
    $env:RDP_PASSWORD = 'Fake-Test-Value-1!'
    $env:NGROK_AUTHTOKEN = 'fake-token-for-test'
}

function Get-LocalUser { [CmdletBinding()] param($Name) if ($m.Users[$Name]) { @{ Name = $Name } } }
function Set-LocalUser { [CmdletBinding()] param($Name, [securestring]$Password)
    $m.Password[$Name] = (New-Object PSCredential 'x', $Password).GetNetworkCredential().Password }
function New-LocalUser { [CmdletBinding()] param($Name, [securestring]$Password, [switch]$AccountNeverExpires)
    $m.Users[$Name] = $true; Set-LocalUser -Name $Name -Password $Password }
function Enable-LocalUser { [CmdletBinding()] param($Name) $m.Enabled += $Name }
function Add-LocalGroupMember { [CmdletBinding()] param($SID, $Member)
    if ($SID -ne 'S-1-5-32-544') { throw "Wrong group $SID" }
    if ($m.Admins -contains $Member) { throw [Microsoft.PowerShell.Commands.MemberExistsException]::new('already a member') }
    $m.Admins += $Member }
function Set-ItemProperty { [CmdletBinding()] param($Path, $Name, $Value) $m.Registry[$Name] = $Value }
function Enable-NetFirewallRule { [CmdletBinding()] param($DisplayGroup) $m.Firewall += $DisplayGroup }
function New-Item { [CmdletBinding()] param($ItemType, $Path, [switch]$Force) }
function icacls { }
function Invoke-WebRequest { [CmdletBinding()] param($Uri, $OutFile, [switch]$UseBasicParsing) }
function Expand-Archive { [CmdletBinding()] param([Parameter(Position = 0)]$Path, $DestinationPath, [switch]$Force) }
function Set-Content { [CmdletBinding()] param($Path, $Encoding, [Parameter(ValueFromPipeline = $true)]$Value)
    process { $m.Config += $Value } }
function Invoke-FakeNgrok {
    $global:LASTEXITCODE = 0
    if ($args[0] -eq 'config' -and -not $m.ConfigValid) { $global:LASTEXITCODE = 1 }
    if ($args[0] -eq 'service' -and $args[1] -eq 'install') { $m.Installed = $true; $m.Installs++ } }
function Get-Service { [CmdletBinding()] param([Parameter(Position = 0)]$Name)
    if ($m.Installed) { @{ Status = $m.Status } } }
function Start-Service { [CmdletBinding()] param([Parameter(Position = 0)]$Name)
    if (-not $m.Installed) { throw 'ngrok service is not installed' }
    $m.Status = 'Running'; $m.Starts++ }
function Stop-Service { [CmdletBinding()] param([Parameter(Position = 0)]$Name, [switch]$Force)
    $m.Status = 'Stopped'; $m.Stops++ }
function Set-Service { [CmdletBinding()] param([Parameter(Position = 0)]$Name, $StartupType) $m.Startup = $StartupType }
function Invoke-RestMethod { [CmdletBinding()] param([Parameter(Position = 0)]$Uri)
    if ($m.TunnelUp) { @{ tunnels = @(@{ public_url = 'tcp://fake:1' }) } } else { @{ tunnels = @() } } }
function Get-Date { $m.Now }
function Start-Sleep { [CmdletBinding()] param([double]$Seconds)
    $m.Sleeps += $Seconds; $m.Now = $m.Now.AddSeconds($Seconds)
    if ($m.Sleeps.Count -eq $m.DropServiceAfter) { $m.Status = 'Stopped' }
    if ($m.Sleeps.Count -gt 2000) { throw 'The loop does not end' } }
function Write-Host { $m.Output += ($args -join ' ') }

function Invoke-Step($title) {
    if (-not $steps.Contains($title)) { throw "Step not found: $title" }
    $code = $steps[$title].Run -join "`n"
    # Swap the real ngrok.exe for the fake; 'return' stops 'exit' from ending the test
    $code = $code.Replace('& "$dir\ngrok.exe"', 'Invoke-FakeNgrok') -replace '\bexit 0\b', 'return'
    & ([scriptblock]::Create($code))
}

# ---------- tiny test runner ----------
$script:passed = 0
$script:failed = 0
function Assert($condition, $message) { if (-not $condition) { throw $message } }
function Assert-Throws([scriptblock]$code, $pattern) {
    try { & $code } catch { Assert ($_.Exception.Message -match $pattern) "Wrong error: $($_.Exception.Message)"; return }
    throw "Expected an error matching '$pattern'"
}
function Test($title, [scriptblock]$body) {
    Reset-Machine
    try { & $body; $script:passed++; Microsoft.PowerShell.Utility\Write-Host "PASS  $title" }
    catch { $script:failed++; Microsoft.PowerShell.Utility\Write-Host "FAIL  $title -> $($_.Exception.Message)" }
}

$account = 'Set the administrator password and enable RDP'
$install = 'Install ngrok and start it as a service'
$confirm = 'Confirm the tunnel is up'
$hold = 'Keep the tunnel open for 6 hours'
$close = 'Close the tunnel'

Test 'Workflow is manual only and allows more than 6 hours' {
    $text = $lines -join "`n"
    Assert ($text -match '(?m)^  workflow_dispatch:') 'Manual trigger is missing'
    Assert ($text -notmatch '(?m)^  (push|pull_request|pull_request_target|schedule):') 'Has an automatic trigger'
    Assert ($text -match 'timeout-minutes: (\d+)' -and [int]$Matches[1] -gt 360) 'Job timeout is too short'
}
Test 'Steps are in the right order and the tunnel is always closed' {
    Assert ((@($steps.Keys) -join '|') -eq (@($account, $install, $confirm, $hold, $close) -join '|')) 'Unexpected steps or order'
    Assert ($steps[$close].If -eq 'always()') 'Close step must use always()'
}
Test 'Missing secrets stop the run before any change' {
    $env:RDP_PASSWORD = ''
    Assert-Throws { Invoke-Step $account } 'secrets are missing'
    Assert ($m.Password.Count -eq 0 -and $m.Registry.Count -eq 0) 'Machine was changed'
}
Test 'Existing Administrator gets the password and RDP is enabled' {
    Invoke-Step $account
    Assert ($m.Password['Administrator'] -eq $env:RDP_PASSWORD) 'Password not set'
    Assert ($m.Enabled -contains 'Administrator') 'Account not enabled'
    Assert ($m.Registry['fDenyTSConnections'] -eq 0) 'RDP not enabled'
    Assert ($m.Registry['UserAuthentication'] -eq 1) 'Network Level Authentication not on'
    Assert ($m.Firewall -contains 'Remote Desktop') 'Firewall rule not enabled'
}
Test 'A new account is created with administrator rights' {
    $env:RDP_USERNAME = 'labuser'
    Invoke-Step $account
    Assert $m.Users['labuser'] 'Account not created'
    Assert ($m.Admins -contains 'labuser') 'Not an administrator'
}
Test 'First install writes the config and starts the service' {
    Invoke-Step $install
    $config = $m.Config -join "`n"
    foreach ($part in 'version: 3', "authtoken: $env:NGROK_AUTHTOKEN", 'url: tcp://', 'url: 3389') {
        Assert ($config.Contains($part)) "Config is missing '$part'"
    }
    Assert ($m.Installs -eq 1 -and $m.Status -eq 'Running') 'Service not installed and running'
    Assert ($m.Startup -eq 'Manual') 'Service would restart after a reboot'
}
Test 'A second run reuses the service' {
    $m.Installed = $true; $m.Status = 'Running'
    Invoke-Step $install
    Assert ($m.Installs -eq 0 -and $m.Stops -eq 1 -and $m.Status -eq 'Running') 'Service not restarted cleanly'
}
Test 'A missing ngrok token fails' {
    $env:NGROK_AUTHTOKEN = ''
    Assert-Throws { Invoke-Step $install } 'NGROK_AUTHTOKEN is missing'
}
Test 'A bad ngrok config fails before the service starts' {
    $m.ConfigValid = $false
    Assert-Throws { Invoke-Step $install } 'Invalid ngrok config'
    Assert ($m.Status -eq 'Stopped') 'Service started anyway'
}
Test 'A working tunnel is confirmed without printing its address' {
    Invoke-Step $confirm
    Assert (($m.Output -join ' ') -match 'Tunnel is up') 'Not confirmed'
    Assert (($m.Output -join ' ') -notmatch 'tcp://') 'Address leaked into the public log'
}
Test 'A tunnel that never comes up fails after 15 tries' {
    $m.TunnelUp = $false
    Assert-Throws { Invoke-Step $confirm } 'No tunnel'
    Assert ($m.Sleeps.Count -eq 15) "Tried $($m.Sleeps.Count) times"
}
Test 'The loop holds for exactly 6 hours' {
    $m.Installed = $true; $m.Status = 'Running'; $start = $m.Now
    Invoke-Step $hold
    $seconds = ($m.Now - $start).TotalSeconds
    Assert ($seconds -eq 21600) "Held for $seconds seconds"
    Assert (($m.Sleeps | Measure-Object -Maximum).Maximum -le 60) 'Checks are more than 60 seconds apart'
}
Test 'The loop restarts a stopped service and still ends on time' {
    $m.Installed = $true; $m.Status = 'Running'; $m.DropServiceAfter = 100; $start = $m.Now
    Invoke-Step $hold
    Assert ($m.Starts -eq 1 -and $m.Status -eq 'Running') 'Service not restarted'
    Assert (($m.Now - $start).TotalSeconds -eq 21600) 'Wrong duration'
}
Test 'Closing stops the tunnel' {
    $m.Installed = $true; $m.Status = 'Running'
    Invoke-Step $close
    Assert ($m.Status -eq 'Stopped') 'Tunnel still open'
}

Microsoft.PowerShell.Utility\Write-Host "`n$passed passed, $failed failed"
if ($failed -gt 0 -or $passed -eq 0) { exit 1 }
exit 0
