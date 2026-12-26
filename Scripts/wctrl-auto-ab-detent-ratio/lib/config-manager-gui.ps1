<#
    config-manager-gui.ps1 - the ratio editor window.

    Not the file to run: double-click launch-config-manager.cmd instead.
    Windows does not execute .ps1 on double-click, and this needs to be
    started with the right execution policy and on an STA thread.

    Launched by launch-config-manager.cmd. A small WinForms window: the table,
    add / edit / delete, and Activate to push a ratio to the throttle right now.

    config.json in this folder is the source of truth for ratios. SimAppPro is
    needed exactly once, to calibrate the afterburner detent, and is never read
    or written here - it is an Electron app that rewrites its whole config from
    memory, so anything written behind its back is silently discarded.

    Only one throttle's "ratios" array is rewritten on save; the comments,
    every other throttle and every other setting in config.json are left
    byte-for-byte alone.
#>

[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$scriptDir = $PSScriptRoot
if (-not $scriptDir) { $scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path }

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$configPath = Join-Path $scriptDir 'config.json'
$statePath  = Join-Path $scriptDir 'state.json'
$baseName   = 'wctrl-auto-ab-detent-ratio'
$repoSlug   = 'cbass2404/wctrl-auto-ab-detent-ratio'

# This script lives in <install>\lib, so the version-stamped name is on the
# parent. A repo checkout has the same shape with an unversioned parent, which
# correctly reports 'dev'.
$installDir = Split-Path -Parent $scriptDir
$version = $(
    $leaf = Split-Path -Leaf $installDir
    if ($leaf -like "$baseName-*") { $leaf.Substring($baseName.Length + 1) } else { 'dev' }
)

# ------------------------------------------------------------ one instance --

<#
    One editor per config.json.

    Every launch is its own powershell.exe, so nothing stopped a second window
    opening over the first. Two windows both hold the throttle open, and both
    rewrite the file on save from the table they read at startup, so whichever
    is saved last silently discards the other's edits.

    Two named kernel objects, both scoped to the config path so that two
    installs pointing at different DCS folders stay independent while two
    shortcuts to the same one do not:

      -gui        held open for the life of the window. Its existence is the
                  whole guard, so there is nothing to wait on and nothing to
                  release by hand.
      -gui-hwnd   eight bytes carrying the running window's handle, published
                  by the window itself once it exists.

    Both die with the process that owns them, killed or not, so a crashed
    window neither locks the next one out nor leaves a handle behind to chase.
    That is the point of doing it this way rather than with a pid file: there
    is no state that can outlive its owner and go stale, and the second
    instance raises the exact window that is open rather than matching on a
    window title that a second install would answer to just as well.

    helper.ps1 guards itself the same way at its UDP bind.
#>
$sha = [System.Security.Cryptography.SHA256]::Create()
try {
    $instanceKey = [BitConverter]::ToString(
        $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($configPath.ToLowerInvariant()))
    ).Replace('-', '').Substring(0, 16)
} finally { $sha.Dispose() }

# Local\ is per logon session, so another user's window is theirs alone.
$mutexName = "Local\$baseName-gui-$instanceKey"
$mapName   = "$mutexName-hwnd"

$createdNew = $false
$script:instanceMutex = New-Object System.Threading.Mutex($false, $mutexName, [ref]$createdNew)

if (-not $createdNew) {
    # Raise the window that is already open rather than exiting to nothing: a
    # shortcut that looks like it did nothing reads as a bug, and the window is
    # often minimised or behind DCS.
    $hwnd = [IntPtr]::Zero
    try {
        $map = [System.IO.MemoryMappedFiles.MemoryMappedFile]::OpenExisting($mapName)
        try {
            $view = $map.CreateViewAccessor(0, 8)
            try { $hwnd = [IntPtr]$view.ReadInt64(0) } finally { $view.Dispose() }
        } finally { $map.Dispose() }
    } catch {
        # No map yet: the first window is still starting and is about to appear.
    }

    $raised = $false
    if ($hwnd -ne [IntPtr]::Zero) {
        try {
            Add-Type -Namespace Wctrl -Name Win -MemberDefinition @'
[DllImport("user32.dll")] public static extern bool IsWindow(IntPtr h);
[DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
[DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int cmd);
[DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
[DllImport("user32.dll")] public static extern void SwitchToThisWindow(IntPtr h, bool altTab);
'@
            if ([Wctrl.Win]::IsWindow($hwnd)) {
                if ([Wctrl.Win]::IsIconic($hwnd)) {
                    [void][Wctrl.Win]::ShowWindow($hwnd, 9)   # SW_RESTORE
                }
                # Windows only lets the foreground process hand focus over. That
                # right usually reaches us from the shell that ran the shortcut,
                # but not through every launch path, so fall back to the call
                # that does not need it.
                $raised = [Wctrl.Win]::SetForegroundWindow($hwnd)
                if (-not $raised) {
                    [Wctrl.Win]::SwitchToThisWindow($hwnd, $true)
                    $raised = $true
                }
            }
        } catch { }

        # A handle was published but there is no window on it any more. Nothing
        # is going to appear on its own, so say why the click did nothing.
        if (-not $raised) {
            [void][System.Windows.Forms.MessageBox]::Show(
                'The afterburner ratio editor is already open.',
                'Already running', 'OK', 'Information')
        }
    }

    $script:instanceMutex.Dispose()
    return
}

# Created before the form so a launch arriving in between finds it and reads a
# zero handle, rather than finding nothing and having to guess.
$script:instanceMap = [System.IO.MemoryMappedFiles.MemoryMappedFile]::CreateNew($mapName, 8)

# ------------------------------------------------------------------ config --

function Read-Config {
    if (-not (Test-Path -LiteralPath $configPath)) {
        throw "config.json not found next to this script:`n$configPath"
    }
    try { return (Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json) }
    catch { throw "config.json is not valid JSON:`n$($_.Exception.Message)" }
}

function Get-JsonArraySpan {
    <#
        Offsets of the array that follows "Key": , as @{ Open; Close } - the
        positions of its own '[' and ']'. Searching a window rather than the
        whole file is what lets one throttle's inner "ratios" be found without
        tripping over another's.

        Walks the text tracking string state, so a bracket inside a string - or
        an escaped quote - does not throw the depth count off.
    #>
    param([string]$Raw, [string]$Key, [int]$From = 0, [int]$To = -1)

    if ($To -lt 0) { $To = $Raw.Length }
    $window = $Raw.Substring($From, $To - $From)
    $m = [regex]::Match($window, '"' + [regex]::Escape($Key) + '"\s*:\s*\[')
    if (-not $m.Success) { return $null }

    $open  = $From + $m.Index + $m.Length - 1
    $depth = 0; $inStr = $false; $esc = $false
    for ($i = $open; $i -lt $To; $i++) {
        $c = $Raw[$i]
        if ($inStr) {
            if ($esc) { $esc = $false }
            elseif ($c -eq '\') { $esc = $true }
            elseif ($c -eq '"') { $inStr = $false }
            continue
        }
        if ($c -eq '"') { $inStr = $true; continue }
        if ($c -eq '[') { $depth++; continue }
        if ($c -eq ']') { $depth--; if ($depth -eq 0) { return @{ Open = $open; Close = $i } } }
    }
    return $null
}

function Get-JsonObjectSpans {
    <#
        The immediate { } members of the array between $Open and $Close, in
        order, as @{ Start; End }. One entry per throttle group, so a group can
        be addressed by its position in the file.
    #>
    param([string]$Raw, [int]$Open, [int]$Close)

    $spans = @()
    $depth = 0; $inStr = $false; $esc = $false; $start = -1
    for ($i = $Open + 1; $i -lt $Close; $i++) {
        $c = $Raw[$i]
        if ($inStr) {
            if ($esc) { $esc = $false }
            elseif ($c -eq '\') { $esc = $true }
            elseif ($c -eq '"') { $inStr = $false }
            continue
        }
        if ($c -eq '"') { $inStr = $true; continue }
        if ($c -eq '{') { if ($depth -eq 0) { $start = $i }; $depth++; continue }
        if ($c -eq '}') {
            $depth--
            if ($depth -eq 0 -and $start -ge 0) { $spans += @{ Start = $start; End = $i }; $start = -1 }
        }
    }
    return $spans
}

function Format-RatioBody {
    <#
        The rows exactly as deploy.ps1's Format-RatioRows writes them, so a save
        and an install produce the same bytes and neither churns the other's
        work. Column width follows the longest name; -Indent is the column the
        closing bracket sits at.
    #>
    param([array]$Ratios, [int]$Indent, [string]$NewLine)

    if ($Ratios.Count -eq 0) { return '[]' }

    $names = @($Ratios | ForEach-Object { (([string]$_.name) | ConvertTo-Json -Compress) + ',' })
    $w = 9
    foreach ($n in $names) { if ($n.Length -gt $w) { $w = $n.Length } }

    $fmt  = (' ' * ($Indent + 4)) + '{{ "name": {0,' + (-$w) + '} "ratio": {1} }}'
    $rows = @()
    for ($i = 0; $i -lt $Ratios.Count; $i++) {
        $rows += $fmt -f $names[$i], ([int]$Ratios[$i].ratio)
    }
    return '[' + $NewLine + ($rows -join (',' + $NewLine)) + $NewLine + (' ' * $Indent) + ']'
}

function Write-ConfigRatios {
    <#
        Replace one throttle's "ratios" array, by locating its span and
        splicing. A ConvertTo-Json round-trip would reflow the file and throw
        away the _comment_ keys that document every setting - and, now that
        there can be more than one table, would rewrite tables this window was
        never showing.

        -GroupIndex is the group's position in "throttles". -1 means a config
        the installer has not migrated yet, whose single table is still at the
        top level; that path writes back exactly where it read from rather than
        upgrading the file behind the installer's back.

        The spans are re-derived from the file as it is on disk right now, not
        from anything cached at startup, so a save cannot land on stale offsets.
    #>
    param([Parameter(Mandatory)][array]$Ratios, [int]$GroupIndex = -1)

    $raw = [IO.File]::ReadAllText($configPath)
    # Follow the file's own line endings rather than the platform's, so a save
    # does not leave it half CRLF and half LF.
    $nl  = if ($raw.Contains("`r`n")) { "`r`n" } else { "`n" }

    if ($GroupIndex -lt 0) {
        $span = Get-JsonArraySpan -Raw $raw -Key 'ratios'
        if (-not $span) { throw 'config.json has no "ratios" array.' }
        $indent = 4
    } else {
        $throttles = Get-JsonArraySpan -Raw $raw -Key 'throttles'
        if (-not $throttles) { throw 'config.json has no "throttles" array.' }
        $objects = @(Get-JsonObjectSpans -Raw $raw -Open $throttles.Open -Close $throttles.Close)
        if ($GroupIndex -ge $objects.Count) {
            throw "config.json no longer has a throttle #$($GroupIndex + 1). Reopen this window."
        }
        $obj  = $objects[$GroupIndex]
        $span = Get-JsonArraySpan -Raw $raw -Key 'ratios' -From $obj.Start -To ($obj.End + 1)
        if (-not $span) { throw 'that throttle has no "ratios" array in config.json.' }
        $indent = 12
    }

    $body    = Format-RatioBody -Ratios $Ratios -Indent $indent -NewLine $nl
    $updated = $raw.Substring(0, $span.Open) + $body + $raw.Substring($span.Close + 1)
    [void]($updated | ConvertFrom-Json)   # never write something we cannot read back

    $tmp = "$configPath.tmp"
    [IO.File]::WriteAllText($tmp, $updated, (New-Object Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $configPath -Force
}

# ------------------------------------------------------------------- state --

function Read-State {
    <#
        Two things the machine has recorded: the module DCS last reported, and
        the table row that is on the throttle because of it. Both come back in
        one object so a refresh parses the file once.

        Absent, unreadable or null all mean the same thing - nothing recorded -
        because the helper may simply not be running, which is the normal case
        when someone opens this to edit their table.

        Note that 'at' does not come back as the string on disk: ConvertFrom-Json
        hydrates an ISO-8601 value into a [DateTime], with Kind = Utc because the
        writer emits a trailing Z. That is the useful form, so a staleness check
        can subtract it from [DateTime]::UtcNow directly. Nothing reads it today.
    #>
    $empty = [pscustomobject]@{ aircraft = $null; profile = $null }
    if (-not (Test-Path -LiteralPath $statePath)) { return $empty }

    try { $s = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json }
    catch { return $empty }

    $a = $s.lastDetectedAircraft
    if (-not $a -or [string]::IsNullOrWhiteSpace([string]$a.name)) { $a = $null }
    $r = $s.lastAppliedProfile
    if (-not $r -or [string]::IsNullOrWhiteSpace([string]$r.name)) { $r = $null }
    return [pscustomobject]@{ aircraft = $a; profile = $r }
}

function Write-AppliedProfile {
    <#
        Record the row just written to the throttle from here, so it is the one
        that goes green. Applying a ratio by hand is exactly as live as the
        helper applying one, and the row is known outright, so nothing has to be
        guessed from the percentage.

        A blank name writes null, which is how "no row is on the throttle" is
        stored: that is Restore Default, which leaves the device with no
        afterburner mapping at all, and nothing should be highlighted after it.
        NONE is a row like any other and is stored by name.

        lastDetectedAircraft is read back and rewritten untouched. It belongs to
        the helper and says what DCS reported, which applying a ratio here does
        not change.

        Never throws. This is display state, and failing to record it must not
        turn a successful device write into an error on screen.
    #>
    param([string]$Name, $Ratio)

    $entry = if ([string]::IsNullOrWhiteSpace($Name)) { $null } else {
        [ordered]@{
            name   = $Name
            ratio  = $Ratio
            source = 'manual'
            at     = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
        }
    }

    $keep = $null
    if (Test-Path -LiteralPath $statePath) {
        try { $keep = (Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json).lastDetectedAircraft } catch { }
    }

    $state = [ordered]@{ lastDetectedAircraft = $keep; lastAppliedProfile = $entry }
    $tmp   = "$statePath.tmp"
    try {
        [IO.File]::WriteAllText($tmp, ($state | ConvertTo-Json -Depth 4), (New-Object Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $tmp -Destination $statePath -Force
    } catch {
        try { if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force } } catch { }
    }
}

# ------------------------------------------------------------------ device --

. (Join-Path $scriptDir 'WinctrlHid.ps1')

function Test-DeviceMatch {
    <#
        Does this device belong to this throttle group? 'match' is a list of
        case-insensitive substrings and a device qualifies if its product string
        contains ANY of them; an empty list accepts any device from this vendor.
        Same rule as helper.ps1's Select-MatchingDevice - deliberately
        brand-agnostic, because the vendor rebranded twice (WinWing -> WinUSA ->
        WinCtrl) and the same model reports under all three.
    #>
    param($Group, $Device)

    $filters = @($Group.match)
    if ($filters.Count -eq 0) { return $true }
    $upper = ([string]$Device.Product).ToUpperInvariant()
    foreach ($f in $filters) { if ($upper.Contains(([string]$f).ToUpperInvariant())) { return $true } }
    return $false
}

function Get-ThrottleGroups {
    <#
        The throttle groups in config.json, each carrying its INDEX in the
        "throttles" array so a save can find its way back to the right one.

        A config the installer has not migrated yet has no "throttles" at all -
        one global table with the device gates beside it at the top level. That
        is read as a single group with index -1, which Write-ConfigRatios treats
        as "write back where you found it".
    #>
    param($Config)

    if ($Config.PSObject.Properties['throttles']) {
        $out = @()
        $i = 0
        foreach ($g in @($Config.throttles)) {
            $out += [pscustomobject]@{
                index       = $i
                match       = @($g.match | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
                label       = [string]$g.label
                throttlePid = [int]$g.throttlePid
                ratios      = @($g.ratios)
            }
            $i++
        }
        return $out
    }

    return @([pscustomobject]@{
        index       = -1
        match       = @($Config.deviceNameIncludes | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        label       = ''
        throttlePid = [int]$Config.throttlePid
        ratios      = @($Config.ratios)
    })
}

function Select-ActiveGroup {
    <#
        The group whose table this window edits: the first one that finds a
        device actually plugged in.

        With a single group - what ships, and what almost every install will
        ever have - there is nothing to choose between, so no enumeration
        happens. With nothing connected, or nothing matching any group, fall
        back to the first, so the window still opens and still shows a table
        rather than erroring on a throttle that is merely unplugged.
    #>
    param([array]$Groups)

    if ($Groups.Count -eq 0) { return $null }
    if ($Groups.Count -eq 1) { return $Groups[0] }

    foreach ($g in $Groups) {
        foreach ($dev in @(Get-WinctrlDevice -ProductId ([int]$g.throttlePid))) {
            if (Test-DeviceMatch -Group $g -Device $dev) { return $g }
        }
    }
    return $Groups[0]
}

function Use-Throttle {
    <# Open the throttle, run a scriptblock, always close. $null if not found. #>
    param([Parameter(Mandatory)][scriptblock]$Action, [Parameter(Mandatory)]$Group)

    foreach ($dev in @(Get-WinctrlDevice -ProductId ([int]$Group.throttlePid))) {
        if (-not (Test-DeviceMatch -Group $Group -Device $dev)) { continue }
        $hid = $null
        try { $hid = Open-WinctrlDevice -Device $dev } catch { continue }
        try {
            $part = Get-WinctrlParts -Hid $hid | Where-Object HasAfterburner | Select-Object -First 1
            if ($part) { return (& $Action $hid $part $dev) }
        } finally { if ($hid) { $hid.Dispose() } }
    }
    return $null
}

function Get-CurrentRatio {
    param($Group)
    return Use-Throttle -Group $Group -Action {
        param($hid, $part, $dev)
        [pscustomobject]@{
            Percent = Get-WinctrlAfterburnerRatio -Hid $hid -PartId $part.PartId
            Device  = $dev.Product
        }
    }
}

function Clear-CurrentRatio {
    <# Writes FF FF FF FF - the device's "Inactivated" state, no afterburner
       mapping at all. Does not disturb the detent calibration. #>
    param($Group)
    return Use-Throttle -Group $Group -Action {
        param($hid, $part, $dev)
        # Return a marker, not the read-back ratio. A cleared device reports
        # Inactivated, which reads back as $null - the same value Use-Throttle
        # uses for "no throttle found", so returning it made every successful
        # clear look like a failure.
        [void](Set-WinctrlAfterburnerRatio -Hid $hid -PartId $part.PartId -Clear)
        return [pscustomobject]@{ Cleared = $true }
    }
}

function Set-CurrentRatio {
    param($Group, [int]$Percent)
    return Use-Throttle -Group $Group -Action {
        param($hid, $part, $dev)
        Set-WinctrlAfterburnerRatio -Hid $hid -PartId $part.PartId -Percent $Percent
    }
}

# ------------------------------------------------------------ update check --

function Get-LatestRelease {
    <#
        Ask GitHub for the newest release. /releases/latest deliberately skips
        pre-releases, and this project ships alphas, so take the newest
        non-draft from the full list instead. Never throws: an offline user
        should see nothing at all.
    #>
    try {
        $ProgressPreference = 'SilentlyContinue'
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $r = Invoke-RestMethod -Uri "https://api.github.com/repos/$repoSlug/releases?per_page=10" `
                               -Headers @{ 'User-Agent' = $baseName; 'Accept' = 'application/vnd.github+json' } `
                               -TimeoutSec 6
        $newest = @($r | Where-Object { -not $_.draft }) | Select-Object -First 1
        if (-not $newest) { return $null }
        return [pscustomobject]@{ Tag = [string]$newest.tag_name; Url = [string]$newest.html_url }
    } catch { return $null }
}

function ConvertTo-VersionParts {
    # "v1.2.3-alpha" -> @{ Nums=@(1,2,3); Pre='alpha' }
    param([string]$Text)
    $t = ([string]$Text).Trim() -replace '^[vV](?=\d)', ''
    $pre = ''
    if ($t -match '^([0-9.]+)-(.+)$') { $nums = $Matches[1]; $pre = $Matches[2] }
    elseif ($t -match '^([0-9.]+)$')  { $nums = $Matches[1] }
    else { return $null }
    return @{ Nums = @($nums.Split('.') | ForEach-Object { [int]$_ }); Pre = $pre }
}

function Test-IsNewer {
    <# Semver-ish: compare numbers, then treat a pre-release as older than the
       same numbers without one. Returns $false if either side is unparseable. #>
    param([string]$Candidate, [string]$Current)
    $a = ConvertTo-VersionParts $Candidate
    $b = ConvertTo-VersionParts $Current
    if (-not $a -or -not $b) { return $false }

    $len = [Math]::Max($a.Nums.Count, $b.Nums.Count)
    for ($i = 0; $i -lt $len; $i++) {
        $x = if ($i -lt $a.Nums.Count) { $a.Nums[$i] } else { 0 }
        $y = if ($i -lt $b.Nums.Count) { $b.Nums[$i] } else { 0 }
        if ($x -gt $y) { return $true }
        if ($x -lt $y) { return $false }
    }
    if ($a.Pre -eq '' -and $b.Pre -ne '') { return $true }    # 1.0.0 beats 1.0.0-alpha
    if ($a.Pre -ne '' -and $b.Pre -eq '') { return $false }
    if ($a.Pre -eq $b.Pre) { return $false }

    # Pre-release identifiers compare dot by dot, not as one string: comparing
    # "alpha.10" against "alpha.2" as text puts 10 before 2, so an update past
    # .9 would never be offered. Numeric parts compare numerically, a numeric
    # part ranks below an alphanumeric one, and if all shared parts match the
    # longer identifier list wins.
    $ap = $a.Pre.Split('.')
    $bp = $b.Pre.Split('.')
    for ($i = 0; $i -lt [Math]::Max($ap.Count, $bp.Count); $i++) {
        if ($i -ge $ap.Count) { return $false }   # b has more parts, so b is newer
        if ($i -ge $bp.Count) { return $true }
        $x = $ap[$i]; $y = $bp[$i]
        $xn = 0; $yn = 0
        $xIsNum = [int]::TryParse($x, [ref]$xn)
        $yIsNum = [int]::TryParse($y, [ref]$yn)
        if ($xIsNum -and $yIsNum) {
            if ($xn -ne $yn) { return ($xn -gt $yn) }
        } elseif ($xIsNum -ne $yIsNum) {
            return (-not $xIsNum)                 # numeric ranks below alphanumeric
        } else {
            $c = [string]::Compare($x, $y, $true)
            if ($c -ne 0) { return ($c -gt 0) }
        }
    }
    return $false
}

# --------------------------------------------------------------------- UI ---

$cfg = Read-Config

# Which throttle's table this window is editing. Resolved once, at startup: the
# answer only changes if someone replugs a different throttle, and a window that
# silently swapped which table it was editing mid-edit would be worse than one
# that needs reopening.
$script:groups = @(Get-ThrottleGroups -Config $cfg)
$script:group  = Select-ActiveGroup -Groups $script:groups
if (-not $script:group) {
    throw "config.json has no throttles in it:`n$configPath"
}

$ratios  = New-Object System.Collections.ArrayList
$skipped = New-Object System.Collections.ArrayList
foreach ($r in @($script:group.ratios)) {
    if (-not $r.name) { continue }
    # A hand-edited ratio outside a whole 0..100 is left out of the table rather
    # than shown: the throttle refuses it, so a row you can see and select but
    # cannot apply would be worse than one that is plainly not there.
    $n = 0
    if ([int]::TryParse([string]$r.ratio, [ref]$n) -and $n -ge 0 -and $n -le 100) {
        [void]$ratios.Add([pscustomobject]@{ name = [string]$r.name; ratio = $n })
    } else {
        [void]$skipped.Add("$($r.name) = $($r.ratio)")
    }
}

$form = New-Object System.Windows.Forms.Form
$form.Text = "Afterburner detent ratios  -  v$version"
# Same file the Start Menu shortcut points at, so the window and the entry that
# opened it match in the taskbar. A missing icon is not worth failing over.
$iconPath = Join-Path $scriptDir 'app.ico'
if (Test-Path -LiteralPath $iconPath) {
    try { $form.Icon = New-Object System.Drawing.Icon $iconPath } catch { }
}
$form.Size = New-Object System.Drawing.Size(560, 560)
$form.StartPosition = 'CenterScreen'
# Raised by the same 16px the list and the button column moved down for the
# "Last detected" label, and again by 22px for the throttle header, so shrinking
# to the minimum leaves exactly the gap between Refresh and Save it always had.
$form.MinimumSize = New-Object System.Drawing.Size(480, 498)

$lblDevice = New-Object System.Windows.Forms.Label
$lblDevice.Location = New-Object System.Drawing.Point(12, 12)
$lblDevice.Size = New-Object System.Drawing.Size(520, 34)
$lblDevice.Text = 'Looking for your throttle...'
$lblDevice.Anchor = 'Top,Left,Right'
$form.Controls.Add($lblDevice)

$lblDetected = New-Object System.Windows.Forms.Label
$lblDetected.Location = New-Object System.Drawing.Point(12, 48)
$lblDetected.Size = New-Object System.Drawing.Size(400, 18)
$lblDetected.AutoEllipsis = $true
$lblDetected.Text = 'Last detected: none'
$lblDetected.Anchor = 'Top,Left,Right'
$form.Controls.Add($lblDetected)

# Which throttle the table below belongs to. Static: there is nothing to
# choose between until someone owns a second throttle, and the helper and this
# window resolve that the same way - by what is plugged in.
$lblGroup = New-Object System.Windows.Forms.Label
$lblGroup.Location = New-Object System.Drawing.Point(12, 72)
$lblGroup.Size = New-Object System.Drawing.Size(400, 18)
$lblGroup.Anchor = 'Top,Left,Right'
$lblGroup.Font = New-Object System.Drawing.Font($lblGroup.Font, [System.Drawing.FontStyle]::Bold)
$form.Controls.Add($lblGroup)

$list = New-Object System.Windows.Forms.ListView
$list.Location = New-Object System.Drawing.Point(12, 92)
$list.Size = New-Object System.Drawing.Size(400, 342)
$list.View = 'Details'
$list.FullRowSelect = $true
$list.MultiSelect = $false
# No grid lines: the Win32 header draws its column divider on the last pixel of
# the column while the item area draws its line one pixel further right, in a
# lighter shade, so the two never line up. Only owner-drawing the whole control
# would fix that, which is not worth reimplementing selection and the active-row
# highlight for. The header dividers alone read fine.
$list.GridLines = $false
$list.HideSelection = $false
$list.Anchor = 'Top,Left,Bottom,Right'
[void]$list.Columns.Add('Aircraft', 250)
[void]$list.Columns.Add('Ratio %', 110)

# Owner-drawn, for two reasons the stock painter cannot cover:
#
#   * GridLines draws its vertical lines one pixel right of the header's own
#     column dividers, and in a lighter shade, so the two never line up.
#     Painting the rows here means horizontal separators without that mismatch.
#   * The header has no bottom edge - the first row butts straight up against
#     it - so it needs one drawn.
#
# DrawDefault is no use for either: the system paints after the handler returns
# and would cover anything drawn here, so the row is painted in full.
$script:ruleColor   = [System.Drawing.Color]::FromArgb(229, 229, 229)
$script:headerColor = [System.Drawing.Color]::FromArgb(190, 190, 190)

$list.OwnerDraw = $true

$list.Add_DrawColumnHeader({
    param($sender, $e)
    $e.DrawBackground()
    $e.DrawText()
    $pen = New-Object System.Drawing.Pen $script:headerColor
    $e.Graphics.DrawLine($pen, $e.Bounds.Left, $e.Bounds.Bottom - 1, $e.Bounds.Right, $e.Bounds.Bottom - 1)
    $pen.Dispose()
})

# Deliberately empty. The control repaints a single cell on mouse-over, raising
# DrawItem without raising DrawSubItem for every subitem in the same pass, so a
# row-wide fill here wipes out the text of cells that are not being redrawn -
# hovering a row made its ratio vanish. Each cell paints itself below instead.
$list.Add_DrawItem({ param($sender, $e) })

# One cell: its own background, its own text, its own slice of the separator.
$list.Add_DrawSubItem({
    param($sender, $e)
    $back = if ($e.Item.Selected) { [System.Drawing.SystemColors]::Highlight } else { $e.Item.BackColor }
    $fore = if ($e.Item.Selected) { [System.Drawing.SystemColors]::HighlightText } else { $e.Item.ForeColor }
    $brush = New-Object System.Drawing.SolidBrush $back
    $e.Graphics.FillRectangle($brush, $e.Bounds)
    $brush.Dispose()
    $flags = [System.Windows.Forms.TextFormatFlags]::VerticalCenter -bor
             [System.Windows.Forms.TextFormatFlags]::EndEllipsis -bor
             [System.Windows.Forms.TextFormatFlags]::NoPrefix
    $r = New-Object System.Drawing.Rectangle (
            ($e.Bounds.Left + 6), $e.Bounds.Top, ($e.Bounds.Width - 8), ($e.Bounds.Height - 1))
    [System.Windows.Forms.TextRenderer]::DrawText($e.Graphics, $e.SubItem.Text, $e.Item.Font, $r, $fore, $flags)
    $pen = New-Object System.Drawing.Pen $script:ruleColor
    $e.Graphics.DrawLine($pen, $e.Bounds.Left, $e.Bounds.Bottom - 1, $e.Bounds.Right, $e.Bounds.Bottom - 1)
    $pen.Dispose()
})

function Update-ColumnFit {
    <#
        Give the leftover width to the name column so the two columns fill the
        list exactly - the fixed widths otherwise leave a headerless strip on
        the right. Re-entrant guard because setting a width raises Resize again.
    #>
    if ($script:fitting) { return }
    $script:fitting = $true
    try {
        $avail = $list.ClientSize.Width
        # A scrollbar eats into the client width; the last row hanging past the
        # bottom is the plainest way to know one is there.
        if ($list.Items.Count -gt 0 -and
            $list.Items[$list.Items.Count - 1].Bounds.Bottom -gt $list.ClientSize.Height) {
            $avail -= [System.Windows.Forms.SystemInformation]::VerticalScrollBarWidth
        }
        $w = $avail - $list.Columns[1].Width
        if ($w -ge 120) { $list.Columns[0].Width = $w }
    } finally { $script:fitting = $false }
}
$list.Add_Resize({ Update-ColumnFit })

$form.Controls.Add($list)

# What the throttle currently reports, which table row put it there, and what
# DCS last told the helper it was flying. All three are needed: the device
# stores a percentage and not which row produced it, so the percentage alone lit
# up every row sharing that number, and the aircraft name alone cannot describe
# a ratio applied by hand from this window.
$script:currentPercent = $null
$script:applied        = $null
$script:detected       = $null
# The name as the label shows it, which is also exactly what Copy copies.
$script:detectedName   = 'none'

$script:activeBack = [System.Drawing.Color]::FromArgb(198, 239, 206)
$script:activeFore = [System.Drawing.Color]::FromArgb(0, 97, 0)

function Update-Highlight {
    <#
        Green means "this row is what is on the throttle right now".

        The row is named outright. helper.ps1 records which table entry it
        resolved to, and Activate records the row you picked, so the automatic
        and the by-hand case both point at a single row and there is nothing
        left to infer. That replaced matching the detected module name against
        every entry, which lit up every row that shared a percentage and could
        not see a hand-applied ratio at all - Activate on a row for an aircraft
        DCS had never reported lit nothing.

        The percentage on the device still has to agree, and that is what keeps
        a stale record from lying. Edit the applied row's ratio without
        re-applying it, or let something else write the device, and the row goes
        quiet until it is true again.

        With no row recorded, nothing is green: no detection yet, a restore to
        neutral, or an aircraft that fell through to noMatchRatio and so belongs
        to no row. The device line above still reports the raw percentage, so
        what is physically on the throttle is never hidden.
    #>
    $appliedName = if ($script:applied) { [string]$script:applied.name } else { '' }

    foreach ($item in $list.Items) {
        $isActive = $appliedName -and
                    ([string]$item.Text -ieq $appliedName) -and
                    ($null -ne $script:currentPercent) -and
                    ([string]$item.SubItems[1].Text -eq [string]$script:currentPercent)

        if ($isActive) {
            $item.BackColor = $script:activeBack
            $item.ForeColor = $script:activeFore
        } else {
            $item.BackColor = $list.BackColor
            $item.ForeColor = $list.ForeColor
        }
    }
}

function Update-GroupLabel {
    <#
        Name the throttle whose table is on screen. Always shown, even with the
        single group that ships: the point is that the table belongs to a
        device, which is not obvious from a bare list.

        Whether that device is actually present comes from the same read that
        fills the device line, so the header cannot claim a throttle is there
        when the line above it says otherwise.
    #>
    param([bool]$Connected)

    $name = if ([string]::IsNullOrWhiteSpace($script:group.label)) {
        if (@($script:group.match).Count) { @($script:group.match) -join ', ' } else { 'Any WinWing throttle' }
    } else { $script:group.label }

    if ($Connected) {
        $lblGroup.ForeColor = [System.Drawing.Color]::Black
        $lblGroup.Text = "Ratios for: $name"
    } else {
        $lblGroup.ForeColor = [System.Drawing.Color]::DimGray
        $suffix = if ($script:groups.Count -gt 1) { ' (not detected - showing the first table)' }
                  else { ' (not detected)' }
        $lblGroup.Text = "Ratios for: $name$suffix"
    }
}

function Update-DetectedLabel {
    if (-not $script:detected) {
        $lblDetected.ForeColor = [System.Drawing.Color]::DimGray
        $script:detectedName = 'none'
        $lblDetected.Text = "Last detected: $($script:detectedName)"
        return
    }
    $lblDetected.ForeColor = $script:activeFore
    $script:detectedName = [string]$script:detected.name
    $text = "Last detected: $($script:detectedName)"
    # A plain name hit is already obvious from the green row, so it adds nothing.
    # Anything else - the NONE fallback, or no NONE entry at all - is worth
    # spelling out, because then which row is green is not self-explanatory.
    $via = [string]$script:detected.via
    if ($via -and $via -notlike 'matched *') { $text += "   ($via)" }
    $lblDetected.Text = $text
}

function Update-List {
    <#
        -SelectIndex re-selects by position, -SelectName by name. Moves and the
        A-Z sort must use the index: they care about where a row landed, and a
        name lookup would pick the wrong row if two ever shared a name.
    #>
    param([string]$SelectName, [int]$SelectIndex = -1)
    $list.BeginUpdate()
    $list.Items.Clear()
    for ($i = 0; $i -lt $ratios.Count; $i++) {
        $r = $ratios[$i]
        $item = New-Object System.Windows.Forms.ListViewItem($r.name)
        [void]$item.SubItems.Add([string]$r.ratio)
        [void]$list.Items.Add($item)
        $hit = if ($SelectIndex -ge 0) { $i -eq $SelectIndex } else { $SelectName -and $r.name -eq $SelectName }
        if ($hit) { $item.Selected = $true; $item.EnsureVisible() }
    }
    Update-Highlight
    $list.EndUpdate()
    Update-ColumnFit
    Update-ButtonState
}

function New-Button {
    param([string]$Text, [int]$Y, [scriptblock]$OnClick, [string]$Tip)
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $Text
    $b.Location = New-Object System.Drawing.Point(424, $Y)
    $b.Size = New-Object System.Drawing.Size(108, 32)
    $b.Anchor = 'Top,Right'
    $b.Add_Click($OnClick)
    if ($Tip) { (New-Object System.Windows.Forms.ToolTip).SetToolTip($b, $Tip) }
    $form.Controls.Add($b)
    return $b
}

function Show-EntryDialog {
    <# Add/edit prompt. Returns a hashtable or $null if cancelled. #>
    param([string]$Name = '', [int]$Ratio = 75, [string]$Title = 'Add aircraft', [switch]$LockName)

    $d = New-Object System.Windows.Forms.Form
    $d.Text = $Title
    $d.Size = New-Object System.Drawing.Size(400, 268)
    $d.StartPosition = 'CenterParent'
    $d.FormBorderStyle = 'FixedDialog'
    $d.MinimizeBox = $false; $d.MaximizeBox = $false

    $l1 = New-Object System.Windows.Forms.Label
    $l1.Text = 'Aircraft name (matched inside the DCS name):'
    $l1.Location = New-Object System.Drawing.Point(12, 14)
    $l1.Size = New-Object System.Drawing.Size(360, 18)
    $d.Controls.Add($l1)

    $tb = New-Object System.Windows.Forms.TextBox
    $tb.Text = $Name
    $tb.Location = New-Object System.Drawing.Point(12, 34)
    $tb.Size = New-Object System.Drawing.Size(360, 24)
    $d.Controls.Add($tb)

    $l2 = New-Object System.Windows.Forms.Label
    $l2.Text = 'e.g. FA-18 matches FA-18C_hornet.   NONE = fallback for anything unmatched.'
    $l2.Location = New-Object System.Drawing.Point(12, 62)
    $l2.Size = New-Object System.Drawing.Size(360, 34)
    $l2.ForeColor = [System.Drawing.Color]::DimGray
    $d.Controls.Add($l2)

    if ($LockName) {
        $tb.ReadOnly  = $true
        $tb.TabStop   = $false
        $tb.BackColor = [System.Drawing.SystemColors]::Control
        $l2.Text = 'NONE is the fallback for anything unmatched, so its name is fixed. Its ratio is yours to set.'
        $d.Add_Shown({ $num.Select() })
    }

    $l3 = New-Object System.Windows.Forms.Label
    $l3.Text = 'Ratio %'
    $l3.Location = New-Object System.Drawing.Point(12, 108)
    $l3.Size = New-Object System.Drawing.Size(60, 18)
    $d.Controls.Add($l3)

    $num = New-Object System.Windows.Forms.NumericUpDown
    $num.Minimum = 0; $num.Maximum = 100
    $num.Value = [Math]::Min([Math]::Max($Ratio, 0), 100)
    $num.Location = New-Object System.Drawing.Point(78, 106)
    $num.Size = New-Object System.Drawing.Size(70, 24)
    $d.Controls.Add($num)

    $ok = New-Object System.Windows.Forms.Button
    $ok.Text = 'OK'; $ok.DialogResult = 'OK'
    $ok.Location = New-Object System.Drawing.Point(196, 176)
    $ok.Size = New-Object System.Drawing.Size(84, 30)
    $d.Controls.Add($ok)

    $cancel = New-Object System.Windows.Forms.Button
    $cancel.Text = 'Cancel'; $cancel.DialogResult = 'Cancel'
    $cancel.Location = New-Object System.Drawing.Point(288, 176)
    $cancel.Size = New-Object System.Drawing.Size(84, 30)
    $d.Controls.Add($cancel)

    $d.AcceptButton = $ok; $d.CancelButton = $cancel

    if ($d.ShowDialog($form) -ne 'OK') { return $null }
    $n = $tb.Text.Trim()
    if (-not $n) {
        [void][System.Windows.Forms.MessageBox]::Show($form, 'The aircraft name cannot be blank.', 'Nothing entered', 'OK', 'Warning')
        return $null
    }
    return @{ name = $n; ratio = [int]$num.Value }
}

function Get-Selected {
    if ($list.SelectedItems.Count -eq 0) { return $null }
    $name = $list.SelectedItems[0].Text
    return ($ratios | Where-Object { $_.name -eq $name } | Select-Object -First 1)
}

function Get-MoveFloor {
    <#
        NONE is the fallback rather than an aircraft, so it is pinned to the top
        and never moves. Everything else reorders within the rows beneath it.
        A table with no NONE entry has no pinned row and starts at 0.
    #>
    if ($ratios.Count -gt 0 -and $ratios[0].name -ieq 'NONE') { return 1 }
    return 0
}

function Move-Selected {
    <# Shift the selected row one position, keeping the selection on it. #>
    param([Parameter(Mandatory)][int]$Delta)

    if ($list.SelectedIndices.Count -eq 0) { return }
    $from = $list.SelectedIndices[0]
    $to   = $from + $Delta
    $floor = Get-MoveFloor
    if ($from -lt $floor -or $to -lt $floor -or $to -ge $ratios.Count) { return }

    $row = $ratios[$from]
    $ratios.RemoveAt($from)
    $ratios.Insert($to, $row)
    Update-List -SelectIndex $to
}

# Sits on the "Last detected" line, and is always there and always enabled.
$btnCopy = New-Button 'Copy' 46 {
    try { [System.Windows.Forms.Clipboard]::SetText($script:detectedName) }
    catch {
        [void][System.Windows.Forms.MessageBox]::Show($form, $_.Exception.Message, 'Could not copy', 'OK', 'Error')
    }
} 'Copy the last detected aircraft name'
$btnCopy.Height = 24

[void](New-Button 'Add' 92 {
    $r = Show-EntryDialog
    if (-not $r) { return }
    $clash = $ratios | Where-Object { $_.name -ieq $r.name } | Select-Object -First 1
    if ($clash) {
        [void][System.Windows.Forms.MessageBox]::Show($form, "'$($r.name)' is already in the list.", 'Already there', 'OK', 'Warning')
        return
    }
    [void]$ratios.Add([pscustomobject]@{ name = $r.name; ratio = $r.ratio })
    Update-List -SelectName $r.name
} 'Add an aircraft to the table')

$editAction = {
    $sel = Get-Selected
    if (-not $sel) { return }
    $isNone = $sel.name -ieq 'NONE'
    $r = Show-EntryDialog -Name $sel.name -Ratio $sel.ratio -Title 'Edit aircraft' -LockName:$isNone
    if (-not $r) { return }
    # The fallback's name is fixed - renaming it away would remove it as surely
    # as deleting it - so only the ratio comes back from the dialog.
    if ($isNone) { $r.name = $sel.name }
    # Same clash rule as Add. The entry being edited is skipped by reference, so
    # renaming something to itself - or just changing its case - is not a clash.
    $clash = $ratios | Where-Object { -not [object]::ReferenceEquals($_, $sel) -and $_.name -ieq $r.name } | Select-Object -First 1
    if ($clash) {
        [void][System.Windows.Forms.MessageBox]::Show($form, "'$($r.name)' is already in the list.", 'Already there', 'OK', 'Warning')
        return
    }
    $sel.name = $r.name; $sel.ratio = $r.ratio
    Update-List -SelectName $r.name
}
$btnEdit = New-Button 'Edit' 130 $editAction 'Change the selected entry'

$btnDelete = New-Button 'Delete' 168 {
    $sel = Get-Selected
    if (-not $sel) { return }
    if ($sel.name -ieq 'NONE') { return }
    $answer = [System.Windows.Forms.MessageBox]::Show($form, "Remove '$($sel.name)' from the table?", 'Remove entry', 'YesNo', 'Question')
    if ($answer -ne 'Yes') { return }
    $ratios.Remove($sel)
    Update-List
} 'Remove the selected entry'

$btnUp = New-Button 'Move Up' 206 { Move-Selected -Delta -1 } 'Move the selected entry one row up'

$btnDown = New-Button 'Move Down' 244 { Move-Selected -Delta 1 } 'Move the selected entry one row down'

[void](New-Button 'A-Z' 282 {
    if ($ratios.Count -lt 2) { return }
    # NONE sorts to the top rather than under N, and this is also the only way
    # to get it back there if an older config has it somewhere in the middle.
    $none = @($ratios | Where-Object { $_.name -ieq 'NONE' })
    $rest = @($ratios | Where-Object { $_.name -ine 'NONE' } | Sort-Object { $_.name })
    $keep = if ($list.SelectedIndices.Count -gt 0) { $ratios[$list.SelectedIndices[0]] } else { $null }
    $ratios.Clear()
    foreach ($r in $none) { [void]$ratios.Add($r) }
    foreach ($r in $rest) { [void]$ratios.Add($r) }
    if ($keep) { Update-List -SelectIndex $ratios.IndexOf($keep) } else { Update-List }
} 'Sort the table A-Z, keeping NONE at the top')

$btnActivate = New-Button 'Activate' 332 {
    $sel = Get-Selected
    if (-not $sel) { return }
    Enter-Write
    try {
        $applied = Set-CurrentRatio -Group $script:group -Percent $sel.ratio
        if ($null -eq $applied) {
            [void][System.Windows.Forms.MessageBox]::Show($form,
                "Could not reach the throttle.`n`nIf this is the first time, calibrate the afterburner detent in SimAppPro - until then there is no ratio to set.",
                'Throttle not found', 'OK', 'Warning')
        } else {
            # This row is now the one on the throttle, so it is the one that
            # goes green - whether or not DCS is running, and whether or not it
            # ever reported this aircraft.
            #
            # lastDetectedAircraft is left alone: applying a ratio by hand does
            # not change what the player is flying, so the label above keeps its
            # name. Tuning the ratio for the aircraft you are in and pressing
            # Activate still lights the row on its new value, because the row
            # was re-recorded here and the device now agrees with it.
            Write-AppliedProfile -Name $sel.name -Ratio $sel.ratio
            Refresh-Device
        }
    } catch {
        [void][System.Windows.Forms.MessageBox]::Show($form, $_.Exception.Message, 'Could not set the ratio', 'OK', 'Error')
    } finally { Exit-Write }
} 'Apply this ratio to the throttle now'

[void](New-Button 'Restore Default' 370 {
    $answer = [System.Windows.Forms.MessageBox]::Show($form,
        "Restore the throttle to how it ships?`r`n`r`nThe detent goes back to having no afterburner mapping. Your table is not touched, and the detent calibration is left alone.",
        'Restore default', 'YesNo', 'Question')
    if ($answer -ne 'Yes') { return }
    Enter-Write
    try {
        $r = Clear-CurrentRatio -Group $script:group
        if ($null -eq $r) {
            [void][System.Windows.Forms.MessageBox]::Show($form, 'Could not reach the throttle.', 'Throttle not found', 'OK', 'Warning')
        } else {
            # Nothing from the table is on the throttle any more, so nothing
            # should be green. The detected name stands: DCS is still flying
            # whatever it was flying.
            Write-AppliedProfile -Name ''
            Refresh-Device
        }
    } catch {
        [void][System.Windows.Forms.MessageBox]::Show($form, $_.Exception.Message, 'Could not restore the default', 'OK', 'Error')
    } finally { Exit-Write }
} 'Put the throttle back to how it ships, with no ratio applied')

[void](New-Button 'Refresh' 408 { Refresh-Device } 'Re-read the value currently on the throttle')

function Update-ButtonState {
    <# Every row-scoped button is dead without a selection, so none stay lit. #>
    $i = if ($list.SelectedIndices.Count -gt 0) { $list.SelectedIndices[0] } else { -1 }
    $has = $i -ge 0
    # NONE is what every unmatched aircraft falls back to, so it stays put and
    # stays in the table. Its ratio is still editable.
    $isNone = $has -and $ratios[$i].name -ieq 'NONE'
    $btnEdit.Enabled = $has
    $btnDelete.Enabled = $has -and -not $isNone
    $btnActivate.Enabled = $has

    $floor = Get-MoveFloor
    $btnUp.Enabled   = $has -and $i -gt $floor
    $btnDown.Enabled = $has -and $i -ge $floor -and $i -lt ($ratios.Count - 1)
}
$list.Add_SelectedIndexChanged({ Update-ButtonState })

Add-Type -Namespace Wctrl -Name Input -MemberDefinition @'
[StructLayout(LayoutKind.Sequential)]
public struct MSG {
    public IntPtr hwnd; public uint message; public IntPtr wParam;
    public IntPtr lParam; public uint time; public int ptX; public int ptY;
}
[DllImport("user32.dll")]
public static extern bool PeekMessage(out MSG m, IntPtr hwnd, uint min, uint max, uint remove);
'@

function Clear-QueuedInput {
    <#
        Throw away input that piled up while the UI thread was busy.

        Disabling the buttons does not do this. Click handlers run on the UI
        thread, so nothing in the queue is looked at until the handler returns -
        by which point the finally has already re-enabled the buttons, and every
        impatient click is delivered and replays the write. Five clicks on
        Activate meant five full enumerate / read / write / read-back rounds of
        an identical value.

        So the buttons stay live and responsive, and the queue is emptied here
        instead: PM_REMOVE with no dispatch, so the clicks are dropped rather
        than acted on. Mouse and keys both, since a held Space or Enter on a
        focused button auto-repeats the same way.

        This is deliberately not filtered by target window - a click meant for
        Close during the freeze goes too. It is one click to make again, and
        the alternative is that the queue cannot be cleared at all: mouse
        messages are hit-tested when they are pulled off the queue, not when
        they land on it, so there is no window to filter on yet.
    #>
    $msg = New-Object 'Wctrl.Input+MSG'
    $PM_REMOVE = 1
    # WM_MOUSEFIRST..WM_MOUSELAST, then WM_KEYDOWN..WM_KEYUP.
    while ([Wctrl.Input]::PeekMessage([ref]$msg, [IntPtr]::Zero, 0x0200, 0x020E, $PM_REMOVE)) { }
    while ([Wctrl.Input]::PeekMessage([ref]$msg, [IntPtr]::Zero, 0x0100, 0x0101, $PM_REMOVE)) { }
}

function Enter-Write {
    <# Activate and Restore Default both open the device, read 0x11C, write it
       back and read it again, which can take a couple of seconds. The cursor is
       the only thing that changes; nothing is disabled. #>
    $form.Cursor = 'WaitCursor'
}

function Exit-Write {
    <# Always from a finally, so a thrown write still clears the queue. #>
    Clear-QueuedInput
    $form.Cursor = 'Default'
}

function Refresh-Device {
    $lblDevice.Text = 'Reading the throttle...'
    $form.Refresh()
    # Cheap file read, and independent of whether the throttle answers: a device
    # error should not also blank out what was last recorded.
    $state = Read-State
    $script:detected = $state.aircraft
    $script:applied  = $state.profile
    Update-DetectedLabel
    try {
        $cur = Get-CurrentRatio -Group $script:group
        Update-GroupLabel -Connected ($null -ne $cur)
        if ($null -eq $cur) {
            $script:currentPercent = $null
            $lblDevice.ForeColor = [System.Drawing.Color]::Firebrick
            $lblDevice.Text = "No calibrated throttle found. Calibrate the afterburner detent in SimAppPro once, then reopen this."
        } else {
            $script:currentPercent = $cur.Percent
            $lblDevice.ForeColor = [System.Drawing.Color]::Black
            $shown = if ($null -eq $cur.Percent) { 'Inactivated (no ratio applied)' } else { "$($cur.Percent)%" }
            $lblDevice.Text = "$($cur.Device)`r`nCurrently on the throttle: $shown"
        }
    } catch {
        $script:currentPercent = $null
        Update-GroupLabel -Connected $false
        $lblDevice.ForeColor = [System.Drawing.Color]::Firebrick
        $lblDevice.Text = "Could not read the throttle: $($_.Exception.Message)"
    }
    Update-Highlight
}

$lblUpdate = New-Object System.Windows.Forms.LinkLabel
$lblUpdate.Location = New-Object System.Drawing.Point(12, 444)
$lblUpdate.Size = New-Object System.Drawing.Size(400, 22)
$lblUpdate.Anchor = 'Bottom,Left'
$lblUpdate.Visible = $false
$form.Controls.Add($lblUpdate)

$btnSave = New-Object System.Windows.Forms.Button
$btnSave.Text = 'Save'
$btnSave.Location = New-Object System.Drawing.Point(320, 474)
$btnSave.Size = New-Object System.Drawing.Size(100, 34)
$btnSave.Anchor = 'Bottom,Right'
$btnSave.Add_Click({
    try {
        Write-ConfigRatios -Ratios @($ratios) -GroupIndex $script:group.index
        $btnSave.Text = 'Saved'
        $form.Refresh()
        Start-Sleep -Milliseconds 400
        $btnSave.Text = 'Save'
    } catch {
        [void][System.Windows.Forms.MessageBox]::Show($form, $_.Exception.Message, 'Could not save', 'OK', 'Error')
    }
})
$form.Controls.Add($btnSave)

$btnClose = New-Object System.Windows.Forms.Button
$btnClose.Text = 'Close'
$btnClose.Location = New-Object System.Drawing.Point(428, 474)
$btnClose.Size = New-Object System.Drawing.Size(104, 34)
$btnClose.Anchor = 'Bottom,Right'
$btnClose.Add_Click({ $form.Close() })
$form.Controls.Add($btnClose)

$lblHint = New-Object System.Windows.Forms.Label
$lblHint.Location = New-Object System.Drawing.Point(12, 470)
$lblHint.Size = New-Object System.Drawing.Size(300, 44)
$lblHint.ForeColor = [System.Drawing.Color]::DimGray
$lblHint.Anchor = 'Bottom,Left'
$lblHint.Text = "Green = the module DCS last reported.`r`nChanges apply in DCS within ~2 seconds."
$form.Controls.Add($lblHint)

# Double-clicking a row is the obvious way to edit it.
$list.Add_DoubleClick($editAction)

# Warn on closing with unsaved edits rather than losing them silently.
$savedSnapshot = ($ratios | ForEach-Object { "$($_.name)=$($_.ratio)" }) -join '|'
$form.Add_FormClosing({
    $now = ($ratios | ForEach-Object { "$($_.name)=$($_.ratio)" }) -join '|'
    if ($now -eq $script:savedSnapshot) { return }
    $answer = [System.Windows.Forms.MessageBox]::Show($form, 'Save your changes before closing?', 'Unsaved changes', 'YesNoCancel', 'Question')
    if ($answer -eq 'Cancel') { $_.Cancel = $true; return }
    if ($answer -eq 'Yes') {
        try { Write-ConfigRatios -Ratios @($ratios) -GroupIndex $script:group.index }
        catch {
            [void][System.Windows.Forms.MessageBox]::Show($form, $_.Exception.Message, 'Could not save', 'OK', 'Error')
            $_.Cancel = $true
        }
    }
})
$btnSave.Add_Click({ $script:savedSnapshot = ($ratios | ForEach-Object { "$($_.name)=$($_.ratio)" }) -join '|' })
$script:savedSnapshot = $savedSnapshot

Update-GroupLabel -Connected $false
Update-List
$form.Add_Shown({
    $form.Activate()

    # Publish this window so a second launch raises it instead of opening
    # another. Done here because the handle does not exist until the form is
    # shown; a launch landing before this reads zero and quietly stands down,
    # which is right, because this window is a moment from appearing anyway.
    try {
        $view = $script:instanceMap.CreateViewAccessor(0, 8)
        try { $view.Write(0, [int64]$form.Handle) } finally { $view.Dispose() }
    } catch { }

    Refresh-Device

    # Say so, rather than letting a row the user hand-edited just disappear.
    if ($skipped.Count -gt 0) {
        $what = if ($skipped.Count -eq 1) { 'entry whose ratio is' } else { 'entries whose ratios are' }
        [void][System.Windows.Forms.MessageBox]::Show($form,
            ("config.json has $($skipped.Count) $what not a whole number from 0 to 100:`r`n`r`n" +
             (($skipped | ForEach-Object { "    $_" }) -join "`r`n") +
             "`r`n`r`nThose rows are not listed here and are never sent to the throttle. " +
             "Correct them in config.json, or save from this window to drop them for good."),
            'Entries ignored', 'OK', 'Warning')
    }

    if ($cfg.PSObject.Properties['checkForUpdates'] -and -not $cfg.checkForUpdates) { return }
    $latest = Get-LatestRelease
    if ($latest -and (Test-IsNewer -Candidate $latest.Tag -Current $version)) {
        $lblUpdate.Text = "Update available: $($latest.Tag)  (you have v$version)"
        $lblUpdate.Tag = $latest.Url
        $lblUpdate.Visible = $true
        $lblUpdate.Add_LinkClicked({ Start-Process $lblUpdate.Tag })
    }
})

[void]$form.ShowDialog()

# Both are held for the life of the window. Releasing them here just hands off
# to the next launch immediately, instead of waiting on the process to tear
# down; the kernel would drop them either way.
$script:instanceMap.Dispose()
$script:instanceMutex.Dispose()
