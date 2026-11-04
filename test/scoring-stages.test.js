// v1.71.0 — wrapper for test/shell/scoring-stages-probe.sh (see that file).
import { describe, it, expect } from "vitest";
import { spawnSync } from "node:child_process";
import path from "node:path";
import { fileURLToPath } from "node:url";

const PROBE = path.join(
  path.dirname(fileURLToPath(import.meta.url)),
  "shell",
  "scoring-stages-probe.sh",
);

function bashAvailable() {
  try {
    return spawnSync("bash", ["-c", "exit 0"], { timeout: 10000 }).status === 0;
  } catch {
    return false;
  }
}

describe("scoring stages skip excluded sites and surface rate-limit waits (audit-fleet-auto.sh shell probe)", () => {
  const hasBash = bashAvailable();
  if (!hasBash) {
    console.warn(
      "[scoring-stages.test] bash not available on this system — skipping the scoring-stages probe",
    );
  }

  it.skipIf(!hasBash)(
    "excluded sites are not scored; backoffs reach the transcript; exit status still decides",
    () => {
      const res = spawnSync("bash", [PROBE], { encoding: "utf8", timeout: 120000 });
      if (res.status !== 0) {
        console.error(res.stdout ?? "");
        console.error(res.stderr ?? "");
      }
      expect(res.status).toBe(0);
      expect(res.stdout).toContain("scoring-stages probe passed");
    },
    130000,
  );
});
