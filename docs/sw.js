// Web-app service worker: always fetches the newest page, and shows the last copy when offline.
// Picks (GitHub), login, votes and chat (api.php) are never cached.
const CACHE = 'picks-v2';
const ASSETS = ['manifest.webmanifest', 'icon-192.png', 'apple-touch-icon.png'];
const SHELL = ['./', ...ASSETS];

self.addEventListener('install', e => {
  e.waitUntil(caches.open(CACHE).then(c => c.addAll(SHELL)).then(() => self.skipWaiting()));
});
self.addEventListener('activate', e => {
  e.waitUntil(caches.keys().then(keys => Promise.all(keys.filter(k => k !== CACHE).map(k => caches.delete(k))))
    .then(() => self.clients.claim()));
});
self.addEventListener('fetch', e => {
  const req = e.request;
  if (req.method !== 'GET' || new URL(req.url).origin !== location.origin || req.url.includes('api.php')) return;
  e.respondWith(fetch(req).then(res => {
    if (res.ok && (req.mode === 'navigate' || ASSETS.some(a => new URL(req.url).pathname.endsWith('/' + a)))) {
      const copy = res.clone(); caches.open(CACHE).then(c => c.put(req.mode === 'navigate' ? './' : req, copy));
    }
    return res;
  }).catch(() => caches.match(req.mode === 'navigate' ? './' : req)));
});

// Push: the message carries no text, so ask the site what it is about, then show it
self.addEventListener('push', e => {
  e.waitUntil(fetch('api.php?a=pushnews', { cache: 'no-store' }).then(r => r.json()).catch(() => ({})).then(m =>
    self.registration.showNotification(m.title || 'Dagens Picks', {
      body: m.body || 'Der er nyt på siden', icon: 'icon-192.png', badge: 'icon-192.png',
      tag: m.tag || 'picks', renotify: true, data: { url: m.url || './' } })));
});
self.addEventListener('notificationclick', e => {
  e.notification.close();
  const url = new URL(e.notification.data && e.notification.data.url || './', self.registration.scope).href;
  e.waitUntil(clients.matchAll({ type: 'window', includeUncontrolled: true }).then(list => {
    const c = list.find(w => w.url.startsWith(self.registration.scope));
    if (c) return c.navigate(url).then(w => (w || c).focus()).catch(() => c.focus());
    return clients.openWindow(url);
  }));
});
