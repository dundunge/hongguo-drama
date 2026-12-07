// 桌面模块只用它拼接默认路径；iPad 私有资料一律映射到原生白名单，不落到真实目录。
module.exports = { homedir: () => '/ios-private', tmpdir: () => '/ios-private/tmp', platform: () => 'ios', EOL: '\n' };
