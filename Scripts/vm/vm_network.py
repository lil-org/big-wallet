import re


def network_device(hardware):
    devices = hardware.get('networkDevices') if isinstance(hardware, dict) else None
    if not isinstance(devices, list) or len(devices) != 1 or not isinstance(devices[0], dict):
        raise ValueError('The VM must have one configured macOS network device')
    return devices[0]


def normalize_mac(value):
    parts = value.lower().split(':') if isinstance(value, str) else []
    if len(parts) != 6 or any(not re.fullmatch('[0-9a-f]{1,2}', part) for part in parts):
        raise ValueError('The VM requires a valid fixed MAC address')
    normalized = ':'.join(part.zfill(2) for part in parts)
    if int(parts[0], 16) & 1 or normalized == '00:00:00:00:00:00':
        raise ValueError('The VM requires a unicast MAC address')
    return normalized


def configured_mac(hardware):
    return normalize_mac(network_device(hardware).get('macAddress'))
