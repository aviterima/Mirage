"""Prefer the owner's iPhone model and record the actual available runtime."""
import json
import os
from pathlib import Path
import re
import sys

inventory = json.loads(Path(sys.argv[1]).read_text())
exact_os = os.environ.get('MIRAGE_EXACT_IOS', '')
exact_runtime = 'com.apple.CoreSimulator.SimRuntime.iOS-' + exact_os.replace('.', '-')
candidates = []
for runtime, devices in inventory['devices'].items():
    if '.iOS-' not in runtime or (exact_os and runtime != exact_runtime):
        continue
    version = tuple(int(n) for n in re.findall(r'\d+', runtime.split('.iOS-')[1]))
    for device in devices:
        if exact_os and (device['name'] != 'iPhone 17 Pro' or device.get('deviceTypeIdentifier') != 'com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro'):
            continue
        if device.get('isAvailable') and 'iPhone' in device['name']:
            candidates.append((device['name'] == 'iPhone 17 Pro', version, runtime, device))
if not candidates and exact_os:
    record = {'requestedModel': 'iPhone 17 Pro', 'physicalTargetOS': exact_os, 'physicalTargetBuild': '23G90' if exact_os == '26.6.2' else None,
              'status': 'requested simulator unavailable', 'nativeTestsExecuted': False, 'physicalAcceptance': False}
    Path(sys.argv[2]).write_text(json.dumps(record, indent=2) + '\n')
    raise SystemExit(f'iPhone 17 Pro / iOS {exact_os} is unavailable. No other runtime was selected.')
if not candidates:
    raise SystemExit('No available iPhone simulator; physical acceptance is not substituted.')
matched, _, runtime, device = max(candidates, key=lambda row: (row[0], row[1]))
record = {'name': device['name'], 'runtime': runtime, 'udid': device['udid'],
          'requestedModel': 'iPhone 17 Pro', 'modelMatched': matched,
          'physicalTargetOS': '26.6.2', 'physicalAcceptance': False}
Path(sys.argv[2]).write_text(json.dumps(record, indent=2) + '\n')
print(device['udid'])
