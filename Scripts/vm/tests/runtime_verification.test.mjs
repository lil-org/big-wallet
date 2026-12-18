import assert from 'node:assert/strict';
import test from 'node:test';
import {runtimeProfileDiagnostic, verifyRuntime} from '../runtime_verification.mjs';
import {provisionerFixture} from './provisioning_fixture.mjs';

function runtimeFixture({platform = 'iOS', kind = 'Disk Image', stdout = 'Verified', status = 0, availableAfter = 0} = {}) {
    const pin = {platform, version: '27.2', buildVersion: platform === 'iOS' ? '24B8117' : '24N120'};
    const mountPath = '/runtime', runtimeBundlePath = '/runtime/Fixture.simruntime';
    const image = {identifier: '11111111-1111-4111-8111-111111111111', kind, state: 'Ready',
        signatureState: kind === 'Disk Image' ? 'Verified' : 'Personalized',
        platformIdentifier: `com.apple.platform.${platform === 'iOS' ? 'iphone' : 'xr'}simulator`,
        version: pin.version, build: pin.buildVersion, runtimeIdentifier: 'fixture', mountPath, runtimeBundlePath,
        path: kind === 'Disk Image' ? '/image.dmg' : '/AssetData', sizeBytes: 1024};
    const inventory = {[image.identifier]: image};
    const profile = {identifier: image.runtimeIdentifier, version: pin.version, buildversion: pin.buildVersion,
        bundlePath: runtimeBundlePath, runtimeRoot: runtimeBundlePath + '/Contents/Resources/RuntimeRoot'};
    const logs = [], timeouts = [];
    let elapsed = 0;
    const fs = {
        lstatSync: () => ({isFile: () => kind === 'Disk Image', isDirectory: () => kind !== 'Disk Image',
            isSymbolicLink: () => false, size: image.sizeBytes, dev: 1, ino: 2, mtimeMs: 3}),
        statSync: () => ({isDirectory: () => true, dev: 4, ino: 5}),
    };
    const response = value => ({status: 0, stdout: value});
    const {run} = provisionerFixture({spawnSync(file, args, options) {
        if (file === '/bin/sleep') {
            elapsed += Number(args[0]) * 1000;
            return response('');
        }
        if (file === '/usr/bin/plutil') {
            assert.equal(args[0], '-extract');
            return response({ProductVersion: pin.version, ProductBuildVersion: pin.buildVersion}[args[1]]);
        }
        if (file === '/sbin/mount') return response(`/dev/disk7s1 on ${mountPath} (apfs, local, sealed, read-only)`);
        assert.equal(file, '/bin/launchctl');
        const command = args.slice(args.indexOf('simctl') + 1).join(' ');
        if (command === 'runtime list --json') return response(JSON.stringify(inventory));
        if (command === `runtime verify --strict ${image.identifier}`) return {status, stdout};
        assert.equal(command, 'list runtimes --json');
        timeouts.push(options.timeout);
        return response(JSON.stringify({runtimes: [{...profile, isAvailable: elapsed >= availableAfter}]}));
    }});
    const tools = {fs, run, developer: '/Applications/Xcode.app/Contents/Developer',
        performance: {now: () => elapsed}, console: {log: line => logs.push(line)}};
    return {image, inventory, profile, fs, logs, timeouts, elapsed: () => elapsed,
        verify: options => verifyRuntime(pin, tools, options)};
}

test('only a missing pin may proceed to installation', () => {
    const f = runtimeFixture();
    const options = {allowMissing: true};
    const duplicate = '22222222-2222-4222-8222-222222222222';
    f.inventory[duplicate] = {...f.image, identifier: duplicate};
    assert.throws(() => f.verify(options), /ambiguous/);
    delete f.inventory[duplicate];
    f.image.state = 'Unusable';
    assert.throws(() => f.verify(options), /ambiguous/);
    delete f.inventory[f.image.identifier];
    assert.equal(f.verify(options), null);
    assert.throws(f.verify, /missing/);
});

test('strict verification requires an exact successful verdict before reading the profile', () => {
    for (const [status, stdout, kind] of [[1, 'Verified'], [0, 'Not Verified'], [0, 'Verified\nVerification failed'],
        [0, 'Personalized'], [0, 'Not Applicable'], [1, 'Invalid Signature'],
        [1, 'Personalized', 'Cryptex Disk Image'], [0, 'Personalized\nVerification failed', 'Cryptex Disk Image'],
        [1, 'Indeterminate: The recorded personalization manifest is gone', 'Patchable Cryptex Disk Image']]) {
        const f = runtimeFixture({status, stdout, kind});
        assert.throws(() => f.verify({allowMissing: true}), status ? /exit 1/ : /inconclusive/);
        assert.deepEqual(f.timeouts, []);
    }
});

test('signed and personalized imports wait for the exact mounted profile', () => {
    for (const [platform, kind, stdout] of [['iOS', 'Disk Image', 'Verified'],
        ['iOS', 'Cryptex Disk Image', 'Personalized'],
        ['visionOS', 'Patchable Cryptex Disk Image', 'Personalized: A personalization manifest is recorded for this runtime and is present.']]) {
        const f = runtimeFixture({platform, kind, stdout, availableAfter: 4000});
        assert.equal(f.verify({waitForHandoff: true}).isAvailable, true);
        assert.equal(f.elapsed(), 4000);
        assert.ok(f.timeouts.every(timeout => timeout > 0 && timeout <= 10000));
        assert.equal(f.verify().isAvailable, true);
    }
});

test('a different build, bundle or runtime root fails immediately', () => {
    for (const key of ['buildversion', 'bundlePath', 'runtimeRoot']) {
        const f = runtimeFixture({availableAfter: 2000});
        f.profile[key] += '-changed';
        assert.throws(() => f.verify({waitForHandoff: true}), /not mounted and available/);
        assert.equal(f.elapsed(), 0);
    }
});

test('profile handoff rejects a replaced cryptex asset', () => {
    const f = runtimeFixture({kind: 'Patchable Cryptex Disk Image', stdout: 'Personalized', availableAfter: 2000});
    const original = f.fs.lstatSync;
    f.fs.lstatSync = () => ({...original(), ino: 2 + f.elapsed()});
    assert.throws(() => f.verify({waitForHandoff: true}), /scope changed/);
});

test('profile handoff times out with bounded diagnostics', () => {
    const f = runtimeFixture({availableAfter: Infinity});
    assert.throws(() => f.verify({waitForHandoff: true}), /within 90 seconds/);
    assert.equal(f.elapsed(), 90000);
    const diagnostic = JSON.parse(f.logs[0].split('=')[1]);
    assert.equal(diagnostic.matchedProfiles, 0);
    assert.equal(diagnostic.directory.exists, true);
    assert.equal(diagnostic.runtimes.values[0].isAvailable, false);

    const value = {identifier: 'fixture', bundlePath: 'x'.repeat(4000), runtimeRoot: 'y'.repeat(4000), privateField: 'secret-fixture'};
    const report = runtimeProfileDiagnostic({platform: 'iOS'}, {...value, mountPath: 'z'.repeat(4000)}, Array(100).fill(value),
        {exists: false, existsError: 'EACCES'}, 0);
    assert.ok(Buffer.byteLength(JSON.stringify(report)) <= 16384);
    assert.equal(report.runtimes.truncated, true);
    assert.equal(report.directory.existsError, 'EACCES');
    assert.doesNotMatch(JSON.stringify(report), /secret-fixture|privateField/);
});
