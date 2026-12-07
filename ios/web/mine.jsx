import React from 'react';
import { User, Clock, Play, Film, Download } from '../../src/components/icons';

const LINKS = [
  ['account', '红果账号', '登录与账号观看记录', User],
  ['history', '观看记录', '本机进度与分组管理', Clock],
  ['calendar', '收藏与上新', '收藏仅保存在本机', Film],
  ['player', '本机剧库', '打开已登记的剧集', Play],
  ['manager', '下载管理', '查看任务和已下载视频', Download],
];

export default function IpadMine({ onNavigate, appInfo }) {
  return <section className="mobile-mine ipad-mine" aria-label="我的">
    <div className="mobile-mine-links">{LINKS.map(([id, title, description, Icon]) =>
      <button key={id} onClick={() => onNavigate?.(id)}><Icon size={23} /><span><strong>{title}</strong><small>{description}</small></span>
        <svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.8" aria-hidden="true"><path d="m9 5 7 7-7 7" /></svg></button>
    )}</div>
    <details className="mobile-help"><summary>网络与播放说明</summary>
      <p>在线播放先由系统把整集下载到本机缓存，准备完成后以本机流式地址播放并可任意拖动；加密片源由 iPad 硬件解密。</p>
      <p>取源顺序：openhongguo → 官方 App → 官网公开片源，可在下方调整。来源拒绝、ByteVC2 无兼容片源或单集超过 256MB 时可能无法播放。</p>
    </details>
    <p className="mobile-about">{appInfo?.appName || '红果短剧 iPad'} {appInfo?.version?.replace(/\.0$/, '')}<br />下载和本机记录保存在此 iPad；覆盖安装保留，卸载会删除。</p>
  </section>;
}
