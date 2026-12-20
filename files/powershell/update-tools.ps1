#!/usr/bin/env pwsh

# よく使うソフトウェアをまとめて最新化する (Windows 版。Mac 版は files/.zfunc/update-tools.zsh)。
# files/powershell/profile.ps1 (setup.ps1 が $PROFILE から dot-source させる) が update-tools の alias を張り、このスクリプトを直接呼ぶ。
#
# 対象は Mac 版の並びにそろえる (Mac 版を変えたらこちらも見直す)。Windows に相当するものが無い
# iterm2・htop・zsh・zsh-completions・zsh-git-prompt と、config.toml で Windows を外している mise の
# mitmproxy は持たない。claude (デスクトップ版)・onedrive は choco/packages.txt に無いので持たない。

# choco upgrade は管理者権限が要る。setup.ps1 と同じく、管理者でなければ管理者の pwsh で起動し直す
# (更新は新しいウィンドウで進むので、-NoExit で結果を読めるように残す)
if ($IsWindows) {
    $isAdmin = ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $isAdmin) {
        Write-Host "Restarting with administrator privileges..."
        Start-Process pwsh -Verb RunAs -ArgumentList "-NoExit", "-File", "`"$PSCommandPath`""
        return
    }

    # 別の管理者アカウントへ昇格しているときは何もせずに止める。そのまま続けると、後段の Antigravity の setup が
    # その管理者の $HOME に、ふだんのユーザーの書き換えられるファイルへのリンクを張るため (詳細は logon-user.ps1)。
    . (Join-Path $PSScriptRoot "logon-user.ps1")
    try {
        Assert-ElevatedAsLogonUser -RepoRoot (Split-Path (Split-Path $PSScriptRoot))
    } catch {
        Write-Error $_.Exception.Message
        exit 1
    }
}

# choco upgrade は既定だと未導入のパッケージを新しく入れる。--skip-if-not-installed で飛ばし、
# そのマシンで入れていない・手で消したアプリが、更新のたびに入ってくるのを防ぐ。
# --fail-on-not-installed (Mac の brew upgrade が未導入の cask で失敗するのに近い) にしないのは、
# 意図して入れていないマシンで毎回失敗が出て、本当の失敗が埋もれるため。
$chocoPackages = @(
    # Mac 版の cask に当たるもの
    "antigravity-cli"
    "antigravity-ide"
    "bitwarden"
    "claude-code"
    "comet"
    "docker-desktop"
    "googlechrome"
    "mysql.workbench"
    "pycharm"
    "t3-code"
    "typeless"
    "vscode"
    # Mac 版の formula に当たるもの (下の mise upgrade より先に mise 自体を上げる)
    "mise"
    "opencode"
)
$exitCode = 0

$global:LASTEXITCODE = 0
choco upgrade @chocoPackages -y --skip-if-not-installed
if ($LASTEXITCODE -ne 3010 -and (-not $? -or $LASTEXITCODE -ne 0)) {
    Write-Warning "update-tools: choco upgrade failed (exit code $LASTEXITCODE)"
    $exitCode = 1
}

# mise 管理の常用ツール (Mac 版と同じ。--yes で確認プロンプトを自動承諾する)
$global:LASTEXITCODE = 0
mise upgrade --yes bitwarden gh muse
if (-not $? -or $LASTEXITCODE -ne 0) {
    Write-Warning "update-tools: mise upgrade failed (exit code $LASTEXITCODE)"
    $exitCode = 1
}

# Antigravity の setup を流し直す (共有の設定とプラグインをそろえ直す)。何度流しても同じ結果になる作りで、実体は
# private な dotmine 側にあり、dotmine が無いマシンでは飛ばす。dotmine があるのに setup.py が無い (submodule が古い) ときは警告する。
# Mac 版はこの後で ~/.gemini/config の symlink を確かめているが、dotmine の antigravity/setup.py は違う先を指すリンクを
# 張り直し、張れなかったもの・実ファイルで残したものを自分で stderr に出して非 0 で終えるので、ここでは終了コードを受ける。
$dotmineDir = Join-Path (Split-Path (Split-Path $PSScriptRoot)) "dotmine"
if (Test-Path -LiteralPath (Join-Path $dotmineDir ".git")) {
    $agySetup = Join-Path $dotmineDir "antigravity" "setup.py"
    if (-not (Test-Path -LiteralPath $agySetup -PathType Leaf)) {
        Write-Warning "update-tools: $agySetup not found (dotmine submodule may be outdated); skipped the Antigravity setup"
        $exitCode = 1
    } else {
        . (Join-Path $PSScriptRoot "find-python.ps1")
        $python = Find-MisePython
        if (-not $python) {
            Write-Warning "update-tools: Python 3.10+ not found; skipped dotmine/antigravity/setup.py"
            $exitCode = 1
        } else {
            $global:LASTEXITCODE = 0
            & $python -I -B -S $agySetup
            if (-not $? -or $LASTEXITCODE -ne 0) {
                Write-Warning "update-tools: dotmine/antigravity/setup.py reported problems (exit code $LASTEXITCODE; see stderr above)"
                $exitCode = 1
            }
        }
    }
}

if ($exitCode -ne 0) {
    [Console]::Error.WriteLine("update-tools: finished with errors (exit $exitCode); check the messages above")
    exit $exitCode
}
