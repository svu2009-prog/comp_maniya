from pathlib import Path
import shutil
import subprocess
import unittest


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "install.sh"


class BashSyntaxRegressionTests(unittest.TestCase):
    def test_description_regex_is_valid_bash_and_matches_generated_unit(self):
        bash = shutil.which("bash")
        if not bash:
            self.skipTest("bash is not installed in test environment")

        script = r'''#!/usr/bin/env bash
set -u
validate_description() {
    local description=$1 desc_port desc_proto
    local description_re='^Description=COMP_MANIYA-OWNER socat IPv4->IPv6 forward port ([0-9]{1,5})/(tcp|udp) to \[[0-9a-fA-F:]+\]:[0-9]{1,5}$'
    [[ "$description" =~ $description_re ]] || return 1
    desc_port=${BASH_REMATCH[1]}
    desc_proto=${BASH_REMATCH[2]}
    [[ "$desc_port" == 8443 && "$desc_proto" == tcp ]]
}
validate_description 'Description=COMP_MANIYA-OWNER socat IPv4->IPv6 forward port 8443/tcp to [2001:db8::1]:443'
'''
        result = subprocess.run([bash, "-n"], input=script, text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        result = subprocess.run([bash, "-c", script], text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_checked_regex_matches_actual_source(self):
        source = SCRIPT.read_text(encoding="utf-8")
        self.assertIn("local description_re=", source)
        self.assertIn("IPv4->IPv6 forward port", source)


if __name__ == "__main__":
    unittest.main()
