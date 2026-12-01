#!/usr/bin/env node
// Collects one finished GitHub Actions run (result, failing steps, failing tests) and sends it
// to Stitch Loop as workspace context. Usage: node scripts/stitch-ci-feed.mjs <run_id> [--dry-run]
// Needs GH_TOKEN (gh CLI) and, unless --dry-run, STITCH_API_KEY + STITCH_WORKSPACE.
import { execFileSync } from "node:child_process";

const runId = process.argv[2];
const dryRun = process.argv.includes("--dry-run");
if (!runId) { console.error("usage: stitch-ci-feed.mjs <run_id> [--dry-run]"); process.exit(2); }
const repo = process.env.GITHUB_REPOSITORY ?? "ansh0968/claudebook";
const gh = (path) => JSON.parse(execFileSync("gh", ["api", path], { encoding: "utf8", maxBuffer: 64 << 20 }));
const ghText = (args) => { try { return execFileSync("gh", ["api", ...args], { encoding: "utf8", maxBuffer: 64 << 20 }); } catch { return ""; } };

const run = gh(`repos/${repo}/actions/runs/${runId}`);
const jobs = gh(`repos/${repo}/actions/runs/${runId}/jobs?per_page=100`).jobs;
const prs = (run.pull_requests ?? []).map((p) => p.number);

const failingTests = new Set();
const errorLines = [];
const failedJobs = [];
for (const job of jobs) {
  const failedSteps = (job.steps ?? []).filter((s) => s.conclusion === "failure").map((s) => s.name);
  if (job.conclusion === "failure") failedJobs.push({ job: job.name, failedSteps });
  if (job.conclusion !== "failure") continue;
  const log = ghText([`repos/${repo}/actions/jobs/${job.id}/logs`]);
  for (const raw of log.split("\n")) {
    const line = raw.replace(/^\S+Z\s/, "").trim();
    const t = line.match(/Test Case '-\[(\S+) (\S+)\]' failed/);
    if (t) failingTests.add(`${t[1]}.${t[2]}`);
    if (/: error: /.test(line) && errorLines.length < 60) errorLines.push(line.replace(/^.*\/claudebook\/claudebook\//, ""));
  }
}

const data = {
  workflow: run.name,
  result: run.conclusion,
  branch: run.head_branch,
  commit: run.head_sha,
  event: run.event,
  pullRequests: prs,
  runUrl: run.html_url,
  startedAt: run.run_started_at,
  finishedAt: run.updated_at,
  failedJobs,
  failingTests: [...failingTests],
  errors: errorLines,
  screenshots: run.name === "iPad smoke test"
    ? `https://github.com/${repo}/tree/ci-screenshots/runs/${run.event === "pull_request" && prs.length ? `${prs[0]}-merge` : run.head_branch.replace(/\//g, "-")}/${runId}`
    : undefined,
};
const description = `${run.name} ${run.conclusion} on ${run.head_branch}` +
  (prs.length ? ` (PR #${prs.join(", #")})` : "") +
  (failingTests.size ? `: ${failingTests.size} failing test(s)` : "");
const expire = new Date(Date.now() + 30 * 864e5).toISOString();
const payload = {
  dataSource: "github-actions-ci",
  description,
  data,
  schema: "ClaudeBook CI run: workflow, result (success|failure|cancelled), branch, commit, pullRequests, runUrl, failedJobs[{job, failedSteps}], failingTests[Class.method], errors[file:line: error text], screenshots (smoke only)",
  annotations: { project: "claudebook", workflow: run.name, result: String(run.conclusion), branch: run.head_branch },
  expireTime: expire,
};
const args = ["create", "context", "--json", JSON.stringify(payload)];
if (dryRun) args.push("--dry-run");
execFileSync("stitch", args, { stdio: "inherit" });
