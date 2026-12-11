#!/usr/bin/env python3
"""Publish the signed sync-test APK and atomically advance its update feed."""
import argparse
import datetime
import hashlib
import json
import os
import pathlib
import re
import shlex
import subprocess
import tempfile
import urllib.error
import urllib.parse
import urllib.request

PACKAGE = 'com.psyche.kelivo.sync'
CERTIFICATE = '6106416a54fc410f22d3bf871631e011ef73e796a55b3c03617e0964f8ef1be9'
BASE_URL = 'https://sync.swlyes.top/updates/'
OSS_BASE_URL = 'https://download.swlyes.top/updates/'
OSSUTIL = pathlib.Path('/home/lenovo/.local/share/kelivo-tools/ossutil-2.4.0-linux-amd64/ossutil')
REMOTE_DIRECTORY = '/www/wwwroot/sync.swlyes.top/updates'
BUILD_TOOLS = pathlib.Path('/home/lenovo/.local/share/kelivo-tools/android-sdk/build-tools/36.0.0')
SSH = [os.environ.get('KELIVO_PUBLISH_SSH', 'ssh'), '-p', '22', '-l', 'root', '-o', 'BatchMode=yes', '世界树']


def stage_file(local, name):
    # Streaming through SSH also accepts a Windows client from WSL, without path conversion.
    script = 'import os,pathlib,shutil,sys; p=pathlib.Path(sys.argv[1]); f=p.open("wb"); os.chmod(p,0o600); shutil.copyfileobj(sys.stdin.buffer,f); f.flush(); os.fsync(f.fileno()); f.close()'
    command = 'python3 -c ' + shlex.quote(script) + ' ' + shlex.quote(REMOTE_DIRECTORY + '/' + name)
    with local.open('rb') as source:
        subprocess.run(SSH + [command], stdin=source, check=True)


def release_metadata(apk, notes, bootstrap=False):
    badging = subprocess.check_output([str(BUILD_TOOLS / 'aapt'), 'dump', 'badging', str(apk)], text=True)
    package = re.search(r"package: name='([^']+)' versionCode='(\d+)' versionName='([^']+)'", badging)
    if not package or package[1] != PACKAGE or not re.fullmatch(r'\d+\.\d+\.\d+', package[3]):
        raise ValueError('APK package/version must match the sync-test app')
    signature = subprocess.check_output([str(BUILD_TOOLS / 'apksigner'), 'verify', '--print-certs', str(apk)], text=True)
    certificates = re.findall(r'certificate SHA-256 digest: ([0-9a-f]+)', signature)
    if certificates != [CERTIFICATE]:
        raise ValueError('APK signature would not preserve the installed application')
    if not 0 < apk.stat().st_size <= 256 * 1024 * 1024:
        raise ValueError('APK exceeds updater size limit')
    filename = f'Kelivo-Sync-{package[3]}+{package[2]}-arm64.apk'
    hasher = hashlib.sha256()
    with apk.open('rb') as file:
        for block in iter(lambda: file.read(1024 * 1024), b''):
            hasher.update(block)
    digest = hasher.hexdigest()
    return filename, {
        'app': PACKAGE,
        'latest': {
            'version': package[3], 'build': int(package[2]),
            'releasedAt': datetime.datetime.now(datetime.timezone.utc).isoformat(),
            'notes': notes, 'mandatory': False,
            'sha256': digest, 'sizeBytes': apk.stat().st_size,
            'downloads': {'android': BASE_URL + filename if bootstrap else OSS_BASE_URL + urllib.parse.quote(filename, safe='')},
        },
    }


def verify_oss_release(filename, metadata):
    """Read the public APK before advertising it to phones; never overwrite releases."""
    url = OSS_BASE_URL + urllib.parse.quote(filename, safe='')
    try:
        response = urllib.request.urlopen(url, timeout=30)
    except urllib.error.HTTPError as error:
        if error.code == 404:
            return False
        raise
    with response:
        if response.geturl() != url:
            raise ValueError('Unexpected OSS download redirect')
        hasher = hashlib.sha256()
        size = 0
        for block in iter(lambda: response.read(1024 * 1024), b''):
            size += len(block)
            if size > metadata['latest']['sizeBytes']:
                raise ValueError('Public OSS APK exceeds expected size')
            hasher.update(block)
        if size != metadata['latest']['sizeBytes'] or hasher.hexdigest() != metadata['latest']['sha256']:
            raise ValueError('Public OSS APK integrity check failed')
    return True


def upload_oss(apk, filename, metadata):
    if verify_oss_release(filename, metadata):
        return
    if not OSSUTIL.is_file():
        raise RuntimeError('Install ossutil 2.4.0 before publishing')
    # Credentials come from ossutil config/environment, never command arguments or APKs.
    result = subprocess.run([
        str(OSSUTIL), 'api', 'put-object', '--bucket', 'xxs-apk',
        '--key', 'updates/' + filename, '--body', 'file://' + str(apk.resolve()),
        '--region', 'cn-beijing', '--endpoint', 'https://oss-cn-beijing.aliyuncs.com',
        '--proxy', 'env',
        '--forbid-overwrite=true', '--content-type', 'application/vnd.android.package-archive',
        '--cache-control', 'public,max-age=31536000,immutable',
    ], capture_output=True, text=True)
    if result.returncode:
        raise RuntimeError('OSS upload failed; check publisher credentials and xxs-apk/updates permissions')
    if not verify_oss_release(filename, metadata):
        raise RuntimeError('Uploaded APK is not publicly downloadable; update feed was not changed')


def publish(apk, notes, bootstrap=False):
    filename, metadata = release_metadata(apk, notes, bootstrap)
    build = metadata['latest']['build']
    preflight = '''import json,pathlib,sys
current=pathlib.Path(sys.argv[1])/'update.json'
if current.exists():
 old=json.loads(current.read_text(encoding='utf-8'))['latest']
 assert int(sys.argv[2])>old['build'] or (int(sys.argv[2])==old['build'] and sys.argv[3]==old['sha256']), 'refusing downgrade or rebuild of published version'
'''
    subprocess.run(SSH + ['python3 -c ' + shlex.quote(preflight) + ' ' + ' '.join(map(shlex.quote, [REMOTE_DIRECTORY, str(build), metadata['latest']['sha256']]))], check=True)
    upload_oss(apk, filename, metadata)
    subprocess.run(SSH + [f'mkdir -p {REMOTE_DIRECTORY}'], check=True)
    with tempfile.TemporaryDirectory(prefix='kelivo-publish-') as temporary:
        manifest = pathlib.Path(temporary) / 'update.json'
        manifest.write_text(json.dumps(metadata, ensure_ascii=False, indent=2), encoding='utf-8')
        if bootstrap:
            stage_file(apk, f'.incoming-{build}.apk')
        stage_file(manifest, f'.incoming-{build}.json')
    remote = '''import hashlib,json,os,pathlib,sys
root=pathlib.Path(sys.argv[1]); build=int(sys.argv[2]); filename=sys.argv[3]
manifest=root/('.incoming-'+str(build)+'.json'); candidate=json.loads(manifest.read_text(encoding='utf-8'))
assert candidate['app']=='com.psyche.kelivo.sync' and candidate['latest']['build']==build
apk=root/('.incoming-'+str(build)+'.apk')
bootstrap=sys.argv[4]=='true'
if bootstrap:
 hasher=hashlib.sha256()
 with apk.open('rb') as f:
  for block in iter(lambda:f.read(1024*1024),b''): hasher.update(block)
 assert hasher.hexdigest()==candidate['latest']['sha256']
 assert apk.stat().st_size==candidate['latest']['sizeBytes']
current=root/'update.json'
if current.exists():
 old=json.loads(current.read_text(encoding='utf-8'))['latest']
 assert build>old['build'] or (build==old['build'] and candidate['latest']['sha256']==old['sha256']), 'refusing downgrade or rebuild of published version'
if bootstrap:
 os.chmod(apk,0o644); os.replace(apk,root/filename)
os.chmod(manifest,0o644); os.replace(manifest,current)
print(json.dumps({'published':candidate['latest']['downloads']['android'],'build':build,'sha256':candidate['latest']['sha256']}))
'''
    command = 'python3 -c ' + shlex.quote(remote) + ' ' + ' '.join(map(shlex.quote, [REMOTE_DIRECTORY, str(build), filename, str(bootstrap).lower()]))
    subprocess.run(SSH + [command], check=True)
    print(json.dumps({'ossDownload': OSS_BASE_URL + urllib.parse.quote(filename, safe=''), 'build': build}, ensure_ascii=False))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--apk', type=pathlib.Path, required=True)
    parser.add_argument('--notes', required=True)
    parser.add_argument('--bootstrap', action='store_true', help='Also serve the transition APK at the old domain for build 89')
    args = parser.parse_args()
    publish(args.apk, args.notes, args.bootstrap)
