param(
    [Parameter(Position=0)][ValidatePattern('^[a-z][a-z-]*$')][string]$Action = 'gui',
    [switch]$CheckOnly,
    [Parameter(ValueFromRemainingArguments=$true)][string[]]$ExtraArgs
)
$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
$runtimeRoot = Join-Path $projectRoot 'tools\launch-runtime'
Set-Location -LiteralPath $projectRoot
$env:PYTHONUTF8 = '1'
. (Join-Path $PSScriptRoot 'startup_environment.ps1')
. (Join-Path $PSScriptRoot 'startup_install.ps1')
if ($Action -eq 'batch') { $Action = 'gui' }
$interactiveAction = $Action -in @('gui', 'gui-browser', 'gui-legacy')

try {
    $installError = $null
    if ($interactiveAction -and -not $CheckOnly) {
        try { Assert-UCodeInstallLocation }
        catch { $installError = $_.Exception.Message }
    }
    if ($Action -eq 'gui') { Set-UCodeLocalWebView }
    $environment = Find-UCodeStartEnvironment
    if (-not $environment) {
        if ($script:bestProbe) {
            foreach ($item in $script:bestProbe.missing.PSObject.Properties) {
                Write-Host "$($item.Name) — $($item.Value)"
            }
        } else {
            Write-Host 'Рабочий Python не найден.'
        }
        if ($CheckOnly -or -not $interactiveAction) { exit 2 }
        if ($env:PROCESSOR_ARCHITECTURE -ne 'AMD64') {
            throw 'Автоматическая подготовка поддерживается на Windows x64.'
        }

        if ($installError) { throw "Нет доступа для установки в $runtimeRoot. $installError" }
        $plan = Get-UCodeInstallPlan $script:bestProbe
        $downloads = @(@($plan.python) + @($plan.webview) + $plan.packages | Where-Object { $_ })
        if (-not $downloads.Count) { throw 'Для этой среды не удалось составить план установки.' }
        $bytes = [long](($downloads | ForEach-Object { $_.bytes } | Measure-Object -Sum).Sum)
        $drive = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($runtimeRoot))
        if ($drive.AvailableFreeSpace -le $bytes) { throw "Недостаточно места в $runtimeRoot." }

        Write-Host 'Для запуска нужны следующие компоненты. Указан точный размер загрузки каждого файла.'
        foreach ($asset in $downloads) {
            Write-Host ("  {0} → {1} ({2:N0} байт)" -f $asset.name, $asset.target, $asset.bytes)
        }
        Write-Host ("Загрузки → {0} ({1:N0} байт суммарно). Для распаковки потребуется дополнительное место." -f $plan.staging, $bytes)
        if (([string](Read-Host 'Введите ДА для загрузки и установки. Любой другой ответ отменит установку')).Trim() -notin @('ДА', 'YES')) {
            Write-Host 'Установка отменена.'
            exit 3
        }

        Install-UCodeStartEnvironment $plan
        $environment = Find-UCodeStartEnvironment
        if (-not $environment) { throw 'После установки среда всё ещё не прошла проверку.' }
    }

    if ($CheckOnly) {
        Write-Host $environment.python
        foreach ($item in $environment.versions.PSObject.Properties) { Write-Host "$($item.Name) $($item.Value)" }
        exit 0
    }

    $popplerDir = Join-Path $env:USERPROFILE '.cache\codex-runtimes\codex-primary-runtime\dependencies\native\poppler\Library\bin'
    if (Test-Path -LiteralPath $popplerDir -PathType Container) { $env:PATH = $popplerDir + ';' + $env:PATH }
    $pythonPath = $environment.python
    if ($interactiveAction) {
        $pythonWindowed = Join-Path (Split-Path -Parent $pythonPath) 'pythonw.exe'
        if (Test-Path -LiteralPath $pythonWindowed -PathType Leaf) {
            Start-Process -FilePath $pythonWindowed -ArgumentList '-B','-m','ucode',$Action -WorkingDirectory $projectRoot -WindowStyle Normal
            exit 0
        }
    }
    & $pythonPath -B -m ucode $Action @ExtraArgs
    exit $LASTEXITCODE
} catch {
    Write-Host "$($_.Exception.Message)" -ForegroundColor Red
    exit 2
}
