// Load test for GET / through the ingress.
//   PROFILE=autoscale  ramp up until the HPA has to add pods (2 -> 5)
//   PROFILE=rollout    steady load while a new version rolls out
//   PROFILE=breakpoint raise requests/s until latency or errors break: the real max
//   PROFILE=overload   2,000 req/s for 2 min (about 1.8x the max): how does it fail?
// Pass/fail is in the thresholds: k6 exits non-zero if one is broken.
import http from "k6/http";
import { check, sleep } from "k6";
import { Counter } from "k6/metrics";
import { textSummary } from "https://jslib.k6.io/k6-summary/0.1.0/index.js";

const BASE_URL = __ENV.BASE_URL || "http://takehome-control-plane:30080";
const PROFILE = __ENV.PROFILE || "autoscale";

// Breakpoint ramp, kept outside the options: k6 rewrites the exported options
// object, so handleSummary reads these instead.
const RAMP = { start: 50, end: 2000, seconds: 600 };

const profiles = {
  autoscale: {
    stages: [
      { duration: "1m", target: 20 },  // warm up
      { duration: "3m", target: 20 },  // hold: CPU climbs past 70%, HPA scales out
      { duration: "1m", target: 60 },  // push harder
      { duration: "3m", target: 60 },  // hold at peak
      { duration: "1m", target: 0 },   // ramp down
    ],
    thresholds: {
      http_req_failed: ["rate<0.01"],    // under 1% errors
      http_req_duration: ["p(95)<500"],  // matches the AppHighLatencyP95 alert
    },
  },
  rollout: {
    vus: 20,
    duration: "3m",
    thresholds: {
      http_req_failed: ["rate==0"],      // zero-downtime means zero failed requests
    },
  },
  // Open model: k6 sends a fixed number of requests per second, whatever the
  // latency. (With VUs, a slow server makes each VU send less and hides the
  // overload.) The rate climbs in a straight line; the test stops on its own
  // as soon as a limit is broken, so the stop time gives the max rate.
  breakpoint: {
    scenarios: {
      breakpoint: {
        executor: "ramping-arrival-rate",
        startRate: RAMP.start,
        timeUnit: "1s",
        preAllocatedVUs: 100,
        maxVUs: 1000,
        stages: [{ duration: `${RAMP.seconds}s`, target: RAMP.end }],
      },
    },
    thresholds: {
      // delayAbortEval: ignore the first 30 s while the numbers settle.
      http_req_duration: [{ threshold: "p(95)<500", abortOnFail: true, delayAbortEval: "30s" }],
      http_req_failed: [{ threshold: "rate<0.01", abortOnFail: true, delayAbortEval: "30s" }],
    },
  },
  // Far past the max on purpose, and no thresholds: we want to watch how it fails
  // (slow? errors? restarts?) and whether it recovers. Clients give up after 10 s,
  // like a browser or proxy would.
  overload: {
    scenarios: {
      overload: {
        executor: "constant-arrival-rate",
        rate: 2000,
        timeUnit: "1s",
        duration: "2m",
        preAllocatedVUs: 500,
        maxVUs: 3000,
      },
    },
  },
};

export const options = profiles[PROFILE];

// Responses by status, to see what clients got: served, rate-limited (429),
// server errors (5xx) or nothing at all (status 0 = timeout / connection error).
const statusOk = new Counter("status_200");
const status429 = new Counter("status_429");
const status5xx = new Counter("status_5xx");
const statusNone = new Counter("status_none");

// Breakpoint: the rate being sent when the test stopped (straight-line ramp).
export function handleSummary(data) {
  let extra = "";
  if (PROFILE === "breakpoint") {
    const elapsed = data.state.testRunDurationMs / 1000;
    const total = RAMP.seconds;
    const rate = RAMP.start + (RAMP.end - RAMP.start) * Math.min(elapsed / total, 1);
    extra =
      `
BREAKPOINT: stopped after ${elapsed.toFixed(0)} s, ` +
      `target rate then ~${rate.toFixed(0)} req/s ` +
      `(${elapsed >= total ? "ran to the end: max is above this" : "stopped early: see thresholds above"})
`;
  }
  return { stdout: textSummary(data, { indent: " ", enableColors: false }) + extra };
}

export default function () {
  const res = http.get(`${BASE_URL}/`, { timeout: "10s" });
  if (res.status === 200) statusOk.add(1);
  else if (res.status === 429) status429.add(1);
  else if (res.status >= 500) status5xx.add(1);
  else if (res.status === 0) statusNone.add(1);
  check(res, {
    "status 200": (r) => r.status === 200,
    "has version": (r) => r.status === 200 && r.json("version") !== undefined,
  });
  // arrival-rate profiles set their own pace; VU profiles pause between requests
  if (PROFILE === "autoscale" || PROFILE === "rollout") sleep(0.1);
}
