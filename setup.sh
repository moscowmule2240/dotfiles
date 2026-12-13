#!/bin/sh

# 以降は ${PWD} をリポジトリのルートとして参照するため、別のディレクトリーから流したら止める。
if [ "${PWD}" != "$(cd "$(dirname "$0")" && pwd)" ]; then
  echo "error: setup.sh はリポジトリのルートで実行する (${PWD} で実行された)" >&2
  exit 1
fi

# ルートを本人だけが辿れるようにする。submodule の dotmine は公開しない設定を持ち、git の object も
# 作業ツリーのファイルも同じグループの他アカウントから読める権限で作られるため、ルートごと閉じる。
# brew などの長い手順より前に掛け、clone から閉じるまでの時間を短くする。
echo "execute chmod 700 ${PWD}"
if ! chmod 700 "${PWD}"; then
  echo "error: chmod 700 ${PWD} に失敗した (以降の手順は未実行。直して setup.sh を再実行する)" >&2
  exit 1
fi

# .file
# .gitconfig-macos は setup.sh で実体ファイルとして生成するので除外する
for file in "${PWD}"/files/.*; do
  file_name=${file##*/}
  if [ "${file_name}" != "." ] && [ "${file_name}" != ".." ] && [ "${file_name}" != ".config" ] && [ "${file_name}" != ".zfunc" ] && [ "${file_name}" != ".gitconfig-macos" ]; then
    echo "execute ln -s ${file} $HOME/${file_name}"
    ln -s "${file}" "$HOME/${file_name}"
  fi
done

# ssh
# OpenSSH は ~/.ssh/config および Include 先の実体ファイルの権限を検証するため、
# umask 002 環境 (Linux 等) でも拒否されないようディレクトリー 700・実体 600 に揃える。
mkdir -p "$HOME/.ssh/config.d"
if ! chmod 700 "$HOME/.ssh" "$HOME/.ssh/config.d"; then
  echo "error: chmod 700 $HOME/.ssh $HOME/.ssh/config.d に失敗した (以降の手順は未実行)" >&2
  exit 1
fi
if ! chmod 600 "${PWD}/files/ssh/config" "${PWD}/files/ssh/config.d/unix" "${PWD}/files/ssh/config.d/common"; then
  echo "error: chmod 600 files/ssh/* に失敗した (以降の手順は未実行)" >&2
  exit 1
fi
ln -s "${PWD}/files/ssh/config" "$HOME/.ssh/config"
ln -s "${PWD}/files/ssh/config.d/unix" "$HOME/.ssh/config.d/unix"
ln -s "${PWD}/files/ssh/config.d/common" "$HOME/.ssh/config.d/common"

# mise config (symlink のみ。実体インストールは brew で mise を入れた後)
mkdir -p "$HOME/.config/mise"
ln -s "$PWD/files/.config/mise/config.toml" "$HOME/.config/mise/config.toml"

# uv config (Python は uv 管理のみ: python-preference = only-managed)
mkdir -p "$HOME/.config/uv"
ln -s "$PWD/files/.config/uv/uv.toml" "$HOME/.config/uv/uv.toml"

# zfunc
mkdir -p "$HOME/.zfunc"
for f in "${PWD}"/files/.zfunc/*; do
  echo "execute ln -s ${f} $HOME/.zfunc/${f##*/}"
  ln -s "${f}" "$HOME/.zfunc/${f##*/}"
done

# brew の PATH
# 以前は ~/.zprofile を読んでいたが、zsh だけの書き方 (zstyle・setopt・fpath の配列・&>) があり、POSIX の sh
# (Linux の dash) では構文エラーで止まる。.zprofile が載せる環境のうち、この後の手順とその子のプロセスが使うのは
# brew の PATH と mise の道具 (mas・jq・python3 など) だけなので、brew はここで shellenv を直に流し、mise の shims は
# mise install の後で PATH に足す。ほかの設定 (SSH_AUTH_SOCK・LDFLAGS・補完・プロンプト・.zprofile.local・PATH への
# 個人の追加) は対話のシェル向けで、この手順は使わない (brew と mise が入れるのはビルド済みのもので、認証の要る取得は
# SSH agent に頼らない)。brew の場所は .zprofile と同じく CPU と OS で決め (移行アシスタントで Intel 版の brew が
# /usr/local に残った Apple Silicon の Mac でも、PATH の順に左右されず /opt/homebrew を使うため)、そこに無ければ
# PATH から探し、それも無ければ何もせず先へ進む (以前も brew が無いときは失敗したまま進んでいた)。
if [ "$(uname)" = 'Darwin' ]; then
  if [ "$(uname -m)" = 'arm64' ]; then
    brew_bin=/opt/homebrew/bin/brew
  else
    brew_bin=/usr/local/bin/brew
  fi
else
  brew_bin=/home/linuxbrew/.linuxbrew/bin/brew
fi
if [ ! -x "${brew_bin}" ]; then
  brew_bin="$(command -v brew || true)"
fi
# shellenv は引数が無いと親のプロセスの名前 (取れなければ $SHELL) で出力の書き方を決めるので、受け取る側の sh を名指しする
if [ -n "${brew_bin}" ]; then
  eval "$("${brew_bin}" shellenv sh)"
fi

# brew
cat "${PWD}/brew/default.txt" | xargs -L 1 -P 1 brew reinstall

# brew cask
if [ "$(uname)" = 'Darwin' ]; then
  cat "${PWD}/brew/cask.txt" | xargs -L 1 -P 1 brew install --cask --force
fi

# mise (config.toml の tool を一括インストール。bw / mas / awscli 等)
mise install
# 入れる道具が無かった回でも shims がそろっているように作り直す (何度流しても同じ結果になる)
mise reshim

# mise の道具を、この後の手順と dotmine の setup (とその子のプロセスの jq・python3) にも見せる。
# 以前は ~/.zprofile の mise activate が PATH に載せていた。新しいマシンでは mise install がここで shims を作る。
# 置き場は mise の環境変数での決め方に合わせる (MISE_SHIMS_DIR、無ければ MISE_DATA_DIR、それも無ければ XDG_DATA_HOME の下)
PATH="${MISE_SHIMS_DIR:-${MISE_DATA_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/mise}/shims}:$PATH"
export PATH

# appstore (mas 自体は mise でインストール済みで、上で PATH に足した shims から起動する)
if [ "$(uname)" = 'Darwin' ]; then
  cat "${PWD}/mas/default.txt" | xargs -L 1 -P 1 mas install
fi

# remove cache
brew cleanup -s

# dotmine
# dotmine/setup.sh は権限の設定に失敗したときだけ非 0 で終わる。その状態で先へ進めないよう止める。
if ! sh dotmine/setup.sh; then
  echo "error: dotmine/setup.sh が失敗した (以降の手順は未実行。直して setup.sh を再実行する)" >&2
  exit 1
fi

# pmset (macOS)
# 「蓋閉じでスリープしない」は disablesleep だと手動スリープも止まるので Amphetamine
# (mas で導入) に任せる。pmset は idle sleep のスケジュールだけ管理する。
if [ "$(uname)" = 'Darwin' ]; then
  # バッテリ駆動時は 60分 アイドルでスリープ
  sudo pmset -b sleep 60
  # 電源接続時はスリープしない
  sudo pmset -c sleep 0
fi

# launchd user path (macOS)
# Dock/Spotlight から起動した GUI アプリは zsh を経由しないため PATH が launchd 既定の
# /usr/bin:/bin:/usr/sbin:/sbin になり /usr/local/bin を含まない。PyCharm の Docker 連携が
# /usr/local/bin/docker-credential-desktop を解決できず認証エラーになるのでここで足す。
# Homebrew / mise shims は意図的に入れない (GUI 起動のアプリが mise/brew 管理下の
# バージョンを暗黙に拾わないようにする。シェル側は zsh の設定で解決済み)。
# 既存の登録値を壊さないよう、値を全部書き換えるのではなく先頭に /usr/local/bin: を足す。
if [ "$(uname)" = 'Darwin' ]; then
  launchd_config='/private/var/db/com.apple.xpc.launchd/config/user.plist'
  # 現在の登録値を取得する。launchctl が書くキー名 (PathEnvironmentVariable) を直接読み、
  # 取れなければ plutil -p の `=> "<値>"` から拾う (キー名の変更に備えたフォールバック)。
  launchd_path="$(plutil -extract PathEnvironmentVariable raw "${launchd_config}" 2>/dev/null \
    || plutil -p "${launchd_config}" 2>/dev/null | sed -n 's/.*=> "\(.*\)"$/\1/p' | head -n 1)"
  # 未登録なら launchd の既定 PATH (_CS_PATH = /usr/bin:/bin:/usr/sbin:/sbin) が基準になる
  if [ -z "${launchd_path}" ]; then
    launchd_path="$(getconf PATH)"
  fi
  case ":${launchd_path}:" in
    *:/usr/local/bin:*)
      # 追加済み。無駄な sudo プロンプトを出さないため何もしない
      echo "skip launchctl config user path (/usr/local/bin already in ${launchd_path})"
      ;;
    *)
      sudo launchctl config user path "/usr/local/bin:${launchd_path}"
      # launchctl config は plist を書くだけで、読まれるのは次回 boot 時
      echo "launchctl config user path = /usr/local/bin:${launchd_path} (reboot required)"
      ;;
  esac
fi

# git ssh signing (macOS)
# Claude Desktop など SSH_AUTH_SOCK が macOS 標準 ssh-agent socket に固定される
# 環境でも git 署名が通るよう、Bitwarden socket を強制する wrapper を指定する。
# gpg.ssh.{program,defaultKeyCommand} は ~ を展開しないため絶対パスで書き込む。
# 共通の macOS 用 git 設定 (将来用) は dotfiles の files/.gitconfig-macos を
# [include] で取り込む形で繋ぐ。
if [ "$(uname)" = 'Darwin' ]; then
  : > "$HOME/.gitconfig-macos"
  git config --file "$HOME/.gitconfig-macos" gpg.ssh.program "${PWD}/files/bin/ssh-keygen-bitwarden.sh"
  git config --file "$HOME/.gitconfig-macos" gpg.ssh.defaultKeyCommand "${PWD}/files/bin/ssh-add-bitwarden.sh -L"
  git config --file "$HOME/.gitconfig-macos" include.path "${PWD}/files/.gitconfig-macos"
fi

