import contextlib
import importlib.util
import io
import json
from pathlib import Path
import plistlib
import shutil
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import ANY, patch


spec = importlib.util.spec_from_file_location('setup_lifecycle_host', Path(__file__).resolve().parents[1] / 'host.py')
host = importlib.util.module_from_spec(spec)
spec.loader.exec_module(host)


class SetupFixture:
    def __init__(self, test, stop_phase=None, baseline=False):
        self.test = test
        self.stop_phase = stop_phase
        self.stack = contextlib.ExitStack()
        self.state = Path(self.stack.enter_context(tempfile.TemporaryDirectory())).resolve()
        self.original = self.state / 'original.vbvm'
        self.candidate = self.state / 'candidate.vbvm'
        self.baseline = self.state / 'baseline.vbvm'
        self.make_vm(self.original, b'original')
        self.args = host.parser().parse_args(['--vm', str(self.original), 'setup'])
        self.environment = {'minimumHostFreeBytes': 1, 'buildData': {'bytes': 1024}}
        self.tools = {'guest_bootstrap.mjs': 'fixture-tools'}
        self.launches = []
        self.doctor_outcome = {}
        self.validation_inventory = None
        self.validation_outcome = {}
        self.stop_exchange = None
        self.snapshot_count = 0
        if baseline:
            self.make_vm(self.baseline, b'old-baseline')
            host.atomic_json(self.state / 'baseline.json', {'version': 1, 'vmId': 'fixture-vm',
                'sourceVM': str(self.original), 'consoleUser': 'wallet-test', 'environment': self.environment,
                'bootstrapTools': self.tools, 'bootstrapSourceDigest': 'outdated'})
        for name, value in [('check_capacity', None), ('bootstrap_tool_hashes', self.tools),
                            ('ensure_disk_idle', None), ('environment_attested', True), ('verify_setup_sources', None)]:
            self.stack.enter_context(patch.object(host, name, return_value=value))
        for name, action in [('build_tools', self.build_tools), ('clone_vm', self.clone),
                             ('stage_provisioning', self.stage), ('snapshot_source', self.snapshot),
                             ('stage_planned_result', self.plan), ('verify_run_result', self.verify), ('run_setup_doctor', self.doctor)]:
            self.stack.enter_context(patch.object(host, name, side_effect=action))
        self.stack.enter_context(patch.object(host, 'guest_access_module', side_effect=AssertionError('No disk access or SSH in lifecycle fixtures')))
        self.stack.enter_context(patch.object(host, 'prepared_guest_hook', return_value=None))
        self.stack.enter_context(patch.object(host.subprocess, 'Popen', side_effect=self.launch))
        self.stack.enter_context(patch('sys.stdout', new=io.StringIO()))

    def __enter__(self):
        return self

    def __exit__(self, *args):
        self.stack.close()

    def make_vm(self, path, disk):
        (path / '.vbdata').mkdir(parents=True)
        for name in ('Disk.img', 'AuxiliaryStorage', 'HardwareModel', 'MachineIdentifier'):
            (path / name).write_bytes(disk)
        configuration = {'systemType': 'mac', 'hardware': {'cpuCount': 4, 'memorySize': 8 * 1024 ** 3,
            '_storageDevices': [{'isBootVolume': True,
            'backing': {'managedImage': {'_0': {'filename': 'Disk', 'format': 0}}}}],
            'networkDevices': [{'macAddress': '02:00:00:00:00:01'}]}, 'sharedFolders': []}
        (path / '.vbdata/Config.plist').write_bytes(plistlib.dumps(configuration))
        (path / '.vbdata/Metadata.plist').write_bytes(plistlib.dumps({'uuid': 'original-vm'}))

    def stop(self, phase):
        if self.stop_phase != phase:
            return
        active = host.read_json(self.state / 'active.json')
        self.stop_exchange = Path(active['exchange'])
        with patch.object(host.sys, 'platform', 'darwin'), \
                patch.object(host.os, 'uname', return_value=SimpleNamespace(machine='arm64')):
            self.test.assertEqual(host.main(['--state-dir', str(self.state), 'status']), 0)
            self.test.assertEqual(host.main(['--state-dir', str(self.state), 'stop']), 0)
        self.test.assertEqual(host.read_json(self.stop_exchange / 'stop.json')['runId'], active['runId'])

    def build_tools(self, *args):
        self.stop('tools')
        return self.state / 'tools'

    def clone(self, source, destination, *, construction_record):
        host.validate_setup_construction(destination, construction_record)
        shutil.copytree(source, destination, dirs_exist_ok=True)
        (destination / 'Disk.img').write_bytes(b'verified-candidate')
        self.stop('clone')

    def stage(self, args, state, exchange, environment, record, binaries):
        self.stop('archive')
        (exchange / 'provision').mkdir(mode=0o700, exist_ok=True)
        return {'consoleUser': 'wallet-test'}

    def snapshot(self, repository, exchange, state_directory):
        self.snapshot_count += 1
        host.atomic_json(exchange / 'snapshot-manifest.json', {'version': 1, 'files': []})
        self.stop('snapshot' if self.snapshot_count == 1 else 'validation-snapshot')
        return {'sha256': host.hash_regular_file(exchange / 'snapshot-manifest.json'), 'commit': 'fixture'}

    def plan(self, exchange, job):
        plan = {'version': 1, 'runId': job['runId'], 'vmId': job['vmId'], 'source': job['source'],
                'jobSHA256': host.hash_regular_file(exchange / 'job.json'), 'origin': 'host-plan',
                'status': 'planned', 'stages': [{'id': 'test.fixture', 'status': 'pending'}]}
        host.atomic_json(exchange / 'artifacts/planned-result.json', plan)
        self.stop('validation-plan')
        return plan

    def verify(self, exchange, job):
        plan = exchange / 'artifacts/planned-result.json'
        return {'stages': host.read_json(plan)['stages'],
                'artifacts': {'files': {plan.name: plan.stat().st_size}, 'directories': {}}}

    def launch(self, command, **kwargs):
        exchange = Path(command[command.index('--status') + 1]).parent
        job = host.read_json(exchange / 'job.json')
        self.launches.append(job['kind'])
        if job['kind'] == 'run':
            self.test.assertEqual(job['payload'], {
                'stages': ['test'], 'configuration': 'Debug', 'signing': 'local', 'runtimePlatforms': ['macos'],
                'onlyTesting': ['WindowAuthenticationSessionTests', 'PasswordStorageTests', 'SecretHandlingTests'],
                'expectedMacOS': {'version': '27.0.1', 'buildVersion': '26A434'}})
        if job['kind'] == 'doctor':
            self.doctor_control = (exchange, job['runId'])
        elif self.stop_phase == 'late-prior-stop':
            self.stop_exchange = exchange
            host.publish_stop(self.doctor_control[0], self.doctor_control[1], requested=True)
        report = {'version': 1, 'runId': job['runId'], 'vmId': job['vmId'], 'status': 'passed', 'finishedAt': 'fixture',
                  'identity': {'vmId': job['vmId'], 'consoleUser': 'wallet-test'}, 'source': job['source'],
                  'preflight': {'bootstrap': {'available': True, 'hashes': self.tools},
                    'macos': {'expected': job['payload'].get('expectedMacOS'), 'actual': {'version': '27.0.1', 'buildVersion': '26A434'}, 'available': True},
                    'checks': {**{name: True for name in ('bootstrap', 'node', 'python', 'jq', 'xcode', 'macos', 'ios', 'visionos')},
                               'signing': False, 'proofKey': False}}}
        if job['kind'] == 'doctor':
            report.update(self.doctor_outcome)
        else:
            report.update(self.validation_outcome)
            if self.validation_inventory is not None:
                report['preflight']['simulatorRuntimeDiagnostics'] = self.validation_inventory
            if 'runtimes' in self.environment and 'preflight' not in self.validation_outcome:
                report['preflight']['pinnedEnvironment'] = {'runtimes': {
                    pin['platform'].lower(): {'available': True, 'expected': {k: pin[k] for k in ('version', 'buildVersion')}}
                    for pin in self.environment['runtimes']}}
        host.atomic_json(exchange / 'artifacts/result.json', report)
        fixture = self
        class Child:
            returncode = None
            def poll(self):
                return self.returncode
            def wait(self, timeout=None):
                if job['kind'] == 'doctor':
                    fixture.stop('doctor-shutdown')
                    if fixture.stop_phase == 'doctor-signal':
                        fixture.stop_exchange = exchange
                        handler = host.signal.getsignal(host.signal.SIGTERM)
                        handler(host.signal.SIGTERM, None)
                self.returncode = 0
                return 0
        return Child()

    def doctor(self, args, state, candidate, environment, operation, record, configuration,
               binaries, bootstrap_tools, source, password, source_digest):
        record.setdefault('guestAccessID', '11111111-2222-4333-8444-555555555555')
        run_id, exchange = operation['runId'], operation['exchange']
        host.atomic_json(exchange / 'job.json', {'version': 1, 'runId': run_id, 'vmId': record['vmId'],
            'kind': 'doctor', 'profile': 'all', 'payload': {'stages': [], 'onlyTesting': [],
                **({'expectedMacOS': record['macos']} if record.get('macos') else {})}, 'source': source,
            'bootstrapTools': bootstrap_tools})
        operation['monitorCalled'] = True
        return host.monitor_vm(args, state, candidate, exchange, run_id, binaries, environment,
            args.timeout or 120, password, keep_operation=True, previous_stops=operation['previousStops']), exchange

    def run(self):
        return host.setup(self.args, self.state, self.environment)


class SetupPreparationTests(unittest.TestCase):
    def test_runtime_upgrade_requires_absence_on_the_validation_boot_before_promotion(self):
        old = {'platform': 'iOS', 'version': '27.0', 'buildVersion': '24A434'}
        new = {'platform': 'iOS', 'version': '27.2', 'buildVersion': '24B8117'}
        def inventory(pin):
            return ({'platformIdentifier': 'com.apple.platform.iphonesimulator', 'version': pin['version'], 'build': pin['buildVersion']},
                    {'identifier': 'com.apple.CoreSimulator.SimRuntime.iOS-' + pin['version'].replace('.', '-'),
                     'version': pin['version'], 'buildversion': pin['buildVersion']})
        old_image, old_profile = inventory(old)
        new_image, new_profile = inventory(new)
        for label, bad in [
            ('image returned', {'images': {'old': old_image, 'new': new_image}, 'runtimes': {'runtimes': [new_profile]}}),
            ('profile returned', {'images': {'new': new_image}, 'runtimes': {'runtimes': [new_profile, old_profile]}}),
            ('missing inventory', None),
            ('empty inventory', {'images': {}, 'runtimes': {'runtimes': []}}),
        ]:
            with self.subTest(label=label), SetupFixture(self, baseline=True) as fixture:
                baseline = host.read_json(fixture.state / 'baseline.json')
                baseline['environment']['runtimes'] = [old]
                host.atomic_json(fixture.state / 'baseline.json', baseline)
                fixture.environment['runtimes'] = [new]
                fixture.validation_inventory = bad
                self.assertEqual(fixture.run(), 2)
                candidate = host.read_json(fixture.state / 'candidate.json')
                self.assertNotIn('baseVerifiedAt', candidate)
                self.assertNotIn('promotionPending', candidate)
                self.assertEqual(host.read_json(fixture.state / 'baseline.json'), baseline)
                self.assertEqual((fixture.baseline / 'Disk.img').read_bytes(), b'old-baseline')
                blocked = next((fixture.state / 'results').glob('setup-validation-*/artifacts/result.json'))
                self.assertEqual(host.read_json(blocked)['reason'], 'simulator_runtime_retirement_unverified')
                unrelated = {**old_image, 'build': '24A435'}
                fixture.validation_inventory = {'images': {'new': new_image, 'unrelated': unrelated},
                                                'runtimes': {'runtimes': [new_profile, {**old_profile, 'buildversion': '24A435'}]}}
                self.assertEqual(fixture.run(), 0)
                configs = list((fixture.state / 'setup').glob('*/provision/config.json'))
                self.assertEqual(len(configs), 2)
                for config in configs:
                    self.assertEqual(host.read_json(config)['supersededRuntimes'], [old])
                self.assertEqual((fixture.baseline / 'Disk.img').read_bytes(), b'verified-candidate')

    def test_failed_setup_reprovisions_only_for_runtime_evidence(self):
        old = {'platform': 'iOS', 'version': '27.0', 'buildVersion': '24A434'}
        new = {'platform': 'iOS', 'version': '27.2', 'buildVersion': '24B8117'}
        def inventory(pin):
            return {'images': {'ios': {'platformIdentifier': 'com.apple.platform.iphonesimulator',
                                       'version': pin['version'], 'build': pin['buildVersion']}},
                    'runtimes': {'runtimes': [{'identifier': 'com.apple.CoreSimulator.SimRuntime.iOS-' + pin['version'].replace('.', '-'),
                                              'version': pin['version'], 'buildversion': pin['buildVersion']}]}}
        run_doctor = host.run_setup_doctor
        for boot, baseline_pin, label, status, registered, available, should_install in [
            ('doctor', old, 'target disappeared before validation', 'blocked', old, False, True),
            ('doctor', new, 'unchanged pin disappeared before validation', 'blocked', old, False, True),
            ('validation', old, 'target disappeared', 'blocked', old, False, True),
            ('validation', old, 'stale inventory after native failure', 'failed', old, True, True),
            ('validation', old, 'profile unavailable', 'passed', new, False, True),
            ('validation', old, 'unrelated smoke failure', 'failed', new, True, False),
            ('validation', old, 'launch failure before preflight', 'failed', None, None, False),
        ]:
            with self.subTest(label=label), SetupFixture(self, baseline=True) as fixture:
                baseline = host.read_json(fixture.state / 'baseline.json')
                baseline['environment']['runtimes'] = [baseline_pin]
                host.atomic_json(fixture.state / 'baseline.json', baseline)
                fixture.environment['runtimes'] = [new]
                outcome = {'status': status, 'reason': label, 'preflight': {}}
                if available is not None:
                    outcome['preflight'] = {'checks': {'ios': available}, 'pinnedEnvironment': {'runtimes': {
                        'ios': {'available': available, 'expected': {key: new[key] for key in ('version', 'buildVersion')}}}},
                        'simulatorRuntimeDiagnostics': inventory(registered)}
                if boot == 'doctor':
                    fixture.validation_outcome = {'status': 'failed', 'reason': 'launch failure', 'preflight': {}}
                    self.assertEqual(fixture.run(), 2)
                    self.assertIn('baseVerifiedAt', host.read_json(fixture.state / 'candidate.json'))
                    fixture.doctor_outcome = outcome
                else:
                    fixture.validation_outcome = outcome
                host.environment_attested.side_effect = [True, False] if status == 'passed' else [True]
                self.assertEqual(fixture.run(), 2)
                path = (fixture.doctor_control[0] / 'artifacts/result.json' if boot == 'doctor' else
                        next((fixture.state / 'results').glob('setup-validation-*/artifacts/result.json')))
                report = host.read_json(path)
                self.assertEqual(report['status'], 'blocked' if status == 'passed' else status)
                self.assertEqual(report['reason'], 'guest_environment_changed_during_validation' if status == 'passed' else label)
                candidate = host.read_json(fixture.state / 'candidate.json')
                self.assertEqual('baseVerifiedAt' in candidate, not should_install)
                self.assertNotIn('pendingProvisioning', candidate)
                self.assertEqual(host.read_json(fixture.state / 'baseline.json'), baseline)

                host.environment_attested.side_effect = None
                fixture.doctor_outcome = {}
                fixture.validation_outcome = {}
                fixture.validation_inventory = inventory(new)
                monitor = host.monitor_vm
                installs = []
                def monitor_retry(*args, setup_hook=None, **options):
                    if setup_hook:
                        installs.append(setup_hook.install)
                        host.atomic_json(args[3] / 'job.json', setup_hook.job)
                    return monitor(*args, **options)
                access = SimpleNamespace(prepare_guest_access=lambda *args, **kwargs: {'knownHosts': True}, GuestAccessError=ValueError)
                with patch.object(host, 'run_setup_doctor', run_doctor), patch.object(host, 'monitor_vm', side_effect=monitor_retry), \
                        patch.object(host, 'guest_access_module', return_value=access), \
                        patch.object(host, 'guest_setup_password', return_value=(fixture.state, None)):
                    self.assertEqual(fixture.run(), 0)
                self.assertEqual(installs, [should_install])

    def test_runner_source_edit_during_tool_preparation_blocks_before_candidate_creation(self):
        with SetupFixture(self) as fixture:
            sources = fixture.state / 'setup-sources'
            sources.mkdir()
            for source in host.TOOLS.iterdir():
                if source.is_file():
                    shutil.copyfile(source, sources / source.name)
            def build(*args):
                (sources / 'VMGuestAgent.swift').write_text('changed during tool preparation')
                return fixture.state / 'tools'
            with patch.object(host, 'TOOLS', sources), patch.object(host, 'build_tools', side_effect=build):
                with self.assertRaisesRegex(host.RunnerError, 'sources changed during setup'):
                    fixture.run()
            self.assertFalse(fixture.candidate.exists())
            self.assertEqual(fixture.launches, [])
            self.assertFalse((fixture.state / 'active.json').exists())

    def test_installer_edits_during_doctor_or_validation_cannot_stamp_a_new_source_identity(self):
        for phase in ('doctor', 'run'):
            with self.subTest(phase=phase), SetupFixture(self) as fixture:
                sources = fixture.state / 'setup-sources'
                sources.mkdir()
                for source in host.TOOLS.iterdir():
                    if source.is_file():
                        shutil.copyfile(source, sources / source.name)
                installer = sources / 'provision_guest.sh'
                launch = fixture.launch
                def edit_after_report(command, **options):
                    child = launch(command, **options)
                    exchange = Path(command[command.index('--status') + 1]).parent
                    if host.read_json(exchange / 'job.json')['kind'] == phase:
                        installer.write_bytes(installer.read_bytes() + b'\nfixture installer edit\n')
                    return child
                with patch.object(host, 'TOOLS', sources), patch.object(host.subprocess, 'Popen', side_effect=edit_after_report):
                    captured = host.bootstrap_source_digest()
                    with self.assertRaisesRegex(host.RunnerError, 'sources changed during setup'):
                        fixture.run()
                    current = host.bootstrap_source_digest()
                record = host.read_json(fixture.state / 'candidate.json')
                self.assertNotEqual(current, captured)
                self.assertNotEqual(record.get('bootstrapSourceDigest'), current)
                if phase == 'doctor':
                    self.assertNotIn('baseVerifiedAt', record)
                else:
                    self.assertEqual(record['bootstrapSourceDigest'], captured)
                self.assertNotIn('promotionPending', record)
                self.assertFalse((fixture.state / 'baseline.json').exists())
                self.assertFalse((fixture.state / 'active.json').exists())

    def test_unchanged_setup_records_its_verified_identity_and_reuses_the_baseline(self):
        with SetupFixture(self) as fixture:
            captured = host.bootstrap_source_digest()
            observed = []
            def report(path, result):
                observed.append((path, result))
            self.assertEqual(host.setup(fixture.args, fixture.state, fixture.environment, result_callback=report), 0)
            baseline = host.read_json(fixture.state / 'baseline.json')
            self.assertEqual(baseline['bootstrapSourceDigest'], captured)
            self.assertEqual(baseline['verificationSigningMode'], 'local')
            self.assertEqual(fixture.launches, ['doctor', 'run'])
            fixture.launches.clear()
            self.assertEqual(host.setup(fixture.args, fixture.state, fixture.environment, result_callback=report), 0)
            self.assertEqual(fixture.launches, [])
            validation_path = Path(baseline['validationResult'])
            self.assertEqual(observed, [(validation_path, host.read_json(validation_path))] * 2)

    def test_setup_cannot_reuse_a_verified_baseline_without_guest_access_id(self):
        with SetupFixture(self) as fixture:
            self.assertEqual(fixture.run(), 0)
            path = fixture.state / 'baseline.json'
            record = host.read_json(path)
            del record['guestAccessID']
            host.atomic_json(path, record)
            fixture.launches.clear()
            with self.assertRaisesRegex(host.RunnerError, 'guest account'):
                fixture.run()
            self.assertEqual(fixture.launches, [])
            self.assertFalse(fixture.candidate.exists())
            self.assertEqual(host.read_json(path), record)

    def test_setup_rejects_a_promotion_marker_in_the_baseline_before_cloning(self):
        with SetupFixture(self, baseline=True) as fixture:
            path = fixture.state / 'baseline.json'
            record = host.read_json(path)
            for marker in (None, {}, {'backup': 'previous.vbvm'}):
                with self.subTest(marker=marker), patch.object(host, 'clone_vm') as clone:
                    saved = {**record, 'promotionPending': marker}
                    host.atomic_json(path, saved)
                    with self.assertRaisesRegex(host.RunnerError, 'promotionPending in baseline.json.*--state-dir'):
                        fixture.run()
                    clone.assert_not_called()
                    self.assertEqual(host.read_json(path), saved)
                    self.assertFalse((fixture.state / 'candidate.json').exists())

    @staticmethod
    def invalid_clone_sources():
        def invalid_network(vm):
            path = vm / '.vbdata/Config.plist'
            config = plistlib.loads(path.read_bytes())
            config['hardware']['networkDevices'] = []
            path.write_bytes(plistlib.dumps(config))

        metadata = '.vbdata/Metadata.plist'
        return [
            ('missing boot disk', lambda vm: (vm / 'Disk.img').unlink(), FileNotFoundError, 'Disk.img'),
            ('missing metadata', lambda vm: (vm / metadata).unlink(), FileNotFoundError, 'Metadata.plist'),
            ('malformed metadata', lambda vm: (vm / metadata).write_bytes(b'invalid'),
             host.RunnerError, 'Cannot decode property list'),
            ('non-dictionary metadata', lambda vm: (vm / metadata).write_bytes(plistlib.dumps([])),
             host.RunnerError, 'Expected a property list dictionary'),
            ('invalid network', invalid_network, host.RunnerError, 'network device'),
            ('unregistered disk', lambda vm: (vm / 'BuildData.img').touch(), host.RunnerError, 'Unregistered'),
            ('wrong disk size', lambda vm: host.configure_build_storage(vm, 512), host.RunnerError, 'build disk size'),
        ]

    def test_invalid_clone_source_does_not_bind_setup_to_a_damaged_baseline(self):
        for label, damage, error, message in self.invalid_clone_sources():
            with self.subTest(source=label), SetupFixture(self, baseline=True) as fixture:
                backup = fixture.state / 'backup.vbvm'
                shutil.copytree(fixture.baseline, backup)
                damage(fixture.baseline)
                with self.assertRaisesRegex(error, message):
                    fixture.run()
                host.clone_vm.assert_not_called()
                self.assertFalse((fixture.state / 'candidate.json').exists())
                self.assertFalse(fixture.candidate.exists())
                fixture.baseline.rename(fixture.state / 'damaged.vbvm')
                backup.rename(fixture.baseline)
                self.assertEqual(fixture.run(), 0)
                host.clone_vm.assert_called_once_with(fixture.baseline, fixture.candidate, construction_record=ANY)

    def test_invalid_clone_source_preserves_an_interrupted_copy_until_repaired(self):
        def interrupt_copy(source, destination, *, construction_record):
            host.validate_setup_construction(destination, construction_record)
            (destination / 'Disk.img').write_bytes(b'partial')
            raise host.RunnerError('interrupted copy')

        for label, damage, error, message in self.invalid_clone_sources():
            with self.subTest(source=label), SetupFixture(self, baseline=True) as fixture:
                with patch.object(host, 'clone_vm', side_effect=interrupt_copy):
                    with self.assertRaisesRegex(host.RunnerError, 'interrupted copy'):
                        fixture.run()
                record = fixture.state / 'candidate.json'
                pending = record.read_bytes()
                backup = fixture.state / 'backup.vbvm'
                shutil.copytree(fixture.baseline, backup)
                damage(fixture.baseline)
                with self.assertRaisesRegex(error, message):
                    fixture.run()
                host.clone_vm.assert_not_called()
                self.assertEqual(record.read_bytes(), pending)
                self.assertEqual((fixture.candidate / 'Disk.img').read_bytes(), b'partial')
                (fixture.baseline / 'BuildData.img').unlink(missing_ok=True)
                shutil.copytree(backup, fixture.baseline, dirs_exist_ok=True)
                self.assertEqual(fixture.run(), 0)
                host.clone_vm.assert_called_once_with(fixture.baseline, fixture.candidate, construction_record=ANY)

    def test_unchanged_setup_checks_the_prepared_disk_and_network_before_reuse(self):
        with SetupFixture(self) as fixture:
            self.assertEqual(fixture.run(), 0)
            fixture.launches.clear()
            path = fixture.baseline / '.vbdata/Config.plist'
            original = path.read_bytes()
            disk = fixture.baseline / 'BuildData.img'
            contents = disk.read_bytes()
            disk.unlink()
            without_disk = plistlib.loads(original)
            without_disk['hardware']['_storageDevices'].pop()
            path.write_bytes(plistlib.dumps(without_disk))
            with self.assertRaisesRegex(host.RunnerError, 'BuildData.img'):
                fixture.run()
            self.assertFalse(disk.exists())
            disk.write_bytes(contents)
            without_address = plistlib.loads(original)
            del without_address['hardware']['networkDevices'][0]['macAddress']
            path.write_bytes(plistlib.dumps(without_address))
            with self.assertRaisesRegex(host.RunnerError, 'MAC address'):
                fixture.run()
            self.assertFalse(fixture.candidate.exists())
            path.write_bytes(original)
            self.assertEqual(fixture.run(), 0)
            self.assertEqual(fixture.launches, [])

    def test_forced_setup_reverifies_an_unchanged_baseline_and_pins_every_job_to_its_os(self):
        with SetupFixture(self) as fixture:
            self.assertEqual(fixture.run(), 0)
            original = host.read_json(fixture.state / 'baseline.json')
            self.assertEqual(original['macos'], {'version': '27.0.1', 'buildVersion': '26A434'})
            fixture.launches.clear()
            self.assertEqual(host.setup(fixture.args, fixture.state, fixture.environment, force_verification=True), 0)
            self.assertEqual(fixture.launches, ['doctor', 'run'])
            baseline = host.read_json(fixture.state / 'baseline.json')
            self.assertNotEqual(baseline['validationResult'], original['validationResult'])
            self.assertEqual(baseline['macos'], original['macos'])

    def test_setup_refuses_os_drift_before_smoke_tests_and_preserves_the_baseline(self):
        with SetupFixture(self) as fixture:
            self.assertEqual(fixture.run(), 0)
            baseline = (fixture.state / 'baseline.json').read_bytes()
            fixture.launches.clear()
            def drift(command, **options):
                child = fixture.launch(command, **options)
                exchange = Path(command[command.index('--status') + 1]).parent
                path = exchange / 'artifacts/result.json'
                report = host.read_json(path)
                report['preflight']['macos']['actual'] = {'version': '27.2', 'buildVersion': '26B123'}
                host.atomic_json(path, report)
                return child
            with patch.object(host.subprocess, 'Popen', side_effect=drift):
                self.assertEqual(host.setup(fixture.args, fixture.state, fixture.environment, force_verification=True), 2)
            self.assertEqual(fixture.launches, ['doctor'])
            self.assertEqual((fixture.state / 'baseline.json').read_bytes(), baseline)

    def test_forced_setup_preserves_the_verified_macos_upgrade_lineage(self):
        with SetupFixture(self) as fixture:
            self.assertEqual(fixture.run(), 0)
            path = fixture.state / 'baseline.json'
            record = host.read_json(path)
            record['macosUpgradeID'] = 'macos-upgrade-20261103T120000Z-0123abcd'
            host.atomic_json(path, record)
            source_info = (fixture.state / 'baseline.vbvm').stat()
            source_hash = host.hash_regular_file(path)
            self.assertEqual(host.setup(fixture.args, fixture.state, fixture.environment, force_verification=True), 0)
            self.assertEqual(host.read_json(path)['macosUpgradeID'], record['macosUpgradeID'])
            record = host.read_json(path)
            candidate_info = (fixture.state / 'baseline.vbvm').stat()
            self.assertEqual(record['macosUpgradePromotion'], {'sourceFileID': [source_info.st_dev, source_info.st_ino],
                'candidateFileID': [candidate_info.st_dev, candidate_info.st_ino], 'sourceRecordSHA256': source_hash})
            record['macosUpgradeID'] = '../another-upgrade'
            host.atomic_json(path, record)
            with self.assertRaisesRegex(host.RunnerError, 'upgrade identity is invalid'):
                host.setup(fixture.args, fixture.state, fixture.environment, force_verification=True)

    def test_result_callback_failure_still_clears_owned_operation(self):
        with SetupFixture(self) as fixture:
            def report(path, result):
                raise ValueError('fixture callback failed')
            with self.assertRaisesRegex(ValueError, 'callback failed'):
                host.setup(fixture.args, fixture.state, fixture.environment, result_callback=report)
            self.assertEqual(fixture.launches, ['doctor', 'run'])
            self.assertTrue((fixture.state / 'baseline.json').exists())
            self.assertFalse((fixture.state / 'active.json').exists())

    def test_failed_local_smoke_tests_do_not_promote_a_baseline(self):
        with SetupFixture(self) as fixture:
            launch = fixture.launch
            def fail_smoke(command, **options):
                child = launch(command, **options)
                exchange = Path(command[command.index('--status') + 1]).parent
                if host.read_json(exchange / 'job.json')['kind'] == 'run':
                    report = host.read_json(exchange / 'artifacts/result.json')
                    report.update(status='failed', stages=[{'id': 'test.macos.debug', 'status': 'failed'}])
                    host.atomic_json(exchange / 'artifacts/result.json', report)
                return child
            with patch.object(host.subprocess, 'Popen', side_effect=fail_smoke):
                self.assertEqual(fixture.run(), 2)
            self.assertEqual(fixture.launches, ['doctor', 'run'])
            self.assertFalse((fixture.state / 'baseline.json').exists())
            candidate = host.read_json(fixture.state / 'candidate.json')
            self.assertIn('baseVerifiedAt', candidate)
            self.assertNotIn('verifiedAt', candidate)
            self.assertNotIn('verificationSigningMode', candidate)
            self.assertNotIn('promotionPending', candidate)

    def test_forced_retry_refreshes_the_retained_candidate_after_native_runtime_failure(self):
        with SetupFixture(self) as fixture:
            launch = fixture.launch
            def fail_runtime(command, **options):
                child = launch(command, **options)
                exchange = Path(command[command.index('--status') + 1]).parent
                if host.read_json(exchange / 'job.json')['kind'] == 'run':
                    report = host.read_json(exchange / 'artifacts/result.json')
                    report.update(status='failed', stages=[{'id': 'build-tests.ios.debug', 'status': 'failed', 'exitCode': 70}])
                    host.atomic_json(exchange / 'artifacts/result.json', report)
                return child
            with patch.object(host.subprocess, 'Popen', side_effect=fail_runtime):
                self.assertEqual(fixture.run(), 2)
            candidate_info = fixture.candidate.stat()
            candidate = host.read_json(fixture.state / 'candidate.json')
            self.assertIn('baseVerifiedAt', candidate)
            fixture.launches.clear()
            observed = []
            def refresh(args, state, vm, environment, operation, record, *rest):
                self.assertTrue(operation['forceVerification'])
                self.assertEqual(record['baseVerifiedAt'], candidate['baseVerifiedAt'])
                self.assertEqual((vm.stat().st_dev, vm.stat().st_ino), (candidate_info.st_dev, candidate_info.st_ino))
                observed.append(record['vmId'])
                return fixture.doctor(args, state, vm, environment, operation, record, *rest)
            with patch.object(host, 'run_setup_doctor', side_effect=refresh), \
                    patch.object(host, 'clone_vm', side_effect=AssertionError('Retained candidate was recloned')):
                self.assertEqual(host.setup(fixture.args, fixture.state, fixture.environment, force_verification=True), 0)
            self.assertEqual(observed, [candidate['vmId']])
            self.assertEqual(fixture.launches, ['doctor', 'run'])

    def test_baseline_without_local_verification_requires_smoke_tests(self):
        for missing in ('verifiedAt', 'verificationSigningMode'):
            with self.subTest(missing=missing), SetupFixture(self) as fixture:
                self.assertEqual(fixture.run(), 0)
                baseline_path = fixture.state / 'baseline.json'
                baseline = host.read_json(baseline_path)
                baseline.pop(missing)
                host.atomic_json(baseline_path, baseline)
                fixture.launches.clear()
                self.assertEqual(fixture.run(), 0)
                self.assertEqual(fixture.launches, ['doctor', 'run'])
                verified = host.read_json(baseline_path)
                self.assertEqual(verified['verificationSigningMode'], 'local')
                self.assertTrue(verified['verifiedAt'])

    def test_stop_during_preparation_cancels_before_the_next_vm_launch(self):
        phases = ('tools', 'clone', 'archive', 'snapshot', 'doctor-shutdown', 'doctor-signal', 'validation-snapshot', 'validation-plan')
        for phase in phases:
            with self.subTest(phase=phase), SetupFixture(self, phase) as fixture:
                self.assertEqual(fixture.run(), 2)
                expected = ['doctor'] if phase.startswith(('validation', 'doctor')) else []
                self.assertEqual(fixture.launches, expected)
                report = host.read_json(fixture.stop_exchange / 'artifacts/result.json')
                self.assertEqual(report['status'], 'cancelled')
                if phase.startswith('validation'):
                    self.assertEqual(report['stages'], [{'id': 'test.fixture', 'status': 'cancelled',
                        'reason': 'cancelled', 'finishedAt': report['finishedAt']}])
                self.assertFalse((fixture.state / 'active.json').exists())
                self.assertFalse((fixture.state / 'baseline.json').exists())
                self.assertEqual((fixture.original / 'Disk.img').read_bytes(), b'original')

    def test_late_stop_from_the_previous_phase_is_not_lost_during_handoff(self):
        with SetupFixture(self) as fixture:
            original = host.register_operation
            def register(state, vm, exchange, run_id, phase, previous=None):
                original(state, vm, exchange, run_id, phase, previous=previous)
                if previous:
                    host.publish_stop(previous[1], previous[0], requested=True)
            with patch.object(host, 'register_operation', side_effect=register):
                self.assertEqual(fixture.run(), 2)
            self.assertEqual(fixture.launches, ['doctor'])
            results = list((fixture.state / 'results').glob('setup-validation-*/artifacts/result.json'))
            self.assertEqual(len(results), 1)
            self.assertEqual(host.read_json(results[0])['status'], 'cancelled')
            self.assertFalse((fixture.state / 'active.json').exists())

    def test_successful_doctor_shutdown_does_not_cancel_validation(self):
        with SetupFixture(self) as fixture:
            self.assertEqual(fixture.run(), 0)
            self.assertEqual(fixture.launches, ['doctor', 'run'])
            self.assertTrue((fixture.state / 'baseline.json').exists())
            self.assertFalse((fixture.state / 'active.json').exists())
            self.assertEqual(list(fixture.state.glob('setup/*/stop.json')), [])

    def test_validation_monitor_honors_a_late_stop_from_the_previous_phase(self):
        with SetupFixture(self, 'late-prior-stop') as fixture:
            self.assertEqual(fixture.run(), 2)
            self.assertEqual(fixture.launches, ['doctor', 'run'])
            report = host.read_json(fixture.stop_exchange / 'artifacts/result.json')
            self.assertEqual(report['status'], 'cancelled')
            self.assertEqual(report['guestResultAfterStop'], 'guest-result-after-stop.json')
            self.assertFalse((fixture.state / 'baseline.json').exists())

    def test_signal_during_handoff_keeps_cancellation_with_the_new_operation(self):
        with SetupFixture(self) as fixture:
            original = host.register_operation
            def register(state, vm, exchange, run_id, phase, previous=None):
                original(state, vm, exchange, run_id, phase, previous=previous)
                if previous:
                    raise KeyboardInterrupt
            with patch.object(host, 'register_operation', side_effect=register):
                self.assertEqual(fixture.run(), 2)
            self.assertEqual(fixture.launches, ['doctor'])
            results = list((fixture.state / 'results').glob('setup-validation-*/artifacts/result.json'))
            self.assertEqual(len(results), 1)
            self.assertEqual(host.read_json(results[0])['status'], 'cancelled')
            self.assertFalse((fixture.state / 'active.json').exists())

    def test_stage_only_finishes_without_leaving_an_active_operation(self):
        with SetupFixture(self) as fixture:
            fixture.args.stage_only = True
            self.assertEqual(fixture.run(), 2)
            self.assertEqual(fixture.launches, [])
            self.assertFalse((fixture.state / 'active.json').exists())
            self.assertTrue(fixture.candidate.exists())


class BaselinePromotionTests(unittest.TestCase):
    def test_stop_during_promotion_preserves_the_new_baseline_and_guest_report(self):
        with SetupFixture(self, stop_phase='promotion', baseline=True) as fixture:
            def stop_during_cleanup(*args):
                fixture.stop('promotion')

            with patch.object(host, 'clear_applied_provisioning_packages', side_effect=stop_during_cleanup):
                self.assertEqual(fixture.run(), 2)
            archived = fixture.stop_exchange / 'artifacts/result.json'
            self.assertEqual(host.read_json(fixture.state / 'baseline.json')['validationResult'], str(archived))
            self.assertEqual(host.read_json(archived)['status'], 'passed')
            self.assertFalse((fixture.state / 'active.json').exists())
            self.assertEqual(fixture.run(), 0)
            self.assertEqual(fixture.launches, ['doctor', 'run'])

    def test_interrupted_setup_preserves_accepted_validation_through_promotion(self):
        for crash in (False, True):
            for promoted in (False, True):
                with self.subTest(crash=crash, promoted=promoted), SetupFixture(self, baseline=True) as fixture:
                    promote = host.finish_baseline_promotion
                    archived = accepted = None
                    def interrupt(state, record):
                        nonlocal archived, accepted
                        archived = Path(record['validationResult'])
                        accepted = archived.read_bytes()
                        if promoted:
                            promote(state, record)
                        if crash:
                            raise OSError('fixture abrupt exit')
                        raise KeyboardInterrupt

                    with patch.object(host, 'finish_baseline_promotion', side_effect=interrupt):
                        if crash:
                            run_id, exchange = host.new_exchange(fixture.state, 'setup')
                            operation = {'runId': run_id, 'exchange': exchange, 'previousStops': [], 'monitorCalled': False}
                            host.register_operation(fixture.state, fixture.candidate, exchange, run_id, 'preparing')
                            with self.assertRaisesRegex(OSError, 'abrupt exit'):
                                host.prepare_setup(fixture.args, fixture.state, fixture.environment, operation)
                            host.reconcile_interrupted_operation(fixture.state)
                        else:
                            self.assertEqual(fixture.run(), 2)
                    self.assertFalse((fixture.state / 'active.json').exists())
                    self.assertEqual(archived.read_bytes(), accepted)
                    self.assertEqual(host.read_json(archived)['status'], 'passed')
                    self.assertEqual(fixture.run(), 0)
                    self.assertEqual(fixture.launches, ['doctor', 'run'])
                    self.assertEqual(host.read_json(fixture.state / 'baseline.json')['validationResult'], str(archived))

    def test_pending_promotion_rejects_invalid_setup_validation(self):
        with SetupFixture(self, baseline=True) as fixture:
            with patch.object(host, 'finish_baseline_promotion', side_effect=KeyboardInterrupt):
                self.assertEqual(fixture.run(), 2)
            pending = host.read_json(fixture.state / 'candidate.json')
            archived = Path(pending['validationResult'])
            report = host.read_json(archived)
            invalid = [
                {**report, 'status': 'cancelled'}, {**report, 'status': 'failed'},
                {**report, 'hostTermination': {'reason': 'cancelled'}}, {**report, 'runId': 'unrelated'},
                {key: value for key, value in report.items() if key != 'vmId'},
                {**report, 'vmId': 'other-vm'},
                {**report, 'identity': {'vmId': 'other-vm', 'consoleUser': 'wallet-test'}},
            ]
            for edited in invalid:
                with self.subTest(report=edited):
                    host.atomic_json(archived, edited)
                    with self.assertRaisesRegex(host.RunnerError, 'passing setup validation'):
                        fixture.run()
                    self.assertEqual((fixture.baseline / 'Disk.img').read_bytes(), b'old-baseline')
                    self.assertEqual(host.read_json(fixture.state / 'candidate.json'), pending)
            host.atomic_json(archived, report)
            self.assertEqual(fixture.run(), 0)
            self.assertEqual(fixture.launches, ['doctor', 'run'])

    def test_failed_promotion_still_reports_archived_validation(self):
        with SetupFixture(self, baseline=True) as fixture:
            observed = []
            def report(path, result):
                observed.append((path, result))
            failure = OSError('fixture promotion cleanup failed')
            with patch.object(host, 'clear_applied_provisioning_packages', side_effect=failure):
                with self.assertRaises(OSError) as raised:
                    host.setup(fixture.args, fixture.state, fixture.environment, result_callback=report)
            self.assertIs(raised.exception, failure)
            pending = host.read_json(fixture.state / 'candidate.json')
            validation_path = Path(pending['validationResult'])
            self.assertEqual(observed, [(validation_path, host.read_json(validation_path))])
            self.assertEqual(observed[0][1]['status'], 'passed')
            self.assertEqual(observed[0][1]['source'], host.read_json(validation_path.parent.parent / 'job.json')['source'])
            self.assertFalse((fixture.state / 'active.json').exists())

    def test_reporting_failures_preserve_original_setup_exception(self):
        for reporting_failure in ('callback', 'unreadable'):
            with self.subTest(reporting_failure=reporting_failure), SetupFixture(self, baseline=True) as fixture:
                failure = OSError('fixture promotion cleanup failed')
                promotion_failed = False
                read = host.read_json
                def fail_promotion(*args):
                    nonlocal promotion_failed
                    promotion_failed = True
                    raise failure
                def read_report(path):
                    if promotion_failed and reporting_failure == 'unreadable' and Path(path).name == 'result.json':
                        raise OSError('fixture report unreadable')
                    return read(path)
                def report(path, result):
                    raise ValueError('fixture callback failed')
                with patch.object(host, 'clear_applied_provisioning_packages', side_effect=fail_promotion), \
                        patch.object(host, 'read_json', side_effect=read_report):
                    with self.assertRaises(OSError) as raised:
                        host.setup(fixture.args, fixture.state, fixture.environment, result_callback=report)
                self.assertIs(raised.exception, failure)
                self.assertEqual((fixture.state / 'active.json').exists(), reporting_failure == 'unreadable')

    def test_upgrade_inherits_only_verified_safari_metadata_and_backs_up_the_old_record(self):
        with SetupFixture(self, baseline=True) as fixture:
            baseline_path = fixture.state / 'baseline.json'
            baseline = host.read_json(baseline_path)
            preparation = {'safariPreparation': {'preparationRunID': 'prepared-fixture', 'receiptSHA256': 'a' * 64},
                           'safariPreparationResult': str(fixture.state / 'results/prepared-fixture/artifacts/result.json')}
            baseline.update({**preparation, 'verifiedAt': 'old-verification', 'validationResult': 'old-result'})
            host.atomic_json(baseline_path, baseline)
            observed = []
            def inherit(state, record, user):
                self.assertEqual(user, 'wallet-test')
                observed.append(dict(record))
                return preparation if record.get('safariPreparation') else {}
            with patch.object(host, 'inherited_safari_preparation', side_effect=inherit):
                self.assertEqual(fixture.run(), 0)
            self.assertEqual(observed, [baseline])
            promoted = host.read_json(baseline_path)
            self.assertEqual({key: promoted[key] for key in preparation}, preparation)
            self.assertNotEqual(promoted['verifiedAt'], baseline['verifiedAt'])
            self.assertNotEqual(promoted['validationResult'], baseline['validationResult'])
            backup = next(fixture.state.glob('previous-baseline-*.vbvm'))
            self.assertEqual(host.read_json(backup.with_suffix('.json')), baseline)
            self.assertEqual((backup / 'Disk.img').read_bytes(), b'old-baseline')

    def test_invalid_safari_inheritance_stops_before_cloning_the_baseline(self):
        with SetupFixture(self, baseline=True) as fixture:
            original = (fixture.state / 'baseline.json').read_bytes()
            with patch.object(host, 'inherited_safari_preparation', side_effect=host.RunnerError('invalid seed')), \
                    patch.object(host, 'clone_vm', side_effect=AssertionError('No clone for an invalid seed')):
                with self.assertRaisesRegex(host.RunnerError, 'invalid seed'):
                    fixture.run()
            self.assertEqual((fixture.state / 'baseline.json').read_bytes(), original)
            self.assertFalse(fixture.candidate.exists())
            self.assertFalse((fixture.state / 'candidate.json').exists())

    def test_candidate_inherits_and_promotes_baseline_credentials_without_new_inputs(self):
        access = host.guest_access_module()
        with SetupFixture(self, baseline=True) as fixture:
            baseline = host.read_json(fixture.state / 'baseline.json')
            _, exchange = host.new_exchange(fixture.state, 'setup')
            (exchange / 'provision').mkdir(mode=0o700)
            source = exchange / 'provision/password'
            source.write_text('fixture retained password\n')
            source.chmod(0o600)
            configuration = {'consoleUser': baseline['consoleUser'],
                'provisioningRequestID': 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee',
                'autologin': {'passwordFile': 'password'}}
            directory, password = host.guest_setup_password(access, fixture.state, baseline, configuration, exchange, None)
            host.atomic_json(fixture.state / 'baseline.json', baseline)
            def stage(*args):
                self.assertEqual(args[4]['guestAccessID'], baseline['guestAccessID'])
                return fixture.stage(*args)
            with patch.object(host, 'stage_provisioning', side_effect=stage):
                self.assertEqual(fixture.run(), 0)
            promoted = host.read_json(fixture.state / 'baseline.json')
            self.assertEqual(promoted['guestAccessID'], baseline['guestAccessID'])
            self.assertEqual(host.guest_setup_password(access, fixture.state, promoted,
                {'consoleUser': promoted['consoleUser']}, exchange, None), (directory, password))
            self.assertEqual(access.read_private_password(password), b'fixture retained password')

    def test_interrupted_promotion_retains_the_new_credential_reference_and_old_scope(self):
        access = host.guest_access_module()
        with SetupFixture(self, baseline=True) as fixture:
            baseline = host.read_json(fixture.state / 'baseline.json')
            _, exchange = host.new_exchange(fixture.state, 'setup')
            (exchange / 'provision').mkdir(mode=0o700)
            source = exchange / 'provision/password'
            source.write_text('fixture baseline password\n')
            source.chmod(0o600)
            configuration = {'consoleUser': baseline['consoleUser'],
                'provisioningRequestID': 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee',
                'autologin': {'passwordFile': 'password'}}
            _, old_password = host.guest_setup_password(access, fixture.state, baseline, configuration, exchange, None)
            host.atomic_json(fixture.state / 'baseline.json', baseline)
            record = dict(baseline)
            source.write_text('fixture promoted password\n')
            configuration['provisioningRequestID'] = '12345678-1234-1234-1234-123456789abc'
            directory, password = host.guest_setup_password(access, fixture.state, record, configuration, exchange, None)
            fixture.make_vm(fixture.candidate, b'verified-candidate')
            host.configure_build_storage(fixture.candidate, fixture.environment['buildData']['bytes'])
            metadata = fixture.candidate.stat()
            record['promotionPending'] = {'backup': 'previous-baseline-' + 'a' * 32 + '.vbvm',
                                          'candidateFileID': [metadata.st_dev, metadata.st_ino]}
            host.atomic_json(fixture.state / 'candidate.json', record)
            rename = Path.rename
            def interrupt_after_move(path, destination):
                result = rename(path, destination)
                if path == fixture.candidate:
                    raise OSError('fixture promotion interrupted')
                return result
            with patch.object(Path, 'rename', interrupt_after_move):
                with self.assertRaisesRegex(OSError, 'promotion interrupted'):
                    host.finish_baseline_promotion(fixture.state, record)
            self.assertEqual(host.read_json(fixture.state / 'baseline.json'), baseline)
            pending = host.read_json(fixture.state / 'candidate.json')
            self.assertEqual(pending['guestAccessID'], configuration['provisioningRequestID'])
            host.finish_baseline_promotion(fixture.state, pending)
            promoted = host.read_json(fixture.state / 'baseline.json')
            self.assertEqual(promoted['guestAccessID'], configuration['provisioningRequestID'])
            self.assertEqual(host.guest_setup_password(access, fixture.state, promoted,
                {'consoleUser': promoted['consoleUser']}, exchange, None), (directory, password))
            self.assertEqual(access.read_private_password(password), b'fixture promoted password')
            self.assertEqual(access.read_private_password(old_password), b'fixture baseline password')

    def test_interrupted_promotion_resumes_without_retesting_or_losing_either_vm(self):
        phases = ('backup-record', 'backup-journal', 'old-baseline-moved', 'candidate-moved', 'config-write', 'baseline-record', 'cleanup')
        for phase in phases:
            with self.subTest(phase=phase), SetupFixture(self, baseline=True) as fixture:
                previous_record = host.read_json(fixture.state / 'baseline.json')
                previous_bytes = json.dumps(previous_record, indent=2).encode() + b'\n'
                (fixture.state / 'baseline.json').write_bytes(previous_bytes)
                rename = Path.rename
                write = host.atomic_json
                dump = host.plistlib.dump
                def rename_then_fail(path, destination):
                    if phase == 'config-write' and path == fixture.candidate:
                        config = host.validate_vm(path)
                        config['sharedFolders'] = [{'name': 'fixture-share'}]
                        host.atomic_plist(path / '.vbdata/Config.plist', config)
                    result = rename(path, destination)
                    if phase == 'old-baseline-moved' and path == fixture.baseline or phase == 'candidate-moved' and path == fixture.candidate:
                        raise OSError('fixture: promotion interrupted')
                    return result
                def write_record(path, value):
                    if phase == 'baseline-record' and path == fixture.state / 'baseline.json':
                        raise OSError('fixture: promotion interrupted')
                    backup_journal = path == fixture.state / 'candidate.json' and value.get('promotionPending', {}).get('backupRecordSHA256')
                    if phase == 'backup-record' and backup_journal:
                        raise OSError('fixture: promotion interrupted')
                    result = write(path, value)
                    if phase == 'backup-journal' and backup_journal:
                        raise OSError('fixture: promotion interrupted')
                    return result
                def write_config(value, file, **kwargs):
                    if phase == 'config-write' and Path(file.name).parent == fixture.baseline / '.vbdata':
                        file.write(b'partial plist')
                        raise OSError('fixture: promotion interrupted')
                    return dump(value, file, **kwargs)
                with patch.object(Path, 'rename', rename_then_fail), patch.object(host, 'atomic_json', side_effect=write_record), \
                        patch.object(host.plistlib, 'dump', side_effect=write_config), contextlib.ExitStack() as stack:
                    if phase == 'cleanup':
                        stack.enter_context(patch.object(host, 'clear_applied_provisioning_packages', side_effect=OSError('fixture: promotion interrupted')))
                    with self.assertRaisesRegex(OSError, 'promotion interrupted'):
                        fixture.run()
                pending = host.read_json(fixture.state / 'candidate.json')
                backup = fixture.state / pending['promotionPending']['backup']
                with self.assertRaisesRegex(host.RunnerError, 'promotion is incomplete'):
                    host.run_tests(host.parser().parse_args(['run', 'all']), fixture.state, fixture.environment)
                self.assertEqual(fixture.run(), 0)
                self.assertEqual(fixture.launches, ['doctor', 'run'])
                self.assertEqual((backup / 'Disk.img').read_bytes(), b'old-baseline')
                self.assertEqual(backup.with_suffix('.json').read_bytes(), previous_bytes)
                self.assertEqual((fixture.baseline / 'Disk.img').read_bytes(), b'verified-candidate')
                self.assertEqual((fixture.original / 'Disk.img').read_bytes(), b'original')
                self.assertFalse((fixture.state / 'candidate.json').exists())
                self.assertFalse((fixture.state / 'active.json').exists())
                self.assertNotIn('promotionPending', host.read_json(fixture.state / 'baseline.json'))
                self.assertEqual(host.validate_vm(fixture.baseline)['sharedFolders'], [])

    def test_invalid_previous_identity_blocks_promotion_before_the_swap(self):
        with SetupFixture(self, baseline=True) as fixture:
            with patch.object(host, 'finish_baseline_promotion', side_effect=OSError('promotion interrupted')), \
                    self.assertRaisesRegex(OSError, 'promotion interrupted'):
                fixture.run()
            path = fixture.state / 'baseline.json'
            previous = host.read_json(path)
            candidate = host.read_json(fixture.state / 'candidate.json')
            for vm_id in (None, 'other-vm'):
                with self.subTest(vm_id=vm_id):
                    host.atomic_json(path, {**previous, 'vmId': vm_id})
                    with self.assertRaisesRegex(host.RunnerError, 'VM identity|previous baseline record'):
                        fixture.run()
                    self.assertEqual((fixture.baseline / 'Disk.img').read_bytes(), b'old-baseline')
                    self.assertEqual((fixture.candidate / 'Disk.img').read_bytes(), b'verified-candidate')
                    self.assertEqual(host.read_json(fixture.state / 'candidate.json'), candidate)
                    self.assertFalse(list(fixture.state.glob('previous-baseline-*')))
            host.atomic_json(path, previous)
            self.assertEqual(fixture.run(), 0)
            self.assertEqual(fixture.launches, ['doctor', 'run'])

    def test_changed_backup_metadata_blocks_interrupted_promotion(self):
        with SetupFixture(self, baseline=True) as fixture:
            rename = Path.rename
            def interrupt_after_backup(path, destination):
                result = rename(path, destination)
                if path == fixture.baseline:
                    raise OSError('fixture: promotion interrupted')
                return result
            with patch.object(Path, 'rename', interrupt_after_backup), self.assertRaises(OSError):
                fixture.run()
            pending = host.read_json(fixture.state / 'candidate.json')
            backup = fixture.state / pending['promotionPending']['backup']
            host.atomic_json(backup.with_suffix('.json'), {'changed': True})
            with self.assertRaisesRegex(host.RunnerError, 'metadata backup changed'):
                fixture.run()
            self.assertTrue(fixture.candidate.exists())
            self.assertEqual((backup / 'Disk.img').read_bytes(), b'old-baseline')

    def test_recovery_does_not_adopt_a_replaced_baseline(self):
        with SetupFixture(self) as fixture:
            write = host.atomic_json
            def interrupted_record(path, value):
                if path == fixture.state / 'baseline.json':
                    raise OSError('fixture: interrupted')
                return write(path, value)
            with patch.object(host, 'atomic_json', side_effect=interrupted_record), self.assertRaises(OSError):
                fixture.run()
            retained = fixture.state / 'retained.vbvm'
            fixture.baseline.rename(retained)
            fixture.make_vm(fixture.baseline, b'unowned-replacement')
            with self.assertRaisesRegex(host.RunnerError, 'no longer owns'):
                fixture.run()
            self.assertEqual((retained / 'Disk.img').read_bytes(), b'verified-candidate')
            self.assertEqual((fixture.baseline / 'Disk.img').read_bytes(), b'unowned-replacement')
            self.assertTrue((fixture.state / 'candidate.json').exists())


if __name__ == '__main__':
    unittest.main()
