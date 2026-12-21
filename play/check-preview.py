"""Validate release assets, flags and native alignment before signing or distributing."""
import hashlib
from pathlib import Path
import struct
import sys
from zipfile import ZipFile

def require(ok, message):
    if not ok:
        raise SystemExit(message)

bundle = Path(sys.argv[1])
root = Path(__file__).resolve().parents[1]
config = (root / 'android/app/build/generated/source/buildConfig/release/com/mirage/spike/BuildConfig.java').read_text()
for expected in ('APPLICATION_ID = "com.erikaai.mirage";', 'VERSION_NAME = "0.20.0";',
                 'VERSION_CODE = 48;', 'PLAY_CHECKOUT = false;', 'EXPERIMENTAL_LANGUAGE_MODEL = false;'):
    require(expected in config, f'Missing expected flag: {expected}')
with ZipFile(bundle) as archive:
    require(archive.testzip() is None, 'Corrupt ZIP entry')
    require(archive.getinfo('base/assets/model-en-us/am/final.mdl').file_size > 0, 'Missing voice model')
    require(archive.read('base/assets/mirage_privacy.html') == (root / 'play/privacy.html').read_bytes(),
            'Check the in-app privacy policy')
    libs = [n for n in archive.namelist() if n.startswith('base/lib/') and n.endswith('.so')]
    for abi in ('arm64-v8a', 'x86_64'):
        require(f'base/lib/{abi}/liblitertlm_jni.so' in libs, f'Missing language runtime for {abi}')
    errors = []
    for name in libs:
        data = archive.read(name)
        require(data[:6] == b'\x7fELF\x02\x01', 'Expected 64-bit little-endian ELF: ' + name)
        offset, = struct.unpack_from('<Q', data, 32)
        stride, count = struct.unpack_from('<HH', data, 54)
        loads = [struct.unpack_from('<IIQQQQQQ', data, offset + i * stride) for i in range(count)]
        aligns = [ph[-1] for ph in loads if ph[0] == 1]
        print(name, 'minimum LOAD alignment:', min(aligns, default=0))
        if not aligns or min(aligns) < 16384:
            errors.append(name)
    require(not errors, '16 KB alignment check failed: ' + ', '.join(errors))
print('Preview bundle checks passed. Bytes:', bundle.stat().st_size)
print('SHA-256:', hashlib.sha256(bundle.read_bytes()).hexdigest())
