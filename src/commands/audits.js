// `filecap audits` — walks an inventory NDJSON and scores every machine-scoreable document
// (PDF + modern Office: docx/xlsx/pptx) via audit.icjia.app's /api/audit-url endpoint.
// Legacy Office binaries (.doc/.xls/.ppt), ODF/RTF, images, and other file types pass
// through unchanged — legacy formats can't carry the accessibility structures the audit
// checks (the service refuses them), so the reports mark them for conversion instead.
//
// Pipeline placement (v1.9.0):
//   scan → references → cross-references → audits → web-rollup
//
// Each scoreable document gets `entry.audit = { score, grade, reportUrl, reportId,
// reportExpiresAt, audited, checkedAt, cached }` attached. Errors / skips surface as
// `entry.audit = { error: "..." }` or `{ skipped: "..." }` so the report layer can
// render an explicit cell instead of pretending the audit never ran.

import fs from "node:fs/promises";
import path from "node:path";
import os from "node:os";
import {
  loadAuditCache,
  saveAuditCache,
  isCacheEntryFresh,
  DEFAULT_CACHE_PATH,
} from "../audits/cache.js";
import { isScoreable } from "../scanner/category.js";
import { fetchAuditScore } from "../audits/score-fetcher.js";
import { fetchPageAuditScore } from "../audits/page-scorer.js";
import {
  createRetryingJsonFetcher,
  formatThrottleSummary,
  isThrottleBudgetError,
  throttleBudgetFromEnv,
} from "../audits/retrying-fetcher.js";
import { createLogger, writeErrorLog } from "../util/logger.js";

const DEFAULT_AUDIT_ENDPOINT = "https://audit.icjia.app/api/audit-url";
const DEFAULT_PAGE_AUDIT_ENDPOINT = "https://audit.icjia.app/api/audit-url-page";
// Page cache lives next to the PDF audit cache. URL-keyed (the URL is the
// stable identity for a page; the rendered bytes change every request).
const DEFAULT_PAGE_CACHE_PATH = path.join(
  os.homedir(),
  ".filecap",
  "page-audit-cache.json",
);

// The default HTTP layer retries 429 (audit.icjia.app's 100/min per-IP rate
// limit) and transient 5xx, honoring Retry-After. Without this a big batch
// of cold PDFs trips the limiter and every over-limit request is recorded as
// a permanent error. Tests inject their own fetcher and bypass this.
function defaultJsonFetcher(log) {
  return createRetryingJsonFetcher({
    maxRetries: 6,
    baseDelayMs: 2000,
    maxDelayMs: 60000,
    log,
    // v1.71.0 — stop waiting on 429s after FILECAP_MAX_THROTTLE_WAIT_MIN
    // (default 20) minutes of wall-clock; the rest is deferred to next run.
    maxTotalThrottleMs: throttleBudgetFromEnv(),
  });
}

// Bounded-concurrency mapper. Each task is a () => Promise. Limits how many
// run at once — important for staying under audit.icjia.app's global 100/min
// IP-based rate limiter and its 2-at-a-time pdfAnalyzer semaphore.
async function mapWithConcurrency(items, limit, taskFor) {
  const results = new Array(items.length);
  let nextIndex = 0;
  async function worker() {
    while (true) {
      const i = nextIndex++;
      if (i >= items.length) return;
      results[i] = await taskFor(items[i], i);
    }
  }
  const workers = [];
  for (let i = 0; i < Math.min(limit, items.length); i++) workers.push(worker());
  await Promise.all(workers);
  return results;
}

export async function runAudits({
  inventoryPath,
  outputPath,
  cachePath = DEFAULT_CACHE_PATH,
  auditEndpoint = DEFAULT_AUDIT_ENDPOINT,
  bearerToken,
  fetcher,
  concurrency = 2,
  force = false,
  ttlDays = 30,
  pathPrefix = "",
  // v1.10.0: page-audit options. After scoring PDFs, walks every
  // entry.references[] in the inventory, dedupes unique pageUrls, scores
  // each via /api/audit-url-page (axe-core via headless Chromium), and
  // attaches the result back to each reference as ref.pageAudit. ON by
  // default in 1.10.0; pass skipPages=true to opt out for environments
  // where the page-audit endpoint isn't deployed yet.
  pageAuditEndpoint = DEFAULT_PAGE_AUDIT_ENDPOINT,
  pageCachePath = DEFAULT_PAGE_CACHE_PATH,
  pageTtlDays = 14, // pages change more than file content; shorter TTL
  skipPages = false,
  log = console.error,
  // v1.63.0 structured error logging. When errorLogDir + runId are supplied,
  // every audit failure is recorded with rich context and flushed to
  // `errors-<runId>.ndjson` + `.csv` under errorLogDir (a LOCAL runs dir, never
  // the deployed bundle) for debugging and for managers/auditors. Silent
  // otherwise — the human `log()` lines are unchanged.
  errorLogDir = null,
  runId = null,
}) {
  if (typeof inventoryPath !== "string" || inventoryPath.length === 0) {
    throw new Error("runAudits: inventoryPath is required");
  }
  if (typeof outputPath !== "string" || outputPath.length === 0) {
    throw new Error("runAudits: outputPath is required");
  }

  const raw = await fs.readFile(inventoryPath, "utf8");
  const lines = raw.split("\n");
  const records = [];
  for (const line of lines) {
    if (!line.trim()) continue;
    try { records.push(JSON.parse(line)); } catch { /* skip malformed line */ }
  }

  // The publicUrlBase lives in the inventory header (kind: *-header). Each
  // entry carries `path` relative to that base. The public URL of any
  // given file is publicUrlBase + path. The audit endpoint needs the full
  // URL, so we resolve here.
  let publicUrlBase = null;
  let serverName = null;
  for (const r of records) {
    if (typeof r?.kind === "string" && r.kind.endsWith("-header")) {
      publicUrlBase = r?.metadata?.publicUrlBase ?? null;
      serverName = r?.metadata?.serverName ?? null;
      break;
    }
  }

  // Structured error collector for this run (records only — the human-readable
  // `log()` lines below are unchanged). Scoped to the site so a fleet run's
  // per-site logs name which site each failure belongs to.
  const errorLog = createLogger({
    scope: serverName ? `audits:${serverName}` : "audits",
    minLevel: "error",
    sink: () => {},
    base: serverName ? { site: serverName } : {},
  });
  // Normalise the optional pathPrefix to "/<segment>" (no trailing slash)
  // for clean concatenation. Empty when unset (default).
  const cleanPrefix = pathPrefix
    ? "/" + String(pathPrefix).replace(/^\/+|\/+$/g, "")
    : "";

  function resolveEntryUrl(entry) {
    if (typeof entry.publicUrl === "string" && entry.publicUrl.length > 0) {
      return entry.publicUrl;
    }
    if (!publicUrlBase || typeof entry.path !== "string") return null;
    const base = publicUrlBase.replace(/\/+$/, "");
    const rel = entry.path.replace(/^\/+/, "");
    if (!rel) return null;
    // URL-encode each path segment so spaces, parens, &c. become valid
    // URL bytes. Don't encode the segment separators themselves. This
    // matters for the git Nuxt sites where filenames may carry spaces
    // (Strapi sites all use hash-mangled filenames with no spaces).
    const encoded = rel.split("/").map((s) => encodeURIComponent(s)).join("/");
    return `${base}${cleanPrefix}/${encoded}`;
  }

  const cache = loadAuditCache({ cachePath });
  const httpFetcher = fetcher ?? defaultJsonFetcher(log);
  const now = new Date();

  // Identify the documents we need to actually call the endpoint for.
  const docsToAudit = [];
  for (let i = 0; i < records.length; i++) {
    const entry = records[i];
    if (!isScoreable(entry)) continue;
    const url = resolveEntryUrl(entry);
    if (!url) {
      entry.audit = { skipped: "no-public-url" };
      continue;
    }
    // Stash resolved URL on the entry for the fetch loop below to read
    // without re-computing.
    entry.__auditUrl = url;
    const sha = entry.sha256;
    if (!force && sha && isCacheEntryFresh(cache[sha], { now, ttlDays })) {
      const c = cache[sha];
      entry.audit = {
        score: c.score,
        grade: c.grade,
        reportUrl: c.reportUrl,
        reportId: c.reportId,
        reportExpiresAt: c.reportExpiresAt,
        audited: c.audited,
        checkedAt: c.checkedAt,
        cached: true,
      };
      continue;
    }
    docsToAudit.push(i);
  }

  log(
    `[audits] ${records.length} records total; ${docsToAudit.length} documents to audit ` +
      `(others cached or not machine-scoreable)`,
  );

  let auditedCount = 0;
  let errorCount = 0;
  // v1.71.0 — documents not asked because the rate-limit wait budget ran
  // out. Recorded as `audit.skipped`, which every report layer already
  // renders as pending (blank), never as an error.
  let deferredCount = 0;
  await mapWithConcurrency(docsToAudit, concurrency, async (recordIdx) => {
    const entry = records[recordIdx];
    try {
      const result = await fetchAuditScore({
        pdfUrl: entry.__auditUrl,
        auditEndpoint,
        bearerToken,
        force,
        fetcher: httpFetcher,
      });
      if (result === null) {
        // 5xx from server, fetcher swallowed and returned null
        entry.audit = { error: "server-unavailable" };
        errorCount++;
        errorLog.error("audit endpoint unavailable (server 5xx)", {
          event: "audit-unavailable",
          file: entry.filename ?? entry.path,
          url: entry.__auditUrl,
          reason: "server-unavailable",
        });
        return;
      }
      // v1.39.0: a 200 without a numeric score is a failed audit, not a
      // success — record the error and keep it OUT of the cache so the
      // next run retries instead of serving a poisoned hit for a TTL.
      if (!Number.isFinite(result.score)) {
        entry.audit = { error: "no score in response" };
        errorCount++;
        errorLog.error("audit returned no score", {
          event: "audit-no-score",
          file: entry.filename ?? entry.path,
          url: entry.__auditUrl,
        });
        log(`[audits] WARN: ${entry.filename ?? entry.path}: no score in response`);
        return;
      }
      const checkedAt = new Date().toISOString();
      entry.audit = {
        score: result.score,
        grade: result.grade,
        reportUrl: result.reportUrl,
        reportId: result.reportId,
        reportExpiresAt: result.reportExpiresAt,
        audited: result.audited,
        checkedAt,
        cached: result.cached,
      };
      if (entry.sha256) {
        cache[entry.sha256] = {
          score: result.score,
          grade: result.grade,
          reportUrl: result.reportUrl,
          reportId: result.reportId,
          reportExpiresAt: result.reportExpiresAt,
          audited: result.audited,
          checkedAt,
        };
      }
      auditedCount++;
    } catch (err) {
      if (isThrottleBudgetError(err)) {
        entry.audit = { skipped: "rate-limit-budget" };
        deferredCount++;
        return;
      }
      entry.audit = { error: err?.message ?? String(err) };
      errorCount++;
      errorLog.error("audit request failed", {
        event: "audit-error",
        file: entry.filename ?? entry.path,
        url: entry.__auditUrl,
        code: err?.code,
        error: err,
      });
      log(`[audits] WARN: ${entry.filename ?? entry.path}: ${err?.message ?? err}`);
    }
  });

  // Persist cache before writing the augmented inventory so a crash
  // mid-write doesn't lose audit results we already paid for.
  try {
    saveAuditCache({ cachePath, cache });
  } catch (err) {
    log(`[audits] WARN: failed to persist audit cache: ${err.message}`);
  }

  // ──────────────────────────────────────────────────────────────────
  // v1.10.0: page-audit pass
  //
  // Walk every entry.references[] in the inventory, collect the unique
  // set of pageUrls, score each via audit.icjia.app's /api/audit-url-page
  // endpoint (axe-core via headless Chromium on the server), attach
  // ref.pageAudit = { score, grade, violationCount, bySeverity,
  // reportUrl, reportId, reportExpiresAt, pageTitle, cached } back to
  // every reference that points at that page. Cache is URL-keyed (not
  // hash-keyed like the PDF cache) because pages change more often than
  // file contents — 14-day default TTL.
  //
  // Skip entirely with skipPages=true. Pages with audit errors or 5xx
  // get { error: "..." } so the report layer can render explicitly.
  // ──────────────────────────────────────────────────────────────────
  let pagesAuditedCount = 0;
  let pagesCachedCount = 0;
  let pagesErrorCount = 0;
  let pagesDeferredCount = 0;
  let pagesTotalUnique = 0;
  if (!skipPages) {
    const pageCache = loadAuditCache({ cachePath: pageCachePath });
    const pageUrlSet = new Set();
    for (const r of records) {
      if (!Array.isArray(r?.references)) continue;
      for (const ref of r.references) {
        const u = ref?.pageUrl;
        if (typeof u === "string" && u.length > 0) pageUrlSet.add(u);
      }
    }
    const uniquePageUrls = [...pageUrlSet];
    pagesTotalUnique = uniquePageUrls.length;

    // Partition into cache hits vs URLs we need to fetch.
    const urlsToFetch = [];
    const urlToResult = new Map();
    for (const url of uniquePageUrls) {
      const cached = pageCache[url];
      if (!force && isCacheEntryFresh(cached, { now, ttlDays: pageTtlDays })) {
        urlToResult.set(url, { ...cached, cached: true });
        pagesCachedCount++;
      } else {
        urlsToFetch.push(url);
      }
    }

    log(
      `[audits] page-audit pass: ${pagesTotalUnique} unique pageUrls (${pagesCachedCount} cached, ${urlsToFetch.length} to fetch)`,
    );

    await mapWithConcurrency(urlsToFetch, concurrency, async (pageUrl) => {
      try {
        const result = await fetchPageAuditScore({
          pageUrl,
          auditEndpoint: pageAuditEndpoint,
          bearerToken,
          force,
          fetcher: httpFetcher,
        });
        if (result === null) {
          urlToResult.set(pageUrl, { error: "server-unavailable" });
          pagesErrorCount++;
          errorLog.error("page audit unavailable (server 5xx)", {
            event: "page-audit-unavailable",
            url: pageUrl,
            reason: "server-unavailable",
          });
          return;
        }
        // v1.39.0: same rule as the PDF pass — a 200 without a numeric
        // score is an error, never a cache entry.
        if (!Number.isFinite(result.score)) {
          urlToResult.set(pageUrl, { error: "no score in response" });
          pagesErrorCount++;
          errorLog.error("page audit returned no score", {
            event: "page-audit-no-score",
            url: pageUrl,
          });
          log(`[audits] page-audit WARN: ${pageUrl}: no score in response`);
          return;
        }
        const checkedAt = new Date().toISOString();
        const stored = {
          score: result.score,
          grade: result.grade,
          violationCount: result.violationCount,
          bySeverity: result.bySeverity,
          reportUrl: result.reportUrl,
          reportId: result.reportId,
          reportExpiresAt: result.reportExpiresAt,
          pageTitle: result.pageTitle,
          audited: result.audited,
          checkedAt,
          violations: result.violations,
          incomplete: result.incomplete,
        };
        pageCache[pageUrl] = stored;
        urlToResult.set(pageUrl, { ...stored, cached: result.cached });
        pagesAuditedCount++;
      } catch (err) {
        // v1.71.0 — budget spent: leave the page unscored (no pageAudit),
        // not errored; the next run asks again.
        if (isThrottleBudgetError(err)) {
          pagesDeferredCount++;
          return;
        }
        urlToResult.set(pageUrl, { error: err?.message ?? String(err) });
        pagesErrorCount++;
        errorLog.error("page audit request failed", {
          event: "page-audit-error",
          url: pageUrl,
          code: err?.code,
          error: err,
        });
        log(`[audits] page-audit WARN: ${pageUrl}: ${err?.message ?? err}`);
      }
    });

    // Persist page cache + attach pageAudit back to every reference.
    try {
      saveAuditCache({ cachePath: pageCachePath, cache: pageCache });
    } catch (err) {
      log(`[audits] WARN: failed to persist page-audit cache: ${err.message}`);
    }
    for (const r of records) {
      if (!Array.isArray(r?.references)) continue;
      for (const ref of r.references) {
        const u = ref?.pageUrl;
        if (typeof u !== "string" || u.length === 0) continue;
        const result = urlToResult.get(u);
        if (result) ref.pageAudit = result;
      }
    }
  }

  await fs.mkdir(path.dirname(outputPath), { recursive: true });
  const ndjson = records.map((r) => JSON.stringify(r)).join("\n") + "\n";
  await fs.writeFile(outputPath, ndjson);
  log(
    `[audits] wrote ${records.length} records → ${outputPath} ` +
      // v1.39.0: the count is unconditional — the old ternary printed "0"
      // exactly when EVERYTHING was served from the local cache.
      `(documents: ${auditedCount} freshly audited, ${errorCount} errors, ${records.filter((r) => r.audit?.cached).length} from cache` +
      (deferredCount > 0 ? `, ${deferredCount} deferred (rate-limit budget)` : "") +
      `; pages: ${pagesTotalUnique} unique, ${pagesAuditedCount} freshly audited, ${pagesCachedCount} cached, ${pagesErrorCount} errors` +
      (pagesDeferredCount > 0 ? `, ${pagesDeferredCount} deferred (rate-limit budget)` : "") +
      `)`,
  );

  // Throttling is reported LAST and unconditionally when it happened, so a run
  // that spent its wall-clock waiting on 429s says so in its own output instead
  // of looking like the audit server was failing. Only present when the shared
  // retrying fetcher was used (an injected test fetcher carries no stats).
  const throttleSummary = formatThrottleSummary(httpFetcher.stats, {
    authenticated: typeof bearerToken === "string" && bearerToken.length > 0,
  });
  if (throttleSummary) log(throttleSummary);

  // Flush the structured error log for this run (local runs dir only). Failure
  // to write it must never fail the audit run — it is a diagnostic artefact.
  let errorLogResult = null;
  if (errorLogDir && runId) {
    try {
      errorLogResult = await writeErrorLog(errorLog.records, { dir: errorLogDir, runId });
      if (errorLogResult) {
        log(
          `[audits] wrote error log: ${errorLogResult.count} failure(s) → ${errorLogResult.csvPath}`,
        );
      }
    } catch (err) {
      log(`[audits] WARN: failed to write error log: ${err?.message ?? err}`);
    }
  }

  return {
    totalRecords: records.length,
    audited: auditedCount,
    errors: errorCount,
    pagesTotalUnique,
    pagesAudited: pagesAuditedCount,
    pagesCached: pagesCachedCount,
    pagesErrors: pagesErrorCount,
    deferred: deferredCount,
    pagesDeferred: pagesDeferredCount,
    throttle: httpFetcher.stats ?? null,
    errorLog: errorLogResult,
    errorRecords: errorLog.records,
  };
}
