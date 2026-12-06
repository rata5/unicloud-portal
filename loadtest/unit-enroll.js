// Unit of activity: enrollment (finance report). Each virtual user signs in once, then enrolls in
// an open offering and cancels again, at a fixed rate. "Handled" follows docs/slo.md: recorded, or
// refused because the offering is full or closed (409). Only 5xx and timeouts count as failed.
//   docker run --rm -i -u "$(id -u):$(id -g)" -v "$PWD/loadtest:/scripts" grafana/k6 run -e BASE_URL=https://<drill app> \
//     -e RATE=5 -e DURATION=5m --summary-export /scripts/enroll-summary.json /scripts/unit-enroll.js
// (-u: the image runs as its own user, which may not write into your loadtest folder)
import http from "k6/http";
import { check } from "k6";
import { Counter } from "k6/metrics";
import { SharedArray } from "k6/data";

const BASE_URL = __ENV.BASE_URL;
const users = new SharedArray("users", () =>
  open("./users.csv").split("\n").slice(1).filter((l) => l.includes(",")).map((l) => l.split(",")));
const handled = new Counter("enrollments_handled");
const failed = new Counter("enrollments_failed");

export const options = {
  scenarios: {
    enrollments: {
      executor: "constant-arrival-rate",
      rate: Number(__ENV.RATE || 5),
      timeUnit: "1s",
      duration: __ENV.DURATION || "5m",
      preAllocatedVUs: 20,
      maxVUs: 100,
    },
  },
  summaryTrendStats: ["avg", "p(50)", "p(95)", "p(99)", "max"],
};

let session = null;   // per virtual user: { csrf, offerings }

function start() {
  const user = users[(__VU - 1) % users.length];
  const page = http.get(`${BASE_URL}/login`);
  const csrf = (page.body.match(/name="csrf" value="([^"]+)"/) || [])[1];
  http.post(`${BASE_URL}/login`, { csrf, email: user[0], password: user[1] }, { redirects: 0 });
  const me = http.get(`${BASE_URL}/api/v1/portal/me`);
  const courses = http.get(`${BASE_URL}/api/v1/portal/courses`);
  if (me.status !== 200 || courses.status !== 200) return null;
  return { csrf: me.json("csrf"), offerings: courses.json().map((o) => o.id) };
}

export default function () {
  if (!session) session = start();
  if (!session || session.offerings.length === 0) { failed.add(1); return; }
  const headers = { "X-CSRF-Token": session.csrf };
  const offering = session.offerings[Math.floor(Math.random() * session.offerings.length)];
  const res = http.post(`${BASE_URL}/api/v1/portal/courses/${offering}/enroll`, null,
    { headers, tags: { name: "enroll" } });
  const ok = check(res, { "enroll handled (200 or 409)": (r) => r.status === 200 || r.status === 409 });
  (ok ? handled : failed).add(1);
  if (res.status === 200) {
    const mine = http.get(`${BASE_URL}/api/v1/portal/enrollments`, { tags: { name: "my enrollments" } });
    const enrolled = (mine.json() || []).filter((e) => e.status === "ENROLLED");
    for (const e of enrolled) {
      http.post(`${BASE_URL}/api/v1/portal/enrollments/${e.id}/cancel`, null, { headers, tags: { name: "cancel" } });
    }
  }
}