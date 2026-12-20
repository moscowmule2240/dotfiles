#!/usr/bin/env zsh

# よく使うソフトウェアをまとめて最新化する
# onedrive のように cask 名と formula 名が衝突するパッケージがあるので、
# --cask / --formula を明示して呼び分ける。
# brew 6.0 以降は upgrade 前に [y/n] を聞く ask mode が既定なので --yes で無効化する。
# 環境変数 HOMEBREW_NO_ASK でも消せるが、それだと手打ちの brew upgrade まで
# 無確認になるため、対象を明示しているこの関数の中だけに閉じる。
# cask を名前で列挙する限り --greedy は不要 (Cask::Upgrade.outdated_casks は
# 名前指定時に greedy: true 固定で判定するため、auto_updates な cask も対象になる)。
# --greedy が要るのは対象を指定せず brew upgrade する場合。
update-tools() (
  emulate -L zsh
  setopt extendedglob

  # 多重同時実行による fix-cask (Caskroom の退避と入れ直し) と brew upgrade の競合を防ぐ (setup.sh の入れ済みの cask の更新も同じロックを取る)。
  # zsystem flock は POSIX fcntl(2) ロックを使うため、関数全体をサブシェル (...) で実行して
  # 対話シェル本体に lock_fd を残さず、Ctrl-Z (SIGTSTP) 時の fork によるロック喪失や同一 PID 再入を防ぐ。
  # プロセスが強制終了してもカーネルがロックを解放するため stale lock は残らない。
  # キャッシュ掃除で消されにくい state 配下に置き、ロックファイル自体は削除しない
  # (削除するとロック中に別 inode が作られて排他が破れる)。
  local lock_dir="${XDG_STATE_HOME:-$HOME/.local/state}"
  local lock_file="$lock_dir/update-tools.lock"
  local lock_fd=""
  if ! zmodload zsh/system 2>/dev/null; then
    print -u2 "update-tools: failed to load zsh/system"
    return 1
  fi
  if ! mkdir -p "$lock_dir" || ! : >> "$lock_file"; then
    print -u2 -r -- "update-tools: failed to prepare lock file: $lock_file"
    return 1
  fi

  local rc=0
  {
    # -t 0.1 はロック競合時に status 2、open/fcntl エラー時に status 1 を返す (zshmodules(1) の仕様)。
    local flock_rc=0
    zsystem flock -t 0.1 -f lock_fd "$lock_file" || flock_rc=$?
    if (( flock_rc == 2 )); then
      print -u2 -r -- "update-tools: another update-tools (or setup.sh updating installed casks) is already running ($lock_file)"
      return 1
    elif (( flock_rc != 0 )); then
      print -u2 -r -- "update-tools: failed to acquire lock ($lock_file; exit $flock_rc)"
      return 1
    fi

    brew update || rc=1
    # 既に上で brew update を流しているため、以降の brew 呼び出しでは自動更新を止める。
    # 正常時は _cask-app-ahead-fetch のスナップショットと各 cask の upgrade 時のカタログが乖離するのを防ぐ。
    # brew update が一部 tap 等で失敗した場合も、rc=1 を残しつつ毎回同じ失敗を繰り返さずスナップショットを揃える。
    local -x HOMEBREW_NO_AUTO_UPDATE=1

    local -a casks=(
      antigravity-cli
      antigravity-ide
      bitwarden
      claude
      claude-code@latest
      comet
      docker-desktop
      google-chrome
      iterm2
      mysqlworkbench
      onedrive
      pycharm
      t3-code
      typeless
      visual-studio-code
    )
    # 止められた (130) ときは、続く formula や mise の更新へ進まずに止める
    local cus_rc=0
    _cask-upgrade-safely update-tools "${casks[@]}" || cus_rc=$?
    (( cus_rc == 130 )) && return 130
    (( cus_rc != 0 )) && rc=1

    brew upgrade --yes --formula -- \
      htop \
      mise \
      opencode \
      zsh \
      zsh-completions \
      zsh-git-prompt || rc=1
    # mise 管理の常用ツール (旧 brew formula / uv tool 相当、および mise 導入の CLI)
    # --yes: 確認プロンプトを自動承諾して対話なしで進める
    mise upgrade --yes bitwarden gh mitmproxy muse || rc=1
    brew cleanup -s || rc=1

    # Antigravity の setup を流し直す (共有の設定とプラグインをそろえ直す)。何度流しても同じ結果になる作りで、実体は
    # private な dotmine 側にあり、dotmine が無いマシンでは飛ばす。macOS 標準の /usr/bin/python3 は使わず mise の Python で流す。
    # DOTFILES_ROOT は .zsh_aliases が決める。読み込まれていないシェルでは黙って飛ばさずに知らせる。
    # dotmine があるのに setup.py が無い (submodule が古い) ときも黙って飛ばさず知らせる。
    # setup が直した後の状態を、下の確認で見る (先に確かめると、直る前の警告が出て紛らわしい)。
    if [[ -z $DOTFILES_ROOT ]]; then
      print -u2 "update-tools: DOTFILES_ROOT is not set; skipped the Antigravity setup"
      rc=1
    elif [[ -e ${DOTFILES_ROOT}/dotmine/.git ]]; then
      local agy_setup=${DOTFILES_ROOT}/dotmine/antigravity/setup.py
      if [[ ! -f $agy_setup ]]; then
        print -u2 "update-tools: $agy_setup not found (dotmine submodule may be outdated); skipped the Antigravity setup"
        rc=1
      else
        # 作業ディレクトリーの mise.toml や shim の自動導入に左右されないよう、mise の global latest -> $HOME 基準の mise which -> PATH の順で探す
        local -a agy_py_cands=()
        local mise_latest="${MISE_DATA_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/mise}/installs/python/latest/bin/python3"
        [[ -x $mise_latest ]] && agy_py_cands+=("$mise_latest")
        if (( $+commands[mise] )); then
          local from_mise
          from_mise=$(cd -q "$HOME" && mise which python3 2>/dev/null) || from_mise=""
          [[ -n $from_mise && -x $from_mise ]] && agy_py_cands+=("$from_mise")
        fi
        local from_path="${commands[python3]-}"
        if [[ -n $from_path && ${from_path:A} != /usr/bin/python3 ]]; then
          agy_py_cands+=("$from_path")
        fi
        local agy_py="" cand probe
        for cand in "${agy_py_cands[@]}"; do
          probe=$("$cand" -I -B -S -c 'import sys; print("ok") if sys.version_info >= (3, 10) else sys.exit(1)' 2>/dev/null) || continue
          if [[ $probe == ok ]]; then
            agy_py=$cand
            break
          fi
        done
        if [[ -z $agy_py ]]; then
          print -u2 "update-tools: mise python3 (3.10+) not found; skipped the Antigravity setup"
          rc=1
        else
          local agy_setup_rc=0
          "$agy_py" -I -B -S "$agy_setup" || agy_setup_rc=$?
          if (( agy_setup_rc != 0 )); then
            print -u2 "update-tools: dotmine/antigravity/setup.py reported problems (exit $agy_setup_rc; see stderr above)"
            rc=1
          fi
        fi
      fi
    fi

    # Antigravity の共有の設定の確認。~/.gemini/config の mcp_config.json と hooks.json は、~/.claude/hooks の実体と同じ
    # 共有の置き場にある実体への symlink で置く。クライアントの保存や agy mcp で実ファイルに置き換わったり、共有の置き場が
    # 見えなくなったり、別の場所を指すように張り替えられたりすると、Antigravity は共有の MCP の設定やフックなしで動き、
    # 何も知らせない (セッション開始のフックも hooks.json に登録されている) ので、ここで確かめる。
    # 共有の置き場は位置で照らす (置き場の名前をこのファイルに書かない): どちらも「~/.claude/hooks の実体の、親の親の下」にあり、
    # 2 つが同じフォルダーにそろっていること。両方とも同じ Drive の中の別のフォルダーへ張り替えられたときは気付けない。
    if (( $+commands[agy] )); then
      local agy_shared agy_root="" agy_hooks=$HOME/.claude/hooks
      [[ -L $agy_hooks ]] && agy_root=${agy_hooks:A:h:h}
      for agy_shared in mcp_config.json hooks.json; do
        local agy_link=$HOME/.gemini/config/$agy_shared
        if [[ ! -L $agy_link || ! -e $agy_link ]]; then
          print -u2 "update-tools: ~/.gemini/config/$agy_shared is missing or not a working symlink; Antigravity runs without the shared copy"
          rc=1
        elif [[ -n $agy_root && ${agy_link:A:h:h} != $agy_root ]]; then
          print -u2 "update-tools: ~/.gemini/config/$agy_shared points outside the shared folder (${agy_link:A}); Antigravity runs without the shared copy"
          rc=1
        fi
      done
      local agy_mcp=$HOME/.gemini/config/mcp_config.json agy_hooks_json=$HOME/.gemini/config/hooks.json
      if [[ -e $agy_mcp && -e $agy_hooks_json && ${agy_mcp:A:h} != ${agy_hooks_json:A:h} ]]; then
        print -u2 "update-tools: ~/.gemini/config/mcp_config.json and hooks.json point to different folders (${agy_mcp:A:h} / ${agy_hooks_json:A:h}); one of them was relinked"
        rc=1
      fi
    fi

    if (( rc != 0 )); then
      print -u2 "update-tools: finished with errors (exit $rc); check the messages above"
    fi
    return $rc
  } always {
    [[ -n $lock_fd ]] && zsystem flock -u "$lock_fd" 2>/dev/null
  }
)

# 名前で渡した cask を、壊れたものを直してから、アプリの版を確かめて upgrade する (update-tools と setup.sh が使う)。
# $1 は表示に使う呼び出し元の名前、残りは入れ済みの cask。setup.sh は /bin/zsh -f からこのファイルと fix-cask.zsh を source して呼ぶ。
_cask-upgrade-safely() {
  emulate -L zsh
  setopt extendedglob
  local caller=$1
  shift
  local rc=0 c fetch_rc=0
  # brew update は呼び出し元で済ませ (update-tools と setup.sh はどちらも呼ぶ前に流す)、ここからは自動更新を止める
  # (判定のスナップショットと upgrade のカタログをそろえるため)
  local -x HOMEBREW_NO_AUTO_UPDATE=1

  # fix-cask が戻せなかった退避先 (TERM・KILL・電源断で always が走らなかったもの、戻す先を brew が作りかけていたもの) を名指しする。
  # そのままだと退避した Caskroom と bin は誰からも案内されず、cask は入れ済みと見なされないか、コマンドが欠けたまま残る
  # 中身の無い退避先 (退避の前に止まったもの) は、戻すものが無いので黙って消す
  local -a leftovers
  leftovers=("$(brew --prefix)"/var/fix-cask-backup/*(N/))
  for c in "${leftovers[@]}"; do
    rmdir "$c" 2>/dev/null
  done
  leftovers=(${^leftovers}(N/))
  # 入れ直しは済んだのに消せなかった退避先 (名前が .reinstalled で終わるもの) は、戻すと新しく入れた状態を壊すので、消すように案内する
  local -a stale
  stale=(${(M)leftovers:#*.reinstalled})
  leftovers=(${leftovers:#*.reinstalled})
  if (( ${#stale} )); then
    print -u2 -r -- "$caller: fix-cask reinstalled these casks but could not remove the old copies it had moved aside (delete them; do not move them back): ${stale[*]}"
    rc=1
  fi
  if (( ${#leftovers} )); then
    print -u2 -r -- "$caller: fix-cask left items it did not put back (compare them with the current Caskroom and bin, and move them back by hand): ${leftovers[*]}"
    rc=1
  fi

  # 自己更新で brew の symlink を実ファイルに潰す cask (antigravity-cli 等) を upgrade の前に直す。
  # 潰れたまま upgrade すると旧版の削除後に新版のリンクで衝突して落ち、Caskroom が
  # .metadata しか残っていない状態になって以後 "Cask ... is not installed" になる。
  # fix-cask は正常な cask には何もしないので、リストごと通して漏れを防ぐ。
  # fix-cask が直せなかった cask は upgrade に回さない (bin に実ファイルが残ったまま upgrade すると、旧版を消した後の
  # リンクの段で落ち、Caskroom に .metadata しか残らなくなるため)。止められた (130) ときは、ここで止める
  # 直せなかった・読めなかった cask は、呼び出し元 (setup.sh の消えたものの入れ直し) も外せるよう _CASK_UNFIXED に残す
  typeset -ga _CASK_UNFIXED=()
  local fix_rc
  local -a upgradable unfixed unknown
  for c in "$@"; do
    fix_rc=0
    fix-cask "$c" || fix_rc=$?
    if (( fix_rc == 130 )); then
      print -u2 "$caller: interrupted"
      return 130
    elif (( fix_rc == 2 )); then
      unknown+=("$c")
      rc=1
    elif (( fix_rc != 0 )); then
      unfixed+=("$c")
      rc=1
    else
      upgradable+=("$c")
    fi
  done
  _CASK_UNFIXED=("${unfixed[@]}" "${unknown[@]}")
  (( ${#unknown} )) && print -u2 -r -- "$caller: brew info failed (not upgraded): ${unknown[*]}"
  (( ${#unfixed} )) && print -u2 -r -- "$caller: fix-cask could not repair (not upgraded; see the fix-cask output above): ${unfixed[*]}"
  (( ${#upgradable} )) || return $rc
  set -- "${upgradable[@]}"

  # 自己更新で cask の最新版に追いついたアプリは upgrade から外す (外さないと同じ版か古い版で上書きされる。名前を指定した
  # brew upgrade は、pkg で入る cask などではアプリの版を見ずに入れ直す)。
  # 先頭側の cask 更新に数分かかる間に後続アプリが自己更新する TOCTOU を狭めるため、
  # brew info の取得だけ最初に 1 回済ませ、更新が必要な cask ごとに upgrade 直前で Info.plist を読み直す。
  # brew upgrade が sudo パスワード等を端末から読めるよう、stdin をリダイレクトせず配列ループで回す。
  # 判定の取得そのものが失敗した回は cask の upgrade ごと飛ばし、終了コードにも載せる。
  # brew info は 1 つでも読めない cask (tap から消えたもの等) があると全体が失敗するので、そのときは 1 件ずつ取り直し、
  # 読めない cask だけを飛ばす
  _cask-app-ahead-foreach "$caller" _update-tools-upgrade-cask "$@" || fetch_rc=$?
  # brew upgrade が止められた (130) ときは、残りの cask へ進まずに止める
  (( fetch_rc == 130 )) && return 130
  # jq が無いときは取り直しても読めないので、cask の数だけ流し直さずにまとめて飛ばす
  if (( fetch_rc == 2 && $# > 1 )) && (( $+commands[jq] )); then
    print -u2 "$caller: could not read the casks at once; retrying one by one"
    local one_rc
    for c in "$@"; do
      one_rc=0
      _cask-app-ahead-foreach "$caller" _update-tools-upgrade-cask "$c" || one_rc=$?
      (( one_rc == 130 )) && return 130
      if (( one_rc == 2 )); then
        print -u2 -r -- "$caller: could not compare app versions with cask '$c'; skipped brew upgrade --cask"
        rc=1
      elif (( one_rc != 0 )); then
        rc=1
      fi
    done
  elif (( fetch_rc == 2 )); then
    print -u2 "$caller: could not compare app versions with the casks; skipped brew upgrade --cask"
    rc=1
  elif (( fetch_rc != 0 )); then
    rc=1
  fi
  return $rc
}

# brew info の artifacts から .app の場所を取れない cask (pkg だけを持つもの) の、アプリの場所 (_cask-app-ahead-check が使う)。
# 載っていない cask は版を確かめられないので brew に任せる (pkg の cask は upgrade で自己更新したアプリを古い版に戻しうる)
typeset -gA _CASK_APP_FALLBACK=(
  google-drive '/Applications/Google Drive.app'
)
# 短い版 (CFBundleShortVersionString) が cask の版より桁が少ないか括弧でビルド番号を足した書き方で、cask と同じ書き方の版を
# CFBundleVersion に持つ cask (google-drive は短い版 134.0・CFBundleVersion 134.0.1、zoom は短い版「7.2.5 (90525)」・
# CFBundleVersion 7.2.5.90525)。名指ししたものだけにする (CFBundleVersion の最後の桁にビルド通番を持つアプリで、新しいと取り違えないため)
typeset -gA _CASK_USE_BUNDLE_VERSION=(
  google-drive 1
  zoom 1
)

# 入れ済みの cask の INSTALL_RECEIPT.json から、入れたときの app artifact の場所を出す (無ければ空。内部用)。
# brew info の artifacts は今のカタログの定義なので、cask がアプリの名前や場所を変えた後は、ディスクにある入れ済みのアプリと
# 食い違う。版の確かめと消えたアプリの判定は、入れ済みの場所を先に見る (brew upgrade と brew reinstall は入れ済みの定義で
# 古いアプリを消すので、新しい名前の場所だけを見ると、自己更新したアプリを無いと取り違えて古い版で置き換えるため)
# 相対パスの app は、入れたときの appdir (.metadata/config.json の explicit・env・default の順。無ければ /Applications) の下として解決する。
# INSTALL_RECEIPT.json が無ければ 1 を返す (入れたときの場所を確かめられないことを、呼び出し元が見分けるため)
_cask-installed-app() {
  emulate -L zsh
  local token=$1 metadata app appdir
  metadata="$(brew --caskroom 2>/dev/null)/$token/.metadata"
  [[ -f $metadata/INSTALL_RECEIPT.json ]] || return 1
  appdir=$(jq -r '.explicit.appdir // .env.appdir // .default.appdir // empty' "$metadata/config.json" 2>/dev/null)
  [[ -n $appdir ]] || appdir=/Applications
  app=$(jq -r --arg appdir "${appdir%/}" '[ .uninstall_artifacts[]? | objects | select(.app) | .app
      | (if (.[1] | type) == "object" and .[1].target then .[1].target else .[0] end) | strings
      | if startswith("/") or startswith("~") then . else $appdir + "/" + . end ] | .[0] // ""' "$metadata/INSTALL_RECEIPT.json" 2>/dev/null) || return 0
  print -r -- "${app/#\~\//$HOME/}"
}

# 入れ済みの cask のうち、アプリ (app artifact か _CASK_APP_FALLBACK の場所) が無いものを brew reinstall する (setup.sh が使う。
# 内部用)。setup.sh が新しく足した振る舞い (以前の setup.sh の brew install --force は、入れ済みで outdated な cask を版を見ずに
# upgrade するだけで、最新の入れ済みの cask は入れ直さなかった)。
# アプリが無ければ版を比べる相手が無いので、入れ直しても自己更新したアプリを古い版で上書きすることはない。
# - 今のカタログの場所に無くても、入れたときの場所 (_cask-installed-app) にアプリがあれば入れ直さない (cask がアプリの名前を
#   変えただけで、入れ直すと自己更新したアプリを古い版で置き換えるため)。INSTALL_RECEIPT.json が無く入れたときの場所を
#   確かめられない cask も、同じ理由で入れ直さずに知らせる
# - uninstall の delete から取った場所は使わない (消す候補の一覧で、旧名や入らない場所を含みうるので、外れると毎回入れ直すため)
# - bin の配置先 (binary / command_wrapper) が無いか壊れているだけのものは、知らせるだけにする。アプリがあれば自己更新した
#   アプリを古い版に戻しうるし、app の無い CLI の cask も Caskroom の中の本体を自分で更新するもの (gcloud-cli の components 等) は
#   入れ直すと更新や追加が消えるため
_cask-reinstall-missing-apps() {
  emulate -L zsh
  local caller=$1
  shift
  (( $# )) || return 0
  local -x HOMEBREW_NO_AUTO_UPDATE=1
  local info raw rc=0 i token app t missing_bin installed_app reinstall_rc reinstalled
  local -a fields targets

  # brew info は 1 つでも読めない cask があると全体が失敗するので、そのときは 1 件ずつ読み直し、読めない cask だけを飛ばす
  if ! info=$(brew info --json=v2 --cask -- "$@" 2>/dev/null); then
    if (( $# > 1 )); then
      local one_rc
      for t in "$@"; do
        one_rc=0
        _cask-reinstall-missing-apps "$caller" "$t" || one_rc=$?
        (( one_rc == 130 )) && return 130
        (( one_rc != 0 )) && rc=1
      done
      return $rc
    fi
    print -u2 -r -- "$caller: brew info failed for '$1'; skipped checking for missing apps"
    return 1
  fi

  # 1 cask あたり token / app artifact の場所 / bin の配置先 (改行区切り) の 3 つを NUL 区切りで出す
  if ! raw=$(printf '%s' "$info" | jq -j '.casks[] | select(.installed != null)
      | [.token,
         ('"$_CASK_JQ_APP_ARTIFACT"' | .[0] // ""),
         ([.artifacts[] | objects | select(.binary or .command_wrapper) | .target // empty] | join("\n"))]
      | map(tostring + "\u0000") | add'); then
    print -u2 -r -- "$caller: jq failed to read the brew info output; skipped checking for missing apps"
    return 1
  fi

  # cask ごとに、アプリが無ければ入れ直し、bin だけが欠けていれば知らせる
  fields=("${(@0)raw}")
  for (( i = 1; i + 2 <= ${#fields}; i += 3 )); do
    token=${fields[i]} app=${fields[i+1]}
    targets=("${(@f)fields[i+2]}")
    targets=(${targets:#})
    [[ -n $app ]] || app=${_CASK_APP_FALLBACK[$token]-}
    app=${app/#\~\//$HOME/}
    missing_bin=""
    for t in "${targets[@]}"; do
      # 無いか、壊れた symlink (-e は symlink の先を見る)
      if [[ ! -e $t ]]; then
        missing_bin=$t
        break
      fi
    done
    reinstalled=0
    if [[ -n $app && ! -e $app ]]; then
      if ! installed_app=$(_cask-installed-app "$token"); then
        print -u2 -r -- "$caller: $token: $app is missing, but the cask has no install receipt to show where its app was installed; not reinstalling (it could replace a self-updated app under another name). Check it and run brew reinstall --cask $token if needed"
        rc=1
      elif [[ -n $installed_app && -e $installed_app ]]; then
        print -r -- "$caller: $token: the app is installed at $installed_app (the cask now names $app); not reinstalling"
      else
        print -r -- "$caller: $token: $app is missing; reinstalling"
        reinstalled=1
        reinstall_rc=0
        brew reinstall --yes --cask -- "$token" || reinstall_rc=$?
        # 止められた (130) ときは、残りの cask を回さずに止める
        (( reinstall_rc == 130 )) && return 130
        (( reinstall_rc != 0 )) && rc=1
      fi
    fi
    # bin の欠けは、入れ直さなかった cask ならアプリの有無によらず知らせる
    if (( ! reinstalled )) && [[ -n $missing_bin ]]; then
      print -u2 -r -- "$caller: $token: $missing_bin is missing or a broken link; not reinstalling (it could roll back a self-updated app or remove its own updates). Check it and run brew reinstall --cask $token if needed"
      rc=1
    fi
  done
  return $rc
}

# brew info の cask 1 件から、アプリの場所を取る jq の式。_CASK_JQ_APP_ARTIFACT は app artifact だけ (Homebrew が解決済みの target を
# 優先し、無ければ app 定義。_cask-reinstall-missing-apps が使う)、_CASK_JQ_APP はさらに uninstall の delete にある .app も見る
# (版を確かめる _cask-app-ahead-fetch が使う。外れても brew に任せるだけで済むため)
typeset -g _CASK_JQ_APP_ARTIFACT='[ .artifacts[] | objects | select(.app)
         | (.target // (.app
            | (if (.[1] | type) == "object" and .[1].target then .[1].target else .[0] end)
            | if startswith("/") or startswith("~") then . else "/Applications/" + . end)) ]'
typeset -g _CASK_JQ_APP='('"$_CASK_JQ_APP_ARTIFACT"'
       + [ .artifacts[] | objects | .uninstall | arrays | .[] | objects | .delete // empty
         | (if type == "array" then .[] else . end)
         | strings | select(endswith(".app")) ]
       | .[0] // "")'

# brew info から更新判定に必要な cask 情報を NUL 区切り (1 cask あたり 6 フィールド) で抽出する (内部用)
# 出力は status / names / full_token / installed_base / latest / app の各末尾に \0 を付けた列。
# 改行や制御文字を含むメタデータによる行注入・列ずれと、空白区切りによる空フィールドの潰れをまとめて防ぐ。
# .app を持たない CLI 専用 cask でも outdated を落とさないよう、app が無いときは空文字を出す。
_cask-app-ahead-fetch() {
  emulate -L zsh
  local caller=$1
  shift
  if (( $# == 0 )); then
    print -u2 -r -- "usage: $caller <cask>..."
    return 1
  fi
  local info
  if ! info=$(brew info --json=v2 --cask -- "$@"); then
    print -u2 -r -- "$caller: brew info failed"
    return 1
  fi
  if ! printf '%s' "$info" | jq -j '
    .casks[]
    | (if .installed == null then "missing"
       elif .installed != .version then "outdated"
       elif .version == "latest" then "latest"
       else empty end) as $status
    | ([.token] + (([.full_token] + (.old_tokens // [])) - [.token]) | join(",")) as $names
    | ((.installed // "") | split(",")[0]) as $installed_base
    | ((.version // "") | split(",")[0]) as $latest
    | '"$_CASK_JQ_APP"' as $app
    | [$status, $names, .full_token, $installed_base, $latest, $app]
    | map(tostring + "\u0000") | add'; then
    print -u2 -r -- "$caller: jq failed to read the brew info output"
    return 1
  fi
  return 0
}

# _cask-app-ahead-fetch の NUL 区切りストリームを検証し、1 cask ごとに callback を呼ぶ (内部用)
# fetch またはストリーム形式の失敗は 2、callback が止められたら 130、1 件でも失敗したら 1、全件成功なら 0 を返す。
_cask-app-ahead-foreach() {
  emulate -L zsh
  local caller=$1 callback=$2
  shift 2
  local raw
  raw=$(_cask-app-ahead-fetch "$caller" "$@") || return 2
  [[ -n $raw ]] || return 0

  local -a fields=("${(@0)raw}")
  if (( ${#fields} < 7 || (${#fields} - 1) % 6 != 0 )) || [[ -n ${fields[-1]} ]]; then
    print -u2 -r -- "$caller: malformed cask metadata stream"
    return 2
  fi

  # callback が止められた (130) ときは、残りの cask を回さずに 130 を返す (brew は Ctrl-C を受けても 130 で普通に終わるため)
  local i cb_rc=0 one_rc
  for (( i = 1; i + 5 <= ${#fields}; i += 6 )); do
    one_rc=0
    "$callback" "$caller" \
      "${fields[i]}" "${fields[i+1]}" "${fields[i+2]}" \
      "${fields[i+3]}" "${fields[i+4]}" "${fields[i+5]}" || one_rc=$?
    (( one_rc == 130 )) && return 130
    (( one_rc != 0 )) && cb_rc=1
  done
  return $cb_rc
}

# cask 1 件分の更新処理 (_cask-upgrade-safely から呼ぶ。update-tools と setup.sh が使う。内部用)
_update-tools-upgrade-cask() {
  emulate -L zsh
  local caller=$1 cask_status=$2 names=$3 full_token=$4 installed_base=$5 latest=$6 app=$7
  local current
  case "$cask_status" in
    missing)
      print -u2 -r -- "$caller: cask '${names%%,*}' is not installed"
      return 1
      ;;
    latest)
      brew upgrade --yes --cask -- "$full_token"
      ;;
    outdated)
      if current=$(_cask-app-ahead-check "$caller" "${names%%,*}" "$installed_base" "$latest" "$app"); then
        print -r -- "$caller: skip ${names%%,*} (app $current is already at or ahead of cask $latest)"
        return 0
      else
        brew upgrade --yes --cask -- "$full_token"
      fi
      ;;
    *)
      print -u2 -r -- "$caller: unexpected cask status '$cask_status' for '${names%%,*}'"
      return 1
      ;;
  esac
}

# ドット区切りの非負整数列 2 つを全桁 10 進で比較し、REPLY に 1 ($1 > $2) / 0 ($1 == $2) / -1 ($1 < $2) を入れる (内部用)
# 各桁の先頭 0 を除いた桁数で比べ、同じ桁数なら [[ > ]] (zsh ではロケールに依らず ASCII 順) で比べることで、
# 0 埋めの 10 進比較 (2.11.09 > 2.11.0 等) と 64 ビット整数を超える桁の比較を両立する。
_cask-app-ahead-cmp() {
  emulate -L zsh
  setopt extendedglob
  local -a a_parts=(${(s:.:)1}) b_parts=(${(s:.:)2})
  local max_len=$(( ${#a_parts} > ${#b_parts} ? ${#a_parts} : ${#b_parts} ))
  local i a_part b_part
  for (( i = 1; i <= max_len; i++ )); do
    a_part=${${a_parts[i]:-0}##0#}
    b_part=${${b_parts[i]:-0}##0#}
    a_part=${a_part:-0}
    b_part=${b_part:-0}
    if (( ${#a_part} != ${#b_part} )); then
      (( ${#a_part} > ${#b_part} )) && REPLY=1 || REPLY=-1
      return 0
    elif [[ $a_part != $b_part ]]; then
      [[ $a_part > $b_part ]] && REPLY=1 || REPLY=-1
      return 0
    fi
  done
  REPLY=0
  return 0
}

# 1 件の outdated cask について、現時点のアプリ本体が cask の版に追いついている・追い越しているか判定する (内部用)
# 追いついている場合はアプリの版を stdout に出して 0 を返す。upgrade すべき・判定不能なら 1 を返す。
_cask-app-ahead-check() {
  emulate -L zsh
  setopt extendedglob
  local caller=$1 name=$2 installed_base=$3 latest=$4 app=$5
  # _cask-app-ahead-cmp の結果を受ける。ここで 1 回だけ宣言する (宣言済みの変数に local を重ねると、zsh は値を標準出力に出し、
  # この関数が標準出力で返すアプリの版に混ざるため)
  local REPLY
  # 入れたときの場所にアプリがあれば、そちらの版を見る (今のカタログの場所は、cask がアプリの名前を変えた後は食い違うため)。
  # .app の場所を brew info から取れない cask は対応表で補う。それでも無い CLI 専用 cask は判定対象外として brew に任せる
  local installed_app
  installed_app=$(_cask-installed-app "$name")
  [[ -n $installed_app && -e $installed_app ]] && app=$installed_app
  [[ -n $app ]] || app=${_CASK_APP_FALLBACK[$name]-}
  [[ -n $app ]] || return 1

  # uninstall の delete や target は ~/ 始まりで書かれることがある
  local plist="${app/#\~\//$HOME/}/Contents/Info.plist"
  if [[ ! -f $plist ]]; then
    print -u2 -r -- "$caller: $name: $plist not found; left to brew"
    return 1
  fi
  local current
  if ! current=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist" 2>/dev/null) || [[ -z ${current//[[:space:]]/} ]]; then
    print -u2 -r -- "$caller: $name: CFBundleShortVersionString not found in $plist; left to brew"
    return 1
  fi
  # _CASK_USE_BUNDLE_VERSION に載せた cask は、短い版の数の部分 (134.0、「7.2.5 (90525)」なら 7.2.5) が cask の版より桁が少なく、
  # CFBundleVersion がその数の部分から始まって cask と同じ桁数 (134.0.1、7.2.5.90525) のとき、CFBundleVersion で比べる
  # (短い版のままだと、同じ版の中の更新で古いと取り違えるか、括弧を含むので比べられないため)
  local cmp=$current bundle short=$current
  local -a match mbegin mend latest_parts app_parts bundle_parts
  latest_parts=("${(@s:.:)latest}")
  [[ $current == (#b)(<->(.<->)#)\ \(<->\) ]] && short=${match[1]}
  if (( ${+_CASK_USE_BUNDLE_VERSION[$name]} )) && [[ $short == <->(.<->)# ]]; then
    app_parts=("${(@s:.:)short}")
    if (( ${#app_parts} < ${#latest_parts} )) &&
      bundle=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$plist" 2>/dev/null) &&
      [[ $bundle == <->(.<->)# && $bundle == "$short".* ]]; then
      bundle_parts=("${(@s:.:)bundle}")
      if (( ${#bundle_parts} == ${#latest_parts} )); then
        cmp=$bundle
        # 表示には比べた値も添える (短い版だけだと、cask の版より古く見える行になるため)
        current="$current ($bundle)"
      fi
    fi
  fi
  if [[ $cmp != <->(.<->)# || $latest != <->(.<->)# ]]; then
    print -u2 -r -- "$caller: $name: non-numeric version ($current / $latest); left to brew"
    return 1
  fi

  _cask-app-ahead-cmp "$cmp" "$latest"
  (( REPLY < 0 )) && return 1
  # installed と version のカンマ前が同じ場合 (例: 4.99.0,245800 -> 4.99.0,245822) はカンマ以降のビルド番号だけの更新。
  # アプリが同じ版のまま (current == latest) なら自己更新していない旧ビルドの可能性があるため skip せず brew に任せる。
  # アプリが先の版へ自己更新済み (current > latest) なら引き続き skip して巻き戻しを防ぐ。
  if (( REPLY == 0 )) && [[ $installed_base == <->(.<->)# ]]; then
    _cask-app-ahead-cmp "$installed_base" "$latest"
    (( REPLY == 0 )) && return 1
  fi

  print -r -- "$current"
  return 0
}

# cask-app-ahead の 1 件分の出力処理 (内部用)
_cask-app-ahead-print() {
  emulate -L zsh
  local caller=$1 cask_status=$2 names=$3 full_token=$4 installed_base=$5 latest=$6 app=$7
  [[ $cask_status == outdated ]] || return 0
  local current
  if current=$(_cask-app-ahead-check "$caller" "${names%%,*}" "$installed_base" "$latest" "$app"); then
    print -r -- "$names"$'\t'"$current"$'\t'"$latest"
  fi
  return 0
}

# 自己更新でアプリ本体が cask の最新版に追いついている・追い越している cask を列挙する
# brew は auto_updates な cask の新旧を Caskroom に記録した版 (brew で最後に入れた版) と cask の版だけで判定し、
# /Applications のアプリが自分で上がった版を見ない。名前を指定した upgrade は greedy 扱いなので、記録が古いだけで
# cask の版 (= アプリより古いことがある) で上書きされる。onedrive は自己更新した 26.204 が 26.198 に戻され、
# 新しい版が移行した同期 DB を読めずに起動しなくなった (2026-11-13 に発生)。
# アプリの CFBundleShortVersionString と cask の版 (カンマより前) をドット区切りの各桁で 10 進数値として比べる。片方にしか無い桁は 0 とみなす。
# 桁数の違う版で、アプリ側に無い桁を「同じ」とみなすと、pycharm の 2026.3 → 2026.3.1 や 2026.3 → 2026.3.0.2 のような前に進む upgrade まで止まる。
# zsh の is-at-least は比較対象の末尾に 0 を 1 桁しか補わないため、アプリ側が 2 桁以上短く、アプリ側に無い最初の桁が 0 のとき (2026.3 と 2026.3.0.2 など)、
# 残りの桁を見ずに追いついていると誤判定する。そのため is-at-least を使わず全桁を自前で比べる。
# 0 とみなす代わりに、アプリの版が build の桁を持たない cask では build の違いを見分けられない。onedrive はアプリが 26.204.1019、
# cask が 26.204.1019.0007 のように cask だけが build の桁を持つので、cask が同じ版に追いつくと同じ版の入れ直しになり、
# アプリが同じ版の新しい build (例: .0009) に上がっていたときは古い build へ戻る。版そのものの巻き戻し (26.204 → 26.198) は防げる。
# また installed と version のカンマ前が同じリビルド (例: 4.99.0,245800 → 4.99.0,245822) では、アプリが同じ版 (4.99.0) のときは
# ホットフィックスの取りこぼしを防ぐため skip せず brew に任せ、アプリが先の版へ進んでいるときだけ skip する。
# 数字とドット以外を含む版 (8.0.47.CE 等) は判定せず stderr へ知らせて brew の判定に任せる (version :latest は別経路で brew に渡す)。
# ただし _CASK_USE_BUNDLE_VERSION に載せた cask は、短い版が桁の少ない版 (134.0) や括弧でビルド番号を足した版 (7.2.5 (90525)) でも、
# CFBundleVersion が cask と同じ書き方 (134.0.1、7.2.5.90525) なら、そちらで比べる (表示はアプリの元の文字列に比べた値を添える)。
# アプリの場所は、入れたときの場所 (INSTALL_RECEIPT.json) にあればそれを使い、無ければ Homebrew が解決済みの app artifact の target、
# app 定義、pkg の cask として uninstall の delete にある .app の順に取り、それも無ければ _CASK_APP_FALLBACK の表で補う。.app が複数ある cask は最初の 1 つだけを見る。
# 場所を解決したのにアプリが無い・CFBundleShortVersionString を読めない・版が数値でないときは、判定せずに stderr へ知らせる。
# 見るのは brew が upgrade の対象にする cask (Caskroom の記録が cask の版と違うもの) だけにする。
# 記録が最新の cask は upgrade されないので、外す必要も知らせる必要もない。外した cask は Caskroom の記録が古いまま残るので、
# cask がアプリに追いつくまで、update-tools (と setup.sh の入れ済みの cask の更新) を流すたびに skip の行が出る。
#
# usage: cask-app-ahead <cask>...
#   追いついている cask を「cask の名前<TAB>アプリの版<TAB>cask の版」で 1 行ずつ出す。cask の名前は正式な token を先頭に、
#   tap 付きの名前と改名前の名前をカンマ区切りで続ける (渡された名前が正式な token とは限らないため)。
#   brew info か jq が失敗して判定できないときは 1 を返す (呼び出し側が、判定なしに upgrade へ進まないため)
cask-app-ahead() {
  emulate -L zsh
  _cask-app-ahead-foreach cask-app-ahead _cask-app-ahead-print "$@" || return 1
  return 0
}
