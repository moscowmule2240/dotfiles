#!/usr/bin/env pwsh
# mise の Python 3.10 以上を探すヘルパー (Windows)。
# files/powershell/update-tools.ps1 と files/powershell/update-permissions.ps1 から dot-source して使う。
#
# 探索順の理由:
# 1. %LOCALAPPDATA%\mise\installs\python\latest\python.exe を最優先する。
#    作業ディレクトリーの mise.toml / .tool-versions に左右されず、PATH の shim による自動導入も踏まないため。
# 2. 次に $HOME 基準の `mise which python` を見る (MISE_DATA_DIR を既定から変えている環境向け)。
# 3. 最後に PATH の python3 / python を探す。WindowsApps 配下の Store スタブは実行すると Microsoft Store が開くため除外する。
#
# 版の確認は try/catch で囲み ($ErrorActionPreference = "Stop" でも起動不能な候補で止めない)、
# 終了コードだけでなく標準出力の "ok" も照らす (非 PE ファイルを関連付けで開いて $? = $true になる誤判定を防ぐ)。
function Test-MisePythonCandidate {
    param([string]$Candidate)
    if (-not $Candidate -or -not (Test-Path -LiteralPath $Candidate -PathType Leaf)) { return $false }
    try {
        $global:LASTEXITCODE = 0
        $probe = (& $Candidate -I -B -S -c "import sys; print('ok') if sys.version_info >= (3, 10) else sys.exit(1)" 2>$null | Out-String).Trim()
        return ($? -and $LASTEXITCODE -eq 0 -and $probe -ceq "ok")
    } catch {
        return $false
    }
}

function Find-MisePython {
    $miseRoot = if ($env:MISE_DATA_DIR) { $env:MISE_DATA_DIR } elseif ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA "mise" } else { $null }
    if ($miseRoot) {
        $misePython = Join-Path $miseRoot "installs" "python" "latest" "python.exe"
        if (Test-MisePythonCandidate $misePython) { return $misePython }
    }
    if (Get-Command mise -ErrorAction SilentlyContinue) {
        try {
            Push-Location -LiteralPath $HOME
            try {
                $fromMise = (& mise which python 2>$null | Select-Object -First 1)
            } finally {
                Pop-Location
            }
            if (Test-MisePythonCandidate $fromMise) { return $fromMise }
        } catch {
            # mise が起動できない場合は次の候補へ進む
        }
    }
    foreach ($name in @("python3", "python")) {
        $cmds = Get-Command $name -All -CommandType Application -ErrorAction SilentlyContinue |
            Where-Object { $_.Source -notmatch '[\\/]WindowsApps[\\/]' }
        foreach ($cmd in $cmds) {
            if (Test-MisePythonCandidate $cmd.Source) { return $cmd.Source }
        }
    }
    return $null
}
