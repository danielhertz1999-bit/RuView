<#
.SYNOPSIS
    Fixture tests for Find-CsiBssid.ps1.

.DESCRIPTION
    Exercises the real script end to end against canned `netsh wlan show
    networks mode=bssid` output. The Windows-only cmdlets it preflights with
    (Get-Service, Get-NetRoute, Get-NetNeighbor) and netsh itself are replaced
    by functions defined here -- PowerShell resolves aliases and functions
    ahead of cmdlets and external executables, so the script under test picks
    these up without modification and the suite runs on any platform.

    This covers the parsing and selection logic only. The hardware path -- a
    real radio scanning a real gateway -- cannot be covered here and still
    requires a run on a Windows host with a WLAN interface.

.EXAMPLE
    pwsh -NoProfile -File tests/Find-CsiBssid.Tests.ps1
#>
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:Target = Join-Path (Split-Path -Parent (Split-Path -Parent $PSCommandPath)) 'Find-CsiBssid.ps1'
if (-not (Test-Path $script:Target)) { throw "script under test not found: $($script:Target)" }

# Global scope: `netsh` below is invoked from inside the script under test,
# where `$script:` would resolve to that script's scope rather than this one.
$global:CsiTestFixture = ''
$script:Failures = 0
$script:Passes = 0

# -- stubs -----------------------------------------------------------------
function Get-Service { [pscustomobject]@{ Name = 'WlanSvc'; Status = 'Running' } }
function Get-NetRoute { [pscustomobject]@{ NextHop = '192.168.1.1'; RouteMetric = 0 } }
function Get-NetNeighbor { [pscustomobject]@{ LinkLayerAddress = 'AA-BB-CC-11-22-30' } }
function netsh { $global:LASTEXITCODE = 0; $global:CsiTestFixture -split "`r?`n" }

function Invoke-Target {
    # Returns the script's combined output as text. A terminating error in the
    # script under test is captured and returned rather than propagated: it
    # must surface as a failed assertion, not abort the whole suite before the
    # summary is printed.
    param([string]$FixtureText, [hashtable]$Arguments = @{})
    $global:CsiTestFixture = $FixtureText
    $global:LASTEXITCODE = 0
    try {
        return (& $script:Target @Arguments 6>&1 3>&1 2>&1 | Out-String)
    } catch {
        return "SCRIPT THREW: $($_.Exception.Message)`n$($_.ScriptStackTrace)"
    }
}

function Assert-Match {
    param([string]$Name, [string]$Text, [string]$Pattern, [switch]$Not)
    $found = $Text -match $Pattern
    $ok = if ($Not) { -not $found } else { $found }
    if ($ok) {
        $script:Passes++
        Write-Host "  PASS  $Name" -ForegroundColor Green
    } else {
        $script:Failures++
        $verb = if ($Not) { 'unexpectedly matched' } else { 'did not match' }
        Write-Host "  FAIL  $Name -- output $verb /$Pattern/" -ForegroundColor Red
    }
}

# -- fixtures --------------------------------------------------------------
$modern = @'
Interface name : Wi-Fi 
There are 3 networks currently visible. 

SSID 1 : HomeNet
    Network type            : Infrastructure
    Authentication          : WPA2-Personal
    BSSID 1                 : aa:bb:cc:11:22:34
         Signal             : 82%  
         Radio type         : 802.11n
         Band               : 2.4 GHz
         Channel            : 6 
    BSSID 2                 : aa:bb:cc:11:22:38
         Signal             : 91%  
         Radio type         : 802.11ac
         Band               : 5 GHz
         Channel            : 36 

SSID 2 : 
    Network type            : Infrastructure
    BSSID 1                 : de:ad:be:ef:00:01
         Signal             : 40%  
         Radio type         : 802.11n
         Band               : 2.4 GHz
         Channel            : 11 

SSID 3 : NeighbourWiFi
    Network type            : Infrastructure
    BSSID 1                 : 11:22:33:44:55:66
         Signal             : 55%  
         Radio type         : 802.11ax
         Band               : 2.4 GHz
         Channel            : 6 
'@

# Older Windows builds omit the Band field; band must fall back to the channel.
$legacy = ($modern -split "`r?`n" | Where-Object { $_ -notmatch '^\s+Band\s+:' }) -join "`n"

$fiveOnly = @'
Interface name : Wi-Fi 
There are 1 networks currently visible. 

SSID 1 : HomeNet
    BSSID 1                 : aa:bb:cc:11:22:38
         Signal             : 91%  
         Radio type         : 802.11ac
         Band               : 5 GHz
         Channel            : 36 
'@

# Gateway on a nominally-clear 1/6/11 channel, with a crowd two channels away.
# This is the real-world shape observed on an operator gateway: ch6 clear of
# co-channel APs but overlapped by a large ch8 population.
$crowded = @'
Interface name : Wi-Fi 
SSID 1 : HomeNet
    BSSID 1                 : aa:bb:cc:11:22:34
         Signal             : 89%  
         Radio type         : 802.11ax
         Band               : 2.4 GHz
         Channel            : 6 
SSID 2 : Neigh1
    BSSID 1                 : 11:22:33:00:00:01
         Signal             : 62%  
         Radio type         : 802.11ax
         Band               : 2.4 GHz
         Channel            : 8 
SSID 3 : Neigh2
    BSSID 1                 : 11:22:33:00:00:02
         Signal             : 60%  
         Radio type         : 802.11ax
         Band               : 2.4 GHz
         Channel            : 8 
SSID 4 : Neigh3
    BSSID 1                 : 11:22:33:00:00:03
         Signal             : 50%  
         Radio type         : 802.11ax
         Band               : 2.4 GHz
         Channel            : 8 
'@

$empty = "Interface name : Wi-Fi `nThere are 0 networks currently visible. `n"

# -- cases -----------------------------------------------------------------
Write-Host "`nmodern netsh output (Band field present)" -ForegroundColor Cyan
$out = Invoke-Target -FixtureText $modern -Arguments @{ ShowAll = $true }
Assert-Match 'parses every BSSID rather than collapsing the array' $out 'Visible BSSIDs: 4'
Assert-Match 'renders tables even with no console width'           $out 'Channel\s+APs'
Assert-Match 'derives the gateway prefix from the neighbour entry' $out 'Match prefix: AA:BB:CC'
Assert-Match 'warns when the gateway advertises multiple bands'    $out 'advertises more than one band'
Assert-Match 'selects the 2.4 GHz radio over a stronger 5 GHz one' $out 'BSSID   : AA:BB:CC:11:22:34'
Assert-Match 'pins both channel and MAC filter'                    $out '--channel 6 --filter-mac AA:BB:CC:11:22:34'
Assert-Match 'quotes an empty password so the line survives a copy-paste' $out '--password ""'
Assert-Match 'excludes the neighbour AP from the gateway match'    $out 'Selection[\s\S]*11:22:33:44:55:66' -Not

Write-Host "`nlegacy netsh output (Band field absent)" -ForegroundColor Cyan
$out = Invoke-Target -FixtureText $legacy
Assert-Match 'still parses every BSSID'                 $out 'Visible BSSIDs: 4'
Assert-Match 'derives 5 GHz for channel 36'             $out 'AA:BB:CC:11:22:38 5 GHz'
Assert-Match 'derives 2.4 GHz for channel 6'            $out 'AA:BB:CC:11:22:34 2.4 GHz'
Assert-Match 'still selects the 2.4 GHz radio'          $out 'Channel : 6'

Write-Host "`ngateway with only a 5 GHz radio" -ForegroundColor Cyan
$out = Invoke-Target -FixtureText $fiveOnly
Assert-Match 'refuses rather than pinning an unusable radio' $out 'No 2.4 GHz BSSID found'
Assert-Match 'explains the 2.4 GHz-only constraint'          $out '2\.4 GHz-only parts'
Assert-Match 'emits no provisioning command'                 $out 'provision\.py --port' -Not

Write-Host "`nadjacent-channel congestion" -ForegroundColor Cyan
$out = Invoke-Target -FixtureText $crowded
Assert-Match 'still selects the gateway 2.4 GHz radio'    $out 'Channel : 6'
Assert-Match 'warns that neighbours overlap the channel'  $out 'sit within 4 channels and overlap it'
Assert-Match 'names the overlapping channel and count'    $out 'ch8 x3'
Assert-Match 'does not also flag 6 as an off-plan channel' $out 'not one of the non-overlapping' -Not

Write-Host "`nempty scan result" -ForegroundColor Cyan
$out = Invoke-Target -FixtureText $empty
Assert-Match 'names Location Services as the likely cause' $out 'Location Services'
Assert-Match 'emits no provisioning command'               $out 'provision\.py --port' -Not

# -- summary ---------------------------------------------------------------
Write-Host ''
if ($script:Failures -gt 0) {
    Write-Host "$($script:Passes) passed, $($script:Failures) FAILED" -ForegroundColor Red
    exit 1
}
Write-Host "$($script:Passes) passed, 0 failed" -ForegroundColor Green
exit 0
