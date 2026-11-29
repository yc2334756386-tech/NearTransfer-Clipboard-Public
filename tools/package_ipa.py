"""Package a REAL arm64 iPhone build; rejects source folders and simulator products."""
import argparse
import hashlib
import json
from pathlib import Path
import plistlib
import struct
import subprocess
import zipfile


def validate_binary(binary: Path):
    data = binary.read_bytes()
    if len(data) < 32 or data[:4] != b'\xcf\xfa\xed\xfe':
        raise ValueError(f'{binary.name}: expected a built 64-bit Mach-O, not source or a placeholder')
    _, cpu, _, _, count, _, _, _ = struct.unpack_from('<8I', data)
    if cpu != 0x0100000C:
        raise ValueError(f'{binary.name}: arm64 iPhone binary required')
    offset, platform = 32, None
    for _ in range(count):
        command, size = struct.unpack_from('<II', data, offset)
        if size < 8 or offset + size > len(data):
            raise ValueError('Invalid Mach-O load commands')
        if command == 0x32:  # LC_BUILD_VERSION
            platform = struct.unpack_from('<I', data, offset + 8)[0]
        offset += size
    if platform != 2:  # PLATFORM_IOS, not PLATFORM_IOSSIMULATOR (7)
        raise ValueError(f'{binary.name}: expected device iOS platform 2, found {platform}')


def package(app: Path, output: Path, include_share_extension: bool = True, adhoc_entitlements: bool = False):
    if not app.is_dir() or app.suffix != '.app':
        raise ValueError('A compiled .app directory is required')
    bundles = [app] + sorted((app / 'PlugIns').glob('*.appex'))
    if not bundles[1:]:
        raise ValueError('Share extension is missing from the compiled app')
    ids = []
    for bundle in bundles:
        with (bundle / 'Info.plist').open('rb') as handle:
            info = plistlib.load(handle)
        executable = info.get('CFBundleExecutable', '')
        if not executable or '/' in executable or '$(' in executable:
            raise ValueError('Info.plist is not a compiled bundle Info.plist')
        validate_binary(bundle / executable)
        if adhoc_entitlements:
            subprocess.run(['codesign', '--verify', '--strict', str(bundle)], check=True)
            result = subprocess.run(['codesign', '-d', '--entitlements', ':-', str(bundle)], check=True, capture_output=True)
            entitlements = plistlib.loads(result.stdout)
            if entitlements.get('com.apple.security.application-groups') != ['group.dev.neartransfer.app']:
                raise ValueError('Missing embedded NearTransfer App Group entitlement')
        ids.append(info['CFBundleIdentifier'])
    if not include_share_extension:
        ids = ids[:1]
    output.parent.mkdir(parents=True, exist_ok=True)
    temp = output.with_suffix('.ipa.tmp')
    with zipfile.ZipFile(temp, 'w', compression=zipfile.ZIP_DEFLATED) as archive:
        for file in sorted(app.rglob('*')):
            if not include_share_extension and file.relative_to(app).parts[0] == 'PlugIns':
                continue
            if file.is_file():
                archive.write(file, (Path('Payload') / app.name / file.relative_to(app)).as_posix())
    temp.replace(output)
    digest = hashlib.sha256(output.read_bytes()).hexdigest()
    output.with_suffix('.ipa.sha256').write_text(digest + '  ' + output.name + '\n', encoding='utf-8')
    report = {'file': output.name, 'sha256': digest, 'bytes': output.stat().st_size,
              'bundles': ids, 'architecture': 'arm64', 'platform': 'iOS device',
              'share_extension': include_share_extension, 'signed': adhoc_entitlements,
              'signature_kind': 'adhoc-entitlements' if adhoc_entitlements else 'unsigned',
              'requires_user_resigning': True}
    output.with_suffix('.build.json').write_text(json.dumps(report, indent=2), encoding='utf-8')
    print(json.dumps(report, indent=2))
    return report


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--app', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--without-share-extension', action='store_true',
                        help='Package only the verified main app for signing without extension capabilities')
    parser.add_argument('--adhoc-entitlements', action='store_true')
    args = parser.parse_args()
    package(args.app.resolve(), args.output.resolve(), not args.without_share_extension, args.adhoc_entitlements)
