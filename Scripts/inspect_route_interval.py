#!/usr/bin/env python3
"""Read an exact Trace interval; retain only coordinate-free timing evidence."""
import argparse
from bisect import bisect_right
from collections import Counter
import datetime as dt
import json
from pathlib import Path
import plistlib
import sqlite3
import subprocess
import tempfile

from check_recording_continuity import BUNDLE, REFERENCE_EPOCH, distance, percentile, stamp


def analyze(db, preferences, start, end):
    events = []
    for (payload,) in db.execute('SELECT payload FROM lifecycle_event ORDER BY sequence'):
        e = json.loads(payload)
        events.append({'at': e['timestamp'] + REFERENCE_EPOCH,
                       'kind': e['kind'], 'detail': e.get('detail')})
    # Events are appended by one writer, but ordering by wall time is needed
    # for receipt attribution. A clock jump remains an explicit limitation.
    events.sort(key=lambda e: e['at'])
    phases = []
    for e in events:
        state = {'foreground': 'foreground', 'background': 'background', 'launch': 'launching'}.get(e['kind'])
        if state:
            phases.append((e['at'], state))
    phase_times = [p[0] for p in phases]

    def phase_at(at):
        index = bisect_right(phase_times, at) - 1
        return phases[index][1] if index >= 0 else 'unknown'

    durations = Counter()
    edges = [start] + [at for at, _ in phases if start < at < end] + [end]
    for a, b in zip(edges, edges[1:]):
        durations[phase_at(a)] += b - a
    raw = []
    # Five minutes of context supports boundaries crossing the requested hour.
    for received, payload, decision, saved in db.execute(
            'SELECT received_at,payload,decision,materialized FROM raw_sample '
            'WHERE (received_at>=? AND received_at<?) OR '
            '(json_extract(CAST(payload AS TEXT),\'$.sample.timestamp\')>=? AND '
            'json_extract(CAST(payload AS TEXT),\'$.sample.timestamp\')<?) ORDER BY sequence',
            (start - 300, end + 300, start - 300 - REFERENCE_EPOCH, end + 300 - REFERENCE_EPOCH)):
        e = json.loads(payload)
        raw.append({'received': received, 'measured': e['sample']['timestamp'] + REFERENCE_EPOCH,
                    'sample': e['sample'], 'run': e['runID'], 'decision': decision, 'saved': bool(saved)})
    measured = [r for r in raw if start <= r['measured'] < end]
    standard = sorted([r for r in raw if r['sample']['source'] == 'standard'], key=lambda r: r['measured'])
    core = [r for r in standard if start <= r['measured'] < end]
    gaps = []
    for a, b in zip(standard, standard[1:]):
        seconds = b['measured'] - a['measured']
        if seconds <= 30 or b['measured'] < start or a['measured'] >= end:
            continue
        displacement = distance(a['sample'], b['sample'])
        accuracy = [x['sample']['horizontalAccuracy'] for x in [a, b]]
        transitions = [{'time': stamp(e['at']), 'kind': e['kind'], 'detail': e['detail']}
                       for e in events if a['received'] <= e['at'] <= b['received']
                       and e['kind'] in ['foreground', 'background', 'launch', 'serviceFailure',
                                         'paused', 'resumed', 'continuityRecovery']]
        gaps.append({'from': stamp(a['measured']), 'to': stamp(b['measured']),
                     'seconds': round(seconds, 3), 'displacementMeters': round(displacement, 1),
                     'endpointAccuracyMeters': [round(x, 1) for x in accuracy],
                     'sameProcessRun': a['run'] == b['run'],
                     'lastReceiptPhase': phase_at(a['received']), 'nextReceiptPhase': phase_at(b['received']),
                     'movementEvidence': displacement > max(50, sum(accuracy)), 'events': transitions})
    drafts = []
    for created, payload, saved in db.execute(
            'SELECT created_at,payload,materialized FROM recording_outbox WHERE '
            'json_extract(CAST(payload AS TEXT),\'$.timestamp\')>=? AND '
            'json_extract(CAST(payload AS TEXT),\'$.timestamp\')<?',
            (start - REFERENCE_EPOCH, end - REFERENCE_EPOCH)):
        d = json.loads(payload)
        if d.get('source') == 'gps':
            drafts.append({'draft': d, 'measured': d['timestamp'] + REFERENCE_EPOCH,
                           'created': created, 'saved': bool(saved)})
    drafts.sort(key=lambda x: x['measured'])
    connected_drafts = [r for r in drafts if not (r['draft'].get('sessionID') or '').startswith('event:')]
    display_boundaries = []
    for a, b in zip(connected_drafts, connected_drafts[1:]):
        pa, pb = a['draft'], b['draft']
        seconds = b['measured'] - a['measured']
        accuracy = max(pa.get('horizontalAccuracy') or 0, pb.get('horizontalAccuracy') or 0)
        displacement = distance(pa, pb)
        reasons = []
        if seconds <= 0: reasons.append('nonChronological')
        if seconds > 30: reasons.append('timeGap>30s')
        if accuracy > 65: reasons.append('accuracy>65m')
        if displacement > 5000: reasons.append('distance>5000m')
        if pa.get('segmentID') != pb.get('segmentID'): reasons.append('persistedSegmentBoundary')
        if pa.get('sessionID') != pb.get('sessionID'): reasons.append('persistedSessionBoundary')
        if reasons:
            observations = [row for row in standard if a['measured'] <= row['measured'] <= b['measured']]
            observation_intervals = [y['measured'] - x['measured'] for x, y in zip(observations, observations[1:])]
            display_boundaries.append({'from': stamp(a['measured']), 'to': stamp(b['measured']),
                'seconds': round(seconds, 3), 'displacementMeters': round(displacement, 1),
                'maximumAccuracyMeters': round(accuracy, 1), 'reasons': reasons,
                'standardObservations': len(observations),
                'largestObservedIntervalSeconds': round(max(observation_intervals, default=seconds), 3),
                'observedDecisions': dict(Counter(row['decision'] for row in observations)),
                'filteredWithWalkingSpeed': sum(row['decision'] == 'rejected:realtime:stationaryJitter'
                    and 0.5 <= row['sample'].get('speed', -1) <= 3.5 for row in observations),
                'sameProcessRun': len({row['run'] for row in observations}) == 1,
                'maximumObservedDisplacementMeters': round(max(
                    (distance(pa, row['sample']) for row in observations), default=displacement), 1)})
    by_phase = {}
    for name in ['foreground', 'background', 'launching', 'unknown']:
        rows = [r for r in core if phase_at(r['received']) == name]
        if rows or durations[name]:
            lag = [r['received'] - r['measured'] for r in rows]
            by_phase[name] = {'windowDurationSeconds': round(durations[name], 1),
                'standardMeasurements': len(rows), 'decisions': dict(Counter(r['decision'] for r in rows)),
                'receiptLagSeconds': {'p50': percentile(lag, .5), 'p95': percentile(lag, .95), 'max': percentile(lag, 1)}}
    bins = []
    for a in range(int(start), int(end), 300):
        b = min(a + 300, end)
        rows = [r for r in core if a <= r['measured'] < b]
        bins.append({'from': stamp(a), 'to': stamp(b), 'standardMeasurements': len(rows),
                     'receiptPhases': dict(Counter(phase_at(r['received']) for r in rows))})
    diagnostics = [x for x in preferences.get('recordingRuntimeDiagnosticsV1', []) if start <= x.get('at', 0) < end]
    valid_versions = sorted(set(str(x.get('buildNumber')) for x in diagnostics))
    return {'window': {'start': stamp(start), 'endExclusive': stamp(end), 'contextSeconds': 300},
        'rawMeasurements': len(measured), 'sources': dict(Counter(r['sample']['source'] for r in measured)),
        'decisions': dict(Counter(r['decision'] for r in measured)), 'rawNotMaterialized': sum(not r['saved'] for r in measured),
        'standardProcessRuns': len(set(r['run'] for r in core)), 'byReceiptPhase': by_phase,
        'events': [{'time': stamp(e['at']), 'kind': e['kind'], 'detail': e['detail']} for e in events if start <= e['at'] < end],
        'fiveMinuteBins': bins, 'standardGapsOver30Seconds': gaps,
        'movementGapsOver90Seconds': sum(x['seconds'] > 90 and x['movementEvidence'] for x in gaps),
        'materializedGPSDrafts': len(drafts), 'isolatedEventDrafts': len(drafts) - len(connected_drafts),
        'outboxNotMaterialized': sum(not r['saved'] for r in drafts), 'displayBoundaries': display_boundaries,
        'runtimeDiagnosticsInWindow': diagnostics, 'runtimeBuildNumbersObservedInWindow': valid_versions,
        'limits': ['Foreground/background attribution describes receipt time, not the whole measurement interval.',
                   'Gaps are absence of received measurements, not proof of a stop or of an OS kill.',
                   'Lifecycle ordering is based on wall time; unrecorded state and clock corrections may affect attribution.',
                   'Gap endpoints may use explicitly listed five-minute boundary context.',
                   'Display boundaries predict raw segmentation; validated road bridges may change display geometry.',
                   'Current preferences or installed version cannot establish the version of earlier measurements.']}


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--device', required=True)
    p.add_argument('--since', required=True)
    p.add_argument('--until', required=True)
    p.add_argument('--output', required=True, type=Path)
    args = p.parse_args()
    start = dt.datetime.fromisoformat(args.since).timestamp()
    end = dt.datetime.fromisoformat(args.until).timestamp()
    if end <= start or end - start > 86400:
        raise SystemExit('Choose a positive interval of no more than one day.')
    with tempfile.TemporaryDirectory(prefix='trace-route-interval-') as temporary:
        root = Path(temporary)
        def copy(source, target, optional=False):
            r = subprocess.run(['xcrun', 'devicectl', '--timeout', '20', 'device', 'copy', 'from',
                '--device', args.device, '--domain-type', 'appDataContainer', '--domain-identifier', BUNDLE,
                '--source', source, '--destination', str(target)], capture_output=True, text=True)
            if r.returncode and not optional:
                raise RuntimeError('Trace scoped file unavailable; connect/unlock the device')
        source = 'Library/Application Support/Recording/location-journal-v1.sqlite'
        journal = root / 'journal.sqlite'
        copy(source, journal)
        copy(source + '-wal', Path(str(journal) + '-wal'), optional=True)
        pref = root / 'preferences.plist'
        copy('Library/Preferences/' + BUNDLE + '.plist', pref)
        values = plistlib.loads(pref.read_bytes())
        with sqlite3.connect(journal) as db:
            db.execute('PRAGMA query_only=ON')
            if db.execute('PRAGMA quick_check').fetchone()[0] != 'ok':
                raise RuntimeError('Inconsistent journal snapshot; no results retained.')
            result = analyze(db, values, start, end)
    result['rawTemporaryCopiesDeleted'] = True
    result['capturedAtUTC'] = dt.datetime.now(dt.timezone.utc).isoformat()
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(result, ensure_ascii=False, indent=2) + '\n')
    print(json.dumps({k: result[k] for k in ['window', 'rawMeasurements', 'sources', 'byReceiptPhase',
        'movementGapsOver90Seconds', 'rawNotMaterialized', 'outboxNotMaterialized']}, ensure_ascii=False))


if __name__ == '__main__':
    main()
