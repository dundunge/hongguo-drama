'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const zlib = require('node:zlib');
const { paths } = require('../bundle.cjs');
const { generateDecryptModule } = require('../web/decrypt-plan.cjs');
const h = require('./harness.cjs');

const repo = paths.repo;
const desktop = require(path.join(repo, 'src/native/hongguo.js'));
const plan = require(path.join(paths.build, 'ios-decrypt.js'));
const preloadKeys = [...fs.readFileSync(path.join(repo, 'preload.js'), 'utf8').matchAll(/^  (\w+):/gm)].map(match => match[1]);

test('构建产物完整：静态资源、WASM 运行时、加载顺序与许可文本', () => {
  const assets = paths.assets;
  for (const name of ['app.js', 'app.css', 'index.html', 'boot.js', 'openhongguo.wasm', 'wasm_exec.js']) {
    assert.ok(fs.statSync(path.join(assets, name)).size > 0, `${name} 不能为空`);
  }
  const wasm = fs.readFileSync(path.join(assets, 'openhongguo.wasm'));
  assert.deepEqual(wasm.subarray(0, 4), Buffer.from([0, 0x61, 0x73, 0x6d]), 'openhongguo.wasm 必须是 WebAssembly 模块');
  assert.ok(wasm.equals(fs.readFileSync(path.join(repo, 'node_modules/openhongguo/dist/openhongguo.wasm'))));
  assert.ok(fs.readFileSync(path.join(assets, 'wasm_exec.js')).equals(fs.readFileSync(path.join(repo, 'node_modules/openhongguo/dist/wasm_exec.js'))));
  const html = fs.readFileSync(path.join(assets, 'index.html'), 'utf8');
  const order = ['app.css', 'boot.js', 'wasm_exec.js', 'app.js'].map(name => html.indexOf(name));
  assert.ok(order.every(index => index > 0), 'index.html 必须加载 app.css / boot.js / wasm_exec.js / app.js');
  assert.deepEqual([...order].sort((a, b) => a - b), order, 'wasm_exec.js 必须先于 app.js 定义 globalThis.Go');
  assert.match(html, /viewport-fit=cover/);
  assert.match(html, /'wasm-unsafe-eval'/);
  const app = fs.readFileSync(path.join(assets, 'app.js'), 'utf8');
  assert.doesNotMatch(app, /\bnew Function\(|\beval\(/, 'CSP 下不得依赖 eval');
  assert.doesNotMatch(app, /createObjectURL\(new Blob\(\[[^\]]*\],\s*\{\s*type:\s*["']video/, '播放不得构造视频 Blob');
  assert.match(fs.readFileSync(path.join(assets, 'app.css'), 'utf8'), /platform-ios/);
  for (const name of ['LICENSE.txt', 'openhongguo-LICENSE.txt', 'openhongguo-GO_LICENSE.txt']) assert.ok(fs.existsSync(path.join(assets, 'licenses', name)), name);
  const ignore = fs.readFileSync(path.join(paths.root, '.gitignore'), 'utf8');
  for (const entry of ['build/', 'node_modules/', '*.xcodeproj/', '*.ipa']) assert.ok(ignore.split('\n').includes(entry), `.gitignore 缺少 ${entry}`);
});

test('preload.js 150 个契约键全部由 iPad 桥覆盖，未接入方法返回 IOS_UNAVAILABLE', async () => {
  const contract = JSON.parse(fs.readFileSync(path.join(paths.build, 'contract.json'), 'utf8'));
  assert.equal(contract.length, 150);
  assert.deepEqual(contract, preloadKeys);
  const { exports } = await h.load('bridge.js');
  const api = exports.api;
  for (const key of contract) assert.equal(typeof api[key], 'function', `${key} 未覆盖`);
  assert.equal(api.platform, 'ios');
  assert.deepEqual(h.json(await api.getAppInfo()), { version: '8.5.0', buildVersion: '8.5.1', platform: 'ios', brand: '红果短剧', appName: '红果短剧 iPad', mobile: true });
  const unavailable = h.json(await api.mergeSeries('1', {}));
  assert.deepEqual(unavailable, { success: false, code: 'IOS_UNAVAILABLE', error: '此功能尚未接入 iPad 版' });
  const unsubscribe = api.onDownloadProgress(() => {});
  assert.equal(typeof unsubscribe, 'function');
  unsubscribe();
  assert.equal(api.enterNativePictureInPicture, undefined, 'iPad 走 WebKit 画中画，不得伪装安卓原生 PiP');
  const pkg = JSON.parse(fs.readFileSync(path.join(paths.root, 'package.json'), 'utf8'));
  assert.equal(pkg.dependencies.buffer, '6.0.3');
  assert.ok(pkg.scripts.bundle && pkg.scripts.test);
  const lock = JSON.parse(fs.readFileSync(path.join(paths.root, 'package-lock.json'), 'utf8'));
  assert.equal(lock.packages['node_modules/buffer'].version, '6.0.3');
});

test('解密模块由桌面源码抽取：锚点变化立即报错，生成物与当前构建一致', () => {
  const source = fs.readFileSync(path.join(repo, 'src/native/hongguo.js'), 'utf8');
  assert.equal(generateDecryptModule(source), fs.readFileSync(path.join(paths.build, 'ios-decrypt.js'), 'utf8'));
  assert.throws(() => generateDecryptModule(source.replace('if (off + sz > total) continue;', 'if (off + sz >= total) continue;')), /采样循环语义已变化/);
  assert.throws(() => generateDecryptModule(source.replace('function rebuildMoov(', 'function rebuildMoovV2(')), /锚点已变化/);
  assert.throws(() => generateDecryptModule(source.replace('if (v >= moovOff + moovSize) {', 'if (v > moovOff) {')), /偏移修正逻辑已变化/);
  for (let i = 0; i < 400; i++) {
    const input = crypto.randomBytes(8 + (i % 48)).toString('base64');
    assert.deepEqual(plan.deriveKey(input), desktop.deriveKey(input));
  }
});

for (const layout of ['moov-first', 'mdat-first']) {
  test(`buildCencDecryptPlan（${layout}）+ 原生落盘解密与桌面 decryptMp4Buffer 逐字节一致`, async () => {
    const sample = h.syntheticCencMp4({ layout, seed: layout.length });
    const original = Buffer.from(sample.file), digest = crypto.createHash('sha256').update(original).digest('hex');
    const expected = desktop.decryptMp4Buffer(Buffer.from(original), sample.key);
    const result = plan.buildCencDecryptPlan(original, sample.key);
    assert.equal(crypto.createHash('sha256').update(original).digest('hex'), digest, '计划生成不得修改原 buffer');
    assert.equal(result.jobs.length, 9, '0 字节样本不产生任务，其余 9 个样本各一个任务');
    assert.ok(result.jobs.every(([off, size, iv]) => Number.isSafeInteger(off) && size > 0 && Buffer.from(iv, 'base64').length === 8));
    assert.ok(result.newMoov.length < result.moovSize, 'senc/saio/saiz 被剪除后 moov 变小');
    const output = h.applyPlan(original, result, sample.key);
    assert.equal(output.length, plan.plannedSize(result));
    assert.ok(output.equals(expected), '与桌面解密结果逐字节一致');
    const flat = sample.plain.flat().filter(part => part.length);
    for (const part of flat) assert.ok(output.includes(part), '明文样本出现在输出中');
    assert.doesNotMatch(output.toString('latin1'), /encv|enca|senc|saio|saiz/);
    // Range 版：只读 box 头与 moov，计划与整片版完全相同。
    const reads = [];
    const read = async (start, end) => { reads.push(end - start); return original.subarray(start, end); };
    const { boxes, end } = await plan.readTopLevelBoxes(read, original.length);
    const moov = plan.locateMoov(boxes);
    const ranged = plan.buildCencDecryptPlanFromMoov({ moov: Buffer.from(await read(moov.off, moov.off + moov.size)), moovOff: moov.off, moovSize: moov.size, end, total: original.length }, sample.key);
    assert.deepEqual(ranged.jobs, result.jobs);
    assert.ok(ranged.newMoov.equals(result.newMoov));
    assert.equal(ranged.end, result.end);
    assert.ok(reads.reduce((a, b) => a + b, 0) < original.length, 'Range 路径不读取整片');
  });
}

test('解密计划拒绝异常输入：无 moov、多个 moov、样本与 moov 重叠、错误密钥长度', () => {
  const sample = h.syntheticCencMp4({ seed: 7 });
  assert.throws(() => plan.buildCencDecryptPlan(sample.file.subarray(0, 40), sample.key), /moov/);
  const { boxes } = plan.topLevelBoxes(sample.file);
  const moov = boxes.find(box => box.typ === 'moov');
  const doubled = Buffer.concat([sample.file, sample.file.subarray(moov.off, moov.off + moov.size)]);
  assert.throws(() => plan.buildCencDecryptPlan(doubled, sample.key), /多个 moov/);
  assert.throws(() => plan.buildCencDecryptPlan(sample.file, sample.key.subarray(0, 8)), /密钥/);
  // 把第一个视频块偏移指回 moov 内部：桌面会就地解密 moov，计划必须拒绝而不是产生不同结果。
  const tampered = Buffer.from(sample.file);
  const stco = tampered.indexOf(Buffer.from('stco'), moov.off);
  tampered.writeUInt32BE(moov.off + 16, stco + 12);
  assert.throws(() => plan.buildCencDecryptPlan(tampered, sample.key), /重叠|越界/);
  const huge = Buffer.from(sample.file);
  const stsz = huge.indexOf(Buffer.from('stsz'), moov.off);
  huge.writeUInt32BE(0x7fffffff, stsz + 12);
  assert.throws(() => plan.buildCencDecryptPlan(huge, sample.key), /采样表无效/);
});

test('axios 与两种 openhongguo transport 保留真实 gzip 字节和编码头，identity 与明文不误解压', async () => {
  const plain = Buffer.from('{"message":"压缩测试"}'), compressed = zlib.gzipSync(plain);
  const identity = Buffer.concat([Buffer.from([0x1f, 0x8b]), Buffer.from('identity')]);
  const router = req => {
    const path = new URL(req.url).pathname;
    if (path === '/plain') return { body: plain };
    if (path === '/identity') return { body: identity, headers: { 'Content-Encoding': 'identity' } };
    return { body: compressed, headers: { 'Content-Encoding': path === '/gzip' ? 'gzip' : 'x-custom', 'Content-Length': String(compressed.length) } };
  };
  const url = 'https://example.com';
  const { exports: axios } = await h.load('node/axios.cjs', { nativeOptions: { router } });
  const raw = await axios.get(`${url}/gzip`, { responseType: 'arraybuffer', decompress: false });
  assert.equal(raw.headers['content-encoding'], 'gzip');
  assert.equal(raw.headers['content-length'], String(compressed.length));
  assert.deepEqual(Buffer.from(raw.data), compressed);
  const decoded = await axios.get(`${url}/gzip`);
  assert.equal(decoded.data.message, '压缩测试');
  assert.equal(decoded.headers['content-encoding'], undefined);
  assert.equal(decoded.headers['content-length'], undefined);
  assert.deepEqual(Buffer.from((await axios.get(`${url}/identity`, { responseType: 'arraybuffer' })).data), identity);
  await assert.rejects(axios.get(`${url}/unknown`), error => error.code === 'ERR_BAD_RESPONSE' && /内容编码/.test(error.message));

  const { exports: shim } = await h.load('openhongguo-shim.js', { nativeOptions: { router } });
  const { exports: source } = await h.load('../../src/native/openhongguo-source.js', { nativeOptions: { router } });
  for (const transport of [shim.nativeTransport(), source.axiosTransport()]) {
    const encoded = await transport({ url: `${url}/gzip` });
    assert.equal(encoded.headers['content-encoding'], 'gzip');
    assert.deepEqual(Buffer.from(encoded.body), compressed);
    assert.deepEqual(zlib.gunzipSync(encoded.body), plain);
    const rawIdentity = await transport({ url: `${url}/identity` });
    assert.equal(rawIdentity.headers['content-encoding'], 'identity');
    assert.deepEqual(Buffer.from(rawIdentity.body), identity);
    const unencoded = await transport({ url: `${url}/plain` });
    assert.equal(unencoded.headers['content-encoding'], undefined);
    assert.deepEqual(Buffer.from(unencoded.body), plain);
  }
});

test('openhongguo WASM 适配器：从本机服务加载随包 wasm，Go 运行时启动并经原生 URLSession 线路发请求', { timeout: 60000 }, async () => {
  const code = await h.bundle('openhongguo-shim.js');
  const wasm = fs.readFileSync(path.join(paths.assets, 'openhongguo.wasm'));
  const native = h.createNative({ router: () => ({ status: 503, body: '' }) });
  const { fetch, calls } = h.createFetch(native.store, { wasm });
  const { context } = h.createContext({ native: native.Native, fetch, extra: { process: undefined } });
  native.store.context = context;
  vm.runInContext(fs.readFileSync(path.join(paths.assets, 'wasm_exec.js'), 'utf8'), context, { filename: 'wasm_exec.js' });
  assert.equal(typeof context.Go, 'function');
  vm.runInContext(`(function (module, exports) {\n${code}\n})(module, module.exports);`, context);
  const shim = context.module.exports;
  for (const name of ['SearchFilter', 'OpenhongguoError', 'createClient', 'fileProfileStore', 'memoryProfileStore', 'Client']) assert.ok(shim[name], name);
  const client = await shim.createClient({ profile: shim.memoryProfileStore(), retryAttempts: 1, deviceResets: 0, timeoutMs: 3000 });
  assert.ok(client instanceof shim.Client);
  assert.equal(calls.length, 1);
  assert.equal(new URL(calls[0].url).pathname, '/openhongguo.wasm');
  await assert.rejects(client.resolvePlayback('7300000000000000001'), error => typeof error.code === 'string' && error.name === 'OpenhongguoError');
  assert.ok(native.store.requests.length > 0, 'SDK 请求必须经 Native.request');
  assert.ok(native.store.requests.every(req => req.url.startsWith('https://') && !req.media), '均为 https 非媒体请求');
  assert.ok(native.store.requests.some(req => new URL(req.url).hostname.endsWith('.fqnovel.com')), '匿名设备注册走红果官方域名');
  // 档案映射到原生私有白名单。
  const store = shim.fileProfileStore('/任意/路径/anonymous.json');
  await store.save('{"device":"1"}');
  assert.equal(Buffer.from(native.store.privates.get('openhongguo.anonymous.json'), 'base64').toString(), '{"device":"1"}');
  assert.equal(await store.load(), '{"device":"1"}');
  await store.reset();
  assert.equal(await store.load(), null);
});
