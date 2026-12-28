import hashlib
import importlib.util
from contextlib import contextmanager
import io
import itertools
import json
from pathlib import Path
import shlex
import shutil
import signal
import subprocess
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch


spec = importlib.util.spec_from_file_location('planned_inventory_host', Path(__file__).resolve().parents[1] / 'host.py')
host = importlib.util.module_from_spec(spec)
spec.loader.exec_module(host)


class RunSnapshotBindingTests(unittest.TestCase):
    sources = ('VMGuestAgent.swift', 'guest_runner', 'guest_bootstrap.mjs', 'provision_guest.sh',
               'provision_guest.mjs', 'runtime_verification.mjs', 'environment.json')
    harness = ('guest.mjs', 'test_manifest.mjs', 'result_audit.mjs', 'test_policy.mjs', 'test_discovery.mjs', 'test_products.mjs')

    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.repository = self.root / 'repository'
        self.tools = self.repository / 'Scripts/vm'
        self.tools.mkdir(parents=True)
        for name in (*self.sources, *self.harness, 'plan_manifest.mjs', 'verify_discovery.mjs'):
            shutil.copyfile(host.TOOLS / name, self.tools / name)
        mutations = self.tools.parent / 'security_mutations'
        mutations.mkdir()
        for name in ('products.mjs', 'manifest.json'):
            shutil.copyfile(host.TOOLS.parent / 'security_mutations' / name, mutations / name)
        identity = self.tools.parent / 'approval_lifecycle/source_identity.mjs'
        identity.parent.mkdir()
        shutil.copyfile(host.TOOLS.parent / 'approval_lifecycle/source_identity.mjs', identity)
        scenarios = self.tools.parent / 'safari/scenarios.mjs'
        scenarios.parent.mkdir()
        shutil.copyfile(host.TOOLS.parent / 'safari/scenarios.mjs', scenarios)
        shutil.copyfile(host.TOOLS.parent / 'safari/synchronization.mjs', scenarios.with_name('synchronization.mjs'))
        upgrade_contract = self.tools.parent / 'wallet_upgrade/contract.mjs'
        upgrade_contract.parent.mkdir()
        shutil.copyfile(host.TOOLS.parent / 'wallet_upgrade/contract.mjs', upgrade_contract)
        for arguments in (('init', '-q'), ('config', 'user.email', 'fixture@example.invalid'),
                          ('config', 'user.name', 'Fixture'), ('add', '.'), ('commit', '-qm', 'fixture')):
            subprocess.run(['git', '-C', str(self.repository), *arguments], check=True, capture_output=True)
        self.state = self.root / 'state'
        self.state.mkdir()
        binaries = self.root / 'binaries'
        binaries.mkdir()
        (binaries / 'VMGuestAgent').write_bytes(b'fixture compiled agent')
        self.args = host.parser().parse_args(['--vm', str(self.root / 'original.vbvm'), 'run', '--stage', 'worker'])
        self.environment = host.read_json(self.tools / 'environment.json')
        for name, value in (('ROOT', self.repository), ('TOOLS', self.tools)):
            patcher = patch.object(host, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)
        host.atomic_json(self.state / 'baseline.json', {'vmId': 'fixture-vm', 'sourceVM': str(self.args.vm), 'macos': {'version': '27.0.1', 'buildVersion': '26A434'},
            'consoleUser': 'wallet-test', 'guestAccessID': '11111111-2222-4333-8444-555555555555',
            'verifiedAt': 'fixture', 'verificationSigningMode': 'local',
            'environment': self.environment, 'bootstrapSourceDigest': host.bootstrap_source_digest(),
            'bootstrapTools': host.bootstrap_tool_hashes(binaries)})
        for name, options in (
                ('validate_prepared_vm', {}), ('check_capacity', {}), ('build_tools', {'return_value': binaries}),
                ('prepared_guest_hook', {'return_value': None}), ('ensure_disk_idle', {}),
                ('clone_vm', {'side_effect': lambda source, destination: destination.mkdir()}),
                ('monitor_vm', {'side_effect': self.complete_run})):
            patcher = patch.object(host, name, **options)
            setattr(self, name, patcher.start())
            self.addCleanup(patcher.stop)
        output = patch('sys.stdout', new=io.StringIO())
        output.start()
        self.addCleanup(output.stop)

    def complete_run(self, args, state, vm, exchange, run_id, *rest, **options):
        result = {'runId': run_id, 'status': 'passed', 'finishedAt': 'fixture completion',
                  'preflight': {'macos': {'expected': {'version': '27.0.1', 'buildVersion': '26A434'}, 'actual': {'version': '27.0.1', 'buildVersion': '26A434'}, 'available': True}}}
        host.atomic_json(exchange / 'artifacts/result.json', result)
        host.register_operation(state, vm, exchange, run_id, 'starting')
        active = host.read_json(state / 'active.json')
        active.update({'artifactsExported': True,
                       'acceptedResultSHA256': host.hash_regular_file(exchange / 'artifacts/result.json')})
        host.atomic_json(state / 'active.json', active)
        return result

    def test_interactive_safari_mode_is_bound_to_the_captured_job_and_plan(self):
        self.args.stage = ['safari']
        self.args.only_testing = ['Safari UI Tests macOS/SafariLifecycleTests/testInstallAndNativeRoundtrip']
        self.args.configuration = 'Debug'
        self.args.interactive_safari = True
        self.assertEqual(host.run_tests(self.args, self.state, self.environment), 0)
        call = self.monitor_vm.call_args
        exchange = call.args[3]
        job = host.read_json(exchange / 'job.json')
        plan = host.read_json(exchange / 'artifacts/planned-result.json')
        self.assertTrue(job['payload']['interactiveSafari'])
        stages = [stage for stage in plan['stages'] if stage.get('nativeAudit', {}).get('kind') == 'safari']
        self.assertEqual(len(stages), 1)
        self.assertEqual(stages[0]['nativeAudit']['activationMode'], 'interactive')
        self.assertEqual(call.args[2], self.state / 'runs' / (job['runId'] + '.vbvm'))

    def test_prepared_baseline_keeps_unqualified_ios_only_safari_selections_valid(self):
        record = host.read_json(self.state / 'baseline.json')
        reference = {'preparationRunID': 'setup-prepared-fixture', 'receiptSHA256': 'f' * 64}
        host.atomic_json(self.state / 'baseline.json', {**record, 'safariPreparation': reference})
        self.args.stage = ['safari']
        self.args.configuration = 'Release'
        for selectors in (
                ['SafariLifecycleTests/testPopupExecutionCheckpointRecovery'],
                ['SafariLifecycleTests/testPopupDismissalAndRecovery',
                 'Safari UI Tests iOS/SafariLifecycleTests/testInstallAndNativeRoundtrip']):
            with self.subTest(selectors=selectors):
                self.args.only_testing = selectors
                self.assertEqual(host.run_tests(self.args, self.state, self.environment), 0)
                exchange = self.monitor_vm.call_args.args[3]
                job = host.read_json(exchange / 'job.json')
                plan = host.read_json(exchange / 'artifacts/planned-result.json')
                self.assertNotIn('preparedSafari', job['payload'])
                self.assertEqual([stage['id'] for stage in plan['stages']], [
                    'provider.install', 'protocol.check', 'pins.check', 'build-safari.ios.release', 'safari.ios.release'])
                self.assertEqual(plan['jobSHA256'], host.hash_regular_file(exchange / 'job.json'))

    def test_prepared_baseline_rebinds_the_final_plan_when_macos_runtime_is_selected(self):
        record = host.read_json(self.state / 'baseline.json')
        reference = {'preparationRunID': 'setup-prepared-fixture', 'receiptSHA256': 'f' * 64}
        host.atomic_json(self.state / 'baseline.json', {**record, 'safariPreparation': reference})
        self.args.stage = ['safari']
        self.args.configuration = 'Debug'
        self.args.only_testing = ['SafariLifecycleTests/testInstallAndNativeRoundtrip']
        self.assertEqual(host.run_tests(self.args, self.state, self.environment), 0)
        exchange = self.monitor_vm.call_args.args[3]
        job = host.read_json(exchange / 'job.json')
        plan = host.read_json(exchange / 'artifacts/planned-result.json')
        self.assertEqual(job['payload']['preparedSafari'], reference)
        self.assertEqual(plan['selection']['preparedSafari'], reference)
        self.assertEqual(plan['jobSHA256'], host.hash_regular_file(exchange / 'job.json'))
        stages = [stage for stage in plan['stages'] if stage.get('nativeAudit', {}).get('kind') == 'safari']
        self.assertEqual(len(stages), 2)
        for stage in stages:
            audit = stage['nativeAudit']
            if audit['platform'] == 'macos':
                self.assertEqual(audit['activationMode'], 'prepared')
                self.assertEqual(audit['preparation'], reference)
            else:
                self.assertEqual(audit['activationMode'], 'automatic')
                self.assertNotIn('preparation', audit)

    def test_runner_edits_captured_during_snapshot_block_before_clone_or_boot(self):
        snapshot = host.snapshot_source
        for name in self.sources:
            with self.subTest(source=name):
                path = self.tools / name
                original = path.read_bytes()
                exchanges = []
                def snapshot_after_edit(repository, exchange, state_directory):
                    exchanges.append(exchange)
                    path.write_bytes(original + b'\nfixture source edit\n')
                    return snapshot(repository, exchange, state_directory)
                try:
                    with patch.object(host, 'snapshot_source', side_effect=snapshot_after_edit):
                        self.assertEqual(host.run_tests(self.args, self.state, self.environment), 1)
                    report = host.read_json(exchanges[0] / 'artifacts/result.json')
                    self.assertEqual(report['reason'], 'host_preparation_failed')
                    self.assertIn('snapshotted guest bootstrap/environment', report['hostTermination']['error'])
                    self.clone_vm.assert_not_called()
                    self.monitor_vm.assert_not_called()
                    self.assertFalse((self.state / 'active.json').exists())
                finally:
                    path.write_bytes(original)

    def test_missing_bootstrap_identity_requires_setup_before_snapshot_or_clone(self):
        record = host.read_json(self.state / 'baseline.json')
        record.pop('bootstrapSourceDigest')
        host.atomic_json(self.state / 'baseline.json', record)
        with patch.object(host, 'snapshot_source') as snapshot:
            with self.assertRaisesRegex(host.RunnerError, 'Re-run setup'):
                host.run_tests(self.args, self.state, self.environment)
        snapshot.assert_not_called()
        self.clone_vm.assert_not_called()
        self.monitor_vm.assert_not_called()

    def test_approval_replay_uses_exported_host_path_and_failing_configuration(self):
        self.args.stage = ['approval']
        self.args.xcode = self.root / "Runner's Xcode.app"
        self.assertEqual(host.run_tests(self.args, self.state, self.environment), 0)
        exchange = self.monitor_vm.call_args.args[3]
        for stage, configuration in [('approval.release', 'Release'), ('approval.soak-debug', 'Debug'),
                                     ('approval.systematic-release', 'Release')]:
            with self.subTest(stage=stage):
                replay = exchange / 'artifacts/failures' / stage / "runner's export/replay.json"
                replay.parent.mkdir(parents=True)
                replay.write_text('{"scenario":{}}')
                with patch('sys.stdout', new=io.StringIO()) as output:
                    host.print_failure_replays(self.state, exchange)
                label, runner, *arguments = shlex.split(output.getvalue())
                self.assertEqual((label, runner), ('Replay:', 'Scripts/test_vm.sh'))
                parsed = host.parser().parse_args(arguments)
                self.assertEqual(parsed.vm, self.args.vm)
                self.assertEqual(parsed.xcode, self.args.xcode)
                self.assertFalse(parsed.candidate)
                self.assertEqual(parsed.state_dir, self.state)
                self.assertEqual(parsed.stage, ['approval'])
                self.assertEqual(parsed.configuration, configuration)
                self.assertEqual(parsed.approval_arg, ['--replay', str(replay)])
                replay.unlink()

    def test_wire_failure_command_replays_exported_bytes_using_the_original_vm(self):
        self.args.stage = ['fuzz']
        self.args.xcode = self.root / "Runner's Xcode.app"
        self.assertEqual(host.run_tests(self.args, self.state, self.environment), 0)
        original = self.monitor_vm.call_args.args[3]
        for recovered in (None, self.state / 'results/recovery-example/recovered'):
            with self.subTest(recovered=recovered):
                replay = (recovered or original) / "artifacts/failures/fuzz.default/seed-42-case-1-abc/replay.json"
                replay.parent.mkdir(parents=True)
                replay.write_text('[{"type":"RequestID","json":" -0 ","expectedValid":false}]')
                with replay.with_name('failure.json').open('wb') as diagnostic:
                    diagnostic.truncate(20 * 1024 ** 2)
                with patch('sys.stdout', new=io.StringIO()) as output, patch('sys.stderr', new=io.StringIO()) as warnings:
                    host.print_failure_replays(self.state, original, recovered=recovered)
                self.assertEqual(warnings.getvalue(), '')
                line, = output.getvalue().splitlines()
                label, runner, *arguments = shlex.split(line)
                self.assertEqual((label, runner), ('Replay:', 'Scripts/test_vm.sh'))
                parsed = host.parser().parse_args(arguments)
                self.assertEqual(parsed.vm, self.args.vm)
                self.assertEqual(parsed.xcode, self.args.xcode)
                self.assertEqual(parsed.state_dir, self.state)
                self.assertEqual(parsed.wire_fuzz_replay, replay)
                self.assertEqual(parsed.stage, ['fuzz'])
                self.assertEqual(host.run_tests(parsed, self.state, self.environment), 0)
                exchange = self.monitor_vm.call_args.args[3]
                self.assertEqual((exchange / 'inputs/wire-fuzz-replay.json').read_bytes(), replay.read_bytes())
                plan = host.read_json(exchange / 'artifacts/planned-result.json')
                self.assertEqual([stage['id'] for stage in plan['stages']], ['protocol.check', 'fuzz.replay'])
                self.assertEqual(plan['selection']['wireFuzzReplay'], {
                    'path': '/Volumes/BigWalletBuild/Exchange/inputs/wire-fuzz-replay.json',
                    'sha256': hashlib.sha256(replay.read_bytes()).hexdigest()})

    def test_approval_replay_preserves_effective_timeout_and_minimization_options(self):
        previous = self.root / 'previous.json'
        previous.write_text('{"scenario":{}}')
        self.args.stage = ['approval']
        self.args.approval_arg = ['--replay', str(previous), '--timeout-ms', '8000', '--no-minimize',
                                  '--seed', '42', '--timeout-ms', '0x1388', '--no-minimize']
        self.assertEqual(host.run_tests(self.args, self.state, self.environment), 0)
        original = self.monitor_vm.call_args.args[3]
        for recovered in (None, self.state / 'results/recovery-example/recovered'):
            with self.subTest(recovered=recovered):
                replay = (recovered or original) / 'artifacts/failures/approval.debug/popup-case/replay.json'
                replay.parent.mkdir(parents=True)
                replay.write_text('{"scenario":{}}')
                with patch('sys.stdout', new=io.StringIO()) as output:
                    host.print_failure_replays(self.state, original, recovered=recovered)
                parsed = host.parser().parse_args(shlex.split(output.getvalue())[2:])
                self.assertEqual(parsed.approval_arg, ['--replay', str(replay), '--timeout-ms', '0x1388', '--no-minimize'])

    def test_approval_replay_skips_invalid_artifacts_and_prints_remaining_commands(self):
        self.args.stage = ['approval']
        self.assertEqual(host.run_tests(self.args, self.state, self.environment), 0)
        original = self.monitor_vm.call_args.args[3]
        example = '{"scenario":{"note":"雪","value":"NaN"}}'
        invalid = {
            'incomplete': b'{"scenario":',
            'utf16': example.encode('utf-16'),
            'utf32': example.encode('utf-32'),
            'bom': example.encode('utf-8-sig'),
            'invalid-utf8': b'{"scenario":{"note":"\xff"}}',
            'nan': b'{"scenario":{"seed":NaN}}',
            'infinity': b'{"scenario":{"seed":Infinity}}',
            'negative-infinity': b'{"scenario":{"seed":-Infinity}}',
        }
        for recovered in (None, self.state / 'results/recovery-example/recovered'):
            with self.subTest(recovered=recovered):
                failures = (recovered or original) / 'artifacts/failures/approval.debug'
                for name, data in invalid.items():
                    path = failures / name / 'replay.json'
                    path.parent.mkdir(parents=True)
                    path.write_bytes(data)
                    with self.assertRaisesRegex(host.RunnerError, 'valid UTF-8 JSON'):
                        host.stage_approval_arguments(['--replay', str(path)], self.root)
                oversized = failures / 'oversized/replay.json'
                valid = failures / 'valid/replay.json'
                for path in (oversized, valid):
                    path.parent.mkdir(parents=True)
                with oversized.open('wb') as file:
                    file.truncate(16 * 1024 ** 2 + 1)
                valid.write_bytes(example.encode('utf-8'))
                with patch('sys.stdout', new=io.StringIO()) as output, patch('sys.stderr', new=io.StringIO()) as warnings:
                    host.print_failure_replays(self.state, original, recovered=recovered)
                line, = output.getvalue().splitlines()
                parsed = host.parser().parse_args(shlex.split(line)[2:])
                self.assertEqual(parsed.approval_arg, ['--replay', str(valid)])
                host.stage_approval_arguments(parsed.approval_arg, self.root)
                self.assertEqual((self.root / 'inputs/approval-replay.json').read_bytes(), valid.read_bytes())
                for name in invalid:
                    self.assertIn(f'{failures}/{name}/replay.json: Approval replay must contain valid UTF-8 JSON', warnings.getvalue())
                self.assertIn(f'{oversized}: Replay JSON exceeds 16 MiB', warnings.getvalue())

    def test_staged_approval_replays_exclude_the_entire_upgrade_state_from_source(self):
        outer = self.repository / 'VM state'
        upgrade_id = 'macos-upgrade-20261227T120000Z-0123abcd'
        staged = outer / 'upgrades' / upgrade_id / 'state'
        staged.mkdir(parents=True)
        record = host.read_json(self.state / 'baseline.json')
        host.atomic_json(staged / 'baseline.json', {**record, 'macosUpgradeID': upgrade_id})
        image = outer / 'baseline.vbvm/BuildData.img'
        image.parent.mkdir()
        with image.open('wb') as file:
            file.truncate(host.MAX_SNAPSHOT_BYTES + 1)
        sibling = self.repository / 'VM state notes.txt'
        sibling.write_text('keep this source file')

        self.args.stage = ['approval']
        self.args.state_dir = staged
        self.args.snapshot_state_root = outer
        self.assertEqual(host.run_tests(self.args, staged, self.environment), 0)
        original = self.monitor_vm.call_args.args[3]
        expected = host.read_json(original / 'snapshot-manifest.json')
        self.assertIn(sibling.name, {item['path'] for item in expected['files']})
        for recovered in (None, staged / 'results/recovery-example/recovered'):
            with self.subTest(recovered=recovered):
                replay = (recovered or original) / 'artifacts/failures/approval.release/popup-case/replay.json'
                replay.parent.mkdir(parents=True)
                replay.write_text('{"scenario":{}}')
                with patch('sys.stdout', new=io.StringIO()) as output:
                    host.print_failure_replays(staged, original, recovered=recovered)
                label, runner, *arguments = shlex.split(output.getvalue())
                self.assertEqual((label, runner), ('Replay:', 'Scripts/test_vm.sh'))
                parsed = host.parser().parse_args(arguments)
                self.assertEqual(parsed.state_dir, staged)
                self.assertEqual(parsed.approval_arg, ['--replay', str(replay)])
                self.assertEqual(host.run_tests(parsed, parsed.state_dir, self.environment), 0)
                exchange = self.monitor_vm.call_args.args[3]
                self.assertEqual(host.read_json(exchange / 'snapshot-manifest.json'), expected)

    def test_upgrade_id_alone_does_not_expand_snapshot_exclusions(self):
        record = {'macosUpgradeID': 'macos-upgrade-20261227T120000Z-0123abcd'}
        other = self.state / 'upgrades/macos-upgrade-20261228T120000Z-0123abcd/state'
        for state in (self.state, other):
            with self.subTest(state=state):
                self.assertEqual(host.snapshot_state_root(self.args, state, record), state)

    def test_invalid_approval_replay_reports_failure_and_releases_preparing_record(self):
        replay = self.root / 'approval-replay.json'
        self.args.approval_arg = ['--replay', str(replay)]
        for contents in ('{"steps":', '{"steps":' + '[' * 2000 + '0' + ']' * 2000 + '}'):
            with self.subTest(contents=contents[:40]):
                replay.write_text(contents)
                self.assertEqual(host.run_tests(self.args, self.state, self.environment), 1)
                self.assertFalse((self.state / 'active.json').exists())
        reports = list((self.state / 'results').glob('*/artifacts/result.json'))
        self.assertEqual(len(reports), 2)
        for path in reports:
            report = host.read_json(path)
            self.assertEqual(report['reason'], 'host_preparation_failed')
            self.assertIn('Approval replay must contain valid UTF-8 JSON', report['hostTermination']['error'])
        self.clone_vm.assert_not_called()
        self.monitor_vm.assert_not_called()

    def test_harness_edits_reuse_the_baseline_and_are_captured_without_provisioning(self):
        baseline = host.read_json(self.state / 'baseline.json')
        snapshot = host.snapshot_source
        for name in self.harness:
            with self.subTest(source=name):
                path = self.tools / name
                original = path.read_bytes()
                changed = original + (b'\n ' if name.endswith('.json') else b'\nexport const fixtureHarnessRevision = "current snapshot";\n')
                exchanges = []
                def capture(repository, exchange, state_directory):
                    exchanges.append(exchange)
                    return snapshot(repository, exchange, state_directory)
                try:
                    path.write_bytes(changed)
                    self.assertEqual(host.bootstrap_source_digest(), baseline['bootstrapSourceDigest'])
                    with patch.object(host, 'snapshot_source', side_effect=capture), \
                            patch.object(host, 'stage_provisioning') as provisioning:
                        self.assertEqual(host.run_tests(self.args, self.state, self.environment), 0)
                    provisioning.assert_not_called()
                    self.assertEqual((exchanges[0] / 'source/Scripts/vm' / name).read_bytes(), changed)
                    self.assertEqual(host.read_json(self.state / 'baseline.json'), baseline)
                finally:
                    path.write_bytes(original)
        self.assertEqual(self.clone_vm.call_count, len(self.harness))
        self.assertEqual(self.monitor_vm.call_count, len(self.harness))

    def test_host_plan_uses_the_changed_snapshot_manifest_without_a_bootstrap_update(self):
        path = self.tools / 'test_manifest.mjs'
        original = path.read_text()
        path.write_text(original.replace('["check", "check", []]', '["current-check", "check", []]'))
        self.assertNotEqual(path.read_text(), original)
        exchanges = []
        snapshot = host.snapshot_source
        def capture(repository, exchange, state_directory):
            exchanges.append(exchange)
            return snapshot(repository, exchange, state_directory)
        with patch.object(host, 'snapshot_source', side_effect=capture), \
                patch.object(host, 'stage_provisioning') as provisioning:
            self.assertEqual(host.run_tests(self.args, self.state, self.environment), 0)
        provisioning.assert_not_called()
        plan = host.read_json(exchanges[0] / 'artifacts/planned-result.json')
        self.assertIn('worker.current-check', [stage['id'] for stage in plan['stages']])
        self.assertNotIn('worker.check', [stage['id'] for stage in plan['stages']])

    def test_final_verification_uses_only_the_hash_checked_snapshot_verifier(self):
        self.assertEqual(host.run_tests(self.args, self.state, self.environment), 0)
        exchange = self.monitor_vm.call_args.args[3]
        job = host.read_json(exchange / 'job.json')
        artifacts = exchange / 'artifacts'
        stages = host.stage_planned_result(exchange, job)['stages']
        report = {key: job[key] for key in ('kind', 'runId', 'vmId', 'profile', 'source')}
        report.update({'status': 'passed', 'finishedAt': 'fixture',
                       'stages': [{**stage, 'status': 'passed', 'log': stage['id'] + '.log'} for stage in stages]})
        (artifacts / 'resolved-plan.json').write_text(json.dumps(stages))
        for record in report['stages']:
            (artifacts / record['log']).touch()
        report['artifactFileSizes'] = {'resolved-plan.json': (artifacts / 'resolved-plan.json').stat().st_size,
                                       **{record['log']: 0 for record in report['stages']}}
        host.atomic_json(artifacts / 'result.json', report)

        live = self.tools / 'verify_discovery.mjs'
        live.write_text('throw new Error("Ran the edited checkout verifier");')
        verified = host.verify_run_result(exchange, job)
        self.assertEqual(verified['stages'], stages)
        expected_files = {'planned-result.json': (artifacts / 'planned-result.json').stat().st_size, **report['artifactFileSizes']}
        self.assertEqual(verified['artifacts'], {'files': expected_files, 'directories': {}})
        host.run_archive_identity(artifacts, verified['artifacts'])
        live.unlink()
        self.assertEqual(host.verify_run_result(exchange, job), verified)

        captured = exchange / 'source/Scripts/vm/verify_discovery.mjs'
        captured.write_text('process.stdout.write("[]");')
        with patch.object(host, 'manifest_node', side_effect=AssertionError('Launched Node with modified input')), \
                self.assertRaisesRegex(host.RunnerError, 'verify_discovery.mjs'):
            host.verify_run_result(exchange, job)

    def test_product_inventory_helper_is_bound_to_the_snapshot_before_planning(self):
        self.assertEqual(host.run_tests(self.args, self.state, self.environment), 0)
        exchange = self.monitor_vm.call_args.args[3]
        job = host.read_json(exchange / 'job.json')
        helper = exchange / 'source/Scripts/vm/test_products.mjs'
        helper.write_text('throw new Error("changed captured product inventory");')
        with patch.object(host, 'manifest_node', side_effect=AssertionError('Launched Node with modified input')), \
                self.assertRaisesRegex(host.RunnerError, 'test_products.mjs'):
            host.stage_planned_result(exchange, job)

    def test_malformed_parser_replay_finalizes_without_starting_or_retaining_an_operation(self):
        replay = self.root / 'bad-replay.json'
        replay.write_text('{not json')
        self.args.stage = ['parser-fuzz']
        self.args.parser_fuzz_replay = replay
        self.assertEqual(host.run_tests(self.args, self.state, self.environment), 1)
        self.clone_vm.assert_not_called()
        self.monitor_vm.assert_not_called()
        self.assertFalse((self.state / 'active.json').exists())
        results = list((self.state / 'results').glob('*/artifacts/result.json'))
        self.assertEqual(len(results), 1)
        report = host.read_json(results[0])
        self.assertEqual(report['reason'], 'host_preparation_failed')
        self.assertIn('valid UTF-8 JSON', report['hostTermination']['error'])

    def test_overdeep_parser_replay_finalizes_without_retaining_an_operation(self):
        replay = self.root / 'deep-replay.json'
        replay.write_text('{"nested":' + '[' * 2000 + '0' + ']' * 2000 + '}')
        self.args.stage = ['parser-fuzz']
        self.args.parser_fuzz_replay = replay
        self.assertEqual(host.run_tests(self.args, self.state, self.environment), 1)
        self.clone_vm.assert_not_called()
        self.monitor_vm.assert_not_called()
        self.assertFalse((self.state / 'active.json').exists())
        results = list((self.state / 'results').glob('*/artifacts/result.json'))
        self.assertEqual(len(results), 1)
        report = host.read_json(results[0])
        self.assertEqual(report['reason'], 'host_preparation_failed')
        self.assertIn('decoder limits', report['hostTermination']['error'])

    def test_new_snapshot_option_changes_the_plan_without_reprovisioning(self):
        baseline = host.read_json(self.state / 'baseline.json')
        path = self.tools / 'test_manifest.mjs'
        original = path.read_text()
        changed = original.replace(
            'const optionNames = new Set([',
            'const optionNames = new Set(["fixtureOption", '
        ).replace('["check", "check", []]', '[options.fixtureOption ? "option-check" : "check", "check", []]')
        self.assertNotEqual(changed, original)
        path.write_text(changed)
        self.assertEqual(host.bootstrap_source_digest(), baseline['bootstrapSourceDigest'])
        stage_plan = host.stage_planned_result
        exchanges = []

        def plan_with_new_option(exchange, job, run_args):
            job['payload']['fixtureOption'] = True
            host.atomic_json(exchange / 'job.json', job)
            exchanges.append(exchange)
            return stage_plan(exchange, job, run_args)

        with patch.object(host, 'stage_planned_result', side_effect=plan_with_new_option), \
                patch.object(host, 'stage_provisioning') as provisioning:
            self.assertEqual(host.run_tests(self.args, self.state, self.environment), 0)
        provisioning.assert_not_called()
        self.assertEqual(host.read_json(self.state / 'baseline.json'), baseline)
        job = host.read_json(exchanges[0] / 'job.json')
        self.assertTrue(job['payload']['fixtureOption'])
        plan = host.read_json(exchanges[0] / 'artifacts/planned-result.json')
        self.assertIn('worker.option-check', [stage['id'] for stage in plan['stages']])
        self.assertEqual(plan['jobSHA256'], host.hash_regular_file(exchanges[0] / 'job.json'))

    def test_later_workspace_edits_do_not_invalidate_the_verified_frozen_snapshot(self):
        snapshot = host.snapshot_source
        originals = {name: (self.tools / name).read_bytes() for name in (*self.sources, *self.harness)}
        exchanges = []
        def snapshot_before_edits(repository, exchange, state_directory):
            source = snapshot(repository, exchange, state_directory)
            exchanges.append(exchange)
            for name, contents in originals.items():
                (self.tools / name).write_bytes(contents + b'\nfixture later edit\n')
            return source
        with patch.object(host, 'snapshot_source', side_effect=snapshot_before_edits):
            self.assertEqual(host.run_tests(self.args, self.state, self.environment), 0)
        self.clone_vm.assert_called_once()
        self.monitor_vm.assert_called_once()
        for name, contents in originals.items():
            self.assertEqual((exchanges[0] / 'source/Scripts/vm' / name).read_bytes(), contents)
        self.assertFalse((self.state / 'active.json').exists())

    def test_signing_selection_is_preserved_in_the_job_and_host_plan(self):
        for signing in ('local', 'apple'):
            with self.subTest(signing=signing):
                self.args.signing = signing
                self.assertEqual(host.run_tests(self.args, self.state, self.environment), 0)
                exchange = self.monitor_vm.call_args.args[3]
                job = host.read_json(exchange / 'job.json')
                planned = host.read_json(exchange / 'artifacts/planned-result.json')
                self.assertEqual(job['payload']['signing'], signing)
                self.assertEqual(planned['selection']['signing'], signing)


class PlannedInventoryTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        guest_hook = patch.object(host, 'prepared_guest_hook', return_value=None)
        guest_hook.start()
        self.addCleanup(guest_hook.stop)
        self.root = Path(self.temporary.name).resolve()
        self.environment = {'minimumHostFreeBytes': 1}
        self.exchange = self.root / 'results/plan-fixture'
        (self.exchange / 'artifacts').mkdir(parents=True)
        self.manifest = self.exchange / 'source/Scripts/vm/test_manifest.mjs'
        self.manifest.parent.mkdir(parents=True)
        shutil.copyfile(host.TOOLS / 'test_manifest.mjs', self.manifest)
        runtime_files = [self.manifest.with_name(name) for name in ('test_policy.mjs', 'test_discovery.mjs', 'test_products.mjs', 'verify_discovery.mjs', 'result_audit.mjs', 'guest_bootstrap.mjs')]
        for path in runtime_files:
            shutil.copyfile(host.TOOLS / path.name, path)
        identity = self.exchange / 'source/Scripts/approval_lifecycle/source_identity.mjs'
        identity.parent.mkdir()
        shutil.copyfile(host.TOOLS.parent / 'approval_lifecycle/source_identity.mjs', identity)
        runtime_files.append(identity)
        mutations = self.exchange / 'source/Scripts/security_mutations'
        mutations.mkdir()
        for name in ('products.mjs', 'manifest.json'):
            shutil.copyfile(host.TOOLS.parent / 'security_mutations' / name, mutations / name)
            runtime_files.append(mutations / name)
        scenarios = self.exchange / 'source/Scripts/safari/scenarios.mjs'
        scenarios.parent.mkdir()
        shutil.copyfile(host.TOOLS.parent / 'safari/scenarios.mjs', scenarios)
        synchronization = scenarios.with_name('synchronization.mjs')
        shutil.copyfile(host.TOOLS.parent / 'safari/synchronization.mjs', synchronization)
        environment = self.manifest.with_name('environment.json')
        shutil.copyfile(host.TOOLS / 'environment.json', environment)
        upgrade_contract = self.exchange / 'source/Scripts/wallet_upgrade/contract.mjs'
        upgrade_contract.parent.mkdir()
        shutil.copyfile(host.TOOLS.parent / 'wallet_upgrade/contract.mjs', upgrade_contract)
        host.atomic_json(self.exchange / 'snapshot-manifest.json', {'version': 1, 'files': [
            {'path': str(path.relative_to(self.exchange / 'source')), 'type': 'file', 'mode': 0o644,
             'sha256': host.hash_regular_file(path)} for path in (self.manifest, scenarios, synchronization, environment, upgrade_contract, *runtime_files)]})
        self.job = {'version': 1, 'runId': 'plan-fixture', 'vmId': 'fixture-vm', 'kind': 'run',
                    'profile': 'all', 'payload': {'stages': [], 'onlyTesting': []},
                    'source': {'sha256': host.hash_regular_file(self.exchange / 'snapshot-manifest.json'), 'commit': 'b' * 40},
                    'bootstrapTools': {name: 'a' * 64 for name in
                                    ('VMGuestAgent', 'guest_runner', 'guest_bootstrap.mjs')}}
        host.atomic_json(self.exchange / 'job.json', self.job)

    def plan(self, **overrides):
        job = {**self.job, **overrides}
        host.atomic_json(self.exchange / 'job.json', job)
        return host.stage_planned_result(self.exchange, job)

    def guest_inventory(self, job):
        code = '''
            import {readFileSync} from 'node:fs';
            import {pathToFileURL} from 'node:url';
            const {createManifest} = await import(pathToFileURL(process.argv[1]).href);
            const {pendingStageResults} = await import(pathToFileURL(process.argv[2]).href);
            process.stdout.write(JSON.stringify(pendingStageResults(createManifest(JSON.parse(readFileSync(0, 'utf8'))))));
        '''
        result = subprocess.run([shutil.which('node'), '--input-type=module', '--eval', code,
                                 str(self.manifest), str(host.TOOLS / 'guest.mjs')],
                                input=json.dumps(job), capture_output=True, text=True, check=True, timeout=30)
        return json.loads(result.stdout)

    @contextmanager
    def cloning_fixture(self, clone, idle_error=None):
        args = host.parser().parse_args(['run', 'all', '--stage', 'test', '--configuration', 'Debug',
                                         '--only-testing', 'Tests visionOS'])
        host.atomic_json(self.root / 'baseline.json', {'vmId': self.job['vmId'], 'environment': self.environment,
                         'consoleUser': 'wallet-test', 'guestAccessID': '11111111-2222-4333-8444-555555555555',
                         'verifiedAt': 'fixture', 'verificationSigningMode': 'local',
                         'sourceVM': str(args.vm), 'macos': {'version': '27.0.1', 'buildVersion': '26A434'}, 'bootstrapSourceDigest': 'digest', 'bootstrapTools': self.job['bootstrapTools']})
        with patch.object(host, 'bootstrap_source_digest', return_value='digest'), \
                patch.object(host, 'check_capacity'), patch.object(host, 'build_tools', return_value=self.root / 'tools'), \
                patch.object(host, 'bootstrap_tool_hashes', return_value=self.job['bootstrapTools']), \
                patch.object(host, 'new_exchange', return_value=(self.job['runId'], self.exchange)), \
                patch.object(host, 'snapshot_source', return_value=self.job['source']), \
                patch.object(host, 'validate_prepared_vm'), patch.object(host, 'clone_vm', side_effect=clone) as copy, \
                patch.object(host, 'monitor_vm', side_effect=AssertionError('A VM was launched')) as boot, \
                patch.object(host, 'ensure_disk_idle', side_effect=idle_error) as idle, \
                patch.object(host.shutil, 'rmtree', wraps=host.shutil.rmtree) as remove, \
                patch('sys.stdout', new=io.StringIO()):
            yield args, copy, boot, idle, remove

    def test_plans_match_guest_inventory_for_profiles_dependencies_and_native_filters(self):
        cases = [
            {},
            {'payload': {'stages': ['test'], 'onlyTesting': [], 'signing': 'local'}},
            {'payload': {'stages': ['test'], 'onlyTesting': [], 'signing': 'apple'}},
            {'payload': {'stages': ['asan'], 'onlyTesting': []}},
            {'payload': {'stages': ['asan'], 'configuration': 'Release', 'runtimePlatforms': ['ios'],
                         'onlyTesting': ['WalletAuthorityTests/SecretBytesTests']}},
            {'payload': {'stages': ['asan'], 'onlyTesting': ['Tests macOS/MacSecretLifetimeTests']}},
            {'profile': 'extended'},
            {'payload': {'stages': ['safari'], 'onlyTesting': []}},
            {'payload': {'stages': ['safari'], 'configuration': 'Release', 'onlyTesting': ['Safari UI Tests iOS'], 'signing': 'apple'}},
            {'payload': {'stages': ['repository', 'worker'], 'onlyTesting': []}},
            {'payload': {'stages': ['test'], 'configuration': 'Debug', 'onlyTesting': ['Tests visionOS']}},
            {'payload': {'stages': ['test'], 'configuration': 'Debug', 'onlyTesting': ['Tests iOS/MobileWalletAccessTests/testLockClearsImportDraftAndRejectsRetainedSubmission']}},
            {'profile': 'extended', 'payload': {'stages': ['approval'], 'onlyTesting': [], 'configuration': 'Release', 'approvalArgs': ['--soak', '--seed', '42']}},
        ]
        for overrides in cases:
            with self.subTest(selection=overrides), patch.object(host, 'checked', wraps=host.checked) as commands:
                plan = self.plan(**overrides)
                self.assertEqual(plan['stages'], self.guest_inventory({**self.job, **overrides}))
                self.assertEqual(plan['status'], 'planned')
                self.assertEqual(plan['origin'], 'host-plan')
                self.assertNotIn('finishedAt', plan)
                self.assertFalse((self.exchange / 'artifacts/result.json').exists())
                self.assertEqual(plan['source'], self.job['source'])
                selection = overrides.get('payload', self.job['payload'])
                self.assertEqual(plan['selection'], {'signing': 'local', **selection})
                self.assertEqual(len(commands.call_args_list), 2)
                self.assertTrue(all(Path(call.args[0][0]).name == 'node' for call in commands.call_args_list))
                ids = {stage['id'] for stage in plan['stages']}
                if selection.get('stages') == ['asan']:
                    asan = [stage for stage in plan['stages'] if stage['group'] == 'asan' and stage.get('nativeDiscovery')]
                    self.assertTrue(asan)
                    for stage in asan:
                        self.assertEqual(stage['nativeDiscovery']['platform'], 'macos')
                        self.assertEqual(stage['nativeDiscovery']['configuration'], 'Debug')
                        self.assertTrue(stage['nativeDiscovery']['focus'])
                    if selection.get('onlyTesting') == ['WalletAuthorityTests/SecretBytesTests']:
                        self.assertEqual({stage['id'] for stage in asan}, {'discover.asan.focused.runtime'})
                    elif selection.get('onlyTesting') == ['Tests macOS/MacSecretLifetimeTests']:
                        self.assertEqual({stage['id'] for stage in asan}, {'discover.asan.focused'})
                if selection.get('onlyTesting') == ['Tests visionOS']:
                    self.assertTrue({'provider.install', 'protocol.check', 'build-tests.visionos.debug',
                                     'discover.test.visionos.debug'} <= ids)
                    self.assertFalse(any(identifier.startswith('performance.') for identifier in ids))
                    self.assertFalse(any('.ios.' in identifier or '.macos.' in identifier for identifier in ids))
                if any(test.startswith('Tests iOS/') for test in selection['onlyTesting']):
                    self.assertIn('build-tests.ios.debug', ids)
                    self.assertFalse(any(identifier.startswith('performance.') for identifier in ids))
                if overrides == {'profile': 'extended'}:
                    self.assertTrue({'discover.tsan.extended', 'fuzz.seed-42', 'fuzz.seed-20261013',
                                     'fuzz.seed-3735928559', 'approval.soak-debug', 'approval.soak-release'} <= ids)

    def test_source_or_guest_manifest_drift_prevents_any_planning_command(self):
        for filename in (self.exchange / 'snapshot-manifest.json', self.manifest,
                         self.exchange / 'source/Scripts/safari/scenarios.mjs',
                         self.exchange / 'source/Scripts/safari/synchronization.mjs',
                         self.exchange / 'source/Scripts/wallet_upgrade/contract.mjs',
                         self.exchange / 'source/Scripts/vm/environment.json'):
            with self.subTest(filename=filename.name):
                original = filename.read_bytes()
                filename.write_bytes(original + b'\n')
                with patch.object(host, 'checked', side_effect=AssertionError('A host command was started')):
                    with self.assertRaises(host.RunnerError):
                        host.stage_planned_result(self.exchange, self.job)
                filename.write_bytes(original)
        self.assertFalse((self.exchange / 'artifacts/planned-result.json').exists())

    def test_cold_stop_agent_failure_and_vm_exit_keep_every_planned_stage(self):
        for trigger, reason, status in (('stop', 'cancelled', 'cancelled'),
                                        ('agent', 'guest_launch_failed', 'failed'), ('exit', 'vm_exited', 'blocked')):
            with self.subTest(trigger=trigger):
                for name in ('stop.json', 'vm-stop', 'vm-status.json', 'artifacts/result.json'):
                    (self.exchange / name).unlink(missing_ok=True)
                plan = self.plan(payload={'stages': ['test'], 'configuration': 'Debug', 'onlyTesting': ['Tests visionOS']})
                if trigger == 'stop':
                    host.publish_stop(self.exchange, self.job['runId'], requested=True)
                class Child:
                    def poll(self): return 0 if trigger == 'exit' else None
                    def wait(self, timeout=None): return 0
                clock = itertools.count()
                with patch.object(host.subprocess, 'Popen', return_value=Child()), \
                        patch.object(host.time, 'monotonic', side_effect=lambda: next(clock)), \
                        patch.object(host.time, 'sleep'), patch.object(host, 'check_capacity', return_value=100):
                    result = host.monitor_vm(SimpleNamespace(command='run'), self.root, self.root / 'unused.vbvm',
                                             self.exchange, self.job['runId'], self.root, {}, 100,
                                             setup_hook=SimpleNamespace(exchange_complete=False,
                                                 poll=lambda: {'status': 'failed', 'reason': 'guest_launch_failed'},
                                                 request_stop=lambda: None, cancel=lambda: None) if trigger == 'agent' else None)
                self.assertEqual(result['status'], status)
                self.assertEqual(result['hostTermination']['reason'], reason)
                self.assertEqual([stage['id'] for stage in result['stages']], [stage['id'] for stage in plan['stages']])
                self.assertEqual({stage['status'] for stage in result['stages']}, {'cancelled' if trigger == 'stop' else 'blocked'})
                self.assertEqual(result['source'], plan['source'])
                self.assertEqual(result['selection'], plan['selection'])
                self.assertEqual(result['plannedResult'], 'planned-result.json')
                self.assertNotIn('interruptedGuestResult', result)
                self.assertEqual(result['coverage']['status'], 'partial')
                self.assertFalse(result['coverage']['fullSuiteVerified'])
                self.assertEqual(len(result['coverage']['incompleteStages']), len(plan['stages']))
                self.assertEqual(host.read_json(self.exchange / 'artifacts/planned-result.json'), plan)

    def test_interrupted_reconciliation_uses_plan_when_guest_never_reported(self):
        plan = self.plan(payload={'stages': ['approval'], 'configuration': 'Release', 'onlyTesting': []})
        vm = self.root / 'runs/plan-fixture.vbvm'
        vm.mkdir(parents=True)
        host.atomic_json(self.root / 'active.json', {'runId': self.job['runId'], 'exchange': str(self.exchange), 'vm': str(vm), 'cloneOwned': True, 'phase': 'preparing'})
        with patch.object(host, 'ensure_disk_idle') as idle:
            host.reconcile_interrupted_operation(self.root)
        idle.assert_called_once_with(vm)
        result = host.read_json(self.exchange / 'artifacts/result.json')
        self.assertEqual(result['reason'], 'host_runner_interrupted')
        self.assertEqual(len(result['stages']), len(plan['stages']))
        self.assertTrue(all(stage['status'] == 'blocked' for stage in result['stages']))
        self.assertEqual(result['plannedResult'], 'planned-result.json')
        self.assertFalse(vm.exists())
        self.assertFalse((self.root / 'active.json').exists())

    def test_signing_selection_survives_failure_before_and_after_guest_progress(self):
        for signing, guest_reported in itertools.product(('local', 'apple'), (False, True)):
            with self.subTest(signing=signing, guest_reported=guest_reported):
                (self.exchange / 'artifacts/result.json').unlink(missing_ok=True)
                plan = self.plan(payload={'stages': ['test'], 'configuration': 'Debug',
                                         'onlyTesting': ['Tests macOS/PasswordStorageTests'], 'signing': signing})
                if guest_reported:
                    host.atomic_json(self.exchange / 'artifacts/result.json', {
                        'runId': self.job['runId'], 'status': 'running',
                        'stages': [{'id': 'test.macos.debug', 'status': 'running'}]})
                result = host.finalize_interrupted_result(self.exchange, self.job['runId'], 'timed_out')
                self.assertEqual(result['selection'], plan['selection'])
                self.assertEqual(result['selection']['signing'], signing)
                self.assertEqual(result['status'], 'failed')
                self.assertFalse(result['coverage']['fullSuiteVerified'])

    def test_fallback_rejects_a_plan_that_no_longer_matches_the_job(self):
        self.plan()
        changed = {**self.job, 'source': {**self.job['source'], 'sha256': 'c' * 64}}
        host.atomic_json(self.exchange / 'job.json', changed)
        with self.assertRaisesRegex(host.RunnerError, 'planned inventory does not match'):
            host.finalize_interrupted_result(self.exchange, self.job['runId'], 'cancelled')
        self.assertFalse((self.exchange / 'artifacts/result.json').exists())

    def test_filter_changes_cannot_reuse_an_inventory_from_the_same_source(self):
        self.plan()
        host.atomic_json(self.exchange / 'job.json', {**self.job, 'payload': {**self.job['payload'], 'onlyTesting': ['Tests iOS']}})
        with self.assertRaisesRegex(host.RunnerError, 'planned inventory does not match'):
            host.finalize_interrupted_result(self.exchange, self.job['runId'], 'cancelled')
        self.assertFalse((self.exchange / 'artifacts/result.json').exists())

    def test_run_stages_the_inventory_before_clone_and_boot_without_executing_stage_commands(self):
        args = host.parser().parse_args(['run', 'all', '--stage', 'test', '--configuration', 'Debug',
                                         '--only-testing', 'Tests visionOS'])
        host.atomic_json(self.root / 'baseline.json', {'vmId': self.job['vmId'], 'environment': self.environment,
                         'consoleUser': 'wallet-test', 'guestAccessID': '11111111-2222-4333-8444-555555555555',
                         'verifiedAt': 'fixture', 'verificationSigningMode': 'local',
                         'sourceVM': str(args.vm), 'macos': {'version': '27.0.1', 'buildVersion': '26A434'}, 'bootstrapSourceDigest': 'digest', 'bootstrapTools': self.job['bootstrapTools']})
        events = []
        def clone(source, destination):
            self.assertTrue((self.exchange / 'artifacts/planned-result.json').exists())
            self.assertFalse((self.exchange / 'artifacts/result.json').exists())
            self.assertIs(host.read_json(self.root / 'active.json')['cloneOwned'], True)
            events.append('clone')
            destination.mkdir()
        def boot(*_, **options):
            events.append('boot')
            self.assertIs(options['keep_operation'], True)
            self.assertEqual(host.read_json(self.exchange / 'artifacts/planned-result.json')['status'], 'planned')
            host.register_operation(self.root, self.root / 'runs/plan-fixture.vbvm',
                self.exchange, self.job['runId'], 'starting')
            return host.finalize_interrupted_result(self.exchange, self.job['runId'], 'guest_launch_failed')
        with patch.object(host, 'bootstrap_source_digest', return_value='digest'), \
                patch.object(host, 'check_capacity'), patch.object(host, 'build_tools', return_value=self.root / 'tools'), \
                patch.object(host, 'bootstrap_tool_hashes', return_value=self.job['bootstrapTools']), \
                patch.object(host, 'new_exchange', return_value=(self.job['runId'], self.exchange)), \
                patch.object(host, 'snapshot_source', return_value=self.job['source']), \
                patch.object(host, 'validate_prepared_vm'), patch.object(host, 'clone_vm', side_effect=clone), \
                patch.object(host, 'monitor_vm', side_effect=boot), \
                patch.object(host, 'ensure_disk_idle'), patch.object(host, 'checked', wraps=host.checked) as commands, \
                patch('sys.stdout', new=io.StringIO()):
            self.assertEqual(host.run_tests(args, self.root, self.environment), 1)
        self.assertEqual(events, ['clone', 'boot'])
        self.assert_retained_clone()
        self.assertTrue(all(Path(call.args[0][0]).name == 'node' for call in commands.call_args_list))

    def verified_plan(self, exchange, job):
        plan = exchange / 'artifacts/planned-result.json'
        return {'stages': [], 'artifacts': {'files': {plan.name: plan.stat().st_size}, 'directories': {}}}

    def run_export(self, selection, filename=None, replacement=None, *, approval_args=(), interruption=None,
                   guest_status='passed', macos_available=True, fail_first=False):
        hook = SimpleNamespace(exchange_complete=False, stopped=False, cancel=lambda: None)
        hook.request_stop = lambda: setattr(hook, 'stopped', True)

        def directory_digest(directory, excluded=()):
            entries = sorted(f'{path.relative_to(directory)}\0{path.stat().st_size}\0'.encode()
                             for path in directory.rglob('*') if path.is_file() and
                             not any(path.is_relative_to(root) for root in excluded))
            return hashlib.sha256(b''.join(entries)).hexdigest()

        def export():
            exchange = self.exchange
            if interruption == 'cancelled' and not hook.stopped:
                host.publish_stop(exchange, self.job['runId'], requested=True)
                return
            self.assertEqual(hook.stopped, interruption is not None)
            job = host.read_json(exchange / 'job.json')
            stages = host.stage_planned_result(exchange, job)['stages']
            artifacts = exchange / 'artifacts'
            (artifacts / 'resolved-plan.json').write_text(json.dumps(stages))
            files = ['resolved-plan.json']
            directories = []
            records = [{**stage, 'status': 'passed'} for stage in stages]
            records[0 if fail_first else -1]['status'] = guest_status
            if fail_first:
                for record in records[1:]:
                    record['status'] = 'blocked'
            for record in records:
                if record['status'] == 'blocked':
                    continue
                record['log'] = record['id'] + '.log'
                log = artifacts / record['log']
                log.write_text('Test completed\n' if filename else '')
                if record['status'] != 'passed':
                    if 'parserFuzzAudit' in record:
                        directory = artifacts / 'failures' / record['id']
                        directory.mkdir(parents=True)
                        host.atomic_json(directory / 'failure-0123456789abcdef.json', {'case': 'fixture'})
                    continue
                files.append(record['log'])
                if record.get('nativeAudit', {}).get('kind') == 'safari':
                    stage = record['id']
                    bundle = artifacts / f'{stage}.xcresult'
                    directories.append(bundle)
                    (bundle / 'Data').mkdir(parents=True)
                    for member in ('Info.plist', 'database.sqlite3', 'Data/data.fixture'):
                        (bundle / member).write_bytes(b'fixture')
                    record.update({'resultBundle': bundle.name, 'resultBundleInventorySHA256': directory_digest(bundle),
                                   'safariEvidence': f'{stage}.safari.json',
                                   'audit': {'ok': True, 'safari': {'ok': True}, 'safariLog': {'ok': True, 'bytesScanned': log.stat().st_size}},
                                   'simulatorPreparation': {'status': 'passed', 'steps': [], 'artifact': f'{stage}.simulators.json'}})
                    suffixes = ['summary', 'tests', 'simulators', 'safari-evidence', 'safari-native', 'safari',
                                'safari-finalization', 'safari-products', 'safari-run']
                    if record['nativeAudit']['platform'] == 'macos':
                        registration = f'{stage}.safari-registration-registered.log'
                        (artifacts / registration).write_text('Registered\n' if filename else '')
                        files.append(registration)
                        suffixes.append('safari-code-signing-before-tests')
                    for suffix in suffixes:
                        name = f'{stage}.{suffix}.json'
                        data = {'status': 'passed'}
                        if suffix == 'safari':
                            data['evidenceFiles'] = {}
                            for kind in ('evidence', 'native'):
                                contents = (artifacts / f'{stage}.safari-{kind}.json').read_bytes()
                                data['evidenceFiles'][kind] = {'bytes': len(contents), 'sha256': hashlib.sha256(contents).hexdigest()}
                        if suffix == 'safari-products' and record['nativeAudit']['platform'] == 'macos':
                            data['registration'] = {'status': 'collected', 'artifact': registration,
                                                    'bytes': (artifacts / registration).stat().st_size}
                        host.atomic_json(artifacts / name, [data] if suffix in ('safari-evidence', 'safari-native') else data)
                        files.append(name)
                    continue
                if 'parserFuzzAudit' in record:
                    field, report = 'parserFuzzEvidence', 'parser-fuzz-report.json'
                elif 'mutationAudit' in record:
                    field, report = 'mutationEvidence', 'mutation-report.json'
                elif record.get('approvalReplay'):
                    field, report = 'approvalEvidence', 'reproduction.json'
                else:
                    continue
                directory = artifacts / 'failures' / record['id']
                directory.mkdir(parents=True)
                directories.append(directory)
                record[field] = str((directory / report).relative_to(artifacts))
                (directory / report).write_text('{}')
                files.append(record[field])
                if record['id'] == 'fuzz.native.parsers':
                    (directory / 'cases.jsonl.gz').write_bytes(b'ledger')
                if record['id'] == 'mutation.security':
                    (directory / 'originals').mkdir()
                    (directory / 'originals/fixture.swift').write_text('fixture')
                record['evidenceInventorySHA256'] = directory_digest(directory)
            macos = job['payload']['expectedMacOS']
            result = {**job, 'status': guest_status, 'finishedAt': 'fixture', 'stages': records,
                      'artifactFileSizes': {name: (artifacts / name).stat().st_size for name in files},
                      'preflight': {'macos': {'expected': macos, 'actual': macos, 'available': macos_available}}}
            if guest_status != 'passed':
                result['reason'] = 'guest stage ' + guest_status
                excluded = [artifacts / name for name in (*files, 'result.json', 'planned-result.json', 'provisioning.log',
                                                         'guest-result-after-stop.json', 'guest-result-interrupted.json')]
                result['diagnosticInventorySHA256'] = directory_digest(artifacts, [*excluded, *directories])
            host.atomic_json(artifacts / 'result.json', result)
            if filename is not None:
                host.verify_run_archive(exchange, job, result)
                if replacement is None:
                    (artifacts / filename).unlink()
                else:
                    self.assertLess(len(replacement), (artifacts / filename).stat().st_size)
                    (artifacts / filename).write_bytes(replacement)
            hook.exchange_complete = True

        hook.poll = export
        with self.running_monitor_fixture() as (args, _, _, remove), \
                patch.object(host, 'prepared_guest_hook', return_value=hook):
            args.stage = [selection]
            args.only_testing = ['Safari UI Tests macOS'] if selection == 'safari' else []
            args.approval_arg = list(approval_args)
            if interruption == 'timed_out':
                args.timeout = 1
            code = host.run_tests(args, self.root, self.environment)
        self.assertTrue(hook.exchange_complete)
        self.assertFalse((self.root / 'active.json').exists())
        return code, host.read_json(self.exchange / 'artifacts/result.json'), remove

    def assert_incomplete_export(self, selection, filename, diagnostic=None, *, replacement=None, approval_args=()):
        code, result, remove = self.run_export(selection, filename, replacement, approval_args=approval_args)
        self.assertEqual(code, 1)
        self.assertEqual(result['status'], 'failed')
        self.assertEqual(result['reason'], 'guest_artifacts_incomplete')
        self.assertIn(diagnostic or filename, result['hostTermination']['error'])
        self.assertFalse(result['coverage']['fullSuiteVerified'])
        self.assertEqual(host.read_json(self.exchange / 'artifacts/guest-result-after-stop.json')['status'], 'passed')
        remove.assert_not_called()
        self.assert_retained_clone()

    def test_log_that_was_empty_in_guest_passes_and_releases_clone(self):
        code, result, remove = self.run_export('worker')
        self.assertEqual(code, 0)
        self.assertEqual(result['status'], 'passed')
        self.assertEqual(result['artifactFileSizes']['worker.check.log'], 0)
        remove.assert_called_once_with(self.root / 'runs/plan-fixture.vbvm')
        self.assertFalse((self.exchange / 'retained-vm.json').exists())

    def test_completed_transport_with_missing_stage_log_fails_and_retains_clone(self):
        self.assert_incomplete_export('worker', 'worker.check.log')

    def test_failed_run_with_complete_passed_stages_releases_clone(self):
        code, result, remove = self.run_export('worker', guest_status='failed')
        self.assertEqual(code, 1)
        self.assertEqual(result['status'], 'failed')
        self.assertEqual(result['reason'], 'guest stage failed')
        self.assertNotIn('incompleteArtifacts', result)
        self.assertNotIn('hostTermination', result)
        remove.assert_called_once_with(self.root / 'runs/plan-fixture.vbvm')

    def test_failed_run_with_complete_nested_diagnostics_releases_clone(self):
        code, result, remove = self.run_export('parser-fuzz', guest_status='failed')
        self.assertEqual(code, 1)
        self.assertEqual(result['status'], 'failed')
        self.assertEqual(result['reason'], 'guest stage failed')
        self.assertNotIn('incompleteArtifacts', result)
        remove.assert_called_once_with(self.root / 'runs/plan-fixture.vbvm')
        self.assertFalse((self.exchange / 'retained-vm.json').exists())

    def assert_incomplete_failed_export(self, selection, filename, *, replacement=None, fail_first=False,
                                        diagnostic='Exported diagnostics'):
        code, result, remove = self.run_export(selection, filename, replacement, guest_status='failed', fail_first=fail_first)
        self.assertEqual(code, 1)
        self.assertEqual(result['status'], 'failed')
        self.assertEqual(result['reason'], 'guest stage failed')
        self.assertNotIn('hostTermination', result)
        self.assertIs(result['incompleteArtifacts'], True)
        self.assertIn(diagnostic, result['artifactError'])
        remove.assert_not_called()
        self.assert_retained_clone()
        return result

    def test_failed_run_with_missing_passed_stage_evidence_keeps_failure_and_clone(self):
        self.assert_incomplete_failed_export('parser-fuzz', 'failures/fuzz.native.parsers/cases.jsonl.gz',
                                             diagnostic='failures/fuzz.native.parsers')

    def test_missing_nested_failure_report_keeps_failure_and_clone(self):
        self.assert_incomplete_failed_export('parser-fuzz', 'failures/fuzz.native.decrypt/failure-0123456789abcdef.json')

    def test_shortened_failed_stage_log_keeps_failure_and_clone(self):
        self.assert_incomplete_failed_export('worker', 'worker.startup.log', replacement=b'Test')

    def test_missing_failed_stage_log_with_no_passed_stages_keeps_failure_and_clone(self):
        result = self.assert_incomplete_failed_export('worker', 'worker.install.log', fail_first=True)
        self.assertFalse(any(stage['status'] == 'passed' for stage in result['stages']))

    def test_macos_mismatch_with_missing_log_keeps_block_and_clone(self):
        code, result, remove = self.run_export('worker', 'worker.check.log', macos_available=False)
        self.assertEqual(code, 1)
        self.assertEqual(result['status'], 'blocked')
        self.assertEqual(result['reason'], 'guest_macos_does_not_match_verified_baseline')
        self.assertIs(result['incompleteArtifacts'], True)
        self.assertIn('worker.check.log', result['hostTermination']['error'])
        remove.assert_not_called()
        self.assert_retained_clone()

    def assert_interrupted_export(self, reason, missing=None, *, guest_status='passed', diagnostic=None):
        code, result, remove = self.run_export('worker', missing, interruption=reason, guest_status=guest_status)
        self.assertEqual(code, 1)
        self.assertEqual(result['status'], 'cancelled' if reason == 'cancelled' else 'failed')
        self.assertEqual(result['reason'], reason)
        self.assertEqual(result['hostTermination']['reason'], reason)
        self.assertFalse(result['coverage']['fullSuiteVerified'])
        original = host.read_json(self.exchange / 'artifacts/guest-result-after-stop.json')
        self.assertEqual(original['status'], guest_status)
        self.assertNotIn('incompleteArtifacts', original)
        if missing:
            self.assertIs(result['incompleteArtifacts'], True)
            self.assertIn(diagnostic or missing, result['hostTermination']['error'])
            remove.assert_not_called()
            self.assert_retained_clone()
        else:
            self.assertNotIn('incompleteArtifacts', result)
            remove.assert_called_once_with(self.root / 'runs/plan-fixture.vbvm')
            self.assertFalse((self.exchange / 'retained-vm.json').exists())

    def test_cancelled_late_pass_with_missing_log_retains_clone(self):
        self.assert_interrupted_export('cancelled', 'worker.check.log')

    def test_timed_out_late_pass_with_missing_plan_retains_clone(self):
        self.assert_interrupted_export('timed_out', 'resolved-plan.json')

    def test_cancelled_late_pass_with_complete_export_releases_clone(self):
        self.assert_interrupted_export('cancelled')

    def test_timed_out_late_pass_with_complete_export_releases_clone(self):
        self.assert_interrupted_export('timed_out')

    def test_cancelled_mixed_run_with_missing_log_keeps_cancellation_and_clone(self):
        self.assert_interrupted_export('cancelled', 'worker.check.log', guest_status='cancelled')

    def test_cancelled_run_with_missing_failed_stage_log_keeps_cancellation_and_clone(self):
        self.assert_interrupted_export('cancelled', 'worker.startup.log', guest_status='failed',
                                       diagnostic='Exported diagnostics')

    def test_timed_out_mixed_run_with_complete_export_releases_clone(self):
        self.assert_interrupted_export('timed_out', guest_status='failed')

    def test_guest_inventory_failure_retains_clone_after_successful_transport(self):
        report = {**self.job, 'status': 'failed', 'finishedAt': 'fixture', 'incompleteArtifacts': True,
                  'reason': 'guest_artifacts_incomplete', 'error': 'Missing run artifact: worker.check.log',
                  'stages': [{'id': 'worker.check', 'status': 'passed', 'log': 'worker.check.log'}]}
        hook = SimpleNamespace(exchange_complete=True, poll=lambda: None, cancel=lambda: None)
        with self.running_monitor_fixture(report=report) as (args, _, _, remove), \
                patch.object(host, 'prepared_guest_hook', return_value=hook):
            args.stage = ['worker']
            args.only_testing = []
            self.assertEqual(host.run_tests(args, self.root, self.environment), 1)
        self.assertEqual(host.read_json(self.exchange / 'artifacts/result.json'), report)
        remove.assert_not_called()
        self.assert_retained_clone()

    def test_emptied_stage_log_fails_and_retains_clone(self):
        self.assert_incomplete_export('worker', 'worker.check.log', replacement=b'')

    def test_truncated_nonempty_safari_ledger_fails_and_retains_clone(self):
        self.assert_incomplete_export('safari', 'safari.macos.debug.safari.json', replacement=b'{"status":')

    def test_missing_safari_scenario_evidence_fails_and_retains_clone(self):
        self.assert_incomplete_export('safari', 'safari.macos.debug.safari-evidence.json')

    def test_shortened_safari_native_events_fail_and_retain_clone(self):
        self.assert_incomplete_export('safari', 'safari.macos.debug.safari-native.json', replacement=b'[]')

    def test_missing_safari_finalization_report_fails_and_retains_clone(self):
        self.assert_incomplete_export('safari', 'safari.macos.debug.safari-finalization.json')

    def test_empty_guest_safari_registration_log_passes_and_releases_clone(self):
        code, result, remove = self.run_export('safari')
        self.assertEqual(code, 0)
        self.assertEqual(result['status'], 'passed')
        self.assertEqual(result['artifactFileSizes']['safari.macos.debug.safari-registration-registered.log'], 0)
        remove.assert_called_once_with(self.root / 'runs/plan-fixture.vbvm')
        self.assertFalse((self.exchange / 'retained-vm.json').exists())

    def test_missing_safari_registration_log_fails_and_retains_clone(self):
        self.assert_incomplete_export('safari', 'safari.macos.debug.safari-registration-registered.log')

    def test_emptied_safari_registration_log_fails_and_retains_clone(self):
        self.assert_incomplete_export('safari', 'safari.macos.debug.safari-registration-registered.log', replacement=b'')

    def test_shortened_safari_code_signing_report_fails_and_retains_clone(self):
        self.assert_incomplete_export('safari', 'safari.macos.debug.safari-code-signing-before-tests.json', replacement=b'{}')

    def test_missing_approval_replay_result_fails_and_retains_clone(self):
        replay = self.root / 'replay.json'
        replay.write_text('{}')
        self.assert_incomplete_export('approval', 'failures/approval.debug/reproduction.json',
                                      approval_args=['--replay', str(replay)])

    def test_missing_resolved_plan_fails_as_an_incomplete_export_and_retains_clone(self):
        self.assert_incomplete_export('worker', 'resolved-plan.json')

    def test_missing_parser_ledger_fails_and_retains_clone(self):
        self.assert_incomplete_export('parser-fuzz', 'failures/fuzz.native.parsers/cases.jsonl.gz', 'failures/fuzz.native.parsers')

    def test_missing_nested_mutation_evidence_fails_and_retains_clone(self):
        self.assert_incomplete_export('mutation', 'failures/mutation.security/originals/fixture.swift', 'failures/mutation.security')

    def test_completed_run_keeps_ownership_until_clone_cleanup_and_recovers_a_cleanup_failure(self):
        clone_path = self.root / 'runs' / (self.job['runId'] + '.vbvm')
        original_monitor, original_popen = host.monitor_vm, host.subprocess.Popen
        def clone(source, destination):
            destination.mkdir()
            (destination / 'Disk.img').write_bytes(b'fixture')
        class Child:
            def poll(self): return 0
        def launch(command, *args, **options):
            if Path(str(command[0])).name == 'VMHost':
                host.atomic_json(self.exchange / 'artifacts/result.json', {'runId': self.job['runId'],
                    'status': 'passed', 'finishedAt': 'fixture', 'source': self.job['source'],
                    'preflight': {'macos': {'expected': {'version': '27.0.1', 'buildVersion': '26A434'}, 'actual': {'version': '27.0.1', 'buildVersion': '26A434'}, 'available': True}}})
                return Child()
            self.assertEqual(Path(str(command[0])).name, 'node')
            return original_popen(command, *args, **options)
        def fail_cleanup(path):
            self.assertEqual(path, clone_path)
            active = host.read_json(self.root / 'active.json')
            self.assertEqual(active['runId'], self.job['runId'])
            self.assertIs(active['cloneOwned'], True)
            self.assertIs(active['artifactsExported'], True)
            raise OSError('fixture: clone cleanup failed')
        with self.cloning_fixture(clone) as (args, *_), \
                patch.object(host, 'monitor_vm', wraps=original_monitor), \
                patch.object(host, 'verify_run_result', side_effect=self.verified_plan), \
                patch.object(host.subprocess, 'Popen', side_effect=launch), \
                patch.object(host, 'prepared_guest_hook', return_value=SimpleNamespace(
                    exchange_complete=True, cancel=lambda: None)), \
                patch.object(host.shutil, 'rmtree', side_effect=fail_cleanup):
            with self.assertRaisesRegex(OSError, 'clone cleanup failed'):
                host.run_tests(args, self.root, self.environment)
        self.assertTrue(clone_path.exists())
        self.assertIs(host.read_json(self.root / 'active.json')['cloneOwned'], True)
        report = host.read_json(self.exchange / 'artifacts/result.json')
        self.assertEqual(report['status'], 'passed')
        with patch.object(host, 'ensure_disk_idle') as idle:
            host.reconcile_interrupted_operation(self.root)
        idle.assert_called_once_with(clone_path)
        self.assertFalse(clone_path.exists())
        self.assertFalse((self.root / 'active.json').exists())
        self.assertEqual(host.read_json(self.exchange / 'artifacts/result.json'), report)

    def test_monitor_error_retains_clone_and_recovery_ownership_before_export(self):
        def clone(source, destination):
            destination.mkdir()
        with self.cloning_fixture(clone) as (args, _, boot, _, remove):
            def interrupted(*_, **options):
                host.register_operation(self.root, self.root / 'runs/plan-fixture.vbvm',
                    self.exchange, self.job['runId'], 'starting')
                raise OSError('fixture: report read failed after shutdown')
            boot.side_effect = interrupted
            with self.assertRaisesRegex(OSError, 'report read failed'):
                host.run_tests(args, self.root, self.environment)
        remove.assert_not_called()
        self.assert_retained_clone()
        self.assertTrue((self.root / 'active.json').exists())
        with patch.object(host, 'ensure_disk_idle'):
            host.reconcile_interrupted_operation(self.root)
        self.assertFalse((self.root / 'active.json').exists())
        self.assert_retained_clone()
        self.assertEqual(host.read_json(self.exchange / 'artifacts/result.json')['reason'], 'host_runner_interrupted')

    def assert_retained_clone(self):
        clone = self.root / 'runs/plan-fixture.vbvm'
        self.assertTrue(clone.is_dir())
        self.assertEqual(host.read_json(self.exchange / 'retained-vm.json'), {
            'version': 1, 'runId': self.job['runId'], 'vm': str(clone), 'reason': 'artifacts_not_collected'})

    @contextmanager
    def running_monitor_fixture(self, report=None, status=None, late_success=False):
        original_monitor, original_popen = host.monitor_vm, host.subprocess.Popen
        fixture = self
        class Child:
            returncode = None
            def poll(self): return self.returncode
            def wait(self, timeout=None):
                if late_success:
                    host.atomic_json(fixture.exchange / 'artifacts/result.json', {
                        'runId': fixture.job['runId'], 'status': 'passed', 'finishedAt': 'late-guest-result',
                        'source': fixture.job['source']})
                self.returncode = 0
                return 0
        child = Child()
        def clone(source, destination):
            destination.mkdir()
        def launch(command, *args, **options):
            if Path(str(command[0])).name != 'VMHost':
                self.assertEqual(Path(str(command[0])).name, 'node')
                return original_popen(command, *args, **options)
            initial = report if report is not None else {'runId': self.job['runId'], 'status': 'running',
                'source': self.job['source'], 'stages': [{'id': 'test.fixture', 'status': 'running', 'log': 'fixture.log'}]}
            for path, value in ((self.exchange / 'artifacts/result.json', initial),
                                (self.exchange / 'vm-status.json', status if status is not None else {'state': 'running'})):
                if isinstance(value, bytes):
                    path.write_bytes(value)
                else:
                    host.atomic_json(path, value)
            return child
        ticks = itertools.count()
        with self.cloning_fixture(clone) as (args, _, _, idle, remove), \
                patch.object(host, 'monitor_vm', wraps=original_monitor), \
                patch.object(host.subprocess, 'Popen', side_effect=launch), \
                patch.object(host.time, 'monotonic', side_effect=lambda: next(ticks)), \
                patch.object(host.time, 'sleep'):
            yield args, child, idle, remove

    def test_transient_monitor_read_failure_terminalizes_the_real_run_before_cleanup(self):
        read = host.read_json
        for filename in ('result.json', 'vm-status.json'):
            with self.subTest(filename=filename):
                failed = False
                def transient(path):
                    nonlocal failed
                    if Path(path).name == filename and Path(path).exists() and not failed:
                        failed = True
                        raise OSError('fixture transient monitor read')
                    return read(path)
                with self.running_monitor_fixture() as (args, child, _, remove), \
                        patch.object(host, 'read_json', side_effect=transient):
                    self.assertEqual(host.run_tests(args, self.root, self.environment), 1)
                result = read(self.exchange / 'artifacts/result.json')
                self.assertEqual(result['status'], 'failed')
                self.assertEqual(result['reason'], 'host_monitor_failed')
                self.assertIn('transient monitor read', result['hostTermination']['error'])
                self.assertTrue(result['finishedAt'])
                self.assertEqual(result['stages'][0]['status'], 'blocked')
                self.assertEqual(result['stages'][0]['log'], 'fixture.log')
                self.assertEqual(read(self.exchange / 'artifacts' / result['interruptedGuestResult'])['status'], 'running')
                self.assertEqual(child.returncode, 0)
                remove.assert_not_called()
                self.assert_retained_clone()
                self.assertFalse((self.root / 'active.json').exists())
                (self.exchange / 'stop.json').unlink(missing_ok=True)
                (self.exchange / 'vm-stop').unlink(missing_ok=True)
                (self.exchange / 'artifacts/result.json').unlink()
                self.assert_retained_clone()
                shutil.rmtree(self.root / 'runs/plan-fixture.vbvm')

    def test_repeated_monitor_read_failure_retains_clone_and_recovery(self):
        read = host.read_json
        failures = 2
        def repeated(path):
            nonlocal failures
            if Path(path).name == 'vm-status.json' and failures:
                failures -= 1
                raise OSError('fixture repeated status read')
            return read(path)
        with self.running_monitor_fixture() as (args, child, _, remove), \
                patch.object(host, 'read_json', side_effect=repeated):
            with self.assertRaisesRegex(OSError, 'repeated status read'):
                host.run_tests(args, self.root, self.environment)
        self.assertEqual(child.returncode, 0)
        remove.assert_not_called()
        self.assert_retained_clone()
        active = read(self.root / 'active.json')
        self.assertEqual(active['pendingTermination']['reason'], 'host_monitor_failed')
        self.assertNotIn('acceptedResultSHA256', active)
        self.assertEqual(read(self.exchange / 'artifacts/result.json')['status'], 'running')
        with patch.object(host, 'ensure_disk_idle'):
            host.reconcile_interrupted_operation(self.root)
        self.assertEqual(read(self.exchange / 'artifacts/result.json')['reason'], 'host_monitor_failed')
        self.assertFalse((self.root / 'active.json').exists())

    def test_failed_intent_final_report_or_acceptance_write_cannot_recover_a_guest_pass(self):
        read, write = host.read_json, host.atomic_json
        macos = {'version': '27.0.1', 'buildVersion': '26A434'}
        for phase in ('intent', 'report', 'acceptance'):
            with self.subTest(phase=phase):
                failed_read = False
                def transient(path):
                    nonlocal failed_read
                    if phase != 'acceptance' and Path(path).name == 'vm-status.json' and not failed_read:
                        failed_read = True
                        raise OSError('fixture monitoring failed')
                    return read(path)
                def failing_write(path, value):
                    if ((phase == 'intent' and Path(path).name == 'active.json' and value.get('pendingTermination')) or
                            (phase == 'report' and Path(path).name == 'result.json' and value.get('hostTermination')) or
                            (phase == 'acceptance' and Path(path).name == 'active.json' and value.get('acceptedResultSHA256'))):
                        raise OSError('fixture durable report write failed')
                    return write(path, value)
                initial = {'runId': self.job['runId'], 'status': 'passed', 'finishedAt': 'guest-result',
                           'preflight': {'macos': {'expected': macos, 'actual': macos, 'available': True}}} if phase == 'acceptance' else None
                with self.running_monitor_fixture(report=initial, late_success=phase != 'acceptance') as (args, child, _, remove), \
                        patch.object(host, 'verify_run_result', side_effect=self.verified_plan), \
                        patch.object(host, 'read_json', side_effect=transient), \
                        patch.object(host, 'atomic_json', side_effect=failing_write):
                    with self.assertRaisesRegex(OSError, 'durable report write failed'):
                        host.run_tests(args, self.root, self.environment)
                self.assertEqual(child.returncode, 0)
                remove.assert_not_called()
                self.assert_retained_clone()
                self.assertTrue((self.root / 'active.json').exists())
                self.assertEqual(read(self.exchange / 'artifacts/result.json')['status'], 'passed')
                with patch.object(host, 'ensure_disk_idle'):
                    host.reconcile_interrupted_operation(self.root)
                result = read(self.exchange / 'artifacts/result.json')
                self.assertIn(result['status'], ('failed', 'blocked'))
                self.assertEqual(result['reason'], 'host_monitor_failed' if phase == 'report' else 'host_runner_interrupted')
                self.assertEqual(read(self.exchange / 'artifacts' / result['guestResultAfterStop'])['status'], 'passed')
                self.assertFalse((self.root / 'active.json').exists())
                (self.exchange / 'stop.json').unlink(missing_ok=True)
                (self.exchange / 'vm-stop').unlink(missing_ok=True)
                (self.exchange / 'artifacts/result.json').unlink()
                self.assert_retained_clone()
                shutil.rmtree(self.root / 'runs/plan-fixture.vbvm')

    def test_malformed_guest_diagnostics_preserve_raw_bytes_and_finalize_the_plan(self):
        cases = [('report', b'{invalid-json'), ('report', b'[]'),
                 ('report', b'{"runId":"another-run","status":"passed","finishedAt":"late"}'),
                 ('status', b'{invalid-status'), ('status', b'[]')]
        for kind, contents in cases:
            with self.subTest(kind=kind, contents=contents):
                options = {'report' if kind == 'report' else 'status': contents}
                with self.running_monitor_fixture(**options) as (args, child, _, _):
                    self.assertEqual(host.run_tests(args, self.root, self.environment), 1)
                result = host.read_json(self.exchange / 'artifacts/result.json')
                self.assertEqual(result['status'], 'failed')
                self.assertEqual(result['reason'], 'host_monitor_failed')
                self.assertEqual(child.returncode, 0)
                self.assertFalse((self.root / 'active.json').exists())
                if kind == 'report':
                    self.assertEqual((self.exchange / 'artifacts' / result['invalidGuestResult']).read_bytes(), contents)
                    planned = host.read_json(self.exchange / 'artifacts/planned-result.json')
                    self.assertEqual([stage['id'] for stage in result['stages']], [stage['id'] for stage in planned['stages']])
                    self.assertEqual(planned['status'], 'planned')
                else:
                    self.assertEqual((self.exchange / result['invalidVMStatus']).read_bytes(), contents)
                (self.exchange / 'stop.json').unlink(missing_ok=True)
                (self.exchange / 'vm-stop').unlink(missing_ok=True)
                (self.exchange / 'artifacts/result.json').unlink()
                self.assert_retained_clone()
                shutil.rmtree(self.root / 'runs/plan-fixture.vbvm')

    def test_failed_acceptance_of_finalized_report_keeps_original_diagnostics_during_recovery(self):
        read, write = host.read_json, host.atomic_json
        failed_read = False
        def transient(path):
            nonlocal failed_read
            if Path(path).name == 'vm-status.json' and not failed_read:
                failed_read = True
                raise OSError('fixture monitoring failed')
            return read(path)
        def failing_acceptance(path, value):
            if Path(path).name == 'active.json' and value.get('acceptedResultSHA256'):
                raise OSError('fixture acceptance unavailable')
            return write(path, value)
        with self.running_monitor_fixture(late_success=True) as (args, _, _, _), \
                patch.object(host, 'read_json', side_effect=transient), \
                patch.object(host, 'atomic_json', side_effect=failing_acceptance):
            with self.assertRaisesRegex(OSError, 'acceptance unavailable'):
                host.run_tests(args, self.root, self.environment)
        result_path = self.exchange / 'artifacts/result.json'
        result = read(result_path)
        original_path = self.exchange / 'artifacts' / result['guestResultAfterStop']
        original = original_path.read_bytes()
        self.assertEqual(result['status'], 'failed')
        with patch.object(host, 'ensure_disk_idle'), patch.object(host, 'atomic_json', side_effect=failing_acceptance):
            with self.assertRaisesRegex(OSError, 'acceptance unavailable'):
                host.reconcile_interrupted_operation(self.root)
        self.assertEqual(read(result_path), result)
        self.assertEqual(original_path.read_bytes(), original)
        self.assertTrue((self.root / 'active.json').exists())
        with patch.object(host, 'ensure_disk_idle'):
            host.reconcile_interrupted_operation(self.root)
        self.assertEqual(read(result_path), result)
        self.assertEqual(original_path.read_bytes(), original)
        self.assertFalse((self.root / 'active.json').exists())

    def test_doctor_reports_missing_host_node_without_executing_commands(self):
        args = SimpleNamespace(vm=self.root / 'fixture.vbvm', xcode=self.root / 'Xcode.app')
        with patch.object(host.shutil, 'which', return_value=None), \
                patch.object(host, 'validate_vm', return_value={'hardware': {'cpuCount': 5, 'memorySize': 16 * 1024 ** 3}}), \
                patch.object(host, 'check_capacity', return_value=100), \
                patch.object(host, 'checked', side_effect=AssertionError('A host command was started')):
            result = host.host_doctor(args, self.root, self.environment)
        node = next(check for check in result['checks'] if check['name'] == 'manifestNode')
        self.assertEqual(node['status'], 'blocked')
        self.assertIn('Host Node.js 18 or newer', node['detail'])

    def test_unsupported_host_node_is_rejected_before_manifest_import(self):
        with patch.object(host.shutil, 'which', return_value='/fixture/node'), \
                patch.object(host, 'checked', return_value='v16.20.2\n') as commands:
            with self.assertRaisesRegex(host.RunnerError, 'Node.js 18 or newer'):
                host.stage_planned_result(self.exchange, self.job)
        commands.assert_called_once_with(['/fixture/node', '--version'], env=host.node_planning_environment(), text=True, timeout=10)

    def test_node_preloads_and_coverage_cannot_execute_during_pure_planning(self):
        marker = self.root / 'preload-ran'
        preload = self.root / 'preload.cjs'
        preload.write_text(f'require("node:fs").writeFileSync({json.dumps(str(marker))}, "executed");\n')
        injected = {'NODE_OPTIONS': f'--require={preload}', 'NODE_PATH': str(self.root),
                    'NODE_V8_COVERAGE': str(self.root / 'coverage'), 'NODE_COMPILE_CACHE': str(self.root / 'compile-cache')}
        with patch.dict(host.os.environ, injected), patch.object(host, 'checked', wraps=host.checked) as commands:
            plan = self.plan()
        self.assertTrue(plan['stages'])
        self.assertFalse(marker.exists())
        self.assertFalse((self.root / 'coverage').exists())
        self.assertFalse((self.root / 'compile-cache').exists())
        self.assertEqual(len(commands.call_args_list), 2)
        for call in commands.call_args_list:
            self.assertFalse(any(key.startswith('NODE_') for key in call.kwargs['env']))

    def test_clone_failure_or_interrupt_terminalizes_plan_and_removes_only_idle_owned_clone(self):
        for interrupted in (False, True):
            with self.subTest(interrupted=interrupted):
                (self.exchange / 'artifacts/result.json').unlink(missing_ok=True)
                clone_path = self.root / 'runs/plan-fixture.vbvm'
                def clone(source, destination):
                    destination.mkdir()
                    (destination / 'Disk.img').write_bytes(b'partial copy')
                    if interrupted:
                        raise KeyboardInterrupt
                    raise host.RunnerError('fixture: clone failed')
                with self.cloning_fixture(clone) as (args, copy, boot, idle, remove):
                    self.assertEqual(host.run_tests(args, self.root, self.environment), 1)
                boot.assert_not_called()
                idle.assert_called_once_with(clone_path)
                remove.assert_called_once_with(clone_path)
                self.assertFalse(clone_path.exists())
                result = host.read_json(self.exchange / 'artifacts/result.json')
                plan = host.read_json(self.exchange / 'artifacts/planned-result.json')
                self.assertEqual(result['reason'], 'cancelled' if interrupted else 'vm_clone_failed')
                self.assertEqual(result['status'], 'cancelled' if interrupted else 'failed')
                self.assertEqual([stage['id'] for stage in result['stages']], [stage['id'] for stage in plan['stages']])
                self.assertTrue(all(stage['status'] == ('cancelled' if interrupted else 'blocked') for stage in result['stages']))
                self.assertIn('KeyboardInterrupt' if interrupted else 'clone failed', result['hostTermination']['error'])

    def test_clone_sigterm_is_reported_as_cancellation_and_restores_handlers(self):
        original_handlers = {value: signal.getsignal(value) for value in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)}
        def clone(source, destination):
            destination.mkdir()
            signal.getsignal(signal.SIGTERM)(signal.SIGTERM, None)
        with self.cloning_fixture(clone) as (args, copy, boot, idle, remove):
            self.assertEqual(host.run_tests(args, self.root, self.environment), 1)
        self.assertEqual(host.read_json(self.exchange / 'artifacts/result.json')['status'], 'cancelled')
        for value, handler in original_handlers.items():
            self.assertIs(signal.getsignal(value), handler)
        boot.assert_not_called()

    def test_preexisting_clone_is_preserved_and_busy_partial_clone_is_not_removed(self):
        clone_path = self.root / 'runs/plan-fixture.vbvm'
        clone_path.mkdir(parents=True)
        sentinel = clone_path / 'unrelated-file'
        sentinel.write_text('preserve')
        with self.cloning_fixture(None) as (args, copy, boot, idle, remove):
            self.assertEqual(host.run_tests(args, self.root, self.environment), 1)
        copy.assert_not_called()
        idle.assert_not_called()
        remove.assert_not_called()
        self.assertEqual(sentinel.read_text(), 'preserve')
        shutil.rmtree(clone_path)
        (self.exchange / 'artifacts/result.json').unlink()
        def clone(source, destination):
            destination.mkdir()
            raise OSError('fixture: interrupted copy')
        with self.cloning_fixture(clone, host.RunnerError('fixture: disk is busy')) as (args, copy, boot, idle, remove):
            with self.assertRaisesRegex(host.RunnerError, 'disk is busy'):
                host.run_tests(args, self.root, self.environment)
        remove.assert_not_called()
        self.assertTrue(clone_path.exists())
        self.assertEqual(host.read_json(self.exchange / 'artifacts/result.json')['reason'], 'vm_clone_failed')

    def test_partial_clone_without_disk_images_does_not_inspect_unrelated_host_files(self):
        clone = self.root / 'partial.vbvm'
        clone.mkdir()
        with patch.object(host.subprocess, 'run', side_effect=AssertionError('Unexpected host process inspection')):
            host.ensure_disk_idle(clone)

    def test_vmhost_launch_failure_or_interrupt_produces_terminal_plan_without_signalling(self):
        for failure in (OSError('fixture: VMHost cannot execute'), KeyboardInterrupt()):
            with self.subTest(failure=type(failure).__name__):
                (self.exchange / 'artifacts/result.json').unlink(missing_ok=True)
                plan = self.plan(payload={'stages': ['test'], 'onlyTesting': ['Tests visionOS']})
                with patch.object(host.subprocess, 'Popen', side_effect=failure), \
                        patch.object(host, 'stop_owned_process') as stop:
                    result = host.monitor_vm(SimpleNamespace(command='run'), self.root, self.root / 'unused.vbvm',
                                             self.exchange, self.job['runId'], self.root, {}, 100)
                stop.assert_not_called()
                self.assertEqual(result['reason'], 'cancelled' if isinstance(failure, KeyboardInterrupt) else 'vm_launch_failed')
                self.assertEqual(result['status'], 'cancelled' if isinstance(failure, KeyboardInterrupt) else 'failed')
                self.assertEqual(len(result['stages']), len(plan['stages']))
                self.assertFalse((self.root / 'active.json').exists())
                self.assertEqual(result['plannedResult'], 'planned-result.json')

    def request_preparing_stop(self):
        with patch.object(host.sys, 'platform', 'darwin'), \
                patch.object(host.os, 'uname', return_value=SimpleNamespace(machine='arm64')), \
                patch('sys.stdout', new=io.StringIO()) as output:
            self.assertEqual(host.main(['--state-dir', str(self.root), 'status']), 0)
            active = json.loads(output.getvalue())
            self.assertEqual(active['runId'], self.job['runId'])
            self.assertEqual(active['phase'], 'preparing')
            self.assertEqual(active['exchange'], str(self.exchange))
            output.seek(0)
            output.truncate()
            self.assertEqual(host.main(['--state-dir', str(self.root), 'stop']), 0)
            self.assertIn(f'Stop requested for {self.job["runId"]}', output.getvalue())
        self.assertEqual(host.read_json(self.exchange / 'stop.json')['runId'], self.job['runId'])

    def test_stop_during_tools_snapshot_plan_or_clone_prevents_vm_launch(self):
        for phase in ('tools', 'snapshot', 'plan', 'clone'):
            with self.subTest(phase=phase):
                for name in ('stop.json', 'artifacts/result.json', 'artifacts/planned-result.json'):
                    (self.exchange / name).unlink(missing_ok=True)
                def tools(*_):
                    if phase == 'tools':
                        self.request_preparing_stop()
                    return self.root / 'tools'
                def snapshot(*_):
                    if phase == 'snapshot':
                        self.request_preparing_stop()
                    return self.job['source']
                original_plan = host.stage_planned_result
                def plan(*arguments):
                    if phase == 'plan':
                        self.request_preparing_stop()
                    return original_plan(*arguments)
                def clone(source, destination):
                    destination.mkdir()
                    self.request_preparing_stop()
                with self.cloning_fixture(clone) as (args, copy, boot, idle, remove), \
                        patch.object(host, 'build_tools', side_effect=tools), \
                        patch.object(host, 'snapshot_source', side_effect=snapshot), \
                        patch.object(host, 'stage_planned_result', side_effect=plan):
                    self.assertEqual(host.run_tests(args, self.root, self.environment), 1)
                boot.assert_not_called()
                if phase == 'clone':
                    copy.assert_called_once()
                    idle.assert_called_once_with(self.root / 'runs/plan-fixture.vbvm')
                    remove.assert_called_once_with(self.root / 'runs/plan-fixture.vbvm')
                else:
                    copy.assert_not_called()
                    idle.assert_not_called()
                    remove.assert_not_called()
                result = host.read_json(self.exchange / 'artifacts/result.json')
                planned = host.read_json(self.exchange / 'artifacts/planned-result.json')
                self.assertEqual(result['status'], 'cancelled')
                self.assertEqual(result['plannedResult'], 'planned-result.json')
                self.assertEqual(result['source'], self.job['source'])
                self.assertEqual(len(result['stages']), len(planned['stages']))
                self.assertTrue(all(stage['status'] == 'cancelled' for stage in result['stages']))
                self.assertFalse(result['coverage']['fullSuiteVerified'])
                self.assertFalse((self.root / 'active.json').exists())

    def test_stop_arriving_during_monitor_handoff_is_checked_before_popen(self):
        self.plan(payload={'stages': ['test'], 'onlyTesting': ['Tests visionOS']})
        vm = self.root / 'run.vbvm'
        host.register_operation(self.root, vm, self.exchange, self.job['runId'], 'preparing')
        started = host.read_json(self.root / 'active.json')['startedAt']
        original_register = host.register_operation
        def register(*arguments):
            original_register(*arguments)
            active = host.read_json(self.root / 'active.json')
            self.assertEqual(active['startedAt'], started)
            self.assertEqual(active['phase'], 'preparing')
            host.publish_stop(self.exchange, self.job['runId'], requested=True)
        with patch.object(host, 'register_operation', side_effect=register), \
                patch.object(host.subprocess, 'Popen', side_effect=AssertionError('VMHost must not launch')) as launch, \
                patch.object(host, 'stop_owned_process') as stop:
            result = host.monitor_vm(SimpleNamespace(command='run'), self.root, vm,
                                     self.exchange, self.job['runId'], self.root, {}, 100)
        self.assertEqual(result['status'], 'cancelled')
        launch.assert_not_called()
        stop.assert_not_called()
        self.assertFalse((self.root / 'active.json').exists())

    def test_preparing_ownership_and_stop_requests_are_scoped_to_the_run(self):
        active = {'version': 1, 'runId': 'another-run', 'ownerPID': host.os.getpid(),
                  'exchange': str(self.exchange), 'vm': str(self.root / 'other.vbvm')}
        host.atomic_json(self.root / 'active.json', active)
        with self.assertRaisesRegex(host.RunnerError, 'Another operation owns'):
            host.register_operation(self.root, self.root / 'fixture.vbvm', self.exchange, self.job['runId'], 'preparing')
        host.clear_owned_operation(self.root, self.job['runId'])
        self.assertEqual(host.read_json(self.root / 'active.json'), active)
        host.publish_stop(self.exchange, 'another-run', requested=True)
        self.assertFalse(host.operation_stop_requested(self.exchange, self.job['runId']))

    def test_busy_clone_after_preparing_stop_preserves_recovery_ownership(self):
        def clone(source, destination):
            destination.mkdir()
            self.request_preparing_stop()
        with self.cloning_fixture(clone, host.RunnerError('fixture: disk busy')) as (args, copy, boot, idle, remove):
            with self.assertRaisesRegex(host.RunnerError, 'disk busy'):
                host.run_tests(args, self.root, self.environment)
        boot.assert_not_called()
        remove.assert_not_called()
        self.assertTrue((self.root / 'runs/plan-fixture.vbvm').exists())
        self.assertEqual(host.read_json(self.root / 'active.json')['runId'], self.job['runId'])
        self.assertEqual(host.read_json(self.exchange / 'artifacts/result.json')['status'], 'cancelled')

    def test_tool_preparation_failure_reports_and_releases_its_preparing_record(self):
        with self.cloning_fixture(None) as (args, copy, boot, idle, remove), \
                patch.object(host, 'build_tools', side_effect=host.RunnerError('fixture: compiler unavailable')):
            self.assertEqual(host.run_tests(args, self.root, self.environment), 1)
        result = host.read_json(self.exchange / 'artifacts/result.json')
        self.assertEqual(result['reason'], 'host_preparation_failed')
        self.assertIn('compiler unavailable', result['hostTermination']['error'])
        self.assertFalse((self.root / 'active.json').exists())
        copy.assert_not_called()
        boot.assert_not_called()
