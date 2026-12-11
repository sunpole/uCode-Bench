function Assert-UCodeInstallLocation {
    # Verify actual write access under the current account; no elevation is requested.
    $location = $runtimeRoot
    while (-not (Test-Path -LiteralPath $location -PathType Container)) {
        $location = Split-Path -Parent $location
    }
    $test = Join-Path $location ('.permission-' + [guid]::NewGuid().ToString('N'))
    $stream = [IO.File]::Open($test, 'CreateNew', 'ReadWrite', 'None')
    try { $stream.WriteByte(0) }
    finally {
        $stream.Dispose()
        [IO.File]::Delete($test)
    }
}

function Get-UCodeInstallPlan($Environment) {
    $id = [guid]::NewGuid().ToString('N').Substring(0, 10)
    $plan = @{
        base = $script:pythonForSetup
        python = $null
        webview = $null
        packages = @()
        staging = Join-Path $runtimeRoot "download-$id"
        envPath = Join-Path $runtimeRoot "env-$id"
    }
    $needPackages = (-not $Environment) -or @($Environment.missingComponents | Where-Object { $_ -ne 'WebView2' }).Count
    if ($needPackages) {
        $tag = 'cp313'
        if ($plan.base) { $tag = $plan.base.tag }
        if (-not $plan.base) {
            $null = Get-Command tar.exe -ErrorAction Stop
            $plan.python = @{
                name = 'Python 3.13.18 (x64)'; filename = 'python.tar.gz'; bytes = [long]48669030
                sha256 = '574ba73ee3938dca850fa6962721f4a4fb93b40c837c7fae8ea09e6a35598ee3'
                url = 'https://github.com/astral-sh/python-build-standalone/releases/download/20261210/cpython-3.13.18%2B20261210-x86_64-pc-windows-msvc-install_only.tar.gz'
                target = Join-Path $runtimeRoot "python-$id"
            }
        }
        $pins = [ordered]@{
            'reportlab' = '4.4.9'; 'pypdf' = '6.21.2'; 'Pillow' = '12.3.0'
            'charset-normalizer' = '3.5.2'
        }
        if ($Action -eq 'gui') { $pins['typing-extensions'] = '4.16.0' }
        if ($Action -eq 'gui') {
            # proxy_tools publishes an sdist only. Its build tools are also part of the consent plan.
            $pins['setuptools'] = '80.9.0'
            $pins['wheel'] = '0.45.1'
            $pins['pywebview'] = '6.2.1'
            $pins['pythonnet'] = '3.2.1'
            $pins['clr-loader'] = '0.3.1'
            $pins['cffi'] = '2.1.1'
            $pins['pycparser'] = '3.12'
            $pins['bottle'] = '0.13.4'
            $pins['proxy-tools'] = '0.1.0'
        }
        foreach ($name in $pins.Keys) {
            $version = $pins[$name]
            $data = Invoke-RestMethod -Uri "https://pypi.org/pypi/$name/$version/json" -TimeoutSec 15
            $file = $data.urls | Where-Object filename -Like "*-$tag-$tag-win_amd64.whl" | Select-Object -First 1
            if (-not $file) {
                $file = $data.urls | Where-Object {
                    $_.filename -match '-([^-]+)-none-any\.whl$' -and
                        (('py3' -in ($Matches[1] -split '\.')) -or ($tag -in ($Matches[1] -split '\.')))
                } | Select-Object -First 1
            }
            if (-not $file -and $name -eq 'proxy-tools') {
                $file = $data.urls | Where-Object packagetype -EQ 'sdist' | Select-Object -First 1
            }
            if (-not $file -or $file.size -le 0 -or ([uri]$file.url).Host -ne 'files.pythonhosted.org' -or
                $file.digests.sha256 -notmatch '^[0-9a-f]{64}$') {
                throw "Не удалось получить точный размер и SHA-256 для $name $version ($tag)."
            }
            $plan.packages += @{
                name = "$name $version"; filename = $file.filename; bytes = [long]$file.size
                sha256 = $file.digests.sha256; url = $file.url; target = $plan.envPath
            }
        }
    }
    if ($Action -eq 'gui' -and (-not (Test-UCodeSystemWebView) -or
        ($Environment -and 'WebView2' -in $Environment.missingComponents))) {
        $null = Get-Command expand.exe -ErrorAction Stop
        $builds = Invoke-RestMethod -Uri 'https://developer.microsoft.com/microsoft-edge/api/webview2' -TimeoutSec 15
        $build = $builds | Sort-Object { [version]$_.version } -Descending | Select-Object -First 1
        $asset = $build.builds | Where-Object architecture -EQ 'x64' | Select-Object -First 1
        if (-not $asset -or $asset.url -notmatch '^https://[a-z.]+\.delivery\.mp\.microsoft\.com/') {
            throw 'В официальном каталоге Microsoft отсутствует WebView2 x64.'
        }
        $headers = (Invoke-WebRequest -UseBasicParsing -Method Head -Uri $asset.url -TimeoutSec 15).Headers
        $size = [long]$headers['Content-Length']
        if ($size -le 0) { throw 'Microsoft не сообщил размер архива WebView2.' }
        $plan.webview = @{
            name = "Microsoft WebView2 $($build.version) (x64)"; filename = 'webview2.cab'; bytes = $size
            sha256 = ''; url = $asset.url; target = Join-Path $runtimeRoot "webview2-$id"
        }
    }
    $plan
}

function Save-UCodeInstallAsset($Asset, $Staging) {
    $ProgressPreference = 'SilentlyContinue'
    $path = Join-Path $Staging $Asset.filename
    Write-Host "Загрузка $($Asset.name)"
    $curl = Join-Path ([Environment]::GetFolderPath('System')) 'curl.exe'
    if (Test-Path -LiteralPath $curl -PathType Leaf) {
        & $curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 300 --output $path $Asset.url
        if ($LASTEXITCODE -ne 0) { throw "Не удалось загрузить $($Asset.name)." }
    } else {
        Invoke-WebRequest -UseBasicParsing -Uri $Asset.url -OutFile $path -TimeoutSec 300
    }
    if ((Get-Item -LiteralPath $path).Length -ne $Asset.bytes -or
        ($Asset.sha256 -and (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ne $Asset.sha256)) {
        throw "Размер или контрольная сумма $($Asset.name) изменились. Запустите проверку повторно."
    }
    $path
}

function Install-UCodeStartEnvironment($Plan) {
    $null = New-Item -ItemType Directory -Path $runtimeRoot -Force
    $lock = [IO.File]::Open((Join-Path $runtimeRoot 'setup.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
    $temp, $tmp, $pythonPath = $env:TEMP, $env:TMP, $env:PYTHONPATH
    try {
        $null = New-Item -ItemType Directory -Path $Plan.staging
        $tmpDir = Join-Path $projectRoot 'tmp'
        $null = New-Item -ItemType Directory -Path $tmpDir -Force
        $env:TEMP = $env:TMP = $tmpDir
        $env:PYTHONPATH = $null
        $python = if ($Plan.base) { $Plan.base.python }
        if ($Plan.python) {
            $archive = Save-UCodeInstallAsset $Plan.python $Plan.staging
            $null = New-Item -ItemType Directory -Path $Plan.python.target
            & tar.exe -xf $archive -C $Plan.python.target
            if ($LASTEXITCODE -ne 0) { throw 'Не удалось распаковать Python.' }
            $python = Join-Path $Plan.python.target 'python\python.exe'
            $probe = Invoke-UCodeStartProbe $python
            if (-not $probe -or -not $probe.usable_python) { throw 'Распакованный Python не прошёл проверку.' }
        }
        if ($Plan.packages.Count) {
            & $python -m venv $Plan.envPath
            if ($LASTEXITCODE -ne 0) { throw 'Не удалось создать проектное окружение Python.' }
            $venv = Join-Path $Plan.envPath 'Scripts\python.exe'
            $wheels = @()
            $sources = @()
            foreach ($package in $Plan.packages) {
                $file = Save-UCodeInstallAsset $package $Plan.staging
                if ($file.EndsWith('.whl')) { $wheels += $file } else { $sources += $file }
            }
            $pipOptions = @('--isolated', '--disable-pip-version-check', '--no-input', '--no-cache-dir',
                'install', '--no-index', '--no-deps', '--no-build-isolation')
            & $venv -m pip @pipOptions @wheels
            if ($LASTEXITCODE -ne 0) { throw 'Не удалось установить библиотеки uCode.' }
            if ($sources.Count) {
                & $venv -m pip @pipOptions @sources
                if ($LASTEXITCODE -ne 0) { throw 'Не удалось установить зависимости интерфейса.' }
            }
            & $venv -m pip --isolated --disable-pip-version-check check
            if ($LASTEXITCODE -ne 0) { throw 'Установленные пакеты несовместимы.' }
        }
        if ($Plan.webview) {
            $archive = Save-UCodeInstallAsset $Plan.webview $Plan.staging
            $null = New-Item -ItemType Directory -Path $Plan.webview.target
            & expand.exe $archive '-F:*' $Plan.webview.target
            if ($LASTEXITCODE -ne 0) { throw 'Не удалось распаковать WebView2.' }
            $binary = Get-ChildItem -LiteralPath $Plan.webview.target -Filter 'msedgewebview2.exe' -File -Recurse | Select-Object -First 1
            if (-not $binary) { throw 'В архиве отсутствует исполняемый файл WebView2.' }
            $signature = Get-AuthenticodeSignature -LiteralPath $binary.FullName
            if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch '(^|, )CN=Microsoft Corporation(,|$)') {
                throw 'Подпись Microsoft у WebView2 не подтверждена.'
            }
            & icacls.exe $binary.DirectoryName /grant '*S-1-15-2-1:(OI)(CI)(RX)' '*S-1-15-2-2:(OI)(CI)(RX)' | Out-Host
            if ($LASTEXITCODE -ne 0) { throw 'Не удалось задать права для WebView2.' }
            $null = New-Item -ItemType File -Path (Join-Path $Plan.webview.target '.ready')
            $env:WEBVIEW2_BROWSER_EXECUTABLE_FOLDER = $binary.DirectoryName
        }
    } finally {
        $env:TEMP, $env:TMP, $env:PYTHONPATH = $temp, $tmp, $pythonPath
        $lock.Dispose()
    }
}
