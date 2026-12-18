import path from 'node:path';

function check(condition, message) { if (!condition) throw new Error(message); }

export function matchesRuntimeImage(image, pin) {
    const platformIdentifier = pin.platform === 'iOS' ? 'com.apple.platform.iphonesimulator' : 'com.apple.platform.xrsimulator';
    return image.platformIdentifier === platformIdentifier && image.version === pin.version && image.build === pin.buildVersion;
}

export function runtimeProfileDiagnostic(pin, image, runtimes, directory, matchedProfiles) {
    const fields = (value, keys) => Object.fromEntries(keys.map(key => {
        const item = value[key] ?? null;
        return [key, typeof item === 'string' ? item.slice(0, 384) : typeof item === 'boolean' || item === null ? item : '<invalid-type>'];
    }));
    const result = {version: 1, pin, matchedProfiles, directory,
        image: fields(image, ['identifier', 'kind', 'state', 'signatureState', 'mountPath', 'runtimeBundlePath',
            'runtimeIdentifier', 'platformIdentifier', 'version', 'build']),
        runtimes: {count: runtimes.length, truncated: runtimes.length > 16,
            values: runtimes.slice(0, 16).map(value => fields(value,
                ['identifier', 'isAvailable', 'availabilityError', 'bundlePath', 'runtimeRoot', 'version', 'buildversion']))}};
    while (result.runtimes.values.length && Buffer.byteLength(JSON.stringify(result)) > 16384) {
        result.runtimes.values.pop(); result.runtimes.truncated = true;
    }
    return result;
}

export function verifyRuntime(wanted, {developer, fs, run, performance, console}, {allowMissing = false, waitForHandoff = false} = {}) {
    const {platform, version, buildVersion} = wanted;
    check(['iOS', 'visionOS'].includes(platform) && /^\d+(?:\.\d+){1,2}$/.test(version) &&
        /^\d+[A-Z]\d+[a-z]?$/.test(buildVersion), 'Invalid pinned runtime identity.');
    const simctl = (args, timeout = 600000) => run(`${platform} runtime ${args.join(' ')}`, '/usr/bin/env',
        [`DEVELOPER_DIR=${developer}`, '/usr/bin/xcrun', 'simctl', ...args],
        {user: true, timeout, maxBuffer: 2 * 1024 * 1024, logStdout: args[1] === 'verify'});

    const inventory = JSON.parse(simctl(['runtime', 'list', '--json']));
    check(inventory && typeof inventory === 'object' && !Array.isArray(inventory) && Object.keys(inventory).length <= 256,
        'Invalid runtime image inventory.');
    const images = [];
    for (const [id, image] of Object.entries(inventory)) {
        check(/^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i.test(id) && image?.identifier === id, 'Invalid runtime image identifier.');
        if (matchesRuntimeImage(image, wanted)) images.push(image);
    }
    if (allowMissing && images.length === 0) return null;
    check(images.length > 0 && images.length <= 8, 'The pinned runtime image inventory is missing or ambiguous.');
    const ready = images.filter(image => image.state === 'Ready');
    check(ready.length === 1, 'The pinned runtime has ambiguous active registrations.');
    const [image] = ready;
    const cryptex = ['Cryptex Disk Image', 'Patchable Cryptex Disk Image'].includes(image.kind);
    const verdict = simctl(['runtime', 'verify', '--strict', image.identifier]);
    check(verdict === 'Verified' || cryptex && (verdict === 'Personalized' ||
        verdict === 'Personalized: A personalization manifest is recorded for this runtime and is present.'),
        `Pinned ${platform} runtime verification was inconclusive.`);

    const deadline = waitForHandoff ? performance.now() + 90000 : null;
    const read = () => {
        const timeout = deadline === null ? 600000 : Math.max(1, Math.min(10000, Math.ceil(deadline - performance.now())));
        const values = JSON.parse(simctl(['list', 'runtimes', '--json'], timeout)).runtimes;
        check(Array.isArray(values), 'Invalid usable runtime inventory.');
        return values;
    };
    const exact = values => values.filter(value => value.version === version && value.buildversion === buildVersion &&
        value.identifier === image.runtimeIdentifier && value.bundlePath === image.runtimeBundlePath &&
        value.runtimeRoot === path.join(image.runtimeBundlePath, 'Contents/Resources/RuntimeRoot'));
    let runtimes = read(), matching = exact(runtimes), selected = matching.filter(value => value.isAvailable === true);
    try {
        let scope;
        const checkScope = () => {
            const message = 'The owned Ready runtime scope changed during profile handoff.';
            check((cryptex || image.kind === 'Disk Image' && image.signatureState === 'Verified') &&
                path.isAbsolute(image.mountPath) && image.runtimeBundlePath.startsWith(image.mountPath + '/'), message);
            const source = fs.lstatSync(image.path), bundle = fs.statSync(image.runtimeBundlePath);
            check(!source.isSymbolicLink() && bundle.isDirectory() &&
                (source.isFile() && source.size === image.sizeBytes || cryptex && source.isDirectory()), message);
            const observed = [source.dev, source.ino, source.size, source.mtimeMs, bundle.dev, bundle.ino];
            check(scope === undefined || scope.every((value, index) => value === observed[index]), message);
            scope = observed;
        };
        while (waitForHandoff && selected.length === 0 && matching.length === 1 && matching[0].isAvailable === false) {
            checkScope();
            const remaining = deadline - performance.now();
            check(remaining > 0, 'The exact pinned runtime profile did not become available within 90 seconds.');
            run('Wait for exact runtime profile handoff', '/bin/sleep', [String(Math.min(2000, remaining) / 1000)],
                {timeout: Math.max(1, Math.ceil(Math.min(3000, remaining))), maxBuffer: 1024});
            check(performance.now() < deadline, 'The exact pinned runtime profile did not become available within 90 seconds.');
            runtimes = read(); matching = exact(runtimes); selected = matching.filter(value => value.isAvailable === true);
        }
        if (scope !== undefined) checkScope();
        check(selected.length === 1 && path.isAbsolute(image.mountPath) && path.isAbsolute(image.runtimeBundlePath) &&
            image.runtimeBundlePath.startsWith(image.mountPath + '/') && fs.statSync(image.runtimeBundlePath).isDirectory(),
            'The verified pinned runtime profile is not mounted and available.');
    } catch (error) {
        const directory = {exists: false, existsError: null};
        try { directory.exists = fs.statSync(image.runtimeBundlePath).isDirectory(); }
        catch (inspection) { directory.existsError = typeof inspection.code === 'string' && /^[A-Z0-9_]{1,32}$/.test(inspection.code)
            ? inspection.code : 'inspection-failed'; }
        console.log('BIG_WALLET_RUNTIME_PROFILE_DIAGNOSTIC=' +
            JSON.stringify(runtimeProfileDiagnostic({platform, version, buildVersion}, image, runtimes, directory, selected.length)));
        throw error;
    }
    const versionPath = path.join(selected[0].runtimeRoot, 'System/Library/CoreServices/SystemVersion.plist');
    const field = key => run('Read pinned runtime metadata', '/usr/bin/plutil',
        ['-extract', key, 'raw', '-o', '-', versionPath], {timeout: 30000, maxBuffer: 1024 * 1024});
    check(field('ProductVersion') === version && field('ProductBuildVersion') === buildVersion,
        'The mounted simulator system version differs from the runtime pin.');
    const mounts = run('Verify sealed runtime mount', '/sbin/mount', [], {timeout: 30000, maxBuffer: 1024 * 1024})
        .split('\n').map(line => /^(\S+) on (.+) \(([^)]+)\)$/.exec(line)).filter(value => value?.[2] === image.mountPath);
    check(mounts.length === 1 && /^\/dev\/disk\d+(?:s\d+)+$/.test(mounts[0][1]) &&
        ['apfs', 'sealed', 'read-only'].every(value => mounts[0][3].split(', ').includes(value)),
        'The pinned runtime is not on a sealed read-only APFS mount.');
    return selected[0];
}
