// iPad 版去掉桌面 SDK 子进程链路；app-source 仍可走 App 签名接口。
const unavailable = () => Promise.reject(Object.assign(new Error('iPad 版不启用桌面 SDK 取源'), { code: 'SDK_UNAVAILABLE' }));
module.exports = {
  resolveSdkPlayback: unavailable, resolveSdkPlaybackBatch: unavailable, createSdkPlaybackSession: unavailable,
  clearSdkModelCache() {}, executablePath: () => null, resolveCacheDir: () => null,
};
