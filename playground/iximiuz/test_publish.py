"""Exercise publish.sh with fake docker and labctl commands.

Nothing here builds or publishes anything: docker and labctl are stubs that
log their arguments. Run it on a playground, as the labctl rules ask:
    python3 -m unittest test_publish.py
"""

import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path


HERE = Path(__file__).resolve().parent
REPO = "ghcr.io/example/loki-lab-rootfs"
REGISTERED = "loki-stopped-working-1a2b3c4d"
CHALLENGE = "loki-stopped-working-73eaf26b"


def manifest_text(name, cplane, dev):
    return (
        "kind: playground\n"
        f"name: {name}\n"
        "base: flexbox\n"
        "playground:\n"
        "    machines:\n"
        "        - name: dev-machine\n"
        "          drives:\n"
        f"            - source: oci://{dev}\n"
        "              mount: /\n"
        "        - name: cplane-01\n"
        "          drives:\n"
        f"            - source: oci://{cplane}\n"
        "              mount: /\n"
        "            - size: 3GiB\n"
    )


def index_text(playground):
    return (
        "---\n"
        "title: Find Out Why Loki Stopped Working\n"
        "kind: challenge\n"
        "playground:\n"
        f"  name: {playground}\n"
        "tasks:\n"
        "  init_scenario_ready:\n"
        "    name: init_scenario_ready\n"
        "---\n"
        "\n"
        "Body text with name: something\n"
    )


class PublishTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        scripts = self.root / "playground" / "iximiuz"
        scripts.mkdir(parents=True)
        for name in ("publish.sh", "build-rootfs-image.sh"):
            shutil.copy2(HERE / name, scripts / name)
        self.manifest = scripts / "manifest.yaml"
        self.content = self.root / "challenges" / "loki-stopped-working"
        self.content.mkdir(parents=True)
        self.index = self.content / "index.md"

        mock_bin = self.root / "mock-bin"
        mock_bin.mkdir()
        stub = mock_bin / "stub"
        stub.write_text(
            "#!/usr/bin/env python3\n"
            "import json, os, shutil, sys\n"
            "from pathlib import Path\n"
            "name = Path(sys.argv[0]).name\n"
            "args = sys.argv[1:]\n"
            "with open(os.environ['CALL_LOG'], 'a') as log:\n"
            "    log.write(json.dumps([name, *args]) + '\\n')\n"
            "if name == 'labctl' and args[:1] == ['playground'] and '-f' in args:\n"
            "    shutil.copy2(args[args.index('-f') + 1], os.environ['CAPTURE_MANIFEST'])\n"
            "fail_at = os.environ.get('FAIL_AT')\n"
            "if fail_at and ' '.join([name, *args]).startswith(fail_at):\n"
            "    sys.exit(1)\n"
            "if name == 'labctl' and args[:2] == ['playground', 'create']:\n"
            f"    print('{REGISTERED}')\n"
        )
        stub.chmod(0o755)
        (mock_bin / "docker").symlink_to(stub)
        (mock_bin / "labctl").symlink_to(stub)
        self.log = self.root / "calls.jsonl"
        self.capture = self.root / "sent-manifest.yaml"
        self.env = os.environ | {
            "PATH": f"{mock_bin}:{os.environ['PATH']}",
            "CALL_LOG": str(self.log),
            "CAPTURE_MANIFEST": str(self.capture),
        }

    def publish(self, cplane, dev, *args, name=REGISTERED, playground=REGISTERED, fail_at=None):
        self.log.write_text("")
        self.manifest.write_text(manifest_text(name, cplane, dev))
        self.index.write_text(index_text(playground))
        env = self.env | ({"FAIL_AT": fail_at} if fail_at else {})
        result = subprocess.run(
            ["bash", str(self.root / "playground" / "iximiuz" / "publish.sh"), *args],
            cwd=self.root,
            env=env,
            capture_output=True,
            text=True,
        )
        calls = [json.loads(line) for line in self.log.read_text().splitlines()]
        return result, calls

    @staticmethod
    def index_of(calls, prefix):
        return next(i for i, call in enumerate(calls) if call[: len(prefix)] == prefix)

    def test_bumps_both_tags_together(self):
        for current, nxt in ((0, 1), (9, 10), (99, 100)):
            with self.subTest(current=current):
                result, calls = self.publish(f"{REPO}:v{current}-cplane", f"{REPO}:v{current}-dev")
                self.assertEqual(result.returncode, 0, result.stderr)
                text = self.manifest.read_text()
                for machine in ("cplane", "dev"):
                    image = f"{REPO}:v{nxt}-{machine}"
                    self.assertIn(f"oci://{image}", text)
                    self.assertIn(f"oci://{image}", self.capture.read_text())
                    self.assertTrue(
                        any(c[:2] == ["docker", "build"] and image in c
                            and f"playground/iximiuz/Dockerfile.{machine}" in c for c in calls)
                    )
                    self.assertIn(["docker", "push", image], calls)
                self.assertNotIn(f":v{current}-", text)
                last_push = max(i for i, c in enumerate(calls) if c[:2] == ["docker", "push"])
                last_build = max(i for i, c in enumerate(calls) if c[:2] == ["docker", "build"])
                update = self.index_of(calls, ["labctl", "playground", "update", REGISTERED])
                content = self.index_of(calls, ["labctl", "content", "push", "challenge", CHALLENGE])
                self.assertLess(last_build, min(i for i, c in enumerate(calls) if c[:2] == ["docker", "push"]))
                self.assertLess(last_push, update)
                self.assertLess(update, content)
                self.assertIn(str(self.content), calls[content])

    def test_keeps_the_drive_order_and_other_lines(self):
        result, _ = self.publish(f"{REPO}:v3-cplane", f"{REPO}:v3-dev")
        self.assertEqual(result.returncode, 0, result.stderr)
        expected = manifest_text(REGISTERED, f"{REPO}:v4-cplane", f"{REPO}:v4-dev")
        self.assertEqual(self.manifest.read_text(), expected)

    def test_different_versions_are_refused(self):
        result, calls = self.publish(f"{REPO}:v3-cplane", f"{REPO}:v4-dev")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("different versions", result.stderr)
        self.assertFalse(any(c[0] == "docker" for c in calls))

    def test_two_images_of_one_machine_are_refused(self):
        result, calls = self.publish(f"{REPO}:v3-cplane", f"{REPO}:v3-cplane")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(any(c[0] == "docker" for c in calls))

    def test_untagged_machine_is_refused(self):
        result, calls = self.publish(f"{REPO}:v3", f"{REPO}:v3-dev")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(any(c[0] == "docker" for c in calls))

    def test_failed_push_does_not_advance_manifest(self):
        result, calls = self.publish(f"{REPO}:v10-cplane", f"{REPO}:v10-dev", fail_at="docker push")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(f"oci://{REPO}:v10-cplane", self.manifest.read_text())
        self.assertFalse(any(c[:2] == ["labctl", "playground"] for c in calls))
        self.assertFalse(any(c[:2] == ["labctl", "content"] for c in calls))

    def test_failed_build_pushes_nothing(self):
        result, calls = self.publish(f"{REPO}:v10-cplane", f"{REPO}:v10-dev", fail_at="docker build")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(any(c[:2] == ["docker", "push"] for c in calls))

    def test_failed_playground_update_does_not_advance_manifest(self):
        result, calls = self.publish(
            f"{REPO}:v10-cplane", f"{REPO}:v10-dev", fail_at="labctl playground update"
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(f"oci://{REPO}:v10-dev", self.manifest.read_text())
        self.assertFalse(any(c[:2] == ["labctl", "content"] for c in calls))
        self.assertEqual(list(self.manifest.parent.glob("manifest.yaml.next.*")), [])

    def test_content_only(self):
        result, calls = self.publish(f"{REPO}:v5-cplane", f"{REPO}:v5-dev", "--content-only")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(any(c[0] == "docker" for c in calls))
        self.assertFalse(any(c[:2] == ["labctl", "playground"] for c in calls))
        self.assertTrue(any(c[:5] == ["labctl", "content", "push", "challenge", CHALLENGE] for c in calls))
        self.assertIn(f"oci://{REPO}:v5-cplane", self.manifest.read_text())

    def test_content_push_refuses_a_different_playground(self):
        result, calls = self.publish(
            f"{REPO}:v5-cplane", f"{REPO}:v5-dev", "--content-only", playground="another-playground"
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(any(c[:2] == ["labctl", "content"] for c in calls))

    def test_create_records_the_registered_name(self):
        result, calls = self.publish(
            f"{REPO}:v1-cplane", f"{REPO}:v1-dev", "--create",
            name="loki-stopped-working", playground="loki-stopped-working",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        create = self.index_of(calls, ["labctl", "playground", "create", "loki-stopped-working"])
        self.assertIn("flexbox", calls[create])
        self.assertFalse(any(c[:3] == ["labctl", "playground", "update"] for c in calls))
        self.assertIn(f"name: {REGISTERED}\n", self.manifest.read_text())
        self.assertIn(f"oci://{REPO}:v2-cplane", self.manifest.read_text())
        self.assertEqual(self.index.read_text(), index_text(REGISTERED))
        self.assertGreater(self.index_of(calls, ["labctl", "content", "push"]), create)

    def test_unknown_flag_is_refused(self):
        result, calls = self.publish(f"{REPO}:v1-cplane", f"{REPO}:v1-dev", "--force")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(calls, [])


if __name__ == "__main__":
    unittest.main()
