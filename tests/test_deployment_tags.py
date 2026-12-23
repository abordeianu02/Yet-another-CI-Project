from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


SOURCE = Path(__file__).resolve().parents[1] / ".githooks" / "VersionCheck.java"


class DeploymentTagsTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.classes = tempfile.TemporaryDirectory()
        subprocess.run(["javac", "-d", cls.classes.name, str(SOURCE)], check=True)

    @classmethod
    def tearDownClass(cls):
        cls.classes.cleanup()

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.repo = Path(self.temp.name) / "repo"
        self.repo.mkdir()
        self.git("init", "-q")
        for key, value in [
            ("user.name", "Test"),
            ("user.email", "test@example.invalid"),
            ("core.hooksPath", ".no-hooks"),
            ("commit.gpgSign", "false"),
            ("tag.gpgSign", "false"),
        ]:
            self.git("config", key, value)
        self.commit("1.0.0")
        self.first = self.git("rev-parse", "HEAD")
        self.git("tag", "-a", "1.0.0", "-m", "release")
        self.commit("1.0.1-alpha.1")
        self.release = self.git("rev-parse", "HEAD")
        self.git("tag", "-a", "1.0.1-alpha.1", "-m", "release")
        self.commit("1.0.2")

    def git(self, *args):
        return subprocess.run(
            ["git", *args], cwd=self.repo, text=True, capture_output=True, check=True
        ).stdout.strip()

    def commit(self, version):
        (self.repo / "pom.xml").write_text(
            "<project><version>%s</version></project>" % version, encoding="utf-8"
        )
        self.git("add", "pom.xml")
        self.git("commit", "-q", "-m", "release")

    def deploy(self, answers):
        return subprocess.run(
            ["java", "-cp", self.classes.name, "VersionCheck", "deploy"],
            cwd=self.repo, input=answers, text=True, capture_output=True
        )

    def test_explicit_commit_and_both_environments_preserve_history(self):
        self.git("tag", "ACME_STG_1.0.0", self.first)
        result = self.deploy("ACME\ny\ny\n%s\ny\nn\n" % self.first)
        self.assertEqual(result.returncode, 0, result.stderr)
        for tag in ("ACME_STG_1.0.0", "ACME_STG_1.0.1-alpha.1", "ACME_PROD_1.0.1-alpha.1"):
            self.assertEqual(self.git("rev-parse", tag), self.first)

    def test_default_commit_is_the_version_tag(self):
        result = self.deploy("ACME\ny\nn\n\ny\nn\n")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.git("rev-parse", "ACME_STG_1.0.1-alpha.1"), self.release)

    def test_cancellation_does_not_create_tags(self):
        result = self.deploy("ACME\ny\ny\n\nn\n")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.git("tag", "--list", "ACME_*"), "")

    def test_invalid_confirmation_is_reprompted(self):
        result = self.deploy("ACME\nyes\nno\n\ntypo\nno\n")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Please answer yes or no.", result.stdout)
        self.assertEqual(self.git("tag", "--list", "ACME_*"), "")

    def test_existing_tag_prevents_creating_any_tags(self):
        self.git("tag", "ACME_PROD_1.0.1-alpha.1", self.first)
        result = self.deploy("ACME\ny\ny\n\n")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("already exists", result.stderr)
        self.assertEqual(self.git("tag", "--list", "ACME_STG_*"), "")
        self.assertEqual(self.git("rev-parse", "ACME_PROD_1.0.1-alpha.1"), self.first)

    def test_optional_push_sends_only_selected_tags(self):
        remote = Path(self.temp.name) / "remote.git"
        subprocess.run(["git", "init", "--bare", "-q", str(remote)], check=True)
        self.git("remote", "add", "origin", str(remote))
        self.git("config", "push.followTags", "true")
        result = self.deploy("ACME\ny\nn\n\ny\ny\n\n")
        self.assertEqual(result.returncode, 0, result.stderr)
        tags = subprocess.run(
            ["git", "--git-dir", str(remote), "tag", "--list"],
            text=True, capture_output=True, check=True
        ).stdout.splitlines()
        self.assertEqual(tags, ["ACME_STG_1.0.1-alpha.1"])

    def test_ordinary_push_does_not_follow_deployment_tags(self):
        remote = Path(self.temp.name) / "remote.git"
        subprocess.run(["git", "init", "--bare", "-q", str(remote)], check=True)
        self.git("remote", "add", "origin", str(remote))
        self.git("config", "push.followTags", "true")
        result = self.deploy("ACME\ny\nn\n\ny\nn\n")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.git("push", "origin", "HEAD:refs/heads/test")
        tags = subprocess.run(
            ["git", "--git-dir", str(remote), "tag", "--list", "ACME_*"],
            text=True, capture_output=True, check=True
        ).stdout.strip()
        self.assertEqual(tags, "")

    def test_deployment_tags_do_not_hide_release_baseline(self):
        self.git("tag", "ACME_STG_1.0.1-alpha.1", "HEAD")
        result = subprocess.run(
            ["java", "-cp", self.classes.name, "VersionCheck", "check",
             self.git("rev-parse", "HEAD"), "0" * 40, "new", "origin"],
            cwd=self.repo, text=True, capture_output=True
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    @unittest.skipUnless(sys.platform == "win32", "Windows installer")
    def test_installer_includes_the_deployment_wrapper(self):
        project = SOURCE.parents[1]
        result = subprocess.run(
            ["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File",
             str(project / "install.ps1"), "-Source", str(project), "-Force"],
            cwd=self.repo, text=True, capture_output=True
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.repo / ".githooks" / "tag-deployment.cmd").is_file())

    @unittest.skipUnless(sys.platform == "win32", "Windows wrapper")
    def test_windows_wrapper_runs_the_script(self):
        result = subprocess.run(
            ["cmd", "/c", str(SOURCE.parent / "tag-deployment.cmd")],
            cwd=self.repo, input="ACME\ny\nn\n\ny\nn\n",
            text=True, capture_output=True
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.git("rev-parse", "ACME_STG_1.0.1-alpha.1"), self.release)


if __name__ == "__main__":
    unittest.main()
