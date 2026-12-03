#!/usr/bin/env python3
"""Trace release identities and immutable source snapshots; never reads user databases."""
import argparse
import datetime as dt
import fcntl
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
MANIFEST = 'TraceBuildManifest.json'
BUNDLE_ID = 'com.footprints.LifeFootprints'

def now():
    return dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds")

def read(path):
    return json.loads(Path(path).read_text())

def write(path, value):
    path = Path(path); path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(mode='w', dir=path.parent, delete=False) as f:
        json.dump(value, f, ensure_ascii=False, indent=2); f.write('\n'); name = f.name
    os.replace(name, path)

def digest(path):
    h = hashlib.sha256()
    with Path(path).open('rb') as f:
        for chunk in iter(lambda: f.read(1024*1024), b''): h.update(chunk)
    return h.hexdigest()

def git(root, *args):
    return subprocess.check_output(['git','-C',str(root),*args], text=True).strip()

def source_files(root, require_info=True):
    result = {}
    for folder in ['LifeFootprints', 'LifeFootprints.xcodeproj', 'LifeFootprintsTests', 'LifeFootprintsUITests', 'Tests']:
        for p in sorted((root/folder).rglob('*')):
            if p.is_symlink(): raise ValueError('Source snapshot refuses symbolic links: '+str(p))
            if not p.is_file() or any(x in p.parts for x in ['xcuserdata', '.DS_Store']): continue
            if p.name == MANIFEST: continue
            result[str(p.relative_to(root))] = digest(p)
    for rel in ['LifeFootprints-Info.plist', 'Package.swift']:
        if (root/rel).exists(): result[rel] = digest(root/rel)
    if require_info and 'LifeFootprints-Info.plist' not in result: raise ValueError('Missing app Info.plist')
    return result

def source_hash(files):
    data = json.dumps(files, sort_keys=True, separators=(',',':')).encode()
    return hashlib.sha256(data).hexdigest()

def variant_source(root, variant):
    if variant.get('sourceSnapshot'):
        snapshot = root/variant['sourceSnapshot']
        if not snapshot.is_dir(): raise ValueError('Archived source snapshot is unavailable')
        return snapshot
    entries = git(root, 'worktree', 'list', '--porcelain').split('\n\n')
    for entry in entries:
        lines = entry.splitlines()
        path = next((Path(x[9:]) for x in lines if x.startswith('worktree ')), None)
        if path and ((variant['worktree']=='main' and 'branch refs/heads/main' in lines)
                     or path.parent.name == variant['worktree'] or path.name == variant['worktree']): return path
    raise ValueError('Worktree is unavailable: '+variant['name'])

def capabilities(root):
    paths = {
      'todayOverview':'LifeFootprints/Views/MapTimeFixture.swift',
      'liveTrack':'LifeFootprints/CoreLogic/LiveTrack.swift',
      'liveRoadMatching':'LifeFootprints/Services/LiveRoadMatchingController.swift',
      'photoIndex':'LifeFootprints/Services/PhotoIndexSyncService.swift',
      'photoPreview':'LifeFootprints/Services/PhotoPreviewLoader.swift',
      'dayReview':'LifeFootprints/Views/DayReviewView.swift',
      'fullBackup':'LifeFootprints/Services/TraceBackupService.swift',
      'versionedStore':'LifeFootprints/Services/TraceSchema.swift',
      'durableJournal':'LifeFootprints/Services/LocationJournal.swift',
      'recordingDurations':'LifeFootprints/CoreLogic/RecordingDurationSummary.swift'
    }
    result = {key:(root/path).is_file() for key,path in paths.items()}
    scope = root/'LifeFootprints/CoreLogic/V2ReviewLogic.swift'
    result['todayOverview'] = scope.exists() and 'case today' in scope.read_text()
    return result  # source evidence only; not an acceptance-test result

def reserve(root):
    state = root/'Versions/releases.json'
    lock = root/'Versions/.release-lock'; lock.parent.mkdir(parents=True, exist_ok=True)
    with lock.open('a') as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        data = read(state) if state.exists() else {'formatVersion':1,'releases':[]}
        number = max([1]+[int(r['buildNumber']) for r in data['releases']])+1
        if number > 9999: raise ValueError('Build counter requires a version policy update')
        record = {'releaseID':f'trace-{number:04d}','buildNumber':str(number),'reservedAt':now(),'state':'reserved'}
        data['releases'].append(record); write(state,data)
        return record

def update(root, release, **values):
    state = root/'Versions/releases.json'
    with (state.parent/'.release-lock').open('a') as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        data = read(state)
        entry = next(r for r in data['releases'] if r['releaseID']==release)
        entry.update(values); write(state,data)
        if entry.get('artifactDirectory'):
            dest = root/entry['artifactDirectory']
            write(dest/'record.json',entry)
            (dest/'README.md').write_text(f"# {release}\n\n版本状态、源码、测试和安装记录见 [record.json](record.json)。\n源码标记见 [build-manifest.json](build-manifest.json)，逐文件指纹见 [source-manifest.json](source-manifest.json)。\n本目录是独立构建档案；失败编号也保留，不复用。\n")

def prepare(root, variant, configuration, platform):
    source = variant_source(root, variant)
    files = source_files(source)
    record = reserve(root); dest = root/'Versions/builds'/record['releaseID']; snapshot = dest/'source'
    snapshot.mkdir(parents=True)
    for folder in ['LifeFootprints','LifeFootprints.xcodeproj','LifeFootprintsTests','LifeFootprintsUITests','Tests']:
        if (source/folder).exists():
            shutil.copytree(source/folder,snapshot/folder,ignore=shutil.ignore_patterns('xcuserdata','.DS_Store',MANIFEST))
    for name in ['LifeFootprints-Info.plist','Package.swift']:
        if (source/name).exists(): shutil.copy2(source/name,snapshot/name)
    if files != source_files(source) or files != source_files(snapshot):
        update(root,record['releaseID'],state='failed',reason='Source changed during snapshot')
        raise ValueError('Source changed while copying; no valid snapshot was produced')
    manifest = dict(record, formatVersion=1, marketingVersion='1.0', displayName=variant['name'],
        sourceVariant=variant['id'], sourceSHA256=source_hash(files), gitCommit=git(source,'rev-parse','HEAD'),
        isDirty=bool(git(source,'status','--porcelain','--untracked-files=all')),
        builtAt=now(), configuration=configuration, platform=platform,
        deliveryStatus=variant['deliveryStatus'], capabilityEvidence=capabilities(source))
    manifest.pop('state'); manifest.pop('reservedAt')
    write(snapshot/'LifeFootprints'/MANIFEST,manifest)
    write(dest/'source-manifest.json',files); write(dest/'build-manifest.json',manifest)
    update(root,record['releaseID'],state='prepared',manifest=manifest,artifactDirectory=str(dest.relative_to(root)))
    return dest,manifest

def app_files(app):
    result={}
    for p in sorted(app.rglob('*')):
        if p.is_symlink(): raise ValueError('Package contains a symbolic link')
        if p.is_file(): result[str(p.relative_to(app))]=digest(p)
    return result

def verify(app, expected_variant=None, for_install=False, purpose="complete-delivery"):
    app=Path(app)
    p=app/MANIFEST
    if not p.exists(): raise ValueError('Unmarked historical build; cannot identify it from version number alone')
    m=read(p)
    info=plistlib.loads((app/'Info.plist').read_bytes())
    if info.get('CFBundleIdentifier')!=BUNDLE_ID: raise ValueError('Wrong bundle identifier')
    if info.get('CFBundleVersion')!=m['buildNumber'] or info.get('CFBundleShortVersionString')!=m['marketingVersion']:
        raise ValueError('Bundle version does not match embedded identity')
    if expected_variant and m['sourceVariant']!=expected_variant: raise ValueError('Wrong source variant selected')
    requested = (purpose == 'requested-update' and expected_variant == 'recovery-map-time'
                 and m['sourceVariant'] == 'recovery-map-time'
                 and m['deliveryStatus'] == 'requestedScopeValidated')
    if for_install and (m['platform']!='device' or (m['deliveryStatus']!='ready' and not requested)):
        raise ValueError('Installation blocked: this variant has not completed integration and validation')
    return m

def verify_registered(root, app, expected_variant=None, for_install=False, purpose="complete-delivery"):
    m=verify(app,expected_variant,for_install,purpose)
    state=root/'Versions/releases.json'
    rows=read(state)['releases'] if state.exists() else []
    row=next((r for r in rows if r['releaseID']==m.get('releaseID') and r['state']=='built'),None)
    if not row: raise ValueError('Package is not in the successful build registry')
    if for_install and row.get('knownBlockingFindings'):
        raise ValueError('Installation blocked: package has a known blocking finding; build a corrected release')
    if m != row['manifest']: raise ValueError('Embedded metadata changed after registration')
    if app_files(Path(app)) != read(root/row['artifactDirectory']/'package-files.json'):
        raise ValueError('Package contents changed after registration')
    return m

def inspect_device(root, device):
    with tempfile.TemporaryDirectory(prefix='trace-version-device-') as tmp:
        output=Path(tmp)/'apps.json'
        result=subprocess.run(['xcrun','devicectl','device','info','apps','--device',device,
            '--search',BUNDLE_ID,'--timeout','20','--json-output',str(output)],capture_output=True,text=True)
        if result.returncode: raise ValueError('Device query failed; connect and unlock the iPhone')
        data=read(output)
    app=next((a for a in data.get('result',{}).get('apps',[]) if a.get('bundleIdentifier')==BUNDLE_ID),None)
    if app is None: raise ValueError('Trace is not installed on the queried device')
    value={'checkedAt':now(),'bundleIdentifier':BUNDLE_ID,'version':app.get('version'),
           'buildNumber':app.get('bundleVersion'),'installationURL':app.get('url'),
           'binaryIdentityVerified':False,'identityState':'unmarked-or-unverified'}
    legacy=root/'Versions/audits/2026-10-10/evidence/device-recheck.json'
    if legacy.exists():
        old=read(legacy).get('appResult',{}).get('apps',[])
        if any(a.get('url')==app.get('url') for a in old):
            value.update(matchesPreviousInstallationReceipt=True,previouslyInstalledVariant='recovery',
                qualification='Installation directory matches the previous receipt. No device binary hash was read.')
    state=root/'Versions/releases.json'
    if state.exists():
        value['registeredBuildCandidates']=[r['releaseID'] for r in read(state)['releases']
            if r.get('manifest',{}).get('marketingVersion')==app.get('version')
            and r.get('buildNumber')==app.get('bundleVersion') and r.get('manifest',{}).get('platform')=='device']
        for row in read(state)['releases']:
            if row['releaseID'] not in value['registeredBuildCandidates'] or not row.get('installReceipt'): continue
            receipt = root/row['installReceipt']
            if not receipt.exists(): continue
            installed = read(receipt)
            if installed.get('info',{}).get('outcome') != 'success': continue
            if any(a.get('bundleID') == BUNDLE_ID and a.get('installationURL') == app.get('url')
                   for a in installed.get('result',{}).get('installedApplications',[])):
                value.update(identityState='registered-installation-receipt-match',
                    releaseID=row['releaseID'],sourceVariant=row['manifest']['sourceVariant'],
                    qualification='Version, build and installation URL match the managed install receipt. No device binary hash was read.')
                break
    write(root/'Versions/device-last-check.json',value)
    return value

def build(root, dest, manifest):
    snapshot=dest/'source'; configuration=manifest['configuration']; platform=manifest['platform']
    args=['xcodebuild','-project',str(snapshot/'LifeFootprints.xcodeproj'),'-scheme','LifeFootprints',
          '-configuration',configuration,'-destination','generic/platform='+('iOS' if platform=='device' else 'iOS Simulator'),
          '-derivedDataPath',str(dest/'derived'), 'CURRENT_PROJECT_VERSION='+manifest['buildNumber'],
          'MARKETING_VERSION='+manifest['marketingVersion']]
    args += ['-allowProvisioningUpdates'] if platform=='device' else ['CODE_SIGNING_ALLOWED=NO']
    with (dest/'build.log').open('w') as f: code=subprocess.call(args+['build'],stdout=f,stderr=subprocess.STDOUT)
    if code:
        update(root,manifest['releaseID'],state='failed',exitCode=code); raise ValueError('Build failed; see artifact build.log')
    if source_hash(source_files(snapshot))!=manifest['sourceSHA256']:
        update(root,manifest['releaseID'],state='failed',reason='Snapshot changed during build');raise ValueError('Snapshot changed during build')
    product=dest/'derived/Build/Products'/f"{configuration}-{'iphoneos' if platform=='device' else 'iphonesimulator'}"/'LifeFootprints.app'
    app=dest/'LifeFootprints.app';shutil.copytree(product,app)
    verify(app,manifest['sourceVariant'])
    write(dest/'package-files.json',app_files(app))
    update(root,manifest['releaseID'],state='built',package=str(app.relative_to(root)),completedAt=now())
    return app

def test_release(root, release, destination):
    rows=read(root/'Versions/releases.json')['releases']
    row=next((r for r in rows if r['releaseID']==release and r['state']=='built'),None)
    if row is None: raise ValueError('No successful registered build')
    m=row['manifest'];dest=root/row['artifactDirectory'];snapshot=dest/'source'
    verify_registered(root,root/row['package'],m['sourceVariant'])
    if m['platform']!='simulator' or m['configuration']!='Debug':
        raise ValueError('Use a Debug simulator snapshot for isolated full regression')
    if source_hash(source_files(snapshot))!=m['sourceSHA256']:raise ValueError('Test snapshot changed')
    run=1
    while (dest/f'tests-{run}.xcresult').exists():run+=1
    result=dest/f'tests-{run}.xcresult';log=dest/f'tests-{run}.log'
    args=['xcodebuild','test','-project',str(snapshot/'LifeFootprints.xcodeproj'),'-scheme','LifeFootprints',
        '-configuration','Debug','-destination',destination,'-derivedDataPath',str(dest/'derived'),
        '-parallel-testing-enabled','NO','-collect-test-diagnostics','never',
        '-test-timeouts-enabled','YES','-default-test-execution-time-allowance','120',
        '-resultBundlePath',str(result),'CURRENT_PROJECT_VERSION='+m['buildNumber'],
        'MARKETING_VERSION='+m['marketingVersion'],'CODE_SIGNING_ALLOWED=NO']
    with log.open('w') as f:code=subprocess.call(args,stdout=f,stderr=subprocess.STDOUT)
    summary_path=dest/f'tests-{run}-summary.json'
    with summary_path.open('w') as f:
        summary_result=subprocess.run(['xcrun','xcresulttool','get','test-results','summary',
            '--path',str(result),'--format','json'],stdout=f,stderr=subprocess.PIPE)
    summary=read(summary_path) if summary_result.returncode==0 else {}
    passed=(code==0 and summary.get('result')=='Passed' and summary.get('failedTests')==0
        and summary.get('passedTests',0)>0 and source_hash(source_files(snapshot))==m['sourceSHA256'])
    validation={'passed':passed,'sourceSHA256':m['sourceSHA256'],'completedAt':now(),
        'summary':str(summary_path.relative_to(root)),'resultBundle':str(result.relative_to(root)),
        'passedTests':summary.get('passedTests'),'failedTests':summary.get('failedTests'),'skippedTests':summary.get('skippedTests')}
    update(root,release,validation=validation)
    if not passed:raise ValueError('Full regression failed; see registered test summary')
    return validation

def install(root, release, device, expected_variant, purpose="complete-delivery"):
    entries=read(root/'Versions/releases.json')['releases']
    row=next((r for r in entries if r['releaseID']==release and r['state']=='built'),None)
    if row is None: raise ValueError('No successful registered build with this identity')
    app=root/row['package'];m=verify_registered(root,app,expected_variant,for_install=True,purpose=purpose)
    if not any(r.get('validation',{}).get('passed') and
               r['validation'].get('sourceSHA256')==m['sourceSHA256'] for r in entries):
        raise ValueError('Installation blocked: this exact source snapshot has no successful full regression')
    dest=root/row['artifactDirectory']
    if purpose == 'requested-update':
        baseline = read(root/'Versions/builds/trace-0003/source-manifest.json')
        current = read(dest/'source-manifest.json')
        model_files = {k:v for k,v in baseline.items() if k.startswith('LifeFootprints/Models/')}
        if not model_files or model_files != {k:v for k,v in current.items() if k.startswith('LifeFootprints/Models/')}:
            raise ValueError('Requested update blocked: recovery data models changed; migration review required')
    if app_files(app)!=read(dest/'package-files.json'): raise ValueError('Package changed after registration')
    subprocess.run(['codesign','--verify','--deep','--strict',str(app)],check=True)
    result=dest/'install-result.json'
    subprocess.run(['xcrun','devicectl','device','install','app','--device',device,str(app),'--json-output',str(result)],check=True)
    data=read(result)
    apps=data.get('result',{}).get('installedApplications',[])
    if data.get('info',{}).get('outcome')!='success' or not any(a.get('bundleID')==BUNDLE_ID and a.get('installationURL') for a in apps):
        raise ValueError('No verifiable install receipt; installation is not marked complete')
    update(root,release,installedAt=now(),installPurpose=purpose,installReceipt=str(result.relative_to(root)))
    return {'releaseID':release,'installed':True,'launched':False}

def main():
    p=argparse.ArgumentParser(description=__doc__);sub=p.add_subparsers(dest='command',required=True)
    sub.add_parser('catalog');sub.add_parser('history')
    x=sub.add_parser('device');x.add_argument('--device',required=True)
    x=sub.add_parser('test');x.add_argument('--release',required=True);x.add_argument('--destination',required=True)
    for command in ['prepare','build']:
        x=sub.add_parser(command);x.add_argument('--variant',required=True);x.add_argument('--configuration',choices=['Debug','Release'],default='Release');x.add_argument('--platform',choices=['simulator','device'],default='simulator')
    x=sub.add_parser('verify');x.add_argument('--app',type=Path,required=True);x.add_argument('--expected-variant',required=True);x.add_argument('--for-install',action='store_true')
    x=sub.add_parser('install');x.add_argument('--release',required=True);x.add_argument('--device',required=True);x.add_argument('--expected-variant',required=True);x.add_argument('--purpose',choices=['complete-delivery','requested-update'],default='complete-delivery')
    args=p.parse_args()
    if args.command=='catalog':
        rows=[]
        for v in read(ROOT/'Versions/catalog.json')['variants']:
            row=dict(v)
            try:
                source=variant_source(ROOT,v);row.update(source=str(source),sourceSHA256=source_hash(source_files(source)),capabilityEvidence=capabilities(source))
            except (ValueError,subprocess.CalledProcessError) as e:row['unavailable']=str(e)
            rows.append(row)
        value=rows
    elif args.command=='history':value=read(ROOT/'Versions/releases.json') if (ROOT/'Versions/releases.json').exists() else {'releases':[]}
    elif args.command=='test':value=test_release(ROOT,args.release,args.destination)
    elif args.command=='device':value=inspect_device(ROOT,args.device)
    elif args.command=='verify':value=verify_registered(ROOT,args.app,args.expected_variant,args.for_install)
    elif args.command=='install':value=install(ROOT,args.release,args.device,args.expected_variant,args.purpose)
    else:
        variant=next((v for v in read(ROOT/'Versions/catalog.json')['variants'] if v['id']==args.variant),None)
        if variant is None:raise ValueError('Unknown source variant')
        dest,m=prepare(ROOT,variant,args.configuration,args.platform)
        value={'releaseID':m['releaseID'],'manifest':m,'sourceSnapshot':str(dest/'source')}
        if args.command=='build':value['app']=str(build(ROOT,dest,m))
    print(json.dumps(value,ensure_ascii=False,indent=2))

if __name__=='__main__':
    try:main()
    except (ValueError,KeyError,OSError,subprocess.CalledProcessError,StopIteration) as e:
        print('Version management failed: '+str(e),file=sys.stderr);sys.exit(1)
