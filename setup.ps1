#!/usr/bin/env pwsh

# 本体は pwsh (PowerShell 7) 前提で書いている (dotmine/setup.ps1 の 3 引数以上の Join-Path 等は
# Windows PowerShell 5.1 では動かない)。素の Windows には pwsh が無いため、5.1 で起動されたら
# choco で powershell-core を入れてから pwsh で起動し直す。choco install は管理者権限が要るので、
# 昇格は 5.1 のうちに済ませる。choco 自体は README の手順で先に入れておく。
if ($PSVersionTable.PSEdition -ne "Core") {
    $scriptPath = $MyInvocation.MyCommand.Path
    $isAdmin = ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $isAdmin) {
        Write-Host "Restarting with administrator privileges..."
        Start-Process powershell -Verb RunAs -ArgumentList "-NoExit", "-File", "`"$scriptPath`""
        exit
    }

    if (-not (Get-Command pwsh -ErrorAction SilentlyContinue)) {
        if (-not (Get-Command choco -ErrorAction SilentlyContinue)) {
            Write-Error "choco not found. Install Chocolatey first (see README), then run setup.ps1 again."
            exit 1
        }
        Write-Host "choco install powershell-core -y"
        choco install powershell-core -y
        # 3010 はインストール成功・再起動推奨。pwsh 自体はこのまま起動できる
        if ($LASTEXITCODE -ne 0 -and $LASTEXITCODE -ne 3010) {
            Write-Error "choco install powershell-core failed (exit code $LASTEXITCODE)."
            exit 1
        }
        # choco が足した PATH は実行中のプロセスに反映されないため、レジストリから読み直す
        $env:Path = [Environment]::GetEnvironmentVariable("Path", "Machine") + ";" + [Environment]::GetEnvironmentVariable("Path", "User")
    }

    # PATH を読み直しても見つからない場合に備え、既定のインストール先も見る
    $pwsh = (Get-Command pwsh -ErrorAction SilentlyContinue).Source
    if (-not $pwsh) {
        $pwsh = Join-Path $env:ProgramFiles "PowerShell\7\pwsh.exe"
    }
    Write-Host "Restarting with pwsh..."
    # 既に管理者なので RunAs は付けない (子プロセスは昇格を引き継ぐ)
    Start-Process $pwsh -ArgumentList "-NoExit", "-File", "`"$scriptPath`""
    exit
}

# Windows ではシンボリックリンクの作成に管理者権限が要る
if ($IsWindows) {
    $isAdmin = ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

    if (-not $isAdmin) {
        Write-Host "This script requires administrator privileges to create symbolic links on Windows."
        Write-Host "Restarting with administrator privileges..."

        $scriptPath = $MyInvocation.MyCommand.Path
        Start-Process pwsh -Verb RunAs -ArgumentList "-NoExit", "-File", "`"$scriptPath`""
        exit
    }

    # setup.ps1 だけを別の場所へ写して流したときに、そのフォルダーの ACL を書き換えないよう、リポジトリーの中から起動したことを確かめる
    $scriptItem = Get-Item -LiteralPath $PSCommandPath -Force -ErrorAction Stop
    if ($scriptItem.LinkType -or
        -not (Test-Path -LiteralPath (Join-Path $PSScriptRoot ".git")) -or
        -not (Test-Path -LiteralPath (Join-Path $PSScriptRoot "files") -PathType Container)) {
        Write-Error "Run setup.ps1 from inside a clone of this repository (not a copy or a link): $PSCommandPath"
        exit 1
    }

    # ドライブのルートからリポジトリーのルートまでのどこかがリンク (symlink / junction / reparse point) なら止める。
    # リンクの先に当てても、以降の処理と $HOME のリンクはリンクのパスを通るため、リンクを差し替えられると別の場所を指す。
    # クラウド同期のプレースホルダーなどでルートの ACL だけを飛ばすと、.git 配下を守るものが無くなる。
    $chainPath = [IO.Path]::GetPathRoot($PSScriptRoot)
    foreach ($part in $PSScriptRoot.Substring($chainPath.Length).Split([IO.Path]::DirectorySeparatorChar, [StringSplitOptions]::RemoveEmptyEntries)) {
        $chainPath = Join-Path $chainPath $part
        $chainItem = Get-Item -LiteralPath $chainPath -Force -ErrorAction Stop
        if ($chainItem.LinkType -or (($chainItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)) {
            $hint = " Clone the repository to a real path that does not go through links or reparse points (such as cloud placeholder folders) and run setup.ps1 there."
            if ($chainItem.LinkType -in @("SymbolicLink", "Junction")) {
                $linkTarget = $chainItem.ResolveLinkTarget($true)
                if ($linkTarget) {
                    $hint = " Run setup.ps1 through the real path ($chainPath points to $($linkTarget.FullName))."
                }
            }
            Write-Error "Refusing to modify ACL because $chainPath is a link or reparse point (LinkType: '$($chainItem.LinkType)', Attributes: $($chainItem.Attributes)).$hint"
            exit 1
        }
    }

    # 別の管理者アカウントへ昇格しているとき (昇格したユーザーとログオン中のユーザーが違うとき) は、ACL やリンクを変える前に止める
    # リポジトリーの所有者と違うユーザーで流したときも止める (理由と判定の詳細は files/powershell/logon-user.ps1)。
    # 初回はルートの ACL を閉じる前に読み込むので、clone した直後にほかのユーザーが書き換えた中身を読む可能性は setup.ps1 自身と同じく残る。
    . (Join-Path $PSScriptRoot "files" "powershell" "logon-user.ps1")
    try {
        Assert-ElevatedAsLogonUser -RepoRoot $PSScriptRoot
    } catch {
        Write-Error $_.Exception.Message
        exit 1
    }
    $currentUserSid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value

    # リポジトリーのルート単体の ACL を SYSTEM・Administrators・現ユーザーのみに閉じる (setup.sh 先頭の chmod 700 に相当する処理)。
    # 配下にはシンボリックリンクが含まれるため /reset /T は回さず、ルート単体の DACL を置き換えて (OI)(CI) 継承で .git やサブモジュールへ伝播させる。
    # Windows は既定で全員に「走査チェックのバイパス」があるため、閉じられるのはルートの継承を受ける子だけで、
    # 継承を切って別の ACE を持つ子はフルパスで開けば読めるまま残る (秘密を置くディレクトリーは後段などで個別に絞る)。
    $rootAcl = [System.Security.AccessControl.DirectorySecurity]::new()
    $rootAcl.SetAccessRuleProtection($true, $false)
    $rootInherit = [System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor
        [System.Security.AccessControl.InheritanceFlags]::ObjectInherit
    $rootProp = [System.Security.AccessControl.PropagationFlags]::None
    $rootFull = [System.Security.AccessControl.FileSystemRights]::FullControl
    $rootAllow = [System.Security.AccessControl.AccessControlType]::Allow
    foreach ($sidVal in @("S-1-5-18", "S-1-5-32-544", $currentUserSid)) {
        $sid = [System.Security.Principal.SecurityIdentifier]::new($sidVal)
        $rootAcl.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new($sid, $rootFull, $rootInherit, $rootProp, $rootAllow))
    }

    # 毎回当て直す (同じ DACL でも配下への継承の伝播をやり直させる)。
    # 当て直しを省くと、初回の伝播が途中で止まった子や、移動で持ち込んだ子が古い継承 ACE を持ったまま直らないため。
    # Set-Acl は SACL の扱いのため、保護済みの DACL へ当て直すときに SeSecurityPrivilege を求めて失敗することがある。DACL だけを書く。
    try {
        [System.IO.FileSystemAclExtensions]::SetAccessControl([System.IO.DirectoryInfo]::new($PSScriptRoot), $rootAcl)
    } catch {
        Write-Error "Setting the ACL failed on ${PSScriptRoot}: $($_.Exception.Message)"
        exit 1
    }
}

# .file
Get-ChildItem -Path "$PSScriptRoot\files\.git*" -Force | ForEach-Object {
    $fileName = $_.Name
    if ($fileName -ne "." -and $fileName -ne "..") {
        $source = $_.FullName
        $target = "$HOME\$fileName"
        Write-Host "execute New-Item -ItemType SymbolicLink -Path $target -Target $source"

        # Remove existing link/file if it exists
        if (Test-Path $target) {
            Remove-Item $target -Force
        }

        New-Item -ItemType SymbolicLink -Path $target -Target $source -Force | Out-Null
    }
}

# PowerShell のプロファイル (実体は files/powershell/profile.ps1。mise activate・update-tools と update-permissions の alias)
# $PROFILE にはその dot-source の 1 行だけを書く (中身を書き込むと、後から直しても既に setup したマシンに反映されないため)。
# 以前の setup.ps1 が $PROFILE に書き込んだもの (SSH の関数・mise activate・update-tools の alias) は不要になったか
# profile.ps1 へ移したので取り除く。消すのは以前の setup.ps1 が書いた形の行だけで、消した行は表示する。
# SSH の関数は書き込んだときと同じ並び (行末の空白は見ない) のときだけ取り除き、手で直してあれば残して警告する
# (profile.ps1 側の SSH 関数は Include 方式への移行で廃止したため、手編集の関数が残ると ~/.ssh/config を上書きし得る)。
# 途中失敗時に旧 Update-SshConfig が ~/.ssh/config (public リポジトリへの symlink) を上書きするのを防ぐため、
# SSH の symlink 作成より先に $PROFILE を掃除する。
# dot-source の行は、既にあれば位置を動かさない。無ければ以前の mise activate の位置 (無ければ最初に取り除いた行の位置) に
# 差し込み、何も取り除かなければ末尾に足す。mise activate の前後の行は、mise の PATH や prompt の上書きの前後関係を当てにして
# いるので、その位置を保つ。
# リポジトリの置き場が変わったときに古いパスの行が残らないよう、古い dot-source の行はその位置で差し替える。
# パスの ' は '' に二重化する (そのままだと $PROFILE 全体が構文エラーになる)。
# 読み出しに失敗したら止める (空として扱うと、$PROFILE 全体を上書きしてしまう)。
$profilePath = $PROFILE
if (-not (Test-Path $profilePath)) {
    New-Item -ItemType File -Path $profilePath -Force | Out-Null
}
$profileSource = ". '$($PSScriptRoot.Replace("'", "''"))\files\powershell\profile.ps1'"
$legacySshFunctions = @(
    '# SSH Config Auto-generation'
    'function Update-SshConfig {'
    '    $sshHome = "$env:USERPROFILE\.ssh"'
    '    $confDir = Join-Path $sshHome "conf.d"'
    '    $targetConfig = Join-Path $sshHome "config"'
    ''
    '    if (Test-Path $confDir) {'
    '        # Get content from files only'
    '        $content = Get-ChildItem (Join-Path $confDir "*") -File | Get-Content'
    '        $filtered = $content | Where-Object { $_ -notmatch "^\s*(ControlPath|ControlMaster|ControlPersist)" }'
    '        $filtered | Set-Content $targetConfig'
    '    }'
    '}'
    ''
    'function ssh {'
    '    Update-SshConfig'
    '    ssh.exe @args'
    '}'
    ''
    'function scp {'
    '    Update-SshConfig'
    '    scp.exe @args'
    '}'
)
$currentLines = @(Get-Content $profilePath -ErrorAction Stop)

# 以前の SSH の関数を探す (書き込んだときは直前に空行を 1 行足していたので、あればそれも取り除く)
$legacyStart = -1
$legacyEnd = -1
for ($i = 0; $i -le $currentLines.Count - $legacySshFunctions.Count; $i++) {
    $same = $true
    for ($j = 0; $j -lt $legacySshFunctions.Count; $j++) {
        if ($currentLines[$i + $j].TrimEnd() -cne $legacySshFunctions[$j]) { $same = $false; break }
    }
    if ($same) { $legacyStart = $i; $legacyEnd = $i + $legacySshFunctions.Count; break }
}
if ($legacyStart -gt 0 -and $currentLines[$legacyStart - 1].Trim() -eq '') { $legacyStart-- }
if ($legacyStart -lt 0 -and $currentLines -match '^\s*function Update-SshConfig\b') {
    Write-Warning "Hand-edited Update-SshConfig remains in $profilePath. Remove it manually to avoid overwriting ~/.ssh/config."
}

# 以前の setup.ps1 が書いた行を取り除き、dot-source の行を置く位置を決める
# (mise activate は直前に空行を 1 行足して書いていたので、あればそれも取り除く)
$legacyMise = '(&mise activate pwsh) | Out-String | Invoke-Expression'
$legacyAlias = "^Set-Alias -Name update-tools -Value '.*[\\/]files[\\/]powershell[\\/]update-tools\.ps1'$"
$oldSource = "^\. '.*[\\/]files[\\/]powershell[\\/]profile\.ps1'$"
$keptLines = [System.Collections.Generic.List[string]]::new()
$insertAt = -1
$miseAt = -1
$hasSource = $false
for ($i = 0; $i -lt $currentLines.Count; $i++) {
    $line = $currentLines[$i]
    if ($i -ge $legacyStart -and $i -lt $legacyEnd) {
        if ($i -eq $legacyStart) { Write-Host "Removed the SSH functions written by an earlier setup.ps1 from $profilePath" }
        if ($insertAt -lt 0) { $insertAt = $keptLines.Count }
        continue
    }
    if ($line -ceq $profileSource) {
        if (-not $hasSource) { $keptLines.Add($line) }
        $hasSource = $true
        continue
    }
    # mise activate は字下げせずに書いていたので、字下げした行 (手で if の中などに書いたもの) は対象にしない
    $isLegacyMise = $line.TrimEnd() -ceq $legacyMise
    if ($isLegacyMise -or $line -match $legacyAlias -or $line -match $oldSource) {
        Write-Host "Removed from ${profilePath}: $line"
        if ($isLegacyMise) {
            if ($keptLines.Count -gt 0 -and $keptLines[$keptLines.Count - 1].Trim() -eq '') { $keptLines.RemoveAt($keptLines.Count - 1) }
            if ($miseAt -lt 0) { $miseAt = $keptLines.Count }
        }
        # 空行を取り除いたぶん、先に決めた位置が行数を超えることがあるので詰める
        if ($miseAt -gt $keptLines.Count) { $miseAt = $keptLines.Count }
        if ($insertAt -lt 0 -or $insertAt -gt $keptLines.Count) { $insertAt = $keptLines.Count }
        continue
    }
    $keptLines.Add($line)
}
if (-not $hasSource) {
    if ($miseAt -ge 0) {
        $keptLines.Insert($miseAt, $profileSource)
    } elseif ($insertAt -ge 0) {
        $keptLines.Insert($insertAt, $profileSource)
    } else {
        while ($keptLines.Count -gt 0 -and $keptLines[$keptLines.Count - 1].Trim() -eq '') { $keptLines.RemoveAt($keptLines.Count - 1) }
        $keptLines.Add($profileSource)
    }
}
$profileLines = @($keptLines)

if (($profileLines -join "`n") -cne ($currentLines -join "`n")) {
    Set-Content -Path $profilePath -Value $profileLines
    Write-Host "Set $profileSource in $profilePath"
} else {
    Write-Host "$profilePath already loads files\powershell\profile.ps1"
}

# ssh
# 非システムドライブ (D:\Workspace 等) に clone すると既定の継承 ACL が緩く、
# Win32-OpenSSH の権限検査で拒否されたり他ローカルアカウントから改ざんされたりするため、
# symlink 先のディレクトリーごと継承を切って SYSTEM・Administrators・現ユーザーのみに絞る。
# 日本語版 Windows や Microsoft アカウント環境でも失敗しないよう Well-Known SID と現ユーザー SID を使う。
$sshDir = Join-Path $HOME ".ssh"
$sshConfigDir = Join-Path $sshDir "config.d"
if (-not (Test-Path -LiteralPath $sshConfigDir)) {
    New-Item -ItemType Directory -Path $sshConfigDir -Force | Out-Null
}

$sshRepoDir = Join-Path $PSScriptRoot "files" "ssh"
$icaclsOut = & icacls $sshRepoDir /inheritance:r /grant:r "*S-1-5-18:(OI)(CI)F" "*S-1-5-32-544:(OI)(CI)F" "*${currentUserSid}:(OI)(CI)F" 2>&1
if ($LASTEXITCODE -ne 0) {
    Write-Error "icacls failed on $sshRepoDir (exit code $LASTEXITCODE):`n$($icaclsOut -join "`n")"
    exit 1
}
$icaclsResetOut = & icacls (Join-Path $sshRepoDir "*") /reset /T 2>&1
if ($LASTEXITCODE -ne 0) {
    Write-Error "icacls /reset failed under $sshRepoDir (exit code $LASTEXITCODE):`n$($icaclsResetOut -join "`n")"
    exit 1
}

# 旧 conf.d 方式の symlink が残っていれば先に掃除する (git pull 後はダングリングになり得るため Get-Item で判定)
$legacySshConfigLink = Get-Item -LiteralPath (Join-Path $sshDir "conf.d" "config") -Force -ErrorAction SilentlyContinue
if ($legacySshConfigLink -and $legacySshConfigLink.LinkType -eq "SymbolicLink") {
    $legacySshConfigLink.Delete()
}

# ダングリング symlink は Test-Path が $false を返すため Get-Item -Force で確認して張り直す。
# Windows の OpenSSH は ControlMaster 系に非対応のため config.d\unix は張らない。
$sshLinks = @(
    @{ Path = (Join-Path $sshDir "config"); Target = (Join-Path $sshRepoDir "config") }
    @{ Path = (Join-Path $sshConfigDir "common"); Target = (Join-Path $sshRepoDir "config.d" "common") }
)
foreach ($link in $sshLinks) {
    $existing = Get-Item -LiteralPath $link.Path -Force -ErrorAction SilentlyContinue
    if ($existing) {
        if ($existing.LinkType) {
            $existing.Delete()
        } else {
            Remove-Item -LiteralPath $link.Path -Force
        }
    }
    New-Item -ItemType SymbolicLink -Path $link.Path -Target $link.Target -Force | Out-Null
}

# mise config (symlink ~/.config/mise/config.toml -> dotfiles)
$miseConfigDir = "$HOME\.config\mise"
if (-not (Test-Path $miseConfigDir)) {
    New-Item -ItemType Directory -Path $miseConfigDir -Force | Out-Null
}
$miseConfigSource = "$PSScriptRoot\files\.config\mise\config.toml"
$miseConfigTarget = "$miseConfigDir\config.toml"
if (Test-Path $miseConfigTarget) {
    Remove-Item $miseConfigTarget -Force
}
New-Item -ItemType SymbolicLink -Path $miseConfigTarget -Target $miseConfigSource -Force | Out-Null

# uv config (Windows は %APPDATA%\uv\uv.toml。python-preference = only-managed)
$uvConfigDir = Join-Path $env:APPDATA "uv"
if (-not (Test-Path $uvConfigDir)) {
    New-Item -ItemType Directory -Path $uvConfigDir -Force | Out-Null
}
$uvConfigSource = "$PSScriptRoot\files\.config\uv\uv.toml"
$uvConfigTarget = Join-Path $uvConfigDir "uv.toml"
if (Test-Path $uvConfigTarget) {
    Remove-Item $uvConfigTarget -Force
}
New-Item -ItemType SymbolicLink -Path $uvConfigTarget -Target $uvConfigSource -Force | Out-Null

# mise install (config.toml の tool を一括導入。mas/redis は os 指定で Windows ではスキップ)
choco install mise -y
if ($LASTEXITCODE -ne 0 -and $LASTEXITCODE -ne 3010) {
    Write-Warning "choco install mise failed (exit code $LASTEXITCODE). dotmine/setup.ps1 may skip Python steps."
}
if (Get-Command mise -ErrorAction SilentlyContinue) {
    $global:LASTEXITCODE = 0
    mise install
    if ($LASTEXITCODE -ne 0) {
        Write-Warning "mise install failed (exit code $LASTEXITCODE). dotmine/setup.ps1 may skip Python steps."
    }
} else {
    Write-Warning "mise command not found; skipped mise install. dotmine/setup.ps1 may skip Python steps."
}

# dotmine (内部で mise の Python を使うため、mise install の後に呼ぶ)
& "$PSScriptRoot\dotmine\setup.ps1"
if ($LASTEXITCODE -ne 0) {
    Write-Error "dotmine/setup.ps1 failed (exit code $LASTEXITCODE)."
    exit 1
}

# choco packages (GUI アプリ等。mise で扱えない Windows ソフトを choco で管理)
# '#' 始まりの行と空行はスキップする。行末の '#' 以降もコメントとして落とすので、
# パッケージ名の後に choco のオプションと、それを付ける理由を並べて書ける。
$chocoPackagesFile = "$PSScriptRoot\choco\packages.txt"
if (Test-Path $chocoPackagesFile) {
    Get-Content $chocoPackagesFile |
        ForEach-Object { ($_ -replace '#.*$', '').Trim() } |
        Where-Object { $_ } |
        ForEach-Object {
            # 空白区切りにして splat で渡す。1 つの文字列のまま渡すと
            # 「パッケージ名 + オプション」全体が 1 つのパッケージ名として解釈される。
            $chocoArgs = $_ -split '\s+'
            Write-Host "choco install $chocoArgs -y"
            choco install @chocoArgs -y
        }
}
