#!/usr/bin/env python3
"""Make the Personal Team project's single external Swift package local, at its recorded commit."""
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile

URL = 'https://github.com/weichsel/ZIPFoundation.git'


def vendor(kit, resolved, checkout=None):
    pins = json.loads(resolved.read_text())['pins']
    if len(pins) != 1 or pins[0]['identity'] != 'zipfoundation' or pins[0]['location'] != URL:
        raise ValueError('Expected exactly the pinned ZIPFoundation dependency.')
    state = pins[0]['state']
    revision, version = state['revision'], state['version']
    if not re.fullmatch(r'[0-9a-f]{40}', revision) or not re.fullmatch(r'\d+\.\d+\.\d+', version):
        raise ValueError('Invalid package pin.')
    manifest = kit / 'MirageCore' / 'Package.swift'
    original = f'.package(url: "{URL}", exact: "{version}")'
    text = manifest.read_text()
    if text.count(original) != 1:
        raise ValueError('The MirageCore manifest does not match its package pin.')
    destination = kit / 'Vendor' / 'ZIPFoundation'
    destination.mkdir(parents=True)
    with tempfile.TemporaryDirectory() as temp:
        if checkout is None or not checkout.is_dir():
            checkout = Path(temp) / 'upstream'
            subprocess.run(['git', 'init', '--quiet', str(checkout)], check=True)
            subprocess.run(['git', '-C', str(checkout), 'fetch', '--quiet', '--depth=1', URL, revision], check=True)
        git = ['git', '-C', str(checkout)]
        if subprocess.check_output(git + ['rev-parse', f'{revision}^{{commit}}'], text=True).strip() != revision:
            raise ValueError('ZIPFoundation revision did not verify.')
        # Preserve upstream package manifests, Swift/C sources, privacy resources, tests and MIT license.
        # Export tracked bytes rather than copying a mutable checkout or its Git configuration.
        archive = Path(temp) / 'package.tar'
        subprocess.run(git + ['archive', '--format=tar', '-o', str(archive), revision,
                              'Package.swift', 'Package@swift-5.9.swift', 'Sources', 'Tests', 'LICENSE'], check=True)
        subprocess.run(['tar', '-xf', str(archive), '-C', str(destination)], check=True)
    manifest.write_text(text.replace(original, '.package(path: "../Vendor/ZIPFoundation")'))
    (kit / 'Vendor' / 'ZIPFoundation-pin.json').write_text(json.dumps(pins[0], indent=2) + '\n')


if __name__ == '__main__':
    vendor(Path(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3]) if len(sys.argv) == 4 else None)
