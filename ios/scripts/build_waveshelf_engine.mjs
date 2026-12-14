import fs from "node:fs";
import path from "node:path";
import vm from "node:vm";
import { createRequire } from "node:module";
import { fileURLToPath } from "node:url";

const require = createRequire(import.meta.url);
const scriptDir = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(scriptDir, "../..");
const entryFile = path.join(scriptDir, "waveshelf_bridge_entry.ts");
const defaultOutFile = path.resolve(scriptDir, "../Relay/Resources/waveshelf-engine.js");

function printUsage() {
  console.log(`Build WaveShelf pure-JS damage/echo/gacha engine bundle for Relay iOS (JavaScriptCore).

Usage:
  WAVESHELF_SRC_DIR=/path/to/waveshelf/src node ios/scripts/build_waveshelf_engine.mjs [options]

Options:
  --waveshelf-src <dir>   Path to WaveShelf repo root or its src/ directory (env: WAVESHELF_SRC_DIR)
  --esbuild <path>        Optional path to esbuild module or directory (env: ESBUILD_PATH)
  --out <file>            Output bundle path (default: ios/Relay/Resources/waveshelf-engine.js)
  -h, --help              Show this help message

Examples:
  node ios/scripts/build_waveshelf_engine.mjs --waveshelf-src ../waveshelf/src
  WAVESHELF_SRC_DIR=../waveshelf ESBUILD_PATH=./node_modules/esbuild node ios/scripts/build_waveshelf_engine.mjs
`);
}

function parseArgs(argv) {
  const opts = {
    waveshelfSrc: process.env.WAVESHELF_SRC_DIR || "",
    esbuildPath: process.env.ESBUILD_PATH || "",
    outFile: defaultOutFile,
    help: false,
  };

  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === "-h" || arg === "--help") {
      opts.help = true;
    } else if (arg === "--waveshelf-src" && argv[i + 1]) {
      opts.waveshelfSrc = argv[++i];
    } else if (arg.startsWith("--waveshelf-src=")) {
      opts.waveshelfSrc = arg.slice("--waveshelf-src=".length);
    } else if (arg === "--esbuild" && argv[i + 1]) {
      opts.esbuildPath = argv[++i];
    } else if (arg.startsWith("--esbuild=")) {
      opts.esbuildPath = arg.slice("--esbuild=".length);
    } else if (arg === "--out" && argv[i + 1]) {
      opts.outFile = path.resolve(argv[++i]);
    } else if (arg.startsWith("--out=")) {
      opts.outFile = path.resolve(arg.slice("--out=".length));
    } else {
      throw new Error(`Unknown argument: ${arg}\nRun with --help for usage.`);
    }
  }
  return opts;
}

const MODULE_EXTENSIONS = ["", ".ts", ".tsx", ".mts", ".js", ".mjs", ".cjs"];

function resolveModuleFile(basePath) {
  for (const ext of MODULE_EXTENSIONS) {
    const fileCandidate = `${basePath}${ext}`;
    if (fs.existsSync(fileCandidate) && fs.statSync(fileCandidate).isFile()) {
      return fileCandidate;
    }
  }
  if (fs.existsSync(basePath) && fs.statSync(basePath).isDirectory()) {
    for (const indexFile of ["index.ts", "index.tsx", "index.mts", "index.js", "index.mjs"]) {
      const candidate = path.join(basePath, indexFile);
      if (fs.existsSync(candidate) && fs.statSync(candidate).isFile()) {
        return candidate;
      }
    }
  }
  return null;
}

function normalizeWaveshelfSrcDir(candidate) {
  if (!candidate) return null;
  const resolved = path.resolve(candidate);
  if (resolveModuleFile(path.join(resolved, "lib/echoScore"))) {
    return resolved;
  }
  const nestedSrc = path.join(resolved, "src");
  if (resolveModuleFile(path.join(nestedSrc, "lib/echoScore"))) {
    return nestedSrc;
  }
  return null;
}

function resolveWaveshelfSrcDir(explicitDir) {
  if (explicitDir) {
    const normalized = normalizeWaveshelfSrcDir(explicitDir);
    if (!normalized) {
      throw new Error(
        `Invalid WaveShelf source directory: "${explicitDir}".\n` +
          `Expected "<dir>/lib/echoScore.ts" or "<dir>/src/lib/echoScore.ts".\n` +
          `Pass --waveshelf-src <path> or set WAVESHELF_SRC_DIR to a valid WaveShelf checkout.`,
      );
    }
    return normalized;
  }

  const fallbacks = [
    path.resolve(repoRoot, "vendor/waveshelf/src"),
    path.resolve(repoRoot, "ios/vendor/waveshelf/src"),
    path.resolve(repoRoot, "../waveshelf/src"),
  ];
  for (const candidate of fallbacks) {
    const normalized = normalizeWaveshelfSrcDir(candidate);
    if (normalized) return normalized;
  }

  throw new Error(
    `WaveShelf source directory not found.\n` +
      `Set WAVESHELF_SRC_DIR or pass --waveshelf-src <path/to/waveshelf/src>.\n` +
      `Checked fallback locations:\n  - ${fallbacks.join("\n  - ")}`,
  );
}

async function resolveEsbuild(explicitPath, waveshelfSrcDir) {
  if (explicitPath) {
    const resolved = path.resolve(explicitPath);
    try {
      return require(resolved);
    } catch (err) {
      throw new Error(
        `Failed to load esbuild from "${resolved}" (ESBUILD_PATH / --esbuild): ${err.message}`,
      );
    }
  }

  try {
    const mod = await import("esbuild");
    return mod.default ?? mod;
  } catch {
    // Fall through to local repository / WaveShelf node_modules probes.
  }

  const waveshelfRoot = path.basename(waveshelfSrcDir) === "src"
    ? path.dirname(waveshelfSrcDir)
    : waveshelfSrcDir;
  const candidatePaths = [
    path.resolve(scriptDir, "node_modules/esbuild"),
    path.resolve(repoRoot, "node_modules/esbuild"),
    path.resolve(repoRoot, "server/node_modules/esbuild"),
    path.join(waveshelfRoot, "node_modules/esbuild"),
  ];
  for (const candidate of candidatePaths) {
    if (!fs.existsSync(candidate)) continue;
    try {
      return require(candidate);
    } catch {
      // Keep probing.
    }
  }

  throw new Error(
    `Unable to resolve "esbuild".\n` +
      `Install it (e.g. "npm install --no-save esbuild") or specify ESBUILD_PATH / --esbuild <path>.`,
  );
}

function createWaveshelfAliasPlugin(waveshelfSrcDir) {
  return {
    name: "waveshelf-src-alias",
    setup(build) {
      build.onResolve({ filter: /^@waveshelf\/(.+)$/ }, (args) => {
        const subpath = args.path.slice("@waveshelf/".length);
        const target = path.join(waveshelfSrcDir, subpath);
        const resolved = resolveModuleFile(target);
        if (!resolved) {
          return {
            errors: [
              {
                text: `Cannot resolve "${args.path}" inside WAVESHELF_SRC_DIR="${waveshelfSrcDir}" (expected ${target}.{ts,tsx,js})`,
              },
            ],
          };
        }
        return { path: resolved };
      });
    },
  };
}

async function main() {
  const opts = parseArgs(process.argv.slice(2));
  if (opts.help) {
    printUsage();
    return;
  }

  const waveshelfSrcDir = resolveWaveshelfSrcDir(opts.waveshelfSrc);
  const esbuild = await resolveEsbuild(opts.esbuildPath, waveshelfSrcDir);

  const outFile = opts.outFile;
  const outDir = path.dirname(outFile);
  fs.mkdirSync(outDir, { recursive: true });

  await esbuild.build({
    entryPoints: [entryFile],
    bundle: true,
    format: "iife",
    target: "es2020",
    platform: "neutral",
    mainFields: ["module", "main"],
    minify: true,
    outfile: outFile,
    charset: "utf8",
    logLevel: "info",
    plugins: [createWaveshelfAliasPlugin(waveshelfSrcDir)],
  });

  const bundleCode = fs.readFileSync(outFile, "utf8");
  const context = vm.createContext({
    console,
    Math,
    JSON,
    Object,
    Array,
    Number,
    String,
    Boolean,
    Date,
    RegExp,
    Error,
    Map,
    Set,
    WeakMap,
    Float64Array,
  });
  vm.runInContext(bundleCode, context);

  const engine = context.WaveShelfEngine;
  if (!engine) {
    throw new Error("WaveShelfEngine global not initialized");
  }

  const presets = JSON.parse(engine.listTeamPresetsJSON());
  const plan = JSON.parse(
    engine.calculateGachaPlanJSON(
      JSON.stringify({
        charPity: 54,
        charGuaranteed: true,
        targetCharCopies: 1,
        weaponPity: 22,
        targetWeaponCopies: 1,
        astrite: 14800,
        radiantTide: 18,
        forgingTide: 0,
        coralPulls: 0,
        coralDirectChains: 0,
      }),
    ),
  );
  const weapons = JSON.parse(engine.listCompatibleWeaponsJSON(2));
  const weights = JSON.parse(engine.getEchoScoreWeightTableJSON(1210, "热熔"));

  console.log(
    JSON.stringify(
      {
        outFile,
        waveshelfSrcDir,
        bytes: Buffer.byteLength(bundleCode, "utf8"),
        version: engine.version(),
        presetsCount: presets.length,
        firstPreset: presets[0]?.id,
        gachaProbPct: Math.round(plan.successProbability * 1000) / 10,
        swordWeaponsCount: weapons.length,
        weightRowsCount: weights.rows?.length,
      },
      null,
      2,
    ),
  );
}

main().catch((err) => {
  console.error(`[build_waveshelf_engine] ${err?.message || err}`);
  process.exitCode = 1;
});
