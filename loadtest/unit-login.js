// Unit of activity: sign-in (finance report). A fixed rate of complete sign-ins for a fixed time.
// The counts here, divided into the CPU, memory and traffic the dashboard shows for the same
// window, give the resources per sign-in. Run on the drill, after seed-users.sh.
//   docker run --rm -i -u "$(id -u):$(id -g)" -v "$PWD/loadtest:/scripts" grafana/k6 run -e BASE_URL=https://<drill app> \
//     -e RATE=5 -e DURATION=5m --summary-export /scripts/login-summary.json /scripts/unit-login.js
// (-u: the image runs as its own user, which may not write into your loadtest folder)
import http from "k6/http";
import { check } from "k6";
import { Counter } from "k6/metrics";
import { SharedArray } from "k6/data";

const BASE_URL = __ENV.BASE_URL;
const users = new SharedArray("users", () =>
  open("./users.csv").split("\n").slice(1).filter((l) => l.includes(",")).map((l) => l.split(",")));
const ok = new Counter("signins_ok");
const failed = new Counter("signins_failed");

export const options = {
  scenarios: {
    signins: {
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

export default function () {
  http.cookieJar().clear(BASE_URL);   // every iteration is a fresh browser
  const user = users[Math.floor(Math.random() * users.length)];
  const page = http.get(`${BASE_URL}/login`, { tags: { name: "sign-in page" } });
  const csrf = (page.body.match(/name="csrf" value="([^"]+)"/) || [])[1];
  const res = http.post(`${BASE_URL}/login`, { csrf, email: user[0], password: user[1] },
    { redirects: 0, tags: { name: "sign-in" } });
  const signedIn = check(res, { "signed in (302)": (r) => r.status === 302 });
  (signedIn ? ok : failed).add(1);
}