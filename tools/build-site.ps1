#requires -Version 5.1

[CmdletBinding()]
param(
[string]$Proj = ''
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

if (-not $Proj) {
    if (-not $PSScriptRoot) { throw 'PSScriptRoot is empty: run the script with -File, or pass -Proj' }
    $Proj = Split-Path -Parent $PSScriptRoot
}

if (-not (Test-Path -LiteralPath $Proj -PathType Container)) { 
    throw "Repo folder not found: $Proj" 
}

$projRoot = (Resolve-Path -LiteralPath $Proj).ProviderPath
$projFull = [System.IO.Path]::GetFullPath($projRoot).TrimEnd('\') + '\'

if ($projFull -eq [System.IO.Path]::GetPathRoot($projFull)) { 
    throw 'Repo folder must not be a drive root' 
}

if ($projFull.Contains('~') -or $projFull.Contains(',')) {
    throw 'Repo path must not contain "~" (8.3 short name) or "," (breaks --mount)'
}

foreach ($req in @('.order', 'mkdocs.yml', '.github\workflows\pages.yml')) {
    if (-not (Test-Path -LiteralPath (Join-Path $projFull $req) -PathType Leaf)) {
        throw "Not the repo root: '$req' not found"
    }
}

$buildLeaf = 'csharp-style-site-build'
$localApp = [System.Environment]::GetEnvironmentVariable('LOCALAPPDATA')

if ($localApp) { 
    $baseDir = Join-Path $localApp 'Temp' 
}
else { 
    $baseDir = [System.IO.Path]::GetTempPath() 
}

$outFull = [System.IO.Path]::GetFullPath((Join-Path $baseDir $buildLeaf)).TrimEnd('\') + '\'
if ($outFull.Contains('~') -or $outFull.Contains(',')) {
    throw 'Build path must not contain "~" (8.3 short name) or "," (breaks --mount)'
}

if ((Split-Path -Leaf $outFull.TrimEnd('\')) -cne $buildLeaf) {
     throw 'Build folder leaf is not the expected constant'
     }

if ($outFull -eq [System.IO.Path]::GetPathRoot($outFull)) { 
    throw 'Build folder must not be a drive root' 
}

$protected = @($projFull)
foreach ($v in @('HOME', 'USERPROFILE', 'TEMP', 'LOCALAPPDATA')) {
    $val = [System.Environment]::GetEnvironmentVariable($v)
    if ($val) { 
        $protected += ([System.IO.Path]::GetFullPath($val).TrimEnd('\') + '\') 
    }
}

foreach ($p in $protected) {
    if ($p.StartsWith($outFull, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Build folder equals or contains a protected folder: $p"
    }
}

if ($outFull.StartsWith($projFull, [System.StringComparison]::OrdinalIgnoreCase)) {
    throw "Build folder is inside the repo: $outFull"
}

$Stage = Join-Path $outFull 'stage'
$Site = Join-Path $Stage 'site'
$Log = Join-Path $outFull 'build.log'
$Marker = Join-Path $outFull '.build-site'
$markerText = 'build-site output; safe to delete'


$dockerCmd = Get-Command docker -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $dockerCmd) { 
    throw 'docker not found on PATH'
}
$docker = $dockerCmd.Source

$wf = Join-Path $projFull '.github\workflows\pages.yml'
$imgLines = @(Select-String -LiteralPath $wf -Pattern '^\s*MKDOCS_IMAGE\s*:')

if ($imgLines.Count -eq 0) {
     throw 'MKDOCS_IMAGE not found in .github\workflows\pages.yml' 
    }
if ($imgLines.Count -ne 1) { 
    throw "Expected exactly one MKDOCS_IMAGE line in pages.yml, found $($imgLines.Count)" 
}

$imgHit = @(Select-String -LiteralPath $wf -Pattern '^\s*MKDOCS_IMAGE\s*:\s*"?([^"\s]+)"?\s*$')
if ($imgHit.Count -ne 1) { 
    throw 'MKDOCS_IMAGE line in pages.yml has an unexpected form' 
}

$Image = $imgHit[0].Matches[0].Groups[1].Value
if ($Image -cnotmatch '^squidfunk/mkdocs-material:[0-9A-Za-z][0-9A-Za-z._-]{0,127}@sha256:[0-9a-f]{64}$') {
    throw 'MKDOCS_IMAGE must be squidfunk/mkdocs-material:<tag>@sha256:<64 hex digits>'
}

$names = @(Get-Content -LiteralPath (Join-Path $projFull '.order') -Encoding UTF8 |
ForEach-Object { $_.TrimEnd("`r") } |
Where-Object { $_ -ne '' })
if ($names.Count -eq 0) { 
    throw '.order lists no pages' 
}

$actual = @(Get-ChildItem -LiteralPath $projFull -File | ForEach-Object { $_.Name })
foreach ($n in $names) {
    if ($n -notmatch '^[A-Za-z0-9._-]+$' -or $n.StartsWith('.') -or $n.Contains('..')) {
        throw "Unexpected page name in .order: '$n'"
    }
    if ($actual -cnotcontains "$n.md") { 
        throw "No file '$n.md' with exactly this case in the repo root (.order entry '$n')" 
    }
}
if (@($names | ForEach-Object { $_.ToLowerInvariant() } | Select-Object -Unique).Count -ne $names.Count) {
        throw 'Duplicate page name in .order (names are compared ignoring case)'
    }

    $assetNames = @('logo.svg', 'favicon.svg')
    $assetMaxBytes = 8192
    $assetsDir = Join-Path $projFull 'assets'
    $assetsItem = @(Get-ChildItem -LiteralPath $projFull -Directory -Force | Where-Object { $_.Name -ceq 'assets' })
   
    if ($assetsItem.Count -ne 1) { 
        throw 'No folder named exactly assets (lower case) in the repo root' 
    }

    if (($assetsItem[0].Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { 
        throw 'assets is a junction or symlink' 
    }

    foreach ($a in @(Get-ChildItem -LiteralPath $assetsDir -Force)) {
        if ($a.PSIsContainer) { 
            throw "Unexpected folder in assets: '$($a.Name)'" 
        }

        if (($a.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { 
            throw "Junction or symlink in assets: '$($a.Name)'" 
        }

        if ($assetNames -cnotcontains $a.Name) { 
            throw "Unexpected entry in assets (names are case-exact): '$($a.Name)'" 
        }

        if ($a.Length -gt $assetMaxBytes) { 
            throw "assets\$($a.Name) is larger than $assetMaxBytes bytes" 
        }
    }

    foreach ($an in $assetNames) {
        if (-not (Test-Path -LiteralPath (Join-Path $assetsDir $an) -PathType Leaf)) { 
            throw "Missing assets\$an" 
        }
    }

    $nav = @(Select-String -LiteralPath (Join-Path $projFull 'mkdocs.yml') -Pattern '^\s+-\s+(\S+)\.md\s*$' |
    ForEach-Object { $_.Matches[0].Groups[1].Value })
    if (($names -join '|') -cne ($nav -join '|')) {
        throw ".order ($($names.Count) names) and mkdocs.yml nav ($($nav.Count) entries) differ in names or sequence"
    }

    if (Test-Path -LiteralPath $outFull) {
        $root = Get-Item -LiteralPath $outFull.TrimEnd('\') -Force
        if (-not $root.PSIsContainer) { 
            throw "Build path exists but is not a folder: $outFull" 
        }

        $reparseFlag = [System.IO.FileAttributes]::ReparsePoint
        if (($root.Attributes -band $reparseFlag) -ne 0) {
            throw "Junction or symlink found in the build folder; not deleting: $($root.FullName)"
        }

        $existing = @(Get-ChildItem -LiteralPath $outFull -Force)
        if ($existing.Count -ne 0 -and -not (Test-Path -LiteralPath $Marker -PathType Leaf)) {
            throw "Build folder is not empty and has no build-site marker; not deleting: $outFull"
        }
        
        $stack = New-Object System.Collections.Generic.Stack[string]
        $stack.Push($outFull.TrimEnd('\'))
        while ($stack.Count -gt 0) {
            $dir = $stack.Pop()
            foreach ($item in @(Get-ChildItem -LiteralPath $dir -Force)) {
                if (($item.Attributes -band $reparseFlag) -ne 0) {
                    throw "Junction or symlink found in the build folder; not deleting: $($item.FullName)"
                }

                if ($item.PSIsContainer) { 
                    $stack.Push($item.FullName) 
                }
            }
        }
        try {
            Remove-Item -LiteralPath $outFull -Recurse -Force
        }
        catch {
            $left = Get-Item -LiteralPath $outFull.TrimEnd('\') -Force -ErrorAction SilentlyContinue
            if ($left -and $left.PSIsContainer -and ($left.Attributes -band $reparseFlag) -eq 0 -and
            -not (Test-Path -LiteralPath $Marker -PathType Leaf)) {
                Set-Content -LiteralPath $Marker -Value $markerText -Encoding Ascii -ErrorAction SilentlyContinue
            }
            throw "Could not clear the build folder: something in it is in use (a terminal, preview server or editor open there?). Close it and rerun. $outFull ($($_.Exception.Message))"
        }
    }
    
    New-Item -ItemType Directory -Path $outFull -Force | Out-Null
    Set-Content -LiteralPath $Marker -Value $markerText -Encoding Ascii
    New-Item -ItemType Directory -Path $Site -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $Stage 'build-docs') | Out-Null
    Copy-Item -LiteralPath (Join-Path $projFull 'mkdocs.yml') -Destination $Stage

    foreach ($n in $names) {
        Copy-Item -LiteralPath (Join-Path $projFull "$n.md") -Destination (Join-Path $Stage 'build-docs')
    }

    $assetStage = Join-Path (Join-Path $Stage 'build-docs') 'assets'
    New-Item -ItemType Directory -Path $assetStage | Out-Null

    foreach ($an in $assetNames) {
        Copy-Item -LiteralPath (Join-Path $assetsDir $an) -Destination $assetStage
    }

    $staged = @(Get-ChildItem -LiteralPath (Join-Path $Stage 'build-docs') -File)
    if ($staged.Count -ne $names.Count) { 
        throw "Staged $($staged.Count) files, expected $($names.Count)" 
    }

    $assetStaged = @(Get-ChildItem -LiteralPath $assetStage -Force)
    if ($assetStaged.Count -ne $assetNames.Count) { 
        throw "Staged $($assetStaged.Count) asset files, expected $($assetNames.Count)" 
    }

    foreach ($sa in $assetStaged) { 
        if ($sa.PSIsContainer -or (($sa.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) -or ($sa.Length -gt $assetMaxBytes)) { 
            throw "Staged asset is not a plain file of at most $assetMaxBytes bytes: '$($sa.Name)'" 
        } 
    }

    $dockerArgs = @(
    'run', '--rm', '--pull', 'never',
    '--network', 'none',
    '--read-only', '--tmpfs', '/tmp',
    '--cap-drop', 'ALL',
    '--security-opt', 'no-new-privileges',
    '--user', '1000:1000',
    '--mount', "type=bind,source=$Stage,target=/docs,readonly",
    '--mount', "type=bind,source=$Site,target=/docs/site",
    $Image, 'build', '-f', 'mkdocs.yml', '--strict'
    )

    $prevEap = $ErrorActionPreference
    $prevEnc = [Console]::OutputEncoding
    $ErrorActionPreference = 'Continue'
    try { 
        [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding $false 
    }
    catch { 
        Write-Host "console encoding not set: $_" 
    }
    & $docker @dockerArgs 2>&1 | ForEach-Object {
            if ($_ -is [System.Management.Automation.ErrorRecord]) {
                if ($null -ne $_.TargetObject) { "$($_.TargetObject)" } else { "$_" }
            }
            else { "$_" }
        } | Out-File -LiteralPath $Log -Encoding utf8
        $code = $LASTEXITCODE
        
        try { 
            [Console]::OutputEncoding = $prevEnc 
        }
        catch { 
            Write-Host "console encoding not restored: $_" 
        }

        $ErrorActionPreference = $prevEap

        $warn = @(Select-String -LiteralPath $Log -Pattern '(WARNING|ERROR)\s+-')
        Write-Host "docker exit code: $code; WARNING/ERROR lines: $($warn.Count); log: $Log"

        if ($code -ne 0 -or $warn.Count -ne 0) {
            Write-Host '--- last 15 log lines ---'
            Get-Content -LiteralPath $Log -Tail 15 | Write-Host
        }

        if ($code -ne 0) { 
            exit $code 
        }

        if ($warn.Count -ne 0) { 
            exit 1 
        }

        if (-not (Test-Path -LiteralPath (Join-Path $Site 'index.html'))) { 
            Write-Host 'index.html missing'; exit 1 
        }
       
        Write-Host "site: $Site"
        
        exit 0
