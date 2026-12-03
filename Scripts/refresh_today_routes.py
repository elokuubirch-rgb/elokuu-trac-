#!/usr/bin/env python3
"""Inspect today's journal with shipping Swift rules; optionally refresh derived display.

Only two regenerable display caches are invalidated. No raw database, settings,
coordinate calibration or app binary is written. Complete copies are temporary.
"""
import argparse
import datetime as dt
import json
from pathlib import Path
import plistlib
import sqlite3
import subprocess
import tempfile

BUNDLE = 'com.footprints.LifeFootprints'
EPOCH = 978307200
TZ = dt.timezone(dt.timedelta(hours=8))
CACHES = {
    'road.plist': ('Library/Caches/road-matched-geometry-v2.plist', 'schemaVersion'),
    'preview.plist': ('Library/Application Support/map-display-preview-v1.plist', 'geometryPolicy'),
}


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--device', required=True)
    p.add_argument('--date', required=True)
    p.add_argument('--runner', required=True, type=Path)
    p.add_argument('--output', required=True, type=Path)
    p.add_argument('--apply', action='store_true')
    args = p.parse_args()
    day = dt.date.fromisoformat(args.date)
    start = dt.datetime.combine(day, dt.time(), TZ).timestamp()
    end = start + 86400
    if args.apply and day != dt.datetime.now(TZ).date():
        raise SystemExit('Apply is restricted to the current local day.')
    args.output.mkdir(parents=True, exist_ok=True)
    audit = {'date': args.date, 'startedAt': dt.datetime.now(TZ).isoformat(),
             'applyRequested': args.apply, 'rawDataModified': False,
             'calibrationModified': False, 'binaryChanged': False, 'cacheWrites': [],
             'controlledProcessRestart': False, 'applied': False}

    def command(parts, optional=False):
        r = subprocess.run(['xcrun', 'devicectl', '--timeout', '25', *parts], capture_output=True, text=True)
        if r.returncode and not optional:
            # Device command output may contain container paths. Keep it out of artifacts.
            raise RuntimeError('Device operation failed: ' + ' '.join(parts[:3]))
        return r

    def copy_from(source, dest, optional=False):
        return command(['device', 'copy', 'from', '--device', args.device,
                        '--domain-type', 'appDataContainer', '--domain-identifier', BUNDLE,
                        '--source', source, '--destination', str(dest)], optional)

    def copy_to(source, dest):
        command(['device', 'copy', 'to', '--device', args.device,
                 '--domain-type', 'appDataContainer', '--domain-identifier', BUNDLE,
                 '--source', str(source), '--destination', dest])

    def launch(receipt):
        command(['device', 'process', 'launch', '--device', args.device,
                 '--json-output', str(receipt), BUNDLE])
        return json.loads(receipt.read_text())['result']['process']['processIdentifier']

    try:
        with tempfile.TemporaryDirectory(prefix='trace-today-refresh-') as temporary:
            root = Path(temporary)
            source = 'Library/Application Support/Recording/location-journal-v1.sqlite'
            journal = root / 'journal.sqlite'
            copy_from(source, journal)
            copy_from(source + '-wal', Path(str(journal) + '-wal'), optional=True)
            with sqlite3.connect(journal) as db:
                db.execute('PRAGMA query_only=ON')
                if db.execute('PRAGMA quick_check').fetchone()[0] != 'ok':
                    raise RuntimeError('Inconsistent journal snapshot; no changes applied.')
                drafts, pending = [], 0
                for payload, saved in db.execute('SELECT payload,materialized FROM recording_outbox'):
                    item = json.loads(payload)
                    if start <= item['timestamp'] + EPOCH < end and item['source'] == 'gps':
                        if saved:
                            drafts.append(item)
                        else:
                            pending += 1
            (root / 'drafts.json').write_text(json.dumps(drafts))
            audit['pendingDrafts'] = pending
            if pending:
                raise RuntimeError('Pending writes must settle before refreshing display.')
            originals = {}
            for name, (source, _) in CACHES.items():
                if copy_from(source, root / name, optional=True).returncode == 0:
                    originals[name] = (root / name).read_bytes()
            if 'preview.plist' in originals:
                preview = plistlib.loads(originals['preview.plist'])
                generated = preview.get('generatedAt')
                audit['preview'] = {k: preview.get(k) for k in
                    ['schema', 'geometryPolicy', 'trajectoryRevision', 'safetyRevision']}
                audit['preview']['generatedAtUTC'] = generated.isoformat() if isinstance(generated, dt.datetime) else None
                audit['preview']['points'] = len(preview.get('points', []))
            def inspect(filename):
                r = subprocess.run([str(args.runner.resolve()), str(root)], capture_output=True, text=True)
                if r.returncode:
                    raise RuntimeError('Swift replay failed; no raw output retained.')
                value = json.loads(r.stdout)
                (args.output / filename).write_text(json.dumps(value, ensure_ascii=False, indent=2) + '\n')
                return value
            before = inspect('plan-before.json')
            print(json.dumps({'points': before['materializedGPSPoints'],
                'activities': len(before['activities']), 'bridgeCandidates': len(before['roadBridgeCandidates']),
                'roadCache': before.get('roadCache'), 'apply': args.apply}), flush=True)
            if args.apply:
                if not drafts:
                    raise RuntimeError('No materialized GPS records today; nothing to refresh.')
                if set(originals) != set(CACHES):
                    raise RuntimeError('Expected display caches unavailable; no changes applied.')
                # Prepare valid plists with an unsupported version before touching the app.
                for name, (_, key) in CACHES.items():
                    value = plistlib.loads(originals[name])
                    value[key] = -1
                    (root / ('invalidate-' + name)).write_bytes(plistlib.dumps(value, fmt=plistlib.FMT_BINARY))
                # Bring the app forward first and obtain its exact PID. SIGTERM is
                # controlled maintenance, not evidence of OS termination.
                pid = launch(args.output / 'foreground-receipt.json')
                command(['device', 'process', 'terminate', '--device', args.device, '--pid', str(pid)])
                audit['controlledProcessRestart'] = True
                audit['terminatedTracePID'] = pid
                try:
                    for name, (source, _) in CACHES.items():
                        copy_to(root / ('invalidate-' + name), source)
                        audit['cacheWrites'].append(source)
                    audit['launchedTracePID'] = launch(args.output / 'refresh-launch-receipt.json')
                    audit['applied'] = True
                except Exception:
                    # Roll back disposable caches if applying or launching fails.
                    for name, (source, _) in CACHES.items():
                        (root / name).write_bytes(originals[name])
                        copy_to(root / name, source)
                    audit['cacheRollbackCompleted'] = True
                    raise
            audit['finishedAt'] = dt.datetime.now(TZ).isoformat()
    finally:
        audit['rawTemporaryCopiesDeleted'] = True
        (args.output / 'operation.json').write_text(json.dumps(audit, ensure_ascii=False, indent=2) + '\n')


if __name__ == '__main__':
    main()
