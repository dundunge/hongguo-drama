module.exports = {
  spawn() { throw Object.assign(new Error('iPad 版不启用桌面 SDK 子进程取源'), { code: 'SDK_UNAVAILABLE' }); },
};
