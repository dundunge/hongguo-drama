// node:timers/promises 子集：来源节流需要可取消的延时。
exports.setTimeout = (milliseconds, value, { signal } = {}) => new Promise((resolve, reject) => {
  let timer;
  const abort = () => {
    clearTimeout(timer);
    signal.removeEventListener('abort', abort);
    reject(Object.assign(new Error('The operation was aborted'), { name: 'AbortError', code: 'ABORT_ERR', cause: signal.reason }));
  };
  if (signal?.aborted) { abort(); return; }
  timer = setTimeout(() => {
    signal?.removeEventListener('abort', abort);
    resolve(value);
  }, milliseconds);
  signal?.addEventListener('abort', abort, { once: true });
});
