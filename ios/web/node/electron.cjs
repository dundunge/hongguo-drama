// 桌面模块探测 Electron 时使用：没有 net（目录走 axios → iOS URLSession），userData 为虚拟私有目录。
module.exports = { net: null, app: { getPath: () => '/ios-private', isPackaged: true } };
