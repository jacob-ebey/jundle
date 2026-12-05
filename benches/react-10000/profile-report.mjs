// Shared formatting for `jundle-profile core|host key=value`
// lines emitted by the native core and JS host under
// JUNDLE_PROFILE=1. Used by profile.mjs and run.mjs so the two
// scripts cannot drift apart.
//
// Two timing classes are reported separately because adding or
// directly comparing them is misleading:
// - wall phases: main-thread elapsed time for a phase (the
//   phase may fan out to workers internally);
// - cumulative work: call time summed across every thread.
// For cumulative work, total/threads is the average busy time
// per configured thread and total/count is the average call
// cost. Counters count attempted operations, including failed
// opens/stats: a failed attempt is still a syscall.

const WALL_PHASES = [
  "core.graph_load",
  "core.shake",
  "core.emit",
  "core.assign_names",
  "core.chunk",
  "core.validate",
  "core.facades",
  "core.manifest_modules",
  "core.manifest_json",
  "core.config",
  "host.config",
  "host.spawn",
];

const CUMULATIVE_WORK = [
  "core.file_load",
  "core.resolve",
  "core.parse",
  "core.semantic",
  "core.codegen",
  "core.source_maps",
  "core.define",
  "core.jsx",
  "core.cjs",
  "core.strip_types",
  "core.file_write",
  "core.rpc_plugin",
  "host.rpc_P",
];

const LABELS = {
  "host.rpc_P": "host.plugin_rpc",
};

export function parseProfile(stderr) {
  const metrics = new Map();
  for (const line of stderr.split("\n")) {
    if (!line.startsWith("jundle-profile ")) continue;
    const [, scope, ...pairs] = line.split(" ");
    for (const pair of pairs) {
      const eq = pair.indexOf("=");
      if (eq > 0) {
        metrics.set(`${scope}.${pair.slice(0, eq)}`, Number(pair.slice(eq + 1)));
      }
    }
  }
  return metrics;
}

function formatBytes(bytes) {
  if (!Number.isFinite(bytes)) return "-";
  const units = ["B", "KiB", "MiB", "GiB"];
  let value = bytes;
  let unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  return `${value.toFixed(unit === 0 ? 0 : 2)}${units[unit]}`;
}

function formatCount(value) {
  return Number.isFinite(value) ? Math.round(value).toLocaleString("en-US") : "-";
}

function perModule(value, modules) {
  return modules > 0 && Number.isFinite(value)
    ? `${(value / modules).toFixed(2)}/module`
    : "-/module";
}

export function printPhaseProfile(stderr, wallMs, medianMs) {
  const metrics = parseProfile(stderr);
  if (metrics.size === 0) {
    console.log(`\nphase profile: no jundle-profile lines in build output:\n${stderr}`);
    return;
  }

  const get = (key) => metrics.get(key);
  const modules = get("core.modules") ?? 0;
  const chunks = get("core.chunks") ?? 0;
  const threads = Math.max(1, get("core.threads") ?? 1);
  const cpus = get("core.cpus") ?? 0;
  const coreMs = get("core.core_total_ms") ?? wallMs;
  const hostMs = get("host.total_ms");
  const coreUserMs = get("core.user_ms");
  const coreSystemMs = get("core.system_ms");
  const coreCpuMs =
    coreUserMs !== undefined && coreSystemMs !== undefined
      ? coreUserMs + coreSystemMs
      : undefined;
  const busyCores = coreCpuMs !== undefined && coreMs > 0 ? coreCpuMs / coreMs : undefined;

  console.log(`\nphase profile (one JUNDLE_PROFILE=1 build, wall ${wallMs.toFixed(1)}ms):`);
  const openConcurrency = get("core.open_concurrency");
  console.log(
    `  modules=${formatCount(modules)} chunks=${formatCount(chunks)} ` +
      `threads=${threads} cpus=${cpus || "-"} ` +
      (openConcurrency !== undefined
        ? `open-concurrency=${openConcurrency === 0 ? "unlimited" : openConcurrency} `
        : "") +
      `core-modules/sec=${modules > 0 ? formatCount(modules / (wallMs / 1000)) : "-"}` +
      (medianMs && modules > 0
        ? ` median-modules/sec=${formatCount(modules / (medianMs / 1000))}`
        : ""),
  );
  console.log(
    `  wall: core=${coreMs.toFixed(1)}ms` +
      (hostMs !== undefined ? ` host=${hostMs.toFixed(1)}ms` : "") +
      ` process=${wallMs.toFixed(1)}ms`,
  );
  if (coreCpuMs !== undefined) {
    const systemShare = coreCpuMs > 0 ? (coreSystemMs / coreCpuMs) * 100 : 0;
    console.log(
      `  core CPU: user=${coreUserMs.toFixed(1)}ms system=${coreSystemMs.toFixed(1)}ms ` +
        `total=${coreCpuMs.toFixed(1)}ms busy-cores=${busyCores.toFixed(2)} ` +
        `system-share=${systemShare.toFixed(1)}%` +
        (get("core.max_rss_bytes") !== undefined
          ? ` max-rss=${formatBytes(get("core.max_rss_bytes"))}`
          : ""),
    );
  }
  if (get("core.bump_requested_bytes") !== undefined) {
    console.log(
      `  bump arena: requested=${formatBytes(get("core.bump_requested_bytes"))} ` +
        `alloc-calls=${formatCount(get("core.bump_alloc_calls"))} ` +
        `reserved=${formatBytes(get("core.bump_reserved_bytes"))} ` +
        `chunks=${formatCount(get("core.bump_chunks"))}` +
        (modules > 0
          ? ` requested/module=${formatBytes(get("core.bump_requested_bytes") / modules)}`
          : ""),
    );
  }
  if (get("host.user_ms") !== undefined || get("host.system_ms") !== undefined) {
    console.log(
      `  host CPU: user=${(get("host.user_ms") ?? 0).toFixed(1)}ms ` +
        `system=${(get("host.system_ms") ?? 0).toFixed(1)}ms (JS host only)`,
    );
  }

  const wallRows = WALL_PHASES.map((base) => ({
    label: LABELS[base] ?? base,
    ms: get(`${base}_ms`),
    count: get(`${base}_count`),
    bytes: get(`${base}_bytes`),
  }))
    .filter((row) => row.ms !== undefined && row.ms >= 0.05)
    .sort((a, b) => b.ms - a.ms);
  if (wallRows.length > 0) {
    console.log("\n  wall phases (main-thread elapsed; % of core wall):");
    for (const row of wallRows) {
      const extras = [
        coreMs > 0 ? `${((row.ms / coreMs) * 100).toFixed(1)}%` : null,
        row.count !== undefined ? `count=${formatCount(row.count)}` : null,
        row.bytes !== undefined ? `bytes=${formatBytes(row.bytes)}` : null,
      ]
        .filter(Boolean)
        .join(" ");
      console.log(
        `    ${row.label.padEnd(28)} ${row.ms.toFixed(1).padStart(8)}ms  ${extras}`,
      );
    }
  }

  const workRows = CUMULATIVE_WORK.map((base) => ({
    label: LABELS[base] ?? base,
    ms: get(`${base}_ms`),
    count: get(`${base}_count`),
    bytes: get(`${base}_bytes`),
  }))
    .filter((row) => row.ms !== undefined && row.ms >= 0.05)
    .sort((a, b) => b.ms - a.ms);
  if (workRows.length > 0) {
    console.log(
      "\n  cumulative work (summed across threads; avg/thread uses configured threads):",
    );
    for (const row of workRows) {
      const extras = [
        `${(row.ms / threads).toFixed(1)}ms/thread`,
        row.count !== undefined ? `count=${formatCount(row.count)}` : null,
        row.count > 0 ? `${((row.ms * 1000) / row.count).toFixed(1)}us/call` : null,
        row.bytes !== undefined ? `bytes=${formatBytes(row.bytes)}` : null,
        row.bytes !== undefined && row.count > 0
          ? `avg=${formatBytes(row.bytes / row.count)}/call`
          : null,
      ]
        .filter(Boolean)
        .join(" ");
      console.log(
        `    ${row.label.padEnd(28)} ${row.ms.toFixed(1).padStart(8)} thread-ms  ${extras}`,
      );
    }
  }

  const fileLoadMs = get("core.file_load_ms");
  const fileLoadParts = [
    ["dir_cache", "dir-cache (wait+lookup)"],
    ["open_wait", "open-wait (semaphore)"],
    ["open", "open (openat syscall)"],
    ["read", "read"],
    ["close", "close"],
    ["alloc", "alloc"],
    ["utf8", "utf8"],
  ].map(([part, label]) => ({
    label,
    ms: get(`core.file_load_${part}_ms`),
    count: get(`core.file_load_${part}_count`),
  }));
  if (
    fileLoadMs !== undefined &&
    fileLoadParts.some((part) => part.ms !== undefined)
  ) {
    const attributedMs = fileLoadParts.reduce(
      (sum, part) => sum + (part.ms ?? 0),
      0,
    );
    const residualMs = Math.max(0, fileLoadMs - attributedMs);
    console.log(
      "\n  file_load breakdown (cumulative thread-ms; disjoint submetrics):",
    );
    for (const part of fileLoadParts) {
      if (part.ms === undefined) continue;
      const extras = [
        fileLoadMs > 0 ? `${((part.ms / fileLoadMs) * 100).toFixed(1)}%` : null,
        part.count !== undefined ? `count=${formatCount(part.count)}` : null,
        part.count > 0 ? `${((part.ms * 1000) / part.count).toFixed(1)}us/call` : null,
      ]
        .filter(Boolean)
        .join(" ");
      console.log(
        `    ${part.label.padEnd(28)} ${part.ms.toFixed(1).padStart(8)} thread-ms  ${extras}`,
      );
    }
    console.log(
      `    ${"residual/other".padEnd(28)} ${residualMs.toFixed(1).padStart(8)} thread-ms  ` +
        (fileLoadMs > 0
          ? `${((residualMs / fileLoadMs) * 100).toFixed(1)}%`
          : ""),
    );
  }

  // Minify subphases (src/profile.zig): minify_root is
  // per-chunk wall time inside assign_names, with prep /
  // entries / sort / alloc inside it; nested, compress, and
  // css are cumulative thread-ms (inside emit, except css).
  // candidate_probes is the manglers' scaling counter: it
  // should stay near-linear in bindings, so probes/module
  // is the number to watch after a mangling change.
  const minifyRootMs = get("core.minify_root_ms");
  const minifyRootParts = [
    ["minify_root_prep", "  root prep (parallel)"],
    ["minify_root_entries", "  root entries"],
    ["minify_root_sort", "  root sort"],
    ["minify_root_alloc", "  root alloc"],
  ].map(([part, label]) => ({
    label,
    ms: get(`core.${part}_ms`),
  }));
  const minifyWork = [
    ["minify_nested", "nested mangling"],
    ["minify_compress", "compress"],
    ["minify_css", "css minify"],
  ].map(([part, label]) => ({
    label,
    ms: get(`core.${part}_ms`),
    count: get(`core.${part}_count`),
  }));
  const candidateProbes = get("core.minify_candidate_probes_count");
  if (
    (minifyRootMs ?? 0) >= 0.05 ||
    minifyWork.some((part) => (part.ms ?? 0) >= 0.05) ||
    (candidateProbes ?? 0) > 0
  ) {
    console.log("\n  minify breakdown:");
    if (minifyRootMs !== undefined) {
      const assignNamesMs = get("core.assign_names_ms");
      console.log(
        `    ${"root (wall, in assign_names)".padEnd(28)} ` +
          `${minifyRootMs.toFixed(1).padStart(8)}ms  ` +
          (assignNamesMs > 0
            ? `${((minifyRootMs / assignNamesMs) * 100).toFixed(1)}% of assign_names`
            : ""),
      );
      for (const part of minifyRootParts) {
        if (part.ms === undefined) continue;
        console.log(
          `    ${part.label.padEnd(28)} ${part.ms.toFixed(1).padStart(8)}ms  ` +
            (minifyRootMs > 0
              ? `${((part.ms / minifyRootMs) * 100).toFixed(1)}% of root`
              : ""),
        );
      }
    }
    for (const part of minifyWork) {
      if (part.ms === undefined || part.ms < 0.05) continue;
      const extras = [
        `${(part.ms / threads).toFixed(1)}ms/thread`,
        part.count !== undefined ? `count=${formatCount(part.count)}` : null,
      ]
        .filter(Boolean)
        .join(" ");
      console.log(
        `    ${part.label.padEnd(28)} ${part.ms.toFixed(1).padStart(8)} thread-ms  ${extras}`,
      );
    }
    if (candidateProbes !== undefined) {
      console.log(
        `    candidate-probes=${formatCount(candidateProbes)} ` +
          `(${perModule(candidateProbes, modules)})`,
      );
    }
  }

  const counter = (name) => get(`core.${name}_count`);
  const fileOpen = counter("file_open");
  const fileRead = counter("file_read");
  const fileClose = counter("file_close");
  const dirOpen = counter("dir_open");
  const dirOpenRoot = counter("dir_open_root");
  const dirOpenShared = counter("dir_open_shared");
  const dirOpenLoad = counter("dir_open_load");
  const dirOpenListing = counter("dir_open_listing");
  const dirCacheLoadTlsHit = counter("dir_cache_load_tls_hit");
  const dirCacheLoadSharedHit = counter("dir_cache_load_shared_hit");
  const dirCacheLoadSharedMiss = counter("dir_cache_load_shared_miss");
  const dirCacheLoadBypass = counter("dir_cache_load_bypass");
  const dirCacheSharedHit = counter("dir_cache_shared_hit");
  const dirCacheSharedMiss = counter("dir_cache_shared_miss");
  const dirCacheSharedBypass = counter("dir_cache_shared_bypass");
  const dirOpenSharedDuplicate = counter("dir_open_shared_duplicate");
  const dirOpenLoadDuplicate = counter("dir_open_load_duplicate");
  const dirOpenSharedUncached = counter("dir_open_shared_uncached");
  const dirOpenLoadUncached = counter("dir_open_load_uncached");
  const dirListingCacheHit = counter("dir_listing_cache_hit");
  const dirListingCacheMiss = counter("dir_listing_cache_miss");
  const dirListingCacheWait = counter("dir_listing_cache_wait");
  const dirListingUncached = counter("dir_listing_uncached");
  const dirClose = counter("dir_close");
  const dirListing = counter("dir_listing");
  const stat = counter("stat");
  const realpath = counter("realpath");
  const writeOpen = counter("file_write_open");
  const writeCall = counter("file_write_call");
  const writeClose = counter("file_write_close");
  const resolveHit = counter("resolve_cache_hit");
  const resolveMiss = counter("resolve_cache_miss");
  const resolveBypass = counter("resolve_cache_bypass");
  const hasCounters = [
    fileOpen,
    dirOpen,
    dirOpenRoot,
    dirListingCacheHit,
    dirListingUncached,
    stat,
    realpath,
    resolveHit,
    resolveMiss,
    resolveBypass,
  ].some((value) => value !== undefined);

  if (hasCounters) {
    console.log("\n  I/O + resolve counters (attempted operations, failures included):");
    if (fileOpen !== undefined) {
      const countedFileOps = (fileOpen ?? 0) + (fileRead ?? 0) + (fileClose ?? 0);
      console.log(
        `    file open/read/close=${formatCount(fileOpen)}/${formatCount(fileRead)}/` +
          `${formatCount(fileClose)} (${perModule(countedFileOps, modules)} counted ops` +
          (fileOpen > 0 ? `, ${((fileRead ?? 0) / fileOpen).toFixed(2)} reads/open` : "") +
          `, loaded=${formatBytes(get("core.file_load_bytes"))})`,
      );
    }
    if (dirOpen !== undefined || stat !== undefined || realpath !== undefined) {
      console.log(
        `    dir open/close=${formatCount(dirOpen)}/${formatCount(dirClose)} ` +
          `listings=${formatCount(dirListing)} stat=${formatCount(stat)} ` +
          `realpath=${formatCount(realpath)} ` +
          `(${perModule((dirOpen ?? 0) + (stat ?? 0) + (realpath ?? 0), modules)} dir/stat/realpath ops)`,
      );
    }
    if (
      [
        dirOpenRoot,
        dirOpenShared,
        dirOpenLoad,
        dirOpenListing,
      ].some((value) => value !== undefined)
    ) {
      const accounted =
        (dirOpenRoot ?? 0) +
        (dirOpenShared ?? 0) +
        (dirOpenLoad ?? 0) +
        (dirOpenListing ?? 0);
      console.log(
        `    dir open by site: root=${formatCount(dirOpenRoot)} ` +
          `shared-handle=${formatCount(dirOpenShared)} ` +
          `module-load=${formatCount(dirOpenLoad)} ` +
          `listing=${formatCount(dirOpenListing)}` +
          (dirOpen !== undefined
            ? ` (accounted ${formatCount(accounted)}/${formatCount(dirOpen)})`
            : ""),
      );
      console.log(
        `    dir cache: load tls-hit=${formatCount(dirCacheLoadTlsHit)} ` +
          `shared-hit=${formatCount(dirCacheLoadSharedHit)} ` +
          `shared-miss=${formatCount(dirCacheLoadSharedMiss)} ` +
          `bypass=${formatCount(dirCacheLoadBypass)}; ` +
          `shared-handle hit=${formatCount(dirCacheSharedHit)} ` +
          `miss=${formatCount(dirCacheSharedMiss)} ` +
          `bypass=${formatCount(dirCacheSharedBypass)}`,
      );
      console.log(
        `    dir open outcomes: duplicate shared/load=` +
          `${formatCount(dirOpenSharedDuplicate)}/${formatCount(dirOpenLoadDuplicate)} ` +
          `uncached shared/load=` +
          `${formatCount(dirOpenSharedUncached)}/${formatCount(dirOpenLoadUncached)}`,
      );
    }
    if (
      [
        dirListingCacheHit,
        dirListingCacheMiss,
        dirListingCacheWait,
        dirListingUncached,
      ].some((value) => value !== undefined)
    ) {
      console.log(
        `    dir listing cache: hit=${formatCount(dirListingCacheHit)} ` +
          `miss=${formatCount(dirListingCacheMiss)} ` +
          `wait=${formatCount(dirListingCacheWait)} ` +
          `uncached=${formatCount(dirListingUncached)} ` +
          `(listings read=${formatCount(dirListing)})`,
      );
    }
    if (writeOpen !== undefined) {
      console.log(
        `    write open/call/close=${formatCount(writeOpen)}/${formatCount(writeCall)}/` +
          `${formatCount(writeClose)} written=${formatBytes(get("core.file_write_bytes"))}`,
      );
    }
    if (resolveHit !== undefined || resolveMiss !== undefined || resolveBypass !== undefined) {
      const hits = resolveHit ?? 0;
      const misses = resolveMiss ?? 0;
      const bypasses = resolveBypass ?? 0;
      const cached = hits + misses;
      console.log(
        `    resolve cache hit/miss/bypass=${formatCount(hits)}/${formatCount(misses)}/` +
          `${formatCount(bypasses)}` +
          (cached > 0 ? ` hit-rate=${((hits / cached) * 100).toFixed(1)}%` : "") +
          ` native-resolve-calls=${formatCount(get("core.resolve_count"))} ` +
          `(${perModule(hits + misses + bypasses, modules)} resolve requests)`,
      );
    }
  }

  const hints = [];
  if (cpus > 0 && threads > cpus) {
    hints.push(
      `threads (${threads}) exceed CPUs (${cpus}); compare JUNDLE_THREADS=${cpus} for oversubscription.`,
    );
  }
  if (busyCores !== undefined) {
    hints.push(
      `average busy cores=${busyCores.toFixed(2)} of ${threads} configured threads ` +
        `(${((busyCores / threads) * 100).toFixed(0)}% thread utilization).`,
    );
    if (threads > 1 && busyCores < threads * 0.5) {
      hints.push(
        "low thread utilization suggests a serial phase, I/O wait, or lock contention; " +
          "compare JUNDLE_THREADS=1,2,4,8 to find the scaling knee.",
      );
    }
  } else if (threads > 1) {
    hints.push(
      "core user/system time unavailable on this platform; compare JUNDLE_THREADS=1,2,4,8 for scaling.",
    );
  }
  if (coreCpuMs !== undefined && coreCpuMs > 0 && coreSystemMs / coreCpuMs >= 0.35) {
    hints.push(
      "system CPU is at least 35% of core CPU; inspect counted operations/module before optimizing user code.",
    );
  }
  const graphLoadMs = get("core.graph_load_ms");
  if (graphLoadMs !== undefined && coreMs > 0 && graphLoadMs / coreMs >= 0.5) {
    hints.push(
      "graph_load is at least half of core wall; discovery, file I/O, and resolution dominate.",
    );
  }
  if (hints.length > 0) {
    console.log("\n  scaling hints:");
    for (const hint of hints) console.log(`    - ${hint}`);
  }
}
