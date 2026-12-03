#!/usr/bin/env python3
"""Consolidate known Trace version artifacts; keep source and verification evidence."""
from pathlib import Path
import hashlib,json,os,re,shutil,tarfile,importlib.util,datetime
ROOT=Path(__file__).resolve().parents[1]
spec=importlib.util.spec_from_file_location('trace_versions',ROOT/'Scripts/trace_versions.py')
v=importlib.util.module_from_spec(spec);spec.loader.exec_module(v)
MOVES={
 'ReleaseManagement/catalog.json':'Versions/catalog.json',
 'ReleaseManagement/releases.json':'Versions/releases.json',
 'ReleaseManagement/device-last-check.json':'Versions/device-last-check.json',
 'ReleaseManagement/source-lines-2026-10-13.json':'Versions/source-lines-2026-10-13.json',
 'VersionArtifacts/trace-0002':'Versions/builds/trace-0002',
 'VersionArtifacts/trace-0003':'Versions/builds/trace-0003',
 'RecordingArtifacts/2026-10-09':'Versions/source-lines/recovery/evidence/2026-10-09-reliability',
 'RecordingArtifacts/2026-10-09-journal':'Versions/source-lines/recovery/evidence/2026-10-09-journal',
 'RecordingArtifacts/2026-10-10-complete':'Versions/source-lines/recovery/evidence/2026-10-10-complete',
 'RecordingArtifacts/2026-10-10-durations':'Versions/source-lines/recovery/evidence/2026-10-10-durations',
 'RecordingArtifacts/2026-10-10-install':'Versions/builds/legacy-20261010-recovery/evidence',
 'RecordingArtifacts/2026-10-10-version-audit':'Versions/audits/2026-10-10/evidence',
 'RecordingArtifacts/2026-10-13-version-management':'Versions/audits/2026-10-13/evidence',
 'DELIVERY_VERSION_AUDIT_2026-10-10.md':'Versions/audits/2026-10-10/DELIVERY_VERSION_AUDIT_2026-10-10.md',
 'TRACE_VERSION_MANAGEMENT.md':'Versions/README.md',
 'PERFORMANCE_BENCHMARK_2026-10-09.md':'Versions/source-lines/recovery/docs/PERFORMANCE_BENCHMARK_2026-10-09.md',
 'PERFORMANCE_BENCHMARK_2026-10-09.json':'Versions/source-lines/recovery/docs/PERFORMANCE_BENCHMARK_2026-10-09.json',
 'PERFORMANCE_REVIEW_2026-10-09.md':'Versions/source-lines/recovery/docs/PERFORMANCE_REVIEW_2026-10-09.md',
 'IOS_BACKGROUND_LOCATION_RESEARCH_2026-10-09.md':'Versions/source-lines/recovery/docs/IOS_BACKGROUND_LOCATION_RESEARCH_2026-10-09.md',
 'RECORDING_ACCURACY_BACKGROUND_PLAN_2026-10-09.md':'Versions/source-lines/recovery/docs/RECORDING_ACCURACY_BACKGROUND_PLAN_2026-10-09.md',
 'RECORDING_RELIABILITY_IMPLEMENTATION_2026-10-09.md':'Versions/source-lines/recovery/docs/RECORDING_RELIABILITY_IMPLEMENTATION_2026-10-09.md',
 'RECORDING_JOURNAL_IMPLEMENTATION_2026-10-09.md':'Versions/source-lines/recovery/docs/RECORDING_JOURNAL_IMPLEMENTATION_2026-10-09.md',
 'RECORDING_COMPLETE_IMPLEMENTATION_2026-10-10.md':'Versions/source-lines/recovery/docs/RECORDING_COMPLETE_IMPLEMENTATION_2026-10-10.md',
 'RECORDING_DURATION_IMPLEMENTATION_2026-10-10.md':'Versions/source-lines/recovery/docs/RECORDING_DURATION_IMPLEMENTATION_2026-10-10.md',
 'premium-audit.json':'Versions/audits/2026-10-13/evidence/root-premium-audit.json',
 '.archify/architecture-trace-20261009-103222':'docs/architecture/trace-20261009'
}

def moved(path):
    for old,new in sorted(MOVES.items(),key=lambda x:-len(x[0])):
        old=ROOT/old
        if path==old or path.is_relative_to(old): return ROOT/new/path.relative_to(old)
    return path

def relink(text,old,new):
    def replace(match):
        raw=match.group(1);value=raw.strip('<>')
        if re.match(r'^[A-Za-z][A-Za-z0-9+.-]*:',value) or value.startswith('#'):return match.group(0)
        value,sep,anchor=value.partition('#')
        suffix=''
        if re.search(r':\d+$',value):value,suffix=value.rsplit(':',1);suffix=':'+suffix
        target=(old.parent/value).resolve() if not Path(value).is_absolute() else Path(value)
        if not target.is_relative_to(ROOT):return match.group(0)
        target=moved(target)
        result=os.path.relpath(target,new.parent)+suffix+(sep+anchor if sep else '')
        return ']('+('<'+result+'>' if ' ' in result else result)+')'
    return re.sub(r'\]\((<?[^)\n]+>?)\)',replace,text)

def main():
    ROOT.joinpath('Versions').mkdir(exist_ok=True)
    existing=ROOT/'Versions/reorganization-20261013.json'
    if existing.exists():
        print(json.dumps({'alreadyArchived':True,'index':str(existing)}));return
    documents={p:p.read_text() for p in ROOT.glob('*.md')}
    for key in MOVES:
        p=ROOT/key
        if p.is_dir():
            for q in p.rglob('*.md'):
                if 'source' not in q.relative_to(p).parts and 'derived' not in q.relative_to(p).parts:documents[q]=q.read_text()
    actual=[]
    for old,new in MOVES.items():
        src=ROOT/old;dst=ROOT/new
        if not src.exists():
            if dst.exists():actual.append({'from':old,'to':new,'resumed':True})
            continue
        if dst.exists():raise ValueError('Refusing to overwrite existing archive: '+str(dst))
        dst.parent.mkdir(parents=True,exist_ok=True)
        shutil.move(str(src),str(dst));actual.append({'from':old,'to':new})
    for old,text in documents.items():
        new=moved(old)
        if new.exists():new.write_text(relink(text,old,new))
    registry=v.read(ROOT/'Versions/releases.json')
    def remap(value):
        if isinstance(value,str):
            for old,new in sorted(MOVES.items(),key=lambda x:-len(x[0])):
                if value==old or value.startswith(old+'/'):return new+value[len(old):]
            return value
        if isinstance(value,list):return [remap(x) for x in value]
        if isinstance(value,dict):return {k:remap(x) for k,x in value.items()}
        return value
    v.write(ROOT/'Versions/releases.json',remap(registry))
    removed=[]
    for rel in ['Versions/builds/trace-0003/derived','Scripts/__pycache__','Versions/audits/2026-10-10/evidence/__pycache__']:
        p=ROOT/rel
        if p.exists():
            size=sum(f.stat().st_size for f in p.rglob('*') if f.is_file())
            shutil.rmtree(p);removed.append({'path':rel,'bytes':size,'reason':'Rebuildable compiler or Python cache'})
    for rel in ['ReleaseManagement/.release-lock']:
        (ROOT/rel).unlink(missing_ok=True)
    for rel in ['ReleaseManagement','VersionArtifacts','RecordingArtifacts','.archify']:
        try:(ROOT/rel).rmdir()
        except OSError:pass
    snapshots=[]
    for variant in v.read(ROOT/'Versions/catalog.json')['variants']:
        source=v.variant_source(ROOT,variant)
        files=v.source_files(source,require_info=False);sha=v.source_hash(files)
        dest=ROOT/'Versions/source-lines'/variant['id'];dest.mkdir(parents=True,exist_ok=True)
        archive=dest/'source-20261013.tar.gz'
        with tarfile.open(archive,'w:gz') as tf:
            for name in files:tf.add(source/name,arcname=name,recursive=False)
        if files!=v.source_files(source,require_info=False):raise ValueError('Source changed during archival: '+variant['name'])
        with tarfile.open(archive,'r:gz') as tf:
            for member in tf.getmembers():
                if hashlib.sha256(tf.extractfile(member).read()).hexdigest()!=files[member.name]:raise ValueError('Archive hash mismatch')
        meta={'id':variant['id'],'name':variant['name'],'snapshotDate':'2026-10-13','source':str(source),
              'gitCommit':v.git(source,'rev-parse','HEAD'),'sourceSHA256':sha,'fileCount':len(files),
              'archiveSHA256':v.digest(archive),'deliveryStatus':variant['deliveryStatus'],'capabilityEvidence':v.capabilities(source),
              'buildInputStatus':'standard' if (source/'LifeFootprints-Info.plist').exists() else 'historical layout; not buildable by the current wrapper',
              'qualification':'Source snapshot captured today, not a claim of exact historical release content or fresh functional validation.'}
        v.write(dest/'snapshot.json',meta);v.write(dest/'source-files.json',files)
        (dest/'README.md').write_text('# '+variant['name']+'\n\n'+variant['description']+'\n\n源码快照摄于2026年10月13日，包含未提交文件。原工作目录未改动。`snapshot.json`记录来源、指纹和功能证据，`source-files.json`记录每个文件，`source-20261013.tar.gz`保存实际代码。归档逐文件校验通过；这不代表本次重新测试了该分支。\n')
        snapshots.append(meta)
    for row in v.read(ROOT/'Versions/releases.json')['releases']:
        dest=ROOT/row['artifactDirectory']
        v.write(dest/'record.json',row)
        (dest/'README.md').write_text('# '+row['releaseID']+'\n\n版本：'+row['manifest']['marketingVersion']+'（'+row['buildNumber']+'）\n\n系列：'+row['manifest']['displayName']+'；平台：'+row['manifest']['platform']+'；状态：'+row['manifest']['deliveryStatus']+'。\n\n源码在`source/`，构建标记在`build-manifest.json`，文件指纹在`source-manifest.json`及`package-files.json`，安装包在`LifeFootprints.app/`。已有测试结果和日志保留。编译缓存可重建，不属于版本档案。\n')
    record={'previousInterruptedCleanup':{'paths':['Versions/builds/trace-0003/derived','Scripts/__pycache__'],'estimatedReclaimedBytes':392*1024*1024,'qualification':'Earlier pass removed these rebuildable caches before encountering the historical Info.plist layout; estimate from preceding disk inventory.'},'date':'2026-10-13','moves':actual,'removed':removed,'reclaimedBytes':sum(x['bytes'] for x in removed),'sourceSnapshots':snapshots,
            'preserved':'All existing source worktrees, package contents, source snapshots, test results and personal device data.'}
    v.write(existing,record);v.write(ROOT/'Versions/path-map.json',MOVES)
    print(json.dumps({'archivedSourceLines':len(snapshots),'movedEntries':len(actual),'reclaimedBytes':record['reclaimedBytes']},ensure_ascii=False))

if __name__=='__main__':main()
