"""check.py (と入口の check.sh) の振る舞いを、使い捨ての git リポジトリで確かめる。

使い方: python3 ci/bash-compat/test.py
"""

import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
CHECK = HERE / "check.py"
CHECK_SH = HERE / "check.sh"
REPO_ROOT = Path(
    subprocess.run(["git", "-C", str(HERE), "rev-parse", "--show-toplevel"], capture_output=True, text=True, check=True).stdout.strip()
)

# 利用者の git 設定 (diff.interHunkContext や core.autocrlf 等) の影響を切る。
# CI の step には GITHUB_ACTIONS=true が入るので外し、注釈の形を確かめるテストだけが明示して渡す
BASE_ENV = {k: v for k, v in os.environ.items() if k != "GITHUB_ACTIONS"}
BASE_ENV["GIT_CONFIG_GLOBAL"] = "/dev/null"
BASE_ENV["GIT_CONFIG_NOSYSTEM"] = "1"

ZERO40 = "0" * 40
ZERO64 = "0" * 64
MISSING40 = "1234567890abcdef1234567890abcdef12345678"
MISSING64 = "1234567890abcdef1234567890abcdef1234567890abcdef1234567890abcdef"


class BashCompatCheckTest(unittest.TestCase):
    def setUp(self):
        temp_root = REPO_ROOT / ".temp" / "bash-compat-test"
        temp_root.mkdir(parents=True, exist_ok=True)
        self._work = tempfile.TemporaryDirectory(dir=temp_root, prefix="run.")
        self.work = Path(self._work.name)
        self.out = b""
        self.stdout = b""
        self.stderr = b""
        self.rc = None

    def tearDown(self):
        self._work.cleanup()

    def new_repo(self) -> Path:
        """CI には git の identity が無く、手元は署名に agent が要るため、local の config にだけ identity と署名なしを書く。"""
        r = Path(tempfile.mkdtemp(dir=self.work, prefix="repo."))
        self.git(r, "init", "-q", "-b", "main")
        self.git(r, "config", "user.name", "t")
        self.git(r, "config", "user.email", "t@example.invalid")
        self.git(r, "config", "commit.gpgsign", "false")
        return r

    def git(self, r: Path, *args: str) -> str:
        res = subprocess.run(["git", "-C", str(r), *args], env=BASE_ENV, capture_output=True, check=True)
        return res.stdout.decode("utf-8", "surrogateescape").strip()

    def write(self, r: Path, name: str | bytes, data: bytes, append: bool = False):
        if isinstance(name, bytes):
            path = os.path.join(os.fsencode(r), name)
            parent = os.path.dirname(path)
            if parent:
                os.makedirs(parent, exist_ok=True)
            with open(path, "ab" if append else "wb") as f:
                f.write(data)
            return
        path_p = r / name
        path_p.parent.mkdir(parents=True, exist_ok=True)
        with open(path_p, "ab" if append else "wb") as f:
            f.write(data)

    def commit(self, r: Path, msg: str) -> str:
        self.git(r, "add", "-A")
        self.git(r, "commit", "-q", "--allow-empty", "-m", msg)
        return self.git(r, "rev-parse", "HEAD")

    def run_check(self, d: Path, *args: str, gha: bool = False, cmd: list[str] | None = None, env: dict[str, str] | None = None):
        run_env = dict(env if env is not None else BASE_ENV)
        if gha:
            run_env["GITHUB_ACTIONS"] = "true"
        argv = (cmd if cmd is not None else [sys.executable, str(CHECK)]) + list(args)
        res = subprocess.run(argv, cwd=d, env=run_env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.stdout = res.stdout
        self.stderr = res.stderr
        self.out = res.stdout + res.stderr
        self.rc = res.returncode

    def expect_rc(self, want: int):
        self.assertEqual(self.rc, want, self.out.decode("utf-8", "replace"))

    def expect_out(self, want: str | bytes, target: bytes | None = None):
        haystack = self.out if target is None else target
        needle = want.encode() if isinstance(want, str) else want
        self.assertIn(needle, haystack, haystack.decode("utf-8", "replace"))

    def expect_no_out(self, want: str | bytes, target: bytes | None = None):
        haystack = self.out if target is None else target
        needle = want.encode() if isinstance(want, str) else want
        self.assertNotIn(needle, haystack, haystack.decode("utf-8", "replace"))

    # ---- ShellCheck 検査と対象選択

    def test_shellcheck_detects_warning_and_bash4_syntax_allowed(self):
        """bash 3.2 検査と bash 4 grep を外し、bash 4+ 構文や既存の linux-only / ignore コメントを通しつつ ShellCheck 警告を検出する。"""
        r = self.new_repo()
        self.write(
            r,
            "ok.sh",
            b"#!/bin/bash\n# bash-compat: linux-only\ndeclare -A m=()\nmapfile -t a < /dev/null\necho \"${a[@]}\" \"${#m[@]}\" # bash-compat: ignore\n",
        )
        self.commit(r, "init")
        env = dict(BASE_ENV)
        env["BASH32"] = "/nonexistent/bash"
        env["SHELLCHECK"] = ""
        self.run_check(r, "--all", env=env)
        self.expect_rc(0)
        self.expect_out("shellcheck ")

        self.write(r, "bad.sh", b"d=/tmp\ncd $d\n")
        head = self.commit(r, "add bad without shebang")
        self.run_check(r, "--all")
        self.expect_rc(1)
        self.expect_out("bad.sh:2: shellcheck: ")
        self.expect_out("SC2164")

        # 差分モードで既存の linux-only / ignore コメントを足しても警告・エラーにならない
        self.write(
            r,
            "diff_ok.sh",
            b"#!/bin/bash\n# bash-compat: linux-only\ndeclare -A m=()\necho \"${#m[@]}\" # bash-compat: ignore\n",
        )
        head2 = self.commit(r, "add diff_ok")
        self.run_check(r, head, head2)
        self.expect_rc(0)
        self.expect_no_out("warning:")

    def test_shellcheck_follows_source(self):
        """source= の指示をスクリプトの場所から辿り、隣のファイルが使う変数を SC2034 にしない。"""
        r = self.new_repo()
        self.write(r, "lib/common.sh", b'#!/bin/bash\necho "$GREETING"\n')
        self.write(
            r,
            "bin/main.sh",
            b'#!/bin/bash\nGREETING=hello\n# shellcheck source=../lib/common.sh\n. "$(dirname -- "$0")/../lib/common.sh"\n',
        )
        self.commit(r, "init")
        self.run_check(r, "--all")
        self.expect_rc(0)
        self.expect_no_out("SC2034")

    def test_dash_filename_checked_not_stdin(self):
        """リポジトリ直下のファイル名 "-" を標準入力ではなく実ファイルとして検査する。"""
        r = self.new_repo()
        self.write(r, "-", b"#!/bin/sh\nd=/tmp\ncd $d\n")
        self.commit(r, "init")
        self.run_check(r, "--all")
        self.expect_rc(1)
        self.expect_out("-:3: shellcheck: ")
        self.expect_out("SC2164")

    def test_extensionless_and_env_shebang_variants(self):
        """env のオプション・変数指定・CRLF の shebang を拾い、zsh と他拡張子 polyglot を外す。"""
        r = self.new_repo()
        self.write(r, "t1", b"#!/usr/bin/env -S LC_ALL=C bash\nd=/tmp\ncd $d\n")
        self.write(r, "t2", b"#!/usr/bin/env -i bash\nd=/tmp\ncd $d\n")
        self.write(r, "t3", b"#!/bin/env bash\nd=/tmp\ncd $d\n")
        self.write(r, "t4", b"#!/usr/bin/env -C /tmp bash\nd=/tmp\ncd $d\n")
        self.write(r, "t5", b"#!/usr/bin/env --split-string=bash\nd=/tmp\ncd $d\n")
        self.write(r, "t6", b"#!/bin/bash\r\nd=/tmp\r\ncd $d\r\n")
        self.write(r, "t7.sh", b"#!/usr/bin/env -S -iu zsh bash\nd=/tmp\ncd $d\n")
        self.write(r, "t8.sh", b"#!/usr/bin/env --split-string=-u zsh bash\nd=/tmp\ncd $d\n")
        self.write(r, "t9", b"#!/usr/bin/env -Sbash\nd=/tmp\ncd $d\n")
        self.write(r, "t10", b"#!/usr/bin/env -S 'bash'\nd=/tmp\ncd $d\n")
        self.write(r, "t11", b"#!/usr/bin/env -S -iP /bin:/usr/bin bash\nd=/tmp\ncd $d\n")
        self.write(r, "t12", b"#!/usr/bin/env -uS bash\nd=/tmp\ncd $d\n")
        self.write(r, "t13", b"#!/usr/bin/env -S -i --split-string=bash\nd=/tmp\ncd $d\n")
        self.write(r, "t14", b"#!/usr/bin/env -S --ignore-signal bash\nd=/tmp\ncd $d\n")
        self.write(r, "t15", b"#!/usr/bin/env - bash\nd=/tmp\ncd $d\n")
        self.write(r, "t16", b"#!/usr/bin/env -S LC_ALL=C\\_bash\nd=/tmp\ncd $d\n")
        self.write(r, "z1", b"#!/usr/bin/env -S zsh -f\ncd $d\n")
        self.write(r, "z.zsh", b"cd $d\n")
        self.write(r, "z.sh", b"#!/usr/bin/env zsh\ncd $d\n")
        self.write(r, "tool.py", b'#!/bin/sh\n""":" ; exec python3 "$0" "$@"\nprint("hi")\n"""\n')
        self.commit(r, "init")
        self.run_check(r, "--all")
        self.expect_rc(1)
        for name in (
            "t1:3:",
            "t2:3:",
            "t3:3:",
            "t4:3:",
            "t5:3:",
            "t6:3:",
            "t7.sh:1:",
            "t8.sh:1:",
            "t9:3:",
            "t10:3:",
            "t11:3:",
            "t12:3:",
            "t13:3:",
            "t14:3:",
            "t15:3:",
            "t16:3:",
        ):
            self.expect_out(name)
        for skip in ("z1:", "z.zsh", "z.sh", "tool.py"):
            self.expect_no_out(skip)

    # ---- 差分モード・異常系

    def test_diff_checks_only_changed_and_three_dot(self):
        """変更ファイルだけを検査し、3 点差分で base 側だけの変更を除外する。"""
        r = self.new_repo()
        self.write(r, "shared.sh", b"#!/bin/bash\nd=/tmp\ncd $d\n")
        self.commit(r, "init")
        self.git(r, "switch", "-q", "-c", "pr")
        self.write(r, "pr.sh", b"#!/bin/bash\necho ok\n")
        pr = self.commit(r, "pr")
        self.git(r, "switch", "-q", "main")
        self.write(r, "shared.sh", b"#!/bin/bash\necho fixed\n")
        main = self.commit(r, "main-only")
        self.git(r, "switch", "-q", "pr")
        self.run_check(r, main, pr)
        self.expect_rc(0)
        self.expect_no_out("shared.sh")

    def test_missing_base_fallback_and_invalid_args(self):
        """全 0 や辿れない 40/64 桁 OID は --all 相当へフォールバックし、shallow・不正 base・不在 head・HEAD 不一致は exit 2。"""
        r = self.new_repo()
        self.write(r, "old.sh", b"#!/bin/bash\nd=/tmp\ncd $d\n")
        base = self.commit(r, "base")
        self.write(r, "new.sh", b"#!/bin/bash\necho ok\n")
        head = self.commit(r, "head")

        for missing in (ZERO40, ZERO64, MISSING40, MISSING64):
            self.run_check(r, missing, head)
            self.expect_rc(1)
            self.expect_out("old.sh:3: shellcheck:")
            self.expect_out("比べる元が無い")

        # 不正な ref / tree OID / 空文字は exit 2
        tree_oid = self.git(r, "rev-parse", "HEAD^{tree}")
        for bad_base in ("", "no-such-ref", tree_oid):
            self.run_check(r, bad_base, head)
            self.expect_rc(2)
            self.expect_out("が commit ではない")

        # head 不在・作業ツリー HEAD 不一致・引数不正は exit 2
        self.run_check(r, base, MISSING40)
        self.expect_rc(2)
        self.expect_out("が commit ではない")

        self.run_check(r, base, base)
        self.expect_rc(2)
        self.expect_out("作業ツリーの HEAD が")

        self.run_check(r, "--unknown")
        self.expect_rc(2)

        # shallow clone では辿れない base でフォールバックせず exit 2
        shallow = self.work / "shallow"
        subprocess.run(
            ["git", "clone", "-q", "--depth", "1", f"file://{r}", str(shallow)],
            env=BASE_ENV,
            check=True,
        )
        self.run_check(shallow, base, head)
        self.expect_rc(2)
        self.expect_out("が commit ではない")

    def test_missing_worktree_file_and_broken_symlink(self):
        """作業ツリー欠損ファイルは exit 2 にし、追跡中の壊れた symlink は誤って exit 2 にしない。"""
        r = self.new_repo()
        self.write(r, "README", b"x\n")
        base = self.commit(r, "base")
        self.write(r, "a.sh", b"#!/bin/bash\necho ok\n")
        os.symlink("nonexistent-target.sh", r / "broken.sh")
        head = self.commit(r, "head")

        # 壊れた symlink は対象外のまま exit 0
        self.run_check(r, base, head)
        self.expect_rc(0)

        # 実ファイルが作業ツリーから消えたら exit 2
        (r / "a.sh").unlink()
        self.run_check(r, base, head)
        self.expect_rc(2)
        self.expect_out("作業ツリーに無い")

    def test_shellcheck_unavailable_and_signal_crash_fail(self):
        """shellcheck 不在・exit > 1・シグナル異常終了 (負の returncode) はすべて exit 2 で止まる。"""
        r = self.new_repo()
        self.write(r, "ok.sh", b"#!/bin/bash\necho ok\n")
        self.commit(r, "init")

        env_missing = dict(BASE_ENV)
        env_missing["SHELLCHECK"] = "/nonexistent/shellcheck"
        self.run_check(r, "--all", env=env_missing)
        self.expect_rc(2)
        self.expect_out("shellcheck を起動できない")

        # --version だけ通って実ファイル検査時に SIGKILL で死ぬ偽 shellcheck
        fake = self.work / "crash-shellcheck"
        fake.write_text('#!/bin/sh\nif [ "${1:-}" = --version ]; then echo "version: 0.11.0"; exit 0; fi\nkill -9 $$\n', encoding="utf-8")
        fake.chmod(0o755)
        env_crash = dict(BASE_ENV)
        env_crash["SHELLCHECK"] = str(fake)
        self.run_check(r, "--all", env=env_crash)
        self.expect_rc(2)
        self.expect_out("で失敗した")

        # タイムアウトする偽 shellcheck (または `. /dev/zero` 相当) はハングせず exit 2
        slow = self.work / "slow-shellcheck"
        slow.write_text('#!/bin/sh\nif [ "${1:-}" = --version ]; then echo "version: 0.11.0"; exit 0; fi\nsleep 5\n', encoding="utf-8")
        slow.chmod(0o755)
        env_slow = dict(BASE_ENV)
        env_slow["SHELLCHECK"] = str(slow)
        env_slow["SHELLCHECK_TIMEOUT"] = "0.2"
        self.run_check(r, "--all", env=env_slow)
        self.expect_rc(2)
        self.expect_out("でタイムアウトした")

    # ---- 弱体化警告

    def test_weakening_changes_warn_and_config_rename(self):
        """CI 設定変更 (改名撤去を含む)・対象外化・# shellcheck 指示追加を警告する。"""
        r = self.new_repo()
        self.write(r, ".github/workflows/x.yml", b"on: push\n")
        self.write(r, "sub/.shellcheckrc", b"disable=SC1091\n")
        self.write(r, ".shellcheckrc", b"enable=all\n")
        self.write(r, "ci/bash-compat/check.py", b"# a\n")
        self.write(r, "ci/katakana/check.py", b"# a\n")
        self.write(r, "k.sh", b"#!/bin/bash\necho k\n")
        self.write(r, "m.sh", b"echo m\n")
        self.write(r, "t", b"#!/bin/bash\necho t\n")
        base = self.commit(r, "base")

        self.write(r, ".github/workflows/x.yml", b"on: pull_request\n")
        self.write(r, "sub/.shellcheckrc", b"disable=SC2086\n")
        (r / "docs").mkdir()
        self.git(r, "mv", ".shellcheckrc", "docs/old.txt")
        self.write(r, "ci/bash-compat/check.py", b"# b\n")
        self.write(r, "ci/katakana/check.py", b"# b\n")
        self.write(
            r,
            "k.sh",
            b"#!/bin/bash\n#  shellcheck  disable=SC2164\n# shellcheck source=/dev/null disable=SC2164\n# shellcheck shell=sh\necho k\n",
        )
        self.git(r, "mv", "m.sh", "m.zsh")
        self.write(r, "t", b"#!/usr/bin/env zsh\necho t\n")
        head = self.commit(r, "head")

        self.run_check(r, base, head)
        self.expect_rc(0)
        for w in (".github/workflows/x.yml", "sub/.shellcheckrc", ".shellcheckrc", "ci/bash-compat/check.py", "ci/katakana/check.py", "m.sh", "t"):
            self.expect_out(f"{w}: warning: ")
        for ln in (2, 3, 4):
            self.expect_out(f"k.sh:{ln}: warning: ")

    def test_file_wide_directive_promotion_warns(self):
        """先行コマンド行の削除で既存 # shellcheck 指示がファイル全体へ昇格したとき警告する。"""
        r = self.new_repo()
        self.write(r, "p.sh", b"#!/bin/bash\necho first\n# shellcheck disable=SC2164\ncd /tmp\n")
        base = self.commit(r, "base")

        self.write(r, "p.sh", b"#!/bin/bash\n# shellcheck disable=SC2164\necho first\ncd /tmp\ncd /var\n")
        head = self.commit(r, "head")
        self.run_check(r, base, head)
        self.expect_rc(0)
        self.expect_out("p.sh:2: warning: ShellCheck の指示がファイル全体へ効くようになった")

    def test_rename_plus_recreate_and_interhunk_context(self):
        """改名＋同名再作成で別ファイルの警告が混ざらず、diff.interHunkContext でも行番号がずれない。"""
        r = self.new_repo()
        self.write(r, "a.sh", b"#!/bin/bash\necho 1\necho 2\necho 3\necho 4\n")
        base = self.commit(r, "base")

        self.git(r, "mv", "a.sh", "b.sh")
        self.write(r, "a.sh", b"#!/bin/bash\n# shellcheck disable=SC2034\nx=1\n")
        self.write(r, "b.sh", b"#!/bin/bash\necho 1b\necho 2\necho 3\n# shellcheck disable=SC2034\necho 4\n")
        head = self.commit(r, "head")

        self.git(r, "config", "diff.interHunkContext", "5")
        self.run_check(r, base, head)
        self.expect_rc(0)
        self.expect_out("a.sh:2: warning: ")
        self.expect_out("b.sh:5: warning: ")
        self.expect_no_out("b.sh:2: warning: ")

    def test_gitattributes_and_plusplus_and_untarget_transitions(self):
        """-diff 貫通・++ 行・改名無警告・非対象→対象化・symlink→通常ファイル T typechange・*.sh ディレクトリー非対象を検証する。"""
        r = self.new_repo()
        self.write(r, "j.sh", b"#!/bin/bash\necho j\n")
        self.write(r, "p.sh", b"#!/bin/bash\n# shellcheck disable=SC2086\nx=1\necho $x\n")
        self.write(r, "notes.txt", b"# notes\n# shellcheck disable=SC2034\n")
        os.symlink("# shellcheck disable=SC2086", r / "sym_target.sh")
        os.symlink("#!/bin/bash", r / "run.command")
        self.write(r, "dir.sh/sub.txt", b"x\n")
        self.write(r, "keep.sh", b"#!/bin/bash\necho ok\n")
        os.symlink("keep.sh", r / "link.sh")
        self.write(r, "poly.py", b'#!/bin/sh\n""":" ; exec python3 "$0" "$@"\nprint("v1")\n"""\n')
        self.write(r, "switch.command", b"#!/bin/zsh\necho a\n")
        base = self.commit(r, "base")

        self.write(r, ".gitattributes", b"*.sh -diff\n")
        self.write(r, "j.sh", b'#!/bin/bash\n: <<"X"\n++ # shellcheck disable=SC2034\nX\necho j\n')
        self.git(r, "mv", "p.sh", "q.sh")
        self.git(r, "mv", "notes.txt", "deploy.sh")
        (r / "sym_target.sh").unlink()
        self.write(r, "sym_target.sh", b"#!/bin/bash\n# shellcheck disable=SC2086\nx=1\necho $x\n")
        (r / "run.command").unlink()
        self.write(r, "run.command", b"#!/bin/bash\necho hi\n")
        self.write(r, "added.command", b"#!/bin/bash\necho new\n")
        self.write(r, "switch.command", b"#!/bin/bash\necho b\n")
        self.write(r, "poly.py", b'#!/bin/sh\n""":" ; exec python3 "$0" "$@"\nprint("v2")\n"""\n')
        shutil.rmtree(r / "dir.sh")
        (r / "link.sh").unlink()
        head = self.commit(r, "head")

        self.run_check(r, base, head)
        self.expect_rc(0)
        self.expect_out(".gitattributes: warning: ")
        self.expect_out("j.sh:3: warning: ")
        self.expect_out("deploy.sh:2: warning: ")
        self.expect_out("sym_target.sh:2: warning: ")
        self.expect_out("run.command: warning: ")
        self.expect_out("added.command: warning: ")
        self.expect_out("switch.command: warning: ")
        self.expect_no_out("poly.py:")
        self.expect_no_out("q.sh:")
        self.expect_no_out("dir.sh:")
        self.expect_no_out("link.sh:")

    def test_deleted_warnings_come_last(self):
        """削除された対象の警告は他の警告より後ろに出す。"""
        r = self.new_repo()
        for n in (1, 2, 3):
            self.write(r, f"d{n}.sh", f"#!/bin/bash\necho {n}\n".encode())
        self.write(r, "k.sh", b"#!/bin/bash\necho k\n")
        base = self.commit(r, "base")
        self.git(r, "rm", "-q", "d1.sh", "d2.sh", "d3.sh")
        self.write(r, "k.sh", b"#!/bin/bash\n# shellcheck disable=SC2034\necho k\n")
        head = self.commit(r, "head")
        self.run_check(r, base, head)
        self.expect_rc(0)
        warn_lines = [ln for ln in self.stdout.splitlines() if b": warning: " in ln]
        self.assertTrue(warn_lines and warn_lines[0].startswith(b"k.sh:2: warning: "), warn_lines)
        self.assertEqual(len(warn_lines), 4, warn_lines)

    # ---- エスケープと GitHub Actions 注釈

    def test_local_and_gha_escaping(self):
        """改行・CR・ESC・UTF-8 C1 (\\xc2\\x9b)・,・:・%・\\ を含むファイル名で注釈注入と端末制御文字出力を防ぐ。"""
        r = self.new_repo()
        self.write(r, "README", b"x\n")
        base = self.commit(r, "base")

        weird_local = b"evil\n\rzz\x1b[2K\xc2\x9b31m.sh"
        backslash = b"back\\slash.sh"
        comma_colon = b"a,b:c%d.sh"
        for name in (weird_local, backslash, comma_colon):
            self.write(r, name, b"#!/bin/bash\n# shellcheck disable=SC2034\nd=/tmp\ncd $d\n")
        head = self.commit(r, "head")

        # ローカル出力
        self.run_check(r, base, head)
        self.expect_rc(1)
        self.expect_out(b"evil\\n\\rzz?[2K?31m.sh:4: shellcheck: ", self.stdout)
        self.expect_no_out(b"\x1b", self.stdout)
        self.expect_no_out(b"\xc2\x9b", self.stdout)
        self.assertFalse(any(ln.startswith(b"zz") for ln in self.stdout.splitlines()))
        self.expect_out(b"back\\slash.sh:4: shellcheck: ", self.stdout)
        self.expect_no_out(b"back\\\\slash.sh", self.stdout)

        # GitHub Actions 注釈 (::notice / ::warning / ::error すべて制御文字なし)
        self.run_check(r, base, head, gha=True)
        self.expect_rc(1)
        self.expect_out(b"::notice::shellcheck ", self.stdout)
        self.expect_out(b"::warning file=a%2Cb%3Ac%25d.sh,line=2::", self.stdout)
        self.expect_out(b"::error file=a%2Cb%3Ac%25d.sh,line=4::", self.stdout)
        self.expect_out(b"::error file=evil%0A%0Dzz?[2K?31m.sh,line=4::", self.stdout)
        self.expect_no_out(b"\x1b", self.stdout)
        self.expect_no_out(b"\xc2\x9b", self.stdout)

        # die() のエスケープ (ローカル stderr と GHA stdout)
        gone_name = b"gone\n::warning::injected\x1b[2K.sh"
        self.write(r, gone_name, b"#!/bin/bash\necho x\n")
        head2 = self.commit(r, "add gone")
        os.unlink(os.path.join(os.fsencode(r), gone_name))

        self.run_check(r, base, head2)
        self.expect_rc(2)
        self.expect_out(b"error: ", self.stderr)
        self.expect_no_out(b"\x1b", self.stderr)
        self.assertFalse(any(ln.startswith(b"::warning::injected") for ln in self.stderr.splitlines()))

        self.run_check(r, base, head2, gha=True)
        self.expect_rc(2)
        self.expect_out(b"::error::", self.stdout)
        self.expect_no_out(b"\x1b", self.stdout)
        self.assertFalse(any(ln.startswith(b"::warning::injected") for ln in self.stdout.splitlines()))

    # ---- POSIX 入口 check.sh と dotfiles 自身

    def test_wrapper_check_sh_and_missing_python(self):
        """POSIX 入口 check.sh が本体へ引数・終了コードをそのまま渡し、Python 不在時は exit 2 で止まる。"""
        r = self.new_repo()
        self.write(r, "bad.sh", b"#!/bin/bash\nd=/tmp\ncd $d\n")
        self.commit(r, "init")

        self.run_check(r, "--all", cmd=["sh", str(CHECK_SH)])
        self.expect_rc(1)
        self.expect_out("bad.sh:3: shellcheck: ")

        # Python が見つからない PATH では exit 2
        empty_bin = self.work / "empty-bin"
        empty_bin.mkdir()
        env_no_py = {"PATH": str(empty_bin)}
        self.run_check(r, "--all", cmd=["/bin/sh", str(CHECK_SH)], env=env_no_py)
        self.expect_rc(2)
        self.expect_out("Python 3.10 以上が見つからない", self.stderr)

    @unittest.skipUnless(platform.system() == "Darwin", "macOS の /usr/bin/python3 回避テスト")
    def test_wrapper_avoids_macos_system_python(self):
        """macOS では /usr/bin/python3 を避けて mise which python3 の Python を選ぶ。"""
        r = self.new_repo()
        self.write(r, "ok.sh", b"#!/bin/sh\necho ok\n")
        self.commit(r, "init")

        fake_bin = self.work / "fake-mise-bin"
        fake_bin.mkdir()
        log_file = self.work / "mise-called.txt"
        mise_stub = fake_bin / "mise"
        mise_stub.write_text(
            f'#!/bin/sh\necho "$*" > "{log_file}"\nprintf "%s\\n" "{sys.executable}"\n',
            encoding="utf-8",
        )
        mise_stub.chmod(0o755)
        sc_dir = str(Path(shutil.which("shellcheck") or "shellcheck").parent)
        env = {
            "PATH": f"/usr/bin:/bin:{fake_bin}:{sc_dir}",
            "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_CONFIG_NOSYSTEM": "1",
        }
        if "SHELLCHECK" in BASE_ENV:
            env["SHELLCHECK"] = BASE_ENV["SHELLCHECK"]
        self.run_check(r, "--all", cmd=["/bin/sh", str(CHECK_SH)], env=env)
        self.expect_rc(0)
        self.assertTrue(log_file.exists(), "mise which python3 が呼ばれていない")

    def test_dotfiles_itself_clean(self):
        """dotfiles リポジトリ自身が 0 指摘で通る。"""
        self.run_check(REPO_ROOT, "--all")
        self.expect_rc(0)


if __name__ == "__main__":
    unittest.main(verbosity=2)
