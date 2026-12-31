// Claude 桌面 Web 桥 service worker：让页面可安装为 PWA，并做静态资源的离线兜底
self.addEventListener('install', (e) => { self.skipWaiting(); });
self.addEventListener('activate', (e) => { e.waitUntil(self.clients.claim()); });
self.addEventListener('fetch', (e) => {
  const url = new URL(e.request.url);
  if (e.request.method !== 'GET') return;
  if (url.pathname.startsWith('/api/')) return; // 接口永远走网络
  if (url.pathname === '/sw.js') return;
  e.respondWith(
    fetch(e.request).then((res) => {
      if (res && res.ok && (url.pathname === '/' || url.pathname === '/index.html')) {
        const copy = res.clone();
        caches.open('cdw-shell').then((c) => c.put('/', copy)).catch(() => {});
      }
      return res;
    }).catch(() => caches.match(e.request).then((m) => m || caches.match('/')))
  );
});
