import React, { useEffect, useState } from 'react';
import AppearanceSettings from '../../src/components/AppearanceSettings.jsx';

const SOURCE_LABELS = {
  openhongguo: ['openhongguo 社区 SDK', '本地 WASM，独立匿名设备；受限时自动冷却 60 秒并切换下一来源'],
  app: ['官方 App 动态策略', '签名接口取高画质片源'],
  web: ['官网公开片源', '完整 MP4 兜底，画质可能较低'],
};
const TOGGLES = [
  ['cache_next_episode', '预缓存后续剧集'],
  ['auto_delete_watched', '看完自动删除本机下载'],
  ['show_danmaku_controls', '显示弹幕按钮'],
  ['search_app_enabled', '优先使用 App 搜索'],
  ['watch_updates_enabled', '追更提醒'],
  ['watch_sequels_enabled', '续集提醒'],
];
const formatBytes = bytes => bytes >= 1 << 30 ? `${(bytes / (1 << 30)).toFixed(1)} GB` : `${Math.round(bytes / (1 << 20))} MB`;

export default function IpadSettings({ active, appInfo, mine = null }) {
  const [settings, setSettings] = useState(null);
  const [order, setOrder] = useState([]);
  const [usage, setUsage] = useState(null);
  const [message, setMessage] = useState('');
  const api = window.electronAPI;

  useEffect(() => {
    if (!active) return;
    api.getSettings().then(setSettings).catch(error => setMessage(error.message));
    api.getPlaybackSourceOrder().then(result => result?.success && setOrder(result.order)).catch(() => {});
    api.getStorageUsage().then(result => result?.success && setUsage(result)).catch(() => {});
  }, [active]);

  const change = async (key, value) => {
    const result = await api.saveSettings({ [key]: value });
    if (result.success) { setSettings(current => ({ ...current, [key]: value })); setMessage('已保存'); }
    else setMessage(result.error);
  };
  const toggleSource = async (id, enabled) => {
    const result = await api.setBuiltinSourceEnabled(id, enabled);
    if (result.success) { setSettings(current => ({ ...current, builtin_sources: { ...current.builtin_sources, [id]: enabled } })); setMessage('已保存'); }
    else setMessage(result.error);
  };
  const moveSource = async (index, offset) => {
    const next = [...order], target = index + offset;
    if (target < 0 || target >= next.length) return;
    [next[index], next[target]] = [next[target], next[index]];
    const result = await api.setPlaybackSourceOrder(next);
    if (result.success) { setOrder(result.order); setMessage('取源顺序已保存'); }
    else setMessage(result.error);
  };
  const clearCache = async () => {
    const result = await api.clearOnlineCache();
    setMessage(result.success ? '在线播放缓存已清理' : result.error);
  };

  return <div className="settings-container ipad-settings">
    <div className="settings-header"><h2>设置</h2></div>
    {mine}
    <section className="settings-card"><AppearanceSettings active={active} showZoom={false} /></section>
    {settings && <section className="settings-card"><h3>播放与下载</h3>
      <label className="settings-group">默认下载画质
        <select className="input-field" value={settings.download_quality} onChange={event => change('download_quality', event.target.value)}>
          <option value="auto">自动</option><option value="1080p">1080P</option><option value="720p">720P</option>
        </select>
      </label>
      <label className="settings-group">同时下载
        <select className="input-field" value={settings.max_concurrent} onChange={event => change('max_concurrent', Number(event.target.value))}>
          {[1, 2, 3].map(count => <option key={count} value={count}>{count} 集</option>)}
        </select>
      </label>
      <label className="settings-group">画中画
        <select className="input-field" value={settings.picture_in_picture_mode} onChange={event => change('picture_in_picture_mode', event.target.value)}>
          <option value="native">系统画中画（可切到后台继续播放）</option><option value="custom">页面内小窗</option>
        </select>
      </label>
      {TOGGLES.map(([key, label]) => <label className="proxy-switch-row" key={key}>
        <input type="checkbox" checked={settings[key] === true} onChange={event => change(key, event.target.checked)} /><span>{label}</span>
      </label>)}
      <p className="settings-hint">自动删除会永久删除已看完的本机视频。缓存与下载会使用网络流量；单集上限 256MB。</p>
    </section>}
    <section className="settings-card"><h3>取源顺序</h3>
      <ol className="ipad-source-order">{order.map((id, index) => <li key={id}>
        <span><strong>{SOURCE_LABELS[id]?.[0] || id}</strong><small>{SOURCE_LABELS[id]?.[1]}</small></span>
        <button className="btn btn-outline btn-sm" disabled={index === 0} onClick={() => moveSource(index, -1)} aria-label={`上移${SOURCE_LABELS[id]?.[0] || id}`}>上移</button>
        <button className="btn btn-outline btn-sm" disabled={index === order.length - 1} onClick={() => moveSource(index, 1)} aria-label={`下移${SOURCE_LABELS[id]?.[0] || id}`}>下移</button>
      </li>)}</ol>
    </section>
    {settings && <section className="settings-card"><h3>内容来源</h3>
      {[['xifan', '西饭短剧'], ['hema', '河马短剧']].map(([id, label]) => <label className="proxy-switch-row" key={id}>
        <input type="checkbox" checked={settings.builtin_sources?.[id] !== false} onChange={event => toggleSource(id, event.target.checked)} /><span>{label}</span>
      </label>)}
    </section>}
    <section className="settings-card"><h3>存储</h3>
      <p>已下载 {usage?.totalFiles || 0} 集，共 {formatBytes(usage?.totalBytes || 0)}。下载保存在应用私有目录，卸载会删除；覆盖安装保留。</p>
      <button className="btn btn-outline" onClick={clearCache}>清理在线播放缓存</button>
    </section>
    <section className="settings-card"><h3>关于</h3>
      <p>{appInfo?.appName || '红果短剧 iPad'} {appInfo?.version?.replace(/\.0$/, '')}（{appInfo?.buildVersion}）· 与桌面版共用页面和播放器</p>
      <p>H.264／HEVC 使用 iPad 硬件解码；ByteVC2、NAS、投屏与合并导出尚未接入。账号凭据经钥匙串密钥加密保存。</p>
    </section>
    {message && <p role="status" className="alert">{message}</p>}
  </div>;
}
