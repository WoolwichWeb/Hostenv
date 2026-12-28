// Serve the packaged UI and intercept its socket inside a fresh browser.
// Responses to Follow come from the Haskell reader, including after reconnect.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const { chromium } = require(process.env.PLAYWRIGHT_CORE);
const ui = process.env.UI;
const release = require(ui + '/release.json');
const replies = JSON.parse(fs.readFileSync('replies.json'));
const suffix = JSON.parse(fs.readFileSync('suffix.json'));
const session = {
  service: 'pilot', name: 'Operator', account: 1, repository: 'https://git.example.test/org/provider',
  publisher: 'service', branch: 'main', active: true, protocols: [1]
};
const snapshot = {publisher: 'service', revision: 'a'.repeat(40), prepared: [], inventories: [],
  nodes: ['node-a'], profiles: [['shop','node-a']], projects: [], servers: [], deployments: []};

async function verify() {
  const browser = await chromium.launch({executablePath: process.env.CHROMIUM});
  const page = await browser.newPage({serviceWorkers: 'block'});
  const cursors = [];
  page.setDefaultTimeout(15000);
  try {
    const tags = {...release, manifest: '', base: '', release: 'pilot', error: ''};
    const html = fs.readFileSync(ui + '/index.html', 'utf8').replace(/@(\w+)@/g, (_,key) => tags[key]);
    await page.route('**/*', route => {
      const path = new URL(route.request().url()).pathname.slice(1);
      if (path === 'generation') return route.fulfill({body: html,contentType: 'text/html'});
      if (path === 'session') return route.fulfill({json: session});
      const mime = {[release.wasm]:'application/wasm',[release.script]:'text/javascript',[release.style]:'text/css'};
      if (mime[path]) return route.fulfill({path: ui + '/' + path, contentType: mime[path]});
      return route.fulfill({status:404});
    });
    await page.routeWebSocket('**/api/v1', socket => {
      const send = (key,reply) => socket.send(JSON.stringify([key,reply]));
      socket.onMessage(raw => {
        const msg = JSON.parse(raw);
        if (msg.tag === 'Browser') send('session',{tag:'Accepted'});
        if (msg.command?.tag === 'Watch') {
          send(msg.identifier,{tag:'View',contents:['pilot.1',snapshot]});
          send(msg.identifier,{tag:'Current',contents:'pilot.1'});
        }
        if (msg.command?.tag === 'Follow') {
          const [id,cursor] = msg.command.contents;
          assert.equal(id,'pilot');
          cursors.push(cursor);
          const batch = cursor === 0 ? replies.slice(0,3) : suffix;
          for (const reply of batch) send(msg.identifier,reply);
          if (cursor === 0) setTimeout(() => socket.close(),100);
        }
      });
    });
    await page.goto('https://pilot.example.test/generation#fixture');
    await page.getByLabel('Request identifier').fill('pilot');
    await page.getByRole('button',{name:'Follow request'}).click();
    await page.getByText('Completed.',{exact:true}).waitFor();
    assert.deepEqual(cursors,[0,replies[2].contents[0]]);
    assert.equal((await page.locator('#deployment pre').textContent()).trim(),
        replies.slice(0,-1).map(msg => msg.contents[1]).join('\n'));
    console.log('Browser resumed after the third message and displayed all six messages and the result.');
  } catch (error) {
    console.error('Cursors', cursors, await page.locator('body').innerText());
    throw error;
  } finally {
    await browser.close();
  }
}
verify().catch(error => { console.error(error); process.exitCode = 1; });
