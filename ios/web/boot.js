// 仅输出安全诊断码：不打印请求、签名地址、Cookie 或密钥。
(function () {
  var fallback = function () {
    var root = document.getElementById('root');
    if (root && !root.childElementCount) {
      var text = document.createElement('p');
      text.className = 'ipad-boot-error';
      text.textContent = '应用加载失败。请保留应用数据，重新打开或反馈问题。';
      root.appendChild(text);
    }
  };
  window.addEventListener('error', function (event) {
    console.error('HG:runtime:' + String((event.error && event.error.name) || 'Error').replace(/[^A-Za-z]/g, '') + ':' + (Number(event.lineno) || 0));
    fallback();
  });
  window.addEventListener('unhandledrejection', function (event) {
    console.error('HG:promise:' + String((event.reason && event.reason.name) || 'Error').replace(/[^A-Za-z]/g, ''));
  });
  // WKWebView 在系统层面处理双指缩放；这里只阻止误触的页面级手势缩放。
  document.addEventListener('gesturestart', function (event) { event.preventDefault(); }, { passive: false });
})();
