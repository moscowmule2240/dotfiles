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
# まだ入っていない cask だけを入れ、入れ済みの cask は覚えておいて、mise install の後で update-tools と同じ判定で更新する
# (下の「入れ済みの cask の更新」)。名前を指定した brew install / upgrade は、pkg で入る cask などではアプリの版を見ずに
# 入れ直すので、自己更新で cask より新しくなったアプリを古い版に戻す (以前の --force の行も、入れ済みの cask で同じことが起きていた)。
# - まだの cask は --adopt で入れ、brew を通さずに入れたアプリが /Applications にあれば取り込む (同じものか、auto_updates の
#   cask なら版を比べずに取り込む)。取り込めないとき (違う版のアプリがあるとき) は --force で置き換えず、知らせて飛ばす。
#   自己更新したアプリや手で入れた新しい版を、cask の古い版で上書きしないため (pkg の cask は installer がそのまま入れ直す)
# - 入れ済みかは cask ごとに brew list で確かめる (ループの途中で依存として入った cask も入れ済みとして扱うため)。
#   upgrade が途中で落ちて Caskroom に .metadata しか残っていない cask は、brew list の結果によらず (caskfile が残っていれば
#   brew list は通り、残っていなければ失敗する) 見分けて入れ済みの側に回し、fix-cask に直させる
# - --yes は、依存を伴う cask で確認を求めて止まらないため。HOMEBREW_NO_INSTALL_UPGRADE は、brew list が別の理由で失敗した
#   入れ済みの cask や、ループの間に別のプロセスが入れた cask を、brew install が版を確かめずに upgrade しないため
# - 一覧は fd 3 で読み (brew が標準入力を読んでも一覧が減らない)、brew には fd 3 を渡さない。最後の行に改行が無くても読み、
#   行末の CR と前後の空白は落とす
# Caskroom/<cask> に .metadata のほかに何も無いか (fix-cask の (a) と同じ判定。隠しファイルと壊れた symlink も数える)
is_shell_cask() {
  [ -d "$1" ] || return 1
  for entry in "$1"/* "$1"/.[!.]* "$1"/..?*; do
    { [ -e "${entry}" ] || [ -L "${entry}" ]; } || continue
    [ "${entry##*/}" = .metadata ] && continue
    return 1
  done
  return 0
}

installed_casks=""
failed_casks=""
if [ "$(uname)" = 'Darwin' ]; then
  # brew は Ctrl-C を受けると 130 で普通に終わり、sh は続けてしまうので、brew を呼ぶたびに 130 なら止める
  caskroom_rc=0
  caskroom="$(brew --caskroom 2>/dev/null)" || caskroom_rc=$?
  [ "${caskroom_rc}" -eq 130 ] && exit 130
  [ "${caskroom_rc}" -eq 0 ] || caskroom=""
  while IFS= read -r line <&3 || [ -n "${line}" ]; do
    cask="$(printf '%s\n' "${line}" | tr -d '\r' | awk '{print $1}')"
    line=""
    [ -n "${cask}" ] || continue
    list_rc=0
    if [ -n "${caskroom}" ] && is_shell_cask "${caskroom}/${cask}"; then
      installed_casks="${installed_casks} ${cask}"
      continue
    fi
    brew list --cask -- "${cask}" >/dev/null 2>&1 3<&- || list_rc=$?
    [ "${list_rc}" -eq 130 ] && exit 130
    if [ "${list_rc}" -eq 0 ]; then
      installed_casks="${installed_casks} ${cask}"
    else
      install_rc=0
      HOMEBREW_NO_INSTALL_UPGRADE=1 brew install --cask --adopt --yes -- "${cask}" 3<&- || install_rc=$?
      [ "${install_rc}" -eq 130 ] && exit 130
      if [ "${install_rc}" -ne 0 ]; then
        echo "warning: ${cask} was not installed (see the brew output above)" >&2
        failed_casks="${failed_casks} ${cask}"
      fi
    fi
  done 3< "${PWD}/brew/cask.txt"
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

# 入れ済みの cask の更新 (上の cask の段で集めたもの)。update-tools と同じ関数で、自己更新で壊れた cask を直し (fix-cask)、
# アプリの版が cask の版以上なら飛ばして upgrade する。
# - 判定に jq を使うので、mise の shims を PATH に足した後で流す。jq が無ければ、確かめずに upgrade するより飛ばす
# - update-tools と同じロックを取る (fix-cask の Caskroom の退避と入れ直し・brew upgrade が、同時に流れた update-tools とぶつからないため)。
#   ロックは別のプロセスとの排他なので、関数の中ではなくこの zsh で取る
# - 判定に使うカタログをそろえるため、先に brew update を流す
# 段を飛ばした・途中で止まったとき (1、ロックの競合は 3) と、一部の cask を更新・確認できなかったとき (2) を分けて知らせ、Caskroom に .metadata しか残っていない cask を名指しする (setup.sh はほかの手順と同じく止めない)
if [ -n "${installed_casks}" ]; then
  # shellcheck disable=SC2016,SC2086  # zsh に渡すコードは展開させない。cask の名前に空白は無いので、語に分けて渡す
  if /bin/zsh -f -c '
    zfunc_dir=$1
    shift
    all_casks=("$@")

    # 段の結果によらず今の状態を見て、Caskroom にまだ .metadata しか残っていないものと、入れ済みと見なされなくなったもの
    # (fix-cask が入れ直せなかった等) を名指しする。Caskroom のフォルダーが無くても、旧 token の Caskroom に入っていて brew list が
    # 通るものは入れ済みとして扱う。ロックを持っている間に流す (update-tools の fix-cask が退避している最中の cask を誤って名指ししないため。
    # ロックを取れなかった回は確かめない)
    # $1 は名指しの後に添える案内
    check_remaining() {
      local hint=$1 caskroom c list_rc
      local -a entries remaining
      caskroom=$(brew --caskroom 2>/dev/null) || return 0
      [[ -n $caskroom ]] || return 0
      for c in "${all_casks[@]}"; do
        if [[ -d $caskroom/$c ]]; then
          entries=("$caskroom/$c"/*(DN))
          entries=(${entries:#*/.metadata})
          (( ${#entries} )) || remaining+=("$c")
        else
          list_rc=0
          brew list --cask -- "$c" >/dev/null 2>&1 || list_rc=$?
          (( list_rc == 130 )) && exit 130
          (( list_rc != 0 )) && remaining+=("$c(removed)")
        fi
      done
      (( ${#remaining} )) && print -u2 -r -- "warning: these casks are still not repaired: ${remaining[*]} ($hint)"
      return 0
    }

    # update-tools と同じロックを取る
    lock_dir=${XDG_STATE_HOME:-$HOME/.local/state}
    if ! zmodload zsh/system || ! mkdir -p "$lock_dir" || ! : >> "$lock_dir/update-tools.lock"; then
      print -u2 "setup.sh: could not prepare the update-tools lock; skipped updating installed casks"
      exit 1
    fi
    # -t 0.1 はロックの競合で 2、open や fcntl の失敗で 1 を返す (update-tools と同じ見分け方)
    flock_rc=0
    zsystem flock -t 0.1 -f lock_fd "$lock_dir/update-tools.lock" || flock_rc=$?
    if (( flock_rc == 2 )); then
      print -u2 "setup.sh: update-tools or another setup.sh is running; skipped updating installed casks"
      exit 3
    elif (( flock_rc != 0 )); then
      print -u2 "setup.sh: failed to acquire the update-tools lock (exit $flock_rc); skipped updating installed casks"
      exit 1
    fi
    if ! command -v jq >/dev/null 2>&1; then
      print -u2 "setup.sh: jq not found; skipped updating installed casks"
      check_remaining "fix-cask was not run because jq is missing; install jq and run setup.sh or update-tools again"
      exit 1
    fi

    # 判定のカタログをそろえてから、update-tools と同じ関数で直して更新する
    source "$zfunc_dir/fix-cask.zsh" && source "$zfunc_dir/update-tools.zsh" || exit 1
    # brew update の失敗は知らせるだけにする (更新の判定は手元のカタログで続け、段の結果には載せない)
    brew update || print -u2 "setup.sh: brew update failed; checking the installed casks against the current catalog"
    # 一部の cask を更新・確認できなかったときは 2 を返す (段そのものを飛ばした 1 と分けて知らせるため)
    rc=0 step_rc=0
    _cask-upgrade-safely setup.sh "$@" || step_rc=$?
    # 止められた (130) ときは、続く入れ直しも流さずに止める
    (( step_rc == 130 )) && exit 130
    (( step_rc != 0 )) && rc=2

    # fix-cask が直せなかった・読めなかった cask は入れ直さない (brew reinstall は失敗しても元に戻さず、bin に実ファイルが残ったままだと
    # リンクの段で落ちて、cask が brew の管理から外れるため)
    set -- ${@:|_CASK_UNFIXED}
    # アプリが消えた cask を入れ直す (以前の brew install --force は、最新の入れ済みの cask を入れ直さなかった。新しく足した振る舞い)
    step_rc=0
    _cask-reinstall-missing-apps setup.sh "$@" || step_rc=$?
    (( step_rc == 130 )) && exit 130
    (( step_rc != 0 )) && rc=2
    check_remaining "see the fix-cask output above for the reason, e.g. an app in /Applications that cannot be adopted; check its version before replacing it by hand"
    exit $rc
  ' zsh "${PWD}/files/.zfunc" ${installed_casks}; then
    cask_update_rc=0
  else
    cask_update_rc=$?
    # 止められた (130) ときは setup.sh も止める (子の zsh が 130 で普通に終わると、sh は続けてしまうため)
    [ "${cask_update_rc}" -eq 130 ] && exit 130
    if [ "${cask_update_rc}" -eq 2 ]; then
      echo "warning: some installed casks were not updated or checked (see the messages above)" >&2
    else
      echo "warning: updating installed casks was skipped or did not finish (see the messages above)" >&2
    fi
  fi
fi
# 入れられなかった cask は brew の出力に埋もれやすいので、cask の段の最後にまとめて知らせる (brew の管理に入らないまま残り、
# 以後 update-tools でも setup.sh でも更新されないため)
if [ -n "${failed_casks}" ]; then
  echo "warning: these casks were not installed:${failed_casks} (if an app is already in /Applications, compare its version with the cask before removing or replacing it)" >&2
fi

# appstore (mas 自体は mise でインストール済みで、上で PATH に足した shims から起動する)
if [ "$(uname)" = 'Darwin' ]; then
  # 一覧の行は「<app-id> <名前>」。名前の列まで渡すと mas は 2 つ目の app ID として扱うので、1 列目だけを渡す。
  # install は一度入手したアプリ (購入済みの有料アプリを含む) しか入れないので、まだ入手していない無料アプリは get で
  # 入手して入れる (入れ済みのものはどちらも mas が飛ばす)。
  # mas は root が要るときに自分で sudo を求めるので、標準入力は端末のまま渡す (一覧は cask と同じく fd 3 で読む)
  while IFS= read -r line <&3 || [ -n "${line}" ]; do
    app_id="$(printf '%s\n' "${line}" | tr -d '\r' | awk '{print $1}')"
    line=""
    [ -n "${app_id}" ] || continue
    mas_rc=0
    mas install "${app_id}" 3<&- || mas_rc=$?
    # Ctrl-C で止められた (130) ときは、get へ進まずに止める
    [ "${mas_rc}" -eq 130 ] && exit 130
    if [ "${mas_rc}" -ne 0 ]; then
      mas_rc=0
      mas get "${app_id}" 3<&- || mas_rc=$?
      [ "${mas_rc}" -eq 130 ] && exit 130
      [ "${mas_rc}" -ne 0 ] && echo "warning: App Store app ${app_id} was not installed (see the mas output above; signed in to the App Store?)" >&2
    fi
  done 3< "${PWD}/mas/default.txt"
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

