// Constant-rate load during a rollout. The test FAILS if even one request fails.
//
//   k6 run -e BASE_URL=http://localhost -e RATE=50 -e DURATION=90s k6/rollout.js
//
// constant-arrival-rate keeps the request rate fixed regardless of latency,
// so slow or refused connections show up as failures instead of quietly
// lowering the load (which a constant-VU test would do).
import http from 'k6/http';
import { check } from 'k6';
import { Counter } from 'k6/metrics';

const BASE_URL = (__ENV.BASE_URL || 'http://localhost').replace(/\/$/, '');
const RATE = parseInt(__ENV.RATE || '50', 10);
const DURATION = __ENV.DURATION || '90s';

// Counts responses per app version. k6 only reports a tagged sub-metric when a
// threshold names it, so each version in TRACK_VERSIONS (e.g. "v1,v2", set by
// cluster/scripts/loadtest.sh) gets an always-true threshold: the summary then
// shows how many responses came from each version, i.e. the handover.
const versionsSeen = new Counter('versions_seen');
const TRACK_VERSIONS = [...new Set((__ENV.TRACK_VERSIONS || '').split(',').filter(Boolean))];
const versionThresholds = Object.fromEntries(
  TRACK_VERSIONS.map((v) => [`versions_seen{version:${v}}`, ['count>=0']]),
);

export const options = {
  scenarios: {
    rollout: {
      executor: 'constant-arrival-rate',
      rate: RATE,
      timeUnit: '1s',
      duration: DURATION,
      preAllocatedVUs: Math.max(10, RATE),
      maxVUs: RATE * 4,
    },
  },
  thresholds: {
    // The whole point: zero failed requests (non-2xx/3xx, resets, timeouts).
    http_req_failed: ['rate==0'],
    checks: ['rate==1'],
    // Loose latency guard so a regression is visible without flaking on laptops.
    http_req_duration: ['p(95)<1000'],
    // Every scheduled iteration must actually run (no dropped load).
    dropped_iterations: ['count==0'],
    ...versionThresholds,
  },
  summaryTrendStats: ['avg', 'min', 'med', 'p(95)', 'p(99)', 'max'],
};

export default function () {
  // Mostly real work, some cheap version calls to observe which pods answer.
  const useWork = Math.random() < 0.7;
  const url = useWork ? `${BASE_URL}/work?iterations=500` : `${BASE_URL}/version`;
  const res = http.get(url, {
    timeout: '5s',
    tags: { endpoint: useWork ? 'work' : 'version' },
  });

  const ok = check(res, {
    'status is 200': (r) => r.status === 200,
    'has version': (r) => {
      try {
        return typeof r.json('version') === 'string';
      } catch (_) {
        return false;
      }
    },
  });

  if (ok) {
    versionsSeen.add(1, { version: res.json('version') });
  }
}
