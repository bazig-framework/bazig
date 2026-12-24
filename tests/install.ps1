# Redirect the persistent PATH to a disposable process variable.
$ErrorActionPreference = 'Stop'
$source = Get-Content -Raw -LiteralPath "$PSScriptRoot\..\install.ps1"
if ($env:OS -ne 'Windows_NT') { throw 'Run this test on Windows.' }

$oldLocal = $env:LOCALAPPDATA
$oldPath = $env:Path
$source = $source.Replace("('Path', 'User')", "('BazigTestPath', 'Process')").Replace("('Path', `$newPath, 'User')", "('BazigTestPath', `$newPath, 'Process')")
if ($source.Contains("'User'")) { throw 'Unexpected user environment access.' }
$oldUser = $env:BazigTestPath
$temp = Join-Path $env:TEMP "bazig test $([guid]::NewGuid())"
New-Item -ItemType Directory -Path $temp | Out-Null
try {
    $env:LOCALAPPDATA = $temp
    $env:BazigTestPath = 'C:\Old Path;C:\Tools'
    $repo = (Resolve-Path -LiteralPath "$PSScriptRoot\..").Path
    $commit = git -C $repo rev-parse HEAD
    if ($LASTEXITCODE) { throw 'Cannot resolve framework HEAD' }
    $version = [regex]::Match((Get-Content -Raw "$PSScriptRoot\..\build.zig.zon"), '\.version = "([^"]+)"').Groups[1].Value
    $installer = $source.Replace('@BAZIG_VERSION@', $version).Replace('https://github.com/bazig-framework/bazig.git', $repo.Replace("'", "''"))
    $bin = "$temp\Bazig\$version\zig-out\bin"
    try {
        & ([scriptblock]::Create($installer.Replace('@BAZIG_COMMIT@', ('0' * 40))))
        throw 'Accepted a nonexistent commit'
    } catch {
        if ($_.Exception.Message -notlike '*fetch Bazig*') { throw }
    }
    if ((Test-Path -LiteralPath "$temp\Bazig\$version") -or $env:Path -ne $oldPath) {
        throw 'Failed installation left changes behind'
    }
    foreach ($attempt in 1, 2) {
        & ([scriptblock]::Create($installer.Replace('@BAZIG_COMMIT@', $commit)))
        if ((git -C "$temp\Bazig\$version" rev-parse HEAD) -ne $commit) { throw 'Wrong checkout' }
        if ($env:Path -ne "$bin;$oldPath") { throw 'Unexpected session PATH' }
        if ($env:BazigTestPath -ne "$bin;C:\Old Path;C:\Tools") { throw 'Unexpected user PATH' }
        if ((bazig --version) -ne "Bazig $version") { throw 'Wrong Bazig version' }
    }
} finally {
    $env:BazigTestPath = $oldUser
    $env:Path = $oldPath
    $env:LOCALAPPDATA = $oldLocal
    Remove-Item -LiteralPath $temp -Recurse -Force
}
