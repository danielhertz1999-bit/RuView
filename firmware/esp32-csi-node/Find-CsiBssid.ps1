<#
.SYNOPSIS
    Find the CSI illumination BSSID on your gateway and emit the matching
    provision.py command for an ESP32-S3/C6 CSI node.

.DESCRIPTION
    Runs the same scan this repo's NetshBssidScanner performs
    (v2/crates/wifi-densepose-wifiscan/src/adapter/netsh_scanner.rs), then:

      1. Derives the gateway's MAC prefix from the neighbor/ARP table.
      2. Filters the scan to BSSIDs belonging to that gateway.
      3. Rejects 5 GHz radios -- ESP32-S3 and ESP32-C6 are 2.4 GHz-only parts.
      4. Picks the strongest 2.4 GHz BSSID.
      5. Prints (or runs) the provision.py command pinning the node to that
         channel and BSSID via the ADR-060 --channel / --filter-mac options.

    Band is derived from the channel number using the same mapping as
    BandType::from_channel (1-14 => 2.4 GHz, 32-177 => 5 GHz), because the
    "Band" field is absent from netsh output on older Windows builds.

.PARAMETER MacPrefix
    Gateway MAC prefix to match, e.g. "AA:BB:CC". Auto-derived from the
    default gateway's neighbor entry when omitted.

.PARAMETER SerialPort
    ESP32 serial port (e.g. COM7). Required to actually run provision.py.

.PARAMETER Provision
    Invoke provision.py instead of only printing the command.

.EXAMPLE
    .\Find-CsiBssid.ps1 -ShowAll

.EXAMPLE
    .\Find-CsiBssid.ps1 -SerialPort COM7 -WifiPassword 'hunter2' -TargetIp 192.168.1.20 -Provision

.NOTES
    Assumes an English-locale Windows with a WLAN interface; netsh output is
    localized and the field names matched below are the English ones.
#>
[CmdletBinding()]
param(
    [string]$MacPrefix,
    [ValidateRange(2, 6)]
    [int]$PrefixOctets = 3,
    [string]$Ssid,
    [string]$SerialPort,
    [string]$WifiPassword = '',
    [string]$TargetIp = '192.168.1.100',
    [int]$TargetPort = 5005,
    [int]$NodeId = 1,
    [switch]$Provision,
    [switch]$DryRun,
    [switch]$ShowAll
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# --------------------------------------------------------------------------
# Helpers
# --------------------------------------------------------------------------

function ConvertTo-NormalizedMac {
    param([string]$Mac)
    if ([string]::IsNullOrWhiteSpace($Mac)) { return $null }
    $clean = ($Mac -replace '[^0-9A-Fa-f]', '').ToUpperInvariant()
    if ($clean.Length -ne 12) { return $null }
    $pairs = for ($i = 0; $i -lt 12; $i += 2) { $clean.Substring($i, 2) }
    return ($pairs -join ':')
}

function Get-BandFromChannel {
    # Mirrors BandType::from_channel in
    # v2/crates/wifi-densepose-wifiscan/src/domain/bssid.rs
    param([int]$Channel)
    if ($Channel -ge 1 -and $Channel -le 14) { return '2.4 GHz' }
    if ($Channel -ge 32 -and $Channel -le 177) { return '5 GHz' }
    return 'Unknown'
}

function Add-BssidBlock {
    param($Block, [string]$SsidName, $Sink)
    if ($null -eq $Block) { return }
    if ([string]::IsNullOrWhiteSpace($Block.Bssid)) { return }
    $Block.Ssid = $SsidName
    if ([string]::IsNullOrWhiteSpace($Block.Band)) {
        $Block.Band = Get-BandFromChannel $Block.Channel
    }
    [void]$Sink.Add([pscustomobject]$Block)
}

function Get-DefaultGatewayMac {
    # Returns the normalized MAC of the default gateway, or $null.
    try {
        $route = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction Stop |
                 Sort-Object -Property RouteMetric |
                 Select-Object -First 1
        if ($null -ne $route) {
            $gwIp = $route.NextHop
            Write-Verbose "Default gateway: $gwIp"
            $neighbor = @(Get-NetNeighbor -IPAddress $gwIp -ErrorAction Stop |
                          Where-Object {
                              $_.LinkLayerAddress -and
                              $_.LinkLayerAddress -ne '00-00-00-00-00-00'
                          })
            if ($neighbor.Count -gt 0) {
                return ConvertTo-NormalizedMac $neighbor[0].LinkLayerAddress
            }
        }
    } catch {
        Write-Verbose "Get-NetRoute/Get-NetNeighbor unavailable: $($_.Exception.Message)"
    }

    # Fallback: find the gateway IP via CIM, then read its MAC out of `arp -a`.
    try {
        $cfg = @(Get-CimInstance -ClassName Win32_NetworkAdapterConfiguration -ErrorAction Stop |
                 Where-Object { $_.DefaultIPGateway })
        if ($cfg.Count -eq 0) { return $null }
        $gwIp = $cfg[0].DefaultIPGateway[0]
        $arpLine = @(& arp -a | Where-Object { $_ -match [regex]::Escape($gwIp) })
        if ($arpLine.Count -gt 0 -and
            $arpLine[0] -match '([0-9A-Fa-f]{2}[-:]){5}[0-9A-Fa-f]{2}') {
            return ConvertTo-NormalizedMac $Matches[0]
        }
    } catch {
        Write-Verbose "ARP fallback failed: $($_.Exception.Message)"
    }
    return $null
}

function Get-WlanNetwork {
    # Parses `netsh wlan show networks mode=bssid` into objects. Mirrors the
    # line-by-line accumulator in netsh_scanner.rs: an SSID header opens a
    # context, each BSSID header opens a sub-block, and the sub-block is
    # flushed on the next BSSID/SSID header or at end of input.
    $raw = & netsh wlan show networks mode=bssid 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "netsh failed (exit $LASTEXITCODE): $($raw -join ' ')"
    }

    $results = New-Object System.Collections.ArrayList
    $currentSsid = ''
    $cur = $null

    foreach ($line in $raw) {
        $trimmed = "$line".Trim()
        if ($trimmed -eq '') { continue }

        # Split on the FIRST colon only -- a BSSID value contains colons.
        $colon = $trimmed.IndexOf(':')
        if ($colon -lt 1) { continue }
        $key = $trimmed.Substring(0, $colon).Trim()
        $value = $trimmed.Substring($colon + 1).Trim()

        # SSID header: "SSID 1 : MyNetwork" (anchored so "BSSID 1" cannot match)
        if ($key -match '^SSID\s+\d+$') {
            Add-BssidBlock -Block $cur -SsidName $currentSsid -Sink $results
            $cur = $null
            $currentSsid = $value
            continue
        }

        # BSSID header: "BSSID 1 : aa:bb:cc:dd:ee:ff"
        if ($key -match '^BSSID\s+\d+$') {
            Add-BssidBlock -Block $cur -SsidName $currentSsid -Sink $results
            $cur = @{
                Bssid = (ConvertTo-NormalizedMac $value)
                Signal = 0; Channel = 0; Radio = ''; Band = ''; Ssid = ''
            }
            continue
        }

        if ($null -eq $cur) { continue }

        switch -Regex ($key) {
            '^Signal$'     { $cur.Signal  = [int]($value -replace '[^0-9]', ''); break }
            '^Radio type$' { $cur.Radio   = $value; break }
            '^Band$'       { $cur.Band    = $value; break }
            '^Channel$'    { $cur.Channel = [int]($value -replace '[^0-9]', ''); break }
        }
    }
    Add-BssidBlock -Block $cur -SsidName $currentSsid -Sink $results

    # Emit the observations individually; every call site wraps the result in
    # @() to normalise the 0- and 1-result cases. Returning `, $array` here
    # would defeat that -- @() would wrap the un-unrolled array and yield a
    # single element.
    return $results.ToArray()
}

function Write-Section {
    param([string]$Text)
    Write-Host ''
    Write-Host "=== $Text ===" -ForegroundColor Cyan
}

function Write-Rendered {
    # Render formatted output through Out-String at an explicit width.
    # Format-Table otherwise honours the host's buffer width, which is -1 when
    # output is redirected or there is no console at all; at that width it
    # emits nothing, silently dropping the table while the Write-Host lines
    # around it survive. Piping through here keeps every host consistent.
    param([Parameter(ValueFromPipeline = $true)]$Formatted)
    begin { $buffer = New-Object System.Collections.ArrayList }
    process { if ($null -ne $Formatted) { [void]$buffer.Add($Formatted) } }
    end {
        if ($buffer.Count -eq 0) { return }
        $text = ($buffer | Out-String -Width 200).TrimEnd()
        if (-not [string]::IsNullOrWhiteSpace($text)) { Write-Host $text }
    }
}

# --------------------------------------------------------------------------
# 1. Preflight
# --------------------------------------------------------------------------

Write-Section 'Preflight'

$wlanSvc = Get-Service -Name WlanSvc -ErrorAction SilentlyContinue
if ($null -eq $wlanSvc) {
    throw 'WLAN AutoConfig service (WlanSvc) not found. This machine has no usable WiFi stack.'
}
if ($wlanSvc.Status -ne 'Running') {
    throw "WlanSvc is $($wlanSvc.Status). Start it with: Start-Service WlanSvc"
}
Write-Host 'WlanSvc: Running' -ForegroundColor Green

# --------------------------------------------------------------------------
# 2. Gateway MAC prefix
# --------------------------------------------------------------------------

Write-Section 'Gateway'

if ([string]::IsNullOrWhiteSpace($MacPrefix)) {
    $gwMac = Get-DefaultGatewayMac
    if ($null -eq $gwMac) {
        throw 'Could not derive the gateway MAC. Pass it explicitly, e.g. -MacPrefix "AA:BB:CC".'
    }
    $octets = $gwMac.Split(':')
    $MacPrefix = ($octets[0..($PrefixOctets - 1)] -join ':')
    Write-Host "Gateway MAC : $gwMac"
    Write-Host "Match prefix: $MacPrefix (first $PrefixOctets octets)"
} else {
    $MacPrefix = $MacPrefix.ToUpperInvariant().Replace('-', ':')
    Write-Host "Match prefix: $MacPrefix (supplied)"
}

# --------------------------------------------------------------------------
# 3. Scan
# --------------------------------------------------------------------------

Write-Section 'Scanning'

$all = @(Get-WlanNetwork)
if ($all.Count -eq 0) {
    Write-Warning 'netsh returned no networks. On Windows 11 this usually means Location Services are disabled for desktop apps (Settings > Privacy and security > Location). Enable it and re-run.'
    return
}
Write-Host "Visible BSSIDs: $($all.Count)"

if ($ShowAll) {
    Write-Section 'All visible BSSIDs'
    $all | Sort-Object -Property Signal -Descending |
        Format-Table Ssid, Bssid, Band, Channel, Signal, Radio -AutoSize |
        Write-Rendered
}

# 2.4 GHz congestion -- informs whether the gateway's channel is a good one.
Write-Section '2.4 GHz channel occupancy'
$twoFour = @($all | Where-Object { $_.Band -eq '2.4 GHz' })
if ($twoFour.Count -gt 0) {
    $twoFour | Group-Object -Property Channel |
        Sort-Object -Property @{ Expression = { [int]$_.Name } } |
        Format-Table @{ L = 'Channel'; E = { $_.Name } }, @{ L = 'APs'; E = { $_.Count } } -AutoSize |
        Write-Rendered
} else {
    Write-Host '(none seen)'
}

# --------------------------------------------------------------------------
# 4. Filter to this gateway
# --------------------------------------------------------------------------

Write-Section "BSSIDs matching $MacPrefix"

$mine = @($all | Where-Object { $_.Bssid -and $_.Bssid.StartsWith($MacPrefix) })
if ($Ssid) {
    $mine = @($mine | Where-Object { $_.Ssid -eq $Ssid })
}

if ($mine.Count -eq 0) {
    Write-Warning "No BSSIDs matched $MacPrefix. Re-run with -ShowAll to inspect, or widen with -PrefixOctets 3."
    return
}

$mine | Sort-Object -Property Signal -Descending |
    Format-Table Ssid, Bssid, Band, Channel, Signal, Radio -AutoSize |
    Write-Rendered

$bandsSeen = @($mine | Select-Object -ExpandProperty Band -Unique)
if ($bandsSeen.Count -gt 1) {
    Write-Warning 'This gateway advertises more than one band. If they share an SSID, band steering can move the node mid-capture -- pinning both --channel and --filter-mac is required, not optional.'
}

# --------------------------------------------------------------------------
# 5. Choose the 2.4 GHz radio
# --------------------------------------------------------------------------

Write-Section 'Selection'

$candidates = @($mine | Where-Object {
    $_.Band -eq '2.4 GHz' -and $_.Channel -ge 1 -and $_.Channel -le 14
})
if ($candidates.Count -eq 0) {
    Write-Warning 'No 2.4 GHz BSSID found on this gateway.'
    Write-Warning 'ESP32-S3 and ESP32-C6 are 2.4 GHz-only parts -- a 5 GHz BSSID cannot serve as the CSI source. Enable the 2.4 GHz radio on the gateway and re-run.'
    return
}

$chosen = $candidates | Sort-Object -Property Signal -Descending | Select-Object -First 1

Write-Host "SSID    : $($chosen.Ssid)"
Write-Host "BSSID   : $($chosen.Bssid)"
Write-Host "Channel : $($chosen.Channel)"
Write-Host "Signal  : $($chosen.Signal)%"
Write-Host "Radio   : $($chosen.Radio)"

if (@(1, 6, 11) -notcontains $chosen.Channel) {
    Write-Warning "Channel $($chosen.Channel) is not one of the non-overlapping 2.4 GHz channels (1/6/11). Consider pinning the gateway to 1, 6 or 11 in its admin UI."
}

# Adjacent-channel overlap. A 20 MHz 2.4 GHz channel spans +/-10 MHz and the
# channels are 5 MHz apart, so anything within 4 channels overlaps it. Being
# on 1/6/11 is not sufficient: a channel can be clear of co-channel APs while
# sitting under a crowd two channels away. --filter-mac stops those frames
# yielding CSI, but not the medium contention they cause.
$overlap = @($twoFour | Where-Object {
    $_.Channel -ne $chosen.Channel -and
    [math]::Abs($_.Channel - $chosen.Channel) -le 4
})
if ($overlap.Count -ge 3) {
    $byCh = ($overlap | Group-Object Channel |
             Sort-Object @{ Expression = { [int]$_.Name } } |
             ForEach-Object { "ch$($_.Name) x$($_.Count)" }) -join ', '
    Write-Warning "Channel $($chosen.Channel) is nominally clear but $($overlap.Count) AP(s) sit within 4 channels and overlap it: $byCh. A MAC filter stops their frames yielding CSI, but not the contention. A quieter channel would improve capture quality."
}

# --------------------------------------------------------------------------
# 6. Emit / run provision.py
# --------------------------------------------------------------------------

Write-Section 'Provisioning command'

$portForCommand = $SerialPort
if ([string]::IsNullOrWhiteSpace($portForCommand)) {
    Write-Host 'No -SerialPort given; showing the command with a placeholder port.' -ForegroundColor Yellow
    $portForCommand = 'COM7'
}

$scriptDir = Split-Path -Parent $PSCommandPath
$provisionPy = Join-Path $scriptDir 'provision.py'
if (-not (Test-Path $provisionPy)) {
    Write-Warning "provision.py not found next to this script ($provisionPy)."
}

$argList = @(
    $provisionPy,
    '--port', $portForCommand,
    '--ssid', $chosen.Ssid,
    '--password', $WifiPassword,
    '--target-ip', $TargetIp,
    '--target-port', "$TargetPort",
    '--node-id', "$NodeId",
    '--channel', "$($chosen.Channel)",
    '--filter-mac', $chosen.Bssid
)
if ($DryRun) { $argList += '--dry-run' }

# Quote empty values as well as those containing whitespace: an unquoted empty
# --password would otherwise render as a bare flag, and copy-pasting the line
# would make the NEXT flag its value.
$display = ($argList | ForEach-Object {
    if ([string]::IsNullOrEmpty($_) -or $_ -match '\s') { '"' + $_ + '"' } else { $_ }
}) -join ' '
Write-Host "python $display"

if (-not $Provision) {
    Write-Host ''
    Write-Host 'Re-run with -Provision to execute, or add -DryRun to build the NVS image without flashing.' -ForegroundColor Yellow
    return
}

if ([string]::IsNullOrWhiteSpace($SerialPort)) {
    throw 'A real -SerialPort (e.g. COM7) is required with -Provision.'
}

Write-Section 'Running provision.py'
if ([string]::IsNullOrWhiteSpace($WifiPassword)) {
    Write-Warning 'Provisioning with an empty --password. Pass -WifiPassword if the network is secured.'
}

& python @argList
if ($LASTEXITCODE -ne 0) {
    throw "provision.py exited with $LASTEXITCODE"
}

Write-Host ''
Write-Host 'Provisioned. Confirm association at 115200 baud (see read_serial.ps1):' -ForegroundColor Green
Write-Host "  I (566) main: WiFi STA initialized, connecting to SSID: $($chosen.Ssid)"
Write-Host "  I (1025) main: CSI streaming active -> ${TargetIp}:${TargetPort}"
Write-Host 'A reason=211 disconnect means WPA/WPA2-mixed rejection -- needs firmware at or after commit 6f0114c.'
