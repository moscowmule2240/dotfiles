# dotfiles

## MacOS

### Command Line Tools

#### Install

    xcode-select --install

### Homebrew

#### Install

    /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"

### zsh

ログインシェルを Homebrew の zsh にする。

    eval "$(/opt/homebrew/bin/brew shellenv)"
    brew install zsh
    grep -qx "$(brew --prefix)/bin/zsh" /etc/shells || echo "$(brew --prefix)/bin/zsh" | sudo tee -a /etc/shells
    chsh -s "$(brew --prefix)/bin/zsh"

- `brew shellenv` は今のシェルにだけ効かせる。Homebrew のインストーラーが案内する `~/.zprofile` への追記はしない
  (実ファイルができると setup.sh の `ln -s` が失敗する。以後の PATH は setup.sh が張る `.zprofile` が通す)
- zsh のパスを `command -v zsh` で探さない。setup.sh を流す前の PATH では `/opt/homebrew/bin` が無いか
  `/bin` より後ろにあり、`/bin/zsh` が返る
- ログインシェルには固定の symlink `/opt/homebrew/bin/zsh` を指定する。Cellar の実パス
  (`/opt/homebrew/Cellar/zsh/<version>/bin/zsh`) は zsh の更新後に `brew cleanup` で消え、
  ログインシェルが存在しない状態になる
- 設定アプリ (ユーザとグループ → 詳細オプション) では変更しない。`/etc/shells` に登録されない

### dotfiles

#### Install

    ./setup.sh

- setup.sh は POSIX の sh で動き、`~/.zprofile` も `~/.zprofile.local` も読まない。brew と mise の取得に要る環境変数
  (proxy・独自の CA の証明書など) と、`XDG_STATE_HOME` を変えているならそれも (update-tools とロックの場所をそろえるため)、
  流す前のシェルで export しておく
- もう一度流すと、cask と App Store のアプリは次のように扱う
  - まだ入っていない cask は `--adopt` で入れる。`/Applications` に取り込めないアプリがあれば、上書きせずに警告して飛ばす。
    ただし pkg で入る cask (google-drive・onedrive 等) は `--adopt` が効かず、installer が今あるアプリの上から cask の版で入れる
  - 入れ済みの cask は `brew update` の後、update-tools と同じ確かめ方 (アプリの版が cask の版以上なら飛ばす) で更新する。
    ただしアプリを持たない CLI の cask (gcloud-cli 等) は、版を確かめずに upgrade する
  - アプリが消えた cask は入れ直す (アプリの場所が分かる cask だけ。表に載せていない pkg の cask は見ない)
  - App Store のアプリは `mas install` で入れ、まだ入手していない無料アプリは `mas get` で Apple アカウントに入手してから入れる

### GUI アプリの PATH (launchd)

Dock / Spotlight / Launchpad から起動したアプリは zsh を経由しないため、PATH は zsh の設定ではなく
launchd の user domain の既定値 (`/usr/bin:/bin:/usr/sbin:/sbin`) になり `/usr/local/bin` を含まない。

これが実際に問題になる例が PyCharm の Docker 連携。`~/.docker/config.json` の
`"credsStore": "desktop"` によって docker CLI は `docker-credential-desktop` を PATH から探すが、
その実体は `/usr/local/bin/docker-credential-desktop` (Docker.app 内への symlink) にしかないため、
Dock から起動した PyCharm では解決できず認証エラーになる。ターミナルから起動した場合は
zsh の PATH を継承するので再現しない。

launchd の user domain の既定 PATH に `/usr/local/bin` を足して解決する。
**`setup.sh` が実行するので通常は手作業不要** (macOS のみ)。setup.sh の挙動は次の 3 通り。

| 現在の登録値 | 動作 |
|---|---|
| 未登録 | launchd の既定 PATH (`getconf PATH`) を取得し、その先頭に `/usr/local/bin:` を足して登録 |
| 登録済みで `/usr/local/bin` を含まない | **その値を保ったまま**先頭に `/usr/local/bin:` を足して再登録 |
| 登録済みで `/usr/local/bin` を含む | 何もしない (sudo プロンプトも出ない) |

値を固定文字列で上書きせず既存値の先頭に足すのは、他の目的で登録したパスを消さないため。
単体で適用する場合は以下 (未登録の Mac ならこれと同じ結果になる)。

    sudo launchctl config user path /usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin

- **再起動が必要。** このコマンドは `/private/var/db/com.apple.xpc.launchd/config/user.plist` を
  書くだけで、読まれるのは次回 boot 時。`setup.sh` 経由でも同じ (setup.sh は再起動しない)
- root 権限が必要なので `setup.sh` の途中で sudo のパスワードを聞かれる (`pmset` と同じ)
- 設定内容の確認: `plutil -p /private/var/db/com.apple.xpc.launchd/config/user.plist`
  (`launchctl config` に現在値を表示するサブコマンドは無い)
- 再起動後の実効値の確認: `launchctl getenv PATH`
- 解除: 上記 plist を削除して再起動

Homebrew (`/opt/homebrew/bin`) と mise の shims は意図的に含めていない。GUI アプリに渡すのは
Apple 標準 + Docker Desktop の CLI までに絞り、GUI から起動したアプリが mise/brew 管理下の
バージョンを暗黙に拾わないようにする (シェル側は zsh の設定で解決済み)。

却下した代替案:

- `credsStore` を外す → 資格情報が `~/.docker/config.json` に平文で載るため却下
- PyCharm をターミナルから起動する → Dock から起動するという前提を崩すため却下
- credential helper を `/usr/bin` に置く → SIP 保護下で書き込めない

### Amphetamine

`pmset disablesleep` だと「蓋閉じ防止」と「手動スリープ」を両立できないため、蓋閉じ抑止は Amphetamine (mas でインストール) に委譲する。

通常運用は素の macOS (蓋閉じ→スリープ、手動スリープも有効)。蓋を閉じても動かし続けたいときだけ手動でセッションを開始する。

#### 一般の設定

- セッションを速やかに開始: `右クリック (左クリックでメニューを表示)`
- 起動またはスリープ解除時の動作:
  - ログイン時に Amphetamine を起動: **OFF**
  - Amphetamine を起動するとき、自動的にセッションを開始: **OFF**
  - スリープを解除したとき、自動的にセッションを開始: **OFF**
- その他:
  - Dock から Amphetamine を隠す: **OFF**
  - 視覚効果を減らす: **OFF**

#### デフォルトセッションの設定

- デフォルト期間設定: `無期限に`
- 終了時間の計算: `タイマーを使用`
- 強制的にスリープ: **ON** (Mac が強制的にスリープされたときにセッションを終了)
- ディスプレイのスリープ: **ON** (ディスプレイのスリープを許可)
- Mac のディスプレイを閉じる: **OFF** (= 蓋を閉じてもシステムスリープを許可しない)
- スクリーンセーバ: **OFF**
- バッテリー残量によるセッション終了: **OFF**
- 電源アダプター関連の自動動作: **OFF**

#### 運用

- 通常の移動 (バッテリ駆動 + 蓋閉じ) は素のスリープで OK
- 蓋を閉じたまま動かし続けたいときだけメニューバーの Amphetamine から手動セッション開始 → 用が済んだら終了

## Windows

### ssh

    Services → OpenSSH Authentication Agent
    set the Startup type setting to Disabled

    Bitwarden Enable SSH agent

### chocolatey

#### Install

setup.ps1 が choco を使うため、先に入れる。

    Set-ExecutionPolicy Bypass -Scope Process -Force; [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor 3072; iex ((New-Object System.Net.WebClient).DownloadString('https://community.chocolatey.org/install.ps1'))

### dotfiles

#### Install

    $ ./setup.ps1

Windows PowerShell 5.1 から起動してよい。pwsh (PowerShell 7) が無ければ choco で `powershell-core` を入れ、
pwsh で起動し直す (本体は pwsh 前提)。

リポジトリーを持つ管理者グループのアカウントでログオンし、そのユーザーのまま UAC で昇格して流す。
UAC で別の管理者の資格情報を入れて昇格すると、ACL やリンクを変える前に止まる (標準ユーザーや、昇格すると別の隠しアカウントになる
Windows の管理者保護では流せない)。リポジトリーの所有者と違うユーザーで流しても止まる。clone する場所は、ドライブのルートから
リンク (symlink / junction) や reparse point (クラウド同期のプレースホルダーなど) を通らない実体のパスにする (通っていると止まる)。
`update-tools` も同じく、別の管理者へ昇格しているとき・所有者と違うユーザーのときは止まる。

### tools (mise)

`setup.ps1` が `choco install mise` で mise を導入し、`~/.config/mise/config.toml`
(macOS と共通) の tool を `mise install` で一括インストールします。
mas / redis / direnv は config.toml の `os` 指定で Windows ではスキップされます。

#### 個別に追加する場合

    mise use -g node@latest
    mise use -g bun@latest
    mise use -g claude-code@latest

### PowerShell プロファイル

pwsh のプロファイルの実体は `files/powershell/profile.ps1` (mise activate、
`update-tools` と `update-permissions` の alias)。`setup.ps1` は `$PROFILE` にこれを dot-source する 1 行だけを書くので、
profile.ps1 を直せば既に setup したマシンにもそのまま効く。以前の `setup.ps1` が `$PROFILE` に直接書き込んだ
SSH の関数・mise activate・`update-tools` の alias は、`setup.ps1` を流し直すと取り除かれ、取り除いた行が表示される
(SSH の関数は書き込んだときのままのときだけ。手で直してあれば警告を出して残すので、`~/.ssh/config` の不要な上書きを防ぐため手で消す)。
対象は pwsh の `$PROFILE` だけで、Windows PowerShell 5.1 のプロファイルに残っているものは手で消す。

`setup.ps1` を流し直さずに切り替えるなら、`$PROFILE` から上の 3 つを消して、次の 1 行を足す
(`<dotfiles>` は clone した場所に読み替える)。

    . '<dotfiles>\files\powershell\profile.ps1'

### update-tools

    update-tools

常用ツールをまとめて最新化する (macOS の `update-tools` の Windows 版。中身は `files/powershell/update-tools.ps1`)。
alias は `files/powershell/profile.ps1` が張る。choco の更新に管理者権限が要るので、管理者でない pwsh から呼ぶと
管理者のウィンドウを開き直して、そちらで進む。対象は macOS 版と同じ並びで、入っていないパッケージは新しく入れない。

### update-permissions

    update-permissions

Antigravity の permissions (`~/.gemini/config/config.json`) だけを書き直す (中身は `files/powershell/update-permissions.ps1`)。
dotmine を fetch し、取り込む変更を表示して `y` と答えたときだけ、dotmine の main を origin/main へ ff で進めてから
dotmine の `antigravity/update_permissions.py` を流す。`update-tools` も最後に同じものを流すが、そちらは dotmine を取り込まない。
こちらは choco・mise を更新せず、管理者権限も要らない。

- 表示するのは取り込むファイルの一覧と、`antigravity/` の中身の差分。`y` 以外の答えや途中で止めたときは dotmine の HEAD は
  動かない (流し直すと同じ変更をもう一度見せる)
- 次のときは書き直さずに止まる: dotmine が main に居ない (submodule の既定の detached HEAD を含む)・main が origin/main を
  追っていない・未コミットの変更か未追跡のファイルがある・main に origin/main に無いコミットがある・fetch できない・
  Python 3.10 以上が見つからない・取り込む先に `antigravity/update_permissions.py` が無い。
  detached なら `git -C <dotfiles>\dotmine switch main` してから流し直す
- 引数は dotmine 側の `update_permissions.py` へそのまま渡す (`--drive-root X:\` などの Python 側のオプション形式)
