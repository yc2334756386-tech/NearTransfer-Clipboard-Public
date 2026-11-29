"""Embed App Group entitlements in a complete IPA for the user's re-signing tool.

Ad-hoc signatures do not authorize installation on a stock iPhone. The user
must re-sign both bundles with an Apple profile granting the same App Group.
"""
import argparse
from pathlib import Path
import plistlib
import shutil
import subprocess
from package_ipa import package


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--app', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    staging = args.output.parent / 'self-sign-staging'
    if staging.exists():
        raise FileExistsError(staging)
    app = staging / args.app.name
    shutil.copytree(args.app, app)
    ent = staging / 'NearTransfer.entitlements'
    ent.write_bytes(plistlib.dumps({'com.apple.security.application-groups': ['group.dev.neartransfer.app']}))
    for bundle in [*sorted((app / 'PlugIns').glob('*.appex')), app]:
        subprocess.run(['codesign', '--force', '--sign', '-', '--generate-entitlement-der',
                        '--entitlements', str(ent), str(bundle)], check=True)
    package(app, args.output, adhoc_entitlements=True)
    shutil.rmtree(staging)


if __name__ == '__main__':
    main()
