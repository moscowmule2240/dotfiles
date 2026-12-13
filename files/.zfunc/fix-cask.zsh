#!/usr/bin/env zsh

# 自己更新するアプリに壊された brew cask を検知して入れ直す
# antigravity-cli のように auto_updates で自分のバイナリを直接書き換える cask は、
# brew が $(brew --prefix)/bin に張った symlink を実ファイルで上書きしてしまう。
# その状態で brew upgrade すると旧版の Caskroom を消した後、新版の symlink を張る段で
# 「already a Binary」で衝突して落ち、Caskroom に .metadata しか残らない状態になる。
# そうなると brew list には出るのに brew info は Not installed と言い、以後の
# upgrade は "Cask ... is not installed" で通らない (2026-09-13 に antigravity-cli で発生)。
# .app を丸ごと管理する cask (typeless 等) は自己更新しても symlink 構造が崩れないので
# この問題は起きない。binary / command_wrapper artifact を持つ cask だけが対象。
# command_wrapper artifact (環境変数を足して本体を exec するラッパー) も同じ扱いにする。brew は
# ラッパーを Caskroom の中に生成し、bin にはそこへの symlink を張るので、壊れ方も検知方法も binary と同じ。
# antigravity-cli は binary から command_wrapper に移ったため、binary だけを見ていると検知をすり抜け、
# 自己更新が残した実ファイルとの衝突で install が「already a Command Wrapper」で落ちる (2026-11-16 に発生)。
#
# 検知するのは次の 2 つ。どちらかに該当すれば Caskroom と bin の該当するものを退避して brew install し、失敗したら戻す。
#   (a) Caskroom/<cask> に .metadata しか無い          … upgrade が途中で落ちた後の状態
#   (b) bin に張った symlink が実ファイルになっている  … 自己更新に潰された、upgrade が落ちる前の状態
# (b) の段階で直せば upgrade が壊れないので、update-tools と setup.sh が upgrade の前にリストごと通す (_cask-upgrade-safely)。
# 正常な cask には何もせず、出力もしない (リストで回したときに埋もれないため)。
# binary / command_wrapper artifact を持たない cask は (a) だけ見る。
#
# usage: fix-cask [-n] <cask>
#   -n  検知結果だけ表示して、退避も install もしない
fix-cask() {
  # 直に呼ばれたときも、呼び出し元のシェルのオプション (KSH_ARRAYS・SH_WORD_SPLIT 等) に左右されないようにする
  emulate -L zsh
  local dry_run=0
  if [ "$1" = "-n" ]; then dry_run=1; shift; fi
  if [ $# -eq 0 ]; then
    echo "usage: fix-cask [-n] <cask>" >&2
    return 1
  fi
  local cask=$1
  local info
  if ! info=$(brew info --cask "$cask" --json=v2 2>/dev/null); then
    echo "fix-cask: cask '$cask' の brew info を読めない (Homebrew に無いか、一時的な失敗)" >&2
    # 直せなかった (1) と分けるため 2 を返す
    return 2
  fi

  local prefix caskroom b jq_out t
  local -a binaries tokens
  prefix=$(brew --prefix)
  # Caskroom と退避先のパスは、brew info の token で組み立てる (tap 付きの名前 homebrew/cask/foo を渡されたときのため)。
  # 旧 token のまま入っている cask は Caskroom も旧 token の名前なので、token と旧 token のうち Caskroom があるものを使う
  # (渡された名前だけで探すと Caskroom を見落とし、bin だけを退避した後の brew install が入れ済みとして何もしない)
  if jq_out=$(printf '%s' "$info" | jq -r '.casks[0] | .token, (.old_tokens // [])[]' 2>/dev/null); then
    tokens=("${(@f)jq_out}")
    tokens=(${tokens:#})
  fi
  (( ${#tokens} )) || tokens=("${cask##*/}")
  local token=${tokens[1]}
  caskroom="$prefix/Caskroom/$token"
  for t in "${tokens[@]}"; do
    if [ -d "$prefix/Caskroom/$t" ]; then
      caskroom="$prefix/Caskroom/$t"
      break
    fi
  done
  # binary / command_wrapper artifact の配置先 (brew が絶対パスで計算済み)。複数持つ cask (android-platform-tools 等) は
  # 1 行に 1 つずつ出るので、行ごとに配列へ入れる。無い cask は空になる。jq が失敗したら (b) だけを飛ばして知らせ、
  # jq の要らない (a) は続けて見る
  if ! jq_out=$(printf '%s' "$info" | jq -r '.casks[0].artifacts[] | objects | select(.binary or .command_wrapper) | .target // empty'); then
    echo "fix-cask: brew info の出力を jq で読めないので、bin のリンクの確かめを飛ばす ($cask)" >&2
    jq_out=""
  fi
  binaries=("${(@f)jq_out}")
  binaries=(${binaries:#})

  local -a reasons
  # (a) Caskroom に .metadata しか残っていない
  if [ -d "$caskroom" ]; then
    local -a entries
    entries=("$caskroom"/*(ND))
    entries=(${entries:#*/.metadata})
    [ ${#entries} -eq 0 ] && reasons+=("Caskroom に .metadata しか残っていない: $caskroom")
  fi
  # (b) brew が張った symlink が実ファイルに置き換わっている。入れ済み (Caskroom がある) の cask だけを見る
  # (入れていない cask の配置先に別の手段で置いたファイルがあるだけで、入れ直し = 新しく入れることに進まないため)
  if [ -d "$caskroom" ]; then
    for b in "${binaries[@]}"; do
      if [ -e "$b" ] && [ ! -L "$b" ]; then
        reasons+=("bin のリンクが symlink ではなく実ファイル: $b")
      fi
    done
  fi

  [ ${#reasons} -eq 0 ] && return 0

  if [ $dry_run -eq 1 ]; then
    echo "fix-cask: $cask を入れ直す必要がある (dry-run、何もしない)"
  else
    echo "fix-cask: $cask を入れ直す"
  fi
  local r; for r in $reasons; do echo "  - $r"; done
  [ $dry_run -eq 1 ] && return 0

  # Caskroom と bin の該当するものは消さずに退避し、入れ直しが失敗・中断したら戻す (戻さないと cask が brew の管理から外れ、
  # コマンドも消えたままになる)。退避先は Caskroom の外に置く (Caskroom の直下にあると brew が cask として扱うため)。
  # 同じファイルシステムの中で mv するため、brew の prefix の下に置く
  # bin の配置先は、自己更新が置いた実ファイル (symlink でないもの) だけを退避する (残すと brew install が「already a Binary」/
  # 「already a Command Wrapper」で落ちる)。symlink は動かさない。--adopt の brew install は、壊れた symlink と Caskroom を指す
  # symlink を置き換え、source を指すものはリンク済み、formula を指すものは formula のものとして扱うので、退避は要らない。
  # 動かすと、brew が sudo で張った場所 (/usr/local/bin 等) ではユーザーの権限の mv が失敗して、入れ直しに進めなくなる
  local -a to_move moved_src moved_dst
  for b in "${binaries[@]}"; do
    if [ -e "$b" ] && [ ! -L "$b" ]; then
      to_move+=("$b")
    fi
  done

  local ok=0 move_failed=0 dst interrupted=0 caskroom_moved=0 bin_moved=0 install_tried=0 not_recreated=0
  local -a install_opts
  # 非対話の zsh は SIGINT で always を走らせずに終わるので、この関数の中だけ受け止めて (localtraps で抜けたら元に戻す)、
  # 止められたら失敗として退避したものを戻す。brew は同じ端末のプロセスグループで SIGINT を受けて終わる。
  # 退避先を作る前に張る (作った直後に止められて、空の退避先が残らないため)。
  # TERM と QUIT は受け止めない (対話シェルから直に流したとき、関数を抜けて trap を外すと、zsh が無視していたこれらが
  # 既定の動き (終了) に戻ってしまうため)。TERM や KILL で止まったときに残る退避先は、_cask-upgrade-safely が次の回に名指しする
  setopt localoptions localtraps
  trap 'interrupted=1' INT HUP
  local backup_root="$prefix/var/fix-cask-backup" backup
  if ! mkdir -p "$backup_root" || ! backup=$(mktemp -d "$backup_root/$token.XXXXXX"); then
    echo "fix-cask: 退避先を作れない ($backup_root)" >&2
    (( interrupted )) && return 130
    return 1
  fi
  {
    if [ -d "$caskroom" ] && (( ! interrupted )); then
      if mv "$caskroom" "$backup/caskroom"; then
        caskroom_moved=1
      else
        echo "fix-cask: $caskroom を退避できない" >&2
        move_failed=1
      fi
    fi
    if (( ! move_failed && ! interrupted )); then
      for b in "${to_move[@]}"; do
        dst="$backup/bin.$(( ${#moved_src} + 1 ))"
        # mv が rename を終えた直後に止められても戻せるよう、先に組を記録する (戻すかどうかは退避先にあるかで決める)
        moved_src+=("$b")
        moved_dst+=("$dst")
        if mv "$b" "$dst"; then
          bin_moved=1
        else
          echo "fix-cask: $b を退避できない" >&2
          move_failed=1
          break
        fi
      done
    fi
    # Caskroom と一緒に動いた .metadata/config.json の、入れたときの置き場 (HOMEBREW_CASK_OPTS から来た env と、オプションで
    # 明示した explicit。後者を優先する) を --appdir 等として入れ直しにも渡す (Caskroom が無い状態の brew install は新しく入れる扱いで、
    # 今の環境変数と既定値で入るので、渡さないと既定の /Applications 等へ入れ、元の置き場のアプリが brew の管理から外れたまま残るため)
    if (( caskroom_moved )) && [ -f "$backup/caskroom/.metadata/config.json" ]; then
      install_opts=("${(@f)$(jq -r '(.env // {}) + (.explicit // {}) | to_entries[]
          | select((.key | endswith("dir")) and (.value | type) == "string")
          | "--" + (.key | gsub("_"; "-")) + "=" + .value' "$backup/caskroom/.metadata/config.json" 2>/dev/null)}")
      install_opts=(${install_opts:#})
    fi
    # 退避しきれないまま入れ直すと必ず失敗し、pkg の cask では installer が先に走るので、入れ直しに進まない。
    # 依存を伴う cask で ask mode の確認を求めて止まらないよう --yes を付ける。
    # Caskroom を退避しても /Applications のアプリは残るので、--adopt で取り込む (同じものか、auto_updates の cask なら版を比べずに
    # 取り込む)。取り込めないときは --force で置き換えずに失敗させる。自己更新したアプリを cask の古い版で上書きしないため。
    # pkg の cask は --adopt が効かず installer がそのまま入れ直すので、自己更新したアプリが古い版に戻りうる (以前の素の install と同じ)
    # HOMEBREW_NO_INSTALL_UPGRADE は、Caskroom を見落として入れ済みと判断されたときに、版を確かめずに upgrade させないため
    # 退避の途中で止められたら入れ直しに進まない。入れ直しが成功した後に届いた中断は、成功として扱う
    if (( ! move_failed && ! interrupted )); then
      install_tried=1
      if HOMEBREW_NO_INSTALL_UPGRADE=1 brew install --yes --cask --adopt "${install_opts[@]}" -- "$cask"; then
        ok=1
      fi
    fi
  } always {
    local i
    # brew install が通っても、退避した bin が作り直されていなければ (入れ済みと判断されて何もしなかった等) 失敗として戻す
    if (( ok )); then
      for (( i = 1; i <= ${#moved_src}; i++ )); do
        if [ ! -e "${moved_src[i]}" ] && [ ! -L "${moved_src[i]}" ]; then
          not_recreated=1
          ok=0
          break
        fi
      done
    fi
    if (( ok )); then
      # 消し残したときに次の回の _cask-upgrade-safely が「戻すもの」と取り違えないよう、先に名前へ入れ直し済みの印を付ける
      # (中に印のファイルを置くと、rm -rf が先に消してしまう)
      mv "$backup" "$backup.reinstalled" && backup="$backup.reinstalled"
      if ! rm -rf "$backup"; then
        echo "fix-cask: 入れ直しは済んだが、退避した古いものを消せなかった (戻さずに消す: $backup)" >&2
      fi
    else
      # 失敗・中断したら、退避したものを元の場所へ戻す (brew が作りかけたものがあれば戻さずに知らせる)
      local restored=1 why
      if [ -e "$backup/caskroom" ]; then
        if [ ! -e "$caskroom" ]; then
          mv "$backup/caskroom" "$caskroom" || restored=0
        else
          restored=0
        fi
      fi
      for (( i = 1; i <= ${#moved_src}; i++ )); do
        { [ -e "${moved_dst[i]}" ] || [ -L "${moved_dst[i]}" ]; } || continue
        if [ ! -e "${moved_src[i]}" ] && [ ! -L "${moved_src[i]}" ]; then
          mv "${moved_dst[i]}" "${moved_src[i]}" || restored=0
        else
          restored=0
        fi
      done
      # 何が起きたかは、戻した後の状態ではなく、退避と入れ直しの段で立てた印で書き分ける
      if (( ! install_tried )); then
        why="退避の途中で止まった・失敗したので、入れ直していない"
      elif (( not_recreated )); then
        why="brew install は通ったが、退避した bin が作り直されていない"
      else
        why="入れ直しが失敗または中断した"
      fi
      if (( restored )) && rmdir "$backup" 2>/dev/null; then
        if (( caskroom_moved || bin_moved )); then
          echo "fix-cask: $why。退避した Caskroom と bin を戻した" >&2
        else
          echo "fix-cask: $why (何も退避していない)" >&2
        fi
      else
        echo "fix-cask: $why。一部を戻せなかった (退避先: $backup)" >&2
      fi
    fi
  }
  # 止められた回は、入れ直しが済んでいても 130 を返し、呼び出し元 (_cask-upgrade-safely) も止める
  (( interrupted )) && return 130
  (( ok )) && return 0
  return 1
}
