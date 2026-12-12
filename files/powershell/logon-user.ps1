#!/usr/bin/env pwsh

# 昇格したプロセスのユーザーが、ログオン中のユーザーと同じかを確かめる (setup.ps1 と update-tools.ps1 から dot-source して使う)。
#
# UAC の資格情報入力で別の管理者アカウントへ昇格すると、GetCurrent() と $HOME・$PROFILE はその管理者のものになる。
# そのままリポジトリーの ACL を組むとふだんのユーザーが読めなくなり、ふだんのユーザーに向けると、
# その管理者のプロファイルや設定がふだんのユーザーの書き換えられるファイルを読むことになる (ふだんのユーザーの権限から管理者へ昇格できる)。
# どちらも避けるため、同じセッションの explorer.exe の所有者 (ログオン中のユーザー) と一致しないときは例外で止める。
#
# - セッション 0 (SSH・サービス・タスク) には explorer.exe が無く、別のユーザーのデスクトップから昇格した形ではないので、そのまま通す
# - セッション 1 以上で explorer.exe が無い (落ちている・再起動中・別のシェル)、所有者を取れない、1 人に決まらないときは止める
# - 標準ユーザーや、昇格すると別の隠しアカウントになる Windows の管理者保護では、昇格したユーザーが必ず違うので止まる
# - $RepoRoot を渡すと、リポジトリーの所有者とも照合する。別の管理者が自分のセッションや SSH から他人の clone を流すと、
#   持ち主のファイルに残る暗黙の WRITE_DAC から、持ち主が流したユーザーへ昇格できるため。所有者が Administrators・SYSTEM
#   (昇格したシェルで clone した場合) のときは持ち主を決められないので止めない
function Assert-ElevatedAsLogonUser([string]$RepoRoot) {
    $currentSid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value

    if (-not [string]::IsNullOrWhiteSpace($RepoRoot)) {
        $ownerSid = (Get-Acl -LiteralPath $RepoRoot -ErrorAction Stop).GetOwner([System.Security.Principal.SecurityIdentifier]).Value
        if (($ownerSid -cne $currentSid) -and ($ownerSid -notin @("S-1-5-32-544", "S-1-5-18"))) {
            throw "The repository owner ($ownerSid) differs from the running user ($currentSid). Run it as the user who owns $RepoRoot."
        }
    }

    $sessionId = [System.Diagnostics.Process]::GetCurrentProcess().SessionId

    try {
        $explorers = @(Get-CimInstance -ClassName Win32_Process -Filter "Name = 'explorer.exe' AND SessionId = $sessionId" -ErrorAction Stop)
        $owners = @()
        foreach ($explorer in $explorers) {
            # GetOwnerSid は失敗しても例外にならず ReturnValue が 0 以外になる。所有者を取れない explorer.exe が 1 つでもあれば止める
            $result = Invoke-CimMethod -InputObject $explorer -MethodName GetOwnerSid -ErrorAction Stop
            if (($result.ReturnValue -ne 0) -or [string]::IsNullOrWhiteSpace($result.Sid)) {
                throw "GetOwnerSid failed for explorer.exe (pid $($explorer.ProcessId), ReturnValue $($result.ReturnValue))"
            }
            $owners += $result.Sid
        }
        $owners = @($owners | Sort-Object -Unique)
    } catch {
        throw "Cannot determine the logged-on user (re-run if explorer.exe has just exited): $($_.Exception.Message)"
    }

    if ($owners.Count -gt 1) {
        throw "Multiple explorer.exe owners found in session ${sessionId}: $($owners -join ', ')"
    }
    if ($owners.Count -eq 0) {
        if ($sessionId -ne 0) {
            throw "No explorer.exe in interactive session $sessionId; cannot determine the logged-on user."
        }
        return
    }
    if ($owners[0] -cne $currentSid) {
        throw "The elevated user ($currentSid) differs from the logged-on user ($($owners[0])). Log on as an administrator account that owns this repository and elevate as that same user (standard users and Windows Administrator protection are not supported)."
    }
}
