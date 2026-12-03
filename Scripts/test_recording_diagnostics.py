import json
from pathlib import Path
import tempfile
import unittest
from inspect_recording_diagnostics import percentile, read_rows, summarize


def event(stage, at=100, run='a', batch=None, values=None, flags=None, labels=None):
    return dict(schema=2, stage=stage, at=at, uptime=at, runID=run, buildNumber='test',
                batchID=batch, values=values or {}, flags=flags or {}, labels=labels or {})


class DiagnosticSummaryTests(unittest.TestCase):
    def testRecentAndFullHistoryPublicationsRemainDistinct(self):
        rows = [event('mapBootstrapPublished', values={'durationSeconds': .2, 'recentPointCount': 264},
                      flags={'fullHistoryComplete': False}),
                event('mapHistoryPublished', at=110, values={'durationSeconds': 10, 'pointCount': 10000},
                      flags={'fullHistoryComplete': True})]
        result = summarize(rows, 100, 200)
        self.assertEqual(len(result['mapLoadObservations']), 2)
        self.assertFalse(result['mapLoadObservations'][0]['flags']['fullHistoryComplete'])
        self.assertTrue(result['mapLoadObservations'][1]['flags']['fullHistoryComplete'])
        self.assertEqual(result['mapLoadObservations'][0]['values']['recentPointCount'], 264)

    def testSmallSampleP95UsesNearestRankRatherThanMedian(self):
        self.assertEqual(percentile([.01, .02, .03], .95), .03)
        result = summarize([event('runtime', flags={'standardActive': True},
                                  values={'authorization': 4})], 0, 200)
        self.assertTrue(result['runtimeStates'][0]['flags']['standardActive'])

    def testDifferentRunsCannotFormOneBatchChain(self):
        rows = [event('callbackEntered', batch='id'), event('rawCommitted', run='b', batch='id')]
        result = summarize(rows, 0, 200)
        self.assertEqual(result['sampledCallbackBatches'], 1)
        self.assertNotIn('rawCommitted', result['sampledBatchStages'])

    def testIndependentProgressAndMainDelayAreReportedAsEvidence(self):
        rows = [event('workerPulse', values={'workerGapSeconds': 237}),
                event('mainPulse', at=101, values={'mainQueueDelaySeconds': 5})]
        result = summarize(rows, 0, 200)
        self.assertEqual(len(result['workerExecutionGapsOver60Seconds']), 1)
        self.assertEqual(len(result['mainQueueDelaysOver1Second']), 1)
        self.assertNotIn('rootCause', result)

    def testSourceAndExactWindowAreRespected(self):
        rows = [event('callbackEntered', at=t, values={'receiptGapSeconds': 100}, labels={'source': source})
                for t, source in [(99, 'standard'), (100, 'standard'), (101, 'visit'), (200, 'standard')]]
        result = summarize(rows, 100, 200)
        self.assertEqual(result['events'], 2)
        self.assertEqual(len(result['standardReceiptGapsOver30Seconds']), 1)

    def testMalformedTailDoesNotHideLaterValidLines(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / 'runtime-0.jsonl'
            path.write_text('{broken\n' + json.dumps(event('launch')) + '\n')
            rows, malformed = read_rows(Path(temporary))
            self.assertEqual(malformed, 1)
            self.assertEqual(len(rows), 1)

    def testMissingAcknowledgementIsNotCalledDataLoss(self):
        result = summarize([event('callbackEntered', batch='id')], 0, 200)
        self.assertEqual(result['sampledCallbackBatches'], 1)
        self.assertNotIn('lostSamples', result)


if __name__ == '__main__':
    unittest.main()
