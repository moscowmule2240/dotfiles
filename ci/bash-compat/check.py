#!/usr/bin/env python3
"""変わったシェルスクリプトを ShellCheck で検査し、差分モードでは検査を弱める変更を警告する。

使い方 (検査するリポジトリの中で流す):
  check.py --all              追跡しているファイルを全部検査する
  check.py <base> <head>      <base>...<head> (merge-base から) で変わったファイルを検査する。作業ツリーは <head>
環境変数:
  SHELLCHECK     shellcheck の実行ファイル。未設定または空文字なら PATH の shellcheck
  GITHUB_ACTIONS true なら GitHub Actions の注釈の形で出す
exit: 0 = 指摘なし、1 = 指摘あり、2 = 検査できない

ファイル名や中身に非 UTF-8 バイト列や制御文字が含まれても安全に扱えるよう、パス・出力は bytes のまま扱う。
標準ライブラリだけを使う (CI でも新しいマシンでも、追加の導入なしで動かすため)。
"""

from collections import Counter
import json
import math
import os
import re
import stat
import subprocess
import sys

# ShellCheck の指示行 (# shellcheck disable=... / source=... / shell=... 等)
SHELLCHECK_DIRECTIVE_RE = re.compile(rb"#\s*shellcheck\s")
# CI や ShellCheck の設定ファイル (変更されたら警告を出す)
CONFIG_PREFIXES = (
    b".github/workflows/",
    b"ci/bash-compat/",
    b".bash-compat/",
    b"ci/katakana/",
    b"ci/lib/",
)
CONFIG_BASENAMES = (b".shellcheckrc", b"shellcheckrc", b".gitattributes")
# 空白文字の正規化 (file-wide 昇格の比較用)
WS_RE = re.compile(rb"[ \t]+")
# ShellCheck 1 ファイルあたりのタイムアウト秒数 (`. /dev/zero` 等によるハング防止)
DEFAULT_SHELLCHECK_TIMEOUT = 60.0
# env の引数を取るオプション (POSIX/BSD/GNU)
ENV_SHORT_ARG_OPTS = frozenset(b"uCPa")
ENV_SHORT_FLAG_OPTS = frozenset(b"iv0")
ENV_LONG_ARG_OPTS = frozenset((b"--unset", b"--chdir", b"--argv0"))
ENV_LONG_FLAG_OPTS = frozenset(
    (b"--ignore-environment", b"--null", b"--debug", b"--block-signal", b"--default-signal", b"--ignore-signal")
)


class CheckError(Exception):
    """検査できない (exit 2)"""


def die(msg: str | bytes):
    raise CheckError(msg if isinstance(msg, bytes) else msg.encode("utf-8", "surrogateescape"))


def _strip_ctrl_bytes(data: bytes) -> bytes:
    """C0 制御文字 (0x00-0x1f)・DEL (0x7f)・UTF-8 C1 制御文字 (0xc2 0x80-0x9f) を ? に置き換える。"""
    out = bytearray()
    i = 0
    n = len(data)
    while i < n:
        b = data[i]
        if b == 0xC2 and i + 1 < n and 0x80 <= data[i + 1] <= 0x9F:
            out.append(ord("?"))
            i += 2
            continue
        if b < 0x20 or b == 0x7F:
            out.append(ord("?"))
            i += 1
            continue
        out.append(b)
        i += 1
    return bytes(out)


def esc_local(s: bytes) -> bytes:
    """GitHub Actions の外で出す値。改行・CR は \\n・\\r に、ほかの制御文字は ? に置き換える。
    \\ は倍にしない (ShellCheck の助言の引用が別のコードに見えてしまうため)。"""
    s = s.replace(b"\n", b"\\n").replace(b"\r", b"\\r")
    return _strip_ctrl_bytes(s)


def esc_data(s: bytes) -> bytes:
    """GitHub Actions の注釈の値のエスケープ (%・CR・LF に加え、制御文字も ? で無害化する)。"""
    s = s.replace(b"%", b"%25").replace(b"\r", b"%0D").replace(b"\n", b"%0A")
    return _strip_ctrl_bytes(s)


def esc_prop(s: bytes) -> bytes:
    """GitHub Actions の注釈のプロパティのエスケープ (%・CR・LF・:・, に加え、制御文字も ? で無害化する)。"""
    s = (
        s.replace(b"%", b"%25")
        .replace(b"\r", b"%0D")
        .replace(b"\n", b"%0A")
        .replace(b":", b"%3A")
        .replace(b",", b"%2C")
    )
    return _strip_ctrl_bytes(s)


def git(*args: str | bytes, check_msg: str | None = None, binary: bool = True):
    cmd = ["git", *args]
    res = subprocess.run(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if res.returncode != 0:
        if check_msg is None:
            return None
        die(check_msg)
    return res.stdout if binary else res.stdout.decode("utf-8", "surrogateescape")


def git_ok(*args: str | bytes) -> bool:
    return (
        subprocess.run(["git", *args], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode
        == 0
    )


def is_full_oid(s: str) -> bool:
    """40 桁 (SHA-1) または 64 桁 (SHA-256) の完全な 16 進数オブジェクト ID か。"""
    return len(s) in (40, 64) and all(c in "0123456789abcdefABCDEF" for c in s)


def _split_env_s(text: bytes) -> list[bytes]:
    """env -S / --split-string= 相当の空白・\\_ 分割とクォート解除を bytes のまま行う。"""
    tokens: list[bytes] = []
    buf = bytearray()
    in_tok = False
    quote = 0
    i = 0
    n = len(text)
    while i < n:
        c = text[i]
        if quote:
            if c == quote:
                quote = 0
            elif quote == ord('"') and c == ord("\\") and i + 1 < n:
                i += 1
                buf.append(ord(" ") if text[i] == ord("_") else text[i])
            else:
                buf.append(c)
            i += 1
            continue
        if c in (ord(" "), ord("\t")):
            if in_tok:
                tokens.append(bytes(buf))
                buf.clear()
                in_tok = False
            i += 1
            continue
        if c == ord("\\") and i + 1 < n and text[i + 1] == ord("_"):
            if in_tok:
                tokens.append(bytes(buf))
                buf.clear()
                in_tok = False
            i += 2
            continue
        in_tok = True
        if c in (ord("'"), ord('"')):
            quote = c
            i += 1
            continue
        if c == ord("\\") and i + 1 < n:
            i += 1
            buf.append(text[i])
            i += 1
            continue
        buf.append(c)
        i += 1
    if in_tok:
        tokens.append(bytes(buf))
    return tokens


def _find_short_split_s(flag_word: bytes) -> int:
    """短縮オプション塊 (-iS 等) のうち、引数を取るオプション (-u/-P 等) より前に現れる S の位置を返す。無ければ -1。"""
    if not flag_word.startswith(b"-") or flag_word.startswith(b"--") or len(flag_word) <= 1:
        return -1
    for j in range(1, len(flag_word)):
        ch = flag_word[j]
        if ch in ENV_SHORT_ARG_OPTS:
            return -1
        if ch == ord("S"):
            return j
        if ch not in ENV_SHORT_FLAG_OPTS:
            return -1
    return -1


def _parse_shebang(first_line: bytes) -> tuple[bytes, bool]:
    """1 行目の shebang から (起動プログラムの basename, 解釈に曖昧な env オプションがあったか) を返す。"""
    if not first_line.startswith(b"#!"):
        return b"", False
    rest = first_line[2:].rstrip(b"\r").lstrip(b" \t")
    if not rest:
        return b"", False
    parts = rest.split(None, 1)
    prog = parts[0].rsplit(b"/", 1)[-1]
    if prog != b"env":
        return prog, False
    if len(parts) < 2:
        return b"", False

    # env の先頭オプションが -S / --split-string= なら、残り全体をクォート・\_ 対応で再トークン化する
    raw_tail = parts[1].lstrip(b" \t")
    words: list[bytes]
    if raw_tail.startswith(b"--split-string="):
        words = _split_env_s(raw_tail[len(b"--split-string="):])
    else:
        first_arg_parts = raw_tail.split(None, 1)
        first_arg = first_arg_parts[0]
        after_first = first_arg_parts[1] if len(first_arg_parts) > 1 else b""
        s_idx = _find_short_split_s(first_arg)
        if s_idx > 0:
            prefix_flags = first_arg[:s_idx]
            inline_s = first_arg[s_idx + 1:]
            tail_for_s = (inline_s + b" " + after_first).strip() if inline_s else after_first
            words = ([prefix_flags] if len(prefix_flags) > 1 else []) + _split_env_s(tail_for_s)
        else:
            words = raw_tail.split()

    ambiguous = False
    split_budget = 8
    i = 0
    while i < len(words):
        w = words[i]
        if w == b"--":
            i += 1
            break
        if w == b"-":
            i += 1
            continue
        if w.startswith(b"--split-string=") and split_budget > 0:
            split_budget -= 1
            words[i:i + 1] = _split_env_s(w[len(b"--split-string="):])
            continue
        if w == b"--split-string" and split_budget > 0:
            split_budget -= 1
            if i + 1 < len(words):
                words[i:i + 2] = _split_env_s(words[i + 1])
            else:
                i += 1
            continue
        if w in ENV_LONG_ARG_OPTS:
            i += 2
            continue
        if w in ENV_LONG_FLAG_OPTS or (w.startswith(b"--") and b"=" in w):
            i += 1
            continue
        if w.startswith(b"--"):
            ambiguous = True
            i += 1
            continue
        if w.startswith(b"-") and len(w) > 1:
            s_idx = _find_short_split_s(w)
            if s_idx > 0 and split_budget > 0:
                split_budget -= 1
                inline_s = w[s_idx + 1:]
                if inline_s:
                    words[i:i + 1] = _split_env_s(inline_s)
                elif i + 1 < len(words):
                    words[i:i + 2] = _split_env_s(words[i + 1])
                else:
                    i += 1
                continue
            j = 1
            consumed_next = False
            while j < len(w):
                ch = w[j]
                if ch in ENV_SHORT_ARG_OPTS:
                    if j + 1 == len(w):
                        consumed_next = True
                    break
                if ch not in ENV_SHORT_FLAG_OPTS:
                    ambiguous = True
                j += 1
            i += 2 if consumed_next else 1
            continue
        if b"=" in w:
            i += 1
            continue
        break
    if i >= len(words):
        return b"", ambiguous
    return words[i].rsplit(b"/", 1)[-1], ambiguous


def shebang_interp(first_line: bytes) -> bytes:
    """1 行目の shebang が起動するプログラムの名前 (basename)。env のオプション・変数指定は読み飛ばす。"""
    return _parse_shebang(first_line)[0]


def has_shell_shebang(first_line: bytes) -> bool:
    return shebang_interp(first_line) in (b"bash", b"sh")


def may_be_target_path(path: bytes) -> bool:
    """拡張子だけで検査対象になり得るパスかを判定する (.sh/.bash または拡張子なし)。"""
    if path.endswith((b".sh", b".bash")):
        return True
    name = path.rsplit(b"/", 1)[-1].lstrip(b".")
    return b"." not in name


def is_target_by(path: bytes, first_line: bytes) -> bool:
    """パスと 1 行目から、検査の対象かを決める。明確な zsh の shebang は拡張子が .sh でも外す。"""
    interp, ambiguous = _parse_shebang(first_line)
    if interp == b"zsh" and not ambiguous:
        return False
    if path.endswith((b".sh", b".bash")):
        return True
    if not may_be_target_path(path):
        return False
    return interp in (b"bash", b"sh")


def is_regular_mode(mode: bytes) -> bool:
    return mode in (b"100644", b"100755")


def is_config_path(path: bytes) -> bool:
    if path.startswith(CONFIG_PREFIXES):
        return True
    return path.rsplit(b"/", 1)[-1] in CONFIG_BASENAMES


def is_regular_worktree_file(path: bytes) -> bool:
    try:
        st = os.lstat(path)
    except OSError:
        return False
    return stat.S_ISREG(st.st_mode)


def first_line_of_file(path: bytes) -> bytes:
    with open(path, "rb") as f:
        line = f.readline()
    return line.rstrip(b"\n")


def is_target(path: bytes) -> bool:
    if not is_regular_worktree_file(path):
        return False
    return is_target_by(path, first_line_of_file(path))


class BlobReader:
    """git cat-file --batch を 1 つだけ起動して blob を読む。"""

    def __init__(self):
        self.proc = subprocess.Popen(
            ["git", "cat-file", "--batch"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
        )

    def read(self, sha: bytes, path: bytes) -> bytes:
        assert self.proc.stdin is not None and self.proc.stdout is not None
        self.proc.stdin.write(sha + b"\n")
        self.proc.stdin.flush()
        header = self.proc.stdout.readline()
        parts = header.split()
        if len(parts) != 3 or parts[1] != b"blob":
            die("git cat-file が失敗した (".encode() + path + b")")
        size = int(parts[2])
        data = self.proc.stdout.read(size)
        self.proc.stdout.read(1)
        if len(data) != size:
            die("git cat-file が失敗した (".encode() + path + b")")
        return data

    def first_line(self, sha: bytes, path: bytes) -> bytes:
        """先頭 1 行 (最大 4096 バイト) だけを読み、大きな非対象バイナリーを全量読み込まない。"""
        proc = subprocess.Popen(
            ["git", "cat-file", "blob", sha.decode("ascii")],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
        )
        assert proc.stdout is not None
        try:
            line = proc.stdout.readline(4096)
        finally:
            try:
                proc.stdout.close()
            except OSError:
                pass
            proc.kill()
            proc.wait()
        if not line and proc.returncode not in (0, -9):
            die("git cat-file が失敗した (".encode() + path + b")")
        return line.rstrip(b"\n")

    def close(self):
        for stream in (self.proc.stdin, self.proc.stdout):
            if stream is not None:
                try:
                    stream.close()
                except OSError:
                    pass
        self.proc.wait()


def first_line_of_bytes(data: bytes) -> bytes:
    idx = data.find(b"\n")
    return data if idx < 0 else data[:idx]


def file_wide_directives(data: bytes) -> list[tuple[int, bytes]]:
    """shebang 以降、最初の空行・コメント以外の行より前にある # shellcheck 指示行を返す。"""
    out: list[tuple[int, bytes]] = []
    for line_no, raw_line in enumerate(data.split(b"\n"), start=1):
        line = raw_line.rstrip(b"\r")
        if line_no == 1 and line.startswith(b"#!"):
            continue
        stripped = line.lstrip(b" \t")
        if not stripped:
            continue
        if stripped.startswith(b"#"):
            if SHELLCHECK_DIRECTIVE_RE.search(stripped):
                norm = WS_RE.sub(b" ", stripped).strip()
                out.append((line_no, norm))
            continue
        break
    return out


def parse_added_directive_lines(diff: bytes) -> list[int]:
    """git diff -U0 の足した行の中から # shellcheck 指示を含む行番号を返す。"""
    lines: list[int] = []
    in_hunk = False
    line_no = 0
    for raw_line in diff.split(b"\n"):
        if raw_line.startswith(b"@@ "):
            p = raw_line.find(b" +")
            if p >= 0:
                digits = bytearray()
                for c in raw_line[p + 2:]:
                    if not 48 <= c <= 57:
                        break
                    digits.append(c)
                line_no = int(digits or b"0")
                in_hunk = True
        elif in_hunk and raw_line.startswith(b"+"):
            if SHELLCHECK_DIRECTIVE_RE.search(raw_line[1:]):
                lines.append(line_no)
            line_no += 1
        elif in_hunk and (raw_line.startswith(b" ") or raw_line == b""):
            # diff.interHunkContext 等で出る文脈行 (suppressBlankEmpty=true の空行を含む) も行番号を進める
            line_no += 1
    return lines


def parse_raw_diff(raw: bytes) -> list[tuple[bytes, bytes, bytes, bytes, bytes, bytes, bytes]]:
    """git diff -z --raw --no-abbrev -M の出力を (old_mode, new_mode, old_sha, new_sha, status, old_path, new_path) へ分解する。"""
    entries = []
    fields = raw.split(b"\x00")
    i = 0
    while i < len(fields) and fields[i]:
        meta = fields[i]
        old_mode, new_mode, old_sha, new_sha, status = meta.lstrip(b":").split(b" ")
        old_path = fields[i + 1]
        i += 2
        if status[:1] in (b"R", b"C"):
            new_path = fields[i]
            i += 1
        else:
            new_path = old_path
        entries.append((old_mode, new_mode, old_sha, new_sha, status, old_path, new_path))
    return entries


def main(argv: list[str]) -> int:
    gha = os.environ.get("GITHUB_ACTIONS", "") == "true"
    out = sys.stdout.buffer
    findings = 0

    def notice(msg: bytes):
        if gha:
            out.write(b"::notice::" + esc_data(msg) + b"\n")
        else:
            out.write(esc_local(msg) + b"\n")

    def warn(path: bytes, line: int | None, msg: bytes):
        if gha:
            if line is not None:
                out.write(b"::warning file=" + esc_prop(path) + b",line=" + str(line).encode() + b"::" + esc_data(msg) + b"\n")
            else:
                out.write(b"::warning file=" + esc_prop(path) + b"::" + esc_data(msg) + b"\n")
        elif line is not None:
            out.write(esc_local(path) + b":" + str(line).encode() + b": warning: " + esc_local(msg) + b"\n")
        else:
            out.write(esc_local(path) + b": warning: " + esc_local(msg) + b"\n")

    def report(path: bytes, line: int | None, kind: bytes, msg: bytes):
        nonlocal findings
        findings += 1
        if gha:
            if line is not None:
                out.write(
                    b"::error file="
                    + esc_prop(path)
                    + b",line="
                    + str(line).encode()
                    + b"::"
                    + esc_data(kind + b": " + msg)
                    + b"\n"
                )
            else:
                out.write(b"::error file=" + esc_prop(path) + b"::" + esc_data(kind + b": " + msg) + b"\n")
        elif line is not None:
            out.write(esc_local(path) + b":" + str(line).encode() + b": " + kind + b": " + esc_local(msg) + b"\n")
        else:
            out.write(esc_local(path) + b": " + kind + b": " + esc_local(msg) + b"\n")

    # ---- 引数と前提の確かめ
    toplevel = git("rev-parse", "--show-toplevel", binary=False)
    if toplevel is None:
        die("git のリポジトリの中で流す")
    toplevel = toplevel.rstrip("\n")
    try:
        os.chdir(toplevel)
    except OSError:
        die(f"{toplevel} に移れない")

    mode = "all"
    merge_base = ""
    head_oid = ""
    if argv == ["--all"]:
        pass
    elif len(argv) == 2:
        base, head = argv
        head_resolved = git("rev-parse", "--verify", "--quiet", f"{head}^{{commit}}", binary=False)
        if head_resolved is None:
            die(f"head ({head}) が commit ではない")
        head_oid = head_resolved.strip()
        cur_head = git("rev-parse", "--verify", "HEAD", check_msg="作業ツリーの HEAD を読めない", binary=False).strip()
        if cur_head != head_oid:
            die(f"作業ツリーの HEAD が head ({head}) と違う")
        base_resolved = git("rev-parse", "--verify", "--quiet", f"{base}^{{commit}}", binary=False)
        if base_resolved is None:
            # 新規ブランチの push (すべて 0) や force push で辿れなくなった前の SHA は全件検査へフォールバックする。
            # shallow clone では境界外の commit と辿れない SHA を区別できない (差分モードの弱体化警告が抜ける) ため止める
            shallow = git("rev-parse", "--is-shallow-repository", binary=False)
            if (
                shallow is not None
                and shallow.strip() == "false"
                and is_full_oid(base)
                and not git_ok("cat-file", "-e", f"{base}^{{object}}")
            ):
                notice(f"比べる元が無いので全部を検査する (base: {base})".encode("utf-8", "surrogateescape"))
                mode = "all"
            else:
                die(f"base ({base}) が commit ではない")
        else:
            base_oid = base_resolved.strip()
            mode = "diff"
            merge_base = git(
                "merge-base",
                base_oid,
                head_oid,
                check_msg=f"{base} と {head} の merge-base が無い",
                binary=False,
            ).strip()
    else:
        die("使い方: check.py --all | check.py <base> <head> (入口の check.sh も同じ)")

    shellcheck_cmd = os.environ.get("SHELLCHECK") or "shellcheck"
    try:
        sc_ver_res = subprocess.run(
            [shellcheck_cmd, "--version"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
    except OSError as e:
        die(f"shellcheck を起動できない: {e}")
    if sc_ver_res.returncode != 0:
        detail = (sc_ver_res.stderr or sc_ver_res.stdout).strip()
        die("shellcheck を起動できない: ".encode() + detail)
    ver_line = b""
    for ln in sc_ver_res.stdout.splitlines():
        if ln.startswith(b"version: "):
            ver_line = ln[len(b"version: "):].strip()
            break
    notice(b"shellcheck " + ver_line)

    # ---- 対象の一覧と、差分モードの弱体化警告
    targets: list[bytes] = []
    if mode == "all":
        raw_list = git("ls-files", "-z", check_msg="git ls-files が失敗した")
        for f in raw_list.split(b"\x00"):
            if not f:
                continue
            if not os.path.lexists(f):
                die("一覧にある ".encode() + f + " が作業ツリーに無い".encode())
            if is_target(f):
                targets.append(f)
    else:
        raw = git(
            "diff",
            "-z",
            "--raw",
            "--no-abbrev",
            "--no-ext-diff",
            "--diff-filter=ACMRTD",
            "-M",
            merge_base,
            head_oid,
            check_msg="git diff が失敗した",
        )
        entries = parse_raw_diff(raw)
        # 1. 作業ツリー存在確認と対象リスト構築 (ACMRT のみ)
        for old_mode, new_mode, old_sha, new_sha, status, old_path, new_path in entries:
            if status[:1] == b"D":
                continue
            if not os.path.lexists(new_path):
                die("一覧にある ".encode() + new_path + " が作業ツリーに無い".encode())
            if is_target(new_path):
                targets.append(new_path)

        # 2. CI・ShellCheck 設定ファイルの変更警告 (改名元・改名先の両パスを照合する)
        warned_configs: set[bytes] = set()
        for old_mode, new_mode, old_sha, new_sha, status, old_path, new_path in entries:
            cand_paths = []
            if status[:1] not in (b"A", b"C"):
                cand_paths.append(old_path)
            if status[:1] != b"D":
                cand_paths.append(new_path)
            for cp in cand_paths:
                if cp not in warned_configs and is_config_path(cp):
                    warned_configs.add(cp)
                    warn(cp, None, "CI の設定が変わった。結果を信用せず差分を見ること".encode())

        deleted_targets: list[bytes] = []
        blob_cache: dict[bytes, bytes] = {}
        reader = BlobReader()
        try:
            def read_blob(sha: bytes, path: bytes) -> bytes:
                if sha not in blob_cache:
                    blob_cache[sha] = reader.read(sha, path)
                return blob_cache[sha]

            # 3. 対象から外れたファイルと、削除された対象 (削除は末尾にまとめる。非対象拡張子や大容量ファイルの全量読み込みを避ける)
            for old_mode, new_mode, old_sha, new_sha, status, old_path, new_path in entries:
                if status[:1] in (b"A", b"C"):
                    continue
                if not is_regular_mode(old_mode) or not may_be_target_path(old_path):
                    continue
                old_first = reader.first_line(old_sha, old_path)
                if not is_target_by(old_path, old_first):
                    continue
                if status[:1] == b"D":
                    deleted_targets.append(old_path)
                elif not is_target(new_path):
                    warn(
                        old_path,
                        None,
                        "検査の対象から外れた (".encode() + new_path + ")。結果を信用せず差分を見ること".encode(),
                    )

            # 4. 拡張子で対象外になる通常ファイルに sh/bash の shebang がある (元から通常ファイル polyglot の M は除く)
            for old_mode, new_mode, old_sha, new_sha, status, old_path, new_path in entries:
                if status[:1] == b"D":
                    continue
                if not is_regular_worktree_file(new_path) or is_target(new_path):
                    continue
                if not has_shell_shebang(first_line_of_file(new_path)):
                    continue
                if status[:1] == b"M" and is_regular_mode(old_mode):
                    if has_shell_shebang(reader.first_line(old_sha, old_path)):
                        continue
                warn(
                    new_path,
                    None,
                    "bash の shebang があるが、拡張子で検査の対象の外になる。結果を信用せず差分を見ること".encode(),
                )

            # 5. 対象ファイルに追加・file-wide 昇格された # shellcheck 指示
            for old_mode, new_mode, old_sha, new_sha, status, old_path, new_path in entries:
                if status[:1] == b"D" or not is_target(new_path):
                    continue
                was_target = False
                old_data = b""
                if status[:1] not in (b"A", b"C") and is_regular_mode(old_mode) and may_be_target_path(old_path):
                    old_data = read_blob(old_sha, old_path)
                    was_target = is_target_by(old_path, first_line_of_bytes(old_data))

                if not was_target:
                    new_data = read_blob(new_sha, new_path)
                    for line_no, raw_line in enumerate(new_data.split(b"\n"), start=1):
                        if SHELLCHECK_DIRECTIVE_RE.search(raw_line):
                            warn(new_path, line_no, "ShellCheck の指示を足した。結果を信用せず差分を見ること".encode())
                    continue

                if old_sha == new_sha:
                    continue

                diff_out = git(
                    "diff",
                    "-U0",
                    "-a",
                    "--no-textconv",
                    "--no-color",
                    "--no-ext-diff",
                    old_sha.decode("ascii"),
                    new_sha.decode("ascii"),
                    check_msg="git diff が失敗した",
                )
                warned_lines: set[int] = set()
                for line_no in parse_added_directive_lines(diff_out):
                    warned_lines.add(line_no)
                    warn(new_path, line_no, "ShellCheck の指示を足した。結果を信用せず差分を見ること".encode())

                # 先行するコマンド行の削除で既存の # shellcheck 指示がファイル全体指示へ昇格していないか比べる
                new_data = read_blob(new_sha, new_path)
                old_hdr = Counter(text for _, text in file_wide_directives(old_data))
                seen_new: Counter[bytes] = Counter()
                for line_no, text in file_wide_directives(new_data):
                    seen_new[text] += 1
                    if seen_new[text] > old_hdr[text] and line_no not in warned_lines:
                        warn(
                            new_path,
                            line_no,
                            "ShellCheck の指示がファイル全体へ効くようになった。結果を信用せず差分を見ること".encode(),
                        )
        finally:
            reader.close()

        # 6. 削除された対象の警告は最後に出す (GitHub の注釈 10 件上限で重要な警告を埋めないため)
        for old_path in deleted_targets:
            warn(old_path, None, "検査の対象のファイルを消した。対象の外へ移していないか差分を見ること".encode())

    if not targets:
        notice("対象なし".encode())
        out.flush()
        return 0

    # ---- ShellCheck 実行
    timeout_env = os.environ.get("SHELLCHECK_TIMEOUT", "").strip()
    if timeout_env:
        try:
            sc_timeout = float(timeout_env)
        except ValueError:
            die(f"SHELLCHECK_TIMEOUT が数値ではない: {timeout_env}")
        if not (math.isfinite(sc_timeout) and sc_timeout > 0):
            die(f"SHELLCHECK_TIMEOUT は正の有限数にする: {timeout_env}")
    else:
        sc_timeout = DEFAULT_SHELLCHECK_TIMEOUT

    for f in targets:
        shell_opt = [] if first_line_of_file(f).startswith(b"#!") else ["-s", "bash"]
        # shellcheck は -- の後ろでも "-" を標準入力と解釈するため、ファイル名 "-" だけ "./-" で渡す
        sc_arg = b"./-" if f == b"-" else f
        cmd = [shellcheck_cmd, "-S", "warning", "-f", "json1", "-x", "-P", "SCRIPTDIR", *shell_opt, "--", sc_arg]
        try:
            res = subprocess.run(
                cmd,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                timeout=sc_timeout,
            )
        except subprocess.TimeoutExpired:
            die("shellcheck が ".encode() + f + f" でタイムアウトした ({sc_timeout:g}s)".encode())
        except OSError as e:
            die("shellcheck を起動できない: ".encode() + os.fsencode(str(e)))

        if res.returncode not in (0, 1):
            detail = b" / ".join(part for part in (res.stderr.strip(), res.stdout.strip()) if part)
            die("shellcheck が ".encode() + f + f" で失敗した (rc={res.returncode}): ".encode() + detail)
        if res.returncode == 0:
            continue

        reported = False
        try:
            payload = json.loads(res.stdout.decode("utf-8", "replace"))
            comments = payload.get("comments", []) if isinstance(payload, dict) else []
            for c in comments:
                raw_line = c.get("line")
                line = raw_line if isinstance(raw_line, int) and not isinstance(raw_line, bool) and raw_line > 0 else None
                level = str(c.get("level", "warning"))
                message = str(c.get("message", ""))
                code = c.get("code")
                suffix = f" [SC{code}]" if code is not None else ""
                report(f, line, b"shellcheck", f"{level}: {message}{suffix}".encode("utf-8", "replace"))
                reported = True
        except (ValueError, TypeError, AttributeError):
            pass

        if not reported:
            fallback = b" / ".join(part for part in (res.stderr.strip(), res.stdout.strip()) if part) or b"shellcheck exited 1"
            report(f, None, b"shellcheck", fallback)

    out.flush()
    return 1 if findings else 0


def run() -> int:
    gha = os.environ.get("GITHUB_ACTIONS", "") == "true"

    def emit_error(msg: bytes):
        sys.stdout.buffer.flush()
        if gha:
            sys.stdout.buffer.write(b"::error::" + esc_data(msg) + b"\n")
            sys.stdout.buffer.flush()
        else:
            sys.stderr.buffer.write(b"error: " + esc_local(msg) + b"\n")
            sys.stderr.buffer.flush()

    try:
        rc = main(sys.argv[1:])
        sys.stdout.buffer.flush()
        return rc
    except BrokenPipeError:
        devnull = os.open(os.devnull, os.O_WRONLY)
        os.dup2(devnull, sys.stdout.fileno())
        return 2
    except CheckError as e:
        raw = e.args[0] if e.args and isinstance(e.args[0], bytes) else str(e).encode("utf-8", "surrogateescape")
        emit_error(raw)
        return 2
    except Exception as e:  # noqa: BLE001 — 想定外の失敗を「指摘あり」(1) と取り違えさせないため、2 で終える
        emit_error(f"検査に失敗した ({type(e).__name__}: {e})".encode("utf-8", "surrogateescape"))
        return 2


if __name__ == "__main__":
    sys.exit(run())
