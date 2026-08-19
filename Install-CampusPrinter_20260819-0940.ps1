#Requires -Version 5.1
<#
.SYNOPSIS
    Bind one network printer on a Windows 11 client using ONLY a print driver
    package kept locally under Driver\<vendor package folder>. ASCII only.

.DESCRIPTION
    BUILD 20260819-0940

    Fixes vs 20260819-0925
      * driver-origin check now understands the DriverStore layout. Get-PrinterDriver
        returns InfPath as
        C:\Windows\System32\DriverStore\FileRepository\<originalinf>.inf_amd64_<hash>\<originalinf>.inf
        so comparing its leaf against oemNN.inf always failed and produced a false
        "exists but came from ..." warning plus a needless re-registration on every
        run. The check now accepts oemNN.inf, the original INF name, and the
        FileRepository folder derived from the original INF name.
      * the "N usable" counter in the package summary no longer prints blank
        (an if-statement result was being unrolled before assignment)
      * ForceStage now really forces re-registration; without it an already
        correct driver is reused and the run finishes in about a second

.EXAMPLE
    .\Install-CampusPrinter_20260819-0940.ps1 -Diagnose
    .\Install-CampusPrinter_20260819-0940.ps1 -CheckDriverPackage
    .\Install-CampusPrinter_20260819-0940.ps1 -InstallDriverOnly
    .\Install-CampusPrinter_20260819-0940.ps1
    .\Install-CampusPrinter_20260819-0940.ps1 -Detect
    .\Install-CampusPrinter_20260819-0940.ps1 -Uninstall

.NOTES
    Exit codes: 0 ok / 1 generic / 2 not elevated / 3 unreachable
                4 driver policy or install failure / 5 port failure
                6 queue failure / 7 bad config / 8 package missing or incomplete
                9 package selection ambiguous
#>

[CmdletBinding()]
param(
    [string]$ConfigPath,
    [string]$LogFolder,
    [string]$DriverPackage,
    [switch]$Diagnose,
    [switch]$ListPackages,
    [switch]$CheckDriverPackage,
    [switch]$InstallDriverOnly,
    [switch]$Uninstall,
    [switch]$Detect,
    [switch]$ShowConfig,
    [switch]$ListLocalDrivers,
    [switch]$NoElevate
)

$ErrorActionPreference = 'Stop'
$ScriptBuild = '20260819-0940'
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Definition
$PortsKey  = 'HKLM:\SYSTEM\CurrentControlSet\Control\Print\Monitors\Standard TCP/IP Port\Ports'
$PrinterClassGuid = '{4d36e979-e325-11ce-bfc1-08002be10318}'
$ModelKeyword = 'PCL|PS|XPS|Universal|LaserJet|OfficeJet|DesignJet|Color|MFP|ApeosPort|DocuCentre|DocuPrint|Ricoh|Canon|Brother|Epson|Kyocera|Lexmark|Samsung|Sharp|Toshiba|Xerox|Print'

if (-not $ConfigPath) {
    $jsonCandidate = Get-ChildItem -LiteralPath $ScriptDir -Filter 'printer*.json' -File -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
    $ConfigPath = if ($jsonCandidate) { $jsonCandidate.FullName } else { Join-Path $ScriptDir 'printer.json' }
}

function Write-Log {
    param([string]$Message, [ValidateSet('INFO', 'OK', 'WARN', 'ERR')][string]$Level = 'INFO')
    $line = '{0} [{1,-4}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    $color = @{ INFO = 'Gray'; OK = 'Green'; WARN = 'Yellow'; ERR = 'Red' }[$Level]
    Write-Host $line -ForegroundColor $color
}

function Test-IsAdmin {
    $p = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Test-FolderWritable {
    param([string]$Path)
    try {
        if (-not (Test-Path -LiteralPath $Path)) {
            New-Item -ItemType Directory -Path $Path -Force -ErrorAction Stop | Out-Null
        }
        $probe = Join-Path $Path ('.w{0}.tmp' -f [guid]::NewGuid().ToString('N').Substring(0, 8))
        [System.IO.File]::WriteAllText($probe, 'x')
        Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue
        return $true
    } catch { return $false }
}

function Get-PnpUtilPath {
    if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) {
        $p = Join-Path $env:WinDir 'SysNative\pnputil.exe'
        if (Test-Path -LiteralPath $p) { return $p }
    }
    return (Join-Path $env:WinDir 'System32\pnputil.exe')
}

# ======================= robust INF reading =======================
function Get-InfLines {
    param([string]$Path)
    $attempts = @(
        @{ Label = 'auto';    Read = { [System.IO.File]::ReadAllLines($Path) } },
        @{ Label = 'unicode'; Read = { [System.IO.File]::ReadAllLines($Path, [System.Text.Encoding]::Unicode) } },
        @{ Label = 'utf8';    Read = { [System.IO.File]::ReadAllLines($Path, [System.Text.Encoding]::UTF8) } },
        @{ Label = 'ansi';    Read = { [System.IO.File]::ReadAllLines($Path, [System.Text.Encoding]::Default) } }
    )
    foreach ($a in $attempts) {
        try {
            $lines = @(& $a.Read)
            $bracket = @($lines | Where-Object { $_ -match '^\s*\[.+\]\s*$' }).Count
            if ($bracket -ge 2) {
                return [pscustomobject]@{ Lines = $lines; Encoding = $a.Label; Sections = $bracket }
            }
        } catch { }
    }
    throw "Could not read '$Path' as an INF file with any known encoding."
}

function Get-InfSections {
    param([string[]]$Lines)
    $sections = @{}
    $current = ''
    foreach ($raw in $Lines) {
        if ($raw -match '^\s*;') { continue }
        $line = ($raw -replace '\s;.*$', '').Trim()
        if (-not $line) { continue }
        if ($line -match '^\[(.+?)\]$') {
            $current = $matches[1].Trim()
            if (-not $sections.ContainsKey($current)) { $sections[$current] = New-Object System.Collections.ArrayList }
            continue
        }
        if ($current) { [void]$sections[$current].Add($line) }
    }
    return $sections
}

function Get-InfStringTable {
    param($Sections)
    $strings = @{}
    foreach ($name in @($Sections.Keys)) {
        if ($name -notmatch '^Strings(\..+)?$') { continue }
        foreach ($line in $Sections[$name]) {
            if ($line -match '^\s*([^=]+?)\s*=\s*(.+)$') {
                $k = $matches[1].Trim(); $v = $matches[2].Trim().Trim('"')
                if (-not $strings.ContainsKey($k)) { $strings[$k] = $v }
            }
        }
    }
    return $strings
}

function Expand-InfToken {
    param([string]$Text, $Strings)
    $out = $Text
    for ($pass = 0; $pass -lt 3; $pass++) {
        if ($out -notmatch '%[^%]+%') { break }
        foreach ($m in [regex]::Matches($out, '%([^%]+)%')) {
            $k = $m.Groups[1].Value
            $val = $null
            if ($Strings.ContainsKey($k)) { $val = $Strings[$k] }
            else { foreach ($key in @($Strings.Keys)) { if ($key -ieq $k) { $val = $Strings[$key]; break } } }
            if ($null -ne $val) { $out = $out.Replace($m.Value, $val) }
        }
    }
    return $out.Trim().Trim('"')
}

function Get-InfMetadata {
    param([string]$Path)

    $read = Get-InfLines -Path $Path
    $sections = Get-InfSections -Lines $read.Lines
    $strings  = Get-InfStringTable -Sections $sections

    $class = ''; $classGuid = ''; $catalog = ''; $provider = ''; $driverVer = ''
    $verKey = @($sections.Keys) | Where-Object { $_ -ieq 'Version' } | Select-Object -First 1
    if ($verKey) {
        foreach ($line in $sections[$verKey]) {
            if ($line -notmatch '=') { continue }
            $k = ($line -split '=', 2)[0].Trim()
            $v = ($line -split '=', 2)[1].Trim().Trim('"')
            if ($k -ieq 'Class') { $class = $v }
            elseif ($k -ieq 'ClassGUID') { $classGuid = $v.ToLower() }
            elseif ($k -imatch '^CatalogFile') { if (-not $catalog) { $catalog = $v } }
            elseif ($k -ieq 'Provider') { $provider = Expand-InfToken -Text $v -Strings $strings }
            elseif ($k -ieq 'DriverVer') { $driverVer = $v }
        }
    }

    $models = New-Object System.Collections.ArrayList
    $mfgKey = @($sections.Keys) | Where-Object { $_ -ieq 'Manufacturer' } | Select-Object -First 1
    $mfgSections = New-Object System.Collections.ArrayList
    if ($mfgKey) {
        foreach ($line in $sections[$mfgKey]) {
            if ($line -notmatch '=') { continue }
            $parts = @((($line -split '=', 2)[1]) -split ',' | ForEach-Object { $_.Trim() })
            $base = $parts[0]
            if ($base) { [void]$mfgSections.Add($base) }
            for ($i = 1; $i -lt $parts.Count; $i++) {
                if ($parts[$i]) { [void]$mfgSections.Add("$base.$($parts[$i])") }
            }
        }
    }
    foreach ($secName in $mfgSections) {
        $hit = @($sections.Keys) | Where-Object { $_ -ieq $secName } | Select-Object -First 1
        if (-not $hit) { continue }
        foreach ($line in $sections[$hit]) {
            if ($line -notmatch '=') { continue }
            $name = Expand-InfToken -Text (($line -split '=', 2)[0].Trim()) -Strings $strings
            if ($name -and $name -notmatch '%' -and $models -notcontains $name) { [void]$models.Add($name) }
        }
    }

    $fallback = New-Object System.Collections.ArrayList
    if ($models.Count -lt 1) {
        foreach ($v in @($strings.Values)) {
            if ($v -match $ModelKeyword -and $v.Length -ge 6 -and $fallback -notcontains $v) { [void]$fallback.Add($v) }
        }
    }

    $srcFiles = New-Object System.Collections.ArrayList
    foreach ($name in @($sections.Keys)) {
        if ($name -notmatch '^SourceDisksFiles') { continue }
        foreach ($line in $sections[$name]) {
            if ($line -match '^\s*([^=]+?)\s*=') { [void]$srcFiles.Add($matches[1].Trim()) }
        }
    }

    return [pscustomobject]@{
        Path           = $Path
        FileName       = Split-Path -Leaf $Path
        Encoding       = $read.Encoding
        SectionCount   = $read.Sections
        Class          = $class
        ClassGuid      = $classGuid
        IsPrinter      = ($class -ieq 'Printer' -or $classGuid -eq $PrinterClassGuid)
        CatalogFile    = $catalog
        Provider       = $provider
        DriverVer      = $driverVer
        Models         = @($models)
        FallbackModels = @($fallback)
        SourceFiles    = @($srcFiles | Select-Object -Unique)
    }
}

# ======================= config =======================
function Import-PrinterConfig {
    param([string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) { throw "Config file not found: $Path" }
    try {
        $json = (Get-Content -LiteralPath $Path -Raw -Encoding UTF8) -replace "^\xEF\xBB\xBF", '' | ConvertFrom-Json
    } catch { throw "printer.json is not valid JSON: $($_.Exception.Message)" }

    $baseDir = Split-Path -Parent (Resolve-Path -LiteralPath $Path)

    $cfg = [ordered]@{
        PrinterIP            = [string]$json.PrinterIP
        PrinterName          = [string]$json.PrinterName
        DriverFolder         = if ($json.DriverFolder) { [string]$json.DriverFolder } else { 'Driver' }
        DriverPackage        = [string]$json.DriverPackage
        DriverName           = [string]$json.DriverName
        DriverNameMatch      = [string]$json.DriverNameMatch
        InfFile              = [string]$json.InfFile
        StrictLocal          = if ($null -ne $json.StrictLocal) { [bool]$json.StrictLocal } else { $true }
        PrinterClassInfOnly  = if ($null -ne $json.PrinterClassInfOnly) { [bool]$json.PrinterClassInfOnly } else { $true }
        ForceStage           = [bool]$json.ForceStage
        ReplaceForeignDriver = [bool]$json.ReplaceForeignDriver
        PortName             = [string]$json.PortName
        TcpPort              = if ($json.TcpPort) { [int]$json.TcpPort } else { 9100 }
        Protocol             = if ($json.Protocol) { ([string]$json.Protocol).ToUpper() } else { 'RAW' }
        LprQueueName         = if ($json.LprQueueName) { [string]$json.LprQueueName } else { 'lp' }
        SetDefault           = [bool]$json.SetDefault
        DisableSnmp          = [bool]$json.DisableSnmp
        FailIfUnreachable    = [bool]$json.FailIfUnreachable
        LogFolder            = [string]$json.LogFolder
    }

    $missing = @(@('PrinterIP', 'PrinterName') | Where-Object { -not $cfg[$_] })
    if ($missing.Count -gt 0) { throw "printer.json is missing required value(s): $($missing -join ', ')" }

    $ipRef = [ref]([System.Net.IPAddress]::Any)
    if (-not [System.Net.IPAddress]::TryParse($cfg.PrinterIP, $ipRef)) { throw "PrinterIP is not a valid IP: $($cfg.PrinterIP)" }
    if ($cfg.Protocol -notin 'RAW', 'LPR') { throw "Protocol must be RAW or LPR, got: $($cfg.Protocol)" }
    if ($cfg.TcpPort -lt 1 -or $cfg.TcpPort -gt 65535) { throw "TcpPort out of range: $($cfg.TcpPort)" }
    if ($cfg.PrinterName -match '[\\,!]') { throw 'PrinterName cannot contain \ , or ! characters.' }

    if ($cfg.DriverName -match '\.inf$') {
        $cfg.DriverNameWasFileName = $cfg.DriverName
        $cfg.DriverName = ''
    } else { $cfg.DriverNameWasFileName = '' }

    if (-not $cfg.PortName) {
        $cfg.PortName = if ($cfg.Protocol -eq 'RAW') { $cfg.PrinterIP } else { "LPR_$($cfg.PrinterIP)_$($cfg.LprQueueName)" }
    }
    $cfg.ProbePort = if ($cfg.Protocol -eq 'RAW') { $cfg.TcpPort } else { 515 }

    $cfg.DriverRoot = if ([System.IO.Path]::IsPathRooted($cfg.DriverFolder)) { $cfg.DriverFolder }
                      else { Join-Path $baseDir $cfg.DriverFolder }
    $cfg.InfFullPath = if ($cfg.InfFile) {
        if ([System.IO.Path]::IsPathRooted($cfg.InfFile)) { $cfg.InfFile } else { Join-Path $cfg.DriverRoot $cfg.InfFile }
    } else { '' }
    $cfg.ConfigDir = $baseDir

    return [pscustomobject]$cfg
}

# ======================= package discovery =======================
function Get-DriverPackageList {
    param($Cfg, [bool]$Quiet = $false)

    if (-not (Test-Path -LiteralPath $Cfg.DriverRoot)) {
        Write-Log "Driver root does not exist: $($Cfg.DriverRoot)" 'ERR'
        return @()
    }

    $candidates = @()
    foreach ($d in @(Get-ChildItem -LiteralPath $Cfg.DriverRoot -Directory -ErrorAction SilentlyContinue)) {
        $candidates += [pscustomobject]@{ Name = $d.Name; Root = $d.FullName; IsRoot = $false }
    }
    if (@(Get-ChildItem -LiteralPath $Cfg.DriverRoot -Filter *.inf -File -ErrorAction SilentlyContinue).Count -gt 0) {
        $candidates += [pscustomobject]@{ Name = '(root)'; Root = $Cfg.DriverRoot; IsRoot = $true }
    }
    $candidates = @($candidates)
    if ($candidates.Count -lt 1) {
        Write-Log "Nothing under $($Cfg.DriverRoot): no sub-folder and no INF at root level." 'ERR'
        return @()
    }

    $packages = @()
    foreach ($c in $candidates) {
        $infFiles = @(
            if ($c.IsRoot) { Get-ChildItem -LiteralPath $c.Root -Filter *.inf -File -ErrorAction SilentlyContinue }
            else { Get-ChildItem -LiteralPath $c.Root -Filter *.inf -Recurse -File -ErrorAction SilentlyContinue }
        )
        if ($infFiles.Count -lt 1) {
            if (-not $Quiet) { Write-Log ("  '{0}': no INF file, skipped." -f $c.Name) 'WARN' }
            continue
        }

        $parsed = @(); $failed = @()
        foreach ($f in $infFiles) {
            try {
                $meta = Get-InfMetadata -Path $f.FullName
                $parsed += $meta
                if (-not $Quiet) {
                    Write-Log ("  {0} / {1}: enc={2} sections={3} class='{4}' models={5} fallback={6}" -f `
                        $c.Name, $meta.FileName, $meta.Encoding, $meta.SectionCount, $meta.Class,
                        $meta.Models.Count, $meta.FallbackModels.Count)
                }
            } catch {
                $failed += [pscustomobject]@{ File = $f.Name; Reason = $_.Exception.Message }
                Write-Log ("  {0} / {1}: PARSE FAILED - {2}" -f $c.Name, $f.Name, $_.Exception.Message) 'WARN'
            }
        }
        $parsed = @($parsed); $failed = @($failed)

        $printerInfs = @($parsed | Where-Object { $_.IsPrinter -and $_.Models.Count -gt 0 })
        if ($printerInfs.Count -lt 1) {
            $printerInfs = @($parsed | Where-Object { $_.IsPrinter -and $_.FallbackModels.Count -gt 0 })
        }
        # wrap the whole if-expression: assigning its result would unroll a 1-element array
        $useInfs = @(
            if ($Cfg.PrinterClassInfOnly -and $printerInfs.Count -gt 0) { $printerInfs }
            elseif ($parsed.Count -gt 0) { $parsed }
        )

        $files = @(Get-ChildItem -LiteralPath $c.Root -Recurse -File -ErrorAction SilentlyContinue)
        $allModels = @()
        foreach ($i in $useInfs) {
            $allModels += @(if ($i.Models.Count -gt 0) { $i.Models } else { $i.FallbackModels })
        }
        $allModels = @($allModels | Select-Object -Unique)

        if (-not $Quiet) {
            Write-Log ("  {0}: {1} INF found, {2} usable, {3} model name(s)" -f `
                $c.Name, $infFiles.Count, $useInfs.Count, $allModels.Count) 'OK'
        }

        $packages += [pscustomobject]@{
            Name       = $c.Name
            Root       = $c.Root
            Infs       = @($useInfs)
            AllInfs    = @($parsed)
            FailedInfs = @($failed)
            InfFound   = $infFiles.Count
            Models     = @($allModels)
            Provider   = (@($useInfs | Where-Object Provider | Select-Object -First 1 -ExpandProperty Provider) -join '')
            DriverVer  = (@($useInfs | Where-Object DriverVer | Select-Object -First 1 -ExpandProperty DriverVer) -join '')
            FileCount  = $files.Count
            SizeMB     = [math]::Round((($files | Measure-Object Length -Sum).Sum / 1MB), 2)
        }
    }
    return ,@($packages | Sort-Object Name)
}

function Select-DriverPackage {
    param($Cfg, $Packages, [string]$Requested)

    $Packages = @($Packages)
    Write-Log ("Package selection: {0} candidate(s) [{1}]" -f $Packages.Count, (@($Packages | ForEach-Object { $_.Name }) -join ', '))
    if ($Packages.Count -lt 1) {
        throw "No usable driver package found under '$($Cfg.DriverRoot)'. Run with -Diagnose to see what the script sees."
    }

    if ($Cfg.InfFullPath -and (Test-Path -LiteralPath $Cfg.InfFullPath)) {
        $pinned = (Resolve-Path -LiteralPath $Cfg.InfFullPath).Path
        foreach ($p in $Packages) {
            $hitInf = @($p.AllInfs | Where-Object { $_.Path -ieq $pinned })
            if ($hitInf.Count -gt 0) {
                $only = $p.PSObject.Copy()
                $only.Infs = @($hitInf)
                Write-Log ("InfFile pinned: using {0} inside package '{1}'" -f (Split-Path -Leaf $pinned), $p.Name)
                return $only
            }
        }
        Write-Log ("InfFile '{0}' is not inside any discovered package; ignoring it." -f $Cfg.InfFile) 'WARN'
    }

    $pattern = if ($Requested) { $Requested } else { $Cfg.DriverPackage }
    if ($pattern) {
        $hits = @($Packages | Where-Object { $_.Name -like $pattern })
        if ($hits.Count -eq 1) { Write-Log ("DriverPackage '{0}' matched '{1}'." -f $pattern, $hits[0].Name) 'OK'; return $hits[0] }
        if ($hits.Count -gt 1) {
            Write-Log ("DriverPackage '{0}' matches {1}: {2}" -f $pattern, $hits.Count, (@($hits.Name) -join ', ')) 'ERR'
            throw 'DriverPackage pattern is ambiguous. Make it more specific.'
        }
        Write-Log ("DriverPackage '{0}' matched nothing." -f $pattern) 'WARN'
        if ($Packages.Count -eq 1) {
            Write-Log ("Falling back to the only package present: '{0}'" -f $Packages[0].Name) 'WARN'
            return $Packages[0]
        }
        throw 'DriverPackage not found under the Driver folder.'
    }

    if ($Packages.Count -eq 1) {
        Write-Log ("Only one package present, selecting '{0}'." -f $Packages[0].Name) 'OK'
        return $Packages[0]
    }

    Write-Log ("{0} packages present; set DriverPackage in the json to choose one:" -f $Packages.Count) 'ERR'
    foreach ($p in $Packages) {
        Write-Log ("  {0}   [{1} models, {2} files, {3} MB]" -f $p.Name, $p.Models.Count, $p.FileCount, $p.SizeMB) 'ERR'
    }
    throw 'Driver package selection is ambiguous.'
}

function Test-DriverPackage {
    param($Package)

    $ok = $true
    $infs = @($Package.Infs)
    Write-Log ("Package '{0}' at {1} ({2} file(s), {3} MB, {4} INF found, {5} usable, provider '{6}', {7})" -f `
        $Package.Name, $Package.Root, $Package.FileCount, $Package.SizeMB, $Package.InfFound,
        $infs.Count, $Package.Provider, $Package.DriverVer)

    foreach ($f in @($Package.FailedInfs)) { Write-Log ("  unparsed INF {0}: {1}" -f $f.File, $f.Reason) 'WARN' }
    if ($infs.Count -lt 1) { Write-Log '  no usable INF in this package.' 'ERR'; return $false }

    $files = @(Get-ChildItem -LiteralPath $Package.Root -Recurse -File -ErrorAction SilentlyContinue)
    foreach ($inf in $infs) {
        $modelList = @(if ($inf.Models.Count -gt 0) { $inf.Models } else { $inf.FallbackModels })
        Write-Log ("  INF {0}: enc={1} class='{2}' ver='{3}' models={4}" -f `
            $inf.FileName, $inf.Encoding, $inf.Class, $inf.DriverVer, $modelList.Count)

        if ($inf.CatalogFile) {
            $cat = @($files | Where-Object Name -ieq $inf.CatalogFile) | Select-Object -First 1
            if ($cat) {
                try {
                    $sig = Get-AuthenticodeSignature -LiteralPath $cat.FullName
                    if ($sig.Status -eq 'Valid') {
                        Write-Log ("    catalog {0} signed by {1}" -f $cat.Name, (@($sig.SignerCertificate.Subject -split ',')[0])) 'OK'
                    } else {
                        Write-Log ("    catalog {0} signature status: {1}" -f $cat.Name, $sig.Status) 'WARN'
                    }
                } catch { Write-Log ("    catalog {0}: signature check failed" -f $cat.Name) 'WARN' }
            } else {
                Write-Log ("    catalog {0} referenced but missing from the package" -f $inf.CatalogFile) 'ERR'
                $ok = $false
            }
        }

        $src = @($inf.SourceFiles)
        if ($src.Count -gt 0) {
            $present = @($files | ForEach-Object { $_.Name })
            $missing = @($src | Where-Object { $present -notcontains $_ })
            $cabs = @($files | Where-Object { $_.Extension -ieq '.cab' })
            if ($missing.Count -lt 1) {
                Write-Log ("    all {0} source file(s) present" -f $src.Count) 'OK'
            } elseif ($cabs.Count -gt 0) {
                Write-Log ("    {0}/{1} source file(s) inside {2} cabinet(s), not loose on disk" -f `
                    $missing.Count, $src.Count, $cabs.Count) 'INFO'
            } else {
                Write-Log ("    {0} source file(s) missing, no cabinet: {1}" -f `
                    $missing.Count, (@($missing | Select-Object -First 5) -join ', ')) 'ERR'
                $ok = $false
            }
        }
    }
    return $ok
}

# ======================= staging and registration =======================
function Get-StagedPackage {
    param([string[]]$OriginalNames)
    $pnputil = Get-PnpUtilPath
    $out = @(& $pnputil /enum-drivers 2>&1)
    $result = @(); $cur = $null
    foreach ($line in $out) {
        $t = "$line".Trim()
        if ($t -match '^Published Name\s*:\s*(oem\d+\.inf)') {
            if ($cur) { $result += $cur }
            $cur = [pscustomobject]@{ Published = $matches[1]; Original = ''; Provider = ''; Class = '' }
        } elseif ($cur -and $t -match '^Original Name\s*:\s*(.+)$') { $cur.Original = $matches[1].Trim() }
        elseif ($cur -and $t -match '^Provider Name\s*:\s*(.+)$')   { $cur.Provider = $matches[1].Trim() }
        elseif ($cur -and $t -match '^Class Name\s*:\s*(.+)$')      { $cur.Class = $matches[1].Trim() }
    }
    if ($cur) { $result += $cur }
    $result = @($result)
    if ($OriginalNames) { return ,@($result | Where-Object { $OriginalNames -contains $_.Original }) }
    return ,$result
}

function Invoke-DriverStaging {
    param($Package)

    $pnputil = Get-PnpUtilPath
    $names = @()
    foreach ($inf in @($Package.Infs)) {
        Write-Log ("Staging {0} from package '{1}' (local file only, no Windows Update)" -f $inf.FileName, $Package.Name)
        $out = @(& $pnputil '/add-driver' $inf.Path '/install' 2>&1)
        $rc = $LASTEXITCODE
        foreach ($line in $out) { $t = "$line".Trim(); if ($t) { Write-Log "  pnputil: $t" } }
        if ($rc -ne 0 -and $rc -ne 259 -and $rc -ne 3010) { throw "pnputil failed on $($inf.FileName), exit code $rc." }
        $names += $inf.FileName
    }

    $map = @(Get-StagedPackage -OriginalNames $names)
    foreach ($m in $map) {
        Write-Log ("DriverStore: {0} -> {1} (provider '{2}', class '{3}')" -f $m.Original, $m.Published, $m.Provider, $m.Class) 'OK'
    }
    if ($map.Count -lt 1) { throw 'Staging reported success but the package is not in the DriverStore.' }
    return ,$map
}

function Test-DriverFromPackage {
    <#
        Decide whether an already registered driver came from the package we staged.
        Get-PrinterDriver returns InfPath in one of two shapes:
          C:\Windows\INF\oem52.inf
          C:\Windows\System32\DriverStore\FileRepository\hpcu225u.inf_amd64_<hash>\hpcu225u.inf
        so accept the published oem name, the original INF file name, or the
        FileRepository folder built from the original INF name.
    #>
    param([string]$InfPath, [string[]]$PublishedNames, [string[]]$OriginalNames)

    if (-not $InfPath) { return $false }
    $leaf = Split-Path -Leaf $InfPath
    if ($PublishedNames -contains $leaf) { return $true }
    if ($OriginalNames -contains $leaf) { return $true }
    foreach ($orig in $OriginalNames) {
        if ($InfPath -imatch ('FileRepository\\' + [regex]::Escape($orig) + '_')) { return $true }
    }
    return $false
}

function Register-LocalPrinterDriver {
    param($Cfg, $Package, $StagedMap)

    $StagedMap = @($StagedMap)
    $models = New-Object System.Collections.ArrayList
    if ($Cfg.DriverName) { [void]$models.Add($Cfg.DriverName) }
    foreach ($inf in @($Package.Infs)) {
        $list = @(if ($inf.Models.Count -gt 0) { $inf.Models } else { $inf.FallbackModels })
        foreach ($m in $list) { if ($models -notcontains $m) { [void]$models.Add($m) } }
    }
    if ($Cfg.DriverNameMatch) {
        $preferred = @($models | Where-Object { $_ -like "*$($Cfg.DriverNameMatch)*" })
        if ($preferred.Count -gt 0) {
            $rest = @($models | Where-Object { $preferred -notcontains $_ })
            $models = New-Object System.Collections.ArrayList
            foreach ($m in @($preferred + $rest)) { [void]$models.Add($m) }
            Write-Log ("DriverNameMatch '{0}' prefers {1} of {2} candidate(s)." -f $Cfg.DriverNameMatch, $preferred.Count, ($preferred.Count + $rest.Count))
        } else {
            Write-Log "DriverNameMatch '$($Cfg.DriverNameMatch)' matched nothing; keeping all candidates." 'WARN'
        }
    }
    if ($models.Count -lt 1) { throw 'No printer model name could be read from the package INF.' }
    Write-Log ("Model candidates ({0}): {1}" -f $models.Count, (@($models | Select-Object -First 8) -join ' | '))

    $ourOem = @($StagedMap | ForEach-Object { $_.Published })
    $ourOriginal = @($StagedMap | ForEach-Object { $_.Original })
    $infPaths = @()
    foreach ($oem in $ourOem) {
        $p = Join-Path $env:WinDir "INF\$oem"
        if (Test-Path -LiteralPath $p) { $infPaths += $p }
    }
    $infPaths = @($infPaths)
    Write-Log ("Accepting drivers from: {0} / {1}" -f (@($ourOem) -join ', '), (@($ourOriginal) -join ', '))

    if (-not $Cfg.ForceStage) {
        foreach ($name in $models) {
            $existing = Get-PrinterDriver -Name $name -ErrorAction SilentlyContinue
            if (-not $existing) { continue }
            $existingInf = ''
            try { $existingInf = [string]$existing.InfPath } catch { }

            if (Test-DriverFromPackage -InfPath $existingInf -PublishedNames $ourOem -OriginalNames $ourOriginal) {
                Write-Log ("Driver '{0}' already registered from this package." -f $name) 'OK'
                Write-Log ("  InfPath: {0}" -f $existingInf)
                return [pscustomobject]@{ Name = $name; InfPath = $existingInf; Verified = $true }
            }

            Write-Log ("Driver '{0}' exists but its INF path does not belong to package '{1}': {2}" -f $name, $Package.Name, $existingInf) 'WARN'
            if ($Cfg.ReplaceForeignDriver) {
                $inUse = @(Get-Printer | Where-Object DriverName -eq $name)
                if ($inUse.Count -gt 0) { Write-Log ("  still used by {0}; not replaced." -f (@($inUse.Name) -join ', ')) 'WARN' }
                else {
                    try { Remove-PrinterDriver -Name $name; Write-Log '  foreign driver unregistered.' 'OK' }
                    catch { Write-Log "  Remove-PrinterDriver failed: $($_.Exception.Message)" 'WARN' }
                }
            }
        }
    } else {
        Write-Log 'ForceStage is on: skipping the reuse check and registering again.' 'WARN'
    }

    $errors = @()
    foreach ($name in $models) {
        foreach ($infPath in $infPaths) {
            try {
                Add-PrinterDriver -Name $name -InfPath $infPath -ErrorAction Stop
                Write-Log ("Registered '{0}' from {1}" -f $name, (Split-Path -Leaf $infPath)) 'OK'
                $drv = Get-PrinterDriver -Name $name
                $verified = Test-DriverFromPackage -InfPath ([string]$drv.InfPath) -PublishedNames $ourOem -OriginalNames $ourOriginal
                return [pscustomobject]@{ Name = $name; InfPath = [string]$drv.InfPath; Verified = $verified }
            } catch { $errors += "$name via $(Split-Path -Leaf $infPath) -> $($_.Exception.Message)" }
        }
    }

    if (-not $Cfg.StrictLocal) {
        foreach ($name in $models) {
            try {
                Add-PrinterDriver -Name $name -ErrorAction Stop
                Write-Log "Registered '$name' without an explicit INF path (StrictLocal off)." 'WARN'
                $drv = Get-PrinterDriver -Name $name
                return [pscustomobject]@{ Name = $name; InfPath = [string]$drv.InfPath; Verified = $false }
            } catch { $errors += "$name (no InfPath) -> $($_.Exception.Message)" }
        }
    }

    foreach ($e in @($errors | Select-Object -First 8)) { Write-Log "attempt: $e" 'WARN' }
    throw "Could not register any model from package '$($Package.Name)'."
}

# ======================= port helpers =======================
function Get-PortInfo {
    param([string]$Name)
    $key = Join-Path $PortsKey $Name
    if (-not (Test-Path -LiteralPath $key)) { return $null }
    Get-ItemProperty -LiteralPath $key
}
function Get-PortAddress {
    param($Info)
    @($Info.IPAddress, $Info.HostName) | Where-Object { $_ } | Select-Object -First 1
}
function Test-TcpPortOpen {
    param([string]$IP, [int]$Port, [int]$TimeoutMs = 2500)
    $c = New-Object System.Net.Sockets.TcpClient
    try {
        $iar = $c.BeginConnect($IP, $Port, $null, $null)
        if (-not $iar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) { return $false }
        $c.EndConnect($iar); return $true
    } catch { return $false } finally { $c.Close() }
}

# ======================= start =======================
Write-Host "Install-CampusPrinter build $ScriptBuild" -ForegroundColor Cyan

try { $cfg = Import-PrinterConfig -Path $ConfigPath }
catch { Write-Host "[ERR ] $($_.Exception.Message)" -ForegroundColor Red; exit 7 }

$logDir = $ScriptDir
if ($LogFolder) {
    $logDir = if ([System.IO.Path]::IsPathRooted($LogFolder)) { $LogFolder } else { Join-Path $ScriptDir $LogFolder }
} elseif ($cfg.LogFolder) {
    $logDir = if ([System.IO.Path]::IsPathRooted($cfg.LogFolder)) { $cfg.LogFolder } else { Join-Path $cfg.ConfigDir $cfg.LogFolder }
}

if ($Diagnose) {
    Write-Host ''
    Write-Host "Config file : $ConfigPath"
    Write-Host "Driver root : $($cfg.DriverRoot)"
    Write-Host "Root exists : $(Test-Path -LiteralPath $cfg.DriverRoot)"
    Write-Host ''
    if (Test-Path -LiteralPath $cfg.DriverRoot) {
        Write-Host 'Sub-folders directly under the driver root:'
        Get-ChildItem -LiteralPath $cfg.DriverRoot -Directory | Select-Object Name, LastWriteTime | Format-Table -AutoSize
        Write-Host 'INF files found anywhere under the driver root:'
        Get-ChildItem -LiteralPath $cfg.DriverRoot -Filter *.inf -Recurse -File |
            Select-Object @{n='RelativePath';e={$_.FullName.Substring($cfg.DriverRoot.Length).TrimStart('\')}}, Length |
            Format-Table -AutoSize
    }
    Write-Host 'Per-INF parse result:'
    $pkgs = @(Get-DriverPackageList -Cfg $cfg)
    Write-Host ''
    Write-Host ("Discovered packages: {0}" -f $pkgs.Count)
    foreach ($p in $pkgs) {
        Write-Host ("  Name      : {0}" -f $p.Name)
        Write-Host ("  Provider  : {0}" -f $p.Provider)
        Write-Host ("  DriverVer : {0}" -f $p.DriverVer)
        Write-Host ("  INF       : {0} found, {1} usable" -f $p.InfFound, @($p.Infs).Count)
        Write-Host ("  Files     : {0} files, {1} MB" -f $p.FileCount, $p.SizeMB)
        Write-Host ("  Models    : {0}" -f @($p.Models).Count)
        foreach ($m in @($p.Models)) { Write-Host "     $m" }
        Write-Host ''
    }
    try {
        $sel = Select-DriverPackage -Cfg $cfg -Packages $pkgs -Requested $DriverPackage
        Write-Host ("Selection result: {0}" -f $sel.Name) -ForegroundColor Green
    } catch { Write-Host "[ERR ] $($_.Exception.Message)" -ForegroundColor Red }
    Write-Host ''
    Write-Host 'Printer drivers currently registered with the spooler:'
    Get-PrinterDriver | Select-Object Name, PrinterEnvironment, InfPath | Format-Table -AutoSize
    exit 0
}

if ($ListPackages) {
    $pkgs = @(Get-DriverPackageList -Cfg $cfg -Quiet $true)
    Write-Host "Driver root: $($cfg.DriverRoot)"
    Write-Host ("Packages: {0}" -f $pkgs.Count)
    if ($pkgs.Count -lt 1) { exit 8 }
    foreach ($p in $pkgs) {
        Write-Host ("{0,-40} {1,-6} {2,-28} INF {3}/{4}  models {5}  {6} files  {7} MB" -f `
            $p.Name, $p.Provider, $p.DriverVer, @($p.Infs).Count, $p.InfFound, @($p.Models).Count, $p.FileCount, $p.SizeMB)
    }
    exit 0
}

if ($ShowConfig) {
    Write-Host "Config file: $ConfigPath"
    Write-Host "Log folder : $logDir"
    $cfg | Format-List
    $pkgs = @(Get-DriverPackageList -Cfg $cfg -Quiet $true)
    Write-Host ("Packages under {0}: {1}" -f $cfg.DriverRoot, $pkgs.Count)
    try {
        $sel = Select-DriverPackage -Cfg $cfg -Packages $pkgs -Requested $DriverPackage
        Write-Host ("Selected package: {0} ({1} usable INF, {2} model name(s))" -f $sel.Name, @($sel.Infs).Count, @($sel.Models).Count) -ForegroundColor Green
        foreach ($m in @($sel.Models)) { Write-Host "  $m" }
    } catch { Write-Host "[ERR ] $($_.Exception.Message)" -ForegroundColor Red }
    exit 0
}

if ($ListLocalDrivers) {
    $pkgs = @(Get-DriverPackageList -Cfg $cfg -Quiet $true)
    if ($pkgs.Count -lt 1) { Write-Host '[ERR ] No driver package found. Run with -Diagnose.' -ForegroundColor Red; exit 8 }
    foreach ($p in $pkgs) {
        Write-Host ''
        Write-Host ("PACKAGE: {0}  [{1}, {2}]" -f $p.Name, $p.Provider, $p.DriverVer) -ForegroundColor Cyan
        foreach ($inf in @($p.Infs)) {
            $list = @(if ($inf.Models.Count -gt 0) { $inf.Models } else { $inf.FallbackModels })
            Write-Host ("  INF {0} (class {1}, enc {2}, {3} model(s))" -f $inf.FileName, $inf.Class, $inf.Encoding, $list.Count)
            $list | Sort-Object | ForEach-Object { Write-Host "    $_" }
        }
    }
    exit 0
}

if ($CheckDriverPackage) {
    $pkgs = @(Get-DriverPackageList -Cfg $cfg)
    try { $sel = Select-DriverPackage -Cfg $cfg -Packages $pkgs -Requested $DriverPackage }
    catch { Write-Log $_.Exception.Message 'ERR'; exit 9 }
    if (Test-DriverPackage -Package $sel) {
        Write-Log ("Package '{0}' is complete and usable for offline install." -f $sel.Name) 'OK'
        exit 0
    }
    Write-Log ("Package '{0}' is incomplete." -f $sel.Name) 'ERR'
    exit 8
}

if ($Detect) {
    $pr = Get-Printer -Name $cfg.PrinterName -ErrorAction SilentlyContinue
    if (-not $pr) { exit 1 }
    $info = Get-PortInfo -Name $pr.PortName
    if ((Get-PortAddress $info) -eq $cfg.PrinterIP) {
        Write-Output ("INSTALLED {0} -> {1}:{2}" -f $cfg.PrinterName, $cfg.PrinterIP, $info.PortNumber)
        exit 0
    }
    exit 1
}

if (-not (Test-IsAdmin)) {
    if ($NoElevate) { Write-Log 'Administrator rights required but -NoElevate was specified.' 'ERR'; exit 2 }
    Write-Log 'Not elevated. Relaunching as administrator (UAC prompt follows).' 'WARN'
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$($MyInvocation.MyCommand.Definition)`"",
                 '-ConfigPath', "`"$ConfigPath`"", '-NoElevate')
    if ($LogFolder)         { $argList += @('-LogFolder', "`"$LogFolder`"") }
    if ($DriverPackage)     { $argList += @('-DriverPackage', "`"$DriverPackage`"") }
    if ($InstallDriverOnly) { $argList += '-InstallDriverOnly' }
    if ($Uninstall)         { $argList += '-Uninstall' }
    $proc = Start-Process -FilePath 'powershell.exe' -ArgumentList $argList -Verb RunAs -Wait -PassThru
    exit $proc.ExitCode
}

$logNote = ''
if (-not (Test-FolderWritable -Path $logDir)) {
    $logNote = "Log folder '$logDir' is not writable; falling back to `$env:TEMP."
    $logDir = $env:TEMP
}
$suffix = if ($InstallDriverOnly) { 'driver' } else { $cfg.PrinterName -replace '[^\w.-]', '_' }
$logFile = Join-Path $logDir ('{0}_{1}.log' -f $suffix, (Get-Date -Format 'yyyyMMdd-HHmmss'))
try { Start-Transcript -Path $logFile -Force | Out-Null } catch { }
if ($logNote) { Write-Log $logNote 'WARN' }
Write-Log "Build $ScriptBuild. Log file: $logFile"

$exitCode = 0
try {
    Import-Module PrintManagement -ErrorAction Stop
    Write-Log ("Host={0} User={1} Config={2}" -f $env:COMPUTERNAME, $env:USERNAME, $ConfigPath)
    if ($cfg.DriverNameWasFileName) {
        Write-Log ("DriverName '{0}' is a file name; using automatic INF resolution." -f $cfg.DriverNameWasFileName) 'WARN'
    }

    if ($Uninstall) {
        if (Get-Printer -Name $cfg.PrinterName -ErrorAction SilentlyContinue) {
            Remove-Printer -Name $cfg.PrinterName
            Write-Log "Removed queue: $($cfg.PrinterName)" 'OK'
        } else { Write-Log "Queue not present: $($cfg.PrinterName)" 'WARN' }
        $used = @(Get-Printer | Where-Object PortName -eq $cfg.PortName)
        if ($used.Count -gt 0) {
            Write-Log "Port $($cfg.PortName) still used by $(@($used.Name) -join ', '); left in place." 'WARN'
        } elseif (Get-PrinterPort -Name $cfg.PortName -ErrorAction SilentlyContinue) {
            try { Remove-PrinterPort -Name $cfg.PortName; Write-Log "Removed port: $($cfg.PortName)" 'OK' }
            catch {
                Restart-Service Spooler -Force; Start-Sleep 3
                Remove-PrinterPort -Name $cfg.PortName
                Write-Log "Removed port after spooler restart: $($cfg.PortName)" 'OK'
            }
        }
        return
    }

    Write-Log '--- Phase 1: install the print driver from the local package ---'
    Write-Log ("Policy: StrictLocal={0} PrinterClassInfOnly={1} ForceStage={2} ReplaceForeignDriver={3}" -f `
        $cfg.StrictLocal, $cfg.PrinterClassInfOnly, $cfg.ForceStage, $cfg.ReplaceForeignDriver)
    Write-Log ("Driver root: {0}" -f $cfg.DriverRoot)

    $packages = @(Get-DriverPackageList -Cfg $cfg)
    Write-Log ("Discovered {0} package(s): {1}" -f $packages.Count, (@($packages | ForEach-Object { $_.Name }) -join ', '))
    try { $pkg = Select-DriverPackage -Cfg $cfg -Packages $packages -Requested $DriverPackage }
    catch {
        Write-Log $_.Exception.Message 'ERR'
        Write-Log 'Tip: run the launcher with /diagnose to dump folders, INF files and parse results.' 'ERR'
        $exitCode = 9; return
    }
    Write-Log ("Selected package '{0}' ({1} usable INF of {2} found)" -f $pkg.Name, @($pkg.Infs).Count, $pkg.InfFound) 'OK'

    if (-not (Test-DriverPackage -Package $pkg)) {
        Write-Log 'Preflight failed: the selected package is incomplete.' 'ERR'
        $exitCode = 8; return
    }

    try { $stagedMap = @(Invoke-DriverStaging -Package $pkg) }
    catch { Write-Log "Driver staging failed: $($_.Exception.Message)" 'ERR'; $exitCode = 4; return }

    try { $drv = Register-LocalPrinterDriver -Cfg $cfg -Package $pkg -StagedMap $stagedMap }
    catch {
        Write-Log $_.Exception.Message 'ERR'
        if ($cfg.StrictLocal) { Write-Log 'StrictLocal is on: refusing any driver outside the local package.' 'ERR' }
        $exitCode = 4; return
    }

    $resolvedDriver = $drv.Name
    Write-Log ("DRIVER READY package='{0}' name='{1}' fromLocalPackage={2}" -f $pkg.Name, $drv.Name, $drv.Verified) 'OK'
    Write-Log ("  driver InfPath: {0}" -f $drv.InfPath)
    if ($cfg.StrictLocal -and -not $drv.Verified) {
        Write-Log 'StrictLocal is on but the driver could not be traced to the local package.' 'ERR'
        $exitCode = 4; return
    }

    if ($InstallDriverOnly) {
        Write-Log 'InstallDriverOnly mode: no port or queue was touched.' 'OK'
        return
    }

    Write-Log '--- Phase 2: bind the printer IP ---'
    Write-Log ("Target queue='{0}' ip={1} port='{2}' {3}/{4}" -f `
        $cfg.PrinterName, $cfg.PrinterIP, $cfg.PortName, $cfg.Protocol, $cfg.TcpPort)

    if (Test-TcpPortOpen -IP $cfg.PrinterIP -Port $cfg.ProbePort) {
        Write-Log ("{0}:{1} reachable." -f $cfg.PrinterIP, $cfg.ProbePort) 'OK'
    } else {
        Write-Log ("{0}:{1} NOT reachable." -f $cfg.PrinterIP, $cfg.ProbePort) 'WARN'
        if ($cfg.FailIfUnreachable) { $exitCode = 3; return }
    }

    if (Get-PrinterPort -Name $cfg.PortName -ErrorAction SilentlyContinue) {
        $info = Get-PortInfo -Name $cfg.PortName
        if ($info) {
            $cur = Get-PortAddress $info
            if ($cur -ne $cfg.PrinterIP -or [int]$info.PortNumber -ne $cfg.TcpPort) {
                Write-Log ("Port '{0}' points to {1}:{2}; correcting to {3}:{4}." -f `
                    $cfg.PortName, $cur, $info.PortNumber, $cfg.PrinterIP, $cfg.TcpPort) 'WARN'
                $key = Join-Path $PortsKey $cfg.PortName
                Set-ItemProperty -LiteralPath $key -Name 'HostName'   -Value $cfg.PrinterIP -Type String
                Set-ItemProperty -LiteralPath $key -Name 'IPAddress'  -Value $cfg.PrinterIP -Type String
                Set-ItemProperty -LiteralPath $key -Name 'PortNumber' -Value $cfg.TcpPort   -Type DWord
                Restart-Service Spooler -Force; Start-Sleep 3
                Write-Log 'Port corrected, spooler restarted.' 'OK'
            } else { Write-Log ("Port '{0}' already correct." -f $cfg.PortName) 'OK' }
        } else { Write-Log ("Port '{0}' is not a Standard TCP/IP port; reusing as is." -f $cfg.PortName) 'WARN' }
    } else {
        try {
            if ($cfg.Protocol -eq 'RAW') {
                Add-PrinterPort -Name $cfg.PortName -PrinterHostAddress $cfg.PrinterIP -PortNumber $cfg.TcpPort
            } else {
                Add-PrinterPort -Name $cfg.PortName -LprHostAddress $cfg.PrinterIP -LprQueueName $cfg.LprQueueName -LprByteCounting
            }
            Write-Log ("Created port '{0}' -> {1}:{2}" -f $cfg.PortName, $cfg.PrinterIP, $cfg.TcpPort) 'OK'
        } catch { Write-Log "Port creation failed: $($_.Exception.Message)" 'ERR'; $exitCode = 5; return }
    }

    if ($cfg.DisableSnmp) {
        $key = Join-Path $PortsKey $cfg.PortName
        if (Test-Path -LiteralPath $key) {
            Set-ItemProperty -LiteralPath $key -Name 'SNMP' -Value 0 -Type DWord
            Write-Log 'SNMP status polling disabled on this port.' 'OK'
        }
    }

    try {
        $printer = Get-Printer -Name $cfg.PrinterName -ErrorAction SilentlyContinue
        if ($printer) {
            if ($printer.PortName -ne $cfg.PortName) {
                $old = $printer.PortName
                Set-Printer -Name $cfg.PrinterName -PortName $cfg.PortName
                Write-Log ("Rebound queue '{0}': {1} -> {2}" -f $cfg.PrinterName, $old, $cfg.PortName) 'OK'
            } else { Write-Log ("Queue '{0}' already bound to '{1}'." -f $cfg.PrinterName, $cfg.PortName) 'OK' }
            if ($printer.DriverName -ne $resolvedDriver) {
                Set-Printer -Name $cfg.PrinterName -DriverName $resolvedDriver
                Write-Log ("Driver switched: {0} -> {1}" -f $printer.DriverName, $resolvedDriver) 'OK'
            }
        } else {
            Add-Printer -Name $cfg.PrinterName -DriverName $resolvedDriver -PortName $cfg.PortName
            Write-Log ("Created queue '{0}' on '{1}' with '{2}'" -f $cfg.PrinterName, $cfg.PortName, $resolvedDriver) 'OK'
        }
    } catch { Write-Log "Queue operation failed: $($_.Exception.Message)" 'ERR'; $exitCode = 6; return }

    if ($cfg.SetDefault) {
        try {
            (New-Object -ComObject WScript.Network).SetDefaultPrinter($cfg.PrinterName)
            Write-Log "Default printer set for $env:USERNAME" 'OK'
        } catch { Write-Log "Could not set default printer: $($_.Exception.Message)" 'WARN' }
    }

    $final = Get-Printer -Name $cfg.PrinterName
    $fp = Get-PortInfo -Name $final.PortName
    Write-Log ("RESULT queue='{0}' driver='{1}' package='{2}' port='{3}' address={4}:{5} status={6}" -f `
        $final.Name, $final.DriverName, $pkg.Name, $final.PortName, (Get-PortAddress $fp), $fp.PortNumber, $final.PrinterStatus) 'OK'
}
catch {
    Write-Log "Unhandled error: $($_.Exception.Message)" 'ERR'
    Write-Log $_.ScriptStackTrace 'ERR'
    if ($exitCode -eq 0) { $exitCode = 1 }
}
finally {
    Write-Log "Exit code $exitCode. Build $ScriptBuild. Log file: $logFile"
    try { Stop-Transcript | Out-Null } catch { }
    exit $exitCode
}
