// The service prepends the release manifest and the configured base path.
const {version,base,files} = release;
const prefix = 'hostenv:'+base+':';
const cacheName = prefix+version;
const shell = base+'/index.html';
const manifest = base+'/manifest.webmanifest';
const assets = [files.script,files.style,files.wasm,files.small,files.large].map(name => base+'/app/'+name);
const pages = ['','/','/generation','/deployments','/host-keys','/repository-access',
  '/register-project','/add-project','/migration','/setup','/workstations'].map(path => base+path);

async function retrieve(path) {
  const cache = await caches.open(cacheName);
  const cached = await cache.match(path);
  if (cached) return cached;
  const existing = assets.includes(path) && await caches.match(path);
  const response = existing || await fetch(path,{cache:assets.includes(path) ? 'default' : 'no-cache',credentials:'omit',redirect:'error'});
  if (!response.ok) throw new Error('Hostenv could not download '+path);
  if (path === shell && !(await response.clone().text()).includes(version)) {
    throw new Error('The Hostenv release changed during the download.');
  }
  await cache.put(path,response.clone());
  return response;
}
self.addEventListener('install', event => {
  event.waitUntil(Promise.all([shell,manifest,...assets].map(retrieve)));
});
self.addEventListener('activate', event => {
  event.waitUntil((async () => {
    await self.clients.claim();
    for (const name of await caches.keys()) {
      if (name.startsWith(prefix) && name !== cacheName) await caches.delete(name);
    }
  })());
});
self.addEventListener('fetch', event => {
  const req = event.request;
  const url = new URL(req.url);
  if (req.method !== 'GET' || url.origin !== location.origin) return;
  const page = req.mode === 'navigate' && pages.includes(url.pathname);
  if (!page && ![manifest,...assets].includes(url.pathname)) return;
  // A missing entry may have been evicted separately. Online operation
  // also works when Cache Storage is full or the release has changed.
  event.respondWith(retrieve(page ? shell : url.pathname).catch(() => fetch(req)));
});
function review(client) {
  return new Promise(resolve => {
    const pair = new MessageChannel();
    const timeout = setTimeout(() => resolve('Check the other Hostenv window.'),3000);
    pair.port1.onmessage = ({data}) => {
      clearTimeout(timeout);
      resolve(data);
    };
    client.postMessage('review',[pair.port2]);
  });
}
self.addEventListener('message', event => {
  if (event.data !== 'restart') return;
  event.waitUntil((async () => {
    const tabs = (await self.clients.matchAll({type:'window',includeUncontrolled:true}))
      .filter(client => pages.includes(new URL(client.url).pathname));
    const blocked = (await Promise.all(tabs.map(review))).find(Boolean);
    if (blocked) return event.source.postMessage({blocked});
    await self.skipWaiting();
  })());
});
