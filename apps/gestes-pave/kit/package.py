#!/usr/bin/env python3
import hashlib
import plistlib
import stat
import subprocess
import zipfile
from pathlib import Path


def checked(*args):
    return subprocess.check_output(args, stderr=subprocess.STDOUT, text=True)


def package():
    output = Path(__file__).resolve().parents[3] / 'target' / 'gestes-pave-kit'
    bundle = output / 'Gestes Pavé.app'
    contents = bundle / 'Contents'
    binaries = ['MacOS/gestes-pave', 'Helpers/amazon-gestures', 'Helpers/apple-gestures-usb-probe']
    expected = set(binaries + ['Info.plist', '_CodeSignature/CodeResources', 'Resources/Trackpad.icns',
                              'Resources/LICENSE-MIT', 'Resources/LICENSE-APACHE', 'Resources/THIRD-PARTY-NOTICES.txt'])
    paths = list(bundle.rglob('*'))
    if bundle.is_symlink() or any(item.is_symlink() for item in paths):
        raise SystemExit('Refusing symbolic links')
    if {str(item.relative_to(contents)) for item in paths if item.is_file()} != expected:
        raise SystemExit('Unexpected bundle contents')
    checked('codesign', '--verify', '--deep', '--strict', bundle)
    for binary in binaries:
        executable = contents / binary
        if checked('lipo', '-archs', executable).strip() != 'arm64':
            raise SystemExit('Wrong architecture')
        details = checked('codesign', '-dv', '--verbose=4', executable)
        if 'Signature=adhoc' not in details or 'Authority=' in details or 'TeamIdentifier=not set' not in details:
            raise SystemExit('Expected an anonymous ad hoc signature')
    version = plistlib.loads((contents / 'Info.plist').read_bytes())['CFBundleShortVersionString']
    if not all(word.isdecimal() for word in version.split('.')):
        raise SystemExit('Unexpected version')
    archive = output / f'Gestes-Pave-{version}-macOS-arm64.zip'
    with zipfile.ZipFile(archive, 'x', compression=zipfile.ZIP_DEFLATED) as zipped:
        for name in sorted(expected):
            data = (contents / name).read_bytes()
            if any(value in data for value in (b'/Users/', b'/home/', b'/private/var/', b'Apple Development:',
                                               b'-----BEGIN PRIVATE KEY', b'github_pat_', b'ghp_')):
                raise SystemExit(f'Unexpected private metadata in {name}')
            entry = zipfile.ZipInfo(f'{bundle.name}/Contents/{name}')
            entry.create_system = 3
            entry.external_attr = (stat.S_IFREG | (0o755 if name in binaries else 0o644)) << 16
            zipped.writestr(entry, data, compress_type=zipfile.ZIP_DEFLATED)
    digest = hashlib.sha256(archive.read_bytes()).hexdigest()
    with (output / 'SHA256SUMS').open('x') as sums:
        sums.write(f'{digest}  {archive.name}\n')
    print(archive.name, digest)


if __name__ == '__main__':
    package()
