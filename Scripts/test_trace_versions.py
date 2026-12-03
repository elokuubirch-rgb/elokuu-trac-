import concurrent.futures
import importlib.util
import json
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest

spec=importlib.util.spec_from_file_location('trace_versions',Path(__file__).with_name('trace_versions.py'))
v=importlib.util.module_from_spec(spec);spec.loader.exec_module(v)

class VersionManagementTests(unittest.TestCase):
    def setUp(self):
        self.tmp=tempfile.TemporaryDirectory();self.addCleanup(self.tmp.cleanup);self.root=Path(self.tmp.name)
    def source(self):
        (self.root/'LifeFootprints').mkdir();(self.root/'LifeFootprints.xcodeproj').mkdir()
        (self.root/'LifeFootprints-Info.plist').write_text('fixture')
        (self.root/'LifeFootprints/main.swift').write_text('let version = 1')
    def app(self,status='requiresIntegration',platform='device'):
        p=self.root/'LifeFootprints.app';p.mkdir(exist_ok=True)
        m={'buildNumber':'2','marketingVersion':'1.0','sourceVariant':'recovery','deliveryStatus':status,'platform':platform}
        v.write(p/v.MANIFEST,m)
        (p/'Info.plist').write_bytes(plistlib.dumps({'CFBundleIdentifier':v.BUNDLE_ID,'CFBundleVersion':'2','CFBundleShortVersionString':'1.0'}))
        (p/'LifeFootprints').write_bytes(b'launch-wrapper');(p/'LifeFootprints.debug.dylib').write_bytes(b'actual-implementation')
        return p
    def testUntrackedSourceChangesIdentityEvenWithoutCommitChange(self):
        self.source();before=v.source_hash(v.source_files(self.root))
        (self.root/'LifeFootprints/untracked.swift').write_text('let addedFeature = true')
        self.assertNotEqual(before,v.source_hash(v.source_files(self.root)))
    def testGeneratedMetadataDoesNotChangeSourceIdentity(self):
        self.source();before=v.source_hash(v.source_files(self.root));v.write(self.root/'LifeFootprints'/v.MANIFEST,{'generated':True})
        self.assertEqual(before,v.source_hash(v.source_files(self.root)))
    def testConcurrentReservationsAreUniqueAndNeverReuseNumbers(self):
        with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
            rows=list(pool.map(lambda _:v.reserve(self.root),range(12)))
        self.assertEqual(sorted(int(r['buildNumber']) for r in rows),list(range(2,14)))
        v.update(self.root,rows[0]['releaseID'],state='failed')
        self.assertEqual(v.reserve(self.root)['buildNumber'],'14')
    def testMismatchAndWrongVariantAreRejected(self):
        app=self.app()
        with self.assertRaisesRegex(ValueError,'Wrong source'):v.verify(app,'map-trip')
        info=plistlib.loads((app/'Info.plist').read_bytes());info['CFBundleVersion']='1';(app/'Info.plist').write_bytes(plistlib.dumps(info))
        with self.assertRaisesRegex(ValueError,'version does not match'):v.verify(app,'recovery')
    def testUnmarkedAndIncompleteBuildsCannotPassInstallGate(self):
        app=self.app()
        with self.assertRaisesRegex(ValueError,'Installation blocked'):v.verify(app,'recovery',True)
        (app/v.MANIFEST).unlink()
        with self.assertRaisesRegex(ValueError,'Unmarked'):v.verify(app,'recovery',True)
    def testSimulatorBuildCannotPassDeviceInstallGate(self):
        app=self.app(status='ready',platform='simulator')
        with self.assertRaisesRegex(ValueError,'Installation blocked'):v.verify(app,'recovery',True)
    def testRequestedUpdateRequiresExplicitPurposeAndExactSeries(self):
        app=self.app(status='requestedScopeValidated')
        m=v.read(app/v.MANIFEST);m['sourceVariant']='recovery-map-time';v.write(app/v.MANIFEST,m)
        with self.assertRaisesRegex(ValueError,'Installation blocked'):
            v.verify(app,'recovery-map-time',True)
        self.assertEqual(v.verify(app,'recovery-map-time',True,'requested-update'),m)
        with self.assertRaisesRegex(ValueError,'Installation blocked'):
            v.verify(app,None,True,'requested-update')
        m['platform']='simulator';v.write(app/v.MANIFEST,m)
        with self.assertRaisesRegex(ValueError,'Installation blocked'):
            v.verify(app,'recovery-map-time',True,'requested-update')
    def testRequestedPurposeCannotApproveOtherIncompleteSeries(self):
        with self.assertRaisesRegex(ValueError,'Installation blocked'):
            v.verify(self.app(),'recovery',True,'requested-update')
    def testHistoricalVariantUsesFrozenSnapshotRatherThanLiveWorktree(self):
        frozen=self.root/'historical';frozen.mkdir()
        self.assertEqual(v.variant_source(self.root,{'sourceSnapshot':'historical'}),frozen)
    def testRequestedInstallStillRequiresExactSourceRegression(self):
        app=self.app(status='requestedScopeValidated')
        m=v.read(app/v.MANIFEST);m.update(sourceVariant='recovery-map-time',releaseID='trace-0006',sourceSHA256='a'*64)
        v.write(app/v.MANIFEST,m)
        row={'releaseID':'trace-0006','state':'built','manifest':m,
             'artifactDirectory':'record','package':'LifeFootprints.app'}
        v.write(self.root/'record/package-files.json',v.app_files(app))
        v.write(self.root/'Versions/releases.json',{'releases':[row]})
        with self.assertRaisesRegex(ValueError,'no successful full regression'):
            v.install(self.root,'trace-0006','fixture-device','recovery-map-time','requested-update')
        row['validation']={'passed':True,'sourceSHA256':'b'*64}
        v.write(self.root/'Versions/releases.json',{'releases':[row]})
        with self.assertRaisesRegex(ValueError,'no successful full regression'):
            v.install(self.root,'trace-0006','fixture-device','recovery-map-time','requested-update')
        row['validation']={'passed':True,'sourceSHA256':'a'*64}
        v.write(self.root/'Versions/releases.json',{'releases':[row]})
        v.write(self.root/'Versions/builds/trace-0003/source-manifest.json',{'LifeFootprints/Models/Point.swift':'original'})
        v.write(self.root/'record/source-manifest.json',{'LifeFootprints/Models/Point.swift':'changed'})
        with self.assertRaisesRegex(ValueError,'models changed'):
            v.install(self.root,'trace-0006','fixture-device','recovery-map-time','requested-update')
    def testActualDebugDylibTamperingChangesPackageFingerprint(self):
        app=self.app();before=v.app_files(app);(app/'LifeFootprints.debug.dylib').write_bytes(b'other-version')
        after=v.app_files(app)
        self.assertEqual(before['LifeFootprints'],after['LifeFootprints'])
        self.assertNotEqual(before['LifeFootprints.debug.dylib'],after['LifeFootprints.debug.dylib'])
    def testRegisteredVerificationRejectsMetadataAndCodeReplacement(self):
        app=self.app();m=v.read(app/v.MANIFEST);m['releaseID']='trace-0002';v.write(app/v.MANIFEST,m)
        v.write(self.root/'Versions/releases.json',{'releases':[{'releaseID':'trace-0002',
            'state':'built','manifest':m,'artifactDirectory':'record'}]})
        v.write(self.root/'record/package-files.json',v.app_files(app))
        self.assertEqual(v.verify_registered(self.root,app,'recovery'),m)
        (app/'LifeFootprints.debug.dylib').write_bytes(b'wrong-code')
        with self.assertRaisesRegex(ValueError,'contents changed'):v.verify_registered(self.root,app,'recovery')
        changed=dict(m,deliveryStatus='ready');v.write(app/v.MANIFEST,changed)
        with self.assertRaisesRegex(ValueError,'metadata changed'):v.verify_registered(self.root,app,'recovery')

    def testKnownBlockingFindingPreventsInstallingPreviouslyValidatedPackage(self):
        app=self.app(status='ready');m=v.read(app/v.MANIFEST);m['releaseID']='trace-0002';v.write(app/v.MANIFEST,m)
        row={'releaseID':'trace-0002','state':'built','manifest':m,'artifactDirectory':'record',
             'knownBlockingFindings':[{'id':'receipt-loss','status':'unfixed'}]}
        v.write(self.root/'Versions/releases.json',{'releases':[row]})
        v.write(self.root/'record/package-files.json',v.app_files(app))
        self.assertEqual(v.verify_registered(self.root,app,'recovery'),m)
        with self.assertRaisesRegex(ValueError,'known blocking'):
            v.verify_registered(self.root,app,'recovery',True)
    def testUnregisteredPackageIsNotAcceptedAsVerified(self):
        with self.assertRaisesRegex(ValueError,'not in'):v.verify_registered(self.root,self.app(),'recovery')
    def testSnapshotKeepsSourceAndUncommittedFilesWithoutMutatingOrigin(self):
        self.source();subprocess.run(['git','init','-b','main',str(self.root)],check=True,capture_output=True)
        subprocess.run(['git','-C',str(self.root),'add','.'],check=True,capture_output=True)
        subprocess.run(['git','-C',str(self.root),'-c','user.name=Fixture','-c','user.email=fixture@example.invalid','commit','-m','fixture'],check=True,capture_output=True)
        (self.root/'LifeFootprints/untracked.swift').write_text('let sample = true')
        before=v.source_files(self.root)
        dest,m=v.prepare(self.root,{'id':'fixture','name':'Fixture','worktree':'main','deliveryStatus':'requiresIntegration'},'Debug','simulator')
        self.assertTrue(m['isDirty']);self.assertEqual(m['sourceSHA256'],v.source_hash(before))
        self.assertEqual(before,v.source_files(self.root));self.assertEqual(before,v.source_files(dest/'source'))
        self.assertFalse((self.root/'LifeFootprints'/v.MANIFEST).exists())
        (self.root/'LifeFootprints/untracked.swift').write_text('let sample = false')
        self.assertEqual((dest/'source/LifeFootprints/untracked.swift').read_text(),'let sample = true')

if __name__=='__main__':unittest.main()
