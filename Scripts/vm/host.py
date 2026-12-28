#!/usr/bin/env python3

import argparse
import contextlib
import ctypes
import datetime
import fcntl
import functools
import hashlib
import importlib.util
import json
import os
from pathlib import Path, PurePosixPath
import plistlib
import re
import secrets
import shlex
import shutil
import signal
import stat
import subprocess
import sys
import time
from types import SimpleNamespace
import uuid
from xml.parsers.expat import ExpatError


ROOT = Path(__file__).resolve().parents[2]
TOOLS = Path(__file__).resolve().parent
_spec = importlib.util.spec_from_file_location('big_wallet_vm_network', TOOLS / 'vm_network.py')
vm_network = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(vm_network)

PROVISIONING_SOURCE_NAMES = ('provision_guest.sh', 'provision_guest.mjs', 'runtime_verification.mjs')
BOOTSTRAP_TOOL_NAMES = ('VMGuestAgent', 'guest_runner', 'guest_bootstrap.mjs')
DEFAULT_VM = Path.home() / 'Library/Application Support/VirtualBuddy/tests machine.vbvm'
DEFAULT_STATE = Path.home() / 'Library/Application Support/Big Wallet Test VM'
MACOS_UPGRADE_ID_PATTERN = r'macos-upgrade-\d{8}T\d{6}Z-[0-9a-f]{8}'
SAFARI_CLONE_NAME = 'safari-clone.vbvm'
STAGES = ('build', 'test', 'performance', 'tsan', 'asan', 'fuzz', 'parser-fuzz', 'mutation', 'approval', 'upgrade', 'safari', 'repository', 'provider-bundle', 'worker', 'runtime')
EXCLUDED_PARTS = {'.git', '.asc-runtime', 'node_modules', 'DerivedData', 'build', '.build',
                  '.cache', '.vm-testing', '__pycache__', '.venv', 'venv'}
SECRET_SUFFIXES = {'.p12', '.p8', '.pem', '.key', '.mobileprovision', '.provisionprofile'}
HOST_RESERVE_BYTES = 10_000_000_000
MAX_SNAPSHOT_BYTES = 1024 ** 3
MAX_SNAPSHOT_FILES = 100000
STOP_FINALIZATION_SECONDS = 600
STOP_EXPORT_SECONDS = 1800
STOP_EXTRACT_SECONDS = 900


class RunnerError(Exception):
    pass


class RunArtifactError(RunnerError):
    pass


def checked(command, **kwargs):
    result = subprocess.run([str(value) for value in command], capture_output=True, **kwargs)
    if result.returncode:
        detail = result.stderr.decode(errors='replace') if isinstance(result.stderr, bytes) else result.stderr
        raise RunnerError(f'{Path(str(command[0])).name} failed: {detail.strip()[-2000:]}')
    return result.stdout


def read_json(path):
    with open_regular(path) as file:
        return json.load(file)


def read_plist_dictionary(path):
    with open_regular(path, nonblocking=True) as file:
        try:
            value = plistlib.load(file)
        except (ExpatError, ValueError, TypeError, LookupError, AttributeError, OverflowError, RecursionError) as error:
            raise RunnerError(f'Cannot decode property list at {path}') from error
    if not isinstance(value, dict):
        raise RunnerError(f'Expected a property list dictionary at {path}')
    return value


def bounded_json_bytes(path, description):
    maximum = 16 * 1024 ** 2
    with open_regular(path, nonblocking=True) as file:
        contents = file.read(maximum + 1)
    if len(contents) > maximum:
        raise RunnerError(f'{description} exceeds 16 MiB')
    return contents


def xcode_upgrade_module():
    spec = importlib.util.spec_from_file_location('vm_xcode_upgrade', TOOLS / 'xcode_upgrade.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def macos_upgrade_module():
    spec = importlib.util.spec_from_file_location('vm_macos_upgrade', TOOLS / 'macos_upgrade.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def recovery_module():
    spec = importlib.util.spec_from_file_location('vm_artifact_recovery', TOOLS / 'recovery.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def normalize_source_vm(value):
    path = Path(value).expanduser().absolute()
    if '..' in path.parts:
        current = Path(path.anchor)
        for component in path.parts[1:]:
            current /= component
            if current.is_symlink():
                raise RunnerError('Source VM paths containing .. must not traverse symlinks')
    return Path(os.path.abspath(path))


def matches_source_vm(record, requested):
    if not isinstance(record, dict):
        return False
    source = record.get('sourceVM')
    return (isinstance(source, str) and Path(source).is_absolute() and
            normalize_source_vm(source) == normalize_source_vm(requested))


def valid_vm_id(value):
    return isinstance(value, str) and re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9_-]{0,127}', value) is not None


def require_vm_id(record):
    if not isinstance(record, dict) or not valid_vm_id(record.get('vmId')):
        raise RunnerError('The recorded VM identity is missing or invalid. Preserve this state and use another --state-dir.')
    return record['vmId']


def require_baseline_identity(record):
    vm_id = require_vm_id(record)
    if 'promotionPending' in record:
        raise RunnerError('Unexpected promotionPending in baseline.json. Preserve this state and restore a matching '
                          'verified baseline bundle and record, or run setup with a new --state-dir.')
    return vm_id


def valid_console_user(value):
    return isinstance(value, str) and re.fullmatch(r'[A-Za-z0-9_-]{1,64}', value) is not None


def valid_guest_access_id(value):
    return isinstance(value, str) and re.fullmatch(r'[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}', value) is not None


def require_guest_account(record):
    if not valid_console_user(record.get('consoleUser')) or not valid_guest_access_id(record.get('guestAccessID')):
        raise RunnerError('The guest account identity is missing or invalid (consoleUser or guestAccessID). '
                          'Run setup with --provision-config for the existing guest account.')


@contextlib.contextmanager
def open_regular(path, *, nonblocking=False):
    descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | (os.O_NONBLOCK if nonblocking else 0))
    if not stat.S_ISREG(os.fstat(descriptor).st_mode):
        os.close(descriptor)
        raise RunnerError(f'Expected a regular file: {path}')
    with os.fdopen(descriptor, 'rb') as file:
        yield file


def atomic_json(path, value):
    path = Path(path)
    temporary = path.with_name(path.name + '.' + uuid.uuid4().hex + '.tmp')
    with open(temporary, 'x', encoding='utf-8') as file:
        json.dump(value, file, sort_keys=True, separators=(',', ':'))
        file.write('\n')
        file.flush()
        os.fsync(file.fileno())
    os.replace(temporary, path)


@contextlib.contextmanager
def atomic_output(path):
    path = Path(path)
    temporary = path.with_name(path.name + '.' + uuid.uuid4().hex + '.tmp')
    try:
        with open(temporary, 'xb') as file:
            yield file
            file.flush()
            os.fsync(file.fileno())
        os.replace(temporary, path)
        descriptor = os.open(path.parent, os.O_RDONLY)
        try:
            os.fsync(descriptor)
        finally:
            os.close(descriptor)
    finally:
        temporary.unlink(missing_ok=True)


def atomic_plist(path, value):
    with atomic_output(path) as file:
        plistlib.dump(value, file)


def check_owned_directory(path):
    info = path.lstat()
    if stat.S_ISLNK(info.st_mode):
        raise RunnerError(f'Refusing a symlink for runner state: {path}')
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid():
        raise RunnerError(f'Runner state must be a directory owned by the current user: {path}')


def private_directory(path):
    path = Path(path)
    if not os.path.lexists(path):
        path.mkdir(parents=True, exist_ok=True, mode=0o700)
    check_owned_directory(path)
    path.chmod(0o700)
    return path


def source_is_allowed(name):
    path = PurePosixPath(name)
    return (not path.is_absolute() and '..' not in path.parts and
            not any(part in EXCLUDED_PARTS or part.startswith('DerivedData') for part in path.parts) and
            not any(part.startswith('.env') for part in path.parts) and
            not any(part.endswith('.xcresult') for part in path.parts) and
            path.suffix.lower() not in SECRET_SUFFIXES and
            path.name != '.vm-testing.local.json' and
            not name.startswith(('.asc/artifacts/', '.asc/runs/', '.asc/tmp/', '.asc/reports/')))


def physical_path(path):
    # Python's resolver preserves case aliases on macOS; libc resolves their filesystem spelling.
    path = Path(path).resolve()
    missing = []
    while not path.exists():
        missing.append(path.name)
        path = path.parent
    library = ctypes.CDLL(None, use_errno=True)
    realpath = library.realpath
    realpath.argtypes = [ctypes.c_char_p, ctypes.c_void_p]
    realpath.restype = ctypes.c_void_p
    free = library.free
    free.argtypes = [ctypes.c_void_p]
    free.restype = None
    resolved = realpath(os.fsencode(path), None)
    if not resolved:
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error), str(path))
    try:
        return Path(os.fsdecode(ctypes.string_at(resolved))).joinpath(*reversed(missing))
    finally:
        free(resolved)


def validate_state_location(repository, state_directory):
    state_directory = physical_path(state_directory)
    if physical_path(repository).is_relative_to(state_directory):
        raise RunnerError('VM state directory must not contain the repository')
    return state_directory


def snapshot_state_root(args, state, record):
    if hasattr(args, 'snapshot_state_root'):
        return args.snapshot_state_root
    upgrade_id = record.get('macosUpgradeID')
    if isinstance(upgrade_id, str) and re.fullmatch(MACOS_UPGRADE_ID_PATTERN, upgrade_id):
        location = physical_path(state)
        if location.parts[-3:] == ('upgrades', upgrade_id, 'state'):
            return location.parents[2]
    return state


def snapshot_source(repository, exchange, state_directory):
    repository = physical_path(repository)
    state_directory = validate_state_location(repository, state_directory)
    destination = Path(exchange) / 'source'
    destination.mkdir()
    command = ['git', '-C', repository, 'ls-files', '-z', '--cached', '--others', '--exclude-standard', '--', '.']
    if state_directory.is_relative_to(repository):
        command.append(':(top,exclude,literal)' + state_directory.relative_to(repository).as_posix())
    names = checked(command)
    entries = []
    size = 0
    for raw in sorted(set(names.split(b'\0')) - {b''}):
        name = os.fsdecode(raw)
        if not source_is_allowed(name):
            continue
        source = repository / name
        if not source.exists() and not source.is_symlink():
            continue
        for parent in PurePosixPath(name).parents:
            if parent != PurePosixPath('.') and (repository / str(parent)).is_symlink():
                raise RunnerError(f'Source traverses a symlink: {name}')
        if physical_path(source.parent).is_relative_to(state_directory):
            continue
        metadata = source.lstat()
        if len(entries) >= MAX_SNAPSHOT_FILES:
            raise RunnerError('Source snapshot exceeds the 1 GiB / 100,000 file limit')
        target = destination / name
        target.parent.mkdir(parents=True, exist_ok=True)
        if stat.S_ISLNK(metadata.st_mode):
            link = os.readlink(source)
            resolved = physical_path(source.parent / link)
            if os.path.isabs(link) or not resolved.is_relative_to(repository):
                raise RunnerError(f'Source symlink leaves the snapshot: {name}')
            if resolved.is_relative_to(state_directory) or not source_is_allowed(str(resolved.relative_to(repository))):
                raise RunnerError(f'Source symlink targets excluded content: {name}')
            os.symlink(link, target)
            entries.append({'path': name, 'type': 'symlink', 'target': link,
                            'mode': 0o777, 'sha256': hashlib.sha256(link.encode()).hexdigest()})
        elif stat.S_ISREG(metadata.st_mode):
            with open_regular(source) as file:
                before = os.fstat(file.fileno())
                if before.st_size > MAX_SNAPSHOT_BYTES - size:
                    raise RunnerError('Source snapshot exceeds the 1 GiB / 100,000 file limit')
                digest = hashlib.sha256()
                copied = 0
                with open(target, 'xb') as output:
                    while True:
                        chunk = file.read(min(1024 * 1024, before.st_size - copied + 1))
                        if not chunk:
                            break
                        copied += len(chunk)
                        if copied > before.st_size:
                            raise RunnerError(f'Source changed while snapshotting; retry: {name}')
                        output.write(chunk)
                        digest.update(chunk)
                after = os.fstat(file.fileno())
            if copied != before.st_size or (before.st_mtime_ns, before.st_size) != (after.st_mtime_ns, after.st_size):
                raise RunnerError(f'Source changed while snapshotting; retry: {name}')
            size += copied
            mode = 0o755 if metadata.st_mode & 0o111 else 0o644
            target.chmod(mode)
            entries.append({'path': name, 'type': 'file', 'mode': mode,
                            'sha256': digest.hexdigest()})
        else:
            raise RunnerError(f'Unsupported source file: {name}')
    atomic_json(Path(exchange) / 'snapshot-manifest.json', {'version': 1, 'files': entries})
    manifest = (Path(exchange) / 'snapshot-manifest.json').read_bytes()
    return {'sha256': hashlib.sha256(manifest).hexdigest(),
            'commit': checked(['git', '-C', repository, 'rev-parse', 'HEAD']).decode().strip(),
            'fileCount': len(entries), 'bytes': size}


def validate_vm(path, *, prepared_build_bytes=None):
    path = Path(path)
    if path.is_symlink() or path.suffix != '.vbvm' or not path.is_dir():
        raise RunnerError(f'Expected an existing, nonsymlink .vbvm bundle: {path}')
    if (path / '.vbdata').is_symlink() or not (path / '.vbdata').is_dir():
        raise RunnerError('VM metadata must be a real directory within the bundle')
    for name in ('Disk.img', 'AuxiliaryStorage', 'HardwareModel', 'MachineIdentifier'):
        with open_regular(path / name):
            pass
    configuration = read_plist_dictionary(path / '.vbdata/Config.plist')
    if configuration.get('systemType') != 'mac':
        raise RunnerError('Only existing macOS VirtualBuddy VMs are supported')
    hardware = configuration.get('hardware')
    devices = hardware.get('_storageDevices') if isinstance(hardware, dict) else None
    if (not isinstance(devices, list) or len(devices) not in (1, 2) or
            not all(isinstance(device, dict) for device in devices) or not devices[0].get('isBootVolume')):
        raise RunnerError('VM must have one managed boot disk and only the optional managed build disk')

    def managed_disk(device, name):
        try:
            image = device['backing']['managedImage']['_0']
        except (KeyError, TypeError):
            return False
        return isinstance(image, dict) and image.get('filename') == name and image.get('format') == 0

    if not managed_disk(devices[0], 'Disk'):
        raise RunnerError('Expected the managed raw Disk.img boot disk')
    if len(devices) == 2:
        if devices[1].get('isBootVolume') or not managed_disk(devices[1], 'BuildData'):
            raise RunnerError('Only the managed BuildData.img secondary disk is supported')
        with open_regular(path / 'BuildData.img') as disk:
            if prepared_build_bytes is not None and os.fstat(disk.fileno()).st_size != prepared_build_bytes:
                raise RunnerError('Prepared BuildData.img size does not match the pinned environment')
    elif prepared_build_bytes is not None:
        raise RunnerError('Prepared VM requires a managed BuildData.img secondary disk')
    if any(type(hardware.get(key)) is not int or hardware[key] <= 0 for key in ('cpuCount', 'memorySize')):
        raise RunnerError(f'VM configuration requires a positive CPU count and memory size: {path}')
    if prepared_build_bytes is not None:
        try:
            vm_network.configured_mac(hardware)
        except ValueError as error:
            raise RunnerError(str(error)) from error
    return configuration


def validate_prepared_vm(path, environment):
    build_data = environment.get('buildData') if isinstance(environment, dict) else None
    if not isinstance(build_data, dict) or type(build_data.get('bytes')) is not int or build_data['bytes'] <= 0:
        raise RunnerError('The pinned environment is missing a valid build disk size')
    return validate_vm(path, prepared_build_bytes=build_data['bytes'])


def ensure_disk_idle(vm):
    disks = [str(Path(vm) / name) for name in ('Disk.img', 'BuildData.img') if (Path(vm) / name).exists()]
    if not disks:
        return
    try:
        result = subprocess.run(['/usr/sbin/lsof', '-t', '+w', *disks],
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=30)
    except (OSError, subprocess.TimeoutExpired) as error:
        raise RunnerError('Could not establish exclusive access to the VM disk') from error
    if result.stdout.strip():
        raise RunnerError('The VM disk is in use. Shut down that VM before continuing.')
    if result.returncode not in (0, 1) or result.stderr.strip():
        raise RunnerError('Could not establish exclusive access to the VM disk')


def clone_cow(source, destination):
    clonefile = ctypes.CDLL('/usr/lib/libSystem.B.dylib', use_errno=True).clonefile
    clonefile.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_int]
    clonefile.restype = ctypes.c_int
    clone_acl, clone_nofollow_any = 0x0004, 0x0008
    if clonefile(os.fsencode(source), os.fsencode(destination), clone_acl | clone_nofollow_any) != 0:
        raise RunnerError(f'{source.name} requires a copy-on-write clone: {os.strerror(ctypes.get_errno())}')


def clone_vm(source, destination, *, clone_only=False, construction_record=None):
    validate_vm(source)
    ensure_disk_idle(source)
    if construction_record is not None:
        validate_setup_construction(destination, construction_record)
        if any(destination.iterdir()):
            raise RunnerError('The setup clone destination is no longer empty; preserving it for inspection')
        checked(['/bin/cp', '-cR', str(source) + '/', destination])
    elif os.path.lexists(destination):
        raise RunnerError(f'Clone destination already exists: {destination}')
    elif clone_only:
        clone_cow(source, destination)
    else:
        checked(['/bin/cp', '-cR', source, destination])
    validate_vm(destination)


def setup_network_device(configuration):
    try:
        return vm_network.network_device(configuration['hardware'])
    except ValueError as error:
        raise RunnerError(str(error)) from error


def validate_setup_candidate(vm, byte_count):
    configuration = validate_vm(vm)
    setup_network_device(configuration)
    disk = vm / 'BuildData.img'
    needs_disk = len(configuration['hardware']['_storageDevices']) == 1
    if needs_disk and os.path.lexists(disk):
        raise RunnerError('Unregistered or symlinked build disk found; preserve it and inspect the candidate before continuing')
    if not needs_disk and disk.stat().st_size != byte_count:
        raise RunnerError('Existing build disk size does not match the pinned environment; it will not be reformatted')
    return configuration, needs_disk


def configure_build_storage(vm, byte_count):
    configuration, needs_disk = validate_setup_candidate(vm, byte_count)
    if needs_disk:
        with open(vm / 'BuildData.img', 'xb') as file:
            file.truncate(byte_count)
        configuration['hardware']['_storageDevices'].append({
            'id': str(uuid.uuid4()), 'isBootVolume': False, 'isEnabled': True,
            'isReadOnly': False, 'isSavedStateClone': False, 'isUSBMassStorageDevice': False,
            'backing': {'managedImage': {'_0': {'id': '__BIG_WALLET_BUILD__', 'filename': 'BuildData',
                                              'format': 0, 'size': byte_count}}}})
    atomic_plist(vm / '.vbdata/Config.plist', configuration)
    return needs_disk


def configure_guest_hardware(vm, vm_id=None):
    configuration = validate_vm(vm)
    if vm_id is not None:
        if not valid_vm_id(vm_id):
            raise RunnerError('Headless guest setup requires a valid VM identity')
        network = setup_network_device(configuration)
        octets = b'\x02' + hashlib.sha256(('big-wallet-vm:' + vm_id).encode()).digest()[:5]
        network['macAddress'] = ':'.join(f'{value:02x}' for value in octets)
    configuration['guestAdditionsEnabled'] = False
    configuration['captureSystemKeys'] = False
    configuration['hardware']['soundDevices'] = []
    configuration['sharedFolders'] = []
    atomic_plist(vm / '.vbdata/Config.plist', configuration)


@functools.lru_cache(maxsize=1)
def macos_capacity_api():
    core = ctypes.CDLL('/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation')
    foundation = ctypes.CDLL('/System/Library/Frameworks/Foundation.framework/Foundation')
    pointer = ctypes.c_void_p
    for name, arguments, result in (
        ('CFURLCreateFromFileSystemRepresentation', [pointer, ctypes.c_char_p, ctypes.c_long, ctypes.c_ubyte], pointer),
        ('CFURLCopyResourcePropertyForKey', [pointer, pointer, ctypes.POINTER(pointer), ctypes.POINTER(pointer)], ctypes.c_ubyte),
        ('CFGetTypeID', [pointer], ctypes.c_ulong),
        ('CFNumberGetTypeID', [], ctypes.c_ulong),
        ('CFNumberGetValue', [pointer, ctypes.c_long, pointer], ctypes.c_ubyte),
        ('CFRelease', [pointer], None),
    ):
        function = getattr(core, name)
        function.argtypes, function.restype = arguments, result
    key = pointer.in_dll(foundation, 'NSURLVolumeAvailableCapacityForImportantUsageKey')
    return core, foundation, key


def macos_available_capacity(path):
    if sys.platform != 'darwin':
        return None
    try:
        core, _, key = macos_capacity_api()
    except (OSError, AttributeError, ValueError):
        return None
    value, error = ctypes.c_void_p(), ctypes.c_void_p()
    encoded = os.fsencode(Path(path).absolute())
    url = core.CFURLCreateFromFileSystemRepresentation(None, encoded, len(encoded), True)
    if not url:
        return None
    try:
        if (not core.CFURLCopyResourcePropertyForKey(url, key, ctypes.byref(value), ctypes.byref(error)) or
                not value.value or core.CFGetTypeID(value) != core.CFNumberGetTypeID()):
            return None
        capacity = ctypes.c_int64()
        if not core.CFNumberGetValue(value, 4, ctypes.byref(capacity)) or capacity.value < 0:
            return None
        return capacity.value
    finally:
        for resource in (value, error, url):
            if resource:
                core.CFRelease(resource)


def check_capacity(state, minimum):
    usage = shutil.disk_usage(state)
    estimate = macos_available_capacity(state)
    estimated = type(estimate) is int and 0 <= estimate <= usage.total
    available = estimate if estimated else usage.free
    if available < minimum:
        raise RunnerError(f'Insufficient host disk space: {available / 1024**3:.1f} GiB available '
                          f'({usage.free / 1024**3:.1f} GiB currently free); '
                          f'{minimum / 1024**3:.1f} GiB reserve required')
    return {'availableBytes': available, 'freeBytes': usage.free,
            'capacitySource': 'macOSImportantUsage' if estimated else 'filesystemFree'}


@contextlib.contextmanager
def execution_lock(state):
    descriptor = os.open(state / 'runner.lock', os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    try:
        try:
            fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise RunnerError('Another VM operation is active; use status or stop')
        yield
    finally:
        os.close(descriptor)


def build_tools(state, xcode=Path('/Applications/Xcode.app')):
    environment = dict(os.environ, DEVELOPER_DIR=str(xcode / 'Contents/Developer'))
    version = checked(['/usr/bin/xcrun', 'swiftc', '--version'], env=environment)
    binaries = {}
    digests = {}
    for name in ('VMHost', 'VMGuestAgent'):
        source = TOOLS / (name + '.swift')
        source_bytes = source.read_bytes()
        entitlements = (TOOLS / 'virtualization.entitlements').read_bytes() if name == 'VMHost' else None
        identity = 'org.lil.big-wallet.vm.' + name
        material = b'vm-tools-v4\0swift6-O\0' + version + b'\0' + name.encode() + b'\0' + source_bytes
        if entitlements is not None:
            material += b'\0' + entitlements
        digest = hashlib.sha256(material).hexdigest()[:20]
        digests[name] = digest
        cache = private_directory(state / 'tools' / (name + '-' + digest))
        executable = cache / name
        if not executable.exists():
            temporary_directory = private_directory(cache / ('.build-' + uuid.uuid4().hex))
            temporary = temporary_directory / name
            try:
                captured_source = temporary_directory / source.name
                captured_source.write_bytes(source_bytes)
                checked(['/usr/bin/xcrun', 'swiftc', '-swift-version', '6', '-parse-as-library',
                         '-O', '-module-name', name, captured_source, '-o', temporary], env=environment)
                arguments = ['/usr/bin/codesign', '--force', '--sign', '-', '--identifier', identity]
                if entitlements is not None:
                    captured_entitlements = temporary_directory / 'virtualization.entitlements'
                    captured_entitlements.write_bytes(entitlements)
                    arguments += ['--entitlements', captured_entitlements]
                checked(arguments + [temporary])
                temporary.replace(executable)
            finally:
                shutil.rmtree(temporary_directory)
        with open_regular(executable):
            pass
        binaries[name] = executable
    collection = hashlib.sha256(json.dumps(digests, sort_keys=True).encode()).hexdigest()[:20]
    output = private_directory(state / 'tools' / 'sets' / collection)
    for name, executable in binaries.items():
        target = output / name
        if not target.exists():
            os.link(executable, target, follow_symlinks=False)
        elif target.is_symlink() or not target.samefile(executable):
            raise RunnerError(f'Compiled tool collection does not match its cache: {name}')
    return output


def hash_regular_file(path):
    digest = hashlib.sha256()
    with open_regular(path) as file:
        for chunk in iter(lambda: file.read(1024 * 1024), b''):
            digest.update(chunk)
    return digest.hexdigest()


def setup_viewer_binary(state, binaries, *, safari=False):
    source = Path(binaries) / 'VMHost'
    identifier = 'org.lil.big-wallet.vm.safari-viewer' if safari else 'org.lil.big-wallet.vm.setup-viewer'
    name = 'Big Wallet Test VM Safari' if safari else 'Big Wallet Test VM Setup'
    info = {'CFBundleIdentifier': identifier, 'CFBundleName': name, 'CFBundleDisplayName': name,
            'CFBundleExecutable': 'VMHost', 'CFBundlePackageType': 'APPL', 'CFBundleInfoDictionaryVersion': '6.0',
            'CFBundleShortVersionString': '1.0', 'CFBundleVersion': '1', 'CFBundleSupportedPlatforms': ['MacOSX'],
            'LSMinimumSystemVersion': '27.0', 'NSHighResolutionCapable': True, 'NSPrincipalClass': 'NSApplication'}
    metadata = plistlib.dumps(info, sort_keys=True)
    entitlements = TOOLS / 'virtualization.entitlements'
    digest = hashlib.sha256(b'setup-viewer-v1\0' + hash_regular_file(source).encode() + b'\0' +
                            entitlements.read_bytes() + b'\0' + metadata).hexdigest()[:20]
    cache = private_directory(Path(state) / 'tools' / ('setup-viewer-' + digest))
    bundle = cache / (name + '.app')
    if not bundle.exists():
        staging = private_directory(cache / ('.build-' + uuid.uuid4().hex))
        temporary_bundle = staging / bundle.name
        try:
            executable_directory = temporary_bundle / 'Contents/MacOS'
            executable_directory.mkdir(parents=True)
            (temporary_bundle / 'Contents/Info.plist').write_bytes(metadata)
            executable = executable_directory / 'VMHost'
            shutil.copyfile(source, executable)
            executable.chmod(0o755)
            checked(['/usr/bin/codesign', '--force', '--sign', '-', '--identifier', identifier,
                     '--entitlements', entitlements, temporary_bundle])
            temporary_bundle.replace(bundle)
        finally:
            shutil.rmtree(staging)
    if bundle.is_symlink():
        raise RunnerError('Setup viewer bundle may not be a symlink')
    with open_regular(bundle / 'Contents/Info.plist') as file:
        if plistlib.load(file) != info:
            raise RunnerError('Cached setup viewer metadata does not match its identity')
    executable = bundle / 'Contents/MacOS/VMHost'
    with open_regular(executable):
        pass
    checked(['/usr/bin/codesign', '--verify', '--strict', bundle])
    return executable


def xcode_archive_location(state, xcode, environment):
    xcode = Path(xcode)
    if xcode.is_symlink() or not xcode.is_dir() or xcode.name != 'Xcode.app':
        raise RunnerError('Xcode archive source must be a real Xcode.app directory')
    with open_regular(xcode / 'Contents/version.plist') as file:
        installed = plistlib.load(file)
    expected = environment['xcode']
    if (installed.get('CFBundleShortVersionString'), installed.get('ProductBuildVersion')) != (
            expected['version'], expected['buildVersion']):
        raise RunnerError('Installed Xcode does not match the pinned archive version/build')
    identity = {'version': 1, 'xcodeVersion': expected['version'], 'xcodeBuild': expected['buildVersion'],
                'codeResourcesSHA256': hash_regular_file(xcode / 'Contents/_CodeSignature/CodeResources')}
    digest = hashlib.sha256(json.dumps(identity, sort_keys=True, separators=(',', ':')).encode()).hexdigest()
    directory = private_directory(Path(state) / 'tools' / ('xcode-archive-' + digest))
    return directory, identity


def publish_completed_xcode_archive(state, xcode, environment, completed):
    completed = Path(completed)
    if completed.is_symlink() or not completed.resolve().is_relative_to((Path(state) / 'tools').resolve()):
        raise RunnerError('Completed Xcode archive must be a regular runner-owned tools file')
    directory, identity = xcode_archive_location(state, xcode, environment)
    sha256 = hash_regular_file(completed)
    size = completed.stat().st_size
    if size == 0:
        raise RunnerError('Completed Xcode archive is empty')
    destination = directory / 'Xcode.tar'
    if completed != destination:
        completed.replace(destination)
    digest_file = directory / 'Xcode.tar.sha256'
    temporary = directory / ('sha256.' + uuid.uuid4().hex + '.tmp')
    try:
        with open(temporary, 'x', encoding='ascii') as file:
            file.write(sha256 + '\n')
            file.flush()
            os.fsync(file.fileno())
        temporary.replace(digest_file)
    finally:
        temporary.unlink(missing_ok=True)
    atomic_json(directory / 'identity.json', {**identity, 'sha256': sha256, 'bytes': size})
    return destination, sha256


def cached_xcode_archive(state, xcode, environment):
    directory, identity = xcode_archive_location(state, xcode, environment)
    destination = directory / 'Xcode.tar'
    digest_file = directory / 'Xcode.tar.sha256'
    receipt = directory / 'identity.json'
    if destination.exists() and digest_file.exists() and receipt.exists():
        with open_regular(digest_file) as file:
            digest = file.read(128).decode('ascii').strip()
        recorded = read_json(receipt)
        if (len(digest) != 64 or any(character not in '0123456789abcdef' for character in digest) or
                any(recorded.get(key) != value for key, value in identity.items()) or
                recorded.get('sha256') != digest or recorded.get('bytes') != destination.stat().st_size or
                hash_regular_file(destination) != digest):
            raise RunnerError('Cached Xcode archive failed its identity or SHA-256 check')
        return destination, digest
    temporary = directory / ('Xcode.' + uuid.uuid4().hex + '.tar')
    try:
        checked(['/usr/bin/codesign', '--verify', '--strict', xcode])
        checked(['/usr/bin/tar', '-cf', temporary, '-C', Path(xcode).parent, 'Xcode.app'],
                env=dict(os.environ, COPYFILE_DISABLE='1'))
        _, after = xcode_archive_location(state, xcode, environment)
        if after != identity:
            raise RunnerError('Xcode changed while its archive was being created; retry setup')
        return publish_completed_xcode_archive(state, xcode, environment, temporary)
    finally:
        temporary.unlink(missing_ok=True)


def bootstrap_tool_hashes(binaries):
    return {name: hashlib.sha256((binaries / name if name == 'VMGuestAgent' else TOOLS / name).read_bytes()).hexdigest()
            for name in BOOTSTRAP_TOOL_NAMES}


def bootstrap_source_digest(directory=None):
    directory = TOOLS if directory is None else Path(directory)
    names = ('VMGuestAgent.swift', 'guest_runner', 'guest_bootstrap.mjs', *PROVISIONING_SOURCE_NAMES, 'environment.json')
    return hashlib.sha256(b''.join(name.encode() + b'\0' + (directory / name).read_bytes() for name in names)).hexdigest()


def require_current_bootstrap_sources(expected):
    if bootstrap_source_digest() != expected:
        raise RunnerError('Guest bootstrap sources changed during setup; rerun setup before verifying this candidate')


def runtime_pin(runtime):
    return {key: runtime.get(key) for key in ('platform', 'version', 'buildVersion')}


def same_runtime_pins(recorded, requested):
    if isinstance(recorded, list) and isinstance(requested, list):
        return len(recorded) == len(requested) and all(recorded.count(pin) == requested.count(pin) for pin in requested)
    return recorded == requested


def require_ordinary_setup_candidate(state, record, environment, source_vm):
    require_vm_id(record)
    if any(key in record for key in ('safariActivationSource', 'safariActivationAttempt',
                                     'safariActivationConstructionPending', 'safariActivationFileID')):
        try:
            return safari_candidate_backup(state, record, source_vm)
        except (RunnerError, OSError, ValueError) as error:
            raise RunnerError(f'Cannot set aside the unfinished Safari activation: {error}') from error
    recorded_environment = record.get('environment', {})
    if not isinstance(recorded_environment, dict) or not same_runtime_pins(
            recorded_environment.get('runtimes'), environment.get('runtimes')):
        raise RunnerError('Candidate simulator runtime pins differ from the request; preserve the candidate '
                          'and resume it with its recorded pins or use another --state-dir')
    if record.get('promotionPending'):
        require_pending_setup_validation(state, record)


def verify_setup_sources(exchange, expected, environment, configuration=None, bootstrap_tools=None):
    snapshot = exchange / 'source/Scripts/vm'
    require_current_bootstrap_sources(expected)
    if bootstrap_source_digest(snapshot) != expected or read_json(snapshot / 'environment.json') != environment:
        raise RunnerError('The setup source snapshot does not match the captured guest bootstrap and environment')
    if configuration is None:
        return
    provision = exchange / 'provision'
    staged = read_json(provision / 'config.json')
    staged_environment = {key: staged.get(key) for key in environment}
    staged_environment['runtimes'] = [runtime_pin(runtime) for runtime in staged.get('runtimes', [])]
    if staged != configuration or staged_environment != environment:
        raise RunnerError('The staged setup configuration does not match the requested guest environment')
    for name in ('guest_runner', 'guest_bootstrap.mjs', *PROVISIONING_SOURCE_NAMES):
        digest = hash_regular_file(snapshot / name)
        if hash_regular_file(provision / name) != digest or name in bootstrap_tools and bootstrap_tools[name] != digest:
            raise RunnerError('The staged guest installer does not match the captured setup source')
    if hash_regular_file(provision / 'VMGuestAgent') != bootstrap_tools['VMGuestAgent']:
        raise RunnerError('The staged guest agent does not match the captured bootstrap tools')


def node_planning_environment():
    return {key: os.environ[key] for key in ('PATH', 'HOME', 'TMPDIR', 'LANG', 'LC_ALL') if key in os.environ}


def manifest_node():
    executable = shutil.which('node')
    if not executable:
        raise RunnerError('Host Node.js 18 or newer is required for pure test-plan generation; no guest commands were started')
    try:
        version = checked([executable, '--version'], env=node_planning_environment(), text=True, timeout=10).strip()
    except subprocess.TimeoutExpired as error:
        raise RunnerError('Host Node.js did not respond while checking test-plan prerequisites') from error
    major = version.removeprefix('v').split('.', 1)[0]
    if not version.startswith('v') or not major.isdigit() or int(major) < 18:
        raise RunnerError('Host Node.js 18 or newer is required for pure test-plan generation')
    return {'executable': executable, 'version': version}


def verified_manifest_path(exchange, job):
    manifest_path = exchange / 'source/Scripts/vm/test_manifest.mjs'
    if hash_regular_file(exchange / 'snapshot-manifest.json') != job['source']['sha256']:
        raise RunnerError('The staged source snapshot does not match the planned job')
    snapshot = read_json(exchange / 'snapshot-manifest.json')
    for relative in ('Scripts/vm/test_manifest.mjs', 'Scripts/safari/scenarios.mjs', 'Scripts/safari/synchronization.mjs',
                     'Scripts/vm/environment.json', 'Scripts/vm/test_policy.mjs', 'Scripts/vm/test_discovery.mjs', 'Scripts/vm/test_products.mjs',
                     'Scripts/vm/verify_discovery.mjs', 'Scripts/vm/result_audit.mjs', 'Scripts/vm/guest_bootstrap.mjs',
                     'Scripts/approval_lifecycle/source_identity.mjs',
                     'Scripts/security_mutations/products.mjs', 'Scripts/security_mutations/manifest.json',
                     'Scripts/wallet_upgrade/contract.mjs'):
        entries = [entry for entry in snapshot['files'] if entry.get('path') == relative]
        if (len(entries) != 1 or entries[0].get('type') != 'file' or
                hash_regular_file(exchange / 'source' / relative) != entries[0].get('sha256')):
            raise RunnerError(f'The snapshotted test manifest dependency does not match the source identity: {relative}')
    job_path = exchange / 'job.json'
    if read_json(job_path) != job:
        raise RunnerError('The staged job does not match the requested test plan')
    return manifest_path


def stage_planned_result(exchange, job, run_args=None):
    manifest_path = verified_manifest_path(exchange, job)
    job_path = exchange / 'job.json'
    node = manifest_node()
    try:
        stages = json.loads(checked([node['executable'], TOOLS / 'plan_manifest.mjs', manifest_path],
                                   input=json.dumps(job).encode(), env=node_planning_environment(), timeout=30))
    except subprocess.TimeoutExpired as error:
        raise RunnerError('Pure test-plan generation timed out; no VM was started') from error
    result = {'version': 1, 'runId': job['runId'], 'vmId': job['vmId'], 'kind': job['kind'],
              'profile': job['profile'], 'status': 'planned', 'origin': 'host-plan',
              'plannedAt': datetime.datetime.now(datetime.timezone.utc).isoformat(),
              'source': job['source'], 'jobSHA256': hash_regular_file(job_path), 'stages': stages,
              'selection': job_selection(job)}
    if run_args is not None:
        result['runTarget'] = {'sourceVM': str(run_args.vm), 'xcode': str(run_args.xcode),
                               'candidate': run_args.candidate}
    atomic_json(exchange / 'artifacts/planned-result.json', result)
    return result


def verify_run_result(exchange, job, *, partial=False):
    manifest_path = verified_manifest_path(exchange, job)
    node = manifest_node()
    command = [node['executable'], manifest_path.with_name('verify_discovery.mjs'), manifest_path, exchange / 'artifacts']
    if partial:
        command.append('--partial')
    try:
        result = subprocess.run(command, input=json.dumps(job).encode(), env=node_planning_environment(), timeout=120, capture_output=True)
    except subprocess.TimeoutExpired as error:
        raise RunnerError('Independent XCTest discovery verification timed out') from error
    if result.returncode:
        failure = RunArtifactError if result.returncode == 2 else RunnerError
        raise failure(result.stderr.decode(errors='replace').strip()[-2000:])
    return json.loads(result.stdout)


def verify_run_archive(exchange, job, report):
    if report.get('status') == 'passed':
        verified = verify_run_result(exchange, job)
    else:
        if report.get('incompleteArtifacts') is True:
            return
        stages = report.get('stages', [])
        if not isinstance(stages, list) or not all(isinstance(stage, dict) for stage in stages):
            raise RunArtifactError('Invalid stage inventory in guest report')
        if ('diagnosticInventorySHA256' not in report and
                not any(stage.get('startedAt') or stage['status'] in ('passed', 'failed') for stage in stages)):
            return
        verified = verify_run_result(exchange, job, partial=True)
    run_archive_identity(exchange / 'artifacts', verified.get('artifacts') if isinstance(verified, dict) else None)


def run_archive_identity(artifacts, inventory):
    if (not isinstance(inventory, dict) or not isinstance(inventory.get('files'), dict) or
            not inventory['files'] or not isinstance(inventory.get('directories'), dict)):
        raise RunArtifactError('The run result has no verified artifact inventory')
    files, directories = inventory['files'], inventory['directories']
    for name in [*files, *directories]:
        if (not isinstance(name, str) or not Path(name).parts or '\0' in name or Path(name).is_absolute() or
                Path(name).as_posix() != name or '..' in Path(name).parts):
            raise RunArtifactError('The verified artifact inventory contains an invalid path')
    if any(type(size) is not int or size < 0 for size in files.values()):
        raise RunArtifactError('The verified artifact inventory contains an invalid file size')
    if any(not isinstance(value, str) or not re.fullmatch(r'[a-f0-9]{64}', value) for value in directories.values()):
        raise RunArtifactError('The verified artifact inventory contains an invalid directory digest')
    digest = hashlib.sha256()
    digest.update(json.dumps(inventory, sort_keys=True, separators=(',', ':')).encode())

    def artifact_info(path, *, directory=False):
        if not path.is_absolute() or path.resolve() != path:
            raise RunArtifactError(f'Run artifact path is not canonical: {path}')
        info = path.lstat()
        if info.st_uid != os.getuid() or not (stat.S_ISDIR(info.st_mode) if directory else stat.S_ISREG(info.st_mode)):
            raise RunArtifactError(f'Unsafe run artifact: {path}')
        return info

    def fingerprint(path, info):
        # APFS file identity and change time detect replacement or in-place edits without rereading large bundles.
        digest.update(json.dumps([str(path.relative_to(artifacts)), info.st_dev, info.st_ino, info.st_size,
                                  info.st_mtime_ns, info.st_ctime_ns]).encode())

    def members(directory):
        with os.scandir(directory) as entries:
            for entry in sorted(entries, key=lambda item: item.name):
                info = entry.stat(follow_symlinks=False)
                if info.st_uid != os.getuid() or not (stat.S_ISREG(info.st_mode) or stat.S_ISDIR(info.st_mode)):
                    raise RunArtifactError(f'Unsafe run artifact: {entry.path}')
                if stat.S_ISDIR(info.st_mode):
                    yield from members(entry.path)
                else:
                    yield Path(entry.path), info

    try:
        for name, expected in sorted(files.items()):
            path = artifacts / name
            info = artifact_info(path)
            if info.st_size != expected:
                raise RunArtifactError(f'Run artifact size changed: {name} (expected {expected} bytes, found {info.st_size})')
            if not info.st_size and path.suffix != '.log':
                raise RunArtifactError(f'Empty run artifact: {name}')
            fingerprint(path, info)
        for name, expected in sorted(directories.items()):
            directory = artifacts / name
            artifact_info(directory, directory=True)
            entries = []
            for path, info in members(directory):
                fingerprint(path, info)
                entries.append(f'{path.relative_to(directory)}\0{info.st_size}\0'.encode())
            if hashlib.sha256(b''.join(sorted(entries))).hexdigest() != expected:
                raise RunArtifactError(f'The run archive is missing required artifacts or has changed sizes inside {name}')
    except FileNotFoundError as error:
        raise RunArtifactError(f'The run archive is missing required artifacts: {error.filename}') from error
    except (OSError, RuntimeError, ValueError) as error:
        raise RunArtifactError(f'Could not verify the run archive: {error}') from error
    return digest.hexdigest()


def job_selection(job):
    payload = job['payload']
    return {'signing': payload.get('signing', 'local'),
            **{key: payload[key] for key in ('stages', 'onlyTesting', 'configuration', 'approvalArgs', 'parserFuzzReplay',
                                            'wireFuzzReplay', 'runtimePlatforms', 'interactiveSafari', 'prepareSafari',
                                            'preparedSafari') if key in payload}}


def has_baseline_verification(record):
    verified = record.get('verifiedAt')
    return isinstance(verified, str) and bool(verified.strip()) and record.get('verificationSigningMode') == 'local'


def prepared_vm_record(state, source_vm, environment, *, candidate=False):
    candidate_path = state / 'candidate.json'
    pending = read_json(candidate_path) if candidate_path.exists() else {}
    if not isinstance(pending, dict):
        raise RunnerError('Invalid candidate metadata. Check the VM state directory.')
    if 'promotionPending' in pending:
        raise RunnerError('Baseline promotion is incomplete. Run setup to finish it before testing.')
    if candidate:
        record = pending or None
    else:
        baseline_path = state / 'baseline.json'
        record = read_json(baseline_path) if baseline_path.exists() else None
    if not isinstance(record, dict):
        raise RunnerError('No verified baseline. Run Scripts/test_vm.sh setup first; no host tests were started.')
    if not matches_source_vm(record, source_vm):
        raise RunnerError('Prepared VM belongs to another source VM; use the matching --vm and --state-dir')
    if candidate and not record.get('baseVerifiedAt'):
        raise RunnerError('Candidate base setup has not been verified. Run setup first; no host tests were started.')
    expected_macos = macos_identity(record.get('macos'))
    if candidate:
        require_vm_id(record)
    else:
        require_baseline_identity(record)
        if not has_baseline_verification(record):
            raise RunnerError('Baseline verification is missing. Re-run setup to verify the baseline.')
    require_guest_account(record)
    if record.get('environment') != environment:
        raise RunnerError('Pinned environment changed. Re-run setup to validate a new baseline.')
    if record.get('bootstrapSourceDigest') != bootstrap_source_digest():
        raise RunnerError('Guest bootstrap/environment changed. Re-run setup before testing.')
    validate_prepared_vm(state / ('candidate.vbvm' if candidate else 'baseline.vbvm'), environment)
    return record, expected_macos


def host_doctor(args, state, environment):
    checks = []
    def check(name, action):
        try:
            detail = action()
            checks.append({'name': name, 'status': 'passed', 'detail': detail})
        except (RunnerError, OSError, ValueError) as error:
            checks.append({'name': name, 'status': 'blocked', 'detail': str(error)})
    def source_vm():
        hardware = validate_vm(args.vm)['hardware']
        return {'cpuCount': hardware['cpuCount'], 'memoryBytes': hardware['memorySize']}
    check('vm', source_vm)
    check('disk', lambda: check_capacity(state, HOST_RESERVE_BYTES))
    check('manifestNode', manifest_node)
    def xcode():
        version = read_plist_dictionary(args.xcode / 'Contents/version.plist')
        installed = {'version': version.get('CFBundleShortVersionString'), 'buildVersion': version.get('ProductBuildVersion')}
        if (version.get('CFBundleShortVersionString'), version.get('ProductBuildVersion')) != (
                environment['xcode']['version'], environment['xcode']['buildVersion']):
            raise RunnerError(f'Installed Xcode {installed["version"]} ({installed["buildVersion"]}) does not match '
                              f'pinned Xcode {environment["xcode"]["version"]} ({environment["xcode"]["buildVersion"]}); '
                              'run Scripts/test_vm.sh upgrade-xcode --check, then upgrade-xcode')
        return {'installed': installed, 'pinned': environment['xcode']}
    check('xcode', xcode)
    def baseline():
        if os.path.lexists(state / 'macos-upgrade-active.json'):
            macos_upgrade_module().check_baseline_promotion(host_services(), state)
        record, macos = prepared_vm_record(state, args.vm, environment)
        tools = record.get('bootstrapTools')
        if (not isinstance(tools, dict) or set(tools) != set(BOOTSTRAP_TOOL_NAMES) or
                any(not isinstance(digest, str) or not re.fullmatch(r'[0-9a-f]{64}', digest) for digest in tools.values())):
            raise RunnerError('Baseline bootstrap tool hashes are missing or invalid. Re-run setup.')
        return {'verifiedAt': record['verifiedAt'], 'vmId': record['vmId'],
                'verificationSigningMode': record['verificationSigningMode'], 'macos': macos}
    check('baseline', baseline)
    return {'version': 1, 'status': 'passed' if all(c['status'] == 'passed' for c in checks) else 'blocked',
            'scope': 'host prerequisites; guest readiness is verified during setup and each run',
            'checks': checks, 'sourceVM': str(args.vm), 'stateDirectory': str(state)}


def copy_provision_input(configuration, input_directory, destination):
    for group, keys in [('signing', ('p12Path', 'p12PasswordFile', 'keychainPasswordFile', 'proofKeyFile')),
                        ('autologin', ('passwordFile',))]:
        values = configuration.get(group, {})
        for key in keys:
            if key not in values:
                continue
            original = Path(values[key])
            if not original.is_absolute():
                original = input_directory / original
            contents = original.read_bytes()
            name = f'{group}-{key}'
            output = destination / name
            output.write_bytes(contents)
            output.chmod(0o600)
            values[key] = name
    signing = configuration.get('signing', {})
    profiles = []
    for index, value in enumerate(signing.get('profiles', [])):
        original = Path(value)
        if not original.is_absolute():
            original = input_directory / original
        name = f'profile-{index}{original.suffix}'
        shutil.copyfile(original, destination / name)
        profiles.append(name)
    if 'profiles' in signing:
        configuration['signing']['profiles'] = profiles
    for index, runtime in enumerate(configuration.get('runtimes', [])):
        if runtime.get('dmgPath'):
            original = Path(runtime['dmgPath'])
            if not original.is_absolute():
                original = input_directory / original
            name = f'runtime-{index}.dmg'
            checked(['/bin/cp', '-c', original, destination / name])
            runtime['dmgPath'] = name


def selected_console_user(args, record, supplied=None):
    supplied = supplied if supplied is not None else read_json(args.provision_config) if args.provision_config else {}
    configured = supplied.get('consoleUser')
    if ('consoleUser' in supplied and not isinstance(configured, str)) or args.guest_user == '' or configured == '':
        raise RunnerError('The selected guest console user is invalid')
    if args.guest_user is not None and configured is not None and args.guest_user != configured:
        raise RunnerError('--guest-user and provision-config consoleUser must agree')
    pending = record.get('pendingProvisioning', {})
    user = args.guest_user or configured or pending.get('consoleUser') or record.get('consoleUser') or 'wallet-test'
    if not valid_console_user(user):
        raise RunnerError('The selected guest console user is invalid')
    return user


def provisioning_inputs_requested(args, record):
    current_user = record.get('pendingProvisioning', {}).get('consoleUser') or record.get('consoleUser')
    return bool(args.provision_config or args.proof_key_bundle or getattr(args, 'provision_new_account', False) or
                args.guest_user is not None and args.guest_user != current_user)


def validate_guest_password_options(new_account, autologin):
    if new_account and isinstance(autologin, dict) and 'passwordFile' in autologin:
        raise RunnerError('New-account provisioning cannot be combined with autologin.passwordFile. '
                          'Omit that field to use the generated account password, or omit '
                          '--provision-new-account/provisionNewAccount to use an existing account.')


def pending_provisioning_package(state, record):
    pending = record['pendingProvisioning']
    if not isinstance(pending, dict) or not valid_guest_access_id(pending.get('id')):
        raise RunnerError('Pending guest provisioning identity is invalid')
    try:
        source = Path(pending['path'])
    except (KeyError, TypeError, ValueError):
        raise RunnerError('Pending guest provisioning identity is invalid')
    if (not source.is_absolute() or source.name != 'provision' or source.is_symlink() or
            source.resolve() != source or not source.is_relative_to(state / 'setup') or not source.is_dir() or
            source.stat().st_uid != os.getuid()):
        raise RunnerError('Pending provisioning must remain in its runner-owned setup directory')
    configuration = read_json(source / 'config.json')
    if (not isinstance(configuration, dict) or configuration.get('provisioningRequestID') != pending['id'] or
            configuration.get('vmId') != record['vmId'] or
            configuration.get('consoleUser') != pending.get('consoleUser')):
        raise RunnerError('Pending provisioning package does not match its recorded identity')
    if configuration.get('provisionNewAccount') and pending.get('initialAccountPasswordPath') != str(state / 'initial-guest-password'):
        raise RunnerError('Pending initial account provisioning has no matching private password path')
    validate_guest_password_options(configuration.get('provisionNewAccount'), configuration.get('autologin'))
    return source, configuration


def stage_provisioning(args, state, exchange, environment, record, binaries):
    destination = private_directory(exchange / 'provision')
    if record.get('pendingProvisioning') and not provisioning_inputs_requested(args, record):
        input_directory, supplied = pending_provisioning_package(state, record)
        staged_environment = {key: supplied.get(key) for key in environment}
        previous_runtimes = supplied.get('runtimes', [])
        if 'runtimes' in staged_environment:
            staged_environment['runtimes'] = [runtime_pin(runtime) for runtime in previous_runtimes]
        expected_tools = bootstrap_tool_hashes(binaries)
        for name in PROVISIONING_SOURCE_NAMES:
            expected_tools[name] = hash_regular_file(TOOLS / name)
        if (staged_environment == environment and all((input_directory / name).is_file() and
                hash_regular_file(input_directory / name) == digest for name, digest in expected_tools.items())):
            for item in input_directory.iterdir():
                with open_regular(item):
                    pass
                checked(['/bin/cp', '-c', item, destination / item.name])
            supplied['interactiveSetup'] = bool(getattr(args, 'interactive', False))
            atomic_json(destination / 'config.json', supplied)
            return supplied
    else:
        input_directory = args.provision_config.parent if args.provision_config else None
        supplied = read_json(args.provision_config) if args.provision_config else {}
    configuration = json.loads(json.dumps(environment))
    if not isinstance(supplied.get('provisionNewAccount', False), bool):
        raise RunnerError('provisionNewAccount must be a boolean')
    configuration.update({'vmId': record['vmId'], 'consoleUser': selected_console_user(args, record, supplied),
                          'provisionNewAccount': bool(getattr(args, 'provision_new_account', False) or supplied.get('provisionNewAccount', False)),
                          'interactiveSetup': bool(getattr(args, 'interactive', False)),
                          'initializeBuildData': record.get('buildDataInitializationAllowed', False)})
    validate_guest_password_options(configuration['provisionNewAccount'], supplied.get('autologin'))
    if input_directory or provisioning_inputs_requested(args, record):
        configuration['provisioningRequestID'] = str(uuid.uuid4())
    archive, archive_digest = cached_xcode_archive(state, args.xcode, environment)
    checked(['/bin/cp', '-c', archive, destination / 'Xcode.tar'])
    configuration['xcodeArchive'] = {'path': 'Xcode.tar', 'sha256': archive_digest}
    if input_directory:
        for key in ('signing', 'autologin'):
            if key in supplied:
                configuration[key] = supplied[key]
        requested_runtimes = {runtime['platform']: runtime for runtime in configuration['runtimes']}
        for override in supplied.get('runtimes', []):
            platform = override.get('platform') if isinstance(override, dict) else None
            if not isinstance(platform, str) or platform not in requested_runtimes:
                raise RunnerError('Provisioning runtime overrides must use distinct platforms from environment.json')
            runtime = requested_runtimes.pop(platform)
            fields = ('version', 'buildVersion')
            if 'provisioningRequestID' not in supplied:
                fields = [key for key in fields if key in override]
            if 'dmgPath' in override and all(override.get(key) == runtime[key] for key in fields):
                runtime['dmgPath'] = override['dmgPath']
        copy_provision_input(configuration, input_directory, destination)
    if args.proof_key_bundle:
        proof_path = args.proof_key_bundle / 'Contents/Resources/AlchemyJWTRequestProofKey'
        with open_regular(proof_path) as file:
            proof = file.read()
        expected = (ROOT / 'Scripts/alchemy_jwt_request_proof_key.sha256').read_text().strip()
        if len(proof) != 43 or hashlib.sha256(proof).hexdigest() != expected:
            raise RunnerError('App bundle proof key does not match the repository fingerprint')
        (destination / 'proof-key').write_bytes(proof)
        (destination / 'proof-key').chmod(0o600)
        configuration.setdefault('signing', {})['proofKeyFile'] = 'proof-key'
    for name in (*PROVISIONING_SOURCE_NAMES, 'guest_runner', 'guest_bootstrap.mjs'):
        shutil.copyfile(TOOLS / name, destination / name)
    shutil.copyfile(binaries / 'VMGuestAgent', destination / 'VMGuestAgent')
    shutil.copyfile(ROOT / 'Scripts/alchemy_jwt_request_proof_key.sha256',
                    destination / 'alchemy_jwt_request_proof_key.sha256')
    for name in ('provision_guest.sh', 'guest_runner', 'VMGuestAgent'):
        (destination / name).chmod(0o755)
    atomic_json(destination / 'config.json', configuration)
    return configuration


def setup_provisioning_issue(result, vm_id, console_user, request_id=None):
    identity = result.get('identity', {})
    if identity.get('vmId') != vm_id or identity.get('consoleUser') != console_user:
        return 'guest_account_does_not_match_requested_setup'
    if request_id is not None:
        receipt = result.get('preflight', {}).get('provisioning', {})
        if (receipt.get('vmId') != vm_id or receipt.get('consoleUser') != console_user or
                receipt.get('appliedRequestID') != request_id):
            return 'requested_guest_provisioning_not_applied'
    return None


def clear_applied_provisioning_packages(state, vm_id, request_id):
    if request_id is None:
        return
    for directory in (state / 'setup').glob('setup-*/provision'):
        if directory.is_symlink() or directory.resolve() != directory or directory.stat().st_uid != os.getuid():
            continue
        config_path = directory / 'config.json'
        if not config_path.exists():
            continue
        configuration = read_json(config_path)
        if configuration.get('vmId') == vm_id and configuration.get('provisioningRequestID') == request_id:
            shutil.rmtree(directory)


def stop_owned_process(process, stop_file):
    try:
        stop_file.touch(exist_ok=True)
    except OSError:
        process.terminate()
    try:
        process.wait(timeout=40)
    except subprocess.TimeoutExpired:
        process.terminate()
        try:
            process.wait(timeout=10)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()


@contextlib.contextmanager
def clone_cancellation_signals():
    original_handlers = {}
    def interrupt(signum, frame):
        raise KeyboardInterrupt
    try:
        for signum in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            original_handlers[signum] = signal.signal(signum, interrupt)
        yield
    finally:
        for signum, handler in original_handlers.items():
            signal.signal(signum, handler)


def register_operation(state, vm, exchange, run_id, phase, previous=None, *, clone_owned=False):
    path = state / 'active.json'
    identity = {'runId': run_id, 'vm': str(vm), 'exchange': str(exchange), 'ownerPID': os.getpid()}
    if path.exists():
        active = read_json(path)
        if any(active.get(key) != value for key, value in identity.items()):
            if (previous is None or active.get('runId') != previous[0] or
                    active.get('exchange') != str(previous[1]) or active.get('vm') != str(vm) or
                    active.get('ownerPID') != os.getpid()):
                raise RunnerError('Another operation owns the active VM record')
            active.update(identity)
    else:
        active = {'version': 1, **identity, 'startedAt': datetime.datetime.now(datetime.timezone.utc).isoformat()}
    active['phase'] = phase
    active.pop('acceptedResultSHA256', None)
    active.pop('pendingSafariReviewSHA256', None)
    active.pop('artifactsExported', None)
    active.pop('pendingTermination', None)
    if clone_owned:
        active['cloneOwned'] = True
    atomic_json(path, active)


def clear_owned_operation(state, run_id):
    path = state / 'active.json'
    if path.exists():
        active = read_json(path)
        if active.get('runId') == run_id and active.get('ownerPID') == os.getpid():
            path.unlink()


def is_recovery_operation(state, active):
    run_id = active.get('runId')
    return (isinstance(run_id, str) and run_id.startswith('recovery-') and
            active.get('exchange') == str(state / 'results' / run_id) and active.get('cloneOwned') is not True)


def retain_clone_diagnostics(active):
    if active.get('phase') == 'preparing' or active.get('artifactsExported') is True:
        return False
    receipt = Path(active['exchange']) / 'retained-vm.json'
    atomic_json(receipt, {'version': 1, 'runId': active['runId'], 'vm': active['vm'],
                          'reason': 'artifacts_not_collected'})
    print(f'Diagnostics remain in the stopped VM: {active["vm"]}\nRetention record: {receipt}', flush=True)
    return True


def accepted_operation_result(active):
    expected = active.get('acceptedResultSHA256')
    if not expected:
        return False
    path = Path(active['exchange']) / 'artifacts/result.json'
    try:
        result = read_json(path)
        return (isinstance(result, dict) and result.get('runId') == active['runId'] and result.get('finishedAt') and
                result.get('status') in ('passed', 'failed', 'blocked', 'cancelled') and hash_regular_file(path) == expected)
    except (OSError, ValueError, RunnerError):
        return False


def completed_setup_result(state, active):
    if active.get('vm') != str(state / 'candidate.vbvm') or not accepted_operation_result(active):
        return False
    result_path = Path(active['exchange']) / 'artifacts/result.json'
    result = read_json(result_path)
    if result.get('status') != 'passed' or result.get('hostTermination'):
        return False
    for path in (state / 'candidate.json', state / 'baseline.json'):
        if not path.exists():
            continue
        record = read_json(path)
        if not isinstance(record, dict) or not (record.get('promotionPending') or record.get('verifiedAt')):
            continue
        if record.get('validationResult') == str(result_path):
            return True
        if (record.get('safariPreparationResult') == str(result_path) and
                isinstance(record.get('safariPreparation'), dict) and
                record.get('safariPreparation', {}).get('preparationRunID') == active['runId']):
            return True
    return False


def operation_stop_record(exchange, run_id):
    path = exchange / 'stop.json'
    if not path.exists():
        return None
    value = read_json(path)
    if (not isinstance(value, dict) or set(value) != {'version', 'runId', 'requestCount'} or
            type(value['version']) is not int or value['version'] != 1 or
            not isinstance(value['runId'], str) or type(value['requestCount']) is not int or
            not 0 <= value['requestCount'] <= 2):
        raise RunnerError('Invalid host stop record')
    return value if value['runId'] == run_id else None


def operation_stop_requested(exchange, run_id):
    return operation_stop_record(exchange, run_id) is not None


def publish_stop(exchange, run_id, *, requested=False):
    descriptor = os.open(exchange / 'stop.lock', os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    try:
        info = os.fstat(descriptor)
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or
                info.st_nlink != 1 or info.st_mode & 0o077):
            raise RunnerError('Invalid host stop lock')
        fcntl.flock(descriptor, fcntl.LOCK_EX)
        current = operation_stop_record(exchange, run_id)
        if current is None and (exchange / 'stop.json').exists():
            raise RunnerError('Host stop record belongs to another operation')
        count = current['requestCount'] if current else 0
        atomic_json(exchange / 'stop.json', {'version': 1, 'runId': run_id,
                                           'requestCount': min(2, count + int(requested))})
    finally:
        os.close(descriptor)


def prepare_interrupted_result(exchange, run_id, reason, guest_failure=None, host_error=None, *, verify_export=False):
    result_path = exchange / 'artifacts/result.json'
    guest_report = result_path.exists()
    planned_path = result_path.with_name('planned-result.json')
    invalid_result = result_path.with_name('guest-result-invalid.json')
    if guest_report:
        try:
            result = read_json(result_path)
            if not isinstance(result, dict) or result.get('runId') != run_id:
                raise ValueError('Invalid guest report identity')
        except ValueError:
            result_path.replace(invalid_result)
            guest_report = False
    if not guest_report:
        result = read_json(planned_path) if planned_path.exists() else {}
    if result and result.get('runId') != run_id:
        raise RunnerError('Guest returned a result for a different run')
    if result and guest_report and not result.get('hostTermination'):
        completed = bool(result.get('finishedAt'))
        original = 'guest-result-after-stop.json' if completed else 'guest-result-interrupted.json'
        atomic_json(result_path.with_name(original), result)
        result['guestResultAfterStop' if completed else 'interruptedGuestResult'] = original
    elif result and not guest_report:
        job = read_json(exchange / 'job.json')
        if (result.get('origin') != 'host-plan' or result.get('status') != 'planned' or
                job.get('runId') != run_id or result.get('vmId') != job.get('vmId') or
                result.get('source') != job.get('source') or
                result.get('jobSHA256') != hash_regular_file(exchange / 'job.json') or
                hash_regular_file(exchange / 'snapshot-manifest.json') != result['source']['sha256']):
            raise RunnerError('The planned inventory does not match the interrupted job and source snapshot')
        result['plannedResult'] = planned_path.name
    job_path = exchange / 'job.json'
    job = read_json(job_path) if job_path.exists() else None
    if job is not None:
        if job.get('runId') != run_id:
            raise RunnerError('The interrupted job belongs to a different run')
        if isinstance(job.get('payload'), dict):
            result['selection'] = job_selection(job)
    if (verify_export and guest_report and
            (result.get('kind') == 'run' or job and job.get('kind') == 'run')):
        try:
            if not job or job.get('kind') != 'run':
                raise RunArtifactError('The interrupted run has no matching job for archive verification')
            verify_run_archive(exchange, job, result)
        except (RunnerError, OSError, ValueError, TypeError, KeyError) as error:
            result['incompleteArtifacts'] = True
            host_error = f'{host_error}\n{error}' if host_error else str(error)
    finished_at = datetime.datetime.now(datetime.timezone.utc).isoformat()
    status = ('cancelled' if reason == 'cancelled' else
              'failed' if reason in ('timed_out', 'guest_launch_failed', 'guest_exited_without_result', 'guest_exchange_failed',
                                    'vm_clone_failed', 'vm_launch_failed', 'host_preparation_failed',
                                    'host_monitor_failed', 'guest_artifacts_incomplete') else 'blocked')
    result.update({'version': 1, 'runId': run_id, 'status': status, 'reason': reason,
                   'finishedAt': finished_at, 'hostTermination': {'reason': reason, 'finishedAt': finished_at}})
    for stage in result.get('stages', []):
        if stage.get('status') not in ('passed', 'failed', 'blocked', 'cancelled'):
            stage.update({'status': 'cancelled' if reason == 'cancelled' else 'blocked',
                          'reason': reason, 'finishedAt': finished_at})
    counts = {outcome: sum(stage.get('status') == outcome for stage in result.get('stages', []))
              for outcome in ('passed', 'failed', 'blocked', 'cancelled')}
    summary = result.setdefault('summary', {})
    summary.update({'status': status, 'counts': counts})
    summary.setdefault('issues', []).append(f'Host terminated the run: {reason}')
    coverage = result.setdefault('coverage', {})
    coverage.update({'status': 'partial', 'fullSuiteVerified': False})
    incomplete = {stage['id']: stage for stage in coverage.get('incompleteStages', [])}
    for stage in result.get('stages', []):
        if stage.get('status') != 'passed':
            incomplete[stage['id']] = {'id': stage['id'], 'status': stage['status']}
    coverage['incompleteStages'] = list(incomplete.values())
    if guest_failure:
        result['guestFailure'] = guest_failure
    if host_error:
        result['hostTermination']['error'] = host_error
    status_path = exchange / 'vm-status.json'
    invalid_status = status_path.with_name('vm-status-invalid.json')
    if status_path.exists():
        try:
            status = read_json(status_path)
            if not isinstance(status, dict):
                raise ValueError('Invalid VM status record')
            result['vm'] = status
        except ValueError:
            status_path.replace(invalid_status)
    if invalid_result.exists():
        result['invalidGuestResult'] = invalid_result.name
    if invalid_status.exists():
        result['invalidVMStatus'] = invalid_status.name
    return result


def finalize_interrupted_result(exchange, run_id, reason, guest_failure=None, host_error=None, *, verify_export=False):
    result = prepare_interrupted_result(exchange, run_id, reason, guest_failure, host_error, verify_export=verify_export)
    atomic_json(exchange / 'artifacts/result.json', result)
    return result


def finalize_owned_interruption(state, exchange, run_id, reason, guest_failure=None, host_error=None, *, verify_export=False):
    path = state / 'active.json'
    active = read_json(path)
    if (active.get('runId') != run_id or active.get('exchange') != str(exchange) or
            active.get('ownerPID') != os.getpid()):
        raise RunnerError('Another operation owns the interrupted VM record')
    active.pop('acceptedResultSHA256', None)
    active['pendingTermination'] = {'reason': reason, 'guestFailure': guest_failure, 'hostError': host_error}
    atomic_json(path, active)
    return finalize_interrupted_result(exchange, run_id, reason, guest_failure, host_error, verify_export=verify_export)


def monitor_vm(args, state, vm, exchange, run_id, binaries, environment, timeout, provision_password=None,
               *, keep_operation=False, previous_stops=(), setup_hook=None, expected_macos=None):
    result = monitor_owned_vm(args, state, vm, exchange, run_id, binaries, environment, timeout,
                              provision_password, previous_stops=previous_stops, setup_hook=setup_hook)
    path = state / 'active.json'
    active = read_json(path)
    if (active.get('runId') != run_id or active.get('exchange') != str(exchange) or
            active.get('ownerPID') != os.getpid()):
        raise RunnerError('Another operation owns the completed VM record')
    result_path = exchange / 'artifacts/result.json'
    if read_json(result_path) != result:
        raise RunnerError('The completed report changed before the host could accept it')
    exported = setup_hook is not None and setup_hook.exchange_complete is True
    if (expected_macos is not None and result.get('status') == 'passed' and
            not macos_attested(result.get('preflight', {}), expected_macos)):
        result = finalize_owned_interruption(state, exchange, run_id, 'guest_macos_does_not_match_verified_baseline',
                                             verify_export=exported)
        active = read_json(path)
    elif (not active.get('pendingTermination') and (result.get('status') == 'passed' or exported) and
          (args.command == 'run' or (exchange / 'job.json').exists())):
        try:
            job = read_json(exchange / 'job.json')
            if job['kind'] == 'run':
                verify_run_archive(exchange, job, result)
        except (RunnerError, OSError, ValueError, TypeError, KeyError) as error:
            exported = False
            if result.get('status') == 'passed':
                failure_reason = 'guest_artifacts_incomplete' if isinstance(error, RunArtifactError) else 'guest_discovery_does_not_match_test_plan'
                result = finalize_owned_interruption(state, exchange, run_id, failure_reason, host_error=str(error))
                active = read_json(path)
            else:
                result.update({'incompleteArtifacts': True, 'artifactError': str(error)})
                atomic_json(result_path, result)
    active['acceptedResultSHA256'] = hash_regular_file(result_path)
    if active.get('phase') == 'preparing' or (exported and result.get('incompleteArtifacts') is not True):
        active['artifactsExported'] = True
    atomic_json(path, active)
    if not keep_operation:
        clear_owned_operation(state, run_id)
    return result


def monitor_owned_vm(args, state, vm, exchange, run_id, binaries, environment, timeout, provision_password=None,
                     *, previous_stops=(), setup_hook=None):
    setup_window = args.command == 'setup' and getattr(args, 'interactive', False)
    safari_window = args.command == 'run' and getattr(args, 'interactive_safari', False)
    host_binary = setup_viewer_binary(state, binaries, safari=safari_window) if setup_window or safari_window else Path(binaries) / 'VMHost'
    status_path = exchange / 'vm-status.json'
    stop_file = exchange / 'vm-stop'
    register_operation(state, vm, exchange, run_id, 'preparing')
    command = [str(host_binary), '--vm', str(vm),
               '--status', str(status_path), '--stop-file', str(stop_file), '--owner-pid', str(os.getpid())]
    if setup_window:
        command.append('--setup-window')
    if safari_window:
        command.append('--safari-window')
    if provision_password:
        command += ['--provision-user', args.guest_user, '--provision-password-file', str(provision_password)]
    result_path = exchange / 'artifacts/result.json'
    deadline = time.monotonic() + timeout
    cancelled = False
    cancellation_signals = 0
    stop_scopes = tuple(dict.fromkeys(((exchange, run_id), *previous_stops)))
    original_handlers = {}
    def cancel(signum, _):
        nonlocal cancelled, cancellation_signals
        cancelled = True
        cancellation_signals += 1
    def cancellation_requested():
        return cancelled or any(operation_stop_requested(*scope) for scope in stop_scopes)
    def result_exported(result):
        return (setup_hook is None or result.get('kind') == 'prepare' or
                setup_hook.exchange_complete is True)
    def interruption_reason():
        if cancellation_requested():
            return 'cancelled'
        if time.monotonic() >= deadline:
            return 'guest_access_required' if args.command == 'setup' else 'timed_out'
        return None
    for signum in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        original_handlers[signum] = signal.signal(signum, cancel)
    reason = None
    guest_failure = None
    capacity_error = None
    process = None
    shutdown_confirmed = False
    accepted_result = False
    finalizing = False
    def failure_reason(error):
        if cancelled or isinstance(error, KeyboardInterrupt):
            return 'cancelled'
        if reason:
            return reason
        try:
            interrupted = interruption_reason()
        except (RunnerError, OSError, ValueError):
            interrupted = None
        return interrupted or ('host_monitor_failed' if process is not None else 'vm_launch_failed')
    def finish(reason, host_error=None):
        nonlocal finalizing
        finalizing = True
        verify_export = setup_hook is not None and setup_hook.exchange_complete is True
        return finalize_owned_interruption(state, exchange, run_id, reason, guest_failure, host_error, verify_export=verify_export)
    try:
        if interruption_reason() == 'cancelled':
            return finish('cancelled')
        with open(exchange / 'vm.log', 'ab', buffering=0) as log:
            register_operation(state, vm, exchange, run_id, 'starting')
            try:
                process = subprocess.Popen(command, stdout=log, stderr=log, start_new_session=True)
            except OSError:
                if getattr(args, 'safari_activation', False):
                    register_operation(state, vm, exchange, run_id, 'preparing')
                raise
            try:
                while process.poll() is None:
                    reason = interruption_reason()
                    if reason:
                        break
                    if setup_hook is not None:
                        prepared = setup_hook.poll()
                        if prepared is not None and prepared['status'] != 'passed':
                            reason = prepared.get('reason') if prepared.get('reason') in (
                                'guest_launch_failed', 'guest_exited_without_result') else 'guest_exchange_failed'
                            guest_failure = prepared
                            break
                        if prepared is not None:
                            atomic_json(result_path, {'version': 1, 'runId': run_id, 'kind': 'prepare',
                                'finishedAt': datetime.datetime.now(datetime.timezone.utc).isoformat(), **prepared})
                    if result_path.exists():
                        result = read_json(result_path)
                        if not isinstance(result, dict):
                            raise RunnerError('Guest returned an invalid report')
                        if result.get('runId') != run_id:
                            raise RunnerError('Guest returned a result for a different run')
                        if (result.get('finishedAt') and result.get('status') in ('passed', 'failed', 'blocked', 'cancelled') and
                                result_exported(result)):
                            reason = interruption_reason()
                            if reason:
                                break
                            accepted_result = True
                            break
                    if status_path.exists():
                        status = read_json(status_path)
                        if not isinstance(status, dict):
                            raise RunnerError('VM returned an invalid status record')
                    try:
                        check_capacity(state, HOST_RESERVE_BYTES)
                    except RunnerError as error:
                        reason = 'host_disk_reserve_reached'
                        capacity_error = str(error)
                        break
                    time.sleep(1)
                if reason is None and not accepted_result:
                    reason = interruption_reason() or 'vm_exited'
            except (RunnerError, OSError, ValueError, KeyboardInterrupt) as error:
                reason = failure_reason(error)
                raise
            finally:
                try:
                    if process.poll() is None and not accepted_result:
                        publish_stop(exchange, run_id)
                        def collection_interrupted():
                            requests = sum(record['requestCount'] for scope in stop_scopes
                                           if (record := operation_stop_record(*scope)) is not None)
                            return requests + cancellation_signals > (1 if reason == 'cancelled' else 0)
                        if setup_hook is not None:
                            setup_hook.request_stop()
                        stop_started = time.monotonic()
                        cancel_deadline = stop_started + 20
                        collection_deadline = stop_started + STOP_FINALIZATION_SECONDS + STOP_EXPORT_SECONDS + STOP_EXTRACT_SECONDS
                        collection_phases = set()
                        while time.monotonic() < cancel_deadline and process.poll() is None:
                            if collection_interrupted():
                                break
                            if setup_hook is not None:
                                prepared = setup_hook.poll()
                                if prepared is not None and prepared['status'] != 'passed':
                                    guest_failure = prepared
                                    break
                                transport = getattr(setup_hook, 'transport', None)
                                if transport is not None:
                                    phase = getattr(transport, 'phase', None)
                                    if (getattr(transport, 'observed_launch', False) or
                                            getattr(transport, 'final_seen', False) or phase in ('export', 'extract')):
                                        cancel_deadline = max(cancel_deadline, stop_started + STOP_FINALIZATION_SECONDS)
                                    if phase in ('export', 'extract') and phase not in collection_phases:
                                        collection_phases.add(phase)
                                        seconds = STOP_EXPORT_SECONDS if phase == 'export' else STOP_EXTRACT_SECONDS
                                        cancel_deadline = min(collection_deadline, max(cancel_deadline, time.monotonic() + seconds))
                            if collection_interrupted():
                                break
                            if result_path.exists():
                                progress = read_json(result_path)
                                if isinstance(progress, dict) and progress.get('finishedAt') and result_exported(progress):
                                    break
                            if setup_hook is not None:
                                try:
                                    check_capacity(state, HOST_RESERVE_BYTES)
                                except RunnerError as error:
                                    capacity_error = str(error)
                                    break
                            time.sleep(1)
                        if time.monotonic() >= cancel_deadline and collection_phases and not setup_hook.exchange_complete:
                            guest_failure = {'status': 'failed', 'reason': 'guest_artifact_collection_timeout',
                                             'phase': getattr(getattr(setup_hook, 'transport', None), 'phase', None)}
                finally:
                    try:
                        if setup_hook is not None:
                            setup_hook.cancel()
                    finally:
                        if process.poll() is None:
                            stop_owned_process(process, stop_file)
                        shutdown_confirmed = True
        if accepted_result:
            return finish('cancelled') if cancellation_requested() else result
        if result_path.exists():
            completed = read_json(result_path)
            if not isinstance(completed, dict):
                raise RunnerError('Guest returned an invalid report')
            if reason == 'vm_exited':
                reason = interruption_reason() or reason
            if (reason == 'vm_exited' and completed.get('runId') == run_id and completed.get('finishedAt') and
                    completed.get('status') in ('passed', 'failed', 'blocked', 'cancelled') and result_exported(completed)):
                return completed
        return finish(reason, capacity_error)
    except (RunnerError, OSError, ValueError, KeyboardInterrupt) as error:
        if finalizing or process is not None and not shutdown_confirmed and process.poll() is None:
            raise
        return finish(failure_reason(error), str(error) or type(error).__name__)
    finally:
        for signum, handler in original_handlers.items():
            signal.signal(signum, handler)


def new_exchange(state, prefix):
    run_id = prefix + '-' + datetime.datetime.now(datetime.timezone.utc).strftime('%Y%m%dT%H%M%SZ') + '-' + uuid.uuid4().hex[:8]
    exchange = private_directory(state / ('setup' if prefix == 'setup' else 'results') / run_id)
    (exchange / 'artifacts').mkdir()
    return run_id, exchange


def approval_replay_options(arguments):
    if not isinstance(arguments, list) or not all(isinstance(arg, str) for arg in arguments):
        raise RunnerError('Invalid approval arguments')
    timeout = None
    for index, argument in enumerate(arguments):
        if argument == '--timeout-ms':
            if index + 1 == len(arguments) or not re.fullmatch(r'[0-9]+|0x[0-9a-f]+', arguments[index + 1], re.I):
                raise RunnerError('Invalid approval timeout')
            timeout = arguments[index + 1]
    options = ['--timeout-ms', timeout] if timeout is not None else []
    if '--no-minimize' in arguments:
        options.append('--no-minimize')
    return options


def reject_replay_constant(_):
    raise ValueError('Replay metadata must use JSON number syntax')


def approval_replay_bytes(path):
    contents = bounded_json_bytes(path, 'Replay JSON')
    try:
        json.loads(contents.decode('utf-8'), parse_constant=reject_replay_constant)
    except (ValueError, RecursionError) as error:
        raise RunnerError('Approval replay must contain valid UTF-8 JSON within decoder limits') from error
    return contents


def print_failure_replays(state, original, *, recovered=None):
    failures = (recovered or original) / 'artifacts/failures'
    replays = sorted(failures.glob('approval.*/*/replay.json'))
    replays.extend(sorted(failures.glob('fuzz.*/*/replay.json')))
    if not replays:
        return
    try:
        plan = read_json(original / 'artifacts/planned-result.json')
        target = plan.get('runTarget') if isinstance(plan, dict) else None
        if (not isinstance(target, dict) or plan.get('origin') != 'host-plan' or
                plan.get('runId') != original.name or plan.get('jobSHA256') != hash_regular_file(original / 'job.json') or
                not isinstance(plan.get('selection'), dict) or
                type(target.get('candidate')) is not bool or
                any(not isinstance(target.get(key), str) or not Path(target[key]).is_absolute()
                    for key in ('sourceVM', 'xcode'))):
            raise RunnerError('Invalid replay target')
        options = approval_replay_options(plan['selection'].get('approvalArgs', []))
    except (OSError, ValueError, RunnerError):
        print(f'Cannot verify the original VM settings for replays in {failures}', file=sys.stderr)
        return
    command = ['Scripts/test_vm.sh', '--state-dir', str(state)]
    if Path(target['sourceVM']) != DEFAULT_VM:
        command.extend(['--vm', target['sourceVM']])
    if target['xcode'] != '/Applications/Xcode.app':
        command.extend(['--xcode', target['xcode']])
    command.extend(['run', 'all'])
    if target['candidate']:
        command.append('--candidate')
    for replay in replays:
        stage = replay.parent.parent.name
        approval = re.fullmatch(r'approval\.(?:(?:systematic|soak)-)?(debug|release)', stage)
        if not approval and not re.fullmatch(r'fuzz\.(?:default|regressions|seed-[0-9]+|replay)', stage):
            continue
        try:
            if not replay.is_file() or replay.resolve() != replay:
                raise RunnerError('Expected a regular file at its canonical path')
            if approval:
                approval_replay_bytes(replay)
                arguments = ['--stage', 'approval', '--configuration', approval[1].capitalize(),
                             '--approval-arg=--replay', f'--approval-arg={replay}']
                arguments.extend(f'--approval-arg={option}' for option in options)
            else:
                fuzz_replay_bytes(replay, wire=True)
                arguments = ['--stage', 'fuzz', '--wire-fuzz-replay', str(replay)]
        except (OSError, RuntimeError, RunnerError) as error:
            print(f'Skipping {"approval" if approval else "wire"} replay {replay}: {error}', file=sys.stderr)
            continue
        print(f'Replay: {shlex.join(command + arguments)}')


def stage_approval_arguments(arguments, exchange):
    arguments = list(arguments)
    for flag in ('--worker', '--failure-dir', '--scratch-dir'):
        if flag in arguments:
            raise RunnerError(f'{flag} is managed inside the guest; use the run results directory')
    if '--replay' in arguments:
        index = arguments.index('--replay')
        if arguments.count('--replay') != 1 or index + 1 >= len(arguments):
            raise RunnerError('Supply exactly one replay JSON path')
        source = Path(arguments[index + 1]).expanduser()
        contents = approval_replay_bytes(source)
        destination = private_directory(exchange / 'inputs') / 'approval-replay.json'
        destination.write_bytes(contents)
        arguments[index + 1] = '/Volumes/BigWalletBuild/Exchange/inputs/approval-replay.json'
    return arguments


def fuzz_replay_bytes(path, *, wire):
    name = 'Wire protocol' if wire else 'Native parser'
    contents = bounded_json_bytes(Path(path).expanduser(), f'{name} replay JSON')
    def bounded_number(conversion):
        def parse(value):
            if len(value) > 128:
                raise ValueError('Replay metadata number exceeds its bound')
            return conversion(value)
        return parse
    try:
        artifact = json.loads(contents.decode('utf-8'), parse_int=bounded_number(int),
                              parse_float=bounded_number(float), parse_constant=reject_replay_constant)
    except (ValueError, RecursionError) as error:
        raise RunnerError(f'{name} replay must contain valid UTF-8 JSON within decoder limits') from error
    if wire:
        cases = [artifact.get('case')] if isinstance(artifact, dict) else artifact
        if not isinstance(cases, list) or not cases or any(
                not isinstance(case, dict) or not isinstance(case.get('type'), str) or
                not isinstance(case.get('json'), str) or not isinstance(case.get('expectedValid', True), bool)
                for case in cases):
            raise RunnerError('Wire protocol replay requires a saved failure or a nonempty array of wire cases')
    elif not isinstance(artifact, dict):
        raise RunnerError('Native parser replay must contain one JSON artifact')
    return contents


def stage_fuzz_replay(path, exchange, *, wire):
    contents = fuzz_replay_bytes(path, wire=wire)
    filename = 'wire-fuzz-replay.json' if wire else 'parser-fuzz-replay.json'
    destination = private_directory(exchange / 'inputs') / filename
    destination.write_bytes(contents)
    return {'path': f'/Volumes/BigWalletBuild/Exchange/inputs/{filename}',
            'sha256': hashlib.sha256(contents).hexdigest()}


def finish_safari_review(state, active, record):
    exchange = Path(active['exchange'])
    report = exchange / 'artifacts/result.json'
    reviewed = active['pendingSafariReviewSHA256']
    original = active['acceptedResultSHA256']
    attempt = record['safariActivationAttempt']
    if attempt.get('resultSHA256') not in (original, reviewed):
        raise RunnerError('The Safari attempt no longer matches the reviewed report')
    if hash_regular_file(report) == original:
        pending = exchange / 'safari-review.json'
        if hash_regular_file(pending) != reviewed:
            raise RunnerError('The pending Safari review changed before publication')
        pending.replace(report)
    if not accepted_operation_result({**active, 'acceptedResultSHA256': reviewed}):
        raise RunnerError('The reviewed Safari report no longer matches its recorded identity')
    if attempt['resultSHA256'] != reviewed:
        attempt['resultSHA256'] = reviewed
        atomic_json(state / 'candidate.json', record)
    active['acceptedResultSHA256'] = active.pop('pendingSafariReviewSHA256')
    atomic_json(state / 'active.json', active)


def publish_safari_review(state, active, record, result):
    if not accepted_operation_result(active) or active['runId'] != result['runId']:
        raise RunnerError('The accepted Safari report changed during validation')
    pending = Path(active['exchange']) / 'safari-review.json'
    atomic_json(pending, result)
    active['pendingSafariReviewSHA256'] = hash_regular_file(pending)
    atomic_json(state / 'active.json', active)
    finish_safari_review(state, active, record)


def recover_safari_attempt(state, active):
    candidate = state / 'candidate.vbvm'
    record_path = state / 'candidate.json'
    run_id = active['runId']
    exchange = state / 'results' / run_id
    if (active.get('vm') != str(candidate) or active.get('exchange') != str(exchange) or
            active.get('artifactsExported') is not True or not record_path.exists() or
            not run_id.startswith(('setup-validation-', 'setup-safari-preparation-'))):
        return False
    record = read_json(record_path)
    attempt = record.get('safariActivationAttempt')
    if (not isinstance(attempt, dict) or attempt.get('runId') != run_id or
            attempt.get('result') != str(exchange / 'artifacts/result.json') or
            not candidate.is_dir() or candidate.is_symlink()):
        return False
    info = candidate.lstat()
    if record.get('safariActivationFileID') != [info.st_dev, info.st_ino]:
        return False
    if active.get('pendingSafariReviewSHA256'):
        finish_safari_review(state, active, record)
    elif not accepted_operation_result(active):
        return False
    if 'resultSHA256' not in attempt and attempt.get('artifactsExported') is False:
        attempt.update(artifactsExported=True, resultSHA256=active['acceptedResultSHA256'])
        atomic_json(record_path, record)
    return attempt.get('artifactsExported') is True and attempt.get('resultSHA256') == active['acceptedResultSHA256']


def reconcile_interrupted_operation(state):
    path = state / 'active.json'
    if not path.exists():
        return
    active = read_json(path)
    exchange = Path(active['exchange'])
    vm = Path(active['vm'])
    run_id = active.get('runId')
    if not isinstance(run_id, str) or re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._-]{0,127}', run_id) is None or '..' in run_id:
        raise RunnerError('Interrupted operation has an invalid run identity')
    if not any(exchange.resolve().is_relative_to(state / folder) for folder in ('results', 'setup')) or not vm.resolve().is_relative_to(state):
        raise RunnerError('Interrupted operation does not belong to this state directory')
    if is_recovery_operation(state, active):
        ensure_disk_idle(vm)
        recovery_module().cleanup_scratch(exchange)
    clone_identity = None
    if active.get('cloneOwned') is True and vm == state / 'runs' / (run_id + '.vbvm'):
        if vm.is_symlink() or vm.resolve() != vm:
            raise RunnerError('Interrupted clone path is not canonical; preserving it for inspection')
        if vm.exists():
            metadata = vm.lstat()
            if not stat.S_ISDIR(metadata.st_mode) or metadata.st_uid != os.getuid():
                raise RunnerError('Interrupted clone is not an owned directory; preserving it for inspection')
            clone_identity = (metadata.st_dev, metadata.st_ino, metadata.st_uid)
    publish_stop(exchange, active['runId'])
    (exchange / 'vm-stop').touch(exist_ok=True)
    ensure_disk_idle(vm)
    if active.get('phase') == 'cloning-safari':
        if vm != state / 'candidate.vbvm' or exchange != state / 'setup' / run_id or exchange.resolve() != exchange:
            raise RunnerError('The interrupted Safari clone is outside its setup exchange')
        remove_unpublished_safari_clone(exchange / SAFARI_CLONE_NAME)
    result_path = exchange / 'artifacts/result.json'
    try:
        result = read_json(result_path) if result_path.exists() else {}
        if not isinstance(result, dict):
            result = {}
    except ValueError:
        result = {}
    if not (recover_safari_attempt(state, active) or completed_setup_result(state, active) or
            active.get('cloneOwned') is True and accepted_operation_result(active)):
        before_launch = (vm == state / 'candidate.vbvm' and active.get('phase') == 'preparing' and
                         run_id.startswith(('setup-validation-', 'setup-safari-preparation-')) and
                         not active.get('acceptedResultSHA256'))
        if vm == state / 'candidate.vbvm':
            active.pop('artifactsExported', None)
        pending = active.get('pendingTermination')
        if not pending:
            pending = {'reason': 'host_runner_interrupted'}
            active['pendingTermination'] = pending
            atomic_json(path, active)
        if (not result.get('finishedAt') or result.get('runId') != run_id or
                result.get('hostTermination', {}).get('reason') != pending.get('reason')):
            finalize_interrupted_result(exchange, active['runId'], pending['reason'],
                                        pending.get('guestFailure'), pending.get('hostError'))
        active['acceptedResultSHA256'] = hash_regular_file(result_path)
        if before_launch:
            active['artifactsExported'] = True
        atomic_json(path, active)
        if before_launch:
            recover_safari_attempt(state, active)
    if clone_identity is not None:
        metadata = vm.lstat()
        if (vm.resolve() != vm or not stat.S_ISDIR(metadata.st_mode) or
                (metadata.st_dev, metadata.st_ino, metadata.st_uid) != clone_identity):
            raise RunnerError('Interrupted clone changed during recovery; preserving it for inspection')
        if not retain_clone_diagnostics(active):
            shutil.rmtree(vm)
    path.unlink()


def macos_identity(value):
    if (not isinstance(value, dict) or set(value) != {'version', 'buildVersion'} or
            not isinstance(value['version'], str) or re.fullmatch(r'[0-9]+(?:\.[0-9]+){1,2}', value['version']) is None or
            not isinstance(value['buildVersion'], str) or re.fullmatch(r'[0-9]+[A-Z][0-9]+[a-z]?', value['buildVersion']) is None):
        raise RunnerError('Verified macOS version/build is missing or invalid; run setup to verify the guest')
    return dict(value)


def macos_attested(preflight, expected=None):
    evidence = preflight.get('macos', {})
    try:
        actual = macos_identity(evidence.get('actual'))
        if expected is not None:
            expected = macos_identity(expected)
    except (RunnerError, AttributeError):
        return False
    return (evidence.get('available') is True and evidence.get('expected') == expected and
            (expected is None or actual == expected))


def environment_attested(preflight, environment, expected_macos=None):
    if expected_macos is not None and not macos_attested(preflight, expected_macos):
        return False
    versions = preflight.get('versions', {})
    if (versions.get('node', '').strip() != 'v' + environment['node']['version'] or
            versions.get('npm', '').strip() != environment['node']['npmVersion'] or
            versions.get('jq', '').strip() != 'jq-' + environment['jq']['version']):
        return False
    pinned = preflight.get('pinnedEnvironment', {})
    xcode = pinned.get('xcode', {})
    if xcode.get('available') is not True or xcode.get('actual') != environment['xcode']:
        return False
    return runtime_pins_attested(pinned, environment['runtimes'])


def runtime_pins_attested(pinned, requested):
    for expected in requested:
        key = {'iOS': 'ios', 'visionOS': 'visionos'}.get(expected['platform'])
        reported = pinned.get('runtimes', {}).get(key, {})
        if (not key or reported.get('available') is not True or
                reported.get('expected') != {name: expected[name] for name in ('version', 'buildVersion')}):
            return False
    return True


def setup_runtimes_attested(preflight, retired, requested):
    try:
        if (not runtime_pins_attested(preflight.get('pinnedEnvironment', {}), requested) or
                not all(preflight['checks'].get(pin['platform'].lower()) is True for pin in requested)):
            return False
        if not retired:
            return True
        diagnostics = preflight['simulatorRuntimeDiagnostics']
        images = {(item['platformIdentifier'], item['version'], item['build']) for item in diagnostics['images'].values()}
        profiles = {(item['identifier'].removeprefix('com.apple.CoreSimulator.SimRuntime.').partition('-')[0],
                     item['version'], item['buildversion']) for item in diagnostics['runtimes']['runtimes']}
        if not all(isinstance(field, str) and field for entry in images | profiles for field in entry):
            return False
        for pins, present in ((retired, False), (requested, True)):
            for pin in pins:
                image_platform, profile_platform = {'iOS': ('com.apple.platform.iphonesimulator', 'iOS'),
                                                    'visionOS': ('com.apple.platform.xrsimulator', 'xrOS')}[pin['platform']]
                identity = (pin['version'], pin['buildVersion'])
                if (((image_platform, *identity) in images) != present or
                        ((profile_platform, *identity) in profiles) != present):
                    return False
    except (KeyError, AttributeError, TypeError):
        return False
    return True


def check_previous_baseline_record(state, record, promoted, backup):
    pending = record['promotionPending']
    baseline = state / 'baseline.vbvm'
    backup_record = backup.with_suffix('.json')
    if os.path.lexists(backup_record) and not stat.S_ISREG(backup_record.lstat().st_mode):
        raise RunnerError(f'Expected a regular file for the previous baseline metadata backup: {backup_record}')
    expected_hash = pending.get('backupRecordSHA256')
    expected_identity = pending.get('backupFileID')
    if expected_hash is None and expected_identity is None:
        if backup.exists() or backup.is_symlink():
            raise RunnerError('Pending promotion has an unrecorded VM backup; preserving all baselines')
        if promoted == state / 'candidate.vbvm' and (baseline.exists() or baseline.is_symlink()):
            validate_vm(baseline)
            ensure_disk_idle(baseline)
            with open_regular(state / 'baseline.json') as file:
                original = file.read()
            previous = json.loads(original)
            original_hash = hashlib.sha256(original).hexdigest()
            if require_baseline_identity(previous) != record['vmId']:
                raise RunnerError('The previous baseline record is invalid; preserving both baselines')
            if backup_record.exists() or backup_record.is_symlink():
                if hash_regular_file(backup_record) != original_hash:
                    raise RunnerError('The previous baseline metadata backup already contains another record')
            metadata = baseline.lstat()
            return original, original_hash, [metadata.st_dev, metadata.st_ino]
        if backup_record.exists() or backup_record.is_symlink():
            raise RunnerError('Pending promotion has metadata without a previous baseline')
        return
    if (not isinstance(expected_hash, str) or re.fullmatch(r'[a-f0-9]{64}', expected_hash) is None or
            not isinstance(expected_identity, list) or len(expected_identity) != 2 or
            any(type(value) is not int for value in expected_identity) or
            hash_regular_file(backup_record) != expected_hash):
        raise RunnerError('The previous baseline metadata backup changed; preserving all VM bundles')
    previous_vm = backup if backup.exists() or backup.is_symlink() else baseline
    if previous_vm == baseline and hash_regular_file(state / 'baseline.json') != expected_hash:
        raise RunnerError('The previous baseline metadata changed before promotion')
    validate_vm(previous_vm)
    metadata = previous_vm.lstat()
    if [metadata.st_dev, metadata.st_ino] != expected_identity:
        raise RunnerError('The previous baseline backup no longer matches its metadata; preserving all VM bundles')


def preserve_previous_baseline_record(state, record, promoted, backup):
    previous = check_previous_baseline_record(state, record, promoted, backup)
    if previous is None:
        return
    original, original_hash, identity = previous
    backup_record = backup.with_suffix('.json')
    if not os.path.lexists(backup_record):
        with atomic_output(backup_record) as file:
            file.write(original)
    record['promotionPending'].update({'backupRecordSHA256': original_hash, 'backupFileID': identity})
    atomic_json(state / 'candidate.json', record)
    check_previous_baseline_record(state, record, promoted, backup)


def completed_baseline_record(record):
    pending = record['promotionPending']
    completed = dict(record)
    completed.pop('promotionPending')
    if completed.get('macosUpgradeID'):
        completed['macosUpgradePromotion'] = {'sourceFileID': pending.get('backupFileID'),
            'candidateFileID': pending['candidateFileID'], 'sourceRecordSHA256': pending.get('backupRecordSHA256')}
    completed.pop('pendingProvisioning', None)
    return completed


def prepare_baseline_promotion(state, record, *, check_only):
    require_vm_id(record)
    require_guest_account(record)
    pending = record['promotionPending']
    backup_name = pending.get('backup') if isinstance(pending, dict) else None
    if not isinstance(backup_name, str) or re.fullmatch(r'previous-baseline-[0-9a-f]{32}\.vbvm', backup_name) is None:
        raise RunnerError('Pending baseline promotion has an invalid backup path')
    candidate = state / 'candidate.vbvm'
    baseline = state / 'baseline.vbvm'
    backup = state / backup_name
    promoted = candidate if candidate.exists() or candidate.is_symlink() else baseline
    metadata = promoted.lstat()
    if [metadata.st_dev, metadata.st_ino] != pending.get('candidateFileID'):
        raise RunnerError('Pending promotion no longer owns the candidate; preserving all VM bundles')
    validate_prepared_vm(promoted, record.get('environment'))
    ensure_disk_idle(promoted)
    if check_only:
        check_previous_baseline_record(state, record, promoted, backup)
    else:
        preserve_previous_baseline_record(state, record, promoted, backup)
    if promoted != candidate or not os.path.lexists(baseline):
        return promoted, None
    if os.path.lexists(backup):
        raise RunnerError('Pending promotion backup already exists; preserving both baselines')
    validate_vm(baseline)
    ensure_disk_idle(baseline)
    return promoted, backup


def finish_baseline_promotion(state, record, *, before_swap=None):
    promoted, backup = prepare_baseline_promotion(state, record, check_only=False)
    candidate = state / 'candidate.vbvm'
    baseline = state / 'baseline.vbvm'
    if promoted == candidate:
        if backup is not None:
            if before_swap is not None:
                before_swap()
            baseline.rename(backup)
        candidate.rename(baseline)
    configuration = validate_vm(baseline)
    if configuration.get('sharedFolders') != []:
        configuration['sharedFolders'] = []
        atomic_plist(baseline / '.vbdata/Config.plist', configuration)
    atomic_json(state / 'baseline.json', completed_baseline_record(record))
    clear_applied_provisioning_packages(state, record['vmId'], record.get('pendingProvisioning', {}).get('id'))
    (state / 'candidate.json').unlink()


def check_setup_stop(operation):
    if any(operation_stop_requested(exchange, run_id) for exchange, run_id in
           [(operation['exchange'], operation['runId']), *operation['previousStops']]):
        raise KeyboardInterrupt


def handoff_setup_operation(state, vm, operation, run_id, exchange):
    check_setup_stop(operation)
    previous = (operation['runId'], operation['exchange'])
    try:
        register_operation(state, vm, exchange, run_id, 'preparing', previous=previous)
    finally:
        active = read_json(state / 'active.json')
        if active.get('runId') == run_id and active.get('ownerPID') == os.getpid():
            operation['previousStops'].append((previous[1], previous[0]))
            operation.update({'runId': run_id, 'exchange': exchange})
    check_setup_stop(operation)


def guest_access_module():
    specification = importlib.util.spec_from_file_location('big_wallet_guest_access', TOOLS / 'guest_access.py')
    module = importlib.util.module_from_spec(specification)
    specification.loader.exec_module(module)
    return module


def create_initial_guest_password(path):
    temporary = path.with_name(path.name + '.' + uuid.uuid4().hex + '.tmp')
    try:
        with open(temporary, 'x', encoding='utf-8') as file:
            os.fchmod(file.fileno(), 0o600)
            file.write(secrets.token_urlsafe(32))
            file.flush()
            os.fsync(file.fileno())
        os.replace(temporary, path)
        descriptor = os.open(path.parent, os.O_RDONLY)
        try:
            os.fsync(descriptor)
        finally:
            os.close(descriptor)
    finally:
        temporary.unlink(missing_ok=True)


def guest_setup_password(module, state, record, configuration, exchange, initial_password):
    if not valid_vm_id(record.get('vmId')):
        raise RunnerError('The guest access identity is invalid')
    parent = private_directory(private_directory(state / 'guest-access') / record['vmId'])
    identity = {'vmId': record['vmId'], 'consoleUser': configuration['consoleUser']}
    supplied = configuration.get('autologin', {}).get('passwordFile')
    if supplied is not None:
        if not isinstance(supplied, str) or Path(supplied).name != supplied:
            raise RunnerError('The staged guest account password must be a regular provisioning input')
        source = exchange / 'provision' / supplied
    else:
        source = initial_password
    access_id = configuration.get('provisioningRequestID') if source is not None else record.get('guestAccessID')
    if not valid_guest_access_id(access_id):
        raise RunnerError('Headless guest setup needs the existing guest account password in '
                          'autologin.passwordFile, or --provision-new-account on first boot. '
                          'No additional Apple signing credentials are required.')
    directory = parent / access_id
    password_path = directory / 'password'
    identity_path = directory / 'identity.json'
    if source is not None:
        contents = module.read_private_password(source)
        if not directory.exists() and not directory.is_symlink():
            temporary = private_directory(parent / ('.' + access_id + '-' + uuid.uuid4().hex + '.tmp'))
            try:
                with open(temporary / 'password', 'xb') as file:
                    os.fchmod(file.fileno(), 0o600)
                    file.write(contents)
                    file.flush()
                    os.fsync(file.fileno())
                atomic_json(temporary / 'identity.json', identity)
                temporary.rename(directory)
            finally:
                if temporary.exists():
                    shutil.rmtree(temporary)
    if not directory.is_dir() or directory.is_symlink():
        raise RunnerError('The guest credential scope is unavailable or invalid')
    private_directory(directory)
    if not identity_path.exists() or read_json(identity_path) != identity:
        raise RunnerError('Headless guest setup needs the existing guest account password in '
                          'autologin.passwordFile, or --provision-new-account on first boot. '
                          'No additional Apple signing credentials are required.')
    if source is not None:
        if module.read_private_password(password_path) != contents:
            raise RunnerError('The retained guest credentials differ from this provisioning request')
        record['guestAccessID'] = access_id
    else:
        module.read_private_password(password_path)
    return directory, password_path


def guest_exchange_module():
    specification = importlib.util.spec_from_file_location('big_wallet_guest_exchange', TOOLS / 'guest_exchange.py')
    module = importlib.util.module_from_spec(specification)
    specification.loader.exec_module(module)
    return module


class GuestSetupHook:
    def __init__(self, module, access, user, password, directory, exchange, job=None, *, install=True):
        self.module = module
        self.access = access
        self.user = user
        self.password = password
        self.directory = directory
        self.exchange = exchange
        self.job = job
        self.install = install
        self.child = None
        self.transport = None
        self.exchange_complete = False
        self.stopping = False
        self.address = None
        self.installing = False
        self.remote_uncertain = False
        self.finished = False
        self.retry_at = 0

    def begin_exchange(self):
        atomic_json(self.exchange / 'job.json', self.job)
        module = guest_exchange_module()
        self.transport = module.GuestExchange(self.address, self.user, self.password,
            self.access['knownHosts'], self.access['hostKeyAlias'], self.directory, self.exchange)

    def poll(self):
        if (self.finished and not self.stopping or self.stopping and self.transport is None or
                time.monotonic() < self.retry_at):
            return None
        try:
            if self.transport is not None:
                outcome = self.transport.poll()
                if outcome is not None:
                    self.finished = True
                    self.exchange_complete = outcome['status'] == 'passed'
                    return outcome if outcome['status'] != 'passed' else None
                return None
            if self.child is None:
                self.address = self.module.find_guest_address(self.access['macAddress'])
                if self.address is None:
                    return None
                self.child = self.module.SSHBannerProbe(self.address)
            outcome = self.child.poll()
            if outcome is None:
                return None
            if not self.installing:
                self.child.cancel()
                self.child = None
                if outcome['status'] != 'passed':
                    self.retry_at = time.monotonic() + 2
                    return None
                if self.job is None:
                    self.finished = True
                    return {'status': 'passed', 'phase': 'guest-ssh-key-generation'}
                if not self.install:
                    self.begin_exchange()
                    return None
                self.installing = True
                self.remote_uncertain = True
                self.child = self.module.GuestInstaller(self.address, self.user, self.password,
                    self.access['knownHosts'], self.access['hostKeyAlias'], self.directory,
                    provision_directory=self.exchange / 'provision',
                    log_path=self.exchange / 'artifacts/provisioning.log')
                return None
            code = outcome.get('returnCode')
            self.remote_uncertain = isinstance(code, int) and (code == 255 or code < 0)
            if outcome['status'] == 'restart-required':
                self.finished = True
                return {'status': 'passed', 'phase': 'guest-session-restart'}
            if outcome['status'] != 'passed':
                self.finished = True
                return outcome
            self.child.cancel()
            self.child = None
            self.begin_exchange()
            return None
        except (self.module.GuestAccessError, OSError, ValueError, RuntimeError) as error:
            self.finished = True
            return {'status': 'failed', 'reason': 'guest_exchange_failed', 'error': str(error)}

    def request_stop(self):
        self.stopping = True
        if self.transport is not None:
            self.transport.request_stop()

    def cancel(self):
        try:
            if self.transport is not None:
                self.transport.cancel()
            if self.child is not None:
                self.child.cancel()
        finally:
            if self.remote_uncertain:
                time.sleep(20)
                self.remote_uncertain = False


def prepared_guest_hook(state, vm, record, exchange):
    module = guest_access_module()
    configuration = {'consoleUser': record['consoleUser']}
    try:
        directory, password = guest_setup_password(module, state, record, configuration, exchange, None)
        access = module.prepare_guest_access(vm, directory, record['vmId'], record['consoleUser'])
        if not access['knownHosts']:
            raise RunnerError('The prepared guest SSH identity is missing; rerun setup before testing')
        job = read_json(exchange / 'job.json')
        atomic_json(exchange / 'guest-access.json', {'version': 1, 'runId': job['runId'],
            'vmId': record['vmId'], 'vm': str(vm), 'consoleUser': record['consoleUser'],
            'guestAccessID': record['guestAccessID'], 'knownHosts': Path(access['knownHosts']).name})
        return GuestSetupHook(module, access, record['consoleUser'], password, directory, exchange,
                              job, install=False)
    except module.GuestAccessError as error:
        raise RunnerError(str(error)) from None


def next_setup_exchange(state, candidate, operation, record):
    previous = operation['exchange']
    run_id, exchange = new_exchange(state, 'setup')
    handoff_setup_operation(state, candidate, operation, run_id, exchange)
    for name in ('provision', 'source', 'snapshot-manifest.json'):
        checked(['/bin/cp', '-cR', previous / name, exchange / name])
    configure_guest_hardware(candidate, record.get('macosUpgradeID') or record['vmId'])
    check_setup_stop(operation)
    return run_id, exchange


def run_setup_doctor(args, state, candidate, environment, operation, record, configuration,
                     binaries, bootstrap_tools, source, initial_password, source_digest):
    run_id, exchange = operation['runId'], operation['exchange']
    needs_install = (operation.get('forceVerification', False) or configuration.get('provisioningRequestID') is not None or
                     record.get('bootstrapTools') != bootstrap_tools or
                     record.get('bootstrapSourceDigest') != source_digest or
                     not record.get('baseVerifiedAt'))
    module = guest_access_module()
    try:
        directory, password = guest_setup_password(module, state, record, configuration, exchange, initial_password)
        atomic_json(state / 'candidate.json', record)
        check_setup_stop(operation)
        access = module.prepare_guest_access(candidate, directory, record['vmId'], configuration['consoleUser'],
                                             first_boot_ssh_requested=initial_password is not None)
        check_setup_stop(operation)
        if not access['knownHosts']:
            print('Preparing the guest SSH identity in a headless boot; no credentials are sent.', flush=True)
            hook = GuestSetupHook(module, access, configuration['consoleUser'], password, directory, exchange)
            operation['monitorCalled'] = True
            result = monitor_vm(args, state, candidate, exchange, run_id, binaries, environment,
                args.timeout or 600, initial_password, keep_operation=True,
                previous_stops=operation['previousStops'], setup_hook=hook)
            if result['status'] != 'passed':
                return result, exchange
            check_setup_stop(operation)
            ensure_disk_idle(candidate)
            access = module.prepare_guest_access(candidate, directory, record['vmId'], configuration['consoleUser'],
                                                 first_boot_ssh_requested=initial_password is not None)
            if not access['knownHosts']:
                raise RunnerError('The guest did not generate a public SSH host key; no credentials were sent')
            run_id, exchange = next_setup_exchange(state, candidate, operation, record)
    except module.GuestAccessError as error:
        raise RunnerError(str(error)) from None
    check_setup_stop(operation)
    for attempt in range(2):
        job = {'version': 1, 'runId': run_id, 'vmId': record['vmId'], 'kind': 'doctor', 'profile': 'all',
               'payload': {'stages': [], 'onlyTesting': [], 'signing': 'local'}, 'source': source, 'bootstrapTools': bootstrap_tools}
        if record.get('macos') is not None:
            job['payload']['expectedMacOS'] = macos_identity(record['macos'])
        if needs_install:
            print('Applying guest provisioning over pinned SSH with the existing guest account.', flush=True)
            if getattr(args, 'interactive', False):
                print('If the guest shows a login screen, sign in to the selected account in the Big Wallet Test VM — Setup window. '
                      'Setup waits up to five minutes for an unlocked session.', flush=True)
        hook = GuestSetupHook(module, access, configuration['consoleUser'], password, directory, exchange, job,
                              install=needs_install)
        operation['monitorCalled'] = True
        result = monitor_vm(args, state, candidate, exchange, run_id, binaries, environment,
            args.timeout or (14400 if needs_install else 600), initial_password, keep_operation=True,
            previous_stops=operation['previousStops'], setup_hook=hook)
        if result.get('phase') != 'guest-session-restart' or result['status'] != 'passed':
            return result, exchange
        check_setup_stop(operation)
        if attempt:
            result.update({'status': 'failed', 'reason': 'guest_automatic_login_did_not_become_available'})
            atomic_json(exchange / 'artifacts/result.json', result)
            return result, exchange
        print('Restarting the test VM to apply the configured guest automatic login.', flush=True)
        run_id, exchange = next_setup_exchange(state, candidate, operation, record)


def cancel_setup(state, operation, *, safari_activation):
    exchange, run_id = operation['exchange'], operation['runId']
    active = read_json(state / 'active.json')
    if (active.get('runId') != run_id or active.get('exchange') != str(exchange) or
            active.get('ownerPID') != os.getpid()):
        raise RunnerError('Another operation owns the interrupted VM record')
    if completed_setup_result(state, active):
        return
    candidate_path = state / 'candidate.json'
    pending_review = active.get('pendingSafariReviewSHA256')
    if safari_activation and recover_safari_attempt(state, active):
        if not pending_review:
            record = read_json(candidate_path)
            result = prepare_interrupted_result(exchange, run_id, 'cancelled')
            publish_safari_review(state, active, record, result)
        return
    finalize_owned_interruption(state, exchange, run_id, 'cancelled')
    if safari_activation and candidate_path.exists():
        record = read_json(candidate_path)
        attempt = record.get('safariActivationAttempt', {})
        result_path = exchange / 'artifacts/result.json'
        if attempt.get('runId') == run_id and attempt.get('result') == str(result_path):
            attempt.update({'artifactsExported': active.get('phase') == 'preparing',
                            'resultSHA256': hash_regular_file(result_path)})
            atomic_json(candidate_path, record)


def setup(args, state, environment, *, result_callback=None, force_verification=False, propagate_cancellation=False):
    if getattr(args, 'safari_activation', False) and not args.interactive:
        raise RunnerError('Safari activation setup requires --interactive for the genuine user activation step')
    validate_vm(args.vm)
    run_id, exchange = new_exchange(state, 'setup')
    operation = {'runId': run_id, 'exchange': exchange, 'previousStops': [], 'monitorCalled': False,
                 'forceVerification': force_verification}
    candidate = state / 'candidate.vbvm'
    register_operation(state, candidate, exchange, run_id, 'preparing')
    completed = False
    finalization_pending = False
    result = None
    cancellation_requested = getattr(args, 'cancellation_requested', lambda: False)
    try:
        with clone_cancellation_signals():
            if cancellation_requested():
                raise KeyboardInterrupt
            result = prepare_setup(args, state, environment, operation, force_verification=force_verification)
            if result == 0:
                check_setup_stop(operation)
                if cancellation_requested():
                    raise KeyboardInterrupt
        completed = True
        return result
    except KeyboardInterrupt:
        finalization_pending = True
        cancel_setup(state, operation, safari_activation=getattr(args, 'safari_activation', False))
        completed = True
        print(f'Setup cancelled. Results: {operation["exchange"] / "artifacts/result.json"}')
        if propagate_cancellation:
            raise
        return 2
    finally:
        try:
            if result_callback is not None:
                result_path = operation['exchange'] / 'artifacts/result.json'
                if not result_path.exists() and result == 0 and (state / 'baseline.json').exists():
                    result_path = Path(read_json(state / 'baseline.json')['validationResult'])
                if result_path.exists():
                    result_callback(result_path, read_json(result_path))
        except Exception:
            if completed:
                raise
        finally:
            active_path = state / 'active.json'
            if active_path.exists():
                active = read_json(active_path)
                if active.get('runId') == operation['runId'] and active.get('ownerPID') == os.getpid():
                    if operation['monitorCalled']:
                        ensure_disk_idle(Path(active['vm']))
                    clone_pending = (active.get('phase') == 'cloning-safari' and
                                     os.path.lexists(operation['exchange'] / SAFARI_CLONE_NAME))
                    if not clone_pending and (completed or not finalization_pending and
                                              (accepted_operation_result(active) or not operation['monitorCalled'])):
                        if not completed and getattr(args, 'safari_activation', False):
                            recover_safari_attempt(state, active)
                        clear_owned_operation(state, operation['runId'])


def safari_preparation_reference(value):
    if (not isinstance(value, dict) or set(value) != {'preparationRunID', 'receiptSHA256'} or
            not isinstance(value['preparationRunID'], str) or
            re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._-]{0,127}', value['preparationRunID']) is None or
            '..' in value['preparationRunID'] or not isinstance(value['receiptSHA256'], str) or
            re.fullmatch(r'[a-f0-9]{64}', value['receiptSHA256']) is None):
        raise RunnerError('Invalid prepared Safari baseline reference; repeat setup --interactive --safari-activation')
    return dict(value)


def prepared_safari_for_job(record, job, plan):
    payload = job['payload']
    selects_macos = any(stage.get('nativeAudit', {}).get('kind') == 'safari' and
                        stage['nativeAudit'].get('platform') == 'macos' for stage in plan['stages'])
    if (record.get('safariPreparation') is None or payload.get('signing', 'local') != 'local' or
            not selects_macos):
        return None
    if payload.get('interactiveSafari'):
        raise RunnerError('A prepared Safari baseline uses headless activation checks; omit --interactive-safari')
    return safari_preparation_reference(record['safariPreparation'])


def verify_safari_preparation_result(exchange, result, run_id):
    filename = 'prepare-safari.macos.debug.safari-preparation.json'
    stages = [stage for stage in result.get('stages', []) if stage.get('id') == 'prepare-safari.macos.debug']
    if (len(stages) != 1 or stages[0].get('status') != 'passed' or stages[0].get('preparationResult') != filename or
            stages[0].get('audit', {}).get('ok') is not True):
        raise RunnerError('Safari preparation has no passing audited preparation stage')
    with open_regular(exchange / 'artifacts' / filename) as file:
        data = file.read(65537)
    if len(data) > 65536 or hashlib.sha256(data).hexdigest() != stages[0].get('preparationSHA256'):
        raise RunnerError('Safari preparation result does not match the guest-audited artifact')
    value = json.loads(data)
    fields = {'version', 'status', 'preparationRunID', 'platform', 'configuration', 'signingMode',
              'installationDirectory', 'receiptSHA256', 'receipt'}
    if (not isinstance(value, dict) or set(value) != fields or type(value['version']) is not int or value['version'] != 1 or
            value['status'] != 'passed' or value['preparationRunID'] != run_id or value['platform'] != 'macos' or
            value['configuration'] != 'Debug' or value['signingMode'] != 'local'):
        raise RunnerError('Safari preparation result has an invalid identity or status')
    reference = safari_preparation_reference({key: value[key] for key in ('preparationRunID', 'receiptSHA256')})
    receipt = value['receipt']
    if (not isinstance(receipt, dict) or set(receipt) != {'version', 'status', 'preparationRunID', 'descriptor',
            'installationDirectory', 'sourceApp', 'signatures', 'enabledObservation', 'cleanup', 'preparedAt'} or
            type(receipt['version']) is not int or receipt['version'] != 1 or receipt['status'] != 'passed' or
            receipt['preparationRunID'] != run_id or
            hashlib.sha256(json.dumps(receipt, separators=(',', ':'), ensure_ascii=False).encode()).hexdigest() != reference['receiptSHA256']):
        raise RunnerError('Safari preparation receipt does not match its verified identity or digest')
    descriptor = {'version': 1, 'runID': run_id, 'root': f'/Volumes/BigWalletBuild/Exchange/{run_id}/safari/macos/Debug',
                  'platform': 'macos', 'configuration': 'Debug', 'signingMode': 'local'}
    if receipt['descriptor'] != descriptor or type(receipt['descriptor'].get('version')) is not int:
        raise RunnerError('Safari preparation receipt does not match the prepared fixture descriptor')
    def valid_path(path):
        return (isinstance(path, str) and len(path) <= 4096 and path.startswith('/') and
                str(PurePosixPath(path)) == path and '..' not in PurePosixPath(path).parts and
                re.search(r'[\x00-\x1f\x7f]', path) is None)
    installation = receipt['installationDirectory']
    source = receipt['sourceApp']
    if (not valid_path(installation) or not installation.endswith('/Applications/BigWalletSafariVM/Prepared') or
            installation != value['installationDirectory'] or not valid_path(source) or
            '/Library/Developer/Xcode/DerivedData/' not in source or not source.endswith('/Big Wallet.app')):
        raise RunnerError('Safari preparation receipt has invalid installation paths')
    signatures = receipt['signatures']
    identifiers = {'app': 'org.lil.wallet', 'extension': 'org.lil.wallet.Safari', 'helper': 'org.lil.wallet.ambient'}
    if not isinstance(signatures, dict) or set(signatures) != set(identifiers):
        raise RunnerError('Safari preparation receipt is missing product signature identities')
    for role, identifier in identifiers.items():
        signature = signatures[role]
        if (not isinstance(signature, dict) or set(signature) != {'identifier', 'cdhash'} or
                signature['identifier'] != identifier or not isinstance(signature['cdhash'], str) or
                re.fullmatch(r'[a-f0-9]{40}', signature['cdhash']) is None):
            raise RunnerError(f'Safari preparation receipt has an invalid {role} signature identity')
    def parsed_time(value):
        if not isinstance(value, str) or re.fullmatch(r'\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z', value) is None:
            raise RunnerError('Safari preparation receipt has an invalid observation timestamp')
        return datetime.datetime.fromisoformat(value.replace('Z', '+00:00'))
    observation = receipt['enabledObservation']
    if (not isinstance(observation, dict) or set(observation) != {'enabled', 'processID', 'executablePath', 'preparationNonce', 'observedAt'} or
            observation['enabled'] is not True or type(observation['processID']) is not int or
            not 1 < observation['processID'] <= 2147483647 or
            observation['executablePath'] != f'{installation}/Big Wallet.app/Contents/MacOS/Big Wallet' or
            not isinstance(observation['preparationNonce'], str) or
            re.fullmatch(r'[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}', observation['preparationNonce']) is None or
            parsed_time(observation['observedAt']) > parsed_time(receipt['preparedAt'])):
        raise RunnerError('Safari preparation receipt has no valid native enabled-state observation')
    if receipt['cleanup'] != {'status': 'passed'} or stages[0]['audit'].get('preparation') != reference:
        raise RunnerError('Safari preparation receipt has no matching audit and successful process cleanup')
    return reference


def require_pending_setup_validation(state, record):
    path = record.get('validationResult')
    if not isinstance(path, str):
        raise RunnerError('Pending promotion has no setup validation report')
    archived = Path(path)
    run_id = archived.parent.parent.name
    if (not run_id.startswith('setup-validation-') or archived.resolve() != archived or
            archived != state / 'results' / run_id / 'artifacts/result.json'):
        raise RunnerError('Pending promotion has an invalid setup validation report path')
    result = read_json(archived)
    if (not isinstance(result, dict) or result.get('runId') != run_id or result.get('status') != 'passed' or
            not record.get('vmId') or result.get('vmId') != record['vmId'] or
            not result.get('finishedAt') or result.get('hostTermination') or
            not isinstance(result.get('identity'), dict) or
            setup_provisioning_issue(result, record.get('vmId'), record.get('consoleUser'),
                                     record.get('pendingProvisioning', {}).get('id'))):
        raise RunnerError('Pending promotion requires a passing setup validation report for this VM and guest account')


def baseline_clone_identity(state):
    info = (state / 'baseline.vbvm').lstat()
    return {'recordSHA256': hash_regular_file(state / 'baseline.json'), 'fileID': [info.st_dev, info.st_ino]}


def setup_clone_source(state, original, *, from_baseline, pending=None):
    if from_baseline:
        source = state / 'baseline.vbvm'
        identity = {'kind': 'baseline', **baseline_clone_identity(state)}
    else:
        source = original
        info = source.lstat()
        identity = {'kind': 'original', 'fileID': [info.st_dev, info.st_ino]}
    if pending is not None and pending.get('constructionSource') != identity:
        raise RunnerError('Cannot verify the clone source for the unfinished candidate. Preserve the partial copy. '
                          'Restore the recorded source if available or use a new --state-dir.')
    if pending is not None and os.path.lexists(state / 'candidate.vbvm'):
        validate_setup_construction(state / 'candidate.vbvm', pending)
    return source, identity


def validate_setup_construction(bundle, record):
    info = bundle.lstat()
    if not stat.S_ISDIR(info.st_mode):
        raise RunnerError('The unfinished candidate path changed type; preserving it for inspection')
    if info.st_uid != os.getuid() or record.get('constructionFileID') != [info.st_dev, info.st_ino]:
        raise RunnerError('Cannot verify the identity of the unfinished candidate. Preserve it and use a new --state-dir.')


def require_safari_construction(record, bundle):
    info = bundle.lstat()
    if not stat.S_ISDIR(info.st_mode) or [info.st_dev, info.st_ino] != record.get('safariActivationFileID'):
        raise RunnerError('The unfinished Safari candidate changed identity')
    ensure_disk_idle(bundle)


def remove_unpublished_safari_clone(bundle):
    if os.path.lexists(bundle):
        check_owned_directory(bundle)
        ensure_disk_idle(bundle)
        shutil.rmtree(bundle)


def require_safari_attempt(state, record, candidate):
    validate_vm(candidate)
    ensure_disk_idle(candidate)
    metadata = candidate.lstat()
    attempt = record.get('safariActivationAttempt')
    if (not isinstance(attempt, dict) or not isinstance(attempt.get('runId'), str) or
            not re.fullmatch(r'setup-(?:validation|safari-preparation)-[A-Za-z0-9_-]+', attempt['runId'])):
        raise RunnerError('The Safari candidate has no matching activation attempt')
    archived = state / 'results' / attempt['runId'] / 'artifacts/result.json'
    if ([metadata.st_dev, metadata.st_ino] != record.get('safariActivationFileID') or
            attempt.get('artifactsExported') is not True or attempt.get('result') != str(archived) or
            archived.resolve() != archived or hash_regular_file(archived) != attempt.get('resultSHA256')):
        raise RunnerError('The failed Safari candidate has uncollected or unverified diagnostics; preserve it before retrying')
    previous_result = read_json(archived)
    if (not isinstance(previous_result, dict) or previous_result.get('runId') != attempt['runId'] or
            not previous_result.get('finishedAt')):
        raise RunnerError('The failed Safari candidate has no matching archived final report')


def safari_candidate_backup(state, record, source_vm):
    baseline = read_json(state / 'baseline.json')
    validate_vm(state / 'baseline.vbvm')
    if (record.get('promotionPending') or not baseline.get('verifiedAt') or
            record.get('safariActivationSource') != baseline_clone_identity(state) or
            not matches_source_vm(baseline, source_vm) or not matches_source_vm(record, source_vm) or
            any(record.get(key) != baseline.get(key) for key in
                ('vmId', 'consoleUser', 'environment', 'bootstrapSourceDigest', 'bootstrapTools'))):
        raise RunnerError('The candidate does not belong to the recorded baseline and source VM')
    candidate = state / 'candidate.vbvm'
    # The record inode stays fixed until the second rename, including across an interrupted backup.
    record_id = (state / 'candidate.json').lstat().st_ino
    backup = state / f'retained-safari-{record_id}.vbvm'
    if os.path.lexists(backup.with_suffix('.json')) or os.path.lexists(backup) and os.path.lexists(candidate):
        raise RunnerError('The Safari candidate backup already exists')
    bundle = candidate if os.path.lexists(candidate) else backup
    if record.get('safariActivationConstructionPending') is True and 'safariActivationAttempt' not in record:
        if os.path.lexists(bundle):
            require_safari_construction(record, bundle)
    else:
        require_safari_attempt(state, record, bundle)
    return backup


def prepare_safari_activation(args, state, environment, operation):
    if not args.interactive or args.stage_only or args.provision_config or args.proof_key_bundle or args.provision_new_account:
        raise RunnerError('Use setup --interactive --safari-activation with an existing verified baseline and no provisioning inputs')
    baseline_path = state / 'baseline.json'
    baseline = state / 'baseline.vbvm'
    candidate_path = state / 'candidate.json'
    candidate = state / 'candidate.vbvm'
    pending = None
    if candidate_path.exists():
        pending = read_json(candidate_path)
        require_vm_id(pending)
    if pending is not None and pending.get('promotionPending'):
        if (not matches_source_vm(pending, args.vm) or pending.get('environment') != environment or
                pending.get('consoleUser') != selected_console_user(args, pending) or
                pending.get('bootstrapSourceDigest') != bootstrap_source_digest() or
                pending.get('bootstrapTools') != bootstrap_tool_hashes(build_tools(state, args.xcode))):
            raise RunnerError('Pending Safari preparation promotion does not match the current verified environment')
        if not inherited_safari_preparation(state, pending, pending['consoleUser']):
            raise RunnerError('Pending Safari preparation no longer has its verified archived receipt')
        require_pending_setup_validation(state, pending)
        check_setup_stop(operation)
        finish_baseline_promotion(state, pending)
        print('The verified Safari preparation was promoted to the baseline.')
        return 0
    if not baseline_path.exists():
        raise RunnerError('Safari activation requires a verified baseline; run ordinary setup first')
    existing = read_json(baseline_path)
    require_baseline_identity(existing)
    require_guest_account(existing)
    macos_identity(existing.get('macos'))
    source_digest = bootstrap_source_digest()
    if (not matches_source_vm(existing, args.vm) or existing.get('environment') != environment or
            existing.get('bootstrapSourceDigest') != source_digest or not has_baseline_verification(existing) or
            existing.get('consoleUser') != selected_console_user(args, existing)):
        raise RunnerError('Safari activation requires the current verified baseline and guest account; run ordinary setup first')
    check_capacity(state, HOST_RESERVE_BYTES)
    validate_prepared_vm(baseline, environment)
    ensure_disk_idle(baseline)
    baseline_identity = baseline_clone_identity(state)
    binaries = build_tools(state, args.xcode)
    bootstrap_tools = bootstrap_tool_hashes(binaries)
    require_current_bootstrap_sources(source_digest)
    if existing.get('bootstrapTools') != bootstrap_tools:
        raise RunnerError('Safari activation requires current verified guest bootstrap tools; run ordinary setup first')
    check_setup_stop(operation)
    if candidate_path.exists():
        record = read_json(candidate_path)
        require_vm_id(record)
        if (record.get('safariActivationSource') != baseline_identity or not matches_source_vm(record, args.vm) or
                record['vmId'] != existing['vmId'] or
                record.get('environment') != environment or record.get('bootstrapSourceDigest') != source_digest):
            raise RunnerError('An unrelated candidate already exists; preserve it and finish its ordinary setup first')
        if not record.get('safariActivationConstructionPending') or 'safariActivationAttempt' in record:
            require_safari_attempt(state, record, candidate)
            record['safariActivationConstructionPending'] = True
            record.pop('safariActivationAttempt', None)
            atomic_json(candidate_path, record)
        if os.path.lexists(candidate):
            require_safari_construction(record, candidate)
            shutil.rmtree(candidate)
    else:
        if candidate.exists() or candidate.is_symlink():
            raise RunnerError('An unrecorded candidate exists; preserve it before preparing Safari')
        record = {**existing, 'safariActivationSource': baseline_identity, 'safariActivationConstructionPending': True}
        record.pop('safariPreparation', None)
        record.pop('safariPreparationResult', None)
        record.pop('verifiedAt', None)
        atomic_json(candidate_path, record)
    check_setup_stop(operation)
    staging = operation['exchange'] / SAFARI_CLONE_NAME
    if os.path.lexists(staging):
        raise RunnerError('The Safari clone staging path is already in use')
    register_operation(state, candidate, operation['exchange'], operation['runId'], 'cloning-safari')
    try:
        clone_vm(baseline, staging)
        check_setup_stop(operation)
        metadata = staging.lstat()
        record['safariActivationFileID'] = [metadata.st_dev, metadata.st_ino]
        atomic_json(candidate_path, record)
        if os.path.lexists(candidate):
            raise RunnerError('A candidate appeared during Safari preparation; preserving it for inspection')
        staging.rename(candidate)
    finally:
        remove_unpublished_safari_clone(staging)
    validate_vm(candidate)
    ensure_disk_idle(candidate)
    args.guest_user = record['consoleUser']
    print('Reusing the verified guest tools for Safari activation; no installer or Xcode archive is staged.', flush=True)
    validation_result = None
    result = None
    for prefix, payload in (
        ('setup-validation', {'stages': ['test'], 'configuration': 'Debug', 'signing': 'local', 'runtimePlatforms': ['macos'],
            'onlyTesting': ['Tests macOS/WindowAuthenticationSessionTests', 'Tests macOS/PasswordStorageTests',
                            'WalletAuthorityTests/PasswordStorageTests', 'Tests macOS/SecretHandlingTests']}),
        ('setup-safari-preparation', {'stages': ['safari'], 'configuration': 'Debug', 'signing': 'local',
            'onlyTesting': ['Safari UI Tests macOS'], 'prepareSafari': True}),
    ):
        run_id, exchange = new_exchange(state, prefix)
        handoff_setup_operation(state, candidate, operation, run_id, exchange)
        source = snapshot_source(ROOT, exchange, snapshot_state_root(args, state, record))
        verify_setup_sources(exchange, source_digest, environment)
        job = {'version': 1, 'runId': run_id, 'vmId': record['vmId'], 'kind': 'run', 'profile': 'all',
               'payload': payload, 'source': source, 'bootstrapTools': bootstrap_tools}
        job['payload']['expectedMacOS'] = macos_identity(record.get('macos'))
        atomic_json(exchange / 'job.json', job)
        plan = stage_planned_result(exchange, job)
        check_setup_stop(operation)
        hook = prepared_guest_hook(state, candidate, record, exchange)
        record['safariActivationAttempt'] = {'runId': run_id, 'result': str(exchange / 'artifacts/result.json'),
                                            'artifactsExported': False}
        record.pop('safariActivationConstructionPending', None)
        atomic_json(candidate_path, record)
        operation['monitorCalled'] = True
        result = monitor_vm(args, state, candidate, exchange, run_id, binaries, environment, args.timeout or 7200,
                            keep_operation=True, previous_stops=operation['previousStops'], setup_hook=hook)
        active = read_json(state / 'active.json')
        record['safariActivationAttempt'].update({
            'artifactsExported': active.get('runId') == run_id and active.get('artifactsExported') is True,
            'resultSHA256': hash_regular_file(exchange / 'artifacts/result.json')})
        atomic_json(candidate_path, record)
        require_current_bootstrap_sources(source_digest)
        if result.get('status') != 'passed':
            break
        check_setup_stop(operation)
        preflight = result.get('preflight', {})
        actual_stages = result.get('stages', [])
        expected_stages = verify_run_result(exchange, job)['stages']
        verified_source = result.get('source')
        source_matches = (isinstance(verified_source, dict) and
                          all(verified_source.get(key) == value for key, value in source.items()) and
                          type(verified_source.get('files')) is int and verified_source['files'] == source['fileCount'])
        if (result.get('runId') != run_id or result.get('vmId') != record['vmId'] or not source_matches or
                setup_provisioning_issue(result, record['vmId'], args.guest_user) or
                preflight.get('bootstrap', {}).get('available') is not True or
                preflight.get('bootstrap', {}).get('hashes') != bootstrap_tools or not environment_attested(preflight, environment, record['macos']) or
                not isinstance(actual_stages, list) or
                any(not isinstance(stage, dict) for stage in actual_stages) or
                [stage.get('id') for stage in actual_stages] != [stage['id'] for stage in expected_stages] or
                any(stage.get('status') != 'passed' or
                    planned.get('nativeAudit') and (stage.get('nativeAudit') != planned['nativeAudit'] or stage.get('audit', {}).get('ok') is not True)
                    for stage, planned in zip(actual_stages, expected_stages))):
            result.update({'status': 'blocked', 'reason': 'safari_preparation_guest_validation_did_not_match_requested_setup'})
            publish_safari_review(state, active, record, result)
            break
        if payload.get('prepareSafari'):
            try:
                record['safariPreparation'] = verify_safari_preparation_result(exchange, result, run_id)
            except (RunnerError, OSError, ValueError, TypeError, KeyError) as error:
                result.update({'status': 'failed', 'reason': 'safari_preparation_receipt_invalid', 'preparationError': str(error)})
                publish_safari_review(state, active, record, result)
                break
            record['safariPreparationResult'] = str(exchange / 'artifacts/result.json')
        else:
            validation_result = str(exchange / 'artifacts/result.json')
    print(f'Results: {operation["exchange"] / "artifacts/result.json"}', flush=True)
    if result is None or result.get('status') != 'passed' or 'safariPreparation' not in record:
        print('Safari preparation is incomplete; the existing baseline remains unchanged.')
        return 2
    check_setup_stop(operation)
    ensure_disk_idle(candidate)
    metadata = candidate.lstat()
    record.pop('safariActivationSource', None)
    record.pop('safariActivationAttempt', None)
    record.pop('safariActivationFileID', None)
    record.update({'verifiedAt': datetime.datetime.now(datetime.timezone.utc).isoformat(),
                   'validationResult': validation_result,
                   'promotionPending': {'backup': 'previous-baseline-' + uuid.uuid4().hex + '.vbvm',
                                        'candidateFileID': [metadata.st_dev, metadata.st_ino]}})
    atomic_json(candidate_path, record)
    finish_baseline_promotion(state, record)
    print('Prepared Safari baseline verified. Normal local macOS Safari runs will check and reuse its activation headlessly.')
    return 0


def inherited_safari_preparation(state, record, console_user):
    fields = ('safariPreparation', 'safariPreparationResult')
    if not any(field in record for field in fields):
        return {}
    if console_user != record.get('consoleUser'):
        raise RunnerError('Prepared Safari belongs to another guest account; preserve this baseline and use another state directory')
    reference = safari_preparation_reference(record.get('safariPreparation'))
    result_path = record.get('safariPreparationResult')
    if not isinstance(result_path, str):
        raise RunnerError('Prepared Safari has no archived verification result')
    archived = Path(result_path)
    if (not archived.is_absolute() or archived.resolve() != archived or
            not archived.is_relative_to(state / 'results') or archived.name != 'result.json' or
            archived.parent.name != 'artifacts'):
        raise RunnerError('Prepared Safari verification must remain in the runner-owned results directory')
    result = read_json(archived)
    if (not isinstance(result, dict) or result.get('status') != 'passed' or not result.get('finishedAt') or
            result.get('runId') != reference['preparationRunID'] or result.get('vmId') != record.get('vmId') or
            not isinstance(result.get('identity'), dict) or
            result['identity'].get('vmId') != record.get('vmId') or
            result['identity'].get('consoleUser') != console_user or
            verify_safari_preparation_result(archived.parent.parent, result, reference['preparationRunID']) != reference):
        raise RunnerError('Prepared Safari verification does not match this VM and guest account')
    return {'safariPreparation': reference, 'safariPreparationResult': str(archived)}


def prepare_setup(args, state, environment, operation, *, force_verification=False):
    if getattr(args, 'safari_activation', False):
        return prepare_safari_activation(args, state, environment, operation)
    run_id, exchange = operation['runId'], operation['exchange']
    check_capacity(state, HOST_RESERVE_BYTES)
    record_path = state / 'candidate.json'
    candidate = state / 'candidate.vbvm'
    record = None
    if record_path.exists():
        pending = read_json(record_path)
        backup = require_ordinary_setup_candidate(state, pending, environment, args.vm)
        if backup is not None:
            check_setup_stop(operation)
            if candidate.exists():
                candidate.rename(backup)
            record_path.rename(backup.with_suffix('.json'))
            print(f'Preserved the previous Safari activation at {backup.with_suffix(".json")}', flush=True)
        elif pending.get('promotionPending'):
            if not matches_source_vm(pending, args.vm):
                raise RunnerError('Pending promotion belongs to another source VM')
            inherited_safari_preparation(state, pending, pending.get('consoleUser'))
            check_setup_stop(operation)
            finish_baseline_promotion(state, pending)
        else:
            record = pending
    existing_baseline = state / 'baseline.vbvm'
    baseline_path = state / 'baseline.json'
    existing_record = {}
    if os.path.lexists(baseline_path):
        existing_record = read_json(baseline_path)
        if not matches_source_vm(existing_record, args.vm):
            raise RunnerError('Baseline belongs to another source VM; use a different --state-dir')
        baseline_id = require_baseline_identity(existing_record)
        if record is not None and record.get('vmId') != baseline_id:
            raise RunnerError('Baseline belongs to another source VM; use a different --state-dir')
        if existing_baseline.is_symlink() or not existing_baseline.is_dir():
            raise RunnerError('Missing or invalid baseline.vbvm for baseline.json. Restore the matching baseline '
                              'bundle and record or run setup with a new --state-dir.')
    elif existing_baseline.exists() or existing_baseline.is_symlink():
        raise RunnerError('Unrecorded baseline exists; preserve it and use another --state-dir')
    source_digest = bootstrap_source_digest()
    binaries = build_tools(state, args.xcode)
    bootstrap_tools = bootstrap_tool_hashes(binaries)
    require_current_bootstrap_sources(source_digest)
    check_setup_stop(operation)
    if (not force_verification and existing_record and record is None and not candidate.exists() and
            not args.provision_config and not args.proof_key_bundle and not args.provision_new_account and not args.interactive and
            existing_record.get('environment') == environment and existing_record.get('bootstrapTools') == bootstrap_tools and
            existing_record.get('bootstrapSourceDigest') == source_digest and
            existing_record.get('consoleUser') == selected_console_user(args, existing_record) and
            has_baseline_verification(existing_record) and existing_record.get('macos') is not None):
        require_guest_account(existing_record)
        macos_identity(existing_record['macos'])
        validate_prepared_vm(existing_baseline, environment)
        inherited_safari_preparation(state, existing_record, existing_record['consoleUser'])
        print('The prepared baseline already passed local verification with the pinned environment and guest bootstrap.')
        print('Run Scripts/test_vm.sh run all; each run checks live guest readiness again.')
        return 0
    requested = environment.get('runtimes', [])
    retired = [old for old in map(runtime_pin, existing_record.get('environment', {}).get('runtimes', []))
               if any(pin['platform'] == old['platform'] and runtime_pin(pin) != old for pin in requested)]
    if record is None or record.get('constructionPending'):
        clone_source, clone_identity = setup_clone_source(
            state, args.vm, from_baseline=bool(existing_record), pending=record)
        validate_setup_candidate(clone_source, environment['buildData']['bytes'])
        read_plist_dictionary(clone_source / '.vbdata/Metadata.plist')
        inheritance_user = selected_console_user(args, record or existing_record)
        if record and record.get('constructionPending') and args.guest_user is None and args.provision_config is None:
            inheritance_user = record['constructionConsoleUser']
        inherited_preparation = inherited_safari_preparation(state, existing_record, inheritance_user)
        if inherited_preparation and record is not None and record.get('vmId') != existing_record.get('vmId'):
            raise RunnerError('Prepared Safari candidate belongs to another VM; preserving the candidate')
    if record is not None:
        if not matches_source_vm(record, args.vm):
            raise RunnerError('Candidate belongs to another source VM; use a different --state-dir')
        inherited_safari_preparation(state, record, selected_console_user(args, record))
        if record.get('constructionPending'):
            if os.path.lexists(candidate):
                ensure_disk_idle(candidate)
                validate_setup_construction(candidate, record)
                shutil.rmtree(candidate)
            if args.guest_user is None and args.provision_config is None:
                args.guest_user = record['constructionConsoleUser']
            record.update(inherited_preparation)
        else:
            validate_vm(candidate)
            ensure_disk_idle(candidate)
            created_build_data = configure_build_storage(candidate, environment['buildData']['bytes'])
            record['buildDataInitializationAllowed'] = record.get('buildDataInitializationAllowed', False) or created_build_data
            record['environment'] = environment
            atomic_json(record_path, record)
    else:
        if candidate.exists() or candidate.is_symlink():
            raise RunnerError('Unrecorded candidate exists; preserve it and use another --state-dir')
        record = {'version': 1, 'vmId': existing_record['vmId'] if existing_record else str(uuid.uuid4()),
                  'sourceVM': str(args.vm), 'environment': environment,
                  'constructionPending': True, 'constructionSource': clone_identity,
                  'constructionConsoleUser': selected_console_user(args, existing_record)}
        if existing_record.get('consoleUser'):
            record['consoleUser'] = existing_record['consoleUser']
        if existing_record.get('guestAccessID'):
            record['guestAccessID'] = existing_record['guestAccessID']
        if existing_record.get('macos') is not None:
            record['macos'] = macos_identity(existing_record['macos'])
        upgrade_id = existing_record.get('macosUpgradeID')
        if upgrade_id is not None:
            if not isinstance(upgrade_id, str) or re.fullmatch(MACOS_UPGRADE_ID_PATTERN, upgrade_id) is None:
                raise RunnerError('The baseline macOS upgrade identity is invalid; preserve it before continuing')
            record['macosUpgradeID'] = upgrade_id
        record.update(inherited_preparation)
    if record.get('constructionPending'):
        check_setup_stop(operation)
        with clone_cancellation_signals():
            staging = exchange / 'candidate.vbvm'
            staging.mkdir(mode=0o700)
            info = staging.lstat()
            record['constructionFileID'] = [info.st_dev, info.st_ino]
            atomic_json(record_path, record)
            if os.path.lexists(candidate):
                raise RunnerError('A candidate appeared during setup; preserving it for inspection')
            staging.rename(candidate)
            clone_vm(clone_source, candidate, construction_record=record)
            validate_setup_construction(candidate, record)
            created_build_data = configure_build_storage(candidate, environment['buildData']['bytes'])
            metadata_path = candidate / '.vbdata/Metadata.plist'
            metadata = read_plist_dictionary(metadata_path)
            metadata['uuid'] = record['vmId']
            atomic_plist(metadata_path, metadata)
            record.update({'environment': environment, 'buildDataInitializationAllowed': created_build_data})
            record.pop('constructionPending')
            record.pop('constructionSource')
            record.pop('constructionFileID')
            record.pop('constructionConsoleUser')
            atomic_json(record_path, record)
    check_setup_stop(operation)
    configuration = stage_provisioning(args, state, exchange, environment, record, binaries)
    if retired or 'supersededRuntimes' in configuration:
        if retired:
            configuration['supersededRuntimes'] = retired
        else:
            configuration.pop('supersededRuntimes')
        atomic_json(exchange / 'provision/config.json', configuration)
    request_id = configuration.get('provisioningRequestID')
    if request_id and request_id != record.get('pendingProvisioning', {}).get('id'):
        record['pendingProvisioning'] = {'id': request_id, 'path': str(exchange / 'provision'),
                                        'consoleUser': configuration['consoleUser']}
        if configuration.get('provisionNewAccount'):
            record['pendingProvisioning']['initialAccountPasswordPath'] = str(state / 'initial-guest-password')
        record.pop('baseVerifiedAt', None)
        atomic_json(record_path, record)
    check_setup_stop(operation)
    args.guest_user = configuration['consoleUser']
    console_user = configuration['consoleUser']
    ensure_disk_idle(candidate)
    configure_guest_hardware(candidate, record.get('macosUpgradeID') or record['vmId'])
    source = snapshot_source(ROOT, exchange, snapshot_state_root(args, state, record))
    verify_setup_sources(exchange, source_digest, environment, configuration, bootstrap_tools)
    check_setup_stop(operation)
    password = None
    if configuration.get('provisionNewAccount'):
        password = Path(record['pendingProvisioning']['initialAccountPasswordPath'])
        if password != state / 'initial-guest-password':
            raise RunnerError('The initial account password must remain in the runner-owned state directory')
        if not password.exists():
            create_initial_guest_password(password)
    print(f'Prepared guest installation: {candidate}', flush=True)
    print(f'Provisioning files: {exchange / "provision"}', flush=True)
    if args.stage_only:
        result = {'version': 1, 'runId': run_id, 'status': 'blocked', 'reason': 'guest_provisioning_required'}
        atomic_json(exchange / 'artifacts/result.json', result)
    else:
        result, exchange = run_setup_doctor(args, state, candidate, environment, operation, record,
            configuration, binaries, bootstrap_tools, source, password, source_digest)
    require_current_bootstrap_sources(source_digest)
    if result['status'] == 'passed':
        check_setup_stop(operation)
    reported_tools = result.get('preflight', {}).get('bootstrap', {})
    preflight = result.get('preflight', {})
    pinned_environment_matches = (environment_attested(preflight, environment, record.get('macos')) and
                                  macos_attested(preflight, record.get('macos')))
    provisioning_issue = setup_provisioning_issue(result, record['vmId'], console_user, request_id)
    if provisioning_issue and (result.get('identity') or result['status'] == 'passed'):
        result.update({'status': 'blocked', 'reason': provisioning_issue})
        atomic_json(exchange / 'artifacts/result.json', result)
        record.pop('baseVerifiedAt', None)
        atomic_json(record_path, record)
    if (not provisioning_issue and reported_tools.get('available') and
            reported_tools.get('hashes') == bootstrap_tools and pinned_environment_matches):
        base_checks = result.get('preflight', {}).get('checks', {})
        required_base = ('bootstrap', 'node', 'python', 'jq', 'xcode', 'macos', 'ios', 'visionos')
        if all(base_checks.get(name) is True for name in required_base):
            record.update({'baseVerifiedAt': datetime.datetime.now(datetime.timezone.utc).isoformat(),
                           'consoleUser': console_user,
                           'macos': macos_identity(preflight['macos']['actual']),
                           'bootstrapTools': bootstrap_tools, 'bootstrapSourceDigest': source_digest})
            atomic_json(record_path, record)
    if result['status'] == 'passed' and not pinned_environment_matches:
        result.update({'status': 'blocked', 'reason': 'guest_environment_does_not_match_host_pins'})
        atomic_json(exchange / 'artifacts/result.json', result)
    validation_passed = False
    if result['status'] == 'passed':
        if not reported_tools.get('available') or reported_tools.get('hashes') != bootstrap_tools:
            raise RunnerError('Guest did not attest the current installed bootstrap tools; rerun the guest installer')
        verification_id, verification_exchange = new_exchange(state, 'setup-validation')
        handoff_setup_operation(state, candidate, operation, verification_id, verification_exchange)
        source = snapshot_source(ROOT, verification_exchange, snapshot_state_root(args, state, record))
        verify_setup_sources(verification_exchange, source_digest, environment)
        verification_job = {'version': 1, 'runId': verification_id,
                    'vmId': record['vmId'], 'kind': 'run', 'profile': 'all',
                    'payload': {'stages': ['test'], 'configuration': 'Debug', 'signing': 'local', 'runtimePlatforms': ['macos'],
                                'onlyTesting': ['WindowAuthenticationSessionTests', 'PasswordStorageTests', 'SecretHandlingTests']},
                    'source': source, 'bootstrapTools': bootstrap_tools}
        verification_job['payload']['expectedMacOS'] = macos_identity(record.get('macos'))
        atomic_json(verification_exchange / 'job.json', verification_job)
        stage_planned_result(verification_exchange, verification_job)
        check_setup_stop(operation)
        hook = prepared_guest_hook(state, candidate, record, verification_exchange)
        result = monitor_vm(args, state, candidate, verification_exchange, verification_id, binaries,
                            environment, args.timeout or 7200, keep_operation=True,
                            previous_stops=operation['previousStops'], setup_hook=hook)
        exchange = verification_exchange
        require_current_bootstrap_sources(source_digest)
        validation_passed = result['status'] == 'passed'
        preflight = result.get('preflight', {})
        if validation_passed:
            check_setup_stop(operation)
        provisioning_issue = setup_provisioning_issue(result, record['vmId'], console_user, request_id)
        if result['status'] == 'passed' and provisioning_issue:
            result.update({'status': 'blocked', 'reason': provisioning_issue})
            atomic_json(exchange / 'artifacts/result.json', result)
            record.pop('baseVerifiedAt', None)
            atomic_json(record_path, record)
        if result['status'] == 'passed' and not environment_attested(preflight, environment, record['macos']):
            result.update({'status': 'blocked', 'reason': 'guest_environment_changed_during_validation'})
            atomic_json(exchange / 'artifacts/result.json', result)
    observed_runtimes = 'simulatorRuntimeDiagnostics' in preflight or 'pinnedEnvironment' in preflight
    if (validation_passed or observed_runtimes) and not setup_runtimes_attested(preflight, retired, requested):
        if result['status'] == 'passed':
            reason = 'simulator_runtime_retirement_unverified' if retired else 'simulator_runtime_unavailable'
            result.update({'status': 'blocked', 'reason': reason, 'supersededRuntimes': retired})
            atomic_json(exchange / 'artifacts/result.json', result)
        record.pop('baseVerifiedAt', None)
        atomic_json(record_path, record)
    if result['status'] == 'passed':
        metadata = candidate.lstat()
        record.update({'verifiedAt': datetime.datetime.now(datetime.timezone.utc).isoformat(),
                       'verificationSigningMode': 'local',
                       'buildDataInitializationAllowed': False,
                       'bootstrapTools': bootstrap_tools,
                       'bootstrapSourceDigest': source_digest,
                       'validationResult': str(exchange / 'artifacts/result.json'),
                       'promotionPending': {'backup': 'previous-baseline-' + uuid.uuid4().hex + '.vbvm',
                                            'candidateFileID': [metadata.st_dev, metadata.st_ino]}})
        atomic_json(record_path, record)
        finish_baseline_promotion(state, record)
    print(f'Results: {exchange / "artifacts/result.json"}')
    if result['status'] != 'passed':
        print('Full setup validation is incomplete; see the report and provisioning log for missing prerequisites or failures.')
        print('Rerunning setup reuses retained inputs. Use --candidate for diagnostic runs after base prerequisites are verified.')
        print('The original VirtualBuddy VM was not modified.')
        return 2
    print('Prepared baseline verified with local signing. Run Scripts/test_vm.sh run all; Apple signing is checked only with --signing apple.')
    return 0


def run_tests(args, state, environment, *, result_callback=None):
    record, expected_macos = prepared_vm_record(state, args.vm, environment, candidate=args.candidate)
    template = state / ('candidate.vbvm' if args.candidate else 'baseline.vbvm')
    check_capacity(state, HOST_RESERVE_BYTES)
    run_id, exchange = new_exchange(state, 'run')
    clone = state / 'runs' / (run_id + '.vbvm')
    clone_owned = False
    preparation_reason = 'host_preparation_failed'
    result = None
    register_operation(state, clone, exchange, run_id, 'preparing')
    print(f'VM run: {run_id}\nResults: {exchange}', flush=True)
    try:
        try:
            with clone_cancellation_signals():
                if getattr(args, 'cancellation_requested', lambda: False)():
                    raise KeyboardInterrupt
                binaries = build_tools(state, args.xcode)
                bootstrap_tools = bootstrap_tool_hashes(binaries)
                if record.get('bootstrapTools') != bootstrap_tools:
                    raise RunnerError('Guest bootstrap tools changed. Re-run setup before testing.')
                source = snapshot_source(ROOT, exchange, snapshot_state_root(args, state, record))
                if bootstrap_source_digest(exchange / 'source/Scripts/vm') != record['bootstrapSourceDigest']:
                    raise RunnerError('The snapshotted guest bootstrap/environment does not match the verified VM. Re-run setup before testing.')
                job = {'version': 1, 'runId': run_id, 'vmId': record['vmId'], 'kind': 'run',
                       'profile': args.profile, 'payload': {'stages': args.stage, 'onlyTesting': args.only_testing,
                                                          'signing': args.signing}, 'source': source,
                       'bootstrapTools': bootstrap_tools}
                job['payload']['expectedMacOS'] = expected_macos
                if args.configuration:
                    job['payload']['configuration'] = args.configuration
                if getattr(args, 'runtime_platform', None):
                    job['payload']['runtimePlatforms'] = args.runtime_platform
                if getattr(args, 'interactive_safari', False):
                    job['payload']['interactiveSafari'] = True
                if args.approval_arg:
                    job['payload']['approvalArgs'] = stage_approval_arguments(args.approval_arg, exchange)
                if getattr(args, 'parser_fuzz_replay', None):
                    job['payload']['parserFuzzReplay'] = stage_fuzz_replay(args.parser_fuzz_replay, exchange, wire=False)
                if getattr(args, 'wire_fuzz_replay', None):
                    job['payload']['wireFuzzReplay'] = stage_fuzz_replay(args.wire_fuzz_replay, exchange, wire=True)
                atomic_json(exchange / 'job.json', job)
                plan = stage_planned_result(exchange, job, args)
                preparation = prepared_safari_for_job(record, job, plan)
                if preparation is not None:
                    job['payload']['preparedSafari'] = preparation
                    atomic_json(exchange / 'job.json', job)
                    stage_planned_result(exchange, job, args)
                if getattr(args, 'interactive_safari', False):
                    print('Assisted Safari run: use the owned Safari Activation VM window for extension activation checkpoints. '
                          'The same disposable guest and installation remain active through browser restart.', flush=True)
                print(f'Source: {source["sha256"]}', flush=True)
                if operation_stop_requested(exchange, run_id):
                    raise KeyboardInterrupt
                preparation_reason = 'vm_clone_failed'
                private_directory(clone.parent)
                if clone.exists() or clone.is_symlink():
                    raise RunnerError(f'Clone destination already exists: {clone}')
                register_operation(state, clone, exchange, run_id, 'preparing', clone_owned=True)
                clone_owned = True
                clone_vm(template, clone)
                hook = prepared_guest_hook(state, clone, record, exchange)
                if operation_stop_requested(exchange, run_id):
                    raise KeyboardInterrupt
        except KeyboardInterrupt as error:
            result = finalize_owned_interruption(state, exchange, run_id, 'cancelled', host_error=type(error).__name__)
        except (RunnerError, OSError) as error:
            result = finalize_owned_interruption(state, exchange, run_id, preparation_reason, host_error=str(error))
        else:
            result = monitor_vm(args, state, clone, exchange, run_id, binaries, environment,
                                args.timeout or (48 * 3600 if args.profile == 'extended' else 24 * 3600),
                                keep_operation=True, setup_hook=hook, expected_macos=expected_macos)
    finally:
        try:
            result_path = exchange / 'artifacts/result.json'
            if result_callback is not None and result_path.exists():
                result_callback(result_path, read_json(result_path))
        except Exception:
            if result is not None:
                raise
        finally:
            if clone_owned and (clone.exists() or clone.is_symlink()):
                if clone.is_symlink() or not clone.is_dir():
                    raise RunnerError('The clone path changed type; preserving it for inspection')
                active = read_json(state / 'active.json')
                if (active.get('runId') != run_id or active.get('vm') != str(clone) or
                        active.get('exchange') != str(exchange) or active.get('ownerPID') != os.getpid()):
                    raise RunnerError('Another operation owns the clone; preserving it for inspection')
                ensure_disk_idle(clone)
                if not retain_clone_diagnostics(active):
                    shutil.rmtree(clone)
            if result is not None:
                clear_owned_operation(state, run_id)
    print(f'{result["status"].upper()}: {exchange / "artifacts/result.json"}')
    if result['status'] != 'passed':
        print_failure_replays(state, exchange)
    return 0 if result['status'] == 'passed' else 1


def parser():
    parser = argparse.ArgumentParser(description='Build and test only inside a headless macOS VM. Host Node.js 18+ generates the pure test-plan inventory.')
    parser.add_argument('--vm', type=Path, default=DEFAULT_VM)
    parser.add_argument('--state-dir', type=Path, default=Path(os.environ.get('BW_TEST_VM_STATE_DIR', DEFAULT_STATE)))
    parser.add_argument('--xcode', type=Path, default=Path('/Applications/Xcode.app'))
    commands = parser.add_subparsers(dest='command', required=True)
    commands.add_parser('doctor')
    status_parser = commands.add_parser('status')
    status_parser.add_argument('--diagnose', action='store_true', help='Collect read-only installer evidence from the active macOS upgrade guest')
    commands.add_parser('stop')
    recovery_parser = commands.add_parser('recover-artifacts', allow_abbrev=False,
                                         help='Collect existing diagnostics from a stopped retained VM without rerunning its job')
    recovery_parser.add_argument('run_id')
    recovery_parser.add_argument('--timeout', type=int, help='Collection timeout in seconds (default: 3600)')
    upgrade_parser = commands.add_parser('upgrade-xcode', allow_abbrev=False,
                                        help='Adopt installed Xcode, prepare the VM, and verify the full local suite')
    upgrade_parser.add_argument('--check', action='store_true', help='Preview pins and prerequisites without writing files or starting a VM')
    upgrade_parser.add_argument('--timeout', type=int, help='Per-setup/run timeout in seconds')
    macos_parser = commands.add_parser('upgrade-macos', allow_abbrev=False,
                                      help='Upgrade an isolated VM and promote it after full local verification')
    macos_parser.add_argument('--version', help='Exact target macOS version')
    macos_parser.add_argument('--build', help='Exact target macOS build')
    macos_parser.add_argument('--check', action='store_true', help='Preview prerequisites without writing files or starting a VM')
    macos_parser.add_argument('--resume', metavar='ID', help='Resume the recorded macOS upgrade')
    macos_parser.add_argument('--system-disk-gib', type=int, help='Grow only the isolated system disk to this size before installation')
    macos_parser.add_argument('--abandon', action='store_true', help='Preserve and gracefully stop a proven storage-rejected upgrade; requires --resume')
    macos_parser.add_argument('--interactive', action='store_true', help='Allow the owned upgrade VM window for required guest consent')
    macos_parser.add_argument('--timeout', type=int, help='Per-upgrade/setup/run timeout in seconds')
    setup_parser = commands.add_parser('setup')
    setup_parser.add_argument('--guest-user')
    setup_parser.add_argument('--provision-config', type=Path)
    setup_parser.add_argument('--proof-key-bundle', type=Path)
    setup_parser.add_argument('--provision-new-account', action='store_true')
    setup_parser.add_argument('--safari-activation', action='store_true',
                              help='Prepare genuine Safari extension activation in a current baseline; requires --interactive')
    setup_mode = setup_parser.add_mutually_exclusive_group()
    setup_mode.add_argument('--stage-only', action='store_true')
    setup_mode.add_argument('--interactive', action='store_true', help='Show only the owned setup VM for one-time guest consent')
    setup_parser.add_argument('--timeout', type=int)
    run_parser = commands.add_parser('run', allow_abbrev=False)
    run_parser.add_argument('profile', choices=('all', 'extended'), nargs='?', default='all')
    run_parser.add_argument('--candidate', action='store_true', help='Run diagnostics against a base-verified candidate before setup smoke tests pass')
    run_parser.add_argument('--interactive-safari', action='store_true',
                            help='Show the disposable test VM for genuine user activation of macOS Safari extensions')
    run_parser.add_argument('--signing', choices=('local', 'apple'), default='local',
                            help='Use credential-free local signing by default, or explicitly verify Apple signing prerequisites')
    run_parser.add_argument('--stage', choices=STAGES, action='append', default=[])
    run_parser.add_argument('--only-testing', action='append', default=[])
    run_parser.add_argument('--runtime-platform', choices=('macos', 'ios', 'visionos'), action='append', default=[],
                            help='Limit package XCTest destinations; repeat to select multiple platforms (default: all three)')
    run_parser.add_argument('--configuration', choices=('Debug', 'Release'))
    run_parser.add_argument('--approval-arg', action='append', default=[])
    replay = run_parser.add_mutually_exclusive_group()
    replay.add_argument('--parser-fuzz-replay', type=Path,
                        help='Replay one native parser fuzz artifact with --stage fuzz or --stage parser-fuzz inside the VM')
    replay.add_argument('--wire-fuzz-replay', type=Path,
                        help='Replay a wire protocol failure or case array with --stage fuzz inside the VM')
    run_parser.add_argument('--timeout', type=int)
    return parser


def host_services():
    return SimpleNamespace(
        ROOT=ROOT,
        TOOLS=TOOLS,
        HOST_RESERVE_BYTES=HOST_RESERVE_BYTES,
        RunnerError=RunnerError,
        atomic_json=atomic_json,
        bootstrap_source_digest=bootstrap_source_digest,
        bounded_json_bytes=bounded_json_bytes,
        build_tools=build_tools,
        check_capacity=check_capacity,
        checked=checked,
        clear_owned_operation=clear_owned_operation,
        clone_cow=clone_cow,
        clone_vm=clone_vm,
        completed_baseline_record=completed_baseline_record,
        configure_guest_hardware=configure_guest_hardware,
        ensure_disk_idle=ensure_disk_idle,
        environment_attested=environment_attested,
        execution_lock=execution_lock,
        finish_baseline_promotion=finish_baseline_promotion,
        guest_access_module=guest_access_module,
        guest_setup_password=guest_setup_password,
        hash_regular_file=hash_regular_file,
        inherited_safari_preparation=inherited_safari_preparation,
        macos_identity=macos_identity,
        manifest_node=manifest_node,
        matches_source_vm=matches_source_vm,
        new_exchange=new_exchange,
        open_regular=open_regular,
        operation_stop_requested=operation_stop_requested,
        parser=parser,
        pending_provisioning_package=pending_provisioning_package,
        prepare_baseline_promotion=prepare_baseline_promotion,
        print_failure_replays=print_failure_replays,
        private_directory=private_directory,
        publish_stop=publish_stop,
        read_json=read_json,
        read_plist_dictionary=read_plist_dictionary,
        reconcile_interrupted_operation=reconcile_interrupted_operation,
        register_operation=register_operation,
        require_baseline_identity=require_baseline_identity,
        require_guest_account=require_guest_account,
        require_ordinary_setup_candidate=require_ordinary_setup_candidate,
        require_pending_setup_validation=require_pending_setup_validation,
        run_archive_identity=run_archive_identity,
        run_tests=run_tests,
        setup=setup,
        setup_clone_source=setup_clone_source,
        setup_viewer_binary=setup_viewer_binary,
        snapshot_source=snapshot_source,
        stop_owned_process=stop_owned_process,
        validate_prepared_vm=validate_prepared_vm,
        validate_setup_candidate=validate_setup_candidate,
        validate_vm=validate_vm,
        verify_run_result=verify_run_result,
        xcode_upgrade_module=xcode_upgrade_module,
    )


def main(argv=None):
    args = parser().parse_args(argv)
    os.umask(0o077)
    try:
        if sys.platform != 'darwin' or os.uname().machine != 'arm64':
            raise RunnerError('The host VM launcher requires an Apple silicon Mac')
        args.vm = normalize_source_vm(args.vm)
        args.xcode = args.xcode.expanduser().resolve()
        if getattr(args, 'timeout', None) is not None and args.timeout <= 0:
            raise RunnerError('Timeout must be positive')
        path = args.state_dir.expanduser().absolute()
        validate_state_location(ROOT, path)
        if args.command in ('upgrade-xcode', 'upgrade-macos') and args.check:
            if os.path.lexists(path):
                check_owned_directory(path)
            upgrade = macos_upgrade_module() if args.command == 'upgrade-macos' else xcode_upgrade_module()
            return upgrade.upgrade(host_services(), args, path.resolve())
        state = private_directory(path).resolve()
        if args.command == 'upgrade-macos':
            return macos_upgrade_module().upgrade(host_services(), args, state)
        environment = read_json(TOOLS / 'environment.json')
        if args.command == 'doctor':
            report = host_doctor(args, state, environment)
            print(json.dumps(report, indent=2))
            return 0 if report['status'] == 'passed' else 2
        if args.command in ('status', 'stop'):
            if (state / 'macos-upgrade-active.json').exists():
                controlled = macos_upgrade_module().control(host_services(), args, state)
                if controlled is not None:
                    return controlled
            if getattr(args, 'diagnose', False):
                raise RunnerError('Installer diagnostics require an existing macOS upgrade transaction')
            if not (state / 'active.json').exists():
                print('No VM operation is active.')
                return 0
            active = read_json(state / 'active.json')
            exchange = Path(active['exchange'])
            if exchange.is_symlink() or not any(exchange.resolve().is_relative_to(state / folder) for folder in ('results', 'setup')):
                raise RunnerError('Active operation points outside runner-owned results')
            if args.command == 'stop':
                publish_stop(exchange, active['runId'], requested=True)
                print(f'Stop requested for {active["runId"]}. Diagnostics will be retained.')
            else:
                status_path = exchange / 'vm-status.json'
                if status_path.exists():
                    active['vmStatus'] = read_json(status_path)
                print(json.dumps(active, indent=2))
            return 0
        with execution_lock(state):
            if (state / 'macos-upgrade-active.json').exists():
                macos_upgrade_module().ensure_no_supervisor(host_services(), state)
            if args.command == 'recover-artifacts':
                active = read_json(state / 'active.json') if (state / 'active.json').exists() else {}
                if is_recovery_operation(state, active):
                    reconcile_interrupted_operation(state)
                return recovery_module().recover(host_services(), args, state)
            reconcile_interrupted_operation(state)
            if args.command == 'setup':
                return setup(args, state, environment)
            if args.command == 'upgrade-xcode':
                return xcode_upgrade_module().upgrade(host_services(), args, state)
            return run_tests(args, state, environment)
    except (RunnerError, OSError, ValueError, KeyError, RuntimeError) as error:
        print(f'VM testing blocked: {error}', file=sys.stderr)
        return 2


if __name__ == '__main__':
    sys.exit(main())
