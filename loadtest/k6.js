// Load test for GET / through the ingress.
//   PROFILE=autoscale  ramp up until the HPA has to add pods (2 -> 5)
//   PROFILE=rollout    steady load while a new version rolls out
// Pass/fail is in the thresholds: k6 exits non-zero if one is broken.
import http from "k6/http";
import { check, sleep } from "k6";

const BASE_URL = __ENV.BASE_URL || "http://takehome-control-plane:30080";
const PROFILE = __ENV.PROFILE || "autoscale";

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
};

export const options = profiles[PROFILE];

export default function () {
  const res = http.get(`${BASE_URL}/`);
  check(res, {
    "status 200": (r) => r.status === 200,
    "has version": (r) => r.status === 200 && r.json("version") !== undefined,
  });
  sleep(0.1);
}
