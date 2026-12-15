#!/usr/bin/env node
/**
 * 裁剪根 node_modules：只保留「运行时可达」的依赖，删掉构建/测试工具链。
 *
 * 背景
 *   本仓库的 @nocobase/build、@nocobase/devtools、@nocobase/test、@nocobase/create-nocobase-app
 *   把整套工具链（@rspack、@umijs、typescript、eslint、prettier、vitest、playwright…）
 *   写在 dependencies 里；Yarn 会为每个工作区安装它的 production 依赖，于是这些工具链
 *   连同传递依赖一起躺在根 node_modules，约 800 MB。生产镜像从不执行构建，因此可以删。
 *
 * 判定规则（保守优先）
 *   1. 任何符号链接（工作区包）一律保留 —— 体积为 0，且插件是按名字
 *      `require('@nocobase/plugin-x')` 动态加载的，删掉会造成 503。
 *   2. 从「运行时根」出发做依赖闭包（dependencies + optionalDependencies），闭包内的顶层包保留。
 *   3. 沿服务端入口的相对引用图再走一遍，凡是实际解析到根 node_modules 的包也保留
 *      （覆盖没写进 package.json、只靠 Yarn hoist 的隐式依赖）。
 *   4. 显式白名单（--keep）：按名字动态 require 的驱动/引擎。
 *   5. 其余删除；删除后清掉 node_modules/.bin 里的悬空软链接和空的作用域目录。
 *
 * 用法
 *   node scripts/prune-node-modules.mjs                     # 只报告，不删除
 *   node scripts/prune-node-modules.mjs --apply             # 执行删除
 *   node scripts/prune-node-modules.mjs --apply --report /tmp/prune.json
 *   node scripts/prune-node-modules.mjs --root /app/nocobase --exclude a,b --keep c,d
 */
import fs from 'node:fs';
import path from 'node:path';
import { builtinModules } from 'node:module';

/* ------------------------------------------------------------------ 参数 */

function arg(name, fallback) {
  const i = process.argv.indexOf(name);
  return i >= 0 && process.argv[i + 1] ? process.argv[i + 1] : fallback;
}

const APP_ROOT = path.resolve(arg('--root', process.env.APP_ROOT || '/app/nocobase'));
const NM = path.join(APP_ROOT, 'node_modules');
const APPLY = process.argv.includes('--apply');
const REPORT = arg('--report', '');
const DUMP_REMOVED = arg('--dump-removed', '');

// 运行期不会被加载的工作区：构建工具链 + 纯浏览器端包
const DEFAULT_EXCLUDE = [
  'packages/core/build',
  'packages/core/devtools',
  'packages/core/test',
  'packages/core/create-nocobase-app',
  'packages/core/client',
  'packages/core/client-v2',
  'packages/core/flow-engine',
];
// 按名字动态加载、静态分析看不到的包
const DEFAULT_KEEP = ['mysql2', 'pg', 'pg-hstore', 'sqlite3', 'better-sqlite3', 'tedious', 'pm2', 'sharp', 'canvas'];

const EXCLUDE = new Set(
  (arg('--exclude', '') || DEFAULT_EXCLUDE.join(','))
    .split(',')
    .map((s) => s.trim())
    .filter(Boolean),
);
const KEEP = new Set(
  (arg('--keep', '') || DEFAULT_KEEP.join(','))
    .split(',')
    .map((s) => s.trim())
    .filter(Boolean),
);

/* ------------------------------------------------------------ 基础工具 */

const readJson = (p) => {
  try {
    return JSON.parse(fs.readFileSync(p, 'utf8'));
  } catch {
    return null;
  }
};
const isDir = (p) => {
  try {
    return fs.statSync(p).isDirectory();
  } catch {
    return false;
  }
};
const isLink = (p) => {
  try {
    return fs.lstatSync(p).isSymbolicLink();
  } catch {
    return false;
  }
};
const sizeOf = (p) => {
  let st;
  try {
    st = fs.lstatSync(p);
  } catch {
    return 0;
  }
  if (st.isSymbolicLink()) return 0;
  if (!st.isDirectory()) return st.size;
  let sum = 0;
  for (const e of fs.readdirSync(p, { withFileTypes: true })) {
    if (e.isSymbolicLink()) continue;
    const full = path.join(p, e.name);
    if (e.isDirectory()) sum += sizeOf(full);
    else {
      try {
        sum += fs.lstatSync(full).size;
      } catch {
        // 路径不存在或不是文件，忽略
      }
    }
  }
  return sum;
};

/* ------------------------------------------------------------ 工作区扫描 */

function findWorkspaces() {
  const found = [];
  const walk = (dir, depth) => {
    if (depth > 3) return;
    let entries = [];
    try {
      entries = fs.readdirSync(dir, { withFileTypes: true });
    } catch {
      return;
    }
    for (const e of entries) {
      if (!e.isDirectory() || e.name === 'node_modules' || e.name.startsWith('.')) continue;
      const full = path.join(dir, e.name);
      if (fs.existsSync(path.join(full, 'package.json'))) found.push(full);
      walk(full, depth + 1);
    }
  };
  walk(path.join(APP_ROOT, 'packages'), 0);
  return found;
}

/* --------------------------------------------------------- 依赖闭包计算 */

function resolveFrom(fromDir, name) {
  let cur = fromDir;
  for (;;) {
    const candidate = path.join(cur, 'node_modules', name);
    if (isDir(candidate)) return fs.realpathSync(candidate);
    const parent = path.dirname(cur);
    if (parent === cur) return null;
    cur = parent;
  }
}

// 真实路径挂在哪个 node_modules 下的顶层条目（koa / @scope/name），不在 node_modules 下返回 null
function topKeyOf(real) {
  const parts = real.split(path.sep);
  let idx = -1;
  for (let i = parts.length - 1; i >= 0; i--) {
    if (parts[i] === 'node_modules') {
      idx = i;
      break;
    }
  }
  if (idx < 0) return null;
  const rest = parts.slice(idx + 1);
  return rest[0].startsWith('@') ? rest.slice(0, 2).join('/') : rest[0];
}

function computeClosure(workspaces) {
  const needed = new Set();
  const seen = new Set();
  const queue = [];
  const skipped = [];

  const add = (deps, fromDir, reason) => {
    for (const name of Object.keys(deps || {})) {
      const real = resolveFrom(fromDir, name);
      if (!real) continue;
      const key = topKeyOf(real);
      if (key) needed.add(key);
      if (seen.has(real)) continue;
      seen.add(real);
      queue.push({ dir: real, reason });
    }
  };

  const rootPkg = readJson(path.join(APP_ROOT, 'package.json')) || {};
  add(rootPkg.dependencies, APP_ROOT, 'root');

  for (const ws of workspaces) {
    const rel = path.relative(APP_ROOT, ws);
    if (EXCLUDE.has(rel)) {
      skipped.push(rel);
      continue;
    }
    const pkg = readJson(path.join(ws, 'package.json'));
    if (!pkg) continue;
    add(pkg.dependencies, ws, rel);
    add(pkg.optionalDependencies, ws, rel);
  }

  while (queue.length) {
    const { dir, reason } = queue.shift();
    const pkg = readJson(path.join(dir, 'package.json'));
    if (!pkg) continue;
    add(pkg.dependencies, dir, reason);
    add(pkg.optionalDependencies, dir, reason);
  }

  return { needed, skipped };
}

/* ------------------------------------------- 运行期真正从根 node_modules 取的包 */

// 静态依赖闭包只能看到 package.json 声明的依赖。但插件产物里有些 require 指向的是
// 「没声明、靠 Yarn hoist 才拿到」的包（例如 plugin-backup-restore 的 archiver）。
// 这里按 Node 的解析规则沿入口文件的相对引用图走一遍：
//   - 相对路径 → 继续遍历；
//   - 包名 → 实际解析一次，落在 <root>/node_modules 下才算「运行期需要」，落在
//     插件自己的 dist/node_modules 里说明已经打包进去，不需要根副本。
const SCAN_ENTRIES = ['dist/server/index.js', 'lib/index.js'];
// CLI 用 TS 运行时加载 src，构建命令另有依赖，不适合静态扫描（start/upgrade 已实测覆盖）
const SCAN_SKIP = [/^packages\/core\/(cli|cli-v1)\//];

function resolveRelative(fromFile, spec) {
  const base = path.resolve(path.dirname(fromFile), spec);
  const candidates = [base, `${base}.js`, `${base}.cjs`, `${base}.json`, path.join(base, 'index.js')];
  for (const candidate of candidates) {
    try {
      if (fs.statSync(candidate).isFile()) return candidate;
    } catch {
      // 路径不存在或不是文件，忽略
    }
  }
  return null;
}

function scanRuntimeRootDeps(workspaces) {
  const needed = new Map(); // 顶层包 -> Set(依赖方)
  const builtins = new Set(builtinModules);
  const re = /require\(\s*["']([^"']+)["']\s*\)/g;

  for (const ws of workspaces) {
    const wsRel = path.relative(APP_ROOT, ws);
    if (EXCLUDE.has(wsRel) || SCAN_SKIP.some((r) => r.test(`${wsRel}/`))) continue;

    const entry = SCAN_ENTRIES.map((p) => path.join(ws, p)).find((p) => fs.existsSync(p));
    if (!entry) continue;

    const seen = new Set([entry]);
    const queue = [entry];
    while (queue.length) {
      const file = queue.shift();
      let src;
      try {
        src = fs.readFileSync(file, 'utf8');
      } catch {
        continue;
      }
      re.lastIndex = 0;
      let m;
      while ((m = re.exec(src))) {
        const spec = m[1];
        if (spec.startsWith('.')) {
          const resolved = resolveRelative(file, spec);
          if (resolved && !seen.has(resolved)) {
            seen.add(resolved);
            queue.push(resolved);
          }
          continue;
        }
        if (spec.startsWith('/') || spec.startsWith('node:')) continue;
        const name = spec.startsWith('@') ? spec.split('/').slice(0, 2).join('/') : spec.split('/')[0];
        if (builtins.has(name)) continue;
        const real = resolveFrom(path.dirname(file), spec);
        if (!real || !real.startsWith(NM + path.sep)) continue;
        const key = topKeyOf(real);
        if (!key) continue;
        if (!needed.has(key)) needed.set(key, new Set());
        needed.get(key).add(wsRel);
      }
    }
  }
  return needed;
}

/* --------------------------------------------------------------- 主流程 */

if (!fs.existsSync(NM)) {
  console.error(`找不到 node_modules: ${NM}`);
  process.exit(1);
}

const workspaces = findWorkspaces();
const { needed, skipped } = computeClosure(workspaces);
const runtimeRootDeps = scanRuntimeRootDeps(workspaces);

// 展开顶层条目（@scope 展开成 @scope/name）
const entries = [];
for (const name of fs.readdirSync(NM)) {
  if (name.startsWith('.')) continue;
  const full = path.join(NM, name);
  if (isLink(full)) {
    entries.push({ key: name, full, size: 0, link: true, scope: false });
    continue;
  }
  if (name.startsWith('@') && isDir(full)) {
    for (const sub of fs.readdirSync(full)) {
      const p = path.join(full, sub);
      const link = isLink(p);
      entries.push({ key: `${name}/${sub}`, full: p, size: link ? 0 : sizeOf(p), link, scope: true });
    }
    continue;
  }
  entries.push({ key: name, full, size: sizeOf(full), link: false, scope: false });
}

const keep = [];
const remove = [];
for (const e of entries) {
  if (e.link) {
    keep.push({ ...e, why: 'symlink' });
  } else if (needed.has(e.key)) {
    keep.push({ ...e, why: 'runtime' });
  } else if (runtimeRootDeps.has(e.key)) {
    keep.push({ ...e, why: 'resolved' });
  } else if (KEEP.has(e.key)) {
    keep.push({ ...e, why: 'whitelist' });
  } else {
    remove.push(e);
  }
}

const beforeBytes = entries.reduce((s, e) => s + e.size, 0);
const removeBytes = remove.reduce((s, e) => s + e.size, 0);
const mb = (n) => Math.round(n / 1e6);

const report = {
  appRoot: APP_ROOT,
  apply: APPLY,
  workspaces: workspaces.length,
  excludedWorkspaces: skipped,
  topLevelEntries: entries.length,
  keep: {
    total: keep.length,
    runtime: keep.filter((e) => e.why === 'runtime').length,
    symlinks: keep.filter((e) => e.why === 'symlink').length,
    whitelist: keep.filter((e) => e.why === 'whitelist').length,
    resolvedFromRoot: keep.filter((e) => e.why === 'resolved').length,
  },
  // 没写进 package.json、运行期却真的从根 node_modules 取的包（Yarn hoist 的隐式依赖）
  hoistedDeps: [...runtimeRootDeps.entries()]
    .filter(([name]) => !needed.has(name))
    .map(([name, owners]) => `${name} <- ${[...owners].slice(0, 3).join(',')}${owners.size > 3 ? ',…' : ''}`)
    .sort(),
  remove: {
    total: remove.length,
    MB: mb(removeBytes),
    top: remove
      .sort((a, b) => b.size - a.size)
      .slice(0, 20)
      .map((e) => `${e.key} ${mb(e.size)}MB`),
  },
  beforeMB: mb(beforeBytes),
  afterMB: mb(beforeBytes - removeBytes),
};

if (APPLY) {
  for (const e of remove) {
    fs.rmSync(e.full, { recursive: true, force: true });
  }
  // 空的作用域目录
  for (const name of fs.readdirSync(NM)) {
    if (!name.startsWith('@')) continue;
    const full = path.join(NM, name);
    try {
      if (fs.readdirSync(full).length === 0) fs.rmSync(full, { recursive: true, force: true });
    } catch {
      // 目录不可读或已被删除，跳过
    }
  }
  // .bin 里的悬空链接
  const bin = path.join(NM, '.bin');
  let dangling = 0;
  if (isDir(bin)) {
    for (const name of fs.readdirSync(bin)) {
      const p = path.join(bin, name);
      try {
        fs.statSync(p);
      } catch {
        fs.rmSync(p, { force: true });
        dangling += 1;
      }
    }
  }
  report.danglingBinLinksRemoved = dangling;
  report.afterBytesMeasured = beforeBytes - removeBytes;
}

if (REPORT) {
  fs.writeFileSync(REPORT, JSON.stringify(report, null, 2));
}
if (DUMP_REMOVED) {
  fs.writeFileSync(DUMP_REMOVED, remove.map((e) => e.key).join('\n') + '\n');
}
console.log(JSON.stringify(report, null, 2));
