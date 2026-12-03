#!/usr/bin/env python3
"""Read only coordinate-free Trace map diagnostics; delete complete preferences."""
import argparse
import datetime as dt
import json
from pathlib import Path
import plistlib
import subprocess
import tempfile


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--device', required=True)
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix='trace-map-check-') as tmp:
        preferences = Path(tmp) / 'preferences.plist'
        result = subprocess.run([
            'xcrun', 'devicectl', '--timeout', '20', 'device', 'copy', 'from',
            '--device', args.device, '--domain-type', 'appDataContainer',
            '--domain-identifier', 'com.footprints.LifeFootprints',
            '--source', 'Library/Preferences/com.footprints.LifeFootprints.plist',
            '--destination', str(preferences)], capture_output=True, text=True)
        if result.returncode:
            raise SystemExit('Trace diagnostics unavailable; connect/unlock the device')
        values = plistlib.loads(preferences.read_bytes())
        summary = {key: values.get(key) for key in [
            'mapType', 'nativeMapConfirmedCoordinateSystem',
            'nativeMapCoordinateCalibrationAt', 'nativeMapCalibrationDiagnostic',
            'mapRoutePresentationDiagnostic', 'mapCalibrationStandardRequest',
            'nativeMapPresentationEvidenceV1']}
    calibrated = summary['nativeMapConfirmedCoordinateSystem']
    diagnostic = summary['nativeMapCalibrationDiagnostic'] or {}
    route = summary['mapRoutePresentationDiagnostic'] or {}
    summary['checkedAtUTC'] = dt.datetime.now(dt.timezone.utc).isoformat()
    summary['rawPreferenceCopyDeleted'] = True
    summary['consistent'] = calibrated in ('wgs84', 'gcj02') and route.get('system') == calibrated
    summary['physicalRoadAlignmentVerified'] = False
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(summary, ensure_ascii=False, indent=2) + '\n')
    print(json.dumps({'consistent': summary['consistent'], 'calibratedFrame': calibrated,
                      'routeFrame': route.get('system'), 'reason': diagnostic.get('reason'),
                      'standardSampleCount': diagnostic.get('standardSampleCount')}, ensure_ascii=False))
    return 0 if summary['consistent'] else 2


if __name__ == '__main__':
    raise SystemExit(main())
