#!/usr/bin/env python3
"""Scoped Trace journal inspection. Retains no coordinates or full preferences.

An observed gap is evidence of missing samples, not evidence of a physical stop
or of an OS kill. Current device data needs a separate real movement trial.
"""
import argparse
from collections import Counter
import datetime as dt
import json
import math
from pathlib import Path
import plistlib
import sqlite3
import subprocess
import tempfile

REFERENCE_EPOCH = 978307200
LOCAL = dt.timezone(dt.timedelta(hours=8))
BUNDLE = 'com.footprints.LifeFootprints'


def stamp(unix):
    return dt.datetime.fromtimestamp(unix, LOCAL).isoformat(timespec='seconds')


def distance(a, b):
    lat1, lat2 = math.radians(a['latitude']), math.radians(b['latitude'])
    dlat = lat2 - lat1
    dlon = math.radians(b['longitude'] - a['longitude'])
    h = math.sin(dlat / 2) ** 2 + math.cos(lat1) * math.cos(lat2) * math.sin(dlon / 2) ** 2
    return 6371000 * 2 * math.asin(min(1, math.sqrt(h)))


def percentile(values, q):
    return round(sorted(values)[min(len(values) - 1, int((len(values) - 1) * q))], 3) if values else None


def summarize(db, start, end):
    events = []
    for row in db.execute('SELECT payload FROM lifecycle_event ORDER BY sequence'):
        e = json.loads(row[0])
        at = e['timestamp'] + REFERENCE_EPOCH
        if start <= at <= end:
            events.append({'time': stamp(at), 'kind': e['kind'], 'detail': e.get('detail')})
    raw = []
    for received, payload, decision, saved in db.execute(
            'SELECT received_at,payload,decision,materialized FROM raw_sample WHERE received_at BETWEEN ? AND ? ORDER BY sequence', (start, end)):
        e = json.loads(payload)
        raw.append({'envelope': e, 'sample': e['sample'], 'received': received,
                    'measured': e['sample']['timestamp'] + REFERENCE_EPOCH,
                    'decision': decision, 'materialized': saved})
    standard = sorted((r for r in raw if r['sample']['source'] == 'standard' and start <= r['measured'] <= end), key=lambda r: r['measured'])
    gaps = []
    for a, b in zip(standard, standard[1:]):
        elapsed = b['measured'] - a['measured']
        if elapsed <= 30:
            continue
        displaced = distance(a['sample'], b['sample'])
        accuracies = [r['sample']['horizontalAccuracy'] for r in (a, b)]
        gaps.append({'from': stamp(a['measured']), 'to': stamp(b['measured']),
                     'seconds': round(elapsed, 3), 'displacementMeters': round(displaced, 1),
                     'endpointAccuracyMeters': [round(x, 1) for x in accuracies],
                     'sameProcessRun': a['envelope']['runID'] == b['envelope']['runID'],
                     'movementEvidence': displaced > max(50, sum(accuracies))})
    drafts = []
    receipts = {r['sample']['timestamp']: r['received'] for r in raw if r['sample']['source'] == 'standard'}
    latencies = []
    for created, payload, saved in db.execute('SELECT created_at,payload,materialized FROM recording_outbox WHERE created_at BETWEEN ? AND ?', (start, end)):
        draft = json.loads(payload)
        drafts.append(saved)
        if draft.get('timestamp') in receipts:
            latencies.append(created - receipts[draft['timestamp']])
    receipt_lag = [r['received'] - r['measured'] for r in standard]
    return {'scopeStart': stamp(start), 'scopeEnd': stamp(end),
            'rawCount': len(raw), 'sources': dict(Counter(r['sample']['source'] for r in raw)),
            'decisions': dict(Counter(r['decision'] for r in raw)),
            'rawNotMaterialized': sum(not r['materialized'] for r in raw),
            'standardProcessRuns': len({r['envelope']['runID'] for r in standard}),
            'standardReceiptLagSeconds': {'p50': percentile(receipt_lag, .5), 'p95': percentile(receipt_lag, .95), 'max': percentile(receipt_lag, 1)},
            'receiptToOutboxSeconds': {'matchedTimestamps': len(latencies), 'p50': percentile(latencies, .5), 'p95': percentile(latencies, .95), 'max': percentile(latencies, 1)},
            'outboxCount': len(drafts), 'outboxNotMaterialized': sum(not s for s in drafts),
            'events': events, 'standardGapsOver30Seconds': gaps,
            'movementGapsOver90Seconds': sum(g['seconds'] > 90 and g['movementEvidence'] for g in gaps),
            'limits': ['Endpoint displacement cannot establish the path or time of movement inside a gap.',
                       'New process run does not establish termination reason.',
                       'Outbox latency is not a map rendering timestamp.']}


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--device', required=True)
    p.add_argument('--since', required=True, help='ISO date/time with timezone')
    p.add_argument('--since-release', required=True, help='ISO actual launch time with timezone')
    p.add_argument('--output', required=True, type=Path)
    args = p.parse_args()
    start = dt.datetime.fromisoformat(args.since).timestamp()
    release_start = dt.datetime.fromisoformat(args.since_release).timestamp()
    end = dt.datetime.now(dt.timezone.utc).timestamp()

    def copy(source, destination, optional=False):
        r = subprocess.run(['xcrun', 'devicectl', '--timeout', '20', 'device', 'copy', 'from', '--device', args.device,
                            '--domain-type', 'appDataContainer', '--domain-identifier', BUNDLE,
                            '--source', source, '--destination', str(destination)], capture_output=True, text=True)
        if r.returncode and not optional:
            raise RuntimeError('Trace scoped file unavailable; connect/unlock the device')

    with tempfile.TemporaryDirectory(prefix='trace-background-check-') as tmp:
        root = Path(tmp)
        source = 'Library/Application Support/Recording/location-journal-v1.sqlite'
        journal = root / 'location-journal-v1.sqlite'
        copy(source, journal)
        copy(source + '-wal', Path(str(journal) + '-wal'), optional=True)
        # SQLite creates its own shared-memory index; do not copy a live -shm.
        preferences = root / 'preferences.plist'
        copy('Library/Preferences/' + BUNDLE + '.plist', preferences)
        values = plistlib.loads(preferences.read_bytes())
        settings = {k: values.get(k, False) for k in ['bgFootprints', 'recordingModernSessions', 'recordingExperimentalLowPower']}
        settings['runtimeDiagnostics'] = values.get('recordingRuntimeDiagnosticsV1', [])
        for k in ['recordingLastReceipt', 'recordingLastSave']:
            value = values.get(k)
            settings[k] = value.replace(tzinfo=dt.timezone.utc).astimezone(LOCAL).isoformat() if isinstance(value, dt.datetime) else None
        with sqlite3.connect(journal) as db:
            db.execute('PRAGMA query_only=ON')
            if db.execute('PRAGMA quick_check').fetchone()[0] != 'ok':
                raise RuntimeError('Scoped journal snapshot is inconsistent; retry without using its results')
            summary = {'capturedAt': stamp(end), 'settings': settings,
                       'today': summarize(db, start, end),
                       'installedRelease': summarize(db, release_start, end)}
    summary['rawTemporaryCopiesDeleted'] = True
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(summary, ensure_ascii=False, indent=2) + '\n')
    print(json.dumps({k: {'rawCount': summary[k]['rawCount'], 'movementGapsOver90Seconds': summary[k]['movementGapsOver90Seconds'], 'standardProcessRuns': summary[k]['standardProcessRuns']} for k in ['today', 'installedRelease']}, ensure_ascii=False))
    return 2 if summary['today']['movementGapsOver90Seconds'] else 0


if __name__ == '__main__':
    raise SystemExit(main())
