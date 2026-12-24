& {
    $ErrorActionPreference = 'Stop'
    $version = '@BAZIG_VERSION@'
    $commit = '@BAZIG_COMMIT@'
    if ($env:OS -ne 'Windows_NT') { throw 'Use the Windows installer on Windows.' }
    if ((zig version) -ne '0.17.1' -or $LASTEXITCODE) { throw 'Install Zig 0.17.1 first.' }
    $root = Join-Path $env:LOCALAPPDATA 'Bazig'
    $target = Join-Path $root $version
    $bin = Join-Path $target 'zig-out\bin'
    if ($bin.Contains(';')) { throw 'The installation path cannot contain semicolons.' }

    if (Test-Path -LiteralPath $target) {
        if (!(Test-Path -LiteralPath "$target\.git" -PathType Container) -or
            (git -C $target rev-parse HEAD) -ne $commit -or $LASTEXITCODE) {
            throw "Refusing to replace $target."
        }
        if ((& "$bin\bazig.exe" --version) -ne "Bazig $version" -or $LASTEXITCODE) {
            throw "Check the existing installation in $target."
        }
    } else {
        $stage = Join-Path $root ([guid]::NewGuid().ToString())
        $package = Join-Path $stage 'framework'
        New-Item -ItemType Directory -Path $stage | Out-Null
        try {
            git init --quiet $package
            if ($LASTEXITCODE) { throw 'Could not initialize the Bazig checkout.' }
            Push-Location -LiteralPath $package
            try {
                git fetch --depth=1 'https://github.com/bazig-framework/bazig.git' $commit
                if ($LASTEXITCODE) { throw 'Could not fetch Bazig. Check your network connection and try again.' }
                git checkout --quiet --detach FETCH_HEAD
                if ($LASTEXITCODE -or (git rev-parse HEAD) -ne $commit -or $LASTEXITCODE) {
                    throw 'Unexpected Bazig commit.'
                }
                zig build install-cli
                if ($LASTEXITCODE) { throw 'Could not build Bazig.' }
                if ((& '.\zig-out\bin\bazig.exe' --version) -ne "Bazig $version" -or $LASTEXITCODE) {
                    throw 'Unexpected Bazig version.'
                }
            } finally { Pop-Location }
            [IO.Directory]::Move($package, $target)
        } finally { Remove-Item -LiteralPath $stage -Recurse -Force }
    }

    $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
    if (($userPath -split ';') -notcontains $bin) {
        $newPath = if ($userPath) { "$bin;$userPath" } else { $bin }
        [Environment]::SetEnvironmentVariable('Path', $newPath, 'User')
    }
    if (($env:Path -split ';') -notcontains $bin) { $env:Path = "$bin;$env:Path" }
    Write-Host "Installed Bazig $version in $target"
}
