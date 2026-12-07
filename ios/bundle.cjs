// SPDX-License-Identifier: GPL-3.0-only
// 红果短剧 iPad 版 Web 层打包器：node ios/bundle.cjs
//   ios/build/contract.json        preload.js 顶层键（150 个），bridge.js 据此补齐未接入方法
//   ios/build/ios-decrypt.js       从桌面 hongguo.js 抽取的 CENC 解密计划模块
//   ios/build/web-assets/          App 包内静态资源：index.html app.js app.css boot.js wasm_exec.js openhongguo.wasm licenses/
'use strict';
const fs = require('node:fs');
const path = require('node:path');
const esbuild = require('../node_modules/esbuild');
const { generateDecryptModule } = require('./web/decrypt-plan.cjs');

const root = __dirname;
const repo = path.resolve(root, '..');
const web = path.join(root, 'web');
const shims = path.join(web, 'node');
const build = path.join(root, 'build');
const assets = path.join(build, 'web-assets');
const openhongguoDist = path.join(repo, 'node_modules/openhongguo/dist');
const srcNative = path.join(repo, 'src/native') + path.sep;

const DESKTOP_REPLACEMENTS = {
  'source-order': 'source-order.cjs', // 去掉桌面 sdk 子进程来源
  'sdk-playback': 'sdk-playback.cjs',
  'custom-source': 'custom-source.cjs',
  'web-media-guard': 'web-media-guard.cjs', // DNS 层防护交给 URLSession
};

function writeContract() {
  const keys = [...fs.readFileSync(path.join(repo, 'preload.js'), 'utf8').matchAll(/^  (\w+):/gm)].map(match => match[1]);
  if (keys.length < 100 || new Set(keys).size !== keys.length) throw new Error('preload.js 契约解析异常，请复核 iPad 桥');
  fs.writeFileSync(path.join(build, 'contract.json'), `${JSON.stringify(keys, null, 2)}\n`);
  return keys;
}

function writeDecryptModule() {
  const source = generateDecryptModule(fs.readFileSync(path.join(repo, 'src/native/hongguo.js'), 'utf8'));
  const file = path.join(build, 'ios-decrypt.js');
  fs.writeFileSync(file, source);
  return file;
}

const iosPlugin = {
  name: 'ios-native-boundary',
  setup(context) {
    const pattern = new RegExp(`^\\./(${Object.keys(DESKTOP_REPLACEMENTS).join('|')})(?:\\.js)?$`);
    context.onResolve({ filter: pattern }, args => {
      if (!args.importer.startsWith(srcNative)) return undefined;
      return { path: path.join(shims, DESKTOP_REPLACEMENTS[args.path.match(pattern)[1]]) };
    });
  },
};

const buildOptions = {
  bundle: true, format: 'iife', platform: 'browser', target: 'safari16', minify: true, charset: 'utf8',
  inject: [path.join(shims, 'globals.js')],
  define: { 'process.env.NODE_ENV': '"production"', 'import.meta.env.DEV': 'false', 'import.meta.env.PROD': 'true' },
  alias: {
    'ios-decrypt': path.join(build, 'ios-decrypt.js'),
    openhongguo: path.join(web, 'openhongguo-shim.js'),
    axios: path.join(shims, 'axios.cjs'),
    electron: path.join(shims, 'electron.cjs'),
    'node:crypto': path.join(shims, 'crypto.js'), crypto: path.join(shims, 'crypto.js'),
    'node:zlib': path.join(shims, 'zlib.js'), zlib: path.join(shims, 'zlib.js'),
    'node:fs': path.join(shims, 'fs.cjs'), fs: path.join(shims, 'fs.cjs'),
    'node:path': path.join(shims, 'path.cjs'), path: path.join(shims, 'path.cjs'),
    'node:os': path.join(shims, 'os.cjs'), os: path.join(shims, 'os.cjs'),
    'node:url': path.join(shims, 'url.cjs'), url: path.join(shims, 'url.cjs'),
    'node:timers/promises': path.join(shims, 'timers.cjs'),
    'node:child_process': path.join(shims, 'child-process.cjs'), child_process: path.join(shims, 'child-process.cjs'),
  },
  plugins: [iosPlugin],
  loader: { '.svg': 'dataurl', '.png': 'dataurl', '.woff2': 'dataurl' },
  legalComments: 'eof', logLevel: 'warning',
};

function copyAssets() {
  for (const name of ['index.html', 'boot.js']) fs.copyFileSync(path.join(web, name), path.join(assets, name));
  for (const name of ['wasm_exec.js', 'openhongguo.wasm']) {
    const from = path.join(openhongguoDist, name);
    if (!fs.existsSync(from)) throw new Error(`缺少 openhongguo 运行时文件：${name}（请先在仓库根目录 npm ci）`);
    fs.copyFileSync(from, path.join(assets, name));
  }
  const licenses = path.join(assets, 'licenses');
  fs.mkdirSync(licenses, { recursive: true });
  for (const [from, to] of [
    [path.join(repo, 'LICENSE'), 'LICENSE.txt'], [path.join(repo, 'NOTICE'), 'NOTICE.txt'],
    [path.join(repo, 'THIRD-PARTY-NOTICES.md'), 'THIRD-PARTY-NOTICES.md'],
    [path.join(repo, 'node_modules/openhongguo/LICENSE'), 'openhongguo-LICENSE.txt'],
    [path.join(repo, 'node_modules/openhongguo/GO_LICENSE'), 'openhongguo-GO_LICENSE.txt'],
    [path.join(root, 'node_modules/buffer/LICENSE'), 'buffer-LICENSE.txt'],
  ]) if (fs.existsSync(from)) fs.copyFileSync(from, path.join(licenses, to));
}

async function main() {
  fs.mkdirSync(assets, { recursive: true });
  const contract = writeContract();
  writeDecryptModule();
  await esbuild.build({ ...buildOptions, entryPoints: [path.join(web, 'main.jsx')], outfile: path.join(assets, 'app.js') });
  copyAssets();
  const files = ['index.html', 'app.js', 'app.css', 'boot.js', 'wasm_exec.js', 'openhongguo.wasm'];
  for (const name of files) if (!fs.statSync(path.join(assets, name)).size) throw new Error(`构建产物为空：${name}`);
  console.log(`iPad web assets: ${files.map(name => `${name} ${fs.statSync(path.join(assets, name)).size}B`).join(', ')}; contract ${contract.length} keys`);
}

if (require.main === module) main().catch(error => { console.error(error.message); process.exitCode = 1; });
module.exports = { buildOptions, main, writeContract, writeDecryptModule, paths: { root, repo, web, shims, build, assets } };
