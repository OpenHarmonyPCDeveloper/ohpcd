# -*- coding: utf-8 -*-
"""扫描脚本的检查用例：在临时目录里放进各种写法的文件，核对脚本报出什么。

运行：python -I -X utf8 scripts/scan_before_commit_test.py
"""
import contextlib
import io
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.join(HERE, "scan_before_commit.py")
sys.path.insert(0, HERE)
import scan_before_commit as scanner  # noqa: E402

# 假的凭据形态拆成两段拼起来写：这个文件自己也是仓库里的文件，不能让扫描脚本把它报出来
KEY_HEADER = "-----BEGIN " + "PRIVATE KEY-----"
URL_WITH_SECRET = "mysql://user:" + "secretword@example.com/db"
DOC_PASSWORD = "登录的密码" + " `wxyz1234`"
# 命中的那些行里的取值：脚本的输出里一个都不能出现
VALUES = ("abcdefghijklmnopqrst", "abc12345", "secretword", "wxyz1234", "zhangsan", "192.168.5.5", "10.0.0.5")

# 会命中的文件
HITS = {
    "key.txt": "not a key\n" + KEY_HEADER + "\n",
    "token.txt": 'token = "abcdefghijklmnopqrst"\n'
                 'token = "abcdefghijklmnopqrst"  # scan-allow\n',
    "tests/c_test.py": 'password = "hunter2hunter"\n',
    "settings.env": "PASSWORD=abc12345\n",
    "addr.txt": "192.168.5.5\n10.0.0.5\n127.0.0.1\n1.2.3.4\n",
    "paths.txt": "C:\\Users\\zhangsan\\x\n/home/runner/work/x\n",
    "url.txt": "mysql://user:pw@db.invalid/x\n" + URL_WITH_SECRET + "\n",
    "README.md": DOC_PASSWORD + "\n",
    "CICD.pem": "x\n",
}
EXPECTED_HITS = sorted([
    ("CICD.pem", 0, "不该入库的文件名"),          # 私钥文件
    ("README.md", 1, "文档里的口令"),
    ("addr.txt", 1, "内部地址"),
    ("addr.txt", 2, "内部地址"),                  # 10.0.0.x 也是私有网段
    ("key.txt", 2, "凭据"),                       # 私钥的开头
    ("paths.txt", 1, "个人路径"),                 # /home/runner 是系统账号的目录，第 2 行不报
    ("settings.env", 1, "口令或密码赋值"),        # 配置类的文件里不带引号的写法
    ("token.txt", 1, "令牌或密钥赋值"),           # 第 2 行有 scan-allow，不报
    ("url.txt", 2, "凭据"),                       # 地址里带着账号口令；主机是 .invalid 的那一行不算
])
EXPECTED_INFO = sorted([
    ("addr.txt", 4, "其他地址"),
    ("tests/c_test.py", 1, "测试文件里的示例"),   # 测试文件里的口令赋值只列出
    ("url.txt", 1, "邮箱"),
    ("url.txt", 2, "邮箱"),
])
# 不该被扫到的文件：在跳过的目录里，或者是二进制文件。它们的内容本来都会命中
SKIPPED = {
    "bin/secret.txt": "not a key\n" + KEY_HEADER + "\n",
    ".git/config": "not a key\n" + KEY_HEADER + "\n",
    "node_modules/pkg/index.js": 'token = "abcdefghijklmnopqrst"\n',
    "__pycache__/x.pyc": "not a key\n" + KEY_HEADER + "\n",
    "blob.bin": b"\0\0\0" + ("not a key\n" + KEY_HEADER + "\n").encode("ascii"),
}


class ScanTest(unittest.TestCase):
    def setUp(self):
        self.root = tempfile.mkdtemp(prefix="scan-test-")
        self.addCleanup(shutil.rmtree, self.root, True)
        # 脚本把路径写成相对当前目录的写法，所以直接调用它的时候也把工作目录换到临时目录里
        self.addCleanup(os.chdir, os.getcwd())
        os.chdir(self.root)

    def make_tree(self, files, name):
        """在临时目录下建一个子目录，放进给定的文件。内容是文本或字节。"""
        top = os.path.join(self.root, name)
        for rel, content in files.items():
            path = os.path.join(top, rel)
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "wb") as f:
                f.write(content.encode("utf-8") if isinstance(content, str) else content)
        return top

    def set_regex_flag(self, value):
        """让脚本按已经探测过的状态运行：接下来用给定的开关，不再真的运行 git 去探测。"""
        original = scanner.REGEX_FLAG
        scanner.REGEX_FLAG = value
        self.addCleanup(setattr, scanner, "REGEX_FLAG", original)

    def run_script(self, *args):
        """在临时目录里运行脚本，返回 (退出码, 标准输出)。

        让 git 不往临时目录的上一层去找仓库：即使临时目录建在别的仓库里面，脚本也按「不在 git 仓库里」处理。
        """
        env = dict(os.environ, GIT_CEILING_DIRECTORIES=os.path.dirname(self.root))
        proc = subprocess.run([sys.executable, "-I", "-X", "utf8", SCRIPT] + list(args),
                              cwd=self.root, env=env, capture_output=True)
        return proc.returncode, proc.stdout.decode("utf-8")

    def test_hits_report_positions_not_content(self):
        self.make_tree({**HITS, **SKIPPED}, "hits")
        found, info = scanner.scan(scanner.DirectoryFiles([self.root]), None)
        # 这里把整个临时目录当作要扫的根，所以路径前面多一层 hits/
        self.assertEqual(sorted(found), [("hits/" + p, n, t) for p, n, t in EXPECTED_HITS])
        self.assertEqual(sorted(info), [("hits/" + p, n, t) for p, n, t in EXPECTED_INFO])

        code, out = self.run_script("hits")
        self.assertEqual(code, 1)
        self.assertIn("扫描范围：1 个路径下的全部文件", out)
        self.assertIn("【凭据】2 处，分布在 2 个文件", out)
        self.assertIn("key.txt:2 [凭据]", out)
        self.assertIn("CICD.pem:0 [不该入库的文件名]", out)
        self.assertIn("命中 %d 处" % len(EXPECTED_HITS), out)
        for value in VALUES:
            self.assertNotIn(value, out)

    def test_clean_tree_passes(self):
        self.make_tree({
            "main.py": 'password = None\nTOKEN = os.environ["ACCESS_TOKEN"]\n',
            "settings.ini": "host = 192.0.2.1\nlisten = 127.0.0.1\n",
            "README.md": "口令写在本机的环境文件里，不要写进仓库。\n",
        }, "clean")
        code, out = self.run_script("clean")
        self.assertEqual(code, 0)
        self.assertIn("命中 0 处", out)

    def test_scan_given_paths_outside_git(self):
        self.make_tree(HITS, "hits")
        self.make_tree({"loose.txt": "10.1.2.3\n"}, "loose")

        # 目录和文件都可以当参数；目录下的全部文件都扫
        code, out = self.run_script("hits", "loose/loose.txt")
        self.assertEqual(code, 1)
        self.assertIn("扫描范围：2 个路径下的全部文件", out)
        self.assertIn("hits/token.txt:1 [令牌或密钥赋值]", out)
        self.assertIn("loose/loose.txt:1 [内部地址]", out)

        # 只扫给定的路径：别的目录里有命中也不管
        code, out = self.run_script("loose/loose.txt")
        self.assertEqual(code, 1)
        self.assertIn("命中 1 处", out)
        self.assertNotIn("hits/", out)

    def test_no_paths_outside_git(self):
        # 不在 git 仓库里、又没有给路径：退出码 2
        code, _ = self.run_script()
        self.assertEqual(code, 2)
        code, _ = self.run_script("no-such-dir")
        self.assertEqual(code, 2)

    def test_git_files_read_git_output(self):
        """在 git 仓库里，内容来自 git 的输出。起草这个仓库的时候不建仓库，所以用一个假的 git 核对这一部分。"""
        def fake_git(repo, args):
            if args[0] == "grep":
                return "src/key.txt:2:x\nsrc/skip.txt:2:x\n"
            if args[0] == "show":
                return "first\nsecond\n"
            if args[0] == "ls-files":
                return "src/skip.txt\0src/key.txt\0"
            return None

        self.set_regex_flag("-E")
        files = scanner.GitFiles("repo", run=fake_git)
        self.assertEqual(files.grep(["x"], with_text=True), [("src/key.txt", 2, "x"), ("src/skip.txt", 2, "x")])
        self.assertEqual(files.grep(["x"], keep=lambda p: p != "src/skip.txt"), [("src/key.txt", 2)])
        self.assertEqual(files.line("src/key.txt", 2), "second")
        self.assertEqual(files.names(), ["src/skip.txt", "src/key.txt"])

    def test_path_filter_matches_files_and_directories(self):
        tracked = ["src/a.go", "src/sub/b.go", "docs/x.md"]
        keep, missing = scanner.path_filter({"src", "docs/x.md", "nope/"}, tracked)
        self.assertEqual([p for p in tracked if keep(p)], ["src/a.go", "src/sub/b.go", "docs/x.md"])
        self.assertEqual(missing, ["nope"])
        keep, missing = scanner.path_filter({"nope"}, tracked)
        self.assertIsNone(keep)
        self.assertEqual(missing, ["nope"])

    def test_git_grep_limits_search_to_given_paths(self):
        """给了路径：git grep 带上这些路径，只在这些路径下找；没给路径：命令与原来相同。"""
        seen = []

        def fake_git(repo, args):
            seen.append(list(args))
            return None

        self.set_regex_flag("-E")
        files = scanner.GitFiles("repo", run=fake_git, paths=["src", "docs/a*b.md"])
        files.grep(["x"], insensitive=True)
        args = seen[-1]
        self.assertEqual(args[:7], ["grep", "--cached", "-n", "-I", "-o", "-E", "-f"])
        self.assertEqual(args[-3:], ["--", ":(literal)src", ":(literal)docs/a*b.md"])
        self.assertLess(args.index("-f"), args.index("--"))
        self.assertLess(args.index("-i"), args.index("--"))

        files = scanner.GitFiles("repo", run=fake_git)
        files.grep(["x"])
        self.assertEqual(len(seen[-1]), 8)
        self.assertNotIn("--", seen[-1])

    def test_git_grep_uses_perl_regex_when_git_has_pcre(self):
        """git 带 PCRE 时用 -P（单行很长的文件也很快扫完）；不带时退回 -E 并提示。探测只做一次。"""
        seen = []

        def fake_git(repo, args):
            seen.append(list(args))
            return None

        self.set_regex_flag("-P")
        scanner.GitFiles("repo", run=fake_git).grep(["x"])
        self.assertEqual(seen[-1][:7], ["grep", "--cached", "-n", "-I", "-o", "-P", "-f"])

        probes = []
        real_run = scanner.subprocess.run
        err = io.StringIO()
        try:
            for code, expected in ((1, "-P"), (128, "-E")):
                scanner.REGEX_FLAG = None
                scanner.subprocess.run = lambda args, **kw: probes.append(list(args)) or subprocess.CompletedProcess(args, code)
                with contextlib.redirect_stderr(err):
                    self.assertEqual(scanner.regex_flag("repo"), expected)
                    self.assertEqual(scanner.regex_flag("repo"), expected)
        finally:
            scanner.subprocess.run = real_run
        self.assertEqual(probes, [["git", "grep", "--cached", "-q", "-P", "-e", "scan-regex-probe"]] * 2)
        self.assertEqual(err.getvalue().count("不带 PCRE"), 1)    # 只在退回 -E 的那一次提示

    def test_search_paths_skip_unmatched(self):
        """交给 git grep 的只有对上了被跟踪文件的路径；一个都对不上时是 None，调用方照旧提示、退出码 2。"""
        self.assertEqual(scanner.search_paths({"src", "../outside"}, ["../outside"]), ["src"])
        self.assertEqual(scanner.search_paths({"src/", "nope/"}, ["nope"]), ["src"])
        self.assertIsNone(scanner.search_paths({"../outside", "nope"}, ["../outside", "nope"]))


if __name__ == "__main__":
    unittest.main()
