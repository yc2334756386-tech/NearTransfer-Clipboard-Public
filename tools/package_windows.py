"""Package an existing Windows x64 app folder, without rebuilding or running it."""
import argparse
import hashlib
import json
import uuid
import warnings
import zipfile
from pathlib import Path

warnings.filterwarnings('ignore', category=DeprecationWarning)
import msilib
from msilib import schema, sequence


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--source', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--version', default='0.7.3')
    args = parser.parse_args()
    source = args.source.resolve()
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    files = sorted(p for p in source.rglob('*') if p.is_file())
    if not (source / 'NearTransfer.exe').is_file():
        raise SystemExit('Missing NearTransfer.exe')
    version = args.version
    stem = f'NearTransfer-{version}-Windows-x64'
    archive = output / (stem + '.zip')
    with zipfile.ZipFile(archive, 'w', zipfile.ZIP_DEFLATED, compresslevel=6) as z:
        for path in files:
            z.write(path, Path(f'NearTransfer-{version}-Windows') / path.relative_to(source))
    installer = output / (stem + '.msi')
    build_msi(source, files, installer, version)
    hashes = []
    for path in (archive, installer):
        hashes.append(hashlib.sha256(path.read_bytes()).hexdigest() + '  ' + path.name)
        print(f'{path.name}: {path.stat().st_size:,} bytes')
    (output / 'Windows-SHA256SUMS.txt').write_text('\n'.join(hashes) + '\n', encoding='utf-8')
    manifest = {
        'version': version, 'platform': 'Windows x64', 'file_count': len(files),
        'executable_sha256': hashlib.sha256((source / 'NearTransfer.exe').read_bytes()).hexdigest(),
        'packaging_only': True, 'tests_run': False,
    }
    (output / 'Windows-package-info.json').write_text(
        json.dumps(manifest, indent=2) + '\n', encoding='utf-8')


def build_msi(source, files, installer, version):
    parts = [int(p) for p in version.split('.')]
    if len(parts) == 4:
        parts = [parts[0], parts[1], parts[2] * 100 + parts[3]]
    msi_version = '.'.join(map(str, parts))
    ns = uuid.UUID('cfb91a3a-c8c7-4f62-bbbd-82ee59eb7e1f')
    guid = lambda name: '{' + str(uuid.uuid5(ns, name)).upper() + '}'
    db = msilib.init_database(str(installer), schema, 'NearTransfer',
                             guid('product-' + version), msi_version, 'NearTransfer')
    msilib.add_tables(db, sequence)
    # Basic Windows Installer progress UI, including double-click installation.
    view = db.OpenView('DELETE FROM `InstallUISequence` WHERE `Sequence` < 0')
    view.Execute(None)
    view.Close()
    msilib.add_data(db, 'Property', [
        ('ALLUSERS', '1'), ('INSTALLLEVEL', '1'), ('LIMITUI', '1'),
        ('ARPNOMODIFY', '1'), ('UpgradeCode', guid('upgrade')),
        ('ARPURLINFOABOUT', 'https://github.com/yc2334756386-tech/NearTransfer-Clipboard-Public'),
    ])
    msilib.add_data(db, 'LaunchCondition', [
        ('VersionNT64', 'This application requires 64-bit Windows.'),
    ])
    msilib.add_data(db, 'Upgrade', [
        (guid('upgrade'), None, msi_version, None, 1, None, 'OLDPRODUCTS'),
    ])
    msilib.add_data(db, 'Property', [('SecureCustomProperties', 'OLDPRODUCTS')])
    cab = msilib.CAB('NearTransfer.cab')
    root = msilib.Directory(db, cab, None, str(source), 'TARGETDIR', 'SourceDir')
    program = msilib.Directory(db, cab, root, '.', 'ProgramFiles64Folder', '.')
    install = msilib.Directory(db, cab, program, '.', 'INSTALLDIR', 'NEARTR~1|NearTransfer')
    menu = msilib.Directory(db, cab, root, '.', 'ProgramMenuFolder', '.')
    msilib.Directory(db, cab, root, '.', 'DesktopFolder', '.')
    feature = msilib.Feature(db, 'MainFeature', 'NearTransfer', 'NearTransfer application',
                             1, directory='INSTALLDIR')
    feature.set_current()
    directories = {Path('.'): install}
    exe_component = None
    for index, path in enumerate(files):
        relative = path.relative_to(source)
        parent = relative.parent
        for depth in range(1, len(parent.parts) + 1):
            current = Path(*parent.parts[:depth])
            if current in directories:
                continue
            owner = directories[current.parent]
            name = current.name
            directories[current] = msilib.Directory(
                db, cab, owner, name, 'D' + str(len(directories)),
                owner.make_short(name) + '|' + name)
        directory = directories[parent]
        component = 'C' + str(index)
        directory.start_component(component, feature, flags=0, keyfile=path.name,
                                  uuid=guid(relative.as_posix()))
        directory.add_file(path.name, src=str(path))
        if relative.as_posix() == 'NearTransfer.exe':
            exe_component = component
    msilib.add_data(db, 'Shortcut', [
        ('StartMenu', menu.logical, 'NearTransfer', exe_component, 'MainFeature',
         None, 'NearTransfer', None, None, None, None, 'INSTALLDIR'),
        ('Desktop', 'DesktopFolder', 'NearTransfer', exe_component, 'MainFeature',
         None, 'NearTransfer', None, None, None, None, 'INSTALLDIR'),
    ])
    cab.commit(db)
    db.Commit()
    del db


if __name__ == '__main__':
    main()
