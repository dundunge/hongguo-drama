// 自定义来源依赖桌面设置存储与任意域名访问，iPad 版明确关闭。
const unavailable = () => { throw Object.assign(new Error('自定义来源尚未接入 iPad 版'), { code: 'IOS_UNAVAILABLE' }); };
module.exports = {
  validateSource: unavailable, validateCustomSource: unavailable, testCustomSource: unavailable, assertEnabled: unavailable,
  cancelRequests() {}, fetchCatalog: unavailable, browseList: unavailable, searchSeries: unavailable,
  fetchEpisodeList: unavailable, fetchPlayUrlSingle: async () => ({ url: null, spadeA: null, codec: null, error: '自定义来源尚未接入 iPad 版' }),
};
