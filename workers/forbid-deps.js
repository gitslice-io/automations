// First-party reusable automation: //gitslice/automations/forbid-deps
//
// Fast, zero-container dependency boundary gate running in a V8 Worker.
// Inspects changed source files and manifests (Go, TypeScript/JavaScript,
// Python, Rust, go.mod, package.json, Cargo.toml, pyproject.toml) via
// gs.files.read and reports exact file+line violations through gs.checks
// annotations or gs.fail.

const MAX_ANNOTATIONS = 200;
const MAX_SAFE_SUBREQUESTS = 44;
const DEFAULT_MAX_FILES = 36;
const MAX_MANIFEST_ANCESTORS = 6;

const SUPPORTED_EXTS = new Set([
  ".go",
  ".ts",
  ".tsx",
  ".mts",
  ".cts",
  ".js",
  ".jsx",
  ".mjs",
  ".cjs",
  ".py",
  ".rs",
]);

const SUPPORTED_BASENAMES = new Set(["go.mod", "package.json", "Cargo.toml", "pyproject.toml"]);

function isTrue(val, fallback = false) {
  if (val === undefined || val === null || val === "") return fallback;
  if (typeof val === "boolean") return val;
  return String(val).trim().toLowerCase() === "true";
}

function splitList(raw) {
  if (Array.isArray(raw)) {
    return raw.map((x) => String(x ?? "").trim()).filter(Boolean);
  }
  const text = String(raw ?? "").trim();
  if (!text) return [];
  const out = [];
  for (const line of text.split(/\r?\n/)) {
    const trimmed = line.trim();
    if (!trimmed || trimmed.startsWith("#")) continue;
    for (const part of trimmed.split(",")) {
      const item = part.trim();
      if (item) out.push(item);
    }
  }
  return out;
}

export function cleanPath(p) {
  const raw = String(p ?? "").replace(/\\/g, "/").trim();
  if (!raw) return "";
  const absolute = raw.startsWith("/");
  const parts = [];
  for (const seg of raw.split("/")) {
    if (!seg || seg === ".") continue;
    if (seg === "..") {
      if (parts.length > 0 && parts[parts.length - 1] !== "..") {
        parts.pop();
      } else if (!absolute) {
        parts.push("..");
      }
    } else {
      parts.push(seg);
    }
  }
  if (absolute) return "/" + parts.join("/");
  return parts.join("/") || ".";
}

function dirname(p) {
  const cleaned = cleanPath(p);
  const idx = cleaned.lastIndexOf("/");
  if (idx < 0) return ".";
  if (idx === 0) return "/";
  return cleaned.slice(0, idx);
}

function basename(p) {
  const cleaned = cleanPath(p);
  const idx = cleaned.lastIndexOf("/");
  return idx < 0 ? cleaned : cleaned.slice(idx + 1);
}

function extname(p) {
  const base = basename(p);
  const idx = base.lastIndexOf(".");
  if (idx <= 0) return "";
  return base.slice(idx).toLowerCase();
}

export function isSupportedFile(filePath) {
  return SUPPORTED_BASENAMES.has(basename(filePath)) || SUPPORTED_EXTS.has(extname(filePath));
}

export function isTestFile(filePath) {
  const p = cleanPath(filePath);
  const base = basename(p).toLowerCase();
  if (base.endsWith("_test.go") || base.endsWith("_test.py") || base.startsWith("test_") && base.endsWith(".py")) {
    return true;
  }
  if (/\.(test|spec)\.[cm]?[jt]sx?$/.test(base)) {
    return true;
  }
  if (base.endsWith("_test.rs")) {
    return true;
  }
  if (/(^|\/)(__tests__|tests|testdata)\//.test(p)) {
    return true;
  }
  return false;
}

function expandBraces(pattern) {
  const match = /\{([^{}]+)\}/.exec(pattern);
  if (!match) return [pattern];
  const prefix = pattern.slice(0, match.index);
  const suffix = pattern.slice(match.index + match[0].length);
  const out = [];
  for (const alt of match[1].split(",")) {
    for (const expanded of expandBraces(prefix + alt + suffix)) {
      out.push(expanded);
    }
  }
  return out;
}

function globToRegExp(glob) {
  let re = "^";
  for (let i = 0; i < glob.length; i++) {
    const ch = glob[i];
    if (ch === "*") {
      if (glob[i + 1] === "*") {
        if (glob[i + 2] === "/") {
          re += "(?:.*/)?";
          i += 2;
        } else {
          re += ".*";
          i += 1;
        }
      } else {
        re += "[^/]*";
      }
    } else if (ch === "?") {
      re += "[^/]";
    } else if (/[.+^$()|[\]\\]/.test(ch)) {
      re += "\\" + ch;
    } else {
      re += ch;
    }
  }
  re += "$";
  return new RegExp(re);
}

export function normalizePattern(pattern, baseFolder) {
  let pat = String(pattern ?? "").replace(/\\/g, "/").trim();
  if (!pat) return "";
  if (pat.startsWith("./")) pat = pat.slice(2);
  if (pat.startsWith("//")) pat = "/" + pat.replace(/^\/+/, "");
  if (!pat.startsWith("/") && baseFolder) {
    const base = cleanPath(baseFolder).replace(/\/$/, "");
    if (pat.startsWith("../")) {
      pat = cleanPath(base + "/" + pat);
    } else {
      pat = base + "/" + pat;
    }
  }
  return pat;
}

export function matchGlob(pattern, filePath, baseFolder = "") {
  const normFile = cleanPath(filePath);
  const normPat = normalizePattern(pattern, baseFolder);
  if (!normPat) return false;
  for (const expanded of expandBraces(normPat)) {
    const cleanExpanded = expanded.replace(/\/+$/, "");
    if (globToRegExp(cleanExpanded).test(normFile)) return true;
    // Allow a bare directory prefix (no wildcards) to match files underneath it.
    if (!/[*?[\]]/.test(cleanExpanded) && pathHasPrefix(normFile, cleanExpanded)) {
      return true;
    }
  }
  return false;
}

export function pathHasPrefix(target, prefix) {
  const t = cleanPath(target).replace(/\/+$/, "");
  const p = cleanPath(prefix).replace(/\/+$/, "");
  if (!p) return false;
  if (p === "/") return t.startsWith("/");
  return t === p || t.startsWith(p + "/");
}

function moduleHasPrefix(spec, prefix) {
  const s = String(spec ?? "").trim().replace(/\/+$/, "");
  const p = String(prefix ?? "").trim().replace(/\/+$/, "");
  if (!s || !p) return false;
  if (s === p) return true;
  if (s.startsWith(p + "/")) return true;
  // Support dotted (Python) and :: (Rust) namespaces.
  if (s.startsWith(p + ".") || s.startsWith(p + "::")) return true;
  return false;
}

export function parseRules(inputs = {}, baseFolder = "") {
  const rules = [];
  const rawJson = String(inputs.rules_json ?? "").trim();
  if (rawJson) {
    let parsed;
    try {
      parsed = JSON.parse(rawJson);
    } catch (err) {
      throw new Error(`rules_json is not valid JSON: ${err.message}`);
    }
    if (!Array.isArray(parsed) || parsed.length === 0) {
      throw new Error("rules_json must be a non-empty JSON array of rule objects");
    }
    for (let i = 0; i < parsed.length; i++) {
      const r = parsed[i];
      if (!r || typeof r !== "object") {
        throw new Error(`rules_json[${i}] must be an object`);
      }
      const forbid = splitList(r.forbid);
      if (forbid.length === 0) {
        throw new Error(`rules_json[${i}] must define at least one forbid target`);
      }
      rules.push({
        name: String(r.name ?? `rule-${i + 1}`).trim() || `rule-${i + 1}`,
        from: splitList(r.from),
        forbid,
        allow: splitList(r.allow),
        reason: String(r.reason ?? inputs.reason ?? "").trim(),
        baseFolder,
      });
    }
  }

  const topForbid = splitList(inputs.forbid);
  if (topForbid.length > 0) {
    rules.push({
      name: String(inputs.check_name ?? "forbid-deps").trim() || "forbid-deps",
      from: splitList(inputs.from),
      forbid: topForbid,
      allow: splitList(inputs.allow),
      reason: String(inputs.reason ?? "").trim(),
      baseFolder,
    });
  }

  if (rules.length === 0) {
    throw new Error("forbid-deps requires either `forbid` or `rules_json` input");
  }
  return rules;
}

function lineNumberAt(text, index) {
  let line = 1;
  for (let i = 0; i < index; i++) {
    if (text.charCodeAt(i) === 10) line++;
  }
  return line;
}

// Replaces C-style // and /* */ comments with spaces while preserving newlines
// and leaving string literals intact.
function stripCStyleComments(src, { backtickStrings = false } = {}) {
  const out = [];
  let i = 0;
  const n = src.length;
  while (i < n) {
    const ch = src[i];
    const next = src[i + 1];
    // Line comment
    if (ch === "/" && next === "/") {
      out.push("  ");
      i += 2;
      while (i < n && src[i] !== "\n") {
        out.push(" ");
        i++;
      }
      continue;
    }
    // Block comment
    if (ch === "/" && next === "*") {
      out.push("  ");
      i += 2;
      while (i < n) {
        if (src[i] === "*" && src[i + 1] === "/") {
          out.push("  ");
          i += 2;
          break;
        }
        out.push(src[i] === "\n" ? "\n" : " ");
        i++;
      }
      continue;
    }
    // Double or single quoted string literal
    if (ch === '"' || ch === "'") {
      const quote = ch;
      out.push(ch);
      i++;
      while (i < n) {
        const c = src[i];
        out.push(c);
        i++;
        if (c === "\\" && i < n) {
          out.push(src[i]);
          i++;
          continue;
        }
        if (c === quote || c === "\n") break;
      }
      continue;
    }
    // Backtick raw string (Go raw string or JS template literal)
    if (backtickStrings && ch === "`") {
      out.push(ch);
      i++;
      while (i < n) {
        const c = src[i];
        out.push(c);
        i++;
        if (c === "`") break;
      }
      continue;
    }
    out.push(ch);
    i++;
  }
  return out.join("");
}

function extractGoDependencies(content) {
  const cleaned = stripCStyleComments(content, { backtickStrings: true });
  const deps = [];
  const blockRe = /(?:^|[;\n])\s*import\s*\(([\s\S]*?)\)/g;
  const matchedBlockRanges = [];
  let m;
  while ((m = blockRe.exec(cleaned)) !== null) {
    const blockStart = m.index + m[0].indexOf("(") + 1;
    matchedBlockRanges.push([m.index, m.index + m[0].length]);
    const specRe = /"([^"\n]+)"/g;
    let sm;
    while ((sm = specRe.exec(m[1])) !== null) {
      deps.push({
        spec: sm[1].trim(),
        line: lineNumberAt(cleaned, blockStart + sm.index),
        kind: "go-import",
      });
    }
  }
  const singleRe = /(?:^|[;\n])\s*import\s+(?:[A-Za-z0-9_.]+\s+)?"([^"\n]+)"/g;
  while ((m = singleRe.exec(cleaned)) !== null) {
    const insideBlock = matchedBlockRanges.some(([s, e]) => m.index >= s && m.index < e);
    if (insideBlock) continue;
    deps.push({
      spec: m[1].trim(),
      line: lineNumberAt(cleaned, m.index + m[0].indexOf('"')),
      kind: "go-import",
    });
  }
  return deps;
}

function extractGoModDependencies(filePath, content) {
  const dir = dirname(filePath);
  const deps = [];
  const lines = content.split(/\r?\n/);
  let inRequire = false;
  let inReplace = false;
  for (let i = 0; i < lines.length; i++) {
    const lineNo = i + 1;
    const raw = lines[i].replace(/\/\/.*$/, "").trim();
    if (!raw) continue;
    if (/^require\s*\($/.test(raw)) {
      inRequire = true;
      continue;
    }
    if (/^replace\s*\($/.test(raw)) {
      inReplace = true;
      continue;
    }
    if (raw === ")") {
      inRequire = false;
      inReplace = false;
      continue;
    }
    const reqLine = inRequire ? raw : raw.startsWith("require ") ? raw.slice("require ".length).trim() : "";
    if (reqLine) {
      const mod = reqLine.split(/\s+/)[0];
      if (mod && mod !== "(") {
        deps.push({ spec: mod, line: lineNo, kind: "go.mod-require" });
      }
      continue;
    }
    const repLine = inReplace ? raw : raw.startsWith("replace ") ? raw.slice("replace ".length).trim() : "";
    if (repLine && repLine.includes("=>")) {
      const [lhs, rhs] = repLine.split("=>").map((s) => s.trim());
      const lhsMod = lhs.split(/\s+/)[0];
      const rhsTarget = rhs.split(/\s+/)[0];
      if (lhsMod) {
        deps.push({ spec: lhsMod, line: lineNo, kind: "go.mod-replace" });
      }
      if (rhsTarget) {
        const dep = { spec: rhsTarget, line: lineNo, kind: "go.mod-replace" };
        if (rhsTarget.startsWith(".") || rhsTarget.startsWith("/")) {
          dep.resolvedPath = rhsTarget.startsWith("/") ? cleanPath(rhsTarget) : cleanPath(dir + "/" + rhsTarget);
        }
        deps.push(dep);
      }
    }
  }
  return deps;
}

function resolveRelativeImport(filePath, spec) {
  if (!spec.startsWith("./") && !spec.startsWith("../") && spec !== "." && spec !== "..") {
    return undefined;
  }
  return cleanPath(dirname(filePath) + "/" + spec);
}

function extractJSDependencies(filePath, content) {
  const cleaned = stripCStyleComments(content, { backtickStrings: true });
  const deps = [];
  const patterns = [
    /(?:^|[;\n])\s*(?:import|export)\s+(?:type\s+)?[^;]*?\bfrom\s*["']([^"'\n]+)["']/g,
    /(?:^|[;\n])\s*import\s*["']([^"'\n]+)["']/g,
    /\bimport\s*\(\s*["']([^"'\n]+)["']\s*\)/g,
    /\brequire\s*\(\s*["']([^"'\n]+)["']\s*\)/g,
  ];
  const seen = new Set();
  for (const re of patterns) {
    let m;
    while ((m = re.exec(cleaned)) !== null) {
      const spec = m[1].trim();
      const specOffset = m.index + m[0].lastIndexOf(spec);
      const line = lineNumberAt(cleaned, specOffset);
      const key = `${line}:${spec}`;
      if (seen.has(key)) continue;
      seen.add(key);
      const dep = { spec, line, kind: "js-import" };
      const resolved = resolveRelativeImport(filePath, spec);
      if (resolved) dep.resolvedPath = resolved;
      deps.push(dep);
    }
  }
  return deps;
}

function extractPackageJsonDependencies(filePath, content) {
  const dir = dirname(filePath);
  const deps = [];
  let parsed;
  try {
    parsed = JSON.parse(content);
  } catch {
    return deps;
  }
  const lines = content.split(/\r?\n/);
  const findLine = (pkgName) => {
    const needle = `"${pkgName}"`;
    for (let i = 0; i < lines.length; i++) {
      if (lines[i].includes(needle)) return i + 1;
    }
    return 1;
  };
  for (const section of ["dependencies", "devDependencies", "peerDependencies", "optionalDependencies"]) {
    const bag = parsed?.[section];
    if (!bag || typeof bag !== "object") continue;
    for (const [name, version] of Object.entries(bag)) {
      const line = findLine(name);
      const dep = { spec: name, line, kind: `package.json-${section}` };
      const vStr = String(version ?? "").trim();
      for (const prefix of ["file:", "link:"]) {
        if (vStr.startsWith(prefix)) {
          const rel = vStr.slice(prefix.length).trim();
          dep.resolvedPath = rel.startsWith("/") ? cleanPath(rel) : cleanPath(dir + "/" + rel);
        }
      }
      deps.push(dep);
    }
  }
  return deps;
}

function extractPythonDependencies(filePath, content) {
  const dir = dirname(filePath);
  const deps = [];
  const lines = content.split(/\r?\n/);
  let tripleQuote = null;
  for (let i = 0; i < lines.length; i++) {
    const lineNo = i + 1;
    let line = lines[i];
    if (tripleQuote) {
      const endIdx = line.indexOf(tripleQuote);
      if (endIdx < 0) continue;
      line = line.slice(endIdx + 3);
      tripleQuote = null;
    }
    const tqMatch = /("""|''')/.exec(line);
    if (tqMatch) {
      const rest = line.slice(tqMatch.index + 3);
      if (!rest.includes(tqMatch[1])) {
        tripleQuote = tqMatch[1];
        line = line.slice(0, tqMatch.index);
      }
    }
    // Strip trailing comment
    const trimmed = line.replace(/#.*$/, "").trim();
    if (!trimmed) continue;

    const fromMatch = /^from\s+(\.*(?:\.[A-Za-z0-9_.]*|[A-Za-z0-9_.]+)?)\s+import\s+(.+)$/.exec(trimmed);
    if (fromMatch) {
      const mod = fromMatch[1].trim();
      const imported = fromMatch[2].trim();
      if (mod.startsWith(".")) {
        const dotMatch = /^(\.+)(.*)$/.exec(mod);
        const dots = dotMatch[1].length;
        const remainder = dotMatch[2].replace(/\./g, "/");
        const up = dots > 1 ? "../".repeat(dots - 1) : "./";
        if (remainder) {
          deps.push({
            spec: mod,
            resolvedPath: cleanPath(dir + "/" + up + remainder),
            line: lineNo,
            kind: "py-import",
          });
        } else {
          for (const rawName of imported.replace(/[()]/g, "").split(",")) {
            const name = rawName.trim().split(/\s+as\s+/)[0].trim();
            if (!name || name === "*") continue;
            deps.push({
              spec: `${mod}${name}`,
              resolvedPath: cleanPath(dir + "/" + up + name),
              line: lineNo,
              kind: "py-import",
            });
          }
        }
      } else {
        deps.push({ spec: mod, line: lineNo, kind: "py-import" });
      }
      continue;
    }
    const impMatch = /^import\s+(.+)$/.exec(trimmed);
    if (impMatch) {
      for (const part of impMatch[1].split(",")) {
        const mod = part.trim().split(/\s+as\s+/)[0].trim();
        if (mod) {
          deps.push({ spec: mod, line: lineNo, kind: "py-import" });
        }
      }
    }
  }
  return deps;
}

function extractPyprojectDependencies(content) {
  const deps = [];
  const lines = content.split(/\r?\n/);
  let inDeps = false;
  for (let i = 0; i < lines.length; i++) {
    const raw = lines[i].replace(/#.*$/, "").trim();
    if (/^dependencies\s*=\s*\[/.test(raw)) {
      inDeps = true;
    }
    if (inDeps) {
      const strRe = /["']([^"']+)["']/g;
      let m;
      while ((m = strRe.exec(raw)) !== null) {
        const pkg = m[1].split(/[\s[<>=!~;@]/)[0].trim();
        if (pkg) deps.push({ spec: pkg, line: i + 1, kind: "pyproject-dep" });
      }
      if (raw.includes("]")) inDeps = false;
    }
  }
  return deps;
}

function extractRustDependencies(content) {
  const cleaned = stripCStyleComments(content);
  const deps = [];
  const useRe = /(?:^|[;\n])\s*(?:pub(?:\([^)]*\))?\s+)?use\s+([^;\n]+);/g;
  let m;
  while ((m = useRe.exec(cleaned)) !== null) {
    const spec = m[1].trim().replace(/^::/, "");
    deps.push({ spec, line: lineNumberAt(cleaned, m.index), kind: "rust-use" });
  }
  const externRe = /(?:^|[;\n])\s*(?:pub\s+)?extern\s+crate\s+([A-Za-z0-9_]+)/g;
  while ((m = externRe.exec(cleaned)) !== null) {
    deps.push({ spec: m[1], line: lineNumberAt(cleaned, m.index), kind: "rust-extern" });
  }
  return deps;
}

function extractCargoTomlDependencies(filePath, content) {
  const dir = dirname(filePath);
  const deps = [];
  const lines = content.split(/\r?\n/);
  let inDeps = false;
  for (let i = 0; i < lines.length; i++) {
    const raw = lines[i].replace(/#.*$/, "").trim();
    if (!raw) continue;
    if (raw.startsWith("[")) {
      inDeps = /^\[(?:dev-|build-)?dependencies(?:\.([^\]]+))?\]$/.test(raw);
      const tableMatch = /^\[(?:dev-|build-)?dependencies\.([^\]\s]+)\]$/.exec(raw);
      if (tableMatch) {
        deps.push({ spec: tableMatch[1].trim(), line: i + 1, kind: "cargo-dep" });
      }
      continue;
    }
    if (!inDeps) continue;
    const eq = raw.indexOf("=");
    if (eq > 0) {
      const key = raw.slice(0, eq).trim().replace(/^["']|["']$/g, "");
      const val = raw.slice(eq + 1).trim();
      const pathMatch = /\bpath\s*=\s*["']([^"']+)["']/.exec(val);
      if (key === "path") {
        const rel = val.replace(/^["']|["']$/g, "");
        deps.push({
          spec: rel,
          resolvedPath: rel.startsWith("/") ? cleanPath(rel) : cleanPath(dir + "/" + rel),
          line: i + 1,
          kind: "cargo-dep",
        });
      } else if (key) {
        const dep = { spec: key, line: i + 1, kind: "cargo-dep" };
        if (pathMatch) {
          const rel = pathMatch[1];
          dep.resolvedPath = rel.startsWith("/") ? cleanPath(rel) : cleanPath(dir + "/" + rel);
        }
        deps.push(dep);
      }
    }
  }
  return deps;
}

export function extractDependencies(filePath, content) {
  const base = basename(filePath);
  const ext = extname(filePath);
  if (base === "go.mod") return extractGoModDependencies(filePath, content);
  if (base === "package.json") return extractPackageJsonDependencies(filePath, content);
  if (base === "pyproject.toml") return extractPyprojectDependencies(content);
  if (base === "Cargo.toml") return extractCargoTomlDependencies(filePath, content);
  if (ext === ".go") return extractGoDependencies(content);
  if ([".ts", ".tsx", ".mts", ".cts", ".js", ".jsx", ".mjs", ".cjs"].includes(ext)) {
    return extractJSDependencies(filePath, content);
  }
  if (ext === ".py") return extractPythonDependencies(filePath, content);
  if (ext === ".rs") return extractRustDependencies(content);
  return [];
}

function isDirectoryTarget(target) {
  const t = String(target ?? "").trim();
  if (!t || /[*?{[\]]/.test(t)) return false;
  return t.startsWith("/") || t.startsWith("./") || t.startsWith("../");
}

function normalizeDirectoryTarget(target, baseFolder) {
  const t = String(target ?? "").trim();
  if (t.startsWith("/")) return cleanPath(t);
  return cleanPath((baseFolder ? cleanPath(baseFolder) : "") + "/" + t);
}

export function parseGoModuleName(content) {
  for (const line of String(content ?? "").split(/\r?\n/)) {
    const clean = line.replace(/\/\/.*$/, "").trim();
    const m = /^module\s+("([^"]+)"|([^\s]+))/.exec(clean);
    if (m) return (m[2] || m[3] || "").trim();
  }
  return "";
}

export function parsePackageJsonName(content) {
  try {
    const parsed = JSON.parse(String(content ?? ""));
    return typeof parsed?.name === "string" ? parsed.name.trim() : "";
  } catch {
    return "";
  }
}

export function parseCargoCrateName(content) {
  let inPackage = false;
  for (const line of String(content ?? "").split(/\r?\n/)) {
    const clean = line.replace(/#.*$/, "").trim();
    if (!clean) continue;
    if (clean.startsWith("[")) {
      inPackage = clean === "[package]";
      continue;
    }
    if (!inPackage) continue;
    const m = /^name\s*=\s*["']([^"']+)["']/.exec(clean);
    if (m) return m[1].trim();
  }
  return "";
}

function manifestKindsForFiles(filePaths) {
  const kinds = new Set();
  for (const p of filePaths) {
    const base = basename(p);
    const ext = extname(p);
    if (base === "go.mod" || ext === ".go") kinds.add("go");
    if (base === "package.json" || [".ts", ".tsx", ".mts", ".cts", ".js", ".jsx", ".mjs", ".cjs"].includes(ext)) {
      kinds.add("js");
    }
    if (base === "Cargo.toml" || ext === ".rs") kinds.add("rust");
  }
  return kinds;
}

// Walks from targetDir up toward its account root (at most MAX_MANIFEST_ANCESTORS
// levels) to auto-discover Go module paths, npm package names, or Cargo crate
// names for directory-based forbid/allow targets. Every probed manifest path is
// memoized so shared ancestors are read at most once per Worker run.
export async function resolveDirectoryTargets(rules, candidateFiles, gs, budget) {
  if (!gs?.files || typeof gs.files.read !== "function") return rules;
  const activeKinds = manifestKindsForFiles(candidateFiles);
  if (activeKinds.size === 0) return rules;

  const manifestCache = new Map();
  const readManifest = async (manifestPath) => {
    if (manifestCache.has(manifestPath)) return manifestCache.get(manifestPath);
    if (budget.remaining <= 0) {
      manifestCache.set(manifestPath, null);
      return null;
    }
    budget.remaining--;
    const content = await gs.files.read(manifestPath, { at: "event" });
    const value = typeof content === "string" ? content : null;
    manifestCache.set(manifestPath, value);
    return value;
  };

  const resolveDirToPrefixes = async (dirPath) => {
    const derived = new Set();
    const cleanDir = cleanPath(dirPath).replace(/\/+$/, "");
    const segs = cleanDir.split("/").filter(Boolean);
    if (segs.length < 2) return []; // never walk above /<account>/<dir>

    const probeKind = async (filename, parser, includeUnderscoreAlias = false) => {
      for (let depth = 0; depth < MAX_MANIFEST_ANCESTORS && segs.length - depth >= 2; depth++) {
        const ancestor = "/" + segs.slice(0, segs.length - depth).join("/");
        const content = await readManifest(ancestor + "/" + filename);
        if (content === null) continue;
        const pkgName = parser(content);
        if (!pkgName) return;
        const suffix = depth > 0 ? segs.slice(segs.length - depth).join("/") : "";
        const full = suffix ? `${pkgName}/${suffix}` : pkgName;
        derived.add(full);
        if (includeUnderscoreAlias && pkgName.includes("-")) {
          const under = pkgName.replace(/-/g, "_");
          derived.add(suffix ? `${under}/${suffix}` : under);
        }
        return; // stop at nearest enclosing manifest of this kind
      }
    };

    if (activeKinds.has("go")) {
      await probeKind("go.mod", parseGoModuleName);
    }
    if (activeKinds.has("js")) {
      await probeKind("package.json", parsePackageJsonName);
    }
    if (activeKinds.has("rust")) {
      await probeKind("Cargo.toml", parseCargoCrateName, true);
    }
    return [...derived];
  };

  const dirCache = new Map();
  const expandTargets = async (list, baseFolder) => {
    const out = [...list];
    const seen = new Set(out);
    for (const entry of list) {
      if (!isDirectoryTarget(entry)) continue;
      const normDir = normalizeDirectoryTarget(entry, baseFolder);
      let prefixes = dirCache.get(normDir);
      if (!prefixes) {
        prefixes = await resolveDirToPrefixes(normDir);
        dirCache.set(normDir, prefixes);
      }
      for (const pref of prefixes) {
        if (!seen.has(pref)) {
          seen.add(pref);
          out.push(pref);
        }
      }
    }
    return out;
  };

  const resolvedRules = [];
  for (const rule of rules) {
    const applies = candidateFiles.some((f) => ruleAppliesToFile(rule, f));
    if (!applies) {
      resolvedRules.push(rule);
      continue;
    }
    const forbid = await expandTargets(rule.forbid, rule.baseFolder);
    const allow = await expandTargets(rule.allow, rule.baseFolder);
    resolvedRules.push({ ...rule, forbid, allow });
  }
  return resolvedRules;
}

function matchesTarget(dep, rawTarget, baseFolder) {
  const target = String(rawTarget ?? "").trim();
  if (!target) return false;
  const isPathTarget = isDirectoryTarget(target);
  const normDir = isPathTarget ? normalizeDirectoryTarget(target, baseFolder) : "";

  if (dep.resolvedPath && normDir && pathHasPrefix(dep.resolvedPath, normDir)) {
    return true;
  }
  if (dep.resolvedPath && !isPathTarget && pathHasPrefix(dep.resolvedPath, "/" + target.replace(/^\/+/, ""))) {
    return true;
  }
  if (isPathTarget) {
    // Also match module/import specs whose trailing or full path matches the target directory
    // only when the spec itself is path-like (starts with /).
    if (dep.spec.startsWith("/") && pathHasPrefix(dep.spec, normDir)) {
      return true;
    }
    return false;
  }
  return moduleHasPrefix(dep.spec, target);
}

export function ruleAppliesToFile(rule, filePath) {
  const normFile = cleanPath(filePath);
  // Check source-path allow exceptions first.
  for (const a of rule.allow) {
    if (a.includes("*") || a.startsWith("/") || a.startsWith("./") || a.startsWith("../")) {
      if (matchGlob(a, normFile, rule.baseFolder)) return false;
    }
  }
  if (rule.from.length === 0) {
    if (!rule.baseFolder) return true;
    return pathHasPrefix(normFile, rule.baseFolder);
  }
  return rule.from.some((pat) => matchGlob(pat, normFile, rule.baseFolder));
}

export function evaluateFileDependencies(filePath, content, rules) {
  const activeRules = rules.filter((r) => ruleAppliesToFile(r, filePath));
  if (activeRules.length === 0) return [];
  const deps = extractDependencies(filePath, content);
  const violations = [];
  for (const dep of deps) {
    for (const rule of activeRules) {
      const allowedImport = rule.allow.some((a) => !a.includes("*") && matchesTarget(dep, a, rule.baseFolder));
      if (allowedImport) continue;
      for (const target of rule.forbid) {
        if (matchesTarget(dep, target, rule.baseFolder)) {
          violations.push({
            path: cleanPath(filePath),
            line: dep.line,
            spec: dep.spec,
            resolvedPath: dep.resolvedPath || "",
            target,
            ruleName: rule.name,
            reason: rule.reason,
          });
          break;
        }
      }
    }
  }
  return violations;
}

async function collectChangedPaths(event, gs) {
  if (event?.changeset && gs?.changeset && typeof gs.changeset.get === "function") {
    try {
      const cs = await gs.changeset.get();
      const patchsets = cs?.patchsets || [];
      const curID = cs?.currentPatchsetId || cs?.current_patchset_id || "";
      const current =
        patchsets.find((p) => p?.id === curID) ||
        (patchsets.length > 0 ? patchsets[patchsets.length - 1] : null);
      const edits = current?.fileEdits || current?.file_edits || [];
      if (edits.length > 0) {
        const out = [];
        for (const edit of edits) {
          const op = String(edit?.op ?? "").toLowerCase();
          if (op === "delete" || op === "mkdir") continue;
          const p = cleanPath(edit?.path ?? "");
          if (p) out.push(p);
        }
        return [...new Set(out)].sort();
      }
    } catch (err) {
      console.warn(`forbid-deps: gs.changeset.get failed, falling back to event payload: ${err.message}`);
    }
  }
  const raw =
    (Array.isArray(event?.commit?.changed_paths) && event.commit.changed_paths) ||
    (Array.isArray(event?.changeset?.changed_paths) && event.changeset.changed_paths) ||
    [];
  return [...new Set(raw.map(cleanPath).filter(Boolean))].sort();
}

function formatViolationMessage(v) {
  const detail = v.resolvedPath && v.resolvedPath !== v.spec ? ` (resolves to ${v.resolvedPath})` : "";
  const reason = v.reason ? ` — ${v.reason}` : "";
  return `Forbidden dependency "${v.spec}"${detail} violates boundary rule "${v.ruleName}" (forbids "${v.target}")${reason}`;
}

export function buildSummary(violations, { checkedFiles, skippedFiles, truncated, severity }) {
  const lines = [];
  if (violations.length === 0) {
    lines.push(`Dependency boundary check passed (${checkedFiles} file(s) inspected).`);
  } else {
    const label = severity === "warn" ? "warning(s)" : "violation(s)";
    lines.push(`Found ${violations.length} dependency boundary ${label} across ${checkedFiles} file(s):`);
    lines.push("");
    for (const v of violations.slice(0, 25)) {
      lines.push(`- \`${v.path}:${v.line}\` — ${formatViolationMessage(v)}`);
    }
    if (violations.length > 25) {
      lines.push(`- _…and ${violations.length - 25} more_`);
    }
  }
  if (truncated) {
    lines.push("");
    lines.push(`Note: inspected the first ${checkedFiles} matching changed file(s); ${skippedFiles} additional file(s) skipped due to max_files budget.`);
  }
  return lines.join("\n");
}

export default {
  async onEvent(event, gs) {
    const inputs = event?.inputs ?? {};
    const baseFolder = cleanPath(event?.folder || event?.automation?.folder || "");
    const rules = parseRules(inputs, baseFolder);
    const includeTests = isTrue(inputs.include_tests, true);
    const severity = String(inputs.severity ?? "error").trim().toLowerCase() === "warn" ? "warn" : "error";
    const checkName = String(inputs.check_name ?? "").trim();
    const requestedMax = Number(inputs.max_files ?? DEFAULT_MAX_FILES);
    const maxFiles = Number.isFinite(requestedMax) && requestedMax > 0
      ? Math.min(Math.floor(requestedMax), MAX_SAFE_SUBREQUESTS)
      : DEFAULT_MAX_FILES;

    const changedPaths = await collectChangedPaths(event, gs);
    const candidates = changedPaths.filter((p) => {
      if (!isSupportedFile(p)) return false;
      if (!includeTests && isTestFile(p)) return false;
      return rules.some((r) => ruleAppliesToFile(r, p));
    });

    const budget = { remaining: MAX_SAFE_SUBREQUESTS };
    const resolvedRules = await resolveDirectoryTargets(rules, candidates, gs, budget);

    const fileLimit = Math.min(maxFiles, Math.max(0, budget.remaining));
    const toCheck = candidates.slice(0, fileLimit);
    const skippedFiles = Math.max(0, candidates.length - toCheck.length);
    const truncated = skippedFiles > 0;

    const violations = [];
    let checkedFiles = 0;
    for (const filePath of toCheck) {
      const content = await gs.files.read(filePath, { at: "event" });
      if (content === null || content === undefined) continue;
      checkedFiles++;
      const found = evaluateFileDependencies(filePath, content, resolvedRules);
      violations.push(...found);
    }

    const failed = violations.length > 0 && severity === "error";
    const status = failed ? "failed" : violations.length > 0 ? "warned" : "passed";
    const summary = buildSummary(violations, { checkedFiles, skippedFiles, truncated, severity });
    const annotations = violations.slice(0, MAX_ANNOTATIONS).map((v) => ({
      path: v.path,
      startLine: v.line,
      endLine: v.line,
      level: severity === "warn" ? "warning" : "failure",
      message: formatViolationMessage(v),
    }));

    console.log(summary);
    await gs.setOutput("violations_count", String(violations.length));
    await gs.setOutput("checked_files", String(checkedFiles));
    await gs.setOutput("skipped_files", String(skippedFiles));
    await gs.setOutput("truncated", truncated ? "true" : "false");
    await gs.setOutput("status", status);

    let reportedCheck = false;
    if (checkName && event?.changeset && gs?.checks && typeof gs.checks.create === "function") {
      await gs.checks.create({
        name: checkName,
        status: failed ? "failed" : "passed",
        summary,
        annotations,
      });
      reportedCheck = true;
    }

    if (failed && !reportedCheck) {
      await gs.fail(summary);
    }
  },
};
