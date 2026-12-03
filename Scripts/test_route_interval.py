import json
import sqlite3
import unittest

from inspect_route_interval import analyze
from check_recording_continuity import REFERENCE_EPOCH


class RouteIntervalTests(unittest.TestCase):
    def report(self, middle=True):
        db = sqlite3.connect(':memory:')
        self.addCleanup(db.close)
        db.execute('CREATE TABLE lifecycle_event(sequence INTEGER, payload BLOB)')
        db.execute('CREATE TABLE raw_sample(sequence INTEGER, received_at REAL, payload BLOB, decision TEXT, materialized INTEGER)')
        db.execute('CREATE TABLE recording_outbox(created_at REAL, payload BLOB, materialized INTEGER)')
        start = REFERENCE_EPOCH + 1000
        times = [0, 20, 35] if middle else [0, 35]
        for index, second in enumerate(times):
            sample = dict(latitude=31 + second / 111000, longitude=121,
                timestamp=1000 + second, source='standard', horizontalAccuracy=5, speed=1)
            payload = dict(sample=sample, runID='synthetic-run')
            decision = 'rejected:realtime:stationaryJitter' if second == 20 else 'accepted'
            db.execute('INSERT INTO raw_sample VALUES(?,?,?,?,?)',
                (index, start + second, json.dumps(payload), decision, 1))
            if second != 20:
                draft = dict(sample, source='gps', sessionID='synthetic-session',
                    segmentID=str(index))
                db.execute('INSERT INTO recording_outbox VALUES(?,?,1)',
                    (start + second, json.dumps(draft)))
        return analyze(db, {}, start, start + 60)

    def testFilteredBoundaryRetainsContinuousObservationEvidence(self):
        boundary = self.report()['displayBoundaries'][0]
        self.assertEqual(boundary['standardObservations'], 3)
        self.assertEqual(boundary['largestObservedIntervalSeconds'], 20)
        self.assertEqual(boundary['filteredWithWalkingSpeed'], 1)
        self.assertTrue(boundary['sameProcessRun'])
        self.assertIn('timeGap>30s', boundary['reasons'])

    def testAbsentObservationIsNotMisclassifiedAsFiltering(self):
        boundary = self.report(middle=False)['displayBoundaries'][0]
        self.assertEqual(boundary['standardObservations'], 2)
        self.assertEqual(boundary['largestObservedIntervalSeconds'], 35)
        self.assertEqual(boundary['filteredWithWalkingSpeed'], 0)


if __name__ == '__main__':
    unittest.main()
