from pathlib import Path
import re
import unittest


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = (ROOT / "install.sh").read_text(encoding="utf-8")
README = (ROOT / "README.md").read_text(encoding="utf-8")


class SecurityRegressionTests(unittest.TestCase):
    def test_ipv6_is_passed_as_data_not_interpolated_python(self):
        self.assertIn("IPv6Address(sys.argv[1])", SCRIPT)
        self.assertNotRegex(SCRIPT, r"IPv6Address\('\$ip'\)")
        self.assertIn('[[ "$ip" =~ ^[0-9a-fA-F:.]+$ ]] || return 1', SCRIPT)

    def test_restore_validates_archive_and_rules_before_apply(self):
        self.assertIn("validate_restore_archive \"$backup_file\"", SCRIPT)
        self.assertIn('validate_restore_rules "$temp_dir/iptables.rules"', SCRIPT)
        restore = SCRIPT.index("validate_restore_rules()")
        apply = SCRIPT.index("iptables-restore --noflush", restore)
        validation = SCRIPT.index('validate_restore_rules "$temp_dir/iptables.rules"', restore)
        self.assertLess(validation, apply)
        self.assertNotRegex(SCRIPT, r"eval\s+\"\$line\"")

    def test_snat_is_scoped_to_protocol_destination_port_and_interface(self):
        self.assertRegex(
            SCRIPT,
            r'iptables -t nat -A CM_SNAT_RULES -p "\$proto" -d "\$target_ip" -o "\$iface" \\\s*--dport "\$out_port"',
        )
        self.assertNotIn('iptables -t nat -A CM_SNAT_RULES -o "$iface" -j MASQUERADE', SCRIPT)

    def test_restore_cli_passes_explicit_file(self):
        self.assertIn('restore_rules "${2:-}"', SCRIPT)
        self.assertIn("--restore [FILE]", SCRIPT)

    def test_uninstall_restores_runtime_sysctl_state(self):
        self.assertIn('printf \'net.ipv4.ip_forward=%s', SCRIPT)
        self.assertIn('sysctl -p "$CM_SYSCTL_FILE"', SCRIPT)
        self.assertIn('rm -f "$CM_SYSCTL_FILE"', SCRIPT)

    def test_owned_socat_units_are_strictly_validated(self):
        self.assertIn("validate_socat_unit()", SCRIPT)
        self.assertIn('if ! validate_socat_unit "$svc";', SCRIPT)
        self.assertIn("COMP_MANIYA-OWNER", SCRIPT)

    def test_restore_archives_are_bounded_and_manifest_required(self):
        self.assertIn("[[ $member_count -le 32 ]]", SCRIPT)
        self.assertIn("[[ $total_size -le 10485760 ]]", SCRIPT)
        self.assertIn('[[ ! -f "$temp_dir/manifest.sha256" ]]', SCRIPT)

    def test_version_output_uses_current_version(self):
        self.assertIn('echo "Version: $CM_VERSION"', SCRIPT)
        self.assertNotIn('echo "Version: 2.0-safe"', SCRIPT)

    def test_documented_command_matches_installed_command(self):
        self.assertIn("`compmaniya`", README)
        self.assertNotIn("`gokaskad`", README)

    def test_restore_rules_validator_enforces_allowlist(self):
        self.assertIn('unknown_tokens+=("${fields[i]}")', SCRIPT)
        self.assertIn('[[ -n "$jtarget" ]] || return 1', SCRIPT)
        self.assertIn('validate_restore_state_set "$state_value" NEW ESTABLISHED RELATED', SCRIPT)
        self.assertIn('validate_restore_state_set "$state_value" ESTABLISHED RELATED', SCRIPT)
        self.assertIn('"$state_value" == DNAT', SCRIPT)
        self.assertIn('"$port" == "$socat_port" ]] || return 1', SCRIPT)
        self.assertIn('comment|conntrack|state|tcp|udp', SCRIPT)


if __name__ == "__main__":
    unittest.main()
