// Steady traffic while a new version goes out (Task 2, "deploy under load").
// Every request is counted: the summary shows the errors and the response times during the switch.
//   docker run --rm -i -v "$PWD/loadtest:/scripts" grafana/k6 run -e BASE_URL=https://<app> \
//     [-e RATE=20 -e DURATION=10m] /scripts/steady.js
// With loadtest/users.csv (seed-users.sh, drill only) each virtual user also signs in once and
// keeps its session through the switch: sessions live in MySQL, so no one is signed out.
// -e ANONYMOUS=1 ignores users.csv and loads the sign-in page instead (the defect demo).
import http from "k6/http";
import { check } from "k6";
import { SharedArray } from "k6/data";

const BASE_URL = __ENV.BASE_URL;
if (!BASE_URL) throw new Error("Set BASE_URL");

const users = new SharedArray("users", () => {
  if (__ENV.ANONYMOUS) return [];
  try {
    return open("./users.csv").split("\n").slice(1).filter((l) => l.includes(",")).map((l) => l.split(","));
  } catch (e) {
    return [];
  }
});

export const options = {
  scenarios: {
    steady: {
      executor: "constant-arrival-rate",
      rate: Number(__ENV.RATE || 20),
      timeUnit: "1s",
      duration: __ENV.DURATION || "10m",
      preAllocatedVUs: 40,
      maxVUs: 200,
    },
  },
  thresholds: {
    http_req_failed: ["rate<0.005"],
    http_req_duration: ["p(95)<1000"],
  },
  summaryTrendStats: ["avg", "p(50)", "p(95)", "p(99)", "max"],
};

let signedIn = false;

function signIn(user) {
  const page = http.get(`${BASE_URL}/login`, { tags: { name: "sign-in page" } });
  const csrf = (page.body.match(/name="csrf" value="([^"]+)"/) || [])[1];
  const res = http.post(`${BASE_URL}/login`, { csrf, email: user[0], password: user[1] },
    { redirects: 0, tags: { name: "sign-in" } });
  return res.status === 302;
}

export default function () {
  if (users.length > 0) {
    if (!signedIn) signedIn = signIn(users[(__VU - 1) % users.length]);
    const res = http.get(`${BASE_URL}/api/v1/portal/courses`, { tags: { name: "catalogue" } });
    check(res, { "catalogue 200": (r) => r.status === 200 });
  } else {
    const res = http.get(`${BASE_URL}/login`, { tags: { name: "sign-in page" } });
    check(res, { "sign-in page 200": (r) => r.status === 200 });
  }
}