"""Run in a venv installed from companion/desktop-requirements.txt plus PyInstaller."""
import argparse
from datetime import datetime, timezone
import hashlib
from importlib.metadata import distribution
import json
import os
from pathlib import Path
import shutil
import ssl
import subprocess
import sys
import zipfile

ROOT = Path(__file__).resolve().parents[1]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--output', type=Path, default=ROOT.parent / 'NearTransfer-0.7.3.1-Windows')
    args = parser.parse_args()
    extras = []
    # Some managed Python runtimes load a bundled CA policy in SSLContext.
    # Preserve that policy when freezing, rather than altering TLS behavior.
    ca_policy = Path(ssl.__file__).with_name('codex-rejected-cas.pem')
    if ca_policy.exists(): extras += ['--add-data', str(ca_policy) + ';.']
    # A workstation's unrelated media tools can export incompatible ICU DLLs.
    # Resolve dependencies from this Python/Qt runtime and Windows only.
    build_environment = os.environ.copy()
    windows_root = Path(build_environment.get('SystemRoot', r'C:\Windows'))
    build_environment['PATH'] = os.pathsep.join(map(str, [Path(sys.executable).parent,
        Path(sys.base_prefix), Path(sys.base_prefix) / 'DLLs', windows_root / 'System32', windows_root]))
    subprocess.run([sys.executable, '-m', 'PyInstaller', '--clean', '--noconfirm', '--onedir', '--windowed',
        '--name', 'NearTransfer', '--icon', str(ROOT / 'companion/assets/app.ico'),
        '--version-file', str(ROOT / 'tools/windows-version.txt'),
        '--add-data', str(ROOT / 'companion/assets') + ';assets',
        '--collect-submodules', 'zeroconf', '--distpath', str(ROOT / 'build/windows-dist'),
        '--workpath', str(ROOT / 'build/pyinstaller'), '--specpath', str(ROOT / 'build'),
        *extras, str(ROOT / 'companion/desktop.py')], check=True, cwd=ROOT, env=build_environment)
    output = args.output.resolve()
    # Refuse stale folder merges: the user gets a complete, reproducible folder.
    if output.exists():
        raise FileExistsError(f'Delivery folder already exists: {output}')
    shutil.copytree(ROOT / 'build/windows-dist/NearTransfer', output)
    shutil.copy2(ROOT / 'docs/WINDOWS_QUICKSTART.txt', output / '开始使用.txt')
    license_root = output / 'LICENSES'
    license_root.mkdir()
    shutil.copytree(ROOT / 'companion/licenses', license_root / 'Qt', dirs_exist_ok=True)
    shutil.copy2(ROOT / 'docs/THIRD_PARTY.md', output / 'THIRD_PARTY.md')
    packages = ['PySide6-Essentials', 'shiboken6', 'cryptography', 'cffi', 'psutil', 'zeroconf', 'ifaddr', 'PyInstaller']
    versions = {}
    for name in packages:
        dist = distribution(name)
        versions[name] = dist.version
        for item in dist.files or []:
            if '.dist-info/' in str(item) and any(word in item.name.lower() for word in ['license', 'copying', 'notice']):
                destination = license_root / name / item.name
                destination.parent.mkdir(exist_ok=True)
                shutil.copy2(dist.locate_file(item), destination)
    python_license = Path(sys.base_prefix) / 'LICENSE.txt'
    if python_license.exists(): shutil.copy2(python_license, license_root / 'Python-LICENSE.txt')
    executable = output / 'NearTransfer.exe'
    report = {'version': '0.7.3.1', 'built_at_utc': datetime.now(timezone.utc).isoformat(),
              'platform': 'Windows x64', 'python': sys.version, 'packages': versions,
              'executable_sha256': hashlib.sha256(executable.read_bytes()).hexdigest()}
    (output / 'build-info.json').write_text(json.dumps(report, indent=2), encoding='utf-8')
    archive_path = output.parent / (output.name + '.zip')
    with zipfile.ZipFile(archive_path, 'w', zipfile.ZIP_DEFLATED, compresslevel=6) as archive:
        for file in output.rglob('*'):
            if file.is_file(): archive.write(file, (Path(output.name) / file.relative_to(output)).as_posix())
    archive_hash = hashlib.sha256(archive_path.read_bytes()).hexdigest()
    archive_path.with_suffix('.zip.sha256').write_text(archive_hash + '  ' + archive_path.name + '\n', encoding='utf-8')
    print(json.dumps({'folder': str(output), 'archive': str(archive_path), 'sha256': archive_hash}, ensure_ascii=False))


if __name__ == '__main__': main()
