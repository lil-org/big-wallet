import contextlib
import importlib.util
import io
from pathlib import Path
import plistlib
import tempfile
import unittest
from unittest.mock import patch


spec = importlib.util.spec_from_file_location('setup_construction_host', Path(__file__).resolve().parents[1] / 'host.py')
host = importlib.util.module_from_spec(spec)
spec.loader.exec_module(host)


class SetupConstructionTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.state = Path(self.temporary.name).resolve()
        self.original = self.state / 'original.vbvm'
        self.make_source(self.original)
        self.candidate = self.state / 'candidate.vbvm'
        self.record_path = self.state / 'candidate.json'
        self.environment = {'minimumHostFreeBytes': 1, 'buildData': {'bytes': 1024}}
        self.clone_failure = None
        self.storage_failure = None
        self.clones = []
        self.selected_users = []
        self.stack = contextlib.ExitStack()
        self.addCleanup(self.stack.close)
        configuration = {'hardware': {'networkDevices': [{}], '_storageDevices': [{}]}}
        for name, result in [('validate_vm', configuration), ('check_capacity', None), ('build_tools', self.state / 'tools'),
                             ('bootstrap_tool_hashes', {}), ('configure_guest_hardware', None),
                             ('snapshot_source', {'sha256': 'a' * 64, 'commit': 'b' * 40}),
                             ('environment_attested', False), ('verify_setup_sources', None)]:
            self.stack.enter_context(patch.object(host, name, return_value=result))
        self.idle = self.stack.enter_context(patch.object(host, 'ensure_disk_idle'))
        self.clone = self.stack.enter_context(patch.object(host, 'clone_vm', side_effect=self.copy_candidate))
        self.stack.enter_context(patch.object(host, 'configure_build_storage', side_effect=self.build_storage))
        self.stack.enter_context(patch.object(host, 'stage_provisioning', side_effect=self.stage))
        self.stack.enter_context(patch.object(host, 'monitor_vm', side_effect=AssertionError('No VM may start')))
        self.stack.enter_context(patch.object(host, 'guest_access_module', side_effect=AssertionError('No disk access or SSH in construction fixtures')))
        self.stack.enter_context(patch('sys.stdout', new=io.StringIO()))

    def args(self, *options):
        return host.parser().parse_args(['--vm', str(self.original), 'setup', '--stage-only', *options])

    def make_source(self, bundle):
        (bundle / '.vbdata').mkdir(parents=True)
        host.atomic_plist(bundle / '.vbdata/Metadata.plist', {'uuid': 'original-identity'})

    def copy_candidate(self, source, destination, *, construction_record):
        self.assertEqual(list(destination.iterdir()), [])
        record = host.read_json(self.record_path)
        self.assertIs(record['constructionPending'], True)
        self.assertEqual(record, construction_record)
        info = destination.lstat()
        self.assertEqual(record['constructionFileID'], [info.st_dev, info.st_ino])
        self.clones.append((source, record['vmId']))
        (destination / '.vbdata').mkdir(parents=True)
        (destination / 'Disk.img').write_bytes(b'copied fixture disk')
        (destination / '.vbdata/Metadata.plist').write_bytes((source / '.vbdata/Metadata.plist').read_bytes())
        if self.clone_failure:
            raise self.clone_failure

    def build_storage(self, candidate, byte_count):
        if self.storage_failure:
            raise self.storage_failure
        return True

    def stage(self, args, state, exchange, environment, record, binaries):
        user = host.selected_console_user(args, record)
        self.selected_users.append(user)
        return {'vmId': record['vmId'], 'consoleUser': user}

    def test_partial_copy_failure_and_interrupt_are_rebuilt_with_the_same_identity_and_user(self):
        for failure in (host.RunnerError('copy failed'), KeyboardInterrupt()):
            with self.subTest(failure=type(failure).__name__):
                self.clone_failure = failure
                if isinstance(failure, KeyboardInterrupt):
                    self.assertEqual(host.setup(self.args('--guest-user', 'selected-user'), self.state, self.environment), 2)
                else:
                    with self.assertRaises(type(failure)):
                        host.setup(self.args('--guest-user', 'selected-user'), self.state, self.environment)
                pending = host.read_json(self.record_path)
                self.assertIs(pending['constructionPending'], True)
                self.assertEqual(pending['constructionSource']['kind'], 'original')
                self.assertTrue((self.candidate / 'Disk.img').exists())
                self.clone_failure = None
                self.assertEqual(host.setup(self.args(), self.state, self.environment), 2)
                completed = host.read_json(self.record_path)
                self.assertEqual(completed['vmId'], pending['vmId'])
                self.assertNotIn('constructionPending', completed)
                self.assertNotIn('constructionSource', completed)
                self.assertNotIn('constructionFileID', completed)
                self.assertNotIn('constructionConsoleUser', completed)
                self.assertEqual(self.selected_users[-1], 'selected-user')
                with host.open_regular(self.candidate / '.vbdata/Metadata.plist') as file:
                    self.assertEqual(plistlib.load(file)['uuid'], pending['vmId'])
                self.idle.assert_any_call(self.candidate)
                host.shutil.rmtree(self.candidate)
                self.record_path.unlink()

    def test_storage_or_metadata_failure_keeps_recoverable_construction_ownership(self):
        for phase in ('storage', 'metadata'):
            with self.subTest(phase=phase):
                self.storage_failure = OSError('storage failed') if phase == 'storage' else None
                with contextlib.ExitStack() as stack:
                    if phase == 'metadata':
                        stack.enter_context(patch.object(host.plistlib, 'dump', side_effect=OSError('metadata failed')))
                    with self.assertRaises(OSError):
                        host.setup(self.args(), self.state, self.environment)
                pending = host.read_json(self.record_path)
                self.assertTrue(pending['constructionPending'])
                self.storage_failure = None
                self.assertEqual(host.setup(self.args(), self.state, self.environment), 2)
                self.assertEqual(host.read_json(self.record_path)['vmId'], pending['vmId'])
                host.shutil.rmtree(self.candidate)
                self.record_path.unlink()

    def test_next_invocation_recovers_durable_ownership_after_abrupt_process_loss(self):
        info = self.original.lstat()
        self.candidate.mkdir()
        candidate = self.candidate.lstat()
        host.atomic_json(self.record_path, {'version': 1, 'vmId': 'retained-vm', 'sourceVM': str(self.original),
            'environment': self.environment, 'constructionPending': True, 'constructionConsoleUser': 'retained-user',
            'constructionSource': {'kind': 'original', 'fileID': [info.st_dev, info.st_ino]},
            'constructionFileID': [candidate.st_dev, candidate.st_ino],
            'consoleUser': 'baseline-user'})
        (self.candidate / 'Disk.img').write_bytes(b'incomplete copy')
        self.assertEqual(host.setup(self.args(), self.state, self.environment), 2)
        self.assertEqual(self.clones, [(self.original, 'retained-vm')])
        self.assertEqual(self.selected_users, ['retained-user'])
        self.assertEqual(host.read_json(self.record_path)['consoleUser'], 'baseline-user')

    def test_unrecorded_candidate_is_never_adopted_or_removed(self):
        self.candidate.mkdir()
        sentinel = self.candidate / 'unowned-file'
        sentinel.write_bytes(b'preserve')
        with self.assertRaisesRegex(host.RunnerError, 'Unrecorded candidate'):
            host.setup(self.args(), self.state, self.environment)
        self.assertEqual(sentinel.read_bytes(), b'preserve')
        self.assertFalse(self.record_path.exists())
        self.clone.assert_not_called()
        self.idle.assert_not_called()

    def test_changed_runtime_pins_block_candidate_reuse_and_promotion(self):
        self.candidate.mkdir()
        disk = self.candidate / 'Disk.img'
        disk.write_bytes(b'preserve candidate')
        pin = {'platform': 'iOS', 'version': '27.2', 'buildVersion': 'fixture-old'}
        requested = {**self.environment, 'runtimes': [{**pin, 'buildVersion': 'fixture-new'}]}
        for phase in ({}, {'constructionPending': True}, {'promotionPending': {'backup': 'fixture'}}):
            with self.subTest(phase=phase):
                record = {'vmId': 'fixture-vm', 'sourceVM': str(self.original),
                          'environment': {**self.environment, 'runtimes': [pin]}, **phase}
                host.atomic_json(self.record_path, record)
                with patch.object(host, 'finish_baseline_promotion') as promote:
                    with self.assertRaisesRegex(host.RunnerError, 'simulator runtime pins'):
                        host.setup(self.args(), self.state, requested)
                    promote.assert_not_called()
                self.assertEqual(host.read_json(self.record_path), record)
                self.assertEqual(disk.read_bytes(), b'preserve candidate')
                self.clone.assert_not_called()
                self.idle.assert_not_called()

    def test_candidate_resumes_with_reordered_runtime_pins(self):
        self.candidate.mkdir()
        ios, vision = host.read_json(host.TOOLS / 'environment.json')['runtimes']
        requested = {**self.environment, 'runtimes': [vision, ios]}
        record = {'vmId': 'fixture-vm', 'sourceVM': str(self.original)}
        for malformed in ([ios, ios], {'iOS': ios}, [vision, {}]):
            with self.subTest(malformed=malformed):
                host.atomic_json(self.record_path, {**record, 'environment': {'runtimes': malformed}})
                with self.assertRaisesRegex(host.RunnerError, 'simulator runtime pins'):
                    host.setup(self.args(), self.state, requested)
                self.idle.assert_not_called()
        host.atomic_json(self.record_path, {**record, 'environment': {**self.environment, 'runtimes': [ios, vision]}})
        self.assertEqual(host.setup(self.args(), self.state, requested), 2)
        self.clone.assert_not_called()
        self.assertEqual(host.read_json(self.record_path)['environment'], requested)
        self.assertEqual(self.selected_users, ['wallet-test'])

    def test_unrecorded_or_mismatched_baseline_is_preserved_before_construction_or_retry(self):
        baseline = self.state / 'baseline.vbvm'
        baseline.mkdir()
        (baseline / 'Disk.img').write_bytes(b'unowned baseline')
        (self.original / 'Disk.img').write_bytes(b'original')
        baseline_record_path = self.state / 'baseline.json'
        for baseline_record in (None, {}, {'sourceVM': str(self.state / 'another.vbvm')}):
            for retry in (False, True):
                with self.subTest(baseline_record=baseline_record, retry=retry):
                    if baseline_record is not None:
                        host.atomic_json(baseline_record_path, baseline_record)
                    if retry:
                        pending = {'version': 1, 'vmId': 'retained-vm', 'sourceVM': str(self.original),
                                   'constructionPending': True, 'constructionConsoleUser': 'retained-user'}
                        host.atomic_json(self.record_path, pending)
                        self.candidate.mkdir()
                        (self.candidate / 'Disk.img').write_bytes(b'incomplete copy')
                    message = 'Unrecorded baseline' if baseline_record is None else 'Baseline belongs to another source VM'
                    with self.assertRaisesRegex(host.RunnerError, message):
                        host.setup(self.args(), self.state, self.environment)
                    self.assertEqual((baseline / 'Disk.img').read_bytes(), b'unowned baseline')
                    self.assertEqual((self.original / 'Disk.img').read_bytes(), b'original')
                    self.clone.assert_not_called()
                    self.idle.assert_not_called()
                    if retry:
                        self.assertEqual(host.read_json(self.record_path), pending)
                        self.assertEqual((self.candidate / 'Disk.img').read_bytes(), b'incomplete copy')
                        host.shutil.rmtree(self.candidate)
                        self.record_path.unlink()
                    else:
                        self.assertFalse(self.record_path.exists())
                        self.assertFalse(self.candidate.exists())
                    if baseline_record is not None:
                        self.assertEqual(host.read_json(baseline_record_path), baseline_record)
                        baseline_record_path.unlink()

    def test_missing_baseline_bundle_blocks_construction_and_preserves_partial_candidate(self):
        path = self.state / 'baseline.json'
        record = {'vmId': 'baseline-vm', 'sourceVM': str(self.original), 'environment': self.environment,
                  'consoleUser': 'baseline-user', 'guestAccessID': '11111111-2222-4333-8444-555555555555',
                  'macos': {'version': '27.0.1', 'buildVersion': '26A434'}}
        host.atomic_json(path, record)
        for retry in (False, True):
            with self.subTest(retry=retry):
                if retry:
                    pending = {**record, 'constructionPending': True, 'constructionConsoleUser': record['consoleUser']}
                    host.atomic_json(self.record_path, pending)
                    self.candidate.mkdir()
                    (self.candidate / 'Disk.img').write_bytes(b'incomplete copy')
                with self.assertRaisesRegex(host.RunnerError, 'baseline.vbvm.*--state-dir'):
                    host.setup(self.args(), self.state, self.environment, force_verification=True)
                self.clone.assert_not_called()
                self.idle.assert_not_called()
                self.assertEqual(host.read_json(path), record)
                if retry:
                    self.assertEqual(host.read_json(self.record_path), pending)
                    self.assertEqual((self.candidate / 'Disk.img').read_bytes(), b'incomplete copy')
                else:
                    self.assertFalse(self.record_path.exists())
                    self.assertFalse(self.candidate.exists())

    def test_invalid_baseline_identity_blocks_setup_before_creating_a_candidate(self):
        baseline = self.state / 'baseline.vbvm'
        baseline.mkdir()
        disk = baseline / 'Disk.img'
        disk.write_bytes(b'preserve')
        path = self.state / 'baseline.json'
        for identity in ({}, {'vmId': None}, {'vmId': ''}, {'vmId': ' '}, {'vmId': 'bad/id'}, {'vmId': '-vm'},
                         {'vmId': 'x' * 129}, {'vmId': True}, {'vmId': ['fixture']}):
            with self.subTest(identity=identity):
                record = {'sourceVM': str(self.original), 'environment': self.environment, **identity}
                host.atomic_json(path, record)
                with self.assertRaisesRegex(host.RunnerError, 'VM identity.*--state-dir'):
                    host.setup(self.args(), self.state, self.environment)
                self.clone.assert_not_called()
                self.assertFalse(self.record_path.exists())
                self.assertFalse(self.candidate.exists())
                self.assertEqual(host.read_json(path), record)
                self.assertEqual(disk.read_bytes(), b'preserve')

    def test_invalid_retained_identity_blocks_rebuild_before_removing_the_partial_copy(self):
        record = {'sourceVM': str(self.original), 'vmId': None, 'environment': self.environment,
                  'constructionPending': True, 'constructionConsoleUser': 'wallet-test'}
        host.atomic_json(self.record_path, record)
        self.candidate.mkdir()
        partial = self.candidate / 'Disk.img'
        partial.write_bytes(b'preserve')
        with self.assertRaisesRegex(host.RunnerError, 'VM identity'):
            host.setup(self.args(), self.state, self.environment)
        self.clone.assert_not_called()
        self.idle.assert_not_called()
        self.assertEqual(host.read_json(self.record_path), record)
        self.assertEqual(partial.read_bytes(), b'preserve')

    def test_matching_baseline_is_reused_after_partial_copy_failure(self):
        baseline = self.state / 'baseline.vbvm'
        self.make_source(baseline)
        (baseline / 'Disk.img').write_bytes(b'prepared baseline')
        host.atomic_json(self.state / 'baseline.json', {'version': 1, 'vmId': 'baseline-vm',
            'sourceVM': str(self.original), 'consoleUser': 'baseline-user'})
        self.clone_failure = host.RunnerError('copy failed')
        with self.assertRaisesRegex(host.RunnerError, 'copy failed'):
            host.setup(self.args(), self.state, self.environment)
        self.clone_failure = None
        self.assertEqual(host.setup(self.args(), self.state, self.environment), 2)
        self.assertEqual(self.clones, [(baseline, 'baseline-vm'), (baseline, 'baseline-vm')])
        self.assertEqual(self.selected_users, ['baseline-user'])
        self.assertEqual((baseline / 'Disk.img').read_bytes(), b'prepared baseline')
        self.assertNotIn('constructionPending', host.read_json(self.record_path))

    def test_interrupted_baseline_clone_requires_the_same_bundle_and_record_on_retry(self):
        baseline = self.state / 'baseline.vbvm'
        self.make_source(baseline)
        path = self.state / 'baseline.json'
        record = {'vmId': 'baseline-vm', 'sourceVM': str(self.original), 'consoleUser': 'baseline-user',
                  'guestAccessID': '11111111-2222-4333-8444-555555555555',
                  'macos': {'version': '27.0.1', 'buildVersion': '26A434'}}
        host.atomic_json(path, record)
        self.clone_failure = host.RunnerError('copy failed')
        with self.assertRaisesRegex(host.RunnerError, 'copy failed'):
            host.setup(self.args(), self.state, self.environment)
        self.clone_failure = None
        pending = host.read_json(self.record_path)
        self.assertEqual(pending['constructionSource'], {'kind': 'baseline', **host.baseline_clone_identity(self.state)})
        partial = self.candidate / 'Disk.img'
        partial.write_bytes(b'incomplete copy')

        def assert_preserved():
            with self.assertRaisesRegex(host.RunnerError, 'clone source'):
                host.setup(self.args(), self.state, self.environment)
            self.assertEqual(self.clones, [(baseline, 'baseline-vm')])
            self.idle.assert_not_called()
            self.assertEqual(host.read_json(self.record_path), pending)
            self.assertEqual(partial.read_bytes(), b'incomplete copy')

        saved_bundle = baseline.rename(self.state / 'saved.vbvm')
        saved_record = path.rename(self.state / 'saved.json')
        assert_preserved()
        saved_record.rename(path)
        baseline.mkdir()
        assert_preserved()
        baseline.rmdir()
        saved_bundle.rename(baseline)
        host.atomic_json(path, {**record, 'consoleUser': 'another-user'})
        assert_preserved()
        host.atomic_json(path, record)
        self.assertEqual(host.setup(self.args(), self.state, self.environment), 2)
        self.assertEqual(self.clones, [(baseline, 'baseline-vm')] * 2)
        self.assertNotIn('constructionSource', host.read_json(self.record_path))

    def test_replaced_original_source_preserves_the_partial_copy(self):
        self.clone_failure = KeyboardInterrupt()
        self.assertEqual(host.setup(self.args(), self.state, self.environment), 2)
        pending = host.read_json(self.record_path)
        self.original.rename(self.state / 'saved.vbvm')
        self.original.mkdir()
        with self.assertRaisesRegex(host.RunnerError, 'clone source'):
            host.setup(self.args(), self.state, self.environment)
        self.assertEqual(host.read_json(self.record_path), pending)
        self.assertTrue((self.candidate / 'Disk.img').exists())
        self.clone.assert_called_once()
        self.idle.assert_not_called()

    def test_busy_or_replaced_partial_candidate_is_preserved_with_its_marker(self):
        self.clone_failure = KeyboardInterrupt()
        self.assertEqual(host.setup(self.args(), self.state, self.environment), 2)
        pending = host.read_json(self.record_path)
        self.idle.side_effect = host.RunnerError('disk busy')
        with self.assertRaisesRegex(host.RunnerError, 'disk busy'):
            host.setup(self.args(), self.state, self.environment)
        self.assertEqual(host.read_json(self.record_path), pending)
        self.assertTrue((self.candidate / 'Disk.img').exists())
        host.shutil.rmtree(self.candidate)
        outside = self.state / 'outside.vbvm'
        outside.mkdir()
        self.candidate.symlink_to(outside, target_is_directory=True)
        with self.assertRaisesRegex(host.RunnerError, 'changed type'):
            host.setup(self.args(), self.state, self.environment)
        self.assertTrue(outside.exists())
        self.assertEqual(host.read_json(self.record_path), pending)

    def test_retry_preserves_a_replacement_directory_before_and_during_the_idle_check(self):
        self.clone_failure = KeyboardInterrupt()
        self.assertEqual(host.setup(self.args(), self.state, self.environment), 2)
        pending = host.read_json(self.record_path)
        partial = self.state / 'partial.vbvm'
        sentinel = self.candidate / 'Disk.img'

        def replace_candidate(bundle):
            bundle.rename(partial)
            bundle.mkdir()
            sentinel.write_bytes(b'unrelated disk')

        replace_candidate(self.candidate)
        with self.assertRaisesRegex(host.RunnerError, 'identity of the unfinished candidate'):
            host.setup(self.args(), self.state, self.environment)
        self.idle.assert_not_called()
        self.assertEqual(sentinel.read_bytes(), b'unrelated disk')
        self.candidate.rename(self.state / 'unrelated.vbvm')
        partial.rename(self.candidate)
        self.idle.side_effect = replace_candidate
        with self.assertRaisesRegex(host.RunnerError, 'identity of the unfinished candidate'):
            host.setup(self.args(), self.state, self.environment)
        self.assertEqual(sentinel.read_bytes(), b'unrelated disk')
        self.assertEqual(host.read_json(self.record_path), pending)
        self.clone.assert_called_once()


if __name__ == '__main__':
    unittest.main()
