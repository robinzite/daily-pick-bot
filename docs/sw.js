// Web-app service worker: always fetches the newest page, and shows the last copy when offline.
// Picks (GitHub), login, votes and chat (api.php) are never cached.
const CACHE = 'picks-v1';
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
