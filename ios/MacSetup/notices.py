#!/usr/bin/env python3
"""Include locked Mac dependencies' license metadata and source notices in the app."""
from pathlib import Path
import json
import re
import sys

metadata = json.load(sys.stdin)
nodes = {node['id']: node for node in metadata['resolve']['nodes']}
root = metadata['resolve']['root']
visited = set()
queue = [root]
while queue:
    current = queue.pop()
    if current in visited:
        continue
    visited.add(current)
    queue.extend(dep['pkg'] for dep in nodes[current]['deps']
                 if any(kind['kind'] != 'dev' for kind in dep['dep_kinds']))

print('Prepare This iPhone • Rust USB helper third-party notices\n')
for package in sorted(metadata['packages'], key=lambda p: (p['name'], p['version'])):
    if package['id'] not in visited or package['id'] == root:
        continue
    base = Path(package['manifest_path']).parent
    files = {p for p in base.iterdir() if p.is_file() and re.match(r'^(license|licence|notice|copying)(?:$|[._-])', p.name, re.I)}
    if package.get('license_file'):
        files.add(base / package['license_file'])
    if package['name'] == 'idevice':
        files.add(base.parent / 'LICENSE.txt')
    print(package['name'], package['version'], package.get('license'), package.get('repository') or '')
    print(', '.join(package.get('authors') or []))
    for file in sorted(files):
        print(file.read_text(encoding='utf-8', errors='replace'))
    print()
