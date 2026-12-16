#!/bin/sh
# シェルスクリプトの ShellCheck 検査の入口。検査の本体は同じディレクトリーの check.py で、引数・出力・終了コードはそちらと同じ。
# ほかのリポジトリの手順が `bash <dotfiles>/ci/bash-compat/check.sh` を名指ししているので、同じ引数で本体へ渡す入口として残す。
# 使い方と終了コード (0 = 指摘なし、1 = 指摘あり、2 = 検査できない) は check.py の冒頭を参照。

here=$(cd -- "$(dirname -- "$0")" && pwd) || { echo "error: スクリプトのディレクトリーを特定できない" >&2; exit 2; }

# Python 3.10 以上を探す (確かめたのは 3.12 以降。下限は CI の ubuntu-24.04 と手元の mise の版に余裕を持たせた値)。macOS の /usr/bin/python3 は起動が遅いので使わず、mise の Python を探し直す。
# Windows の Git Bash ではストアの代役の python3 に解けることがあるので、版を確かめて通ったものだけを使う
py=""
for cand in python3 python; do
  p=$(command -v "$cand" 2>/dev/null) || continue
  if [ "$p" = /usr/bin/python3 ] && [ "$(uname)" = Darwin ]; then
    p=$(mise which python3 2>/dev/null) || continue
  fi
  if "$p" -c 'import sys; sys.exit(sys.version_info < (3, 10))' >/dev/null 2>&1; then
    py=$p
    break
  fi
done
if [ -z "$py" ]; then
  echo "error: Python 3.10 以上が見つからない (mise の Python を PATH に入れる)" >&2
  exit 2
fi

exec "$py" "$here/check.py" "$@"
