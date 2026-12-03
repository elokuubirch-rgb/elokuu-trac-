#!/usr/bin/env python3
"""Read bounded Trace timing/state diagnostics; never fetch location history."""
import argparse
from collections import Counter, defaultdict
import datetime as dt
import json
import math
from pathlib import Path
import subprocess
import tempfile

BUNDLE = 'com.footprints.LifeFootprints'


def percentile(values, fraction):
    values = sorted(values)
    return values[min(len(values) - 1, max(0, math.ceil(len(values) * fraction) - 1))] if values else None


def summarize(rows, start, end):
    rows = sorted((r for r in rows if r.get('schema') == 2 and start <= r.get('at', 0) < end),
                  key=lambda r: (r['at'], r.get('uptime', 0)))
    batches = defaultdict(list)
    stages = Counter()
    delays = defaultdict(list)
    receipt_gaps, execution_gaps, main_delays, sessions = [], [], [], []
    runtime, lifecycle, maps, map_loads = [], [], [], []
    dropped = defaultdict(int)
    for row in rows:
        stage = row.get('stage', 'unknown')
        stages[stage] += 1
        values, flags, labels = row.get('values', {}), row.get('flags', {}), row.get('labels', {})
        if row.get('batchID'):
            batches[(row.get('runID'), row['batchID'])].append(row)
        for key in ('queueDelaySeconds', 'callbackDurationSeconds', 'callbackToRawSeconds',
                    'callbackToModelSeconds', 'mapUpdateToApplySeconds', 'mainQueueDelaySeconds'):
            if isinstance(values.get(key), (float, int)):
                delays[key].append(values[key])
        dropped[row.get('runID', 'unknown')] = max(dropped[row.get('runID', 'unknown')],
                                                  values.get('droppedDiagnosticEvents', 0))
        evidence = {'at': row['at'], 'runID': row.get('runID'), 'buildNumber': row.get('buildNumber')}
        if stage == 'callbackEntered' and labels.get('source') == 'standard' and values.get('receiptGapSeconds', 0) > 30:
            receipt_gaps.append(dict(evidence, seconds=values['receiptGapSeconds'],
                                     measurementAgeSeconds=values.get('newestMeasurementAgeSeconds')))
        if stage == 'workerPulse' and values.get('workerGapSeconds', 0) > 60:
            execution_gaps.append(dict(evidence, seconds=values['workerGapSeconds']))
        if stage == 'mainPulse' and values.get('mainQueueDelaySeconds', 0) > 1:
            main_delays.append(dict(evidence, seconds=values['mainQueueDelaySeconds']))
        if stage == 'sessionDiagnostic':
            sessions.append(dict(evidence, scope=labels.get('scope'), flags=flags))
        if stage == 'runtime':
            runtime.append(dict(evidence, uptime=row.get('uptime'), flags=flags, values=values,
                                reason=labels.get('reason'), motion=labels.get('motion')))
        if stage in ('launch', 'applicationActive', 'applicationBackground'):
            lifecycle.append(dict(evidence, stage=stage, flags=flags))
        if stage in ('mapRequested', 'mapApplied'):
            maps.append(dict(evidence, stage=stage, batchID=row.get('batchID'), values=values,
                             presentationSystem=labels.get('presentationSystem')))
        if stage in ('mapBootstrapStarted', 'mapBootstrapPublished', 'mapBootstrapFailed',
                     'mapHistoryStarted', 'mapHistoryPublished', 'mapDayPresented'):
            map_loads.append(dict(evidence, stage=stage, values=values, flags=flags))
    # Samples can be rejected, coalesced, delayed, or outside this time window.
    # Missing acknowledgement is deliberately not classified as lost data.
    callback_batches = [events for events in batches.values()
                        if any(r.get('stage') == 'callbackEntered' for r in events)]
    chains = Counter()
    for events in callback_batches:
        chain = {r.get('stage') for r in events}
        for stage in ('recordingQueueEntered', 'rawCommitted', 'modelAcknowledged'):
            if stage in chain: chains[stage] += 1
    return {
        'window': {'start': start, 'endExclusive': end},
        'events': len(rows), 'coverage': {'first': rows[0]['at'] if rows else None,
                                         'last': rows[-1]['at'] if rows else None},
        'buildNumbers': sorted({r.get('buildNumber', 'unknown') for r in rows}),
        'processRuns': len({r.get('runID') for r in rows}),
        'stages': dict(stages), 'sampledCallbackBatches': len(callback_batches),
        'sampledBatchStages': dict(chains),
        'timingsSeconds': {key: {'samples': len(v), 'p50': percentile(v, .5),
                                 'p95': percentile(v, .95), 'max': max(v)} for key, v in delays.items()},
        'standardReceiptGapsOver30Seconds': receipt_gaps,
        'workerExecutionGapsOver60Seconds': execution_gaps,
        'mainQueueDelaysOver1Second': main_delays,
        'sessionDiagnostics': sessions,
        'runtimeStates': runtime, 'lifecycleEvents': lifecycle, 'mapObservations': maps,
        'mapLoadObservations': map_loads,
        'reportedDroppedDiagnosticEventsByRun': dict(dropped),
        'limits': [
            'Execution gaps alone do not prove OS suspension, termination, or location hardware failure.',
            'Main-queue delay proves late execution of that probe, not the cause of every missing fix.',
            'Batch traces are sampled and bounded; missing stages do not prove sample loss.',
            'Map application means overlay update completion, not screen pixels or visibility of every point.',
            'Files are a best-effort live snapshot; rotation and incomplete lines may limit coverage.'
        ]
    }


def read_rows(directory):
    rows, malformed = [], 0
    for path in sorted(directory.glob('runtime-[0-3].jsonl')):
        if path.stat().st_size > 2 * 1024 * 1024 + 8192:
            raise ValueError('Unexpected diagnostic file size')
        for line in path.read_bytes().splitlines():
            try:
                row = json.loads(line)
                if not isinstance(row, dict): raise ValueError('Not an event')
                rows.append(row)
            except (ValueError, UnicodeError): malformed += 1
    return rows, malformed


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument('--directory', type=Path)
    source.add_argument('--device')
    parser.add_argument('--since', required=True)
    parser.add_argument('--until', required=True)
    parser.add_argument('--output', required=True, type=Path)
    args = parser.parse_args()
    dates = [dt.datetime.fromisoformat(value) for value in (args.since, args.until)]
    if any(value.utcoffset() is None for value in dates):
        parser.error('Use timezone-aware timestamps.')
    start, end = (value.timestamp() for value in dates)
    if not 0 < end - start <= 86400: parser.error('Choose a positive interval of at most one day.')
    with tempfile.TemporaryDirectory(prefix='trace-timing-diagnostics-') as temporary:
        directory = args.directory or Path(temporary)
        if args.device:
            found = 0
            for index in range(4):
                name = f'runtime-{index}.jsonl'
                result = subprocess.run(['xcrun', 'devicectl', '--timeout', '15', 'device', 'copy', 'from',
                    '--device', args.device, '--domain-type', 'appDataContainer', '--domain-identifier', BUNDLE,
                    '--source', 'Library/Application Support/Recording/Diagnostics/' + name,
                    '--destination', str(directory / name)], capture_output=True, text=True)
                found += result.returncode == 0
            if not found: raise SystemExit('No diagnostic files available; check device and installed build.')
        rows, malformed = read_rows(directory)
        report = summarize(rows, start, end)
        report.update(malformedLines=malformed, temporaryCopiesDeleted=bool(args.device))
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(report, ensure_ascii=False, indent=2) + '\n')
    print(json.dumps({key: report[key] for key in ('events', 'buildNumbers', 'processRuns', 'sampledCallbackBatches')},
                     ensure_ascii=False))


if __name__ == '__main__':
    main()
