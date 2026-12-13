#!/usr/bin/env python3
"""変更で足した行 (または --all で HEAD の commit が追跡している全ファイル) から、カタカナ語の語尾の
長音符を省いた表記を検出する。内閣告示「外来語の表記」・JIS Z 8301:2019 に合わせ、英語の語末が
-er・-or・-ar の語の長音符を省略しない規則を機械で守るため。

使い方 (検査するリポジトリの中で流す):
  check.py --all              HEAD の commit で追跡しているファイルを全部検査する (手元用。commit していない変更は見ない)
  check.py <base> <head>      <base>...<head> (merge-base から) の diff で足した行だけを検査する
                              (<base> がすべて 0 またはリポジトリに無い 40/64 桁の SHA のときは検査せず 0。shallow clone を除く)
環境変数:
  GITHUB_ACTIONS true なら GitHub Actions の注釈の形で出す
目印:
  行のどこかの「katakana: ignore」  その行だけ検査を飛ばす
exit: 0 = 指摘なし (または比べる元が無いので検査しない)、1 = 指摘あり、2 = 検査できない

以前の bash と awk の版 (LC_ALL=C でバイト列として照合) と同じ結果になるよう、ファイルの中身もファイル名も
bytes のまま扱い、出力も bytes で書く (ロケールや UTF-8 でないファイル名に左右されないため)。
標準ライブラリだけを使う (CI でも新しいマシンでも、追加の導入なしで動かすため)。
"""

import os
import subprocess
import sys

CHOON = "ー".encode()
IGNORE_MARK = b"katakana: ignore"
# 検査するリポジトリのルートから見たパスで比べる (CI では検査の本体を .katakana/ に置くので、本体の置き場とは比べない)
TABLE_PATHS = (b"ci/katakana/words.tsv", b"ci/katakana/exceptions.txt")
# git の判定 (先頭 8000 バイトに NUL を含むとバイナリ) にそろえる
BINARY_PROBE = 8000
SPACE_CHARS = b" \t\n\v\f\r"


class CheckError(Exception):
    """検査できない (exit 2)"""


def die(msg: str):
    raise CheckError(msg)


def esc_data(s: bytes) -> bytes:
    """GitHub Actions の注釈の値のエスケープ (% と改行)"""
    return s.replace(b"%", b"%25").replace(b"\r", b"%0D").replace(b"\n", b"%0A")


def esc_prop(s: bytes) -> bytes:
    """注釈のプロパティのエスケープ (値のエスケープに加えて : と ,)"""
    return esc_data(s).replace(b":", b"%3A").replace(b",", b"%2C")


def git(*args, check_msg: str = None, binary: bool = True):
    res = subprocess.run(["git", *args], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if res.returncode != 0:
        if check_msg is None:
            return None
        sys.stderr.buffer.write(res.stderr)
        die(check_msg)
    return res.stdout if binary else res.stdout.decode("utf-8", "surrogateescape")


def git_ok(*args) -> bool:
    return subprocess.run(["git", *args], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0


def is_full_oid(s: str) -> bool:
    """40 桁 (SHA-1) または 64 桁 (SHA-256) の完全な 16 進数オブジェクト ID か。
    空文字や打ち間違えた ref 名を「辿れない SHA」と取り違えないために使う"""
    return len(s) in (40, 64) and all(c in "0123456789abcdefABCDEF" for c in s)


def is_comment_or_blank(line: bytes) -> bool:
    """表の行のうち、空白だけの行と # で始まる行 (先頭の空白は飛ばす)"""
    stripped = line.lstrip(SPACE_CHARS)
    return stripped == b"" or stripped.startswith(b"#")


def table_lines(path: str):
    with open(path, "rb") as f:
        for line in f.read().split(b"\n"):
            if line.endswith(b"\r"):
                line = line[:-1]
            if is_comment_or_blank(line):
                continue
            yield line


class BlobReader:
    """git cat-file --batch を 1 つだけ起動して blob を読む (ファイルごとに git を起動しないため)"""

    def __init__(self):
        self.proc = subprocess.Popen(["git", "cat-file", "--batch"], stdin=subprocess.PIPE, stdout=subprocess.PIPE)

    def read(self, sha: bytes, path: bytes) -> bytes:
        self.proc.stdin.write(sha + b"\n")
        self.proc.stdin.flush()
        header = self.proc.stdout.readline()
        parts = header.split()
        if len(parts) != 3 or parts[1] != b"blob":
            die(f"git cat-file が失敗した ({os.fsdecode(path)})")
        size = int(parts[2])
        data = self.proc.stdout.read(size)
        self.proc.stdout.read(1)
        if len(data) != size:
            die(f"git cat-file が失敗した ({os.fsdecode(path)})")
        return data

    def head(self, sha: bytes, path: bytes) -> bytes:
        """先頭の BINARY_PROBE バイトだけを読む (差分だけを照らすファイルは、大きいバイナリでも全量を取り出さない)"""
        proc = subprocess.Popen(["git", "cat-file", "blob", sha.decode()], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        data = proc.stdout.read(BINARY_PROBE)
        proc.stdout.close()
        proc.kill()
        proc.wait()
        if not data and proc.returncode not in (0, -9):
            die(f"git cat-file が失敗した ({os.fsdecode(path)})")
        return data

    def close(self):
        # 読みかけで例外が起きたとき、git が出力の書き込みで止まったまま待たないよう、stdout も閉じてから待つ
        self.proc.stdin.close()
        self.proc.stdout.close()
        self.proc.wait()


def target_blob(reader: BlobReader, mode: bytes, sha: bytes, path: bytes, whole: bool = True):
    """検査の対象なら blob の中身 (whole が偽なら先頭だけ) を返し、対象でなければ None。
    通常ファイル以外 (symlink・submodule)・表そのもの・空ファイル・バイナリは外す"""
    if not mode.startswith(b"100"):
        return None
    if path in TABLE_PATHS:
        return None
    data = reader.read(sha, path) if whole else reader.head(sha, path)
    if not data or b"\x00" in data[:BINARY_PROBE]:
        return None
    return data


class Matcher:
    def __init__(self, words_file: str, exceptions_file: str):
        self.words = []
        for line in table_lines(words_file):
            tab = line.find(b"\t")
            # 省略形が空の行は照合できない (以前の awk の index も空の文字列には当たらなかった)
            if tab <= 0:
                continue
            self.words.append((line[:tab], line[tab + 1:]))
        if not self.words:
            die("検査に失敗した")
        self.exceptions = list(table_lines(exceptions_file))
        self.findings = []

    def check_line(self, file_idx: int, line_no: int, text: bytes):
        if text.endswith(b"\r"):
            text = text[:-1]
        if IGNORE_MARK in text:
            return

        # 例外の語は、無くなるまで先頭から空白 1 つに置き換える (削除すると前後の語がつながる)
        work = text
        for exc in self.exceptions:
            p = work.find(exc)
            while p >= 0:
                work = work[:p] + b" " + work[p + len(exc):]
                p = work.find(exc)

        # 省略形の出現を先頭から重ならないように数え、直後が長音符でないものを指摘する
        for bad, good in self.words:
            rest = work
            p = rest.find(bad)
            while p >= 0:
                after = rest[p + len(bad):p + len(bad) + len(CHOON)]
                if after != CHOON:
                    self.findings.append((file_idx, line_no, bad, good))
                    rest = rest[p + len(bad):]
                else:
                    rest = rest[p + len(bad) + len(CHOON):]
                p = rest.find(bad)

    def check_whole(self, file_idx: int, data: bytes):
        # macOS の awk が NUL より後ろを捨てていた頃から、NUL は空白に置き換えて照らす (削除すると前後の語がつながる)
        for line_no, line in enumerate(data.replace(b"\x00", b" ").split(b"\n"), start=1):
            self.check_line(file_idx, line_no, line)

    def check_diff(self, file_idx: int, diff: bytes):
        """git diff -U0 の足した行だけを、hunk の見出しの + の行番号から数えて照らす"""
        in_hunk = False
        line_no = 0
        for line in diff.replace(b"\x00", b" ").split(b"\n"):
            if line.startswith(b"@@ "):
                p = line.find(b" +")
                if p >= 0:
                    digits = b""
                    for c in line[p + 2:]:
                        if not 48 <= c <= 57:
                            break
                        digits += bytes([c])
                    line_no = int(digits or b"0")
                    in_hunk = True
            elif in_hunk and line.startswith(b"+"):
                self.check_line(file_idx, line_no, line[1:])
                line_no += 1
            elif in_hunk and (line.startswith(b" ") or line == b""):
                # diff.interHunkContext 等で出る文脈行 (suppressBlankEmpty=true の空行を含む) も行番号を進める
                line_no += 1


def main(argv) -> int:
    gha = os.environ.get("GITHUB_ACTIONS", "") == "true"
    out = sys.stdout.buffer

    def notice(msg: str):
        data = os.fsencode(msg)
        out.write(b"::notice::" + esc_data(data) + b"\n" if gha else data + b"\n")

    # ---- 表と引数の確かめ
    script_dir = os.path.dirname(os.path.realpath(__file__))
    words_file = os.path.join(script_dir, "words.tsv")
    exceptions_file = os.path.join(script_dir, "exceptions.txt")
    if not os.path.isfile(words_file):
        die(f"語の表 ({words_file}) が無い")
    if not os.path.isfile(exceptions_file):
        die(f"例外の表 ({exceptions_file}) が無い")

    toplevel = git("rev-parse", "--show-toplevel", binary=False)
    if toplevel is None:
        die("git のリポジトリの中で流す")
    toplevel = toplevel.rstrip("\n")
    try:
        os.chdir(toplevel)
    except OSError:
        die(f"{toplevel} に移れない")

    if argv == ["--all"]:
        mode = "all"
    elif len(argv) == 2:
        mode = "diff"
        base, head = argv
        if not git_ok("cat-file", "-e", f"{head}^{{commit}}"):
            die(f"head ({head}) が commit ではない")
        if not git_ok("cat-file", "-e", f"{base}^{{commit}}"):
            # 新規ブランチの push (すべて 0) や force push で辿れなくなった前の SHA は検査を飛ばす。
            # 浅い clone では境界外の commit と辿れない SHA を区別できないため飛ばさない。
            # 存在する tree の SHA や空文字・不正な ref 名はエラーにする
            shallow = git("rev-parse", "--is-shallow-repository", binary=False)
            if shallow is not None and shallow.strip() == "false" and is_full_oid(base) and not git_ok("cat-file", "-e", f"{base}^{{object}}"):
                notice(f"比べる元が無いので検査しない (base: {base})")
                return 0
            die(f"base ({base}) が commit ではない")
        merge_base = git("merge-base", base, head, check_msg=f"{base} と {head} の merge-base が無い", binary=False).strip()
    else:
        die("使い方: check.py --all | check.py <base> <head> (入口の check.sh も同じ)")

    # ---- 対象を集めながら照らす (ファイルの順を保つ。中身はファイルごとに捨て、全部をメモリーに持たない)
    files = []
    matcher = None

    def check(path: bytes, kind: str, data: bytes):
        nonlocal matcher
        # 表は対象が 1 つでもあるときだけ読む (以前の版も、対象が無ければ表を読まずに 0 で終わっていた)
        if matcher is None:
            matcher = Matcher(words_file, exceptions_file)
        files.append(path)
        if kind == "whole":
            matcher.check_whole(len(files) - 1, data)
        else:
            matcher.check_diff(len(files) - 1, data)

    reader = BlobReader()
    try:
        if mode == "all":
            if git_ok("rev-parse", "--verify", "-q", "HEAD"):
                listing = git("ls-tree", "-r", "-z", "HEAD", check_msg="git ls-tree が失敗した")
                for entry in listing.split(b"\x00"):
                    if not entry:
                        continue
                    meta, path = entry.split(b"\t", 1)
                    mode_bits, obj_type, sha = meta.split(b" ")
                    if obj_type != b"blob":
                        continue
                    data = target_blob(reader, mode_bits, sha, path)
                    if data is not None:
                        check(path, "whole", data)
        else:
            raw = git("diff", "-z", "--raw", "--no-abbrev", "--no-ext-diff", "--diff-filter=ACMRT", "-M", merge_base, head, check_msg="git diff が失敗した")
            fields = raw.split(b"\x00")
            i = 0
            while i < len(fields) and fields[i]:
                meta = fields[i]
                old_mode, new_mode, old_sha, new_sha, status = meta.lstrip(b":").split(b" ")
                path = fields[i + 1]
                i += 2
                if status[:1] in (b"R", b"C"):
                    path = fields[i]
                    i += 1
                if old_mode.startswith(b"100") and old_sha == new_sha:
                    continue
                # 元が通常ファイルなら照らすのは差分だけなので、対象かの判定には先頭だけを読む
                data = target_blob(reader, new_mode, new_sha, path, whole=not old_mode.startswith(b"100"))
                if data is None:
                    continue
                if old_mode.startswith(b"100"):
                    diff = git("diff", "-U0", "-a", "--no-textconv", "--no-color", "--no-ext-diff", old_sha.decode(), new_sha.decode(), check_msg="git diff が失敗した")
                    check(path, "diff", diff)
                else:
                    check(path, "whole", data)
    finally:
        reader.close()

    if matcher is None:
        return 0

    # ---- 出す
    for idx, line_no, bad, good in matcher.findings:
        path = files[idx]
        msg = bad + b" -> " + good + " (語尾の長音符を省略しない)".encode()
        if gha:
            out.write(b"::error file=" + esc_prop(path) + b",line=" + str(line_no).encode() + b"::" + esc_data(msg) + b"\n")
        else:
            out.write(path + b":" + str(line_no).encode() + b": " + msg + b"\n")
    out.flush()
    return 1 if matcher.findings else 0


def run() -> int:
    try:
        rc = main(sys.argv[1:])
        sys.stdout.flush()
        return rc
    except BrokenPipeError:
        # 読み手が先に閉じた (head など)。出しきれていないので検査できなかった扱いにし、終了時の flush の警告も止める
        devnull = os.open(os.devnull, os.O_WRONLY)
        os.dup2(devnull, sys.stdout.fileno())
        return 2
    except CheckError as e:
        sys.stdout.flush()
        sys.stderr.buffer.write(b"error: " + os.fsencode(str(e)) + b"\n")
        return 2
    except Exception as e:  # noqa: BLE001 — 想定外の失敗を「指摘あり」(1) と取り違えさせないため、2 で終える
        sys.stderr.buffer.write(b"error: " + os.fsencode(f"検査に失敗した ({type(e).__name__}: {e})") + b"\n")
        return 2


if __name__ == "__main__":
    sys.exit(run())
