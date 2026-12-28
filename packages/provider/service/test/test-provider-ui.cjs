// Use the real packaged application, web service, worker and PostgreSQL.
// Git, GitLab, Nix, SSH and the second server's HTTP response are fixtures.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const {spawn,execFileSync} = require('node:child_process');
const {once} = require('node:events');
const {gzipSync} = require('node:zlib');
const {createHash} = require('node:crypto');
const {chromium} = require(process.env.PLAYWRIGHT_CORE);
const wait = ms => new Promise(resolve => setTimeout(resolve,ms));
async function until(test,reason) {
  for (let i=0;i<300;i++) {
    if (await test()) return;
    await wait(100);
  }
  assert.fail(reason);
}

function database(action) {
  return new Promise((resolve,reject) => {
    const req = indexedDB.open('hostenv');
    req.onsuccess = () => {
      const db = req.result;
      const tx = db.transaction('providers','readwrite');
      const store = tx.objectStore('providers');
      const read = store.getAll();
      const keys = store.getAllKeys();
      keys.onsuccess = () => {
        const item = read.result[0];
        if (action === 'clear') store.clear();
        if (action === 'different-provider') {
          const key = JSON.parse(keys.result[0]);
          // Keep the service address and account but change the repository.
          key[3] = 'previous repository';
          item.copy.view.projects = ['another provider'];
          store.delete(keys.result[0]);
          store.put(item,JSON.stringify(key));
        }
        if (action === 'old') {
          item.copy.format = 0;
          item.copy.view.projects = ['obsolete'];
          store.put(item,keys.result[0]);
        }
        if (action === 'expire') {
          item.copy.cursor = 'expired.4';
          store.put(item,keys.result[0]);
        }
      };
      tx.oncomplete = () => { db.close(); resolve(read.result); };
      tx.onabort = () => reject(tx.error);
    };
    req.onerror = () => reject(req.error);
  });
}

// Control delivery without replacing the network, the protocol or the store.
function interruptions() {
  if (sessionStorage.noDB) {
    Object.defineProperty(window,'indexedDB',{get() { throw new Error('No storage'); }});
  }
  const transaction = IDBDatabase.prototype.transaction;
  IDBDatabase.prototype.transaction = function(stores,mode) {
    const tx = transaction.apply(this,arguments);
    if (sessionStorage.slow && mode === 'readonly' && stores === 'providers') {
      Object.defineProperty(tx,'oncomplete',{set(cb) {
        tx.addEventListener('complete',() => {window.finishRead = cb;});
      }});
    }
    return tx;
  };
  const NativeSocket = WebSocket;
  const deferred = [];
  window.release = () => {
    window.hold = false;
    while (deferred.length) deferred.shift()();
  };
  window.WebSocket = class extends NativeSocket {
    send(raw) {
      const msg = JSON.parse(raw);
      if (window.pauseWatch && msg.command?.tag === 'Watch') {
        window.continueWatch = () => { window.pauseWatch = false; super.send(raw); };
        return;
      }
      if (window.drop && msg.command?.tag === 'Submit') {
        window.dropped = msg;
        window.drop = false;
        this.close();
        return;
      }
      super.send(raw);
    }
    set onmessage(listener) {
      super.onmessage = event => {
        const [identifier,reply] = JSON.parse(event.data);
        if (window.lose && reply.tag === 'Accepted' && identifier !== 'session') {
          window.lose = false;
          window.hold = true;
          this.close();
          return;
        }
        if (window.hold && identifier !== 'access') {
          if (identifier === 'session') window.acknowledge = () => deferred.shift()();
          return deferred.push(() => listener(event));
        }
        if (window.gap && reply.tag === 'Changes') { window.gap = false; return; }
        listener(event);
        if (reply.tag === 'Changes' && window.duplicate) listener(event);
      };
    }
  };
  const put = IDBObjectStore.prototype.put;
  IDBObjectStore.prototype.put = function(...args) {
    const result = put.apply(this,args);
    if (window.abortWrite) this.transaction.abort();
    return result;
  };
}

module.exports = async ({dir,db,connect,curl}) => {
  const file = name => dir+'/'+name;
  const write = name => fs.writeFileSync(file(name),'');
  const remove = name => fs.rmSync(file(name),{force:true});
  const log = fs.openSync(file('service.log'),'a');
  const original = process.env.HOSTENV_UI;
  const changed = file('release');
  fs.cpSync(original,changed,{recursive:true});
  fs.chmodSync(changed,0o755);
  const updated = JSON.parse(fs.readFileSync(original+'/release.json'));
  const css = fs.readFileSync(original+'/'+updated.style,'utf8')+'\n#connection{border-bottom:1px solid teal}';
  updated.style = createHash('sha256').update(css).digest('hex')+'.css';
  fs.writeFileSync(changed+'/'+updated.style,css);
  fs.writeFileSync(changed+'/'+updated.style+'.gz',gzipSync(css));
  fs.unlinkSync(changed+'/release.json');
  fs.writeFileSync(changed+'/release.json',JSON.stringify(updated));
  const current = file('current');
  function publish(target) {
    fs.symlinkSync(target,file('next'));
    fs.renameSync(file('next'),current);
  }
  publish(original);
  const config = JSON.parse(fs.readFileSync(file('config.json')));
  const run = (args,release = original) => spawn(process.env.WEBHOOK_TEST_SERVICE,
    [...args,'--config',file('config.json')],{stdio:['ignore',log,log],env:{...process.env,HOSTENV_UI:release}});
  let worker = run(['--worker']);
  let service;
  const stop = async child => {
    if (!child || child.exitCode !== null || child.signalCode) return;
    const exit = once(child,'exit');
    child.kill();
    const timer = setTimeout(() => child.kill('SIGKILL'),15000);
    await exit;
    clearTimeout(timer);
  };
  const restart = async (release=current,base='/ui') => {
    await stop(service);
    fs.writeFileSync(file('config.json'),JSON.stringify({...config,uiBasePath:base}));
    service = run([],release);
    await until(() => {
      if (service.exitCode !== null) assert.fail(fs.readFileSync(file('service.log'),'utf8').slice(-1200));
      if (!fs.existsSync(file('service.sock'))) return false;
      try { return curl('http://localhost'+(base==='/'?'':base)+'/login') === '200'; } catch { return false; }
    },'The web service did not restart.');
  };
  const requests = [];
  let block;
  const {proxy,origin,disconnect} = await require('./browser-proxy.cjs')(dir,(req,res) => {
    requests.push(req.url);
    if (block && req.url.endsWith(block)) { res.destroy(); return true; }
  });
  const browser = await chromium.launch({executablePath:process.env.CHROMIUM});
  const context = await browser.newContext();
  const errors = [];
  await context.addInitScript(interruptions);
  const session = value => context.addCookies([{name:'hostenv_session',value,url:origin}]);
  const tab = async path => {
    const page = await context.newPage();
    page.on('pageerror',e => { errors.push(e.message); console.error(e); });
    page.setDefaultTimeout(25000);
    await page.goto(origin+path);
    return page;
  };
  const connected = page => page.locator('#state').filter({hasText:'Connected.'}).waitFor();
  const saved = async page => (await page.evaluate(database))[0]?.copy;
  const has = async (page,name) => (await saved(page))?.view.projects.some(row => row.includes(name));
  const update = label => db("UPDATE repository.repository_paths SET path='acme/"+label+"' WHERE repository_id=(SELECT id FROM repository.repositories WHERE external_repository_id='1')");
  const check = async (page,name) => {
    const start = Date.now();
    await page.locator('table.sites').getByText(/fixture\/acme__site/).first().waitFor();
    const metrics = await page.evaluate(() => ({
      bytes:performance.getEntriesByType('resource').filter(e=>e.name.includes('/app/')).reduce((n,e)=>n+e.transferSize,0),
      elapsed:Math.round(performance.now())
    }));
    console.log(name,metrics);
    assert(Date.now()-start < 25000);
    return metrics;
  };
  try {
    await restart();
    await session('admin');
    const first = await tab('/ui');
    const cold = await check(first,'First visit');
    assert(cold.bytes > 100000);
    await connected(first);
    await first.evaluate(async () => navigator.serviceWorker.ready.then(() => true));
    await until(()=>has(first,'acme/site'),'The first snapshot did not include the registered project.');
    const release = JSON.parse(fs.readFileSync(original+'/release.json'));
    const manifest = await first.evaluate(async () => (await fetch(document.querySelector('[rel=manifest]').href)).json());
    assert.equal(manifest.scope,'/ui');
    assert.equal(manifest.start_url,'/ui');
    assert.deepEqual(manifest.icons.map(i=>i.sizes),['192x192','512x512']);
    assert(!JSON.stringify(await first.evaluate(database)).match(/fixture-token|csrf|fixture-oauth-token|password|reviewToken/));
    const files = await first.evaluate(async () => (await (await caches.open((await caches.keys())[0])).keys()).map(r=>new URL(r.url).pathname));
    assert.deepEqual(files.sort(),['/ui/index.html','/ui/manifest.webmanifest',
      ...['wasm','script','style','small','large'].map(k=>'/ui/app/'+release[k])].sort());
    const device = 'e'.repeat(64);
    const workstation = await tab('/api/v1/authorise?device='+device);
    await workstation.getByRole('button',{name:'Allow administration from this workstation'}).click();
    await workstation.getByText(/Access granted/).waitFor();
    assert.equal(db("SELECT count(*) FROM identity.workstations WHERE revoked_at IS NULL AND device='"+device+"'"),'1');
    await workstation.getByRole('link',{name:'Review workstation access'}).click();
    await workstation.getByRole('button',{name:'Revoke access'}).click();
    await workstation.getByText('Access revoked.').waitFor();
    assert.equal(db("SELECT count(*) FROM identity.workstations WHERE revoked_at IS NULL AND device='"+device+"'"),'0');
    await workstation.close();
    await first.evaluate(()=>{window.hold=true;});
    await first.getByRole('link',{name:'Repository access',exact:true}).first().click();
    await first.waitForURL(origin+'/ui/repository-access');
    assert.equal(await first.getByRole('button',{name:'Deploy',exact:true}).count(),0);
    await first.evaluate(()=>release());
    await first.locator('#permissions-form').waitFor();
    assert.match(await first.locator('#state').innerText(),/Publisher .* · [a-f0-9]{40}/);
    const shell = await (await context.request.get(origin+'/ui/repository-access')).text();
    assert(!shell.includes('permissions-form') && !shell.includes('acme/site'));
    assert.equal((await context.request.post(origin+'/ui/deployment',{form:{action:'retry'}})).status(),404);
    await first.close();

    await context.addInitScript(() => { window.hold = sessionStorage.getItem('hold') === 'yes'; });
    const page = await tab('/ui?access=checked');
    await connected(page);
    const warm = await check(page,'Return visit');
    assert.equal(warm.bytes,0);
    await page.evaluate(()=>sessionStorage.setItem('hold','yes'));
    const sent = [], received = [];
    page.on('websocket',ws=>{
      ws.on('framesent',({payload})=>sent.push(JSON.parse(payload)));
      ws.on('framereceived',({payload})=>received.push(JSON.parse(payload)));
    });
    await page.reload();
    await page.locator('#deployment').getByText(/acme\/site/).first().waitFor();
    assert.match(await page.locator('#state').innerText(),/Checking for changes.*Saved/);
    assert.equal(await page.getByRole('button',{name:'Deploy',exact:true}).count(),0);
    await page.waitForFunction(()=>!!window.acknowledge);
    await page.evaluate(()=>acknowledge());
    await until(()=>sent.some(m=>m.command?.tag==='Watch'),'Authentication did not start the subscription.');
    await page.locator('#deployment').getByText(/acme\/site/).first().waitFor();
    assert(await page.getByText('Loading…',{exact:true}).isHidden());
    const servers = await tab('/ui/host-keys');
    await connected(servers);
    db("SELECT fixture.add_project('acme','added','gitlab.test',77,'https://gitlab.test/acme/added','acme/added','acme__added','project-'||lpad('77',48,'0'))");
    await until(()=>has(servers,'acme/added'),'Another tab missed the new project.');
    await page.evaluate(()=>{ sessionStorage.clear(); window.duplicate = true; release(); });
    await connected(page);
    await page.locator('table.sites').getByText(/acme\/added/).first().waitFor();
    assert.equal((await saved(page)).view.projects.filter(p=>p.includes('acme/added')).length,1);
    db("UPDATE repository.projects SET retired_at=now() WHERE flake_input='acme__added'");
    await until(async()=>!(await has(page,'acme/added')),'The project removal did not reach storage.');
    await page.locator('table.sites').getByText(/acme\/added/).waitFor({state:'detached'});
    // Hold one subscription while another tab advances the same provider feed.
    const overviews = () => sent.filter(m=>m.command?.contents?.tag==='GetOverview').length;
    const beforeReplay = overviews();
    const messages = received.length;
    await page.evaluate(()=>{window.duplicate=false; window.pauseWatch=true;});
    disconnect();
    await page.waitForFunction(()=>!!window.continueWatch);
    for (let i=1;i<=13;i++) {
      const name = 'replay-'+i+'-site';
      update(name);
      await until(()=>has(servers,name),'The other tab missed '+name);
    }
    await page.evaluate(()=>continueWatch());
    await connected(page);
    await page.locator('#administration[data-ready]').waitFor();
    assert(received.slice(messages).filter(([,reply])=>reply.tag==='Changes').length>=13);
    assert.equal(overviews()-beforeReplay,1);
    assert(!received.slice(messages).some(([,reply])=>reply.tag==='Refused'));
    await servers.close();
    console.log('Replayed 13 changes with one dashboard refresh.');
    console.log('Checked changes during loading, repeat delivery and removal.');

    await page.evaluate(()=>{ window.abortWrite=true; });
    const previous = (await saved(page)).cursor;
    const savedTime = async () => (await page.locator('#state').innerText()).match(/Saved (.*?)\. Last contact/)[1];
    const beforeAbort = await savedTime();
    update('interrupted');
    await page.locator('#storage').getByText(/Using memory/).waitFor();
    assert.equal((await saved(page)).cursor,previous);
    assert.equal(await savedTime(),beforeAbort);
    await page.evaluate(()=>{ window.abortWrite=false; });
    disconnect();
    await until(()=>has(page,'interrupted'),'Interrupted transaction was not recovered.');
    await page.evaluate(()=>{ window.gap=true; });
    update('gap');
    await until(async()=>!await page.evaluate(()=>window.gap),'The expected batch was not received.');
    update('recovered');
    await until(()=>has(page,'recovered'),'The gap did not trigger a fresh snapshot.');
    assert.equal(sent.filter(m=>m.command?.tag==='Watch').at(-1).command.contents,null);
    const fresh = await connect();
    await fresh.next();
    fresh.send('fresh',{tag:'Watch',contents:null});
    const [,snapshot] = await fresh.next();
    assert.equal(snapshot.tag,'View');
    const synchronised = await saved(page);
    assert.deepEqual(synchronised.view.projects,snapshot.contents[1].projects);
    assert.deepEqual(synchronised.view.servers,snapshot.contents[1].servers);
    assert.deepEqual(synchronised.view.deployments,snapshot.contents[1].deployments);
    fresh.ws.close();
    await page.evaluate(database,'expire');
    await page.reload();
    await connected(page);
    await until(async()=>(await saved(page)).cursor !== 'expired.4','Expired cursor was reused.');
    await page.evaluate(database,'old');
    await page.reload();
    await connected(page);
    assert(await has(page,'recovered'));
    assert(!(await has(page,'obsolete')));
    assert(received.some(([,msg])=>msg.tag==='Changes'));
    console.log('Checked atomic writes, gaps, stale cursors and older browser records.');

    await page.evaluate(database,'different-provider');
    await page.evaluate(()=>{sessionStorage.hold='yes';});
    await page.reload();
    await page.locator('#state').filter({hasText:/Checking for changes/}).waitFor();
    await page.waitForFunction(()=>window.hold);
    await page.evaluate(database);
    assert.equal(await page.getByText('another provider').count(),0);
    assert(await page.locator('#deployment').isHidden());
    await page.evaluate(database,'clear');
    await page.evaluate(()=>{sessionStorage.clear(); release();});
    await connected(page);
    await until(()=>has(page,'recovered'),'The authorised account did not recover its own records.');
    await page.evaluate(()=>{sessionStorage.slow = 'yes';});
    await page.goto(origin+'/ui/login');
    update('newer');
    await page.goto(origin+'/ui/generation');
    await connected(page);
    await page.locator('#deployment').getByText(/acme\/newer/).waitFor();
    await page.waitForFunction(()=>!!window.finishRead);
    await page.evaluate(()=>{sessionStorage.removeItem('slow'); finishRead();});
    await page.evaluate(()=>new Promise(done=>requestAnimationFrame(()=>requestAnimationFrame(done))));
    assert.equal(await page.locator('#deployment').getByText(/acme\/recovered/).count(),0);
    await page.evaluate(()=>{sessionStorage.noDB = 'yes';});
    await page.reload();
    await connected(page);
    await page.locator('#storage').getByText(/Using memory/).waitFor();
    update('memory');
    await page.locator('#deployment').getByText(/acme\/memory/).waitFor();
    await page.evaluate(()=>sessionStorage.clear());
    await page.reload();
    console.log('Checked a late saved copy and a session without IndexedDB.');
    await connected(page);
    const deploy = page.getByRole('button',{name:'Deploy',exact:true});
    await deploy.waitFor();
    const request = page.getByLabel('Request identifier');
    await request.fill('bad request');
    await page.getByRole('button',{name:'Follow request'}).click();
    await page.getByText(/letters, numbers, hyphens and underscores/).waitFor();
    assert(!sent.some(m=>m.command?.tag==='Follow' && m.command.contents[0]==='bad request'));
    await request.fill('');
    write('hold-check');
    write('unhealthy');
    await page.evaluate(()=>{ window.lose=true; });
    await deploy.click();
    await until(()=>fs.existsSync(file('verifying')),'Deployment did not reach the second server. '+db('SELECT result FROM provider_request'));
    const requestId = db('SELECT id FROM provider_request');
    assert(requestId);
    const activations = () => fs.readFileSync(file('activated'),'utf8').trim().split('\n');
    const targets = activations();
    await page.locator('#state').filter({hasText:/Checking the outcome/}).waitFor();
    assert(await deploy.isDisabled());
    await page.locator('#deployment').getByText(/acme\/memory/).waitFor();
    assert.match(await page.locator('#state').innerText(),/Saved .*Last contact/);
    await restart();
    await page.evaluate(()=>release());
    await connected(page);
    await until(()=>sent.some(m=>m.command?.tag==='Follow' && m.command.contents[0]===requestId),
      'The browser did not look up the original request.');
    const prior = await page.locator('meta[name=release]').getAttribute('content');
    fs.copyFileSync(file('rotated-key.pub'),file('offered-key.pub'));
    const review = await tab('/ui/host-keys#identities');
    await connected(review);
    await review.locator('#server-list a').first().click();
    const row = review.locator('#server-reviews .server:visible');
    await row.getByText(/I know why the key changed/).click();
    const field = row.locator('[name=console]').first();
    const earlier = await row.locator('.comparison').first().evaluate(form => {
      const data = new FormData(form);
      data.set('action','approve');
      data.set('console',data.get('fingerprint'));
      return [...data];
    });
    const known = () => fs.readFileSync(file('home/.ssh/known_hosts'),'utf8');
    const before = known();
    fs.copyFileSync(file('later-key.pub'),file('offered-key.pub'));
    const notice = review.locator('#refresh-message');
    await notice.getByText(/Earlier fingerprints/).waitFor();
    const fingerprint = await row.locator('[name=fingerprint]').first().inputValue();
    const old = new Map(earlier).get('fingerprint');
    assert.notEqual(fingerprint,old);
    assert((await notice.innerText()).includes(old) && (await notice.innerText()).includes(fingerprint));
    await row.getByText(/I know why the key changed/).click();
    await field.fill('still comparing');
    const newRelease = async () => page.evaluate(async () => {
      const reg = await navigator.serviceWorker.ready;
      await reg.update();
      if (!reg.waiting && !reg.installing) await new Promise(resolve=>setTimeout(resolve,200));
      if (reg.installing) {
        const worker = reg.installing;
        await new Promise(resolve => worker.addEventListener('statechange',() => {
          if (['installed','redundant'].includes(worker.state)) resolve();
        }));
      }
      return !!reg.waiting;
    });
    const downloads = requests.length;
    block = updated.style;
    publish(changed);
    assert.equal(await newRelease(),false);
    console.log("Interrupted the new stylesheet download.");
    assert.equal(await field.inputValue(),'still comparing');
    block = null;
    await page.bringToFront();
    await newRelease();
    console.log("Second download finished.");
    await page.locator('#later').click();
    await page.locator('#upgrade').waitFor({state:'hidden'});
    assert.equal(await field.inputValue(),'still comparing');
    await page.evaluate(()=>dispatchEvent(new Event('focus')));
    await page.locator('#restart').click();
    await page.getByText(/Finish or cancel the open review/).waitFor();
    assert.equal(await field.inputValue(),'still comparing');
    assert(!requests.slice(downloads).some(path=>path.endsWith('.wasm')));
    await review.getByRole('link',{name:'Back to server identities',exact:true}).click();
    await review.locator('#identities:visible').waitFor();
    await review.goto(origin+'/ui/host-keys#authorise');
    await review.locator('#authorise:visible').waitFor();
    await page.locator('#restart').click();
    await page.locator('#update').filter({hasText:'Deployment key publication'}).waitFor();
    await review.getByRole('link',{name:'Back to servers',exact:true}).click();
    await review.locator('#overview:visible').waitFor();
    const approval = await tab('/api/v1/authorise?device='+device);
    await approval.getByRole('button',{name:'Allow administration from this workstation'}).waitFor();
    await page.locator('#restart').click();
    await page.locator('#update').filter({hasText:'Workstation access'}).waitFor();
    await approval.close();
    fs.copyFileSync(file('first-key.pub'),file('offered-key.pub'));
    const switchRelease = async version => {
      await page.locator('#restart').click();
      await page.waitForFunction(v=>document.querySelector('meta[name=release]')?.content!==v,version);
      await connected(page);
      await page.locator('#deployment pre').filter({hasText:/node1/}).waitFor();
      assert.equal(sent.filter(m=>m.command?.tag==='Submit').length,1);
      return page.locator('meta[name=release]').getAttribute('content');
    };
    console.log('Finished the review.');
    const newer = await switchRelease(prior);
    await review.close();
    publish(original);
    await newRelease();
    assert.equal(await switchRelease(newer),prior);
    console.log('Checked interrupted installation, cross-tab review, restart and rollback during deployment.');
    const incompatible = file('incompatible');
    fs.cpSync(original,incompatible,{recursive:true});
    fs.chmodSync(incompatible,0o755);
    fs.unlinkSync(incompatible+'/release.json');
    fs.writeFileSync(incompatible+'/release.json',JSON.stringify({...release,protocol:2}));
    publish(incompatible);
    await newRelease();
    await page.locator('#restart').click();
    const versionError = page.locator('#state').filter({hasText:/protocol 2.*compatible/});
    await versionError.waitFor();
    assert((await versionError.innerText()).includes(requestId));
    assert(await page.locator('#deployment').isHidden());
    assert.equal(db('SELECT count(*) FROM provider_request'),'1');
    const unsupported = await page.locator('meta[name=release]').getAttribute('content');
    publish(original);
    await newRelease();
    assert.equal(await switchRelease(unsupported),prior);
    assert.deepEqual(activations(),targets);
    console.log('Recovered the outstanding request after an incompatible release.');
    remove('hold-check');
    await until(()=>db('SELECT success FROM provider_request')==='f','The failing HTTP check did not fail the request.');
    await page.locator('#deployment pre').filter({hasText:/HTTP status 503/}).waitFor();
    const stale = await connect();
    await stale.next();
    const savedKey = Object.fromEntries(earlier);
    stale.send('earlier',{tag:'Admin',contents:{tag:'TrustHostKey',contents:[
      savedKey.server,savedKey.review,savedKey.fingerprint,{tag:'Console',contents:savedKey.console}]}});
    assert.match(JSON.stringify(await stale.next()),/Compare the current fingerprints again/);
    stale.ws.close();
    assert.equal(known(),before);
    // Neither tab has seen the other submission when its connection drops.
    const second = await tab('/ui/generation');
    await connected(second);
    const again = page.getByRole('button',{name:'Submit the same request again'});
    const stopFollowing = page.getByRole('button',{name:'Stop following this request'});
    for (const client of [page,second]) {
      await client.evaluate(()=>{window.drop=true;});
      await client.getByRole('button',{name:'Prepare generation'}).click();
      await client.getByRole('button',{name:'Submit the same request again'}).waitFor();
    }
    const missing = (await page.evaluate(database))[0].requests;
    assert.equal(missing.length,2);
    await second.close();
    await page.evaluate(()=>sessionStorage.clear());
    await page.reload();
    await connected(page);
    for (const id of missing) {
      await request.fill(id);
      await page.getByRole('button',{name:'Follow request'}).click();
      await again.waitFor();
      assert.match(await page.locator('#deployment').innerText(),/Prepare a generation at revision/);
      await stopFollowing.click();
      await until(async()=>!(await page.evaluate(database))[0].requests.includes(id),'Stopped request is still pending.');
    }
    await page.reload();
    await connected(page);
    await page.locator('#deployment button:enabled').first().waitFor();
    assert.equal(await again.count(),0);
    assert(await deploy.isEnabled());
    assert.equal(db('SELECT count(*) FROM provider_request'),'1');
    console.log('Recovered both saved proposals by identifier and stopped following missing requests.');

    // A second request starts at a later database sequence number.
    const targetChoice = page.getByLabel('Deploy to');
    await targetChoice.selectOption({label:'node1'});
    await page.evaluate(()=>{window.drop=true;});
    await page.getByRole('button',{name:'Preview changes'}).click();
    await again.waitFor();
    assert.equal(db('SELECT count(*) FROM provider_request'),'1');
    const dropped = await page.evaluate(()=>window.dropped);
    // A session can start before the worker has checked the publisher.
    let checkingPublisher = false;
    await page.route('**/ui/session',async route => {
      const response = await route.fetch();
      checkingPublisher = true;
      await route.fulfill({response,json:{...await response.json(),publisher:'unknown'}});
    },{times:1});
    await page.reload();
    await connected(page);
    assert(checkingPublisher);
    await again.waitFor();
    assert(await deploy.isDisabled());
    assert.equal(db('SELECT count(*) FROM provider_request'),'1');
    // Let the worker finish, then deliver the older IndexedDB read.
    await page.evaluate(()=>{sessionStorage.slow='yes'; window.lose=true;});
    await again.click();
    await page.waitForFunction(()=>window.hold && !!window.finishRead);
    await page.evaluate(()=>release());
    await until(()=>sent.some(m=>m.command?.tag==='Submit' && m.identifier===dropped.identifier),
      'Retry did not use the original request identifier.');
    assert.deepEqual(sent.find(m=>m.command?.tag==='Submit' && m.identifier===dropped.identifier),dropped);
    await page.locator('#deployment pre').filter({hasText:/Authority completed/}).waitFor();
    await page.locator('#deployment header').getByText('Completed.').waitFor();
    await page.locator('#deployment').getByText(/Verification failed/).first().waitFor();
    const records = (await saved(page)).view.deployments.join('\n');
    assert(records.includes(requestId) && records.includes('Confirmed node1.') && records.includes('Outstanding node2.'),records);
    assert.match(records,/Verification failed at \d{4}-\d\d-\d\d .* UTC/);
    assert.match(records,/Last confirmed .* at \d{4}-\d\d-\d\d .* UTC/);
    assert.doesNotMatch(records,/manual verification-check|HTTP status 503/);
    assert.deepEqual(activations(),targets);
    assert.equal(sent.filter(m=>m.command?.tag==='Submit' && m.command.contents[1].tag==='Deploy').length,1);
    const cli = await connect();
    await cli.next();
    cli.send('status',{tag:'Status'});
    assert((await cli.next())[1].contents[1].deployments.some(s=>s.includes(requestId)));
    cli.ws.close();
    console.log('Recovered the lost acknowledgement and verification failure without repeating activation.');

    const cancel = page.getByRole('button',{name:'Cancel review'});
    await cancel.waitFor();
    const prepared = db("SELECT prepared_generation FROM provider_request WHERE prepared_generation IS NOT NULL");
    assert.match(prepared,/^[a-zA-Z0-9]+-hostenv-provider$/);
    const reviews = async () => (await page.evaluate(database))[0]?.reviews ?? [];
    await until(async()=>(await reviews()).length===1,'The completed review was not saved.');
    const [savedReview] = await reviews();
    await page.evaluate(()=>{sessionStorage.removeItem('slow'); finishRead();});
    await until(()=>deploy.isEnabled(),'The delayed lookup did not finish.');
    assert.equal(await page.getByText(/Outstanding requests/).count(),0);
    assert.equal((await page.evaluate(database))[0].requests.length,0);
    assert.equal(savedReview.identifier,dropped.identifier);
    assert.equal(savedReview.publisher,'service');
    assert.equal(savedReview.generation,prepared);
    assert.deepEqual(savedReview.target,{tag:'Server',contents:'node1'});
    await page.reload();
    await connected(page);
    await cancel.waitFor();
    assert.equal(await targetChoice.inputValue(),'node1');
    assert.equal(await page.getByLabel('Generation').inputValue(),prepared);
    assert(await targetChoice.isDisabled());
    // A new browser session can have IndexedDB but no per-tab selection.
    await page.evaluate(()=>sessionStorage.clear());
    await page.reload();
    await connected(page);
    const resumeReview = page.getByRole('button',{name:'Resume review'});
    await resumeReview.waitFor();
    assert.equal(await deploy.count(),0);
    await resumeReview.click();
    await page.getByRole('button',{name:'Show preview output'}).click();
    await page.locator('#deployment pre').filter({hasText:/Deployment targets node1/}).waitFor();
    await page.locator('#deployment header').getByText('Completed.').waitFor();
    assert.equal(await targetChoice.inputValue(),'node1');
    assert.equal(await page.getByLabel('Generation').inputValue(),prepared);
    // Losing the branch temporarily must preserve both the preview and its scope.
    fs.renameSync(file('repository'),file('unavailable'));
    try {
      await restart();
      await page.locator('#state').filter({hasText:'Revision unavailable'}).waitFor();
      await connected(page);
      await page.getByText(/Wait for the check to succeed/).waitFor();
      assert.equal(await page.getByText(/Preview the changes again before deploying/).count(),0);
      assert(await deploy.isDisabled());
      await page.locator('#deployment pre').filter({hasText:/Deployment targets node1/}).waitFor();
    } finally {
      fs.renameSync(file('unavailable'),file('repository'));
    }
    await restart();
    await until(()=>deploy.isEnabled(),'The same revision did not restore the reviewed deployment.');
    await page.locator('#deployment pre').filter({hasText:/Deployment targets node1/}).waitFor();

    // An incompatible application must let the operator restart to recover a review.
    await page.route('**/ui/session',async route=>{
      const response = await route.fetch();
      await route.fulfill({response,json:{...await response.json(),protocols:[2]}});
    },{times:1});
    await page.reload();
    await page.locator('#state').filter({hasText:/protocol 1.*compatible/}).waitFor();
    assert(await page.locator('#deployment').isHidden());
    publish(changed);
    assert(await newRelease());
    await page.locator('#restart').click();
    await page.waitForFunction(v=>document.querySelector('meta[name=release]')?.content!==v,prior);
    await connected(page);
    await cancel.waitFor();
    assert.equal(await targetChoice.inputValue(),'node1');
    const compatible = await page.locator('meta[name=release]').getAttribute('content');
    publish(original);
    assert(await newRelease());
    await page.locator('#restart').click();
    await page.locator('#update').filter({hasText:'Deployment preview'}).waitFor();
    assert.equal(await page.locator('meta[name=release]').getAttribute('content'),compatible);
    assert.equal(await targetChoice.inputValue(),'node1');
    await cancel.click();
    await until(async()=>(await reviews()).length===0,'Cancellation left the deployment review in IndexedDB.');
    await page.locator('#restart').click();
    await page.waitForFunction(v=>document.querySelector('meta[name=release]')?.content!==v,compatible);
    await connected(page);
    assert.equal(await cancel.count(),0);
    assert.equal(db('SELECT count(*) FROM provider_request'),'2');
    assert.deepEqual(activations(),targets);
    console.log('Recovered a single-server review, deferred a release until cancellation and avoided a second submission.');

    for (const clear of ['files','data','both']) {
      if (clear !== 'data') await page.evaluate(async()=>Promise.all((await caches.keys()).map(k=>caches.delete(k))));
      if (clear !== 'files') await page.evaluate(database,'clear');
      await page.goto(origin+'/ui/deployments');
      await connected(page);
      await page.locator('#administration').getByText(new RegExp(requestId)).first().waitFor();
      await until(async()=>(await saved(page))?.view.deployments.some(s=>s.includes(requestId)),'History did not recover after clearing '+clear);
    }
    console.log('Restored files, records and both stores independently.');

    // Damage one submitted preview while the worker is stopped. The
    // administrator must be able to inspect and resume the original.
    await stop(worker);
    const repair = await connect();
    await repair.next();
    repair.send('repair-preview',{tag:'Submit',contents:[dropped.command.contents[0],
      {tag:'Preview',contents:{tag:'Server',contents:'node1'}}]});
    assert.equal((await repair.next())[1].tag,'Accepted');
    repair.ws.close();
    const operation = "SELECT provider_id,operation_id FROM deployment.client_requests WHERE public_request_id='repair-preview'";
    const match = ' WHERE (provider_id,operation_id) IN ('+operation+')';
    assert.equal(db('DELETE FROM deployment.previews'+match+' RETURNING server_name'),'node1');
    worker = run(['--worker']);
    const holds = 'SELECT count(*) FROM deployment.holds'+match+" AND reason='inspection' AND released_at IS NULL";
    await until(()=>db(holds)==='1','The worker did not isolate the damaged preview.');
    await page.reload();
    await connected(page);
    const panel = page.locator('section').filter({has:page.getByRole('heading',{name:'Request paused'})}).last();
    await panel.getByText(/Request repair-preview/).first().waitFor();
    db('INSERT INTO deployment.previews(provider_id,operation_id,server_name) SELECT provider_id,operation_id,\'node1\' FROM ('+operation+') AS original');
    await panel.getByRole('button',{name:'Recheck request'}).click();
    await until(()=>db(holds)==='0','The repair did not release the inspection hold.');
    await until(()=>db("SELECT outcome FROM deployment.operations WHERE (provider_id,id) IN ("+operation+")")==='succeeded','The repaired preview did not finish.');
    assert.equal(db('SELECT count(*) FROM deployment.attempts'+match),'1');
    assert.deepEqual(activations(),targets);
    console.log('Rechecked and completed the original preview after repairing its saved scope.');

    const other = await tab('/ui');
    await connected(other);
    await page.evaluate(()=>{window.hold=true;});
    update('late');
    await until(()=>has(other,'late'),'The second tab missed an update.');
    await other.getByRole('link',{name:'Sign out'}).click();
    // The notification to other tabs precedes the HTTP sign-out request.
    // Let the service finish before changing the browser's session cookie.
    await other.waitForURL(origin+'/ui/login');
    assert.equal(db("SELECT count(*) FROM sessions WHERE id='admin'"),'0');
    assert.equal(db("SELECT count(*) FROM sessions WHERE id='user'"),'1');
    await page.locator('#login').waitFor();
    await page.evaluate(()=>release());
    assert.deepEqual(await page.evaluate(database),[]);
    assert(!await page.locator('#deployment').isVisible());
    await session('user');
    await page.reload();
    await page.getByRole('heading',{name:'Access denied'}).waitFor();
    await page.getByRole('link',{name:'Sign out'}).waitFor();
    assert.deepEqual(await page.evaluate(database),[]);
    await other.close();
    db("INSERT INTO identity.sessions(session_key,user_id,csrf_token,expires_at) SELECT 'new',person,'replacement',now()+interval '1 day' FROM users WHERE username='admin'");
    await session('new');
    await page.reload();
    await connected(page);
    const previousAccount = await page.evaluate(database);
    assert(previousAccount.length);
    // Hold a successful lookup for the old account until the new one is active.
    const delayed = await context.newPage();
    let finishLookup;
    await delayed.addInitScript(()=>{sessionStorage.hold='yes'; window.hold=true;});
    await delayed.route('**/ui/session',async route=>{
      const response = await route.fetch();
      assert.equal((await response.json()).name,'admin');
      await new Promise(resolve=>{finishLookup=resolve;});
      await route.fulfill({response});
    },{times:1});
    await delayed.goto(origin+'/ui');
    await until(()=>!!finishLookup,'The initial session lookup did not start.');
    db("UPDATE identity.provider_memberships SET role='admin' WHERE user_id=(SELECT person FROM fixture.users WHERE username='user')");
    await session('user');
    const replacement = await context.newPage();
    await replacement.addInitScript(()=>{sessionStorage.hold='yes'; window.hold=true;});
    await replacement.goto(origin+'/ui');
    await page.locator('#login').waitFor();
    await until(async()=>!(await replacement.evaluate(database)).length,'The previous account copy was not cleared.');
    assert(await replacement.locator('#deployment').isHidden());
    await replacement.evaluate(()=>release());
    await connected(replacement);
    await until(()=>has(replacement,'late'),'The replacement account did not save its records.');
    finishLookup();
    await delayed.evaluate(()=>release());
    await connected(delayed);
    assert.match(await delayed.locator('#state').innerText(),/^user ·/);
    assert.match(await replacement.locator('#state').innerText(),/^user ·.*Connected/);
    assert(await has(replacement,'late'));
    await delayed.close();
    await replacement.getByRole('link',{name:'Sign out'}).click();
    await replacement.waitForURL(origin+'/ui/login');
    await replacement.close();
    await session('new');
    await page.reload();
    await connected(page);
    db("UPDATE identity.provider_memberships SET role='user' WHERE user_id=(SELECT person FROM fixture.users WHERE username='admin')");
    await page.locator('#login').waitFor();
    await until(async()=>!(await page.evaluate(database)).length,'The withdrawn account retained a saved copy.');
    db("UPDATE identity.provider_memberships SET role='admin' WHERE user_id=(SELECT person FROM fixture.users WHERE username='admin')");
    db("UPDATE identity.sessions SET expires_at=now()+interval '12 seconds' WHERE session_key='new'");
    await page.reload();
    await connected(page);
    await context.setOffline(true);
    // A browser in a network namespace may already consider itself offline.
    disconnect();
    await page.locator('#state').filter({hasText:/Offline|Reconnecting/}).waitFor();
    await page.locator('#deployment').getByText(/acme\/late/).waitFor();
    assert.equal(await deploy.count(),0);
    await page.locator('#login').waitFor();
    assert(await page.locator('#deployment').isHidden());
    await page.reload();
    await page.locator('#state').filter({hasText:/Reconnecting/}).waitFor();
    assert(await page.locator('#deployment').isHidden());
    await context.setOffline(false);
    await page.close();
    console.log('Checked sign-out, late replies, withdrawal, offline expiry and offline relaunch.');
    db("INSERT INTO identity.sessions(session_key,user_id,csrf_token,expires_at) SELECT 'phone',person,'phone-test',now()+interval '1 day' FROM users WHERE username='admin'");
    await restart(incompatible,'/management');
    await session('phone');
    const mismatch = await tab('/management/deployments');
    await mismatch.locator('#state').filter({hasText:/protocol 2.*compatible/}).waitFor();
    assert(await mismatch.locator('#deployment').isHidden());
    assert.equal(db('SELECT count(*) FROM provider_request'),'3');
    await mismatch.close();
    await restart(current,'/management');
    const mobile = await browser.newContext({isMobile:true,hasTouch:true,viewport:{width:375,height:700}});
    const small = await mobile.newPage();
    await small.goto(origin+'/management/deployments');
    await small.locator('#login').click();
    await small.waitForURL(origin+'/management/login');
    await mobile.addCookies([{name:'hostenv_session',value:'phone',url:origin}]);
    await small.goto(origin+'/management');
    await connected(small);
    await small.getByRole('heading',{name:'Deployments',exact:true}).waitFor();
    await small.locator('#administration').getByText(new RegExp(requestId)).first().waitFor();
    const scope = await small.evaluate(async () => (await navigator.serviceWorker.ready).scope);
    assert.equal(scope,origin+'/management');
    assert.equal((await (await mobile.request.get(origin+'/management/manifest.webmanifest')).json()).start_url,'/management');
    await mobile.close();
    await restart(current,'/');
    const root = await browser.newContext();
    const savedLink = await root.newPage();
    await savedLink.goto(origin+'/deployments');
    await savedLink.locator('#login').click();
    await savedLink.waitForURL(origin+'/login');
    await savedLink.getByRole('heading',{name:'Hostenv provider'}).waitFor();
    await root.addCookies([{name:'hostenv_session',value:'phone',url:origin}]);
    await savedLink.goto(origin+'/');
    await savedLink.getByRole('heading',{name:'Deployments',exact:true}).waitFor();
    await savedLink.goto(origin+'/generation');
    await savedLink.locator('#home').click();
    await savedLink.waitForURL(origin+'/');
    await savedLink.locator('table.sites').waitFor();
    await root.close();
    console.log('Checked sign-in return, a saved link and the manifest at a second base path with mobile emulation.');
    assert.deepEqual(errors,[]);
  } catch (error) {
    console.error(error);
    for (const tab of context.pages()) console.error(tab.url(),(await tab.locator('body').innerText()).slice(0,1100));
    console.error(db('SELECT id,result FROM provider_request'));
    throw error;
  } finally {
    remove('hold-check');
    await browser.close();
    proxy.close();
    await stop(service);
    await stop(worker);
    fs.closeSync(log);
  }
};
