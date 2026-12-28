import contextlib
import copy
import hashlib
import importlib.util
import io
import json
from pathlib import Path
import plistlib
import shutil
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch


spec = importlib.util.spec_from_file_location('safari_preparation_host', Path(__file__).resolve().parents[1] / 'host.py')
host = importlib.util.module_from_spec(spec)
spec.loader.exec_module(host)


def preparation_evidence(run_id):
    installation = '/Users/wallet-test/Applications/BigWalletSafariVM/Prepared'
    receipt = {'version': 1, 'status': 'passed', 'preparationRunID': run_id,
        'descriptor': {'version': 1, 'runID': run_id, 'root': f'/Volumes/BigWalletBuild/Exchange/{run_id}/safari/macos/Debug',
                       'platform': 'macos', 'signingMode': 'local', 'configuration': 'Debug'},
        'installationDirectory': installation,
        'sourceApp': '/Users/wallet-test/Library/Developer/Xcode/DerivedData/Wallet/Build/Products/Debug/Big Wallet.app',
        'signatures': {'app': {'identifier': 'org.lil.wallet', 'cdhash': 'a' * 40},
                       'extension': {'identifier': 'org.lil.wallet.Safari', 'cdhash': 'b' * 40},
                       'helper': {'identifier': 'org.lil.wallet.ambient', 'cdhash': 'c' * 40}},
        'enabledObservation': {'enabled': True, 'processID': 42,
            'executablePath': installation + '/Big Wallet.app/Contents/MacOS/Big Wallet',
            'preparationNonce': '12345678-1234-4123-8123-123456789abc', 'observedAt': '2026-10-20T10:00:00.000Z'},
        'cleanup': {'status': 'passed'}, 'preparedAt': '2026-10-20T10:00:01.000Z'}
    return {'version': 1, 'status': 'passed', 'preparationRunID': run_id, 'platform': 'macos',
            'configuration': 'Debug', 'signingMode': 'local', 'installationDirectory': installation,
            'receiptSHA256': hashlib.sha256(json.dumps(receipt, separators=(',', ':'), ensure_ascii=False).encode()).hexdigest(),
            'receipt': receipt}


class SafariPreparationTests(unittest.TestCase):
    def setUp(self):
        self.stack = contextlib.ExitStack()
        self.addCleanup(self.stack.close)
        self.state = Path(self.stack.enter_context(tempfile.TemporaryDirectory())).resolve()
        self.original = self.state / 'original.vbvm'
        self.baseline = self.state / 'baseline.vbvm'
        (self.baseline / '.vbdata').mkdir(parents=True)
        (self.baseline / 'Disk.img').write_bytes(b'original-baseline')
        (self.baseline / '.vbdata/Config.plist').write_bytes(plistlib.dumps({'sharedFolders': []}))
        host.atomic_plist(self.baseline / '.vbdata/Metadata.plist', {'uuid': 'fixture-vm'})
        self.args = host.parser().parse_args(['--vm', str(self.original), 'setup', '--interactive', '--safari-activation'])
        self.environment = host.read_json(host.TOOLS / 'environment.json')
        self.tools = {name: 'a' * 64 for name in ('VMGuestAgent', 'guest_runner', 'guest_bootstrap.mjs')}
        self.baseline_record = {'version': 1, 'vmId': 'fixture-vm', 'sourceVM': str(self.original),
            'guestAccessID': '11111111-2222-4333-8444-555555555555',
            'environment': self.environment, 'macos': {'version': '27.0.1', 'buildVersion': '26A434'}, 'consoleUser': 'wallet-test', 'verificationSigningMode': 'local',
            'verifiedAt': '2026-10-20T09:00:00Z', 'baseVerifiedAt': '2026-10-20T09:00:00Z',
            'bootstrapSourceDigest': host.bootstrap_source_digest(), 'bootstrapTools': self.tools}
        host.atomic_json(self.state / 'baseline.json', self.baseline_record)
        self.original_record_bytes = (self.state / 'baseline.json').read_bytes()
        self.calls = []
        self.failure = None
        self.corrupt_receipt = False
        self.exported = True
        self.stack.enter_context(patch('sys.stdout', new=io.StringIO()))
        configuration = {'sharedFolders': [], 'hardware': {'networkDevices': [{}], '_storageDevices': [{}]}}
        for name, value in [('validate_vm', configuration), ('check_capacity', None),
                            ('ensure_disk_idle', None), ('build_tools', self.state / 'tools'),
                            ('bootstrap_tool_hashes', self.tools), ('verify_setup_sources', None),
                            ('environment_attested', True), ('prepared_guest_hook', None)]:
            self.stack.enter_context(patch.object(host, name, return_value=value))
        self.stack.enter_context(patch.object(host, 'clone_vm', side_effect=self.clone))
        self.stack.enter_context(patch.object(host, 'snapshot_source', side_effect=self.snapshot))
        self.stack.enter_context(patch.object(host, 'verify_run_result', side_effect=self.verify))
        self.real_monitor = host.monitor_vm
        self.stack.enter_context(patch.object(host, 'monitor_vm', side_effect=self.monitor))
        self.stack.enter_context(patch.object(host, 'stage_provisioning', side_effect=AssertionError('No installer staging')))
        self.stack.enter_context(patch.object(host, 'cached_xcode_archive', side_effect=AssertionError('No Xcode archive')))
        self.stack.enter_context(patch.object(host, 'guest_access_module', side_effect=AssertionError('No host guest access in tests')))

    def clone(self, source, destination, *, construction_record=None):
        shutil.copytree(source, destination, dirs_exist_ok=construction_record is not None)

    def snapshot(self, repository, exchange, state_directory):
        paths = []
        for relative in ['Scripts/vm/test_manifest.mjs', 'Scripts/safari/scenarios.mjs', 'Scripts/safari/synchronization.mjs',
                         'Scripts/vm/environment.json', 'Scripts/vm/test_policy.mjs', 'Scripts/vm/test_discovery.mjs', 'Scripts/vm/test_products.mjs',
                         'Scripts/vm/verify_discovery.mjs',
                         'Scripts/vm/result_audit.mjs', 'Scripts/vm/guest_bootstrap.mjs', 'Scripts/approval_lifecycle/source_identity.mjs',
                         'Scripts/security_mutations/products.mjs', 'Scripts/security_mutations/manifest.json',
                         'Scripts/wallet_upgrade/contract.mjs']:
            destination = exchange / 'source' / relative
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(host.ROOT / relative, destination)
            paths.append({'path': relative, 'type': 'file', 'mode': 0o644, 'sha256': host.hash_regular_file(destination)})
        host.atomic_json(exchange / 'snapshot-manifest.json', {'version': 1, 'files': paths})
        return {'sha256': host.hash_regular_file(exchange / 'snapshot-manifest.json'), 'commit': 'b' * 40,
                'fileCount': len(paths), 'bytes': sum((exchange / 'source' / item['path']).stat().st_size for item in paths)}

    def verify(self, exchange, job):
        artifacts = exchange / 'artifacts'
        files = {name: (artifacts / name).stat().st_size for name in ('planned-result.json', 'resolved-plan.json')}
        return {'stages': host.read_json(artifacts / 'resolved-plan.json'), 'artifacts': {'files': files, 'directories': {}}}

    def monitor(self, args, state, vm, exchange, run_id, binaries, environment, timeout, **options):
        self.assertEqual((self.state / 'baseline.json').read_bytes(), self.original_record_bytes)
        self.assertEqual((self.baseline / 'Disk.img').read_bytes(), b'original-baseline')
        self.assertEqual(vm, self.state / 'candidate.vbvm')
        job = host.read_json(exchange / 'job.json')
        plan = host.read_json(exchange / 'artifacts/planned-result.json')
        self.calls.append(job)
        preparation = job['payload'].get('prepareSafari', False)
        if preparation:
            self.assertEqual(job['payload'], {'stages': ['safari'], 'configuration': 'Debug', 'signing': 'local',
                                              'onlyTesting': ['Safari UI Tests macOS'], 'prepareSafari': True, 'expectedMacOS': self.baseline_record['macos']})
            self.assertEqual([stage['id'] for stage in plan['stages']], [
                'provider.install', 'protocol.check', 'pins.check', 'build-safari.macos.debug', 'prepare-safari.macos.debug'])
            self.assertTrue(all('nativeAudit' not in stage for stage in plan['stages']))
        else:
            self.assertEqual(job['payload']['runtimePlatforms'], ['macos'])
            self.assertTrue(all(selector.startswith(('Tests macOS/', 'WalletAuthorityTests/')) for selector in job['payload']['onlyTesting']))
            self.assertTrue(all(stage.get('nativeAudit', {}).get('platform', 'macos') == 'macos' for stage in plan['stages']))
        resolved = []
        for stage in plan['stages']:
            resolved.append(stage)
            if stage.get('nativeDiscovery'):
                policy = stage['nativeDiscovery']
                resolved.append({'id': policy['executionID'], 'group': stage['group'], 'status': 'pending',
                    'discoveryStage': stage['id'], 'nativeAudit': {'kind': policy['kind'], 'platform': policy['platform'],
                        'configuration': policy['configuration']}})
        host.atomic_json(exchange / 'artifacts/resolved-plan.json', resolved)
        stages = [{**stage, 'status': 'passed', **({'audit': {'ok': True}} if 'nativeAudit' in stage else {})}
                  for stage in resolved]
        report = {'version': 1, 'runId': run_id, 'vmId': job['vmId'],
            'source': {'files': job['source']['fileCount'], **job['source']}, 'status': 'passed',
            'finishedAt': '2026-10-20T10:00:02Z', 'identity': {'vmId': job['vmId'], 'consoleUser': 'wallet-test'},
            'preflight': {'bootstrap': {'available': True, 'hashes': self.tools}}, 'stages': stages}
        if preparation:
            value = preparation_evidence(run_id)
            if self.corrupt_receipt:
                value['receipt']['enabledObservation']['enabled'] = False
                value['receiptSHA256'] = hashlib.sha256(json.dumps(value['receipt'], separators=(',', ':')).encode()).hexdigest()
            filename = 'prepare-safari.macos.debug.safari-preparation.json'
            (exchange / 'artifacts' / filename).write_text(json.dumps(value, separators=(',', ':'), ensure_ascii=False))
            reference = {key: value[key] for key in ('preparationRunID', 'receiptSHA256')}
            stages[-1].update({'preparationResult': filename,
                'preparationSHA256': host.hash_regular_file(exchange / 'artifacts' / filename),
                'audit': {'ok': True, 'preparation': reference}})
        if self.failure == ('prepare' if preparation else 'native'):
            report['status'] = stages[-1]['status'] = 'failed'
        if self.failure == 'identity':
            report['identity']['vmId'] = 'other-vm'
        if self.failure == 'source-files':
            report['source']['files'] += 1
        host.atomic_json(exchange / 'artifacts/result.json', report)
        active = host.read_json(state / 'active.json')
        active['phase'] = 'starting'
        active['artifactsExported'] = self.exported
        active['acceptedResultSHA256'] = host.hash_regular_file(exchange / 'artifacts/result.json')
        host.atomic_json(state / 'active.json', active)
        return report

    def test_focused_setup_promotes_only_after_native_smoke_and_audited_preparation(self):
        self.assertEqual(host.setup(self.args, self.state, self.environment), 0)
        self.assertEqual(len(self.calls), 2)
        result = host.read_json(self.state / 'baseline.json')
        self.assertEqual(result['safariPreparation']['preparationRunID'], self.calls[-1]['runId'])
        self.assertIn('setup-validation-', result['validationResult'])
        self.assertIn('setup-safari-preparation-', result['safariPreparationResult'])
        self.assertFalse((self.state / 'candidate.json').exists())
        self.assertFalse((self.state / 'active.json').exists())
        self.assertEqual(len(list(self.state.glob('previous-baseline-*.vbvm'))), 1)

    def test_native_failure_never_runs_preparation_or_changes_the_baseline(self):
        self.failure = 'native'
        self.assertEqual(host.setup(self.args, self.state, self.environment), 2)
        self.assertEqual(len(self.calls), 1)
        self.assertEqual((self.state / 'baseline.json').read_bytes(), self.original_record_bytes)
        self.assertTrue((self.state / 'candidate.vbvm').exists())
        self.assertFalse(list(self.state.glob('previous-baseline-*.vbvm')))

    def test_mismatched_verified_source_count_cannot_start_preparation(self):
        self.failure = 'source-files'
        self.assertEqual(host.setup(self.args, self.state, self.environment), 2)
        self.assertEqual(len(self.calls), 1)
        self.assertEqual((self.state / 'baseline.json').read_bytes(), self.original_record_bytes)
        attempt = host.read_json(self.state / 'candidate.json')['safariActivationAttempt']
        report = host.read_json(Path(attempt['result']))
        self.assertEqual(report['reason'], 'safari_preparation_guest_validation_did_not_match_requested_setup')
        self.assertEqual(attempt['resultSHA256'], host.hash_regular_file(Path(attempt['result'])))

    def test_invalid_preparation_receipt_or_guest_identity_cannot_promote(self):
        self.corrupt_receipt = True
        self.assertEqual(host.setup(self.args, self.state, self.environment), 2)
        self.assertEqual((self.state / 'baseline.json').read_bytes(), self.original_record_bytes)
        candidate = host.read_json(self.state / 'candidate.json')
        self.assertNotIn('safariPreparation', candidate)
        result = host.read_json(Path(candidate['safariActivationAttempt']['result']))
        self.assertEqual(result['reason'], 'safari_preparation_receipt_invalid')

    def test_failed_owned_candidate_with_archived_diagnostics_restarts_from_the_baseline(self):
        self.failure = 'prepare'
        self.assertEqual(host.setup(self.args, self.state, self.environment), 2)
        (self.state / 'candidate.vbvm' / 'failed-attempt-only').write_text('fixture')
        self.failure = None
        self.assertEqual(host.setup(self.args, self.state, self.environment), 0)
        self.assertFalse((self.baseline / 'failed-attempt-only').exists())
        self.assertEqual(len(self.calls), 4)

    def test_cancel_while_removing_failed_candidate_can_retry(self):
        self.failure = 'prepare'
        self.assertEqual(host.setup(self.args, self.state, self.environment), 2)
        self.failure = None
        candidate = self.state / 'candidate.vbvm'
        remove = shutil.rmtree

        def interrupted_remove(path, *args, **kwargs):
            remove(path, *args, **kwargs)
            if path == candidate:
                raise KeyboardInterrupt

        with patch.object(host.shutil, 'rmtree', side_effect=interrupted_remove):
            self.assertEqual(host.setup(self.args, self.state, self.environment), 2)
        self.assertFalse(candidate.exists())
        self.assertEqual((self.state / 'baseline.json').read_bytes(), self.original_record_bytes)
        self.assertEqual(host.setup(self.args, self.state, self.environment), 0)
        self.assertEqual(len(self.calls), 4)

    def test_interrupted_removal_retains_identity_for_ordinary_setup(self):
        self.failure = 'native'
        self.assertEqual(host.setup(self.args, self.state, self.environment), 2)
        candidate = self.state / 'candidate.vbvm'
        info = candidate.stat()
        with patch.object(host.shutil, 'rmtree', side_effect=KeyboardInterrupt):
            self.assertEqual(host.setup(self.args, self.state, self.environment), 2)
        record = host.read_json(self.state / 'candidate.json')
        self.assertEqual(record['safariActivationFileID'], [info.st_dev, info.st_ino])
        self.stage_after_bootstrap_change()
        backup, = self.state.glob('retained-safari-*.vbvm')
        self.assertEqual(backup.stat().st_ino, info.st_ino)

    def test_partial_safari_copy_never_occupies_the_candidate_path(self):
        def fail_copy(source, destination):
            destination.mkdir()
            (destination / 'partial').touch()
            self.assertFalse((self.state / 'candidate.vbvm').exists())
            raise OSError('interrupted copy')

        with patch.object(host, 'clone_vm', side_effect=fail_copy) as clone, self.assertRaisesRegex(OSError, 'interrupted copy'):
            host.setup(self.args, self.state, self.environment)
        self.assertFalse(clone.call_args.args[1].exists())
        self.assertFalse((self.state / 'candidate.vbvm').exists())
        self.stage_after_bootstrap_change()
        self.assertFalse((self.state / 'candidate.vbvm/partial').exists())

    def test_reconciliation_retries_cleanup_only_in_the_original_setup_exchange(self):
        _, other = host.new_exchange(self.state, 'setup')
        unrelated = other / host.SAFARI_CLONE_NAME
        unrelated.mkdir()

        def fail_copy(source, destination):
            destination.mkdir()
            raise OSError('interrupted copy')

        with patch.object(host, 'clone_vm', side_effect=fail_copy), \
                patch.object(host.shutil, 'rmtree', side_effect=OSError('cleanup failed')), \
                self.assertRaisesRegex(OSError, 'cleanup failed'):
            host.setup(self.args, self.state, self.environment)
        active = host.read_json(self.state / 'active.json')
        staging = Path(active['exchange']) / host.SAFARI_CLONE_NAME
        self.assertTrue(staging.exists())
        host.reconcile_interrupted_operation(self.state)
        self.assertFalse(staging.exists())
        self.assertTrue(unrelated.exists())
        self.assertEqual(host.setup(self.args, self.state, self.environment), 0)

    def test_safari_clone_identity_is_saved_before_publication_and_replacement_is_refused(self):
        candidate = self.state / 'candidate.vbvm'
        rename = Path.rename

        def interrupt(path, destination):
            if destination == candidate:
                info = path.stat()
                record = host.read_json(self.state / 'candidate.json')
                self.assertEqual(record['safariActivationFileID'], [info.st_dev, info.st_ino])
                rename(path, destination)
                raise KeyboardInterrupt
            return rename(path, destination)

        with patch.object(Path, 'rename', new=interrupt):
            self.assertEqual(host.setup(self.args, self.state, self.environment), 2)
        candidate.rename(self.state / 'original-clone.vbvm')
        candidate.mkdir()
        with self.assertRaisesRegex(host.RunnerError, 'changed identity'):
            host.setup(self.args, self.state, self.environment)
        self.assertTrue(candidate.is_dir())
        self.assertEqual(self.calls, [])

    def test_cancel_before_first_vm_launch_can_retry(self):
        def snapshot(repository, exchange, state_directory):
            source = self.snapshot(repository, exchange, state_directory)
            host.publish_stop(exchange, host.read_json(self.state / 'active.json')['runId'], requested=True)
            return source

        with patch.object(host, 'snapshot_source', side_effect=snapshot):
            self.assertEqual(host.setup(self.args, self.state, self.environment), 2)
        self.assertEqual(self.calls, [])
        self.assertEqual(host.setup(self.args, self.state, self.environment), 0)
        self.assertEqual(len(self.calls), 2)

    def test_cancel_before_second_vm_launch_preserves_first_report(self):
        def snapshot(repository, exchange, state_directory):
            source = self.snapshot(repository, exchange, state_directory)
            if self.calls:
                host.publish_stop(exchange, host.read_json(self.state / 'active.json')['runId'], requested=True)
            return source

        with patch.object(host, 'snapshot_source', side_effect=snapshot):
            self.assertEqual(host.setup(self.args, self.state, self.environment), 2)
        self.assertEqual(len(self.calls), 1)
        attempt = host.read_json(self.state / 'candidate.json')['safariActivationAttempt']
        self.assertEqual(attempt['runId'], self.calls[0]['runId'])
        self.assertEqual(attempt['resultSHA256'], host.hash_regular_file(Path(attempt['result'])))
        self.assertEqual(host.read_json(Path(attempt['result']))['status'], 'passed')
        self.assertEqual(host.setup(self.args, self.state, self.environment), 0)

    def test_cancel_after_attempt_is_saved_but_before_monitor_starts_can_retry(self):
        with patch.object(host, 'monitor_vm', side_effect=KeyboardInterrupt):
            self.assertEqual(host.setup(self.args, self.state, self.environment), 2)
        self.assertEqual(self.calls, [])
        self.assertEqual(host.setup(self.args, self.state, self.environment), 0)

    def test_viewer_failure_before_guest_launch_can_retry_after_reconciliation(self):
        def fail_viewer(*args, **kwargs):
            self.assertEqual(host.read_json(self.state / 'active.json')['phase'], 'preparing')
            raise host.RunnerError('viewer unavailable')

        def monitor(*args, **kwargs):
            with patch.object(host, 'setup_viewer_binary', side_effect=fail_viewer), \
                    patch.object(host.subprocess, 'Popen', side_effect=AssertionError('Unexpected VM launch')):
                return self.real_monitor(*args, **kwargs)

        with patch.object(host, 'monitor_vm', side_effect=monitor), \
                self.assertRaisesRegex(host.RunnerError, 'viewer unavailable'):
            host.setup(self.args, self.state, self.environment)
        host.reconcile_interrupted_operation(self.state)
        attempt = host.read_json(self.state / 'candidate.json')['safariActivationAttempt']
        archived = Path(attempt['result'])
        self.assertEqual(host.read_json(archived)['runId'], attempt['runId'])
        self.assertEqual(host.hash_regular_file(archived), attempt['resultSHA256'])
        self.assertEqual((self.state / 'baseline.json').read_bytes(), self.original_record_bytes)
        self.assertEqual(host.setup(self.args, self.state, self.environment), 0)
        self.assertEqual(len(self.calls), 2)

    def test_vmhost_exec_failure_allows_safari_retry_and_ordinary_setup(self):
        def monitor(*args, **kwargs):
            with patch.object(host, 'setup_viewer_binary', return_value=self.state / 'VMHost'), \
                    patch.object(host.subprocess, 'Popen', side_effect=PermissionError('cannot execute VMHost')) as launch:
                result = self.real_monitor(*args, **kwargs)
                launch.assert_called_once()
                return result

        with patch.object(host, 'prepared_guest_hook', return_value=SimpleNamespace(exchange_complete=False)), \
                patch.object(host, 'monitor_vm', side_effect=monitor):
            self.assertEqual(host.setup(self.args, self.state, self.environment), 2)
        record = host.read_json(self.state / 'candidate.json')
        attempt = record['safariActivationAttempt']
        report = host.read_json(Path(attempt['result']))
        self.assertEqual((report['status'], report['reason']), ('failed', 'vm_launch_failed'))
        self.assertEqual((self.state / 'baseline.json').read_bytes(), self.original_record_bytes)
        self.assertIsNotNone(host.require_ordinary_setup_candidate(self.state, record, self.environment, self.original))
        self.assertEqual(host.setup(self.args, self.state, self.environment), 0)
        self.assertEqual(len(self.calls), 2)

    def test_interrupted_guest_start_without_an_export_still_blocks_replacement(self):
        def interrupt(args, state, vm, exchange, run_id, *rest, **kwargs):
            host.register_operation(state, vm, exchange, run_id, 'starting')
            raise OSError('fixture abrupt process exit')

        with patch.object(host, 'monitor_vm', side_effect=interrupt), self.assertRaisesRegex(OSError, 'abrupt process exit'):
            host.setup(self.args, self.state, self.environment)
        host.reconcile_interrupted_operation(self.state)
        candidate = self.state / 'candidate.json'
        pending = candidate.read_bytes()
        self.assertFalse(json.loads(pending)['safariActivationAttempt']['artifactsExported'])
        ordinary = host.parser().parse_args(['--vm', str(self.original), 'setup'])
        for args in (self.args, ordinary):
            with self.assertRaisesRegex(host.RunnerError, 'uncollected or unverified'):
                host.setup(args, self.state, self.environment)
            self.assertEqual(candidate.read_bytes(), pending)
        self.assertEqual(self.calls, [])

    def test_stop_observed_inside_monitor_before_vm_launch_can_retry(self):
        def hook(state, candidate, record, exchange):
            host.publish_stop(exchange, host.read_json(state / 'active.json')['runId'], requested=True)
            return SimpleNamespace(exchange_complete=False)

        def monitor(*args, **kwargs):
            with patch.object(host, 'setup_viewer_binary', return_value=self.state / 'VMHost'), \
                    patch.object(host.subprocess, 'Popen', side_effect=AssertionError('Unexpected VM launch')) as launch:
                result = self.real_monitor(*args, **kwargs)
                launch.assert_not_called()
                return result

        with patch.object(host, 'prepared_guest_hook', side_effect=hook), \
                patch.object(host, 'monitor_vm', side_effect=monitor):
            self.assertEqual(host.setup(self.args, self.state, self.environment), 2)
        attempt = host.read_json(self.state / 'candidate.json')['safariActivationAttempt']
        self.assertTrue(attempt['artifactsExported'])
        self.assertEqual(host.read_json(Path(attempt['result']))['status'], 'cancelled')
        self.assertEqual(host.setup(self.args, self.state, self.environment), 0)

    def stop_after_monitor(self, *args, **kwargs):
        result = self.monitor(*args, **kwargs)
        host.publish_stop(args[3], args[4], requested=True)
        return result

    def test_cancel_after_export_refreshes_report_hash_and_can_retry(self):
        with patch.object(host, 'monitor_vm', side_effect=self.stop_after_monitor):
            self.assertEqual(host.setup(self.args, self.state, self.environment), 2)
        attempt = host.read_json(self.state / 'candidate.json')['safariActivationAttempt']
        self.assertTrue(attempt['artifactsExported'])
        self.assertEqual(host.read_json(Path(attempt['result']))['status'], 'cancelled')
        self.assertEqual(attempt['resultSHA256'], host.hash_regular_file(Path(attempt['result'])))
        self.assertEqual(host.setup(self.args, self.state, self.environment), 0)

    def test_cancel_after_export_recovers_a_failed_candidate_digest_write(self):
        candidate = self.state / 'candidate.json'
        write = host.atomic_json

        def interrupt(path, value):
            if path == candidate:
                attempt = value.get('safariActivationAttempt', {})
                if attempt.get('artifactsExported') and host.read_json(Path(attempt['result']))['status'] == 'cancelled':
                    raise OSError('interrupted cancellation write')
            write(path, value)

        with patch.object(host, 'monitor_vm', side_effect=self.stop_after_monitor), \
                patch.object(host, 'atomic_json', side_effect=interrupt), \
                self.assertRaisesRegex(OSError, 'interrupted cancellation write'):
            host.setup(self.args, self.state, self.environment)
        pending = host.read_json(candidate)['safariActivationAttempt']
        archived = Path(pending['result'])
        cancelled = archived.read_bytes()
        self.assertNotEqual(pending['resultSHA256'], host.hash_regular_file(archived))
        self.assertEqual(host.read_json(archived.with_name('guest-result-after-stop.json'))['status'], 'passed')
        host.reconcile_interrupted_operation(self.state)
        recovered = host.read_json(candidate)['safariActivationAttempt']
        self.assertEqual(archived.read_bytes(), cancelled)
        self.assertTrue(recovered['artifactsExported'])
        self.assertEqual(recovered['resultSHA256'], host.hash_regular_file(archived))
        self.assertFalse((self.state / 'active.json').exists())
        self.assertEqual((self.state / 'baseline.json').read_bytes(), self.original_record_bytes)
        self.assertEqual(host.setup(self.args, self.state, self.environment), 0)

    def test_cancel_during_promotion_preserves_completed_preparation_for_retry(self):
        write = host.atomic_json
        accepted_report = None
        def cancel_after_backup_journal(path, value):
            nonlocal accepted_report
            write(path, value)
            if path == self.state / 'candidate.json' and value.get('promotionPending', {}).get('backupRecordSHA256'):
                accepted_report = Path(value['safariPreparationResult']).read_bytes()
                raise KeyboardInterrupt

        with patch.object(host, 'atomic_json', side_effect=cancel_after_backup_journal):
            self.assertEqual(host.setup(self.args, self.state, self.environment), 2)
        pending = host.read_json(self.state / 'candidate.json')
        archived = Path(pending['safariPreparationResult'])
        self.assertEqual(archived.read_bytes(), accepted_report)
        self.assertEqual(host.read_json(archived)['status'], 'passed')
        self.assertEqual((self.state / 'baseline.json').read_bytes(), self.original_record_bytes)
        self.assertFalse((self.state / 'active.json').exists())
        self.assertEqual(host.setup(self.args, self.state, self.environment), 0)
        promoted = host.read_json(self.state / 'baseline.json')
        self.assertEqual(host.inherited_safari_preparation(self.state, promoted, 'wallet-test'),
                         {key: promoted[key] for key in ('safariPreparation', 'safariPreparationResult')})
        ordinary = host.parser().parse_args(['--vm', str(self.original), 'setup'])
        self.assertEqual(host.setup(ordinary, self.state, self.environment), 0)
        self.assertEqual(len(self.calls), 2)

    def test_cancel_after_promotion_preserves_completed_preparation(self):
        promote = host.finish_baseline_promotion
        def cancel_after_promotion(*args):
            promote(*args)
            raise KeyboardInterrupt

        with patch.object(host, 'finish_baseline_promotion', side_effect=cancel_after_promotion):
            self.assertEqual(host.setup(self.args, self.state, self.environment), 2)
        self.assertFalse((self.state / 'candidate.json').exists())
        promoted = host.read_json(self.state / 'baseline.json')
        self.assertEqual(host.read_json(Path(promoted['safariPreparationResult']))['status'], 'passed')
        ordinary = host.parser().parse_args(['--vm', str(self.original), 'setup'])
        self.assertEqual(host.setup(ordinary, self.state, self.environment), 0)
        self.assertEqual(len(self.calls), 2)

    def interrupt_preparation_process(self, after_promotion=False):
        run_id, exchange = host.new_exchange(self.state, 'setup')
        operation = {'runId': run_id, 'exchange': exchange, 'previousStops': [], 'monitorCalled': False}
        host.register_operation(self.state, self.state / 'candidate.vbvm', exchange, run_id, 'preparing')
        promote = host.finish_baseline_promotion
        def interrupt(*args):
            if after_promotion:
                promote(*args)
            raise OSError('fixture abrupt process exit')
        with patch.object(host, 'finish_baseline_promotion', side_effect=interrupt):
            with self.assertRaisesRegex(OSError, 'abrupt process exit'):
                host.prepare_setup(self.args, self.state, self.environment, operation)
        return operation['exchange'] / 'artifacts/result.json'

    def test_crash_reconciliation_preserves_pending_preparation_for_retry(self):
        archived = self.interrupt_preparation_process()
        original = archived.read_bytes()
        host.reconcile_interrupted_operation(self.state)
        self.assertEqual(archived.read_bytes(), original)
        self.assertFalse((self.state / 'active.json').exists())
        self.assertEqual((self.state / 'baseline.json').read_bytes(), self.original_record_bytes)
        self.assertEqual(host.setup(self.args, self.state, self.environment), 0)
        ordinary = host.parser().parse_args(['--vm', str(self.original), 'setup'])
        self.assertEqual(host.setup(ordinary, self.state, self.environment), 0)
        self.assertEqual(len(self.calls), 2)

    def interrupt_activation_export(self, stage, *, before_record=False):
        return self.interrupt_activation_write(
            lambda attempt: len(self.calls) == stage and attempt.get('artifactsExported'), before_record=before_record)

    def interrupt_activation_write(self, should_interrupt, *, before_record):
        run_id, exchange = host.new_exchange(self.state, 'setup')
        operation = {'runId': run_id, 'exchange': exchange, 'previousStops': [], 'monitorCalled': False}
        host.register_operation(self.state, self.state / 'candidate.vbvm', exchange, run_id, 'preparing')
        write = host.atomic_json

        def interrupt(path, value):
            if path == self.state / 'candidate.json' and should_interrupt(value.get('safariActivationAttempt', {})):
                if not before_record:
                    write(path, value)
                raise OSError('fixture abrupt process exit')
            write(path, value)

        with patch.object(host, 'atomic_json', side_effect=interrupt), self.assertRaisesRegex(OSError, 'abrupt process exit'):
            host.prepare_setup(self.args, self.state, self.environment, operation)
        return operation['exchange'] / 'artifacts/result.json'

    def test_crash_after_failed_safari_export_preserves_diagnostics_for_retry(self):
        self.failure = 'prepare'
        archived = self.interrupt_activation_export(2)
        accepted = archived.read_bytes()
        host.reconcile_interrupted_operation(self.state)
        self.assertEqual(archived.read_bytes(), accepted)
        self.assertEqual((self.state / 'baseline.json').read_bytes(), self.original_record_bytes)
        self.failure = None
        self.assertEqual(host.setup(self.args, self.state, self.environment), 0)
        self.assertEqual(len(self.calls), 4)

    def assert_reviewed_failure_survives_interrupted_cleanup(self, status, reason):
        with patch.object(host, 'clear_owned_operation', side_effect=OSError('interrupted cleanup')), \
                self.assertRaisesRegex(OSError, 'interrupted cleanup'):
            host.setup(self.args, self.state, self.environment)
        attempt = host.read_json(self.state / 'candidate.json')['safariActivationAttempt']
        archived = Path(attempt['result'])
        reviewed = archived.read_bytes()
        report = json.loads(reviewed)
        self.assertEqual((report['status'], report['reason']), (status, reason))
        self.assertEqual(attempt['resultSHA256'], host.hash_regular_file(archived))
        host.reconcile_interrupted_operation(self.state)
        self.assertEqual(archived.read_bytes(), reviewed)
        self.assertFalse((self.state / 'active.json').exists())
        self.assertEqual((self.state / 'baseline.json').read_bytes(), self.original_record_bytes)
        self.corrupt_receipt = False
        self.failure = None
        self.assertEqual(host.setup(self.args, self.state, self.environment), 0)

    def test_crash_after_host_rejects_safari_receipt_preserves_the_failure(self):
        self.corrupt_receipt = True
        self.assert_reviewed_failure_survives_interrupted_cleanup('failed', 'safari_preparation_receipt_invalid')

    def test_crash_after_host_rejects_guest_identity_preserves_the_failure(self):
        self.failure = 'identity'
        self.assert_reviewed_failure_survives_interrupted_cleanup(
            'blocked', 'safari_preparation_guest_validation_did_not_match_requested_setup')

    def interrupt_before_review_publication(self):
        self.failure = 'identity'
        with patch.object(host, 'finish_safari_review', side_effect=OSError('interrupted publication')), \
                self.assertRaisesRegex(OSError, 'interrupted publication'):
            host.setup(self.args, self.state, self.environment)
        active = host.read_json(self.state / 'active.json')
        exchange = Path(active['exchange'])
        self.assertEqual(host.hash_regular_file(exchange / 'safari-review.json'), active['pendingSafariReviewSHA256'])
        self.assertEqual(host.hash_regular_file(exchange / 'artifacts/result.json'), active['acceptedResultSHA256'])
        return exchange

    def test_reconciliation_publishes_the_pending_host_review(self):
        exchange = self.interrupt_before_review_publication()
        reviewed = (exchange / 'safari-review.json').read_bytes()
        host.reconcile_interrupted_operation(self.state)
        archived = exchange / 'artifacts/result.json'
        self.assertEqual(archived.read_bytes(), reviewed)
        self.assertEqual(host.read_json(archived)['status'], 'blocked')
        attempt = host.read_json(self.state / 'candidate.json')['safariActivationAttempt']
        self.assertEqual(attempt['resultSHA256'], host.hash_regular_file(archived))
        self.failure = None
        self.assertEqual(host.setup(self.args, self.state, self.environment), 0)

    def test_reconciliation_refuses_an_edited_pending_host_review(self):
        exchange = self.interrupt_before_review_publication()
        original = (exchange / 'artifacts/result.json').read_bytes()
        (exchange / 'safari-review.json').write_bytes(b'{}')
        with self.assertRaisesRegex(host.RunnerError, 'pending Safari review changed'):
            host.reconcile_interrupted_operation(self.state)
        self.assertEqual((exchange / 'artifacts/result.json').read_bytes(), original)
        self.assertTrue((self.state / 'active.json').exists())

    def test_crash_before_candidate_records_host_review_recovers_the_revised_report(self):
        self.corrupt_receipt = True

        def reviewed(attempt):
            if not attempt.get('resultSHA256'):
                return False
            path = Path(attempt['result'])
            report = host.read_json(path)
            return (report.get('status') == 'failed' and report.get('reason') == 'safari_preparation_receipt_invalid' and
                    host.hash_regular_file(path) == attempt['resultSHA256'])

        archived = self.interrupt_activation_write(reviewed, before_record=True)
        reviewed_bytes = archived.read_bytes()
        candidate = self.state / 'candidate.json'
        self.assertNotEqual(host.read_json(candidate)['safariActivationAttempt'].get('resultSHA256'),
                            host.hash_regular_file(archived))
        host.reconcile_interrupted_operation(self.state)
        self.assertEqual(archived.read_bytes(), reviewed_bytes)
        self.assertEqual(host.read_json(candidate)['safariActivationAttempt']['resultSHA256'],
                         host.hash_regular_file(archived))
        self.corrupt_receipt = False
        self.assertEqual(host.setup(self.args, self.state, self.environment), 0)

    def test_crash_after_native_export_never_promotes_without_safari_preparation(self):
        archived = self.interrupt_activation_export(1)
        accepted = archived.read_bytes()
        host.reconcile_interrupted_operation(self.state)
        self.assertEqual(archived.read_bytes(), accepted)
        self.assertEqual((self.state / 'baseline.json').read_bytes(), self.original_record_bytes)
        self.assertEqual(host.setup(self.args, self.state, self.environment), 0)
        self.assertEqual(len(self.calls), 3)

    def test_crash_between_monitor_acceptance_and_attempt_update_recovers_the_export(self):
        archived = self.interrupt_activation_export(1, before_record=True)
        accepted = host.hash_regular_file(archived)
        host.reconcile_interrupted_operation(self.state)
        attempt = host.read_json(self.state / 'candidate.json')['safariActivationAttempt']
        self.assertTrue(attempt['artifactsExported'])
        self.assertEqual(attempt['resultSHA256'], accepted)
        self.assertEqual(host.hash_regular_file(archived), accepted)
        self.assertEqual(host.setup(self.args, self.state, self.environment), 0)

    def test_failed_attempt_write_retains_active_export_until_reconciliation(self):
        write = host.atomic_json

        def reject_update(path, value):
            if path == self.state / 'candidate.json' and value.get('safariActivationAttempt', {}).get('artifactsExported'):
                raise OSError('fixture write failed')
            write(path, value)

        with patch.object(host, 'atomic_json', side_effect=reject_update), self.assertRaisesRegex(OSError, 'write failed'):
            host.setup(self.args, self.state, self.environment)
        active = host.read_json(self.state / 'active.json')
        host.reconcile_interrupted_operation(self.state)
        attempt = host.read_json(self.state / 'candidate.json')['safariActivationAttempt']
        self.assertEqual(attempt['resultSHA256'], active['acceptedResultSHA256'])
        self.assertEqual(host.setup(self.args, self.state, self.environment), 0)

    def test_crash_recovery_does_not_accept_an_edited_export(self):
        archived = self.interrupt_activation_export(1, before_record=True)
        host.atomic_json(archived, {**host.read_json(archived), 'status': 'failed'})
        unlink = Path.unlink

        def interrupt_cleanup(path, *args, **kwargs):
            if path == self.state / 'active.json':
                raise OSError('interrupted cleanup')
            unlink(path, *args, **kwargs)

        with patch.object(Path, 'unlink', new=interrupt_cleanup), self.assertRaisesRegex(OSError, 'interrupted cleanup'):
            host.reconcile_interrupted_operation(self.state)
        host.reconcile_interrupted_operation(self.state)
        attempt = host.read_json(self.state / 'candidate.json')['safariActivationAttempt']
        self.assertFalse(attempt['artifactsExported'])
        with self.assertRaisesRegex(host.RunnerError, 'uncollected or unverified'):
            host.setup(self.args, self.state, self.environment)

    def test_crash_reconciliation_preserves_just_promoted_preparation(self):
        archived = self.interrupt_preparation_process(after_promotion=True)
        original = archived.read_bytes()
        host.reconcile_interrupted_operation(self.state)
        self.assertEqual(archived.read_bytes(), original)
        self.assertFalse((self.state / 'active.json').exists())
        ordinary = host.parser().parse_args(['--vm', str(self.original), 'setup'])
        self.assertEqual(host.setup(ordinary, self.state, self.environment), 0)
        self.assertEqual(len(self.calls), 2)

    def test_crash_reconciliation_does_not_preserve_unaccepted_preparation(self):
        archived = self.interrupt_preparation_process()
        active = host.read_json(self.state / 'active.json')
        active.pop('acceptedResultSHA256')
        host.atomic_json(self.state / 'active.json', active)
        host.reconcile_interrupted_operation(self.state)
        self.assertEqual(host.read_json(archived)['status'], 'blocked')
        with self.assertRaisesRegex(host.RunnerError, 'does not match'):
            host.setup(self.args, self.state, self.environment)

    def test_pending_safari_promotion_rejects_failed_and_cancelled_reports(self):
        with patch.object(host, 'finish_baseline_promotion', side_effect=OSError('fixture interruption')):
            with self.assertRaisesRegex(OSError, 'fixture interruption'):
                host.setup(self.args, self.state, self.environment)
        pending_bytes = (self.state / 'candidate.json').read_bytes()
        pending = host.read_json(self.state / 'candidate.json')
        archived = Path(pending['safariPreparationResult'])
        report = host.read_json(archived)
        ordinary = host.parser().parse_args(['--vm', str(self.original), 'setup'])
        for status in ('failed', 'cancelled'):
            for args in (self.args, ordinary):
                with self.subTest(status=status, safari_activation=args.safari_activation):
                    host.atomic_json(archived, {**report, 'status': status})
                    with patch.object(host, 'finish_baseline_promotion', side_effect=AssertionError('Invalid evidence must not promote')):
                        with self.assertRaisesRegex(host.RunnerError, 'does not match'):
                            host.setup(args, self.state, self.environment)
                    self.assertEqual((self.state / 'baseline.json').read_bytes(), self.original_record_bytes)
                    self.assertEqual((self.state / 'candidate.json').read_bytes(), pending_bytes)
        self.assertEqual(len(self.calls), 2)

    def test_cancel_after_uncollected_report_preserves_the_candidate(self):
        self.exported = False
        with patch.object(host, 'monitor_vm', side_effect=self.stop_after_monitor):
            self.assertEqual(host.setup(self.args, self.state, self.environment), 2)
        with self.assertRaisesRegex(host.RunnerError, 'uncollected or unverified'):
            host.setup(self.args, self.state, self.environment)
        self.assertEqual(len(self.calls), 1)

    def test_uncertain_diagnostics_preserve_the_failed_candidate(self):
        self.failure = 'prepare'
        self.exported = False
        self.assertEqual(host.setup(self.args, self.state, self.environment), 2)
        with self.assertRaisesRegex(host.RunnerError, 'uncollected or unverified'):
            host.setup(self.args, self.state, self.environment)
        self.assertEqual(len(self.calls), 2)
        self.assertEqual((self.state / 'baseline.json').read_bytes(), self.original_record_bytes)

    def test_ordinary_setup_cannot_reuse_an_incomplete_safari_candidate(self):
        self.failure = 'prepare'
        self.exported = False
        self.assertEqual(host.setup(self.args, self.state, self.environment), 2)
        candidate = self.state / 'candidate.json'
        pending = candidate.read_bytes()
        ordinary = host.parser().parse_args(['--vm', str(self.original), 'setup'])
        with patch.object(host, 'configure_build_storage', side_effect=AssertionError('Candidate was reused')):
            with self.assertRaisesRegex(host.RunnerError, 'unfinished Safari activation'):
                host.setup(ordinary, self.state, self.environment)
        self.assertEqual(candidate.read_bytes(), pending)
        self.assertEqual((self.state / 'baseline.json').read_bytes(), self.original_record_bytes)
        self.assertEqual(len(self.calls), 2)

    def stage_after_bootstrap_change(self):
        ordinary = host.parser().parse_args(['--vm', str(self.original), 'setup', '--stage-only'])
        with patch.object(host, 'bootstrap_source_digest', return_value='c' * 64), \
                patch.object(host, 'configure_build_storage', return_value=False), \
                patch.object(host, 'configure_guest_hardware'), \
                patch.object(host, 'stage_provisioning', return_value={'consoleUser': 'wallet-test'}) as provision:
            with self.assertRaisesRegex(host.RunnerError, 'ordinary setup first'):
                host.setup(self.args, self.state, self.environment)
            self.assertEqual(host.setup(ordinary, self.state, self.environment), 2)
        provision.assert_called_once()
        self.assertEqual((self.state / 'baseline.json').read_bytes(), self.original_record_bytes)
        self.assertEqual((self.state / 'candidate.vbvm/Disk.img').read_bytes(), b'original-baseline')
        self.assertNotIn('safariActivationSource', host.read_json(self.state / 'candidate.json'))

    def test_changed_bootstrap_preserves_collected_safari_candidate_and_stages_a_clean_clone(self):
        self.failure = 'prepare'
        self.assertEqual(host.setup(self.args, self.state, self.environment), 2)
        candidate = self.state / 'candidate.vbvm'
        (candidate / 'failed-attempt-only').touch()
        pending = (self.state / 'candidate.json').read_bytes()
        attempt = json.loads(pending)['safariActivationAttempt']
        self.stage_after_bootstrap_change()
        backup, = self.state.glob('retained-safari-*.vbvm')
        self.assertTrue((backup / 'failed-attempt-only').exists())
        self.assertEqual(backup.with_suffix('.json').read_bytes(), pending)
        self.assertEqual(host.hash_regular_file(Path(attempt['result'])), attempt['resultSHA256'])
        self.assertFalse((candidate / 'failed-attempt-only').exists())

    def test_ordinary_setup_resumes_interrupted_safari_backup(self):
        self.failure = 'native'
        self.assertEqual(host.setup(self.args, self.state, self.environment), 2)
        candidate = self.state / 'candidate.vbvm'
        original = (self.state / 'candidate.json').read_bytes()
        ordinary = host.parser().parse_args(['--vm', str(self.original), 'setup'])
        rename = Path.rename

        def interrupt(path, destination):
            rename(path, destination)
            if path == candidate:
                raise KeyboardInterrupt

        with patch.object(Path, 'rename', new=interrupt):
            self.assertEqual(host.setup(ordinary, self.state, self.environment), 2)
        self.assertFalse(candidate.exists())
        self.assertEqual(host.setup(ordinary, self.state, self.environment), 0)
        backup, = self.state.glob('retained-safari-*.vbvm')
        self.assertEqual(backup.with_suffix('.json').read_bytes(), original)
        self.assertFalse((self.state / 'candidate.json').exists())
        self.assertEqual((self.state / 'baseline.json').read_bytes(), self.original_record_bytes)

    def test_ordinary_setup_does_not_move_unverified_safari_candidates(self):
        self.failure = 'prepare'
        self.assertEqual(host.setup(self.args, self.state, self.environment), 2)
        path = self.state / 'candidate.json'
        record = host.read_json(path)
        ordinary = host.parser().parse_args(['--vm', str(self.original), 'setup'])
        for change in ({'safariActivationFileID': [0, 0]}, {'safariActivationSource': {}},
                       {'safariActivationAttempt': {**record['safariActivationAttempt'], 'resultSHA256': '0' * 64}}):
            with self.subTest(change=change):
                host.atomic_json(path, {**record, **change})
                with self.assertRaisesRegex(host.RunnerError, 'unfinished Safari activation'):
                    host.setup(ordinary, self.state, self.environment)
                self.assertTrue((self.state / 'candidate.vbvm').is_dir())
                self.assertEqual(host.read_json(path), {**record, **change})
                self.assertFalse(list(self.state.glob('retained-safari-*')))

    def test_activation_requires_interactive_current_baseline_and_no_provisioning_inputs(self):
        self.args.interactive = False
        with self.assertRaisesRegex(host.RunnerError, 'requires --interactive'):
            host.setup(self.args, self.state, self.environment)
        self.args.interactive = True
        self.args.provision_config = self.state / 'input.json'
        with self.assertRaisesRegex(host.RunnerError, 'no provisioning inputs'):
            host.setup(self.args, self.state, self.environment)
        self.args.provision_config = None
        changed = copy.deepcopy(self.baseline_record)
        changed['bootstrapSourceDigest'] = 'old'
        host.atomic_json(self.state / 'baseline.json', changed)
        with self.assertRaisesRegex(host.RunnerError, 'ordinary setup first'):
            host.setup(self.args, self.state, self.environment)
        self.assertEqual(self.calls, [])
        self.assertFalse((self.state / 'candidate.vbvm').exists())

    def test_prepared_reference_is_added_only_to_selected_local_macos_runtime_jobs(self):
        reference = {'preparationRunID': 'setup-prepared-fixture', 'receiptSHA256': 'f' * 64}
        record = {'safariPreparation': reference}
        macos = {'stages': [{'nativeAudit': {'kind': 'safari', 'platform': 'macos'}}]}
        self.assertEqual(host.prepared_safari_for_job(record, {'payload': {}}, macos), reference)
        for plan in [{'stages': []}, {'stages': [{'id': 'build-safari.macos.debug'}]},
                     {'stages': [{'nativeAudit': {'kind': 'safari', 'platform': 'ios'}}]},
                     {'stages': [{'nativeAudit': {'kind': 'full', 'platform': 'macos'}}]}]:
            self.assertIsNone(host.prepared_safari_for_job(record, {'payload': {}}, plan))
        self.assertIsNone(host.prepared_safari_for_job(record, {'payload': {'signing': 'apple'}}, macos))
        with self.assertRaisesRegex(host.RunnerError, 'omit --interactive-safari'):
            host.prepared_safari_for_job(record, {'payload': {'interactiveSafari': True}}, macos)

    def test_verified_safari_seed_can_be_inherited_across_environment_changes(self):
        self.assertEqual(host.setup(self.args, self.state, self.environment), 0)
        record = host.read_json(self.state / 'baseline.json')
        record['environment'] = {'xcode': {'version': '27.0', 'buildVersion': 'old-build'}}
        inherited = host.inherited_safari_preparation(self.state, record, 'wallet-test')
        self.assertEqual(inherited, {key: record[key] for key in ('safariPreparation', 'safariPreparationResult')})
        self.assertNotIn('verifiedAt', inherited)
        self.assertNotIn('bootstrapTools', inherited)

    def test_safari_inheritance_rejects_changed_identity_or_missing_evidence(self):
        self.assertEqual(host.setup(self.args, self.state, self.environment), 0)
        original = host.read_json(self.state / 'baseline.json')
        changed_records = [
            {**original, 'vmId': 'another-vm'},
            {**original, 'consoleUser': 'another-user'},
            {**original, 'safariPreparation': {**original['safariPreparation'], 'receiptSHA256': '0' * 64}},
            {key: value for key, value in original.items() if key != 'safariPreparationResult'},
            {key: value for key, value in original.items() if key != 'safariPreparation'},
        ]
        for record in changed_records:
            with self.subTest(record=record), self.assertRaises(host.RunnerError):
                host.inherited_safari_preparation(self.state, record, 'wallet-test')
        with self.assertRaisesRegex(host.RunnerError, 'another guest account'):
            host.inherited_safari_preparation(self.state, original, 'another-user')
        archived = Path(original['safariPreparationResult'])
        evidence = archived.parent / 'prepare-safari.macos.debug.safari-preparation.json'
        evidence.write_text('{}')
        with self.assertRaisesRegex(host.RunnerError, 'guest-audited artifact'):
            host.inherited_safari_preparation(self.state, original, 'wallet-test')

    def test_safari_inheritance_rejects_unowned_archives_and_failed_reports(self):
        self.assertEqual(host.setup(self.args, self.state, self.environment), 0)
        record = host.read_json(self.state / 'baseline.json')
        archived = Path(record['safariPreparationResult'])
        outside = self.state / 'outside/artifacts/result.json'
        outside.parent.mkdir(parents=True)
        shutil.copyfile(archived, outside)
        linked = archived.parent / 'linked-result.json'
        linked.symlink_to(archived)
        for path in (outside, linked, Path('relative/artifacts/result.json')):
            with self.subTest(path=path), self.assertRaisesRegex(host.RunnerError, 'runner-owned results'):
                host.inherited_safari_preparation(self.state, {**record, 'safariPreparationResult': str(path)}, 'wallet-test')
        report = host.read_json(archived)
        report['status'] = 'failed'
        host.atomic_json(archived, report)
        with self.assertRaisesRegex(host.RunnerError, 'does not match'):
            host.inherited_safari_preparation(self.state, record, 'wallet-test')

    def test_ordinary_setup_rejects_a_prepared_account_change_before_cloning(self):
        self.assertEqual(host.setup(self.args, self.state, self.environment), 0)
        baseline_bytes = (self.state / 'baseline.json').read_bytes()
        args = host.parser().parse_args(['--vm', str(self.original), 'setup', '--guest-user', 'another-user'])
        with patch.object(host, 'clone_vm', side_effect=AssertionError('Do not clone an incompatible Safari seed')):
            with self.assertRaisesRegex(host.RunnerError, 'another guest account'):
                host.setup(args, self.state, self.environment)
        self.assertEqual((self.state / 'baseline.json').read_bytes(), baseline_bytes)
        self.assertFalse((self.state / 'candidate.json').exists())

    def test_unchanged_ordinary_setup_still_validates_the_prepared_receipt(self):
        self.assertEqual(host.setup(self.args, self.state, self.environment), 0)
        record = host.read_json(self.state / 'baseline.json')
        record['safariPreparation']['receiptSHA256'] = '0' * 64
        host.atomic_json(self.state / 'baseline.json', record)
        args = host.parser().parse_args(['--vm', str(self.original), 'setup'])
        with self.assertRaisesRegex(host.RunnerError, 'does not match'):
            host.setup(args, self.state, self.environment)
        self.assertFalse((self.state / 'candidate.json').exists())


if __name__ == '__main__':
    unittest.main()
