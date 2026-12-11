function Get-UCodeStartCandidates {
    $managed = @(Get-ChildItem -LiteralPath $runtimeRoot -Directory -Filter 'env-*' -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | ForEach-Object { Join-Path $_.FullName 'Scripts\python.exe' })
    $standalone = @(Get-ChildItem -LiteralPath $runtimeRoot -Directory -Filter 'python-*' -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | ForEach-Object { Join-Path $_.FullName 'python\python.exe' })
    $installed = @(Get-ChildItem -LiteralPath (Join-Path $env:LOCALAPPDATA 'Programs\Python') -Directory -ErrorAction SilentlyContinue |
        Sort-Object Name -Descending | ForEach-Object { Join-Path $_.FullName 'python.exe' })
    $onPath = @(Get-Command python.exe -All -ErrorAction SilentlyContinue |
        Where-Object Source -NotLike '*\WindowsApps\python.exe' | Select-Object -ExpandProperty Source)
    $managed += @(Join-Path $projectRoot '.venv\Scripts\python.exe')
    $codex = if (Get-Command Get-AppxPackage -ErrorAction SilentlyContinue) {
        Get-AppxPackage '*CodexPrimaryRuntime*' -ErrorAction SilentlyContinue | ForEach-Object {
            Join-Path $_.InstallLocation 'dependencies\python\python.exe'
        }
    }
    $codex = @($codex) + @(Join-Path $env:USERPROFILE '.cache\codex-runtimes\codex-primary-runtime\dependencies\python\python.exe')

    $paths = @($env:UCODE_PYTHON) + $managed + $standalone + $onPath + $installed + $codex
    $paths | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Leaf) } | Select-Object -Unique
}

function Invoke-UCodeStartProbe($PythonPath) {
    $process = New-Object System.Diagnostics.Process
    try {
        $process.StartInfo.FileName = $PythonPath
        $probe = Join-Path $PSScriptRoot 'startup_probe.py'
        $process.StartInfo.Arguments = '-B "' + $probe + '" ' + $Action
        $process.StartInfo.UseShellExecute = $false
        $process.StartInfo.CreateNoWindow = $true
        $process.StartInfo.RedirectStandardOutput = $true
        $process.StartInfo.RedirectStandardError = $true
        if (-not $process.Start()) { return }
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $drain = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(15000)) { $process.Kill(); $process.WaitForExit(); return }
        $null = $drain.GetAwaiter().GetResult()
        if ($process.ExitCode -ne 0) { return }
        $result = $stdout.GetAwaiter().GetResult() | ConvertFrom-Json
        $result | Add-Member -NotePropertyName python -NotePropertyValue $PythonPath
        $result | Add-Member -NotePropertyName missingComponents -NotePropertyValue @($result.missing.PSObject.Properties | ForEach-Object Name)
        $result
    } catch { return }
    finally { $process.Dispose() }
}

function Find-UCodeStartEnvironment {
    $script:pythonForSetup = $null
    $script:bestProbe = $null
    $paths = @(Get-UCodeStartCandidates)
    $initial = [Environment]::GetEnvironmentVariable('PYTHONPATH')
    foreach ($candidate in $paths) {
        $probe = Invoke-UCodeStartProbe $candidate
        if (-not $probe) { continue }
        if (-not $script:bestProbe -or
            ($probe.usable_python -and $probe.missingComponents.Count -lt $script:bestProbe.missingComponents.Count)) {
            $script:bestProbe = $probe
        }
        if ($probe.usable_python -and $probe.platform -eq 'win-amd64' -and -not $probe.free_threaded -and
            $probe.tag -in @('cp311', 'cp312', 'cp313', 'cp314') -and -not $script:pythonForSetup) {
            $script:pythonForSetup = $probe
        }
        if (-not $probe.missingComponents.Count) { return $probe }
    }

    # A moved venv may have an unusable launcher while its ABI-compatible libraries are intact.
    $localPackages = Join-Path $projectRoot '.venv\Lib\site-packages'
    if (-not (Test-Path -LiteralPath $localPackages -PathType Container)) { return }
    $originalTcl = $env:TCL_LIBRARY
    $originalTk = $env:TK_LIBRARY
    $env:PYTHONPATH = (@($localPackages, $initial) | Where-Object { $_ }) -join ';'
    $recovered = $false
    try {
        foreach ($candidate in ($paths | Where-Object { $_ -like '*CodexPrimaryRuntime*' -or $_ -like '*codex-runtimes*' })) {
            $probe = Invoke-UCodeStartProbe $candidate
            if ($probe -and 'Tcl/Tk' -in $probe.missingComponents) {
                foreach ($base in $paths) {
                    $tclRoot = Join-Path (Split-Path -Parent $base) 'tcl'
                    $tcl = Join-Path $tclRoot 'tcl8.6'
                    $tk = Join-Path $tclRoot 'tk8.6'
                    if (-not (Test-Path -LiteralPath (Join-Path $tcl 'init.tcl'))) { continue }
                    $env:TCL_LIBRARY = $tcl
                    $env:TK_LIBRARY = $tk
                    $probe = Invoke-UCodeStartProbe $candidate
                    if ($probe -and 'Tcl/Tk' -notin $probe.missingComponents) { break }
                }
            }
            if ($probe -and -not $probe.missingComponents.Count) {
                $recovered = $true
                return $probe
            }
        }
    } finally {
        if (-not $recovered) {
            $env:PYTHONPATH = $initial
            $env:TCL_LIBRARY = $originalTcl
            $env:TK_LIBRARY = $originalTk
        }
    }
}

function Set-UCodeLocalWebView {
    if ($env:WEBVIEW2_BROWSER_EXECUTABLE_FOLDER) { return }
    $runtime = Get-ChildItem -LiteralPath $runtimeRoot -Directory -Filter 'webview2-*' -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | ForEach-Object {
            Get-ChildItem -LiteralPath $_.FullName -Filter 'msedgewebview2.exe' -File -Recurse
        } | Select-Object -First 1
    if ($runtime) { $env:WEBVIEW2_BROWSER_EXECUTABLE_FOLDER = $runtime.DirectoryName }
}

function Test-UCodeSystemWebView {
    $roots = @([Environment]::GetFolderPath('ProgramFilesX86'), [Environment]::GetFolderPath('LocalApplicationData'))
    foreach ($root in ($roots | Where-Object { $_ })) {
        $installed = Join-Path $root 'Microsoft\EdgeWebView\Application'
        foreach ($folder in (Get-ChildItem -LiteralPath $installed -Directory -ErrorAction SilentlyContinue)) {
            $binary = Join-Path $folder.FullName 'msedgewebview2.exe'
            $version = $null
            if ([version]::TryParse($folder.Name, [ref]$version) -and $version -ge [version]'86.0.622.0' -and
                (Test-Path -LiteralPath $binary -PathType Leaf)) { return $true }
        }
    }
    if ($env:WEBVIEW2_BROWSER_EXECUTABLE_FOLDER) {
        return Test-Path -LiteralPath (Join-Path $env:WEBVIEW2_BROWSER_EXECUTABLE_FOLDER 'msedgewebview2.exe') -PathType Leaf
    }
    return $false
}
