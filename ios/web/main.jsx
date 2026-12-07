// 红果短剧 iPad 版入口：共享桌面 App 与播放器，原生能力全部经 ./bridge.js 注入的 window.electronAPI。
import { navigate } from './bridge.js';
import React from 'react';
import { createRoot } from 'react-dom/client';
import App from '../../src/App.jsx';
import ErrorBoundary from '../../src/components/ErrorBoundary.jsx';
import IpadSettings from './settings.jsx';
import IpadMine from './mine.jsx';
import { initializePosterSize } from '../../src/theme.js';
import { initializeLanguage } from '../../src/i18n/index.js';
import '../../src/index.css';
// 触控外壳与安卓手机版共用（.platform-android 作用域），iPad 大屏差异见 ipad.css。
import '../../android/mobile/mobile.css';
import '../../android/mobile/mobile-shell.css';
import '../../android/mobile/mobile-library.css';
import '../../android/mobile/mobile-player.css';
import '../../android/mobile/mobile-look.css';
import './ipad.css';

if (!localStorage.getItem('hongguo.catalog.channel.v1')) localStorage.setItem('hongguo.catalog.channel.v1', 'web');
initializePosterSize();
const pages = { settings: props => <IpadSettings {...props} mine={<IpadMine appInfo={props.appInfo} onNavigate={navigate} />} />, mine: IpadMine };
initializeLanguage().finally(() => {
  createRoot(document.getElementById('root')).render(<ErrorBoundary><App platformPages={pages} /></ErrorBoundary>);
  console.info('HG:ipad:started');
});
