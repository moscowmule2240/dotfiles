"""check.py (と入口の check.sh) の振る舞いを、使い捨ての git リポジトリで確かめる。

使い方: python3 ci/katakana/test.py
  fixture に省略形を書く行には、このファイル自身が検査に当たらないよう行末に目印を付けている
  (書き出すファイルには目印は入らない)。
"""

import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
CHECK = HERE / "check.py"
CHECK_SH = HERE / "check.sh"
REPO_ROOT = Path(subprocess.run(["git", "-C", str(HERE), "rev-parse", "--show-toplevel"], capture_output=True, text=True, check=True).stdout.strip())

# 利用者の git 設定 (diff.interHunkContext や core.autocrlf 等) の影響を切る。
# CI の step には GITHUB_ACTIONS=true が入るので外し、注釈の形を確かめるテストだけが明示して渡す
BASE_ENV = {k: v for k, v in os.environ.items() if k != "GITHUB_ACTIONS"}
BASE_ENV["GIT_CONFIG_GLOBAL"] = "/dev/null"
BASE_ENV["GIT_CONFIG_NOSYSTEM"] = "1"

ZERO40 = "0" * 40
ZERO64 = "0" * 64
MISSING40 = "1234567890abcdef1234567890abcdef12345678"
MISSING64 = "1234567890abcdef1234567890abcdef1234567890abcdef1234567890abcdef"


def repeat_a(lines: int, tail: int) -> bytes:
    """50 バイトの行 (a が 49 個と改行) を lines 行と、末尾の a を tail 個。NUL のオフセットを厳密に揃えるため"""
    return (b"a" * 49 + b"\n") * lines + b"a" * tail


class KatakanaCheckTest(unittest.TestCase):
    def setUp(self):
        temp_root = REPO_ROOT / ".temp" / "katakana-test"
        temp_root.mkdir(parents=True, exist_ok=True)
        self._work = tempfile.TemporaryDirectory(dir=temp_root, prefix="run.")
        self.work = Path(self._work.name)
        self.out = b""
        self.rc = None

    def tearDown(self):
        self._work.cleanup()

    # ---- 準備

    def new_repo(self) -> Path:
        """CI には git の identity が無く、手元は署名に agent が要るため、local の config にだけ identity と署名なしを書く"""
        r = Path(tempfile.mkdtemp(dir=self.work, prefix="repo."))
        self.git(r, "init", "-q", "-b", "main")
        self.git(r, "config", "user.name", "t")
        self.git(r, "config", "user.email", "t@example.invalid")
        self.git(r, "config", "commit.gpgsign", "false")
        return r

    def git(self, r: Path, *args) -> str:
        res = subprocess.run(["git", "-C", str(r), *args], env=BASE_ENV, capture_output=True, check=True)
        return res.stdout.decode("utf-8", "surrogateescape").strip()

    def write(self, r: Path, name: str, data: bytes, append: bool = False):
        path = r / name
        path.parent.mkdir(parents=True, exist_ok=True)
        with open(path, "ab" if append else "wb") as f:
            f.write(data)

    def commit(self, r: Path, msg: str) -> str:
        self.git(r, "add", "-A")
        self.git(r, "commit", "-q", "--allow-empty", "-m", msg)
        return self.git(r, "rev-parse", "HEAD")

    # ---- 流す

    def run_check(self, d: Path, *args, gha: bool = False, cmd=None, env=None):
        run_env = dict(env if env is not None else BASE_ENV)
        if gha:
            run_env["GITHUB_ACTIONS"] = "true"
        argv = (cmd if cmd is not None else [sys.executable, str(CHECK)]) + list(args)
        res = subprocess.run(argv, cwd=d, env=run_env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        self.out = res.stdout
        self.rc = res.returncode

    def expect_rc(self, want: int):
        self.assertEqual(self.rc, want, self.out.decode("utf-8", "replace"))

    def expect_out(self, want):
        want = want.encode() if isinstance(want, str) else want
        self.assertIn(want, self.out, self.out.decode("utf-8", "replace"))

    def expect_no_out(self, want):
        want = want.encode() if isinstance(want, str) else want
        self.assertNotIn(want, self.out, self.out.decode("utf-8", "replace"))

    # ---- test.sh から移したケース

    def test_added_line_detected(self):
        """足した行 (バイナリからテキストへの書き換えを含む) の省略形を指摘して exit 1 にし、正しい表記の行は指摘しない"""
        r = self.new_repo()
        self.write(r, "doc.md", "最初の行\n".encode())
        self.write(r, "from-bin.md", b"bin\x00\n")
        base = self.commit(r, "base")
        self.write(r, "doc.md", "最初の行\nサーバを立てる\nコンテナを動かす\nブラウザーで開く\nエミュレータを使う\n".encode())  # katakana: ignore
        self.write(r, "from-bin.md", "サーバに変わる\n".encode())  # katakana: ignore
        head = self.commit(r, "head")
        self.run_check(r, base, head)
        self.expect_rc(1)
        self.expect_out("doc.md:2: サーバ -> サーバー")  # katakana: ignore
        self.expect_out("doc.md:3: コンテナ -> コンテナー")  # katakana: ignore
        self.expect_out("doc.md:5: エミュレータ -> エミュレーター")  # katakana: ignore
        self.expect_out("from-bin.md:1: サーバ -> サーバー")  # katakana: ignore
        self.expect_no_out("doc.md:1:")
        self.expect_no_out("doc.md:4:")

    def test_unchanged_and_three_dot_diff(self):
        """変更の無い既存の行や、base 側だけで直したファイルは指摘しない (--all では既存の行も拾う)"""
        r = self.new_repo()
        self.write(r, "edit.md", "既存のサーバの記述\n".encode())  # katakana: ignore
        self.write(r, "main-only.md", "既存のポインタ\n".encode())  # katakana: ignore
        self.commit(r, "init")
        self.git(r, "switch", "-q", "-c", "pr")
        self.write(r, "edit.md", "既存のサーバの記述\n新しく足したサーバーの記述\n".encode())  # katakana: ignore
        pr = self.commit(r, "pr")
        self.git(r, "switch", "-q", "main")
        self.write(r, "main-only.md", "既存のポインター\n".encode())
        main = self.commit(r, "main-only")
        self.git(r, "switch", "-q", "pr")
        self.run_check(r, main, pr)
        self.expect_rc(0)
        self.run_check(r, "--all")
        self.expect_rc(1)
        self.expect_out("edit.md:1: サーバ -> サーバー")  # katakana: ignore
        self.expect_out("main-only.md:1: ポインタ -> ポインター")  # katakana: ignore

    def test_same_line_occurrence_matching(self):
        """出現ごとに照合し、正しい表記は指摘せず、同じ行に正しい表記と省略形があれば後者だけを指摘する"""
        r = self.new_repo()
        self.write(r, "a.md", "サーバーだけを置く\nサーバーとサーバを同じ行に置く\n前のサーバーと後ろのサーバー\n".encode())  # katakana: ignore
        self.commit(r, "init")
        self.run_check(r, "--all")
        self.expect_rc(1)
        self.expect_out("a.md:2: サーバ -> サーバー")  # katakana: ignore
        self.expect_no_out("a.md:1:")
        self.expect_no_out("a.md:3:")

    def test_exceptions_and_compounds(self):
        """例外の表の語は指摘せず、同じ行の別の省略形や例外に無い複合語は指摘する"""
        r = self.new_repo()
        self.write(r, "a.md", "アカウンタビリティとアダプタビリティとアダプタブルとエディタブルとサーバントとバッファローとユーザビリティとモニタリングとフィルタリングとマスタリングとバッファリング\n".encode())  # katakana: ignore
        self.write(r, "a.md", "ユーザビリティの高いユーザ向け画面\n".encode(), append=True)  # katakana: ignore
        self.write(r, "a.md", "サーバレスとコンテナイメージ\n".encode(), append=True)  # katakana: ignore
        self.commit(r, "init")
        self.run_check(r, "--all")
        self.expect_rc(1)
        self.expect_no_out("a.md:1:")
        self.expect_out("a.md:2: ユーザ -> ユーザー")  # katakana: ignore
        self.expect_out("a.md:3: サーバ -> サーバー")  # katakana: ignore
        self.expect_out("a.md:3: コンテナ -> コンテナー")  # katakana: ignore

    def test_ignore_marker_and_y_words_and_tables(self):
        """katakana: ignore のある行、語末が -y の語、表そのもののファイルは指摘しない"""
        r = self.new_repo()
        self.write(r, "a.md", "外部のエラー文: サーバが見つかりません <!-- katakana: ignore -->\n".encode())
        self.write(r, "a.sh", 'msg="コンテナ停止" # katakana: ignore\n'.encode())
        self.write(r, "y.md", "ディレクトリとリポジトリとメモリとカテゴリとライブラリ\n".encode())
        self.write(r, "ci/katakana/words.tsv", "サーバ\tサーバー\n".encode())  # katakana: ignore
        self.write(r, "ci/katakana/exceptions.txt", "ユーザビリティ\n".encode())  # katakana: ignore
        self.commit(r, "init")
        self.run_check(r, "--all")
        self.expect_rc(0)

    def test_github_annotations(self):
        """GITHUB_ACTIONS=true のときは ::error file=...,line=...:: の注釈の形で出し、ファイル名の , : % をエスケープする"""
        r = self.new_repo()
        self.write(r, "a,b:c%.md", "1 行目\nポインタを渡す\n".encode())  # katakana: ignore
        self.commit(r, "init")
        self.run_check(r, "--all", gha=True)
        self.expect_rc(1)
        self.expect_out("::error file=a%2Cb%3Ac%25.md,line=2::ポインタ -> ポインター")  # katakana: ignore

    def test_deleted_binary_rename_and_errors(self):
        """削除したファイル・バイナリのファイル・改名しただけの既存の行で落ちず、不正な引数では exit 2 にする"""
        r = self.new_repo()
        self.write(r, "gone.md", "消すサーバの行\n".encode())  # katakana: ignore
        self.write(r, "keep.md", "1 行目の説明文\n2 行目の説明文\nもとからあるブラウザの行\n4 行目の説明文\n".encode())  # katakana: ignore
        base = self.commit(r, "base")
        self.git(r, "rm", "-q", "gone.md")
        self.git(r, "mv", "keep.md", "moved.md")
        self.write(r, "moved.md", "新しく足したブラウザーの行\n".encode(), append=True)
        self.write(r, "bin.dat", "サーバ\n".encode() + b"\x00\n")  # katakana: ignore
        os.symlink("サーバ.md", r / "link.md")  # katakana: ignore
        head = self.commit(r, "head")
        self.run_check(r, base, head)
        self.expect_rc(0)
        self.run_check(r, "--all")
        self.expect_rc(1)
        self.expect_out("moved.md:3: ブラウザ -> ブラウザー")  # katakana: ignore
        self.expect_no_out("bin.dat")
        self.expect_no_out("link.md")
        self.run_check(r, base, MISSING40)
        self.expect_rc(2)
        self.expect_out(f"head ({MISSING40}) が commit ではない")
        self.run_check(r, ZERO40, MISSING40)
        self.expect_rc(2)
        self.expect_out(f"head ({MISSING40}) が commit ではない")
        self.run_check(r, "", head)
        self.expect_rc(2)
        self.expect_out("base () が commit ではない")
        self.run_check(r, "not-a-ref", head)
        self.expect_rc(2)
        self.expect_out("base (not-a-ref) が commit ではない")
        self.run_check(r, "1234567", head)
        self.expect_rc(2)
        self.expect_out("base (1234567) が commit ではない")
        tree = self.git(r, "rev-parse", f"{head}^{{tree}}")
        self.run_check(r, tree, head)
        self.expect_rc(2)
        self.expect_out(f"base ({tree}) が commit ではない")
        self.write(r, "later.md", "あとから足したサーバ\n".encode())  # katakana: ignore
        later = self.commit(r, "later")
        self.write(r, "ok.md", "問題の無い行\n".encode())
        self.commit(r, "latest")
        self.run_check(r, base, head)
        self.expect_rc(0)
        self.expect_no_out("later.md")
        self.run_check(r, head, later)
        self.expect_rc(1)
        self.expect_out("later.md:1: サーバ -> サーバー")  # katakana: ignore
        self.expect_no_out("ok.md")

    def test_dash_filename_and_following_files(self):
        """直下に「-」というファイルがあっても標準入力として読まれず、後ろのファイルも検査される"""
        r = self.new_repo()
        self.write(r, "a.md", "最初のファイル\n".encode())
        base = self.commit(r, "base")
        self.write(r, "-", "サーバ\n".encode())  # katakana: ignore
        self.write(r, "z.md", "コンテナ\n".encode())  # katakana: ignore
        head = self.commit(r, "head")
        for args in ((base, head), ("--all",)):
            self.run_check(r, *args)
            self.expect_rc(1)
            self.expect_out("-:1: サーバ -> サーバー")  # katakana: ignore
            self.expect_out("z.md:1: コンテナ -> コンテナー")  # katakana: ignore

    def test_working_tree_encoding_utf16le(self):
        """working-tree-encoding で作業ツリーがバイナリに見えるファイルも git の blob から検査する"""
        r = self.new_repo()
        self.write(r, ".gitattributes", b"utf16.md working-tree-encoding=UTF-16LE\n")
        self.write(r, "utf16.md", "最初の行\n".encode("utf-16-le"))
        base = self.commit(r, "base")
        self.write(r, "utf16.md", "最初の行\nサーバを足す\n".encode("utf-16-le"))  # katakana: ignore
        head = self.commit(r, "head")
        for args in ((base, head), ("--all",)):
            self.run_check(r, *args)
            self.expect_rc(1)
            self.expect_out("utf16.md:2: サーバ -> サーバー")  # katakana: ignore

    def test_typechange_symlink_and_file(self):
        """symlink からファイルへの typechange で見出しを 0 行目として誤照合せず、ファイルから symlink への typechange は外す"""
        r = self.new_repo()
        self.write(r, "target.md", "通常の内容\n".encode())
        os.symlink("target.md", r / "サーバ.md")  # katakana: ignore
        self.write(r, "to-link.md", "消える前にあった行\n".encode())
        base = self.commit(r, "base")
        os.remove(r / "サーバ.md")  # katakana: ignore
        self.write(r, "サーバ.md", "1 行目は正しいサーバー\n2 行目はサーバ\n".encode())  # katakana: ignore
        os.remove(r / "to-link.md")
        os.symlink("サーバ.md", r / "to-link.md")  # katakana: ignore
        head = self.commit(r, "head")
        self.run_check(r, base, head)
        self.expect_rc(1)
        self.expect_no_out("サーバ.md:0:")  # katakana: ignore
        self.expect_no_out("サーバ.md:1:")  # katakana: ignore
        self.expect_out("サーバ.md:2: サーバ -> サーバー")  # katakana: ignore
        self.expect_no_out("to-link.md")

    def test_interhunk_context_line_numbers(self):
        """diff.interHunkContext と diff.suppressBlankEmpty=true で空の文脈行を含む hunk がまとまっても、文脈行の分だけ行番号を進められる"""
        r = self.new_repo()
        self.write(r, "doc.md", "1 行目\n2 行目\n\n4 行目\n5 行目\n6 行目\n".encode())
        base = self.commit(r, "base")
        self.write(r, "doc.md", "1 行目\nサーバの行\n\n4 行目\n5 行目\nコンテナの行\n".encode())  # katakana: ignore
        head = self.commit(r, "head")
        self.git(r, "config", "diff.interHunkContext", "5")
        self.git(r, "config", "diff.suppressBlankEmpty", "true")
        self.run_check(r, base, head)
        self.expect_rc(1)
        self.expect_out("doc.md:2: サーバ -> サーバー")  # katakana: ignore
        self.expect_out("doc.md:6: コンテナ -> コンテナー")  # katakana: ignore

    def test_late_nul_detected_beyond_8000_bytes(self):
        """8000 バイト境界 (オフセット 7999 はバイナリ、8000 はテキスト) と、行途中の NUL の後ろを差分・新規・--all で検査できる"""
        r = self.new_repo()
        self.write(r, "mod-nul.md", b"ok\n" + repeat_a(159, 46) + b"\n")
        base = self.commit(r, "base")
        self.write(r, "bin-at-7999.dat", "サーバ\n".encode() + repeat_a(159, 39) + b"\x00\n")  # katakana: ignore
        self.write(r, "nul-at-8000.md", "サーバ\n".encode() + repeat_a(159, 38) + b"\nx\x00" + "サーバ tail\n".encode())  # katakana: ignore
        self.write(r, "mod-nul.md", b"x\x00" + "サーバ tail\n".encode(), append=True)  # katakana: ignore
        head = self.commit(r, "head")
        for args in ((base, head), ("--all",)):
            self.run_check(r, *args)
            self.expect_rc(1)
            self.expect_no_out("bin-at-7999.dat")
            self.expect_out("nul-at-8000.md:1: サーバ -> サーバー")  # katakana: ignore
            self.expect_out("nul-at-8000.md:162: サーバ -> サーバー")  # katakana: ignore
            self.expect_out("mod-nul.md:162: サーバ -> サーバー")  # katakana: ignore

    def test_large_blob_beyond_pipe_buffer(self):
        """パイプのバッファーを超える大きさ (約 200 KB) の blob で、末尾近くまで差分・新規・--all で検査できる"""
        r = self.new_repo()
        self.write(r, "large-mod.md", "先頭はOK\n".encode() + repeat_a(4000, 0))
        base = self.commit(r, "base")
        self.write(r, "large-add.md", "1 行目のポインタ\n".encode() + repeat_a(4000, 0) + "末尾のブラウザ\n".encode())  # katakana: ignore
        self.write(r, "large-mod.md", "1 行目のサーバ\n".encode() + repeat_a(4000, 0) + "末尾のコンテナ\n".encode())  # katakana: ignore
        head = self.commit(r, "head")
        for args in ((base, head), ("--all",)):
            self.run_check(r, *args)
            self.expect_rc(1)
            self.expect_out("large-add.md:1: ポインタ -> ポインター")  # katakana: ignore
            self.expect_out("large-add.md:4002: ブラウザ -> ブラウザー")  # katakana: ignore
            self.expect_out("large-mod.md:1: サーバ -> サーバー")  # katakana: ignore
            self.expect_out("large-mod.md:4002: コンテナ -> コンテナー")  # katakana: ignore

    def test_missing_base_skips(self):
        """base がすべて 0 または存在しない 40/64 桁の SHA のときは、省略形があっても検査せず notice で exit 0 にする"""
        r = self.new_repo()
        self.write(r, "doc.md", "サーバの記述\n".encode())  # katakana: ignore
        self.commit(r, "base")
        self.write(r, "added.md", "コンテナの記述\n".encode())  # katakana: ignore
        head = self.commit(r, "head")
        self.run_check(r, "--all")
        self.expect_rc(1)
        self.expect_out("doc.md:1: サーバ -> サーバー")  # katakana: ignore
        self.expect_out("added.md:1: コンテナ -> コンテナー")  # katakana: ignore
        for b in (ZERO40, ZERO64, MISSING40, MISSING64):
            self.run_check(r, b, head)
            self.expect_rc(0)
            self.expect_out(f"比べる元が無いので検査しない (base: {b})")
            self.expect_no_out("::notice::")
            self.expect_no_out("doc.md")
            self.expect_no_out("added.md")
            self.run_check(r, b, head, gha=True)
            self.expect_rc(0)
            self.expect_out(f"::notice::比べる元が無いので検査しない (base: {b})")
            self.expect_no_out("doc.md")
            self.expect_no_out("added.md")

    def test_shallow_clone_missing_base_fails(self):
        """shallow clone で境界の外にある commit を base に渡したときは、skip せず exit 2 にする"""
        r = self.new_repo()
        self.write(r, "a.md", "1 つ目の行\n".encode())
        base = self.commit(r, "base")
        self.write(r, "a.md", "2 つ目の行\n".encode(), append=True)
        head = self.commit(r, "head")
        shallow = Path(tempfile.mkdtemp(dir=self.work, prefix="shallow.")) / "repo"
        subprocess.run(["git", "clone", "-q", "--depth", "1", f"file://{r}", str(shallow)], env=BASE_ENV, check=True)
        self.run_check(shallow, base, head)
        self.expect_rc(2)
        self.expect_out(f"base ({base}) が commit ではない")
        self.expect_no_out("比べる元が無いので検査しない")

    # ---- 足したケース

    def test_crlf_and_lone_cr(self):
        """CRLF の行は行末の CR を外して照らし、行の途中の CR は行を分けない (後ろの行の番号がずれない)"""
        r = self.new_repo()
        self.write(r, "a.md", b"")
        base = self.commit(r, "base")
        self.write(r, "a.md", "1 行目\r\nサーバの行\r\n前\rうしろ\nコンテナの行\n".encode())  # katakana: ignore
        head = self.commit(r, "head")
        for args in ((base, head), ("--all",)):
            self.run_check(r, *args)
            self.expect_rc(1)
            self.expect_out("a.md:2: サーバ -> サーバー")  # katakana: ignore
            self.expect_out("a.md:4: コンテナ -> コンテナー")  # katakana: ignore
            self.expect_no_out("a.md:5:")

    def test_non_utf8_content_and_file_name(self):
        """UTF-8 でない中身とファイル名でも落ちず、ファイル名はそのバイト列のまま出す"""
        r = self.new_repo()
        self.write(r, "latin1.md", b"caf\xe9 " + "サーバ\n".encode())  # katakana: ignore
        self.commit(r, "base")
        # macOS の APFS は UTF-8 でないファイル名を作れないので、作業ツリーを通さず index に直接載せる
        sha = subprocess.run(["git", "-C", str(r), "hash-object", "-w", "--stdin"], input="コンテナ\n".encode(), env=BASE_ENV, capture_output=True, check=True).stdout.decode().strip()  # katakana: ignore
        subprocess.run([b"git", b"-C", os.fsencode(r), b"update-index", b"--add", b"--cacheinfo", b"100644," + sha.encode() + b",\xe9.md"], env=BASE_ENV, check=True)
        subprocess.run(["git", "-C", str(r), "commit", "-q", "-m", "non-utf8 name"], env=BASE_ENV, check=True)
        head = self.git(r, "rev-parse", "HEAD")
        self.run_check(r, "--all")
        self.expect_rc(1)
        self.expect_out("latin1.md:1: サーバ -> サーバー")  # katakana: ignore
        self.expect_out(b"\xe9.md:1: " + "コンテナ -> コンテナー".encode())  # katakana: ignore
        self.run_check(r, f"{head}~1", head)
        self.expect_rc(1)
        self.expect_out(b"\xe9.md:1: " + "コンテナ -> コンテナー".encode())  # katakana: ignore
        self.expect_no_out("latin1.md")
        self.run_check(r, f"{head}~1", head, gha=True)
        self.expect_rc(1)
        self.expect_out(b"::error file=\xe9.md,line=1::" + "コンテナ -> コンテナー".encode())  # katakana: ignore

    def test_entry_point_check_sh(self):
        """入口の check.sh は引数をそのまま check.py へ渡し、終了コード 0・1・2 をそのまま返す"""
        r = self.new_repo()
        self.write(r, "ok.md", "正しいサーバー\n".encode())
        clean = self.commit(r, "clean")
        self.write(r, "ng.md", "コンテナ\n".encode())  # katakana: ignore
        dirty = self.commit(r, "dirty")
        sh = ["sh", str(CHECK_SH)]
        self.run_check(r, ZERO40, clean, cmd=sh)
        self.expect_rc(0)
        self.run_check(r, clean, dirty, cmd=sh)
        self.expect_rc(1)
        self.expect_out("ng.md:1: コンテナ -> コンテナー")  # katakana: ignore
        self.run_check(r, "a", "b", "c", cmd=sh)
        self.expect_rc(2)

    def _bin_with(self, names) -> Path:
        """check.sh が使うコマンドだけを置いた PATH の置き場を作る"""
        d = Path(tempfile.mkdtemp(dir=self.work, prefix="bin."))
        for n in names:
            os.symlink(shutil.which(n), d / n)
        return d

    def test_entry_point_without_usable_python(self):
        """入口の check.sh は、Python が無いときも、3.10 の確かめに通らない python3 (ストアの代役など) しか無いときも exit 2 にする"""
        r = self.new_repo()
        self.commit(r, "init")
        sh = ["/bin/sh", str(CHECK_SH)]
        bare = self._bin_with(["dirname", "uname"])
        self.run_check(r, "--all", cmd=sh, env={**BASE_ENV, "PATH": str(bare)})
        self.expect_rc(2)
        self.expect_out("error: Python 3.10 以上が見つからない")
        fake = self._bin_with(["dirname", "uname"])
        (fake / "python3").write_text("#!/bin/sh\nexit 9009\n")
        (fake / "python3").chmod(0o755)
        self.run_check(r, "--all", cmd=sh, env={**BASE_ENV, "PATH": str(fake)})
        self.expect_rc(2)
        self.expect_out("error: Python 3.10 以上が見つからない")

    @unittest.skipUnless(sys.platform == "darwin", "macOS の /usr/bin/python3 を避ける扱いだけを見る")
    def test_entry_point_prefers_mise_over_system_python_on_macos(self):
        """macOS で PATH の python3 が /usr/bin/python3 に解けるときは、それを使わず mise の Python で流す"""
        r = self.new_repo()
        self.write(r, "ng.md", "コンテナ\n".encode())  # katakana: ignore
        self.commit(r, "init")
        bin_dir = self._bin_with(["dirname", "uname"])
        marker = self.work / "mise-python-used"
        # mise which python3 が返す Python は、使われた印を残してから本物の Python を起動する
        good = bin_dir / "mise-python"
        # 版の確かめ (-c) でも起動されるので、check.py を流したときだけ印を残す
        good.write_text(f"#!/bin/sh\ncase \"$1\" in *check.py) touch '{marker}' ;; esac\nexec '{sys.executable}' \"$@\"\n")
        good.chmod(0o755)
        (bin_dir / "mise").write_text(f"#!/bin/sh\n[ \"$1 $2\" = 'which python3' ] && echo '{good}' && exit 0\nexit 1\n")
        (bin_dir / "mise").chmod(0o755)
        self.run_check(r, "--all", cmd=["/bin/sh", str(CHECK_SH)], env={**BASE_ENV, "PATH": f"{bin_dir}:/usr/bin:/bin"})
        self.expect_rc(1)
        self.expect_out("ng.md:1: コンテナ -> コンテナー")  # katakana: ignore
        self.assertTrue(marker.exists(), "mise の Python ではなく /usr/bin/python3 で流れた")

    def test_copied_file_checked_whole(self):
        """複製したファイルは足したファイルとして扱い、元からあった行も含めて丸ごと検査する"""
        r = self.new_repo()
        body = "".join(f"{i} 行目の説明文\n" for i in range(1, 30)) + "元からあるサーバの行\n"  # katakana: ignore
        self.write(r, "a.md", body.encode())
        base = self.commit(r, "base")
        self.write(r, "b.md", body.encode())
        head = self.commit(r, "head")
        self.run_check(r, base, head)
        self.expect_rc(1)
        self.expect_out("b.md:30: サーバ -> サーバー")  # katakana: ignore
        self.expect_no_out("a.md")

if __name__ == "__main__":
    unittest.main(verbosity=2)
