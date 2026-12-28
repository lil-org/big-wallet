import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import plistlib
import shutil
import stat
import subprocess
import tempfile
import unittest
from unittest.mock import patch


spec = importlib.util.spec_from_file_location('upgrade_host', Path(__file__).resolve().parents[1] / 'host.py')
host = importlib.util.module_from_spec(spec)
spec.loader.exec_module(host)
upgrade = host.xcode_upgrade_module()


class XcodeUpgradeTests(unittest.TestCase):
    def setUp(self):
        self.stack = contextlib.ExitStack()
        self.addCleanup(self.stack.close)
        self.directory = Path(self.stack.enter_context(tempfile.TemporaryDirectory())).resolve()
        self.root = self.directory / 'repository'
        self.state = self.directory / 'state'
        self.state.mkdir()
        self.paths = upgrade.pin_paths(self.root)
        for path in self.paths:
            path.parent.mkdir(parents=True, exist_ok=True)
        self.environment = host.read_json(host.TOOLS / 'environment.json')
        self.environment['xcode'] = {'version': '27.0', 'buildVersion': '27A266a'}
        self.environment['safariSynchronization']['framework'].update(
            version='25228', imageUUID='6C9998E3-2351-34D3-BAAB-B523F500A26A')
        self.environment['localPreference'] = {'preserve': True}
        self.paths[0].write_text(json.dumps(self.environment, indent=2) + '\n')
        self.paths[1].write_bytes(upgrade.pins_module().render_safari_header(self.environment))
        for path in self.paths:
            path.chmod(0o644)
        self.xcode = self.directory / 'Selected Xcode' / 'Xcode.app'
        (self.xcode / 'Contents/_CodeSignature').mkdir(parents=True)
        (self.xcode / 'Contents/_CodeSignature/CodeResources').write_bytes(b'signed resources')
        self.target_xcode = {'version': '27.1', 'buildVersion': '27A9275'}
        (self.xcode / 'Contents/version.plist').write_bytes(plistlib.dumps({
            'CFBundleShortVersionString': '27.1', 'ProductBuildVersion': '27A9275'}))
        self.framework = self.xcode / 'Contents/Developer/Platforms/iPhoneSimulator.platform/Developer/Library/Frameworks/XCUIAutomation.framework'
        self.framework.mkdir(parents=True)
        (self.framework / 'Info.plist').write_bytes(plistlib.dumps({'CFBundleIdentifier': 'com.apple.dt.XCUIAutomation',
            'CFBundleVersion': '25229', 'CFBundleExecutable': 'XCUIAutomation'}))
        self.target_framework = {'bundleIdentifier': 'com.apple.dt.XCUIAutomation', 'version': '25229',
                                 'imageUUID': '8BF9E0BC-F620-35F8-9F7E-49542744F323'}
        self.stack.enter_context(patch.object(host, 'ROOT', self.root))
        self.checked = self.stack.enter_context(patch.object(host, 'checked', side_effect=self.command))
        self.output = self.stack.enter_context(contextlib.redirect_stdout(io.StringIO()))
        self.args = host.parser().parse_args(['--xcode', str(self.xcode), '--state-dir', str(self.state), 'upgrade-xcode'])

    def command(self, command, **kwargs):
        if command[0] == '/usr/bin/codesign':
            self.assertEqual(command, ['/usr/bin/codesign', '--verify', '--strict', self.xcode])
            return b''
        self.assertEqual(command[:3], ['/usr/bin/xcrun', 'dwarfdump', '--uuid'])
        self.assertEqual(kwargs['env']['DEVELOPER_DIR'], str(self.xcode / 'Contents/Developer'))
        return 'UUID: 8BF9E0BC-F620-35F8-9F7E-49542744F323 (arm64) XCUIAutomation\n'

    def installed(self):
        return upgrade.inspect_xcode(host, self.xcode)

    def ready(self, pending=False, prepared=True):
        record = {'vmId': 'fixture', 'sourceVM': str(self.args.vm), 'verifiedAt': 'verified',
                  'consoleUser': 'wallet-test', 'environment': self.environment,
                  'macos': {'version': '27.0.1', 'buildVersion': '26A434'},
                  'guestAccessID': '11111111-2222-4333-8444-555555555555',
                  'safariPreparation': {'preparationRunID': 'prepared', 'receiptSHA256': 'a' * 64},
                  'safariPreparationResult': str(self.state / 'results/prepared/artifacts/result.json')}
        if not prepared:
            record.pop('safariPreparation')
            record.pop('safariPreparationResult')
        template = self.state / ('candidate.vbvm' if pending else 'baseline.vbvm')
        (template / '.vbdata').mkdir(parents=True)
        host.atomic_plist(template / '.vbdata/Metadata.plist', {'uuid': record['vmId']})
        if pending:
            self.stack.enter_context(patch.object(host, 'ensure_disk_idle'))
            metadata = template.lstat()
            record['promotionPending'] = {'backup': 'previous-baseline-' + 'a' * 32 + '.vbvm',
                                          'candidateFileID': [metadata.st_dev, metadata.st_ino]}
            run_id, exchange = host.new_exchange(self.state, 'setup-validation')
            report = exchange / 'artifacts/result.json'
            host.atomic_json(report, {'status': 'passed', 'runId': run_id, 'vmId': record['vmId'], 'finishedAt': 'fixture',
                                      'identity': {'vmId': record['vmId'], 'consoleUser': record['consoleUser']}})
            record['validationResult'] = str(report)
        host.atomic_json(self.state / ('candidate.json' if pending else 'baseline.json'), record)
        self.stack.enter_context(patch.object(host, 'validate_vm', return_value={
            'hardware': {'cpuCount': 5, 'networkDevices': [{}], '_storageDevices': [{}]}}))
        self.validate_prepared = self.stack.enter_context(patch.object(host, 'validate_prepared_vm'))
        self.stack.enter_context(patch.object(host, 'check_capacity', return_value={'availableBytes': 123}))
        self.stack.enter_context(patch.object(host, 'manifest_node', return_value={'version': 'v26.5.0'}))
        self.stack.enter_context(patch.object(host, 'inherited_safari_preparation', side_effect=lambda state, record, user: {
            key: record[key] for key in ('safariPreparation', 'safariPreparationResult') if key in record}))

    def report(self):
        return host.read_json(Path(host.read_json(self.state / 'latest-xcode-upgrade.json')['result']))

    def assert_blocked_before_pin_adoption(self, issue):
        original = [(path.read_bytes(), path.stat().st_mtime_ns) for path in self.paths]
        for check in (True, False):
            with self.subTest(check=check), patch.object(self.args, 'check', check), \
                    contextlib.redirect_stdout(io.StringIO()) as output, \
                    patch.object(upgrade, 'adopt_pins', side_effect=AssertionError('No pin adoption')):
                self.assertEqual(upgrade.upgrade(host.host_services(), self.args, self.state), 2)
                report = json.loads(output.getvalue())
                baseline = next(item for item in report['prerequisites'] if item['name'] == 'baseline')
                self.assertEqual(baseline['status'], 'blocked')
                self.assertIn(issue, baseline['detail'])
                self.assertEqual([(path.read_bytes(), path.stat().st_mtime_ns) for path in self.paths], original)
        self.assertFalse((self.state / 'upgrades').exists())
        self.assertFalse((self.state / 'xcode-pin-update.json').exists())

    def test_inspection_uses_selected_signed_xcode_and_arm64_framework(self):
        value = self.installed()
        self.assertEqual(value['xcode'], self.target_xcode)
        self.assertEqual(value['safariSynchronization']['framework'], self.target_framework)
        self.assertEqual(self.checked.call_count, 2)

    def test_invalid_or_unsigned_xcode_never_changes_pins(self):
        original = [path.read_bytes() for path in self.paths]
        for invalid in ({'CFBundleShortVersionString': '27.1', 'ProductBuildVersion': 'bad'},
                        {'CFBundleShortVersionString': '27.1\n', 'ProductBuildVersion': '27A9275'}):
            (self.xcode / 'Contents/version.plist').write_bytes(plistlib.dumps(invalid))
            with self.assertRaisesRegex(host.RunnerError, 'invalid version/build'):
                self.installed()
        (self.xcode / 'Contents/version.plist').write_bytes(plistlib.dumps({
            'CFBundleShortVersionString': '27.1', 'ProductBuildVersion': '27A9275'}))
        with patch.object(host, 'checked', side_effect=host.RunnerError('invalid signature')):
            with self.assertRaisesRegex(host.RunnerError, 'invalid signature'):
                upgrade.upgrade(host, self.args, self.state)
        self.assertEqual([path.read_bytes() for path in self.paths], original)
        self.assertFalse((self.state / 'xcode-pin-update.json').exists())

    def test_missing_or_ambiguous_arm64_image_is_rejected(self):
        for output in ('UUID: 8BF9E0BC-F620-35F8-9F7E-49542744F323 (x86_64) image\n',
                       'UUID: 8BF9E0BC-F620-35F8-9F7E-49542744F323 (arm64) image\n' * 2):
            with patch.object(host, 'checked', side_effect=[b'', output]):
                with self.assertRaisesRegex(host.RunnerError, 'exactly one arm64'):
                    self.installed()

    def test_pin_adoption_preserves_other_settings_modes_and_noop_bytes(self):
        value = self.installed()
        target = upgrade.adopt_pins(host, self.state, self.root, value)
        self.assertEqual(target['xcode'], self.target_xcode)
        self.assertEqual(target['safariSynchronization']['framework'], self.target_framework)
        for key in set(self.environment) - {'xcode', 'safariSynchronization'}:
            self.assertEqual(target[key], self.environment[key])
        self.assertEqual(self.paths[1].read_bytes(), upgrade.pins_module().render_safari_header(target))
        before = [(path.read_bytes(), path.stat().st_mtime_ns) for path in self.paths]
        upgrade.adopt_pins(host, self.state, self.root, value)
        self.assertEqual([(path.read_bytes(), path.stat().st_mtime_ns) for path in self.paths], before)
        self.assertTrue(all(stat.S_IMODE(path.stat().st_mode) == 0o644 for path in self.paths))
        self.assertFalse((self.state / 'xcode-pin-update.json').exists())

    def interrupt_update(self):
        write = upgrade.write_pin
        def interrupted(host, path, *args):
            if path == self.paths[1]:
                raise OSError('interrupted before header replacement')
            return write(host, path, *args)
        with patch.object(upgrade, 'write_pin', side_effect=interrupted):
            with self.assertRaisesRegex(OSError, 'interrupted'):
                upgrade.adopt_pins(host, self.state, self.root, self.installed())

    def test_interrupted_pair_resumes_without_reverting_environment(self):
        self.interrupt_update()
        self.assertEqual(host.read_json(self.paths[0])['xcode'], self.target_xcode)
        self.assertTrue((self.state / 'xcode-pin-update.json').exists())
        target = upgrade.adopt_pins(host, self.state, self.root, self.installed())
        self.assertEqual(self.paths[1].read_bytes(), upgrade.pins_module().render_safari_header(target))
        self.assertFalse((self.state / 'xcode-pin-update.json').exists())

    def test_interrupted_pair_refuses_intervening_local_edits(self):
        self.interrupt_update()
        self.paths[1].write_text('local edit\n')
        with self.assertRaisesRegex(host.RunnerError, 'local edits'):
            upgrade.adopt_pins(host, self.state, self.root, self.installed())
        self.assertEqual(self.paths[1].read_text(), 'local edit\n')
        self.assertTrue((self.state / 'xcode-pin-update.json').exists())

    def test_manual_generated_pin_edit_is_not_overwritten(self):
        original = self.paths[0].read_bytes()
        self.paths[1].write_text('custom header\n')
        with self.assertRaisesRegex(host.RunnerError, 'preserve local edits'):
            upgrade.adopt_pins(host, self.state, self.root, self.installed())
        self.assertEqual(self.paths[0].read_bytes(), original)

    def test_check_does_not_create_state_mutate_sources_or_launch_vm(self):
        self.ready()
        self.args.check = True
        before = {str(path): (path.read_bytes(), path.stat().st_mtime_ns) for path in self.directory.rglob('*') if path.is_file()}
        with patch.object(host, 'private_directory', side_effect=AssertionError('No directories')), \
                patch.object(host, 'setup', side_effect=AssertionError('No setup')), \
                patch.object(host, 'run_tests', side_effect=AssertionError('No tests')):
            self.assertEqual(upgrade.upgrade(host, self.args, self.state), 0)
        after = {str(path): (path.read_bytes(), path.stat().st_mtime_ns) for path in self.directory.rglob('*') if path.is_file()}
        self.assertEqual(before, after)

    def test_main_check_does_not_create_missing_state(self):
        missing = self.directory / 'missing-state'
        self.stack.enter_context(patch.object(host, 'xcode_upgrade_module', return_value=upgrade))
        self.stack.enter_context(patch.object(host, 'validate_vm', return_value={'hardware': {'cpuCount': 5}}))
        self.stack.enter_context(patch.object(host, 'check_capacity', return_value={}))
        self.stack.enter_context(patch.object(host, 'manifest_node', return_value={}))
        with patch.object(host, 'private_directory', side_effect=AssertionError('No writes')):
            self.assertEqual(host.main(['--xcode', str(self.xcode), '--state-dir', str(missing), 'upgrade-xcode', '--check']), 2)
        self.assertFalse(missing.exists())

    def test_check_entrypoint_suppresses_dynamic_import_bytecode(self):
        wrapper = self.root / 'Scripts/test_vm.sh'
        shutil.copyfile(Path(__file__).resolve().parents[2] / 'test_vm.sh', wrapper)
        for name in ('host.py', 'vm_network.py', 'xcode_upgrade.py', 'environment_pins.py'):
            shutil.copyfile(host.TOOLS / name, self.root / 'Scripts/vm' / name)
        missing = self.directory / 'absent-state'
        completed = subprocess.run(['/bin/sh', str(wrapper), '--xcode', str(self.xcode),
                                    '--state-dir', str(missing), 'upgrade-xcode', '--check'],
                                   capture_output=True, text=True, timeout=30)
        self.assertEqual(completed.returncode, 2)
        self.assertIn('codesign failed', completed.stderr)
        self.assertFalse(missing.exists())
        self.assertEqual(list(self.root.rglob('*.pyc')), [])

    def test_pending_promotion_can_reach_setup_without_baseline_bundle(self):
        self.ready(pending=True)
        report, _ = upgrade.preview(host, self.args, self.state)
        self.assertEqual(report['status'], 'ready')
        self.assertTrue(next(check for check in report['prerequisites'] if check['name'] == 'baseline')['detail']['promotionPending'])
        self.assertEqual(self.validate_prepared.call_args.args[0], self.state / 'candidate.vbvm')

    def test_pending_promotion_after_swap_can_publish_missing_baseline_record(self):
        self.ready(pending=True)
        (self.state / 'candidate.vbvm').rename(self.state / 'baseline.vbvm')
        self.args.check = True
        self.assertEqual(upgrade.upgrade(host.host_services(), self.args, self.state), 0)
        self.assertEqual(self.validate_prepared.call_args.args[0], self.state / 'baseline.vbvm')
        self.assertFalse((self.state / 'baseline.json').exists())

    def test_pending_promotion_requires_macos_identity_before_pin_adoption(self):
        self.ready(pending=True)
        path = self.state / 'candidate.json'
        record = host.read_json(path)
        del record['macos']
        host.atomic_json(path, record)
        self.assert_blocked_before_pin_adoption('macOS version/build')

    def test_invalid_clone_metadata_blocks_pin_adoption(self):
        self.ready()
        metadata = self.state / 'baseline.vbvm/.vbdata/Metadata.plist'
        metadata.unlink()
        self.assert_blocked_before_pin_adoption('Metadata.plist')
        host.atomic_plist(metadata, [])
        self.assert_blocked_before_pin_adoption('Expected a property list dictionary')

    def test_fifo_clone_metadata_is_rejected_without_waiting_for_a_writer(self):
        self.ready()
        metadata = self.state / 'baseline.vbvm/.vbdata/Metadata.plist'
        metadata.unlink()
        os.mkfifo(metadata)
        original_open = os.open

        def guarded_open(path, flags, *args, **kwargs):
            if Path(path) == metadata:
                self.assertTrue(flags & os.O_NONBLOCK)
            return original_open(path, flags, *args, **kwargs)

        with patch.object(os, 'open', guarded_open):
            self.assert_blocked_before_pin_adoption('Expected a regular file')

    def test_pending_promotion_checks_the_incoming_clone_metadata_before_pin_adoption(self):
        self.ready(pending=True)
        (self.state / 'candidate.vbvm/.vbdata/Metadata.plist').write_bytes(b'invalid')
        self.assert_blocked_before_pin_adoption('Cannot decode property list')

    def make_candidate_hardware(self, candidate):
        (candidate / '.vbdata').mkdir(parents=True, exist_ok=True)
        for name in ('Disk.img', 'AuxiliaryStorage', 'HardwareModel', 'MachineIdentifier'):
            (candidate / name).write_bytes(b'fixture')
        devices = [{'isBootVolume': True, 'backing': {'managedImage': {'_0': {'filename': 'Disk', 'format': 0}}}}]
        return {'cpuCount': 4, 'memorySize': 8 * 1024 ** 3, '_storageDevices': devices}

    def test_pending_promotion_requires_recorded_and_target_build_disk_sizes_before_and_after_swap(self):
        validate_vm, validate_prepared_vm = host.validate_vm, host.validate_prepared_vm
        self.environment['buildData']['bytes'] = 1024
        host.atomic_json(self.paths[0], self.environment)
        self.ready(pending=True)
        self.validate_prepared.side_effect = validate_prepared_vm
        host.validate_vm.side_effect = lambda vm, **kwargs: (
            host.validate_vm.return_value if vm == self.args.vm else validate_vm(vm, **kwargs))
        candidate = self.state / 'candidate.vbvm'
        baseline = self.state / 'baseline.vbvm'
        hardware = self.make_candidate_hardware(candidate)
        hardware['networkDevices'] = [{'macAddress': '02:00:00:00:00:01'}]
        host.atomic_plist(candidate / '.vbdata/Config.plist', {'systemType': 'mac', 'hardware': hardware})
        shutil.copytree(candidate, baseline)
        host.configure_build_storage(candidate, 1024)
        host.configure_build_storage(baseline, 2048)
        record_path = self.state / 'candidate.json'
        record = host.read_json(record_path)
        previous = host.read_json(record_path)
        previous.pop('promotionPending')
        previous['environment']['buildData']['bytes'] = 2048
        host.atomic_json(self.state / 'baseline.json', previous)
        self.args.check = True
        for template in (candidate, baseline):
            if template == baseline:
                backup = self.state / record['promotionPending']['backup']
                with patch.object(host, 'ensure_disk_idle'):
                    host.preserve_previous_baseline_record(self.state, record, candidate, backup)
                baseline.rename(backup)
                candidate.rename(baseline)
            for recorded, actual, issue in [(None, 1024, 'valid build disk size'), (0, 1024, 'valid build disk size'),
                                            (512, 1024, 'BuildData.img size'), (512, 512, 'BuildData.img size'),
                                            (1024, 1024, None)]:
                with self.subTest(template=template, recorded=recorded, actual=actual):
                    if recorded is None:
                        record['environment'].pop('buildData')
                    else:
                        record['environment']['buildData'] = {**self.environment['buildData'], 'bytes': recorded}
                    host.atomic_json(record_path, record)
                    (template / 'BuildData.img').write_bytes(b'x' * actual)
                    if issue:
                        self.assert_blocked_before_pin_adoption(issue)
                    else:
                        self.assertEqual(upgrade.upgrade(host.host_services(), self.args, self.state), 0)

    def test_pending_promotion_requires_previous_record_and_matching_identity_before_swap(self):
        self.ready(pending=True)
        (self.state / 'baseline.vbvm').mkdir()
        self.assert_blocked_before_pin_adoption('baseline.json')
        for previous, issue in [({'vmId': None}, 'VM identity'), ({'vmId': 'other-vm'}, 'different VM identities'),
                                ({'vmId': 'fixture', 'promotionPending': {}}, 'promotionPending in baseline.json')]:
            with self.subTest(previous=previous):
                host.atomic_json(self.state / 'baseline.json', previous)
                self.assert_blocked_before_pin_adoption(issue)

    def test_pending_promotion_rejects_invalid_or_unrecorded_backup_before_pin_adoption(self):
        self.ready(pending=True)
        path = self.state / 'candidate.json'
        record = host.read_json(path)
        pending = record['promotionPending']
        backup = self.state / pending['backup']
        for invalid in (None, {}, 'invalid', {**pending, 'backup': '../' + backup.name}):
            with self.subTest(invalid=invalid):
                host.atomic_json(path, {**record, 'promotionPending': invalid})
                self.assert_blocked_before_pin_adoption('invalid backup path')
        host.atomic_json(path, record)
        backup.mkdir()
        self.assert_blocked_before_pin_adoption('unrecorded VM backup')
        backup.rmdir()
        backup_record = backup.with_suffix('.json')
        backup_record.mkdir()
        self.assert_blocked_before_pin_adoption('regular file')
        backup_record.rmdir()
        backup_record.write_bytes(b'conflict')
        self.assert_blocked_before_pin_adoption('metadata without a previous baseline')
        (self.state / 'baseline.vbvm').mkdir()
        host.atomic_json(self.state / 'baseline.json', {'vmId': record['vmId']})
        self.assert_blocked_before_pin_adoption('already contains another record')
        self.assertEqual(backup_record.read_bytes(), b'conflict')
        self.assertEqual(host.read_json(path), record)

    def test_pending_promotion_check_does_not_stage_a_backup_or_update_the_journal(self):
        self.ready(pending=True)
        record = host.read_json(self.state / 'candidate.json')
        baseline = self.state / 'baseline.vbvm'
        baseline.mkdir()
        original = self.state / 'baseline.json'
        host.atomic_json(original, {'vmId': record['vmId']})
        backup = self.state / record['promotionPending']['backup']
        self.args.check = True
        for existing in (False, True):
            with self.subTest(existing=existing):
                if existing:
                    shutil.copyfile(original, backup.with_suffix('.json'))
                with patch.object(host, 'atomic_output', side_effect=AssertionError('No backup writes')), \
                        patch.object(host, 'atomic_json', side_effect=AssertionError('No journal writes')):
                    self.assertEqual(upgrade.upgrade(host.host_services(), self.args, self.state), 0)
                self.assertFalse(backup.exists())
                self.assertEqual(backup.with_suffix('.json').exists(), existing)
                self.assertEqual(host.read_json(self.state / 'candidate.json'), record)
                self.assertTrue(baseline.is_dir())
                self.assertTrue((self.state / 'candidate.vbvm').is_dir())

    def test_pending_promotion_validates_recorded_backup_through_both_moves_before_pin_adoption(self):
        self.ready(pending=True)
        candidate = self.state / 'candidate.vbvm'
        baseline = self.state / 'baseline.vbvm'
        baseline.mkdir()
        path = self.state / 'candidate.json'
        record = host.read_json(path)
        original = self.state / 'baseline.json'
        host.atomic_json(original, {'vmId': record['vmId']})
        backup = self.state / record['promotionPending']['backup']
        backup_record = backup.with_suffix('.json')
        host.preserve_previous_baseline_record(self.state, record, candidate, backup)
        saved = backup_record.read_bytes()
        for field in ('backupRecordSHA256', 'backupFileID'):
            with self.subTest(missing=field):
                pending = dict(record['promotionPending'])
                del pending[field]
                host.atomic_json(path, {**record, 'promotionPending': pending})
                self.assert_blocked_before_pin_adoption('metadata backup changed')
        host.atomic_json(path, record)
        original.write_bytes(saved + b' ')
        self.assert_blocked_before_pin_adoption('metadata changed before promotion')
        original.write_bytes(saved)
        self.args.check = True
        for phase in ('before-swap', 'previous-moved', 'candidate-moved'):
            with self.subTest(phase=phase):
                if phase == 'previous-moved':
                    baseline.rename(backup)
                elif phase == 'candidate-moved':
                    candidate.rename(baseline)
                backup_record.unlink()
                self.assert_blocked_before_pin_adoption(backup_record.name)
                backup_record.write_bytes(saved + b' ')
                self.assert_blocked_before_pin_adoption('metadata backup changed')
                backup_record.write_bytes(saved)
                previous = baseline if phase == 'before-swap' else backup
                preserved = self.state / 'preserved.vbvm'
                previous.rename(preserved)
                previous.mkdir()
                self.assert_blocked_before_pin_adoption('no longer matches its metadata')
                previous.rmdir()
                preserved.rename(previous)
                self.assertEqual(upgrade.upgrade(host.host_services(), self.args, self.state), 0)
                self.assertEqual(host.read_json(path), record)

    def test_invalid_baseline_identity_blocks_upgrade_before_pin_adoption(self):
        self.ready()
        baseline = self.state / 'baseline.json'
        record = host.read_json(baseline)
        for changes, issue in [({'vmId': None, 'guestAccessID': None}, 'VM identity'),
                               ({'vmId': 7}, 'VM identity'), ({'vmId': '_fixture'}, 'VM identity'),
                               ({'promotionPending': {}}, 'promotionPending in baseline.json'),
                               ({'promotionPending': None}, 'promotionPending in baseline.json'),
                               ({'macos': {'version': 'invalid', 'buildVersion': '26A434'}}, 'macOS version/build'),
                               ({'consoleUser': 7}, 'guest account'), ({'guestAccessID': 'invalid'}, 'guest account')]:
            with self.subTest(changes=changes):
                host.atomic_json(baseline, {**record, **changes})
                self.assert_blocked_before_pin_adoption(issue)

    def test_retained_candidate_requires_matching_vm_source_and_valid_guest_account(self):
        self.ready()
        record = host.read_json(self.state / 'baseline.json')
        record.pop('verifiedAt')
        (self.state / 'candidate.vbvm').mkdir()
        for changes, issue in [({'vmId': 'another-vm'}, 'different VM identities'),
                               ({'sourceVM': str(self.directory / 'other.vbvm')}, 'another source VM'),
                               ({'consoleUser': 'bad/user'}, 'guest account'),
                               ({'consoleUser': 'other-user'}, 'verified baseline guest account'),
                               ({'macos': {'version': '27.0.1', 'buildVersion': 'invalid'}}, 'macOS version/build'),
                               ({'guestAccessID': 'invalid'}, 'guest account'),
                               ({'guestAccessID': None}, 'guest account')]:
            with self.subTest(changes=changes):
                host.atomic_json(self.state / 'candidate.json', {**record, **changes})
                self.assert_blocked_before_pin_adoption(issue)

    def test_retained_candidate_hardware_is_checked_without_configuring_it(self):
        validate_vm = host.validate_vm
        self.environment['buildData']['bytes'] = 1024
        host.atomic_json(self.paths[0], self.environment)
        self.ready(prepared=False)
        candidate = self.state / 'candidate.vbvm'
        hardware = self.make_candidate_hardware(candidate)
        record = host.read_json(self.state / 'baseline.json')
        record.pop('verifiedAt')
        host.atomic_json(self.state / 'candidate.json', record)
        host.validate_vm.side_effect = lambda vm: validate_vm(vm) if vm == candidate else {'hardware': {'cpuCount': 5}}
        config = candidate / '.vbdata/Config.plist'
        disk = candidate / 'BuildData.img'
        devices = hardware['_storageDevices']
        def write_configuration():
            config.write_bytes(plistlib.dumps({'systemType': 'mac', 'hardware': hardware}))

        for networks in ([], [{}, {}], ['invalid']):
            with self.subTest(networks=networks):
                hardware['networkDevices'] = networks
                write_configuration()
                self.assert_blocked_before_pin_adoption('network device')
                self.assertFalse(disk.exists())
        hardware['networkDevices'] = [{}]
        write_configuration()
        original = config.read_bytes()
        self.args.check = True
        self.assertEqual(upgrade.upgrade(host.host_services(), self.args, self.state), 0)
        self.assertFalse(disk.exists())
        self.assertEqual(config.read_bytes(), original)

        disk.write_bytes(b'x' * 512)
        self.assert_blocked_before_pin_adoption('Unregistered')
        devices.append({'isBootVolume': False, 'backing': {'managedImage': {'_0': {'filename': 'BuildData', 'format': 0}}}})
        write_configuration()
        original = config.read_bytes()
        self.assert_blocked_before_pin_adoption('build disk size')
        self.assertEqual(disk.stat().st_size, 512)
        disk.write_bytes(b'x' * 1024)
        self.assertEqual(upgrade.upgrade(host.host_services(), self.args, self.state), 0)
        self.assertEqual(config.read_bytes(), original)

    def test_only_an_unfinished_construction_can_rebuild_a_partial_candidate(self):
        validate_vm = host.validate_vm
        self.ready()
        candidate = self.state / 'candidate.vbvm'
        candidate.mkdir()
        record = host.read_json(self.state / 'baseline.json')
        record.pop('verifiedAt')
        host.atomic_json(self.state / 'candidate.json', record)
        host.validate_vm.side_effect = lambda vm: validate_vm(vm) if vm == candidate else {'hardware': {'cpuCount': 5}}
        self.assert_blocked_before_pin_adoption('VM metadata')
        source = {'kind': 'baseline', **host.baseline_clone_identity(self.state)}
        info = candidate.lstat()
        record.update(constructionPending=True, constructionConsoleUser=record['consoleUser'], constructionSource=source,
                      constructionFileID=[info.st_dev, info.st_ino])
        host.atomic_json(self.state / 'candidate.json', record)
        self.args.check = True
        self.assertEqual(upgrade.upgrade(host.host_services(), self.args, self.state), 0)
        self.assertTrue(candidate.is_dir())
        for changes, issue in [({'constructionConsoleUser': None}, 'guest account'),
                               ({'constructionConsoleUser': 'different-user'}, 'guest account'),
                               ({'constructionSource': None}, 'clone source'),
                               ({'constructionSource': {**source, 'recordSHA256': '0' * 64}}, 'clone source'),
                               ({'constructionFileID': None}, 'identity of the unfinished candidate'),
                               ({'constructionFileID': source['fileID']}, 'identity of the unfinished candidate'),
                               ({'guestAccessID': None}, 'guest account'),
                               ({'sourceVM': str(self.directory / 'other.vbvm')}, 'another source VM')]:
            with self.subTest(changes=changes):
                host.atomic_json(self.state / 'candidate.json', {**record, **changes})
                self.assert_blocked_before_pin_adoption(issue)

    def pending_provisioning_candidate(self):
        self.ready(prepared=False)
        record = host.read_json(self.state / 'baseline.json')
        record.pop('verifiedAt')
        record.pop('guestAccessID')
        (self.state / 'candidate.vbvm').mkdir()
        _, exchange = host.new_exchange(self.state, 'setup')
        provision = exchange / 'provision'
        provision.mkdir()
        request = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'
        record['pendingProvisioning'] = {'path': str(provision), 'id': request, 'consoleUser': record['consoleUser']}
        configuration = {'vmId': record['vmId'], 'provisioningRequestID': request, 'consoleUser': record['consoleUser']}
        return record, provision, configuration

    def test_pending_access_replacement_requires_the_verified_baseline_user(self):
        record, provision, configuration = self.pending_provisioning_candidate()
        user = record['consoleUser']
        users = ((user, 'other-user'), ('other-user', user), ('other-user', 'other-user'), (user, user))
        (provision / 'password').write_bytes(b'fixture input')
        for options in ({'autologin': {'passwordFile': 'password'}}, {'provisionNewAccount': True}):
            pending = record['pendingProvisioning'].copy()
            if options.get('provisionNewAccount'):
                pending['initialAccountPasswordPath'] = str(self.state / 'initial-guest-password')
            for recorded, selected in users:
                with self.subTest(options=options, recorded=recorded, selected=selected):
                    pending['consoleUser'] = selected
                    candidate = {**record, 'consoleUser': recorded, 'pendingProvisioning': pending}
                    host.atomic_json(self.state / 'candidate.json', candidate)
                    host.atomic_json(provision / 'config.json', {**configuration, **options, 'consoleUser': selected})
                    if recorded == selected == user:
                        with patch.object(self.args, 'check', True):
                            self.assertEqual(upgrade.upgrade(host.host_services(), self.args, self.state), 0)
                    else:
                        self.assert_blocked_before_pin_adoption('verified baseline guest account')

    def test_only_pending_provisioning_with_new_access_can_replace_missing_guest_access(self):
        record, provision, configuration = self.pending_provisioning_candidate()
        host.atomic_json(self.state / 'candidate.json', record)
        host.atomic_json(provision / 'config.json', configuration)
        self.assert_blocked_before_pin_adoption('guest account')
        for invalid in (7, None, '../config.json'):
            with self.subTest(password_file=invalid):
                host.atomic_json(provision / 'config.json', {**configuration, 'autologin': {'passwordFile': invalid}})
                self.assert_blocked_before_pin_adoption('guest account password filename')
        configuration['autologin'] = {'passwordFile': 'password'}
        host.atomic_json(provision / 'config.json', {**configuration, 'vmId': 'another-vm'})
        self.assert_blocked_before_pin_adoption('recorded identity')
        host.atomic_json(provision / 'config.json', configuration)
        self.assert_blocked_before_pin_adoption('cannot locate the guest account password file')
        password = provision / 'password'
        password.mkdir()
        self.assert_blocked_before_pin_adoption('regular guest account password file')
        password.rmdir()
        password.symlink_to(provision / 'config.json')
        self.assert_blocked_before_pin_adoption('regular guest account password file')
        password.unlink()
        password.touch(mode=0o600)
        self.assert_blocked_before_pin_adoption('1 to 4096 bytes')
        password.write_bytes(b'x' * 4097)
        self.assert_blocked_before_pin_adoption('1 to 4096 bytes')
        password.write_bytes(b'x' * 4096)
        original = [(path.read_bytes(), path.stat().st_mtime_ns) for path in self.paths]
        self.args.check = True
        with patch.object(host, 'guest_access_module', side_effect=AssertionError('No guest access')):
            self.assertEqual(upgrade.upgrade(host.host_services(), self.args, self.state), 0)
        self.assertEqual([(path.read_bytes(), path.stat().st_mtime_ns) for path in self.paths], original)

    def test_stale_candidate_runtime_pins_block_upgrade_before_pin_adoption(self):
        self.ready()
        candidate = self.state / 'candidate.vbvm'
        candidate.mkdir()
        record = host.read_json(self.state / 'baseline.json')
        record['environment']['runtimes'][0]['buildVersion'] = 'older-build'
        for promoting in (False, True):
            with self.subTest(promoting=promoting):
                if promoting:
                    info = candidate.stat()
                    record['promotionPending'] = {'candidateFileID': [info.st_dev, info.st_ino]}
                host.atomic_json(self.state / 'candidate.json', record)
                self.assert_blocked_before_pin_adoption('simulator runtime pins')

    def test_unfinished_safari_activation_blocks_upgrade_before_pin_adoption(self):
        self.ready()
        record = host.read_json(self.state / 'baseline.json')
        host.atomic_json(self.state / 'candidate.json', {**record, 'safariActivationConstructionPending': True})
        with patch.object(upgrade, 'adopt_pins', side_effect=AssertionError('No pin adoption')):
            self.assertEqual(upgrade.upgrade(host, self.args, self.state), 2)
        self.assertIn('unfinished Safari activation', self.output.getvalue())

    def test_unrecorded_candidate_blocks_upgrade_before_pin_adoption(self):
        self.ready()
        candidate = self.state / 'candidate.vbvm'
        candidate.mkdir()
        with patch.object(upgrade, 'adopt_pins', side_effect=AssertionError('No pin adoption')):
            self.assertEqual(upgrade.upgrade(host, self.args, self.state), 2)
        self.assertIn('Unrecorded candidate', self.output.getvalue())
        self.assertTrue(candidate.is_dir())

    def test_preview_accepts_collected_safari_attempt_without_moving_it(self):
        self.ready(prepared=False)
        baseline = host.read_json(self.state / 'baseline.json')
        candidate = self.state / 'candidate.vbvm'
        candidate.mkdir()
        info = candidate.stat()
        run_id, exchange = host.new_exchange(self.state, 'setup-safari-preparation')
        archived = exchange / 'artifacts/result.json'
        host.atomic_json(archived, {'status': 'failed', 'runId': run_id, 'vmId': baseline['vmId'], 'finishedAt': 'fixture'})
        record = {**baseline, 'safariActivationSource': host.baseline_clone_identity(self.state),
                  'safariActivationFileID': [info.st_dev, info.st_ino],
                  'safariActivationAttempt': {'runId': run_id, 'result': str(archived), 'artifactsExported': True,
                                              'resultSHA256': host.hash_regular_file(archived)}}
        record.pop('verifiedAt')
        record.pop('guestAccessID')
        host.atomic_json(self.state / 'candidate.json', record)
        self.args.check = True
        with patch.object(host, 'ensure_disk_idle'):
            self.assertEqual(upgrade.upgrade(host.host_services(), self.args, self.state), 0)
        self.assertEqual(candidate.stat().st_ino, info.st_ino)
        self.assertEqual(host.read_json(self.state / 'candidate.json'), record)
        self.assertFalse(list(self.state.glob('retained-safari-*')))

    def test_invalid_safari_receipt_blocks_before_pin_adoption(self):
        self.ready()
        original = self.paths[0].read_bytes()
        with patch.object(host, 'inherited_safari_preparation', side_effect=host.RunnerError('invalid receipt')):
            self.assertEqual(upgrade.upgrade(host, self.args, self.state), 2)
        self.assertEqual(self.paths[0].read_bytes(), original)

    def test_missing_safari_preparation_allows_native_upgrade_before_requesting_activation(self):
        self.ready(prepared=False)
        original = self.paths[0].read_bytes()
        self.args.check = True
        self.assertEqual(upgrade.upgrade(host, self.args, self.state), 0)
        self.assertEqual(self.paths[0].read_bytes(), original)
        self.args.check = False

        def setup(args, state, environment, *, result_callback, propagate_cancellation):
            self.assertEqual(environment['xcode'], self.target_xcode)
            self.assertEqual(host.read_json(self.paths[0])['xcode'], self.target_xcode)
            baseline = host.read_json(state / 'baseline.json')
            baseline['environment'] = environment
            host.atomic_json(state / 'baseline.json', baseline)
            result_callback(state / 'setup-result.json', {'status': 'passed'})
            return 0

        with patch.object(host, 'setup', side_effect=setup) as provision, \
                patch.object(host, 'run_tests', side_effect=AssertionError('Safari activation is still required')):
            self.assertEqual(upgrade.upgrade(host, self.args, self.state), 2)
        provision.assert_called_once()
        result = self.report()
        self.assertTrue(result['baselineSetupVerified'])
        self.assertFalse(result['fullSuiteVerified'])
        self.assertEqual(result['status'], 'blocked')
        self.assertEqual([step['status'] for step in result['steps']], ['passed', 'blocked'])
        self.assertIn('setup --interactive --safari-activation', result['steps'][-1]['reason'])

    def test_driver_runs_required_vm_sequence_and_demands_full_coverage(self):
        self.ready()
        commands = []
        def setup(args, state, environment, *, result_callback, propagate_cancellation):
            commands.append(('setup', args.command))
            self.assertEqual(args.xcode, self.xcode)
            self.assertEqual(environment['runtimes'], self.environment['runtimes'])
            result_callback(self.state / 'setup-result.json', {'status': 'passed'})
            return 0
        def run(args, state, environment, *, result_callback):
            commands.append((args.stage, args.only_testing, args.configuration))
            self.assertEqual(args.signing, 'local')
            result_callback(self.state / f'run-{len(commands)}.json', {
                'status': 'passed', 'source': {'sha256': f'source-{len(commands)}'},
                'coverage': {'fullSuiteVerified': not args.stage and not args.only_testing}})
            return 0
        with patch.object(host, 'setup', side_effect=setup), patch.object(host, 'run_tests', side_effect=run):
            self.assertEqual(upgrade.upgrade(host.host_services(), self.args, self.state), 0)
        self.assertEqual(commands, [('setup', 'setup'), (['test'], ['Tests iOS/BWSafariSynchronizationTests'], 'Debug'),
            (['safari'], ['SafariLifecycleTests/testInstallAndNativeRoundtrip'], 'Debug'), ([], [], None)])
        result = self.report()
        self.assertEqual(result['status'], 'passed')
        self.assertTrue(result['fullSuiteVerified'])
        self.assertEqual(result['steps'][-1]['source'], {'sha256': 'source-4'})

    def test_setup_failure_and_cancellation_retain_exact_report_and_skip_runs(self):
        self.ready()
        for status in ('failed', 'cancelled', 'blocked'):
            with self.subTest(status=status):
                def setup(args, state, environment, *, result_callback, propagate_cancellation):
                    result_callback(self.state / 'failed-setup.json', {'status': status, 'reason': 'fixture'})
                    return 2
                with patch.object(host, 'setup', side_effect=setup), patch.object(host, 'run_tests', side_effect=AssertionError('No tests')):
                    self.assertEqual(upgrade.upgrade(host, self.args, self.state), 2)
                result = self.report()
                self.assertEqual(result['status'], status)
                self.assertFalse(result['fullSuiteVerified'])
                self.assertEqual(result['steps'][0]['result'], str(self.state / 'failed-setup.json'))

    def test_cancellation_during_promotion_keeps_the_passing_guest_report(self):
        self.assert_cancelled_promotion(stop_after_promotion=False)

    def test_stop_after_promotion_prevents_follow_up_vm_runs(self):
        self.assert_cancelled_promotion(stop_after_promotion=True)

    def assert_cancelled_promotion(self, *, stop_after_promotion):
        self.ready()
        run_id, exchange = host.new_exchange(self.state, 'setup-validation')
        path = exchange / 'artifacts/result.json'
        report = {'runId': run_id, 'vmId': 'fixture', 'status': 'passed', 'finishedAt': 'fixture',
                  'identity': {'vmId': 'fixture', 'consoleUser': 'wallet-test'}}
        host.atomic_json(path, report)
        accepted = path.read_bytes()

        def prepare(args, state, environment, operation, *, force_verification=False):
            host.handoff_setup_operation(state, state / 'candidate.vbvm', operation, run_id, exchange)
            active = host.read_json(state / 'active.json')
            active['acceptedResultSHA256'] = host.hash_regular_file(path)
            host.atomic_json(state / 'active.json', active)
            if stop_after_promotion:
                baseline = host.read_json(state / 'baseline.json')
                host.atomic_json(state / 'baseline.json', {**baseline, 'validationResult': str(path)})
                host.publish_stop(exchange, run_id, requested=True)
                return 0
            host.atomic_json(state / 'candidate.json', {**report['identity'], 'validationResult': str(path),
                'promotionPending': {'candidateFileID': [1, 2]}})
            raise KeyboardInterrupt

        with patch.object(host, 'prepare_setup', side_effect=prepare), \
                patch.object(host, 'run_tests', side_effect=AssertionError('No tests after cancellation')):
            self.assertEqual(upgrade.upgrade(host, self.args, self.state), 2)
        result = self.report()
        self.assertEqual(result['status'], 'cancelled')
        self.assertEqual([step['status'] for step in result['steps']], ['cancelled'])
        self.assertEqual(result['steps'][0]['guestStatus'], 'passed')
        self.assertEqual(result['steps'][0]['result'], str(path))
        self.assertEqual(path.read_bytes(), accepted)
        self.assertFalse((self.state / 'active.json').exists())

    def test_cancelled_run_is_not_reported_as_test_failure(self):
        self.ready()
        def run(args, state, environment, *, result_callback):
            result_callback(self.state / 'cancelled.json', {'status': 'cancelled'})
            return 1
        with patch.object(host, 'setup', return_value=0), patch.object(host, 'run_tests', side_effect=run):
            self.assertEqual(upgrade.upgrade(host, self.args, self.state), 1)
        self.assertEqual(self.report()['status'], 'cancelled')
        self.assertEqual(len(self.report()['steps']), 2)

    def test_setup_exception_retains_archived_source_and_does_not_complete_upgrade(self):
        self.ready()
        archived = {}
        failure = OSError('fixture promotion cleanup failed')
        def prepare(args, state, environment, operation, *, force_verification=False):
            path = operation['exchange'] / 'artifacts/result.json'
            result = {'runId': operation['runId'], 'status': 'passed', 'source': {'sha256': 'setup-source'},
                      'coverage': {'fullSuiteVerified': False}, 'preflight': {'versions': {'xcode': 'Xcode 27.1'}}}
            host.atomic_json(path, result)
            archived.update(path=path, result=result)
            raise failure
        with patch.object(host, 'prepare_setup', side_effect=prepare), \
                patch.object(host, 'run_tests', side_effect=AssertionError('No tests after setup exception')):
            with self.assertRaises(OSError) as raised:
                upgrade.upgrade(host, self.args, self.state)
        self.assertIs(raised.exception, failure)
        result = self.report()
        self.assertEqual(result['status'], 'blocked')
        self.assertEqual(result['steps'][0]['status'], 'blocked')
        self.assertEqual(result['steps'][0]['result'], str(archived['path']))
        self.assertEqual(result['steps'][0]['source'], archived['result']['source'])
        self.assertEqual(result['steps'][0]['guestStatus'], 'passed')
        self.assertFalse(result['fullSuiteVerified'])
        self.assertFalse((self.state / 'active.json').exists())

    def test_run_cleanup_failure_retains_archived_evidence_without_completing_upgrade(self):
        self.ready()
        failure = OSError('fixture run clone cleanup failed')
        archived = []
        def run(args, state, environment, *, result_callback):
            name = ('safari-hook', 'safari-roundtrips', 'full-suite')[len(archived)]
            path = state / f'{name}-result.json'
            result = {'status': 'passed', 'source': {'sha256': f'{name}-source'},
                      'coverage': {'fullSuiteVerified': not args.stage and not args.only_testing},
                      'preflight': {'versions': {'xcode': 'Xcode 27.1'}}}
            host.atomic_json(path, result)
            archived.append((path, result))
            result_callback(path, result)
            if name == 'full-suite':
                raise failure
            return 0
        with patch.object(host, 'setup', return_value=0), patch.object(host, 'run_tests', side_effect=run):
            with self.assertRaises(OSError) as raised:
                upgrade.upgrade(host, self.args, self.state)
        self.assertIs(raised.exception, failure)
        self.assertEqual(len(archived), 3)
        result = self.report()
        self.assertEqual(result['status'], 'blocked')
        self.assertEqual(result['reason'], str(failure))
        self.assertFalse(result['fullSuiteVerified'])
        self.assertEqual([step['status'] for step in result['steps']], ['passed', 'passed', 'passed', 'blocked'])
        step = result['steps'][-1]
        path, native_result = archived[-1]
        self.assertEqual(step['name'], 'full-suite')
        self.assertEqual(step['result'], str(path))
        self.assertEqual(step['source'], native_result['source'])
        self.assertEqual(step['coverage'], {'fullSuiteVerified': True})
        self.assertEqual(step['guestStatus'], 'passed')
        self.assertEqual(step['versions'], native_result['preflight']['versions'])

    def test_zero_exit_without_full_suite_audit_does_not_complete_upgrade(self):
        self.ready()
        def run(args, state, environment, *, result_callback):
            result_callback(self.state / 'incomplete.json', {'status': 'passed', 'coverage': {'fullSuiteVerified': False}})
            return 0
        with patch.object(host, 'setup', return_value=0), patch.object(host, 'run_tests', side_effect=run):
            with self.assertRaisesRegex(host.RunnerError, 'did not attest'):
                upgrade.upgrade(host, self.args, self.state)
        result = self.report()
        self.assertEqual(result['status'], 'blocked')
        self.assertEqual(result['steps'][-1]['status'], 'blocked')
        self.assertFalse(result['fullSuiteVerified'])


if __name__ == '__main__':
    unittest.main()
