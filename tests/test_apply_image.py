"""Blue-green deploy script, driven against a fake Docker CLI.

Run on Linux or WSL: python3 -m unittest tests.test_apply_image -v
Prevents a deploy from sending users to a release that is not healthy, from
stopping the live release before the new one serves, and from losing the way back.
It checks the order of Docker commands only; it does not start real containers.
"""
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DIGEST = "sha256:" + "a" * 64

FAKE_DOCKER = textwrap.dedent(
    """\
    #!/usr/bin/env python3
    import os, shutil, sys
    from pathlib import Path
    args = sys.argv[1:]
    line = " ".join(args)
    env = os.environ
    color = env.get("STACK_COLOR", "")
    with open(env["FAKE_LOG"], "a") as log:
        log.write((color + "|" if color else "") + line + "\\n")
    for pattern in filter(None, env.get("FAKE_FAIL", "").split(";")):
        if all(part in (color + "|" + line) for part in pattern.split("&")):
            sys.exit(1)
    if args[0] == "create":
        print("fake-container")
    elif args[0] == "cp":
        shutil.copytree(env["FAKE_RELEASE"], args[2], dirs_exist_ok=True)
    elif args[0] == "ps":
        service = [a for a in args if a.startswith("label=com.docker.compose.service=")]
        name = service[0].split("=")[-1] if service else ""
        if name in env.get("FAKE_LEGACY", "").split(","):
            print("legacy-" + name)
    elif args[0] == "volume" and args[1] == "inspect":
        sys.exit(1)
    """
)


class ApplyImage(unittest.TestCase):
    def setUp(self):
        for tool in ("bash", "flock", "sed", "install"):
            if shutil.which(tool) is None or os.name != "posix":
                self.skipTest("needs Linux shell tools")
        self.tmp = Path(tempfile.mkdtemp(prefix="stack-apply-image-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.state = self.tmp / "state"
        self.state.mkdir()
        self.env_file = self.tmp / "compose.env"
        self.env_file.write_text("STACK_DB_PASSWORD=test\n")
        bin_dir = self.tmp / "bin"
        bin_dir.mkdir()
        docker = bin_dir / "docker"
        docker.write_text(FAKE_DOCKER)
        docker.chmod(docker.stat().st_mode | stat.S_IEXEC)
        script = (ROOT / "deploy" / "apply-image").read_text()
        script = script.replace("state=/opt/stack-deploy", f"state={self.state}")
        script = script.replace("environment=/etc/stack/compose.env", f"environment={self.env_file}")
        script = script.replace("drain_seconds=30", "drain_seconds=0").replace("sleep 2", "sleep 0")
        self.script = self.tmp / "apply-image"
        self.script.write_text(script)
        self.path = f"{bin_dir}:{os.environ['PATH']}"
        self.log = self.tmp / "docker.log"
        self.release = self.tmp / "release"
        self.release.mkdir()
        (self.release / "compose.yaml").write_text("legacy\n")

    def blue_green_image(self):
        for name in ("compose.base.yaml", "compose.app.yaml"):
            shutil.copy(ROOT / "deploy" / name, self.release / name)
        (self.release / "proxy").mkdir()
        shutil.copy(ROOT / "deploy" / "proxy" / "Caddyfile", self.release / "proxy" / "Caddyfile")

    def live(self, color):
        proxy = self.state / "proxy"
        proxy.mkdir(exist_ok=True)
        (proxy / "upstream.caddy").write_text(f"to stack-{color}-gateway:8080\n")

    def run_script(self, fail="", legacy=""):
        self.log.write_text("")
        env = dict(os.environ, PATH=self.path, FAKE_LOG=str(self.log), FAKE_RELEASE=str(self.release),
                   FAKE_FAIL=fail, FAKE_LEGACY=legacy)
        result = subprocess.run(["bash", str(self.script), DIGEST], input="", text=True,
                                capture_output=True, env=env, timeout=60)
        return result, self.log.read_text().splitlines()

    def upstream(self):
        path = self.state / "proxy" / "upstream.caddy"
        return path.read_text().strip() if path.exists() else None

    def index(self, calls, *parts):
        for number, call in enumerate(calls):
            if all(part in call for part in parts):
                return number
        self.fail(f"no call with {parts}:\n" + "\n".join(calls))

    def test_switches_from_blue_to_green_without_stopping_blue_first(self):
        self.blue_green_image()
        self.live("blue")
        result, calls = self.run_script()
        self.assertEqual(result.returncode, 0, result.stderr)
        start = self.index(calls, "green|", "stack-green", "up", "api gateway")
        reload = self.index(calls, "caddy reload")
        check = self.index(calls, "wget")
        stop_blue = self.index(calls, "blue|", "stack-blue", "down")
        worker = self.index(calls, "green|", "up", "worker")
        self.assertLess(start, reload)
        self.assertLess(reload, check)
        self.assertLess(check, stop_blue)
        self.assertLess(stop_blue, worker)
        self.assertEqual(self.upstream(), "to stack-green-gateway:8080")
        self.assertEqual((self.state / "current" / "color").read_text().strip(), "green")
        self.assertTrue((self.state / "current" / "compose.app.yaml").exists())

    def test_unhealthy_release_leaves_the_live_color_serving(self):
        self.blue_green_image()
        self.live("blue")
        result, calls = self.run_script(fail="green|&up&api gateway")
        self.assertEqual(result.returncode, 1)
        self.assertIn("blue keeps serving", result.stderr)
        self.assertEqual(self.upstream(), "to stack-blue-gateway:8080")
        self.assertFalse(any("caddy reload" in call for call in calls))
        self.assertFalse(any(call.startswith("blue|") and " down" in call for call in calls))
        self.assertTrue(any(call.startswith("green|") and " down" in call for call in calls[-2:]))
        self.assertFalse((self.state / "current").exists())

    def test_proxy_check_failure_switches_back(self):
        self.blue_green_image()
        self.live("green")
        result, calls = self.run_script(fail="wget")
        self.assertEqual(result.returncode, 1)
        self.assertEqual(self.upstream(), "to stack-green-gateway:8080")
        self.assertEqual(sum("caddy reload" in call for call in calls), 2)
        self.assertFalse(any(call.startswith("green|") and " down" in call for call in calls))
        self.assertTrue(any(call.startswith("blue|") and " down" in call for call in calls[-2:]))

    def test_proxy_reload_failure_restores_the_previous_configuration(self):
        self.blue_green_image()
        self.live("blue")
        (self.state / "proxy" / "Caddyfile").write_text("previous config\n")
        result, calls = self.run_script(fail="caddy reload")
        self.assertEqual(result.returncode, 1)
        self.assertIn("did not load the new release", result.stderr)
        self.assertEqual(self.upstream(), "to stack-blue-gateway:8080")
        self.assertEqual((self.state / "proxy" / "Caddyfile").read_text(), "previous config\n")
        self.assertFalse(any(call.startswith("blue|") and " down" in call for call in calls))
        self.assertTrue(any(call.startswith("green|") and " down" in call for call in calls[-2:]))

    def test_first_deploy_restores_the_old_gateway_if_the_proxy_does_not_start(self):
        self.blue_green_image()
        result, calls = self.run_script(fail="compose.base.yaml&up&proxy", legacy="gateway,api,worker")
        self.assertEqual(result.returncode, 1)
        self.assertIn("did not start", result.stderr)
        self.assertIsNone(self.upstream())
        self.index(calls, "start legacy-gateway")
        self.assertFalse(any("rm --force legacy" in call for call in calls))

    def test_first_deploy_moves_port_8080_from_the_old_gateway_to_the_proxy(self):
        self.blue_green_image()
        result, calls = self.run_script(legacy="gateway,api,worker")
        self.assertEqual(result.returncode, 0, result.stderr)
        start = self.index(calls, "blue|", "up", "api gateway")
        stop_old_gateway = self.index(calls, "stop legacy-gateway")
        proxy_up = self.index(calls, "compose.base.yaml", "up", "proxy")
        remove_old = self.index(calls, "rm --force legacy-api")
        self.assertLess(start, stop_old_gateway)
        self.assertLess(stop_old_gateway, proxy_up)
        self.assertLess(proxy_up, remove_old)
        self.assertFalse(any("legacy-db" in call or "down" in call and "--project-name stack " in call
                             for call in calls), "the database is never removed")
        self.assertEqual(self.upstream(), "to stack-blue-gateway:8080")

    def test_first_deploy_restores_the_old_gateway_if_the_proxy_fails(self):
        self.blue_green_image()
        result, calls = self.run_script(fail="wget", legacy="gateway,api,worker")
        self.assertEqual(result.returncode, 1)
        self.assertIsNone(self.upstream())
        self.assertGreater(self.index(calls, "start legacy-gateway"), self.index(calls, "stop proxy"))
        self.assertFalse(any("rm --force legacy" in call for call in calls))

    def test_pre_blue_green_image_cannot_replace_a_blue_green_release(self):
        self.live("blue")
        result, calls = self.run_script()
        self.assertEqual(result.returncode, 1)
        self.assertIn("predates blue-green", result.stderr)
        self.assertFalse(any(" up " in call for call in calls))

    def test_pre_blue_green_image_still_deploys_on_an_old_layout(self):
        result, calls = self.run_script()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.index(calls, "--project-name stack ", "compose.yaml", "up", "--remove-orphans")
        self.assertFalse((self.state / "current" / "color").exists())

    def test_rejects_anything_but_a_digest(self):
        env = dict(os.environ, PATH=self.path, FAKE_LOG=str(self.log), FAKE_RELEASE=str(self.release))
        result = subprocess.run(["bash", str(self.script), "latest"], text=True, capture_output=True, env=env)
        self.assertEqual(result.returncode, 2)


if __name__ == "__main__":
    unittest.main()
