"""Private-temp, injected-command fixtures for candidate_canary_preflight."""
from __future__ import annotations

import hashlib
import json
import os
import pathlib
import plistlib
import sys
import tempfile
import types
import unittest
from unittest import mock

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import candidate_canary_preflight as preflight


def canonical(value):
    return json.dumps(value, separators=(",", ":"), sort_keys=False).encode("utf-8") + b"\n"


STATUS_KEYS = ("state", "reason", "session", "updated", "boot_id", "projection_authority", "projection_generation", "projection_token", "updated_monotonic")
IOREG_OPEN_OUTPUT = (
    "+-o IOPMrootDomain  <class IOPMrootDomain, id 0x100000285>\n"
    "  | {\n"
    '  |   "AppleClamshellState" = No\n'
    "  | }\n"
)
QUALIFIED_BUILDS = ["26B123", "25G342"]
PATCH_BASELINES = {"26B123": "27.2.0", "25G342": "26.7.3"}


def status(state, reason, session):
    values = (state, reason, session, "1", "boot", "1", "1", "token", "public")
    return "".join("%s=%s\n" % row for row in zip(STATUS_KEYS, values))


class CandidateCanaryPreflightFixtures(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(dir="/private/tmp")
        self.root = pathlib.Path(self.temp.name)
        self.manifest = self.root / "candidate-manifest.json"
        self.binding = self.root / "candidate-canary-binding.json"
        self.status = self.root / "helper-status"
        self.version = self.root / "helper-version"
        identity = self.root / "identity.json"
        identity.write_text(json.dumps({
            "schemaVersion": 3,
            "qualifiedSystemBuilds": QUALIFIED_BUILDS,
            "patchBaselines": PATCH_BASELINES,
        }), encoding="utf-8")
        identity_patch = mock.patch.object(preflight, "RELEASE_IDENTITY", str(identity))
        identity_patch.start()
        self.addCleanup(identity_patch.stop)
        self.system_build = "26B123"
        self.product_version = "27.2"
        self.receipt = self.root / "preflight.json"
        self.active = self.root / "active.json"
        self.final = self.root / "final.json"
        self.produced_binding = self.root / "produced-candidate-canary-binding.json"
        self.manifest.write_bytes(canonical({
            "schema_version": "lidswitch-immutable-candidate-v3", "candidate_id": "a" * 64,
            "phase": "package-captured",
            "app": {"identifier": "com.johnsilva.LidSwitch", "cdhash": "c" * 40},
            "helper": {"sha256": "d" * 64, "cdhash": "e" * 40},
        }))
        self.binding_value = {
            "schema_version": preflight.BINDING_SCHEMA,
            "candidate_id": "a" * 64,
            "candidate_manifest_schema": "lidswitch-immutable-candidate-v3",
            "candidate_manifest_sha256": hashlib.sha256(self.manifest.read_bytes()).hexdigest(),
            "app": {"installed_path": "/Applications/LidSwitch.app", "bundle_identifier": "com.johnsilva.LidSwitch", "executable_relative_path": "Contents/MacOS/LidSwitch", "executable_sha256": "b" * 64, "executable_cdhash": "c" * 40},
            "helper": {"installed_path": "/Library/Application Support/LidSwitch/Current/LidSwitchHelper", "sha256": "d" * 64, "cdhash": "e" * 40},
            "qualified_system_build": self.system_build,
            "helper_version": "6",
        }
        self.binding.write_bytes(canonical(self.binding_value))
        self.version.write_text("6\n", encoding="utf-8")
        self.status.write_text(status("inactive", "legacy-migration", "none"), encoding="utf-8")
        self.commands = []
        self.original_validate = preflight.validate_manifest
        preflight.validate_manifest = lambda value: value

    def tearDown(self):
        preflight.validate_manifest = self.original_validate
        self.temp.cleanup()

    def test_release_enrollment_build_requires_a_canonical_later_patch_in_both_versions(self):
        cases = (
            ("25G342", "", "25G342"),
            ("26B123", "27.2", "26B123"),
            ("25G429", "26.7.4", "25G342"),
            ("25G9999", "26.7.999", "25G342"),
            ("26B124", "27.2.1", "26B123"),
            ("25G341", "26.7.4", None),
            ("25G0", "26.7.4", None),
            ("25G0429", "26.7.4", None),
            ("25G429a", "26.7.4", None),
            ("25G429 ", "26.7.4", None),
            ("25G429\n", "26.7.4", None),
            ("25G４２９", "26.7.4", None),
            ("25G10000", "26.7.4", None),
            ("25H429", "26.7.4", None),
            ("25G429", "26.7.3", None),
            ("25G429", "26.7.2", None),
            ("25G429", "26.7", None),
            ("25G429", "26.7.04", None),
            ("25G429", "26.7.1000", None),
            ("25G429", "26.7.4 (a)", None),
            ("25G429", "26.7.4 ", None),
            ("25G429", "26.7.４", None),
            ("25G429", "26.8.4", None),
            ("25G429", "27.2.1", None),
            ("26B124", "27.2.0", None),
        )
        for build, version, anchor in cases:
            with self.subTest(build=build, version=version):
                self.assertEqual(
                    preflight._enrollment_build(build, version, QUALIFIED_BUILDS, PATCH_BASELINES),
                    anchor,
                )

    def test_patch_family_omission_needs_explicit_native_false(self):
        root = {"IORegistryEntryName": "IOPMrootDomain", "SleepDisabled": False}

        def native(rows):
            def run(argv):
                if argv == ("/usr/sbin/ioreg", "-a", "-r", "-c", "IOPMrootDomain", "-d", "1"):
                    return 0, plistlib.dumps(rows).decode()
                return self.runner(argv)
            return run

        missing = " sleep 1\n"
        for build, version in (("25G342", "26.7.3"), ("25G429", "26.7.4")):
            self.system_build, self.product_version = build, version
            with self.subTest(build=build):
                self.assertEqual(preflight._sleep_disabled(missing, native([root])), 0)
        for bad in ([], [root, root], [{}], [dict(root, SleepDisabled=0)],
                    [dict(root, SleepDisabled=True)], [dict(root, IORegistryEntryName="Other")]):
            with self.assertRaises(preflight.PreflightError):
                preflight._sleep_disabled(missing, native(bad))
        for malformed in ("SleepDisabled 0 extra", "SleepDisabled", "SleepDisabled 0\nSleepDisabled 1",
                          "SleepDisabled 0\nSleepDisabled invalid"):
            with self.assertRaises(preflight.PreflightError):
                preflight._sleep_disabled(malformed, native([root]))
        for build, version in (("25G429", "26.7.3"), ("25G429", "26.8.4"), ("26B124", "27.2.1")):
            self.system_build, self.product_version = build, version
            with self.subTest(build=build, version=version):
                with self.assertRaisesRegex(preflight.PreflightError, "pmset-live-invalid"):
                    preflight._sleep_disabled(missing, native([root]))

    def test_regular_receipt_read_ignores_atime_only_drift(self):
        self.receipt.write_bytes(b"receipt\n")
        descriptor = os.open(self.receipt, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC)
        try:
            observed = os.fstat(descriptor)
        finally:
            os.close(descriptor)
        fields = {
            name: getattr(observed, name)
            for name in ("st_dev", "st_ino", "st_uid", "st_gid", "st_mode", "st_nlink", "st_size", "st_mtime_ns", "st_ctime_ns")
        }
        before = types.SimpleNamespace(**fields, st_atime_ns=observed.st_atime_ns)
        after = types.SimpleNamespace(**fields, st_atime_ns=observed.st_atime_ns + 60_000_000_000)
        with mock.patch.object(preflight.os, "fstat", side_effect=(before, after)):
            self.assertEqual(preflight._read_regular(str(self.receipt)), b"receipt\n")

    def test_regular_receipt_read_rejects_mtime_drift(self):
        self.receipt.write_bytes(b"receipt\n")
        descriptor = os.open(self.receipt, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC)
        try:
            observed = os.fstat(descriptor)
        finally:
            os.close(descriptor)
        fields = {
            name: getattr(observed, name)
            for name in ("st_dev", "st_ino", "st_uid", "st_gid", "st_mode", "st_nlink", "st_size", "st_mtime_ns", "st_ctime_ns")
        }
        after_fields = dict(fields)
        after_fields["st_mtime_ns"] += 60_000_000_000
        with mock.patch.object(
            preflight.os,
            "fstat",
            side_effect=(types.SimpleNamespace(**fields), types.SimpleNamespace(**after_fields)),
        ):
            with self.assertRaisesRegex(preflight.PreflightError, "receipt-identity-drift"):
                preflight._read_regular(str(self.receipt))

    def runner(self, argv):
        self.commands.append(argv)
        values = {
            ("/usr/bin/shasum", "-a", "256", "/Applications/LidSwitch.app/Contents/MacOS/LidSwitch"): (0, "b" * 64 + "  app\n"),
            ("/usr/bin/codesign", "-d", "--verbose=4", "/Applications/LidSwitch.app/Contents/MacOS/LidSwitch"): (0, "CDHash=" + "c" * 40 + "\n"),
            ("/usr/bin/shasum", "-a", "256", "/Library/Application Support/LidSwitch/Current/LidSwitchHelper"): (0, "d" * 64 + "  helper\n"),
            ("/usr/bin/codesign", "-d", "--verbose=4", "/Library/Application Support/LidSwitch/Current/LidSwitchHelper"): (0, "CDHash=" + "e" * 40 + "\n"),
            ("/usr/sbin/sysctl", "-n", "kern.osversion"): (0, self.system_build + "\n"),
            ("/usr/sbin/sysctl", "-n", "kern.osproductversion"): (0, self.product_version + "\n"),
            ("/usr/bin/pgrep", "-x", "LidSwitch"): (1, ""),
            ("/usr/bin/pmset", "-g", "batt"): (0, "Now drawing from 'AC Power'\n"),
            ("/usr/bin/pmset", "-g", "live"): (0, " SleepDisabled 0\n"),
            ("/usr/bin/pmset", "-g", "custom"): (0, "Battery Power:\n sleep 10\nAC Power:\n sleep 0\n"),
        }
        return values[argv]

    def runner_with_ioreg(self, output, code=0):
        def injected(argv):
            if argv == preflight.IOREG_CLAMSHELL_COMMAND:
                self.commands.append(argv)
                return code, output
            return self.runner(argv)
        return injected

    def power_runner(self, source="AC Power", disabled=0, custom="Battery Power:\n sleep 10\nAC Power:\n sleep 0\n"):
        def injected(argv):
            outputs = {
                ("/usr/bin/pmset", "-g", "batt"): "Now drawing from '%s'\n" % source,
                ("/usr/bin/pmset", "-g", "live"): " SleepDisabled %s\n" % disabled,
                ("/usr/bin/pmset", "-g", "custom"): custom,
            }
            if argv in outputs:
                self.commands.append(argv)
                return 0, outputs[argv]
            return self.runner(argv)
        return injected

    def bind_fixture(self, source="AC Power", custom="Battery Power:\n sleep 10\nAC Power:\n sleep 0\n"):
        value = preflight._observe_before(self.args(), self.power_runner(source, custom=custom))
        preflight._write_new(str(self.receipt), value)
        self.status.write_text(status("active", "steady", "12345678-1234-1234-1234-123456789abc"), encoding="utf-8")
        preflight.bind_active(str(self.receipt), str(self.active), str(self.status), str(self.manifest), str(self.binding), "/Applications/LidSwitch.app", "/Library/Application Support/LidSwitch/Current/LidSwitchHelper", self.power_runner(source, 1, custom))
        return value

    def finalize_fixture(self, runner):
        return preflight.finalize(str(self.active), str(self.final), str(self.status), str(self.manifest), str(self.binding), "/Applications/LidSwitch.app", "/Library/Application Support/LidSwitch/Current/LidSwitchHelper", runner)

    def args(self):
        class Args:
            candidate_manifest = str(self.manifest)
            canary_binding = str(self.binding)
            app_bundle = "/Applications/LidSwitch.app"
            helper = "/Library/Application Support/LidSwitch/Current/LidSwitchHelper"
            helper_version = str(self.version)
            status_file = str(self.status)
            applied_state = str(self.root / "missing-applied-state")
            lid_open_observed = "human-confirmed"
        return Args()

    def binding_args(self, output=None):
        class Args:
            candidate_manifest = str(self.manifest)
            binding = str(output or self.produced_binding)
            app_bundle = "/Applications/LidSwitch.app"
            helper = "/Library/Application Support/LidSwitch/Current/LidSwitchHelper"
            helper_version = str(self.version)
            bundle_identifier = "com.johnsilva.LidSwitch"
            executable_relative_path = "Contents/MacOS/LidSwitch"
        return Args()

    def test_make_binding_publishes_then_rereads_the_normal_consumer_contract(self):
        preflight.make_binding(self.binding_args(), self.runner)
        _, binding, _ = preflight._binding(str(self.manifest), str(self.produced_binding))
        self.assertEqual(binding["app"]["executable_sha256"], "b" * 64)
        self.assertEqual(binding["helper"]["cdhash"], "e" * 40)
        self.assertEqual(binding["qualified_system_build"], "26B123")
        self.assertGreaterEqual(self.commands.count(("/usr/bin/shasum", "-a", "256", "/Applications/LidSwitch.app/Contents/MacOS/LidSwitch")), 2)

    def test_patch_receipts_require_the_exact_running_build_even_with_a_shared_enrollment(self):
        self.system_build, self.product_version = "25G429", "26.7.4"
        preflight.make_binding(self.binding_args(), self.runner)
        self.binding = self.produced_binding
        _, binding, _ = preflight._binding(str(self.manifest), str(self.binding))
        self.assertEqual(binding["qualified_system_build"], "25G429")
        self.assertEqual(preflight._running_enrollment_build(self.runner), "25G342")

        self.system_build, self.product_version = "25G500", "26.7.5"
        self.assertEqual(preflight._running_enrollment_build(self.runner), "25G342")
        with self.assertRaisesRegex(preflight.PreflightError, "system-build-mismatch"):
            preflight._observe_before(self.args(), self.runner)

        self.system_build, self.product_version = "25G429", "26.7.4"
        value = preflight._observe_before(self.args(), self.runner)
        preflight._write_new(str(self.receipt), value)
        session = "12345678-1234-1234-1234-123456789abc"
        self.status.write_text(status("active", "steady", session), encoding="utf-8")
        bind_args = (str(self.receipt), str(self.active), str(self.status), str(self.manifest), str(self.binding),
                     self.args().app_bundle, self.args().helper)

        self.system_build, self.product_version = "25G500", "26.7.5"
        with self.assertRaisesRegex(preflight.PreflightError, "system-build-mismatch"):
            preflight.bind_active(*bind_args, self.power_runner(disabled=1))
        self.assertFalse(self.active.exists())

        self.system_build, self.product_version = "25G429", "26.7.4"
        preflight.bind_active(*bind_args, self.power_runner(disabled=1))
        self.status.write_text(status("terminal", "peer-process-invalid", session), encoding="utf-8")
        self.system_build, self.product_version = "25G500", "26.7.5"
        with self.assertRaisesRegex(preflight.PreflightError, "system-build-mismatch"):
            self.finalize_fixture(self.power_runner())
        self.assertFalse(self.final.exists())

        self.system_build, self.product_version = "25G429", "26.7.4"
        self.finalize_fixture(self.power_runner())
        final = preflight._canonical_json(self.final.read_bytes())
        self.assertEqual(final["candidate"]["binding_sha256"], hashlib.sha256(self.binding.read_bytes()).hexdigest())

    def test_make_binding_is_create_once(self):
        preflight.make_binding(self.binding_args(), self.runner)
        with self.assertRaises(FileExistsError):
            preflight.make_binding(self.binding_args(), self.runner)

    def test_make_binding_rejects_identity_drift_during_publish_reread(self):
        calls = [0]
        app_digest = ("/usr/bin/shasum", "-a", "256", "/Applications/LidSwitch.app/Contents/MacOS/LidSwitch")
        def changing_runner(argv):
            if argv == app_digest:
                calls[0] += 1
                return (0, ("b" if calls[0] == 1 else "f") * 64 + "  app\n")
            return self.runner(argv)
        with self.assertRaisesRegex(preflight.PreflightError, "installed-app-identity-mismatch"):
            preflight.make_binding(self.binding_args(), changing_runner)
        self.assertTrue(self.produced_binding.exists())

    def test_make_binding_rejects_a_different_internally_consistent_candidate(self):
        app_cdhash = ("/usr/bin/codesign", "-d", "--verbose=4", "/Applications/LidSwitch.app/Contents/MacOS/LidSwitch")
        helper_digest = ("/usr/bin/shasum", "-a", "256", "/Library/Application Support/LidSwitch/Current/LidSwitchHelper")
        helper_cdhash = ("/usr/bin/codesign", "-d", "--verbose=4", "/Library/Application Support/LidSwitch/Current/LidSwitchHelper")
        def other_candidate_runner(argv):
            if argv == app_cdhash:
                return (0, "CDHash=" + "f" * 40 + "\n")
            if argv == helper_digest:
                return (0, "1" * 64 + "  other-helper\n")
            if argv == helper_cdhash:
                return (0, "CDHash=" + "2" * 40 + "\n")
            return self.runner(argv)
        with self.assertRaisesRegex(preflight.PreflightError, "candidate-app-cdhash-mismatch"):
            preflight.make_binding(self.binding_args(), other_candidate_runner)
        self.assertFalse(self.produced_binding.exists())

    def test_make_binding_requires_packaged_manifest_and_manifest_bundle_identifier(self):
        app_captured = json.loads(self.manifest.read_text(encoding="utf-8"))
        app_captured["phase"] = "app-captured"
        self.manifest.write_bytes(canonical(app_captured))
        with self.assertRaisesRegex(preflight.PreflightError, "candidate-manifest-not-packaged"):
            preflight.make_binding(self.binding_args(), self.runner)
        app_captured["phase"] = "package-captured"
        app_captured["app"]["identifier"] = "com.example.other"
        self.manifest.write_bytes(canonical(app_captured))
        with self.assertRaisesRegex(preflight.PreflightError, "candidate-bundle-identifier-mismatch"):
            preflight.make_binding(self.binding_args(), self.runner)

    def test_preflight_then_exact_session_final_receipts_use_only_injected_observations(self):
        value = preflight._observe_before(self.args(), self.runner)
        preflight._write_new(str(self.receipt), value)
        self.assertEqual(value["schema_version"], "lidswitch-candidate-canary-receipt-v3")
        self.assertEqual(value["lid_observation"], {
            "method": "human-assertion", "state": "open", "property": "lid",
            "value": "open", "raw_sha256": "unavailable",
        })
        self.assertEqual(value["before"]["sleep_disabled"], 0)
        self.status.write_text(status("active", "steady", "12345678-1234-1234-1234-123456789abc"), encoding="utf-8")
        active_runner = lambda argv: (0, " SleepDisabled 1\n") if argv == ("/usr/bin/pmset", "-g", "live") else self.runner(argv)
        preflight.bind_active(str(self.receipt), str(self.active), str(self.status), str(self.manifest), str(self.binding), "/Applications/LidSwitch.app", "/Library/Application Support/LidSwitch/Current/LidSwitchHelper", active_runner)
        self.status.write_text(status("terminal", "peer-process-invalid", "12345678-1234-1234-1234-123456789abc"), encoding="utf-8")
        final_runner = lambda argv: (0, " SleepDisabled 0\n") if argv == ("/usr/bin/pmset", "-g", "live") else self.runner(argv)
        preflight.finalize(str(self.active), str(self.final), str(self.status), str(self.manifest), str(self.binding), "/Applications/LidSwitch.app", "/Library/Application Support/LidSwitch/Current/LidSwitchHelper", final_runner)
        final = preflight._canonical_json(self.final.read_bytes())
        self.assertEqual(final["session_uuid"], "12345678-1234-1234-1234-123456789abc")
        self.assertEqual(final["rollback"]["terminal_reason"], "peer-process-invalid")
        self.assertTrue(all(command[0] in {"/usr/bin/shasum", "/usr/bin/codesign", "/usr/sbin/sysctl", "/usr/bin/pgrep", "/usr/bin/pmset"} for command in self.commands))
        self.assertNotIn(("/usr/bin/pmset", "-a", "disablesleep", "0"), self.commands)

    def test_battery_receipt_chain_restores_both_original_sleep_timers(self):
        custom = "AC Power:\n sleep 15\nBattery Power:\n sleep 10\n"
        value = self.bind_fixture("Battery Power", custom)
        self.assertEqual(value["before"]["power_source"], "Battery")
        active, _ = preflight._load_receipt(str(self.active), "active")
        self.assertEqual(active["baseline"], {"power_source": "Battery", "ac_sleep_minutes": 15, "battery_sleep_minutes": 10})
        self.status.write_text(status("terminal", "peer-process-invalid", active["session_uuid"]), encoding="utf-8")
        self.finalize_fixture(self.power_runner("Battery Power", custom=custom))
        final = preflight._canonical_json(self.final.read_bytes())
        self.assertEqual(final["rollback"]["ac_sleep_minutes"], 15)
        self.assertEqual(final["rollback"]["battery_sleep_minutes"], 10)
        self.assertEqual(final["rollback"]["pmset_custom_sha256"], hashlib.sha256(custom.encode()).hexdigest())
        self.assertEqual(final["rollback"]["no_rearm_observation"], "validate_live_state-post-wait")

    def test_unknown_and_ambiguous_power_sources_fail_closed(self):
        for output in ("", "Now drawing from 'UPS Power'\n", "Now drawing from 'AC Power'\nNow drawing from 'Battery Power'\n", "Now drawing from 'AC Power'\nNow drawing from malformed\n"):
            with self.subTest(output=output):
                with self.assertRaisesRegex(preflight.PreflightError, "power-source-unknown"):
                    preflight._power_source(output)
        with self.assertRaisesRegex(preflight.PreflightError, "power-source-unknown"):
            preflight._observe_before(self.args(), self.power_runner("UPS Power"))
        self.bind_fixture("Battery Power")
        with self.assertRaisesRegex(preflight.PreflightError, "power-source-unknown"):
            preflight.bind_active(str(self.receipt), str(self.root / "unknown-active.json"), str(self.status), str(self.manifest), str(self.binding), "/Applications/LidSwitch.app", "/Library/Application Support/LidSwitch/Current/LidSwitchHelper", self.power_runner("UPS Power", 1))
        self.status.write_text(status("terminal", "peer-process-invalid", "12345678-1234-1234-1234-123456789abc"), encoding="utf-8")
        with self.assertRaisesRegex(preflight.PreflightError, "power-source-unknown"):
            self.finalize_fixture(self.power_runner("UPS Power"))
        self.assertFalse(self.final.exists())

    def test_active_bind_requires_the_original_source_and_sleep_override(self):
        for original, changed in (("AC Power", "Battery Power"), ("Battery Power", "AC Power")):
            with self.subTest(original=original):
                path = self.root / ("preflight-" + original.split()[0] + ".json")
                self.status.write_text(status("inactive", "pristine", "none"), encoding="utf-8")
                preflight._write_new(str(path), preflight._observe_before(self.args(), self.power_runner(original)))
                self.status.write_text(status("active", "steady", "12345678-1234-1234-1234-123456789abc"), encoding="utf-8")
                for source, disabled, error in ((changed, 1, "power-source-changed"), (original, 0, "active-session-unverified")):
                    with self.assertRaisesRegex(preflight.PreflightError, error):
                        preflight.bind_active(str(path), str(self.active), str(self.status), str(self.manifest), str(self.binding), "/Applications/LidSwitch.app", "/Library/Application Support/LidSwitch/Current/LidSwitchHelper", self.power_runner(source, disabled))
                self.assertFalse(self.active.exists())

    def test_finalization_rejects_drift_of_either_original_sleep_timer(self):
        self.bind_fixture("Battery Power", "AC Power:\n sleep 15\nBattery Power:\n sleep 10\n")
        self.status.write_text(status("terminal", "peer-process-invalid", "12345678-1234-1234-1234-123456789abc"), encoding="utf-8")
        for ac, battery in ((0, 10), (15, 0)):
            with self.subTest(ac=ac, battery=battery):
                custom = "AC Power:\n sleep %s\nBattery Power:\n sleep %s\n" % (ac, battery)
                with self.assertRaisesRegex(preflight.PreflightError, "sleep-timers-not-restored"):
                    self.finalize_fixture(self.power_runner("Battery Power", custom=custom))
                self.assertFalse(self.final.exists())

    def test_baseline_schema_rejects_unknown_source_and_invalid_timers(self):
        self.bind_fixture()
        active = json.loads(self.active.read_text(encoding="utf-8"))
        for key, value in (("power_source", "UPS"), ("ac_sleep_minutes", True), ("battery_sleep_minutes", -1), ("battery_sleep_minutes", "10")):
            with self.subTest(key=key, value=value):
                forged = json.loads(json.dumps(active))
                forged["baseline"][key] = value
                path = self.root / ("forged-" + key + "-" + str(value) + ".json")
                preflight._write_new(str(path), forged)
                error = "receipt-noncanonical" if value == -1 else "receipt-schema-invalid"
                with self.assertRaisesRegex(preflight.PreflightError, error):
                    preflight._load_receipt(str(path), "active")

    def test_finalization_requires_peer_death_and_no_rearmed_override(self):
        self.bind_fixture("Battery Power")
        session = "12345678-1234-1234-1234-123456789abc"
        for reason, disabled in (("user-end", 0), ("peer-process-invalid", 1)):
            with self.subTest(reason=reason, disabled=disabled):
                self.status.write_text(status("terminal", reason, session), encoding="utf-8")
                with self.assertRaisesRegex(preflight.PreflightError, "rollback-or-terminal-unverified"):
                    self.finalize_fixture(self.power_runner("Battery Power", disabled))
                self.assertFalse(self.final.exists())

    def test_legacy_ac_preflight_upgrades_but_legacy_active_cannot_finalize(self):
        value = preflight._observe_before(self.args(), self.runner)
        value["schema_version"] = preflight.LEGACY_RECEIPT_SCHEMA
        preflight._write_new(str(self.receipt), value)
        self.status.write_text(status("active", "steady", "12345678-1234-1234-1234-123456789abc"), encoding="utf-8")
        preflight.bind_active(str(self.receipt), str(self.active), str(self.status), str(self.manifest), str(self.binding), "/Applications/LidSwitch.app", "/Library/Application Support/LidSwitch/Current/LidSwitchHelper", self.power_runner(disabled=1))
        active, _ = preflight._load_receipt(str(self.active), "active")
        self.assertEqual(active["schema_version"], preflight.RECEIPT_SCHEMA)
        active["schema_version"] = preflight.LEGACY_RECEIPT_SCHEMA
        del active["baseline"]
        legacy = self.root / "legacy-active.json"
        preflight._write_new(str(legacy), active)
        with self.assertRaisesRegex(preflight.PreflightError, "receipt-phase-invalid"):
            preflight._load_receipt(str(legacy), "active")
        value["before"]["power_source"] = "Battery"
        forged = self.root / "legacy-battery-preflight.json"
        preflight._write_new(str(forged), value)
        with self.assertRaisesRegex(preflight.PreflightError, "receipt-schema-invalid"):
            preflight._load_receipt(str(forged), "preflight")

    def test_custom_sleep_accepts_both_native_section_orders_and_canonicalizes(self):
        expected = {"AC Power": 0, "Battery Power": 10}
        self.assertEqual(
            preflight._custom_sleep("AC Power:\n sleep 0\nBattery Power:\n sleep 10\n"),
            expected,
        )
        self.assertEqual(
            preflight._custom_sleep("Battery Power:\n sleep 10\nAC Power:\n sleep 0\n"),
            expected,
        )

    def test_preflight_rejects_unknown_lid_mode_and_binding_hash(self):
        bad = self.args(); bad.lid_open_observed = "yes"
        with self.assertRaisesRegex(preflight.PreflightError, "lid-open-observation-mode-invalid"):
            preflight._observe_before(bad, self.runner)
        self.binding_value["candidate_manifest_sha256"] = "f" * 64
        self.binding.write_bytes(canonical(self.binding_value))
        with self.assertRaisesRegex(preflight.PreflightError, "candidate-binding-mismatch"):
            preflight._binding(str(self.manifest), str(self.binding))

    def test_preflight_accepts_programmatic_open_lid_and_binds_exact_observation(self):
        args = self.args(); args.lid_open_observed = preflight.LID_OPEN_IOREG
        value = preflight._observe_before(args, self.runner_with_ioreg(IOREG_OPEN_OUTPUT))
        self.assertEqual(value["lid_observation"], {
            "method": "ioreg-AppleClamshellState",
            "state": "open",
            "property": "AppleClamshellState",
            "value": "No",
            "raw_sha256": hashlib.sha256(IOREG_OPEN_OUTPUT.encode("utf-8")).hexdigest(),
        })
        self.assertIn(preflight.IOREG_CLAMSHELL_COMMAND, self.commands)
        preflight._write_new(str(self.receipt), value)
        loaded, _ = preflight._load_receipt(str(self.receipt), "preflight")
        self.assertEqual(loaded["lid_observation"], value["lid_observation"])
        forged = json.loads(json.dumps(value))
        forged["lid_observation"]["value"] = "Yes"
        forged_path = self.root / "forged-lid-observation.json"
        preflight._write_new(str(forged_path), forged)
        with self.assertRaisesRegex(preflight.PreflightError, "receipt-schema-invalid"):
            preflight._load_receipt(str(forged_path), "preflight")

    def test_programmatic_lid_parser_rejects_closed_malformed_and_ambiguous_evidence(self):
        cases = (
            ("closed", IOREG_OPEN_OUTPUT.replace(" = No", " = Yes"), "lid-closed"),
            ("missing", "+-o IOPMrootDomain\n  | {\n  | }\n", "lid-state-observation-invalid"),
            ("malformed", "AppleClamshellState = No\n", "lid-state-observation-invalid"),
            ("ambiguous", IOREG_OPEN_OUTPUT + '  |   "AppleClamshellState" = Yes\n', "lid-state-observation-invalid"),
        )
        for label, output, error in cases:
            with self.subTest(label=label):
                args = self.args(); args.lid_open_observed = preflight.LID_OPEN_IOREG
                with self.assertRaisesRegex(preflight.PreflightError, error):
                    preflight._observe_before(args, self.runner_with_ioreg(output))

    def test_preflight_accepts_only_exact_production_safe_idle_status(self):
        accepted = (
            ("inactive", "pristine", "none"),
            ("inactive", "legacy-migration", "none"),
            ("inactive", "legacy-migration-superseded", "none"),
            ("terminal", "legacy-migration", "12345678-1234-1234-9234-123456789abc"),
            ("terminal", "peer-restore", "12345678-1234-1234-9234-123456789abc"),
            ("terminal", "user-end", "12345678-1234-1234-9234-123456789abc"),
        )
        for state_name, reason, session in accepted:
            with self.subTest(accepted=(state_name, reason, session)):
                self.status.write_text(status(state_name, reason, session), encoding="utf-8")
                observed = preflight._observe_before(self.args(), self.runner)
                self.assertEqual(observed["before"]["status_state"], state_name)
                self.assertEqual(observed["before"]["status_reason"], reason)
                self.assertEqual(observed["before"]["status_session"], session)
        rejected = (
            ("idle", "safe-idle", "none"),
            ("inactive", "unknown", "none"),
            ("inactive", "pristine", "12345678-1234-1234-1234-123456789abc"),
            ("terminal", "pristine", "12345678-1234-1234-9234-123456789abc"),
            ("inactive", "legacy-migration", "12345678-1234-1234-1234-123456789abc"),
            ("terminal", "legacy-migration", "none"),
            ("terminal", "legacy-migration-superseded", "12345678-1234-1234-9234-123456789abc"),
            ("terminal", "legacy-migration", "12345678-1234-1234-9234-123456789ABC"),
            ("terminal", "peer-restore", "none"),
            ("terminal", "peer-restore", "12345678-1234-1234-9234-123456789ABC"),
            ("terminal", "user-end", "none"),
            ("terminal", "user-end", "12345678-1234-1234-9234-123456789ABC"),
            ("terminal", "peer-process-invalid", "none"),
            ("terminal", "peer-process-invalid", "12345678-1234-1234-9234-123456789abc"),
            ("terminal", "detached-user-restore", "12345678-1234-1234-9234-123456789abc"),
        )
        for state_name, reason, session in rejected:
            with self.subTest(rejected=(state_name, reason, session)):
                self.status.write_text(status(state_name, reason, session), encoding="utf-8")
                with self.assertRaisesRegex(preflight.PreflightError, "active-lease-present"):
                    preflight._observe_before(self.args(), self.runner)

        self.status.write_text(status("inactive", "legacy-migration", "none"), encoding="utf-8")
        forged = preflight._observe_before(self.args(), self.runner)
        forged["before"]["status_reason"] = "unknown"
        preflight._write_new(str(self.receipt), forged)
        with self.assertRaisesRegex(preflight.PreflightError, "receipt-schema-invalid"):
            preflight._load_receipt(str(self.receipt), "preflight")

    def test_preflight_rejects_stale_applied_state_and_has_no_mutating_command_source(self):
        pathlib.Path(self.args().applied_state).write_text("stale\n", encoding="utf-8")
        with self.assertRaisesRegex(preflight.PreflightError, "active-lease-present"):
            preflight._observe_before(self.args(), self.runner)
        source = (pathlib.Path(__file__).resolve().parent / "candidate_canary_preflight.py").read_text(encoding="utf-8")
        for forbidden in ("pmset -a", "launchctl", "sudo ", "/bin/kill"):
            self.assertNotIn(forbidden, source)

    def test_receipts_are_create_once_and_final_requires_the_same_session(self):
        preflight._write_new(str(self.receipt), preflight._observe_before(self.args(), self.runner))
        with self.assertRaises(FileExistsError):
            preflight._write_new(str(self.receipt), {"reused": True})
        self.status.write_text(status("active", "steady", "12345678-1234-1234-1234-123456789abc"), encoding="utf-8")
        preflight.bind_active(str(self.receipt), str(self.active), str(self.status), str(self.manifest), str(self.binding), "/Applications/LidSwitch.app", "/Library/Application Support/LidSwitch/Current/LidSwitchHelper", lambda argv: (0, " SleepDisabled 1\n") if argv == ("/usr/bin/pmset", "-g", "live") else self.runner(argv))
        self.status.write_text(status("terminal", "peer-process-invalid", "aaaaaaaa-1234-1234-1234-123456789abc"), encoding="utf-8")
        with self.assertRaisesRegex(preflight.PreflightError, "rollback-or-terminal-unverified"):
            preflight.finalize(str(self.active), str(self.final), str(self.status), str(self.manifest), str(self.binding), "/Applications/LidSwitch.app", "/Library/Application Support/LidSwitch/Current/LidSwitchHelper", lambda argv: (0, " SleepDisabled 0\n") if argv == ("/usr/bin/pmset", "-g", "live") else self.runner(argv))

    def test_live_script_requires_receipt_chain_without_removing_existing_rollback_checks(self):
        source = (pathlib.Path(__file__).resolve().parent / "validate_live_state.sh").read_text(encoding="utf-8")
        for token in ("LIDSWITCH_CONTROLLED_CANARY", "LIDSWITCH_CANARY_PREFLIGHT_RECEIPT", "LIDSWITCH_CANARY_ACTIVE_RECEIPT", "LIDSWITCH_CANARY_FINAL_RECEIPT", "read-enrollment-build", '= "$enrollment_build"', "bind-active", "finalize", "kill -KILL", "system sleep did not restore", "sleep override rearmed", "power_is_unchanged", "source_sleep_minutes", "active helper session changed", "terminal session is not the killed generation"):
            self.assertIn(token, source)
        self.assertNotIn("power_is_ac", source)

    def test_peer_death_reason_is_bound_to_the_helper_source_contract(self):
        root = pathlib.Path(__file__).resolve().parent.parent
        helper = (root / "Sources/LidSwitchHelper/HelperControlService.swift").read_text(encoding="utf-8")
        canary = (root / "script/candidate_canary_preflight.py").read_text(encoding="utf-8")
        live = (root / "script/validate_live_state.sh").read_text(encoding="utf-8")
        self.assertIn('restoreActive(reason: "peer-process-invalid"', helper)
        self.assertIn('PEER_DEATH_REASON = "peer-process-invalid"', canary)
        self.assertIn('"peer-process-invalid"', live)
        self.assertNotIn("-".join(("peer", "invalidation")), canary + live)


if __name__ == "__main__":
    unittest.main(verbosity=2)
