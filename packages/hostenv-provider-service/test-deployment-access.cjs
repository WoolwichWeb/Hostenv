// Exercise the packaged UI on the fixture's Unix socket. No browser request
// reaches a public server and the fixture cookie stays in this process.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const http = require('node:http');
const { chromium } = require(process.env.PLAYWRIGHT_CORE);
const [dir, session, fingerprint] = process.argv.slice(2);
const plans = dir + '/managed-checkout/generated/plan.json';
const originalPlan = fs.readFileSync(plans);
const plan = JSON.parse(originalPlan);
const trust = dir + '/home/.ssh/known_hosts';
const original = fs.readFileSync(trust);
const key = name => fs.readFileSync(dir + '/' + name + '-key.pub', 'utf8').split(' ').slice(0,2).join(' ');
const server = n => '[node-' + n + '.access.test]:2222 ';
const read = path => fs.readFileSync(dir + '/' + path,'utf8').trim();

async function run() {
  const browser = await chromium.launch({ executablePath: process.env.CHROMIUM });
  const proxy = http.createServer((req, res) => {
    const upstream = http.request({socketPath:dir+'/service.sock',path:req.url,
      method:req.method,headers:req.headers}, response => {
      res.writeHead(response.statusCode,response.headers);
      response.pipe(res);
    });
    req.pipe(upstream);
  });
  await new Promise(resolve => proxy.listen(0,'127.0.0.1',resolve));
  const origin = 'http://127.0.0.1:' + proxy.address().port;
  try {
    const context = await browser.newContext({viewport:{width:320,height:800},permissions:['clipboard-read','clipboard-write']});
    await context.addCookies([{name:'hostenv_session', value:session, url:origin}]);
    const page = await context.newPage();
    const errors = [];
    page.on('pageerror', e => errors.push(e.message));
    page.setDefaultTimeout(16000);
    const noOverflow = async () => assert.deepEqual(await page.evaluate(() =>
      [...document.querySelectorAll('html, body, main, main *')].filter(el => el.clientWidth &&
        el.tagName !== 'PRE' && el.scrollWidth > el.clientWidth + 1).map(el => el.outerHTML.slice(0,100))), []);
    fs.appendFileSync(trust,server(20)+key('first')+'\n');
    await page.goto(origin+'/ui/host-keys');
    await page.getByRole('button',{name:'Preview deployment key change'}).press('Enter');
    await page.locator('#authorise > summary').getByText(/couldn’t add/).waitFor();
    assert.equal(await page.locator('.server').count(),20);
    assert.match(await page.locator('#identities > summary').innerText(), /19 server identities/);
    assert.equal(await page.locator('#authorise[open]').count(),1);
    assert.equal(await page.locator('.task[open]').count(),1);
    assert.equal(await page.getByText(/couldn’t add the key/).count(),1);
    assert.equal(await page.getByRole('button',{name:'Retry preview'}).count(),0);
    assert.ok(await page.locator('#public-key').isHidden());
    const recovery = await page.locator('#key-setup').innerText();
    for (const part of ['workstation','keys.nix','provider.deployPublicKeys','double quotes','once for all servers','open step 2']) assert.ok(recovery.includes(part),part);
    const copyKey = page.getByRole('button',{name:'Copy public key'});
    await copyKey.press('Enter');
    await page.getByText('Public key copied.',{exact:true}).waitFor();
    const clipboard = () => page.evaluate(() => navigator.clipboard.readText());
    const publicKey = read('managed-state/deployment-ssh/id_ed25519.pub');
    assert.equal(await clipboard(),publicKey);
    assert.equal(await page.locator('#manual[open]').count(),0);
    assert.ok(await copyKey.evaluate(el => el === document.activeElement));
    await page.locator('#manual > summary').press('Enter');
    assert.equal(await page.locator('#manual .key-line').textContent(),'"'+publicKey+'"');
    assert.deepEqual(await page.locator('#manual .command').allTextContents(),[
      'nix run .#hostenv-provider -- plan --dry-run',
      'nix run .#hostenv-provider -- plan && nix run .#hostenv-provider -- deploy'
    ]);
    await page.locator('#manual details > summary').press('Enter');
    const manual = await page.locator('#manual').innerText();
    for (const part of [JSON.parse(read('config.json')).repository.url,'main','keys.nix','node-20','root state.json']) assert.ok(manual.includes(part),part);
    await noOverflow();
    await page.getByRole('link',{name:'open step 2'}).press('Enter');
    await page.locator('#identities[open]').waitFor();
    assert.equal(await page.locator('.task[open]').count(),1);
    assert.equal(await page.locator('#servers .server').count(),19);
    assert.ok(await page.locator('#verified-list .server').isHidden());
    const row = page.locator('.server').first();
    const form = row.locator('form').first();
    assert.match(await row.innerText(),/Run this command on node-1[\s\S]*Paste the full line/);
    assert.ok(await form.locator('.fingerprint').isHidden());
    await page.locator('.server').nth(1).locator(':scope > summary').press('Enter');
    assert.ok(await form.isHidden());
    await row.locator(':scope > summary').press('Enter');
    assert.equal(await page.locator('.server[open]').count(),1);
    await form.getByText('Copy command').press('Enter');
    await page.waitForFunction(() => document.querySelector('form.comparison .copy span').textContent === 'Copied.');
    assert.equal(await clipboard(),'sudo ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub');
    await page.evaluate(() => Object.defineProperty(navigator,'clipboard',{value:undefined}));
    await page.locator('#authorise > summary').press('Enter');
    await copyKey.press('Enter');
    assert.ok(await page.locator('#public-key').isVisible());
    assert.equal(await page.evaluate(() => getSelection().toString()),publicKey);
    await page.locator('#identities > summary').press('Enter');
    const input = form.locator('textarea');
    const approve = form.locator('[type=submit]');
    const verify = () => form.getByText('Verify fingerprint').press('Enter');
    const checkComparison = async () => {
      const type = (el,pseudo) => el.evaluate((node,pseudo) => {
        const {fontFamily,fontSize,fontWeight,color} = getComputedStyle(node,pseudo);
        return {fontFamily,fontSize,fontWeight,color};
      },pseudo);
      const entry = await type(input);
      const hint = await type(input,'::placeholder');
      assert.equal(entry.fontSize,'16px');
      assert.equal(entry.fontWeight,'400');
      assert.equal(hint.fontWeight,'400');
      assert.notEqual(hint.color,entry.color);
      const command = await type(form.locator('.copy code'));
      assert.equal(command.fontSize,'15px');
      assert.equal(command.fontWeight,'400');
      assert.equal(command.fontFamily,entry.fontFamily);
      const button = await approve.boundingBox();
      for (const value of await row.locator('.fingerprint:visible').all()) {
        assert.deepEqual(await type(value),command);
        const box = await value.boundingBox();
        assert.ok(box.y + box.height <= button.y,'Show the fingerprints before approval');
        assert.ok(await value.evaluate(el => el.scrollHeight <= el.clientHeight + 1),'Show the entire fingerprint');
      }
    };
    for (const value of [fingerprint.slice(0,-1),fingerprint+' '+fingerprint,
      fingerprint.slice(0,20)+(fingerprint[20]==='X'?'Y':'X')+fingerprint.slice(21)]) {
      await input.fill(value);
      await verify();
      assert.ok(await approve.isHidden());
    }
    assert.match(await form.innerText(),/Fingerprints do not match/);
    for (const value of [fingerprint,'256 '+fingerprint+' node (ED25519)']) {
      await input.fill(value);
      await verify();
      assert.ok(await approve.isVisible());
      assert.equal(await form.locator('.fingerprint:visible').innerText(),fingerprint);
      assert.equal(await approve.innerText(),'Trust node-1');
      await checkComparison();
      assert.ok(await form.locator('.verify').isHidden());
      assert.ok(await form.locator('.match').evaluate(el => el === document.activeElement));
      await page.keyboard.press('Tab');
      assert.ok(await approve.evaluate(el => el === document.activeElement));
      await input.press('Backspace');
      assert.ok(await approve.isHidden());
      assert.ok(await form.locator('.verify').isVisible());
    }
    await form.getByText('Compare manually').press('Enter');
    assert.ok(await approve.isHidden());
    assert.ok(await input.isHidden());
    assert.ok(await form.locator('.verify').isHidden());
    assert.equal(await form.locator('.fingerprint:visible').innerText(),fingerprint);
    await form.getByRole('checkbox').press('Space');
    assert.ok(await approve.isVisible());
    await form.getByText('Paste instead').press('Enter');
    await input.fill(fingerprint);
    await verify();
    await input.focus();
    const rowId = await row.getAttribute('id');
    fs.writeFileSync(dir+'/allow-node-20.access.test','');
    await page.waitForFunction(() => document.querySelector('#checks > summary').innerText.includes('1 of 20 servers'));
    assert.equal(await page.locator('#authorise[data-done=yes]').count(),1);
    assert.equal(await page.locator('#identities[open]').count(),1);
    assert.ok(await input.evaluate(el => el === document.activeElement));
    assert.equal(await input.inputValue(),fingerprint);
    assert.equal(await row.getAttribute('id'),rowId);
    assert.ok(await approve.isVisible());
    const reopened = await context.newPage();
    await reopened.goto(origin+'/ui/host-keys');
    assert.equal(await reopened.locator('#identities[open]').count(),1);
    assert.equal(await reopened.locator('#authorise[open]').count(),0);
    await reopened.close();
    assert.ok(await input.evaluate(el => el === document.activeElement));
    await noOverflow();
    assert.deepEqual(fs.readFileSync(trust),Buffer.concat([original,Buffer.from(server(20)+key('first')+'\n')]));
    const stale = await form.evaluate(el => {
      const params = new URLSearchParams(new FormData(el));
      params.set('action','approve');
      return params.toString();
    });
    const changed = structuredClone(plan);
    changed.nodeConnections['node-1'].hostname = 'a-very-long-address-for-the-new-destination.access.test';
    fs.writeFileSync(plans,JSON.stringify(changed));
    await page.waitForFunction(id => !document.getElementById(id),rowId);
    const response = await context.request.post(origin+'/ui/host-keys',{form:Object.fromEntries(new URLSearchParams(stale))});
    assert.equal(response.status(),409);
    assert.deepEqual(fs.readFileSync(trust),Buffer.concat([original,Buffer.from(server(20)+key('first')+'\n')]));
    assert.equal(await input.inputValue(),'');
    assert.ok(await approve.isHidden());
    await noOverflow();
    fs.writeFileSync(plans,originalPlan);
    for (let i=1;i<20;i++) {
      if (i>2) fs.appendFileSync(trust,server(i)+key('first')+'\n');
      fs.writeFileSync(dir+'/allow-node-'+i+'.access.test','');
    }
    await page.goto(origin+'/ui/host-keys');
    await input.fill(fingerprint);
    await verify();
    await approve.press('Enter');
    const saved = page.locator('#notice .saved');
    await saved.waitFor();
    assert.match(await saved.innerText(),/saved the host key for node-1\. Next, verify node-2\./);
    assert.equal(await saved.locator('a').getAttribute('href'),'#'+await row.getAttribute('id'));
    await saved.locator('a').press('Enter');
    assert.match(await row.innerText(),/Run this command on node-2/);
    assert.equal(await input.inputValue(),'');
    await form.getByText('Compare manually').press('Enter');
    await form.getByRole('checkbox').press('Space');
    await approve.press('Enter');
    await page.getByRole('heading',{name:'Deployment access verified'}).waitFor();
    assert.equal(await page.locator('.task[open]').count(),0);
    assert.equal(await saved.locator('a').count(),0);
    const projects = page.getByRole('link',{name:'View deployment status on Projects'});
    assert.ok(await projects.isVisible());
    await noOverflow();
    fs.writeFileSync(trust,fs.readFileSync(trust,'utf8').replace(server(17)+key('first'),server(17)+key('rotated')));
    await projects.press('Enter');
    await page.getByRole('heading',{name:'Projects',exact:true}).waitFor();
    await noOverflow();
    await page.getByRole('link',{name:/Review changed key for node-17/}).press('Enter');
    await page.getByRole('heading',{name:'Host key changed'}).waitFor();
    assert.equal(new URL(page.url()).hash,'#'+await row.getAttribute('id'));
    assert.equal(await page.locator('#authorise[open]').count(),0);
    assert.equal(await row.locator('.alert .fingerprint').count(),2);
    assert.equal(await row.locator('.fingerprint:visible').count(),2);
    assert.match(await row.innerText(),/Check why the key changed[\s\S]*Run this command on node-17[\s\S]*new fingerprint above/);
    await input.fill(fingerprint);
    await verify();
    assert.equal(await approve.innerText(),'Replace trusted key for node-17');
    assert.ok(await approve.isVisible());
    assert.equal(await row.locator('.fingerprint:visible').count(),2);
    await checkComparison();
    await noOverflow();
    assert.ok(fs.readFileSync(trust,'utf8').includes(server(17)+key('rotated')));
    await approve.press('Enter');
    await page.getByText(/Hostenv saved the host key/).waitFor();
    await page.getByRole('heading',{name:'Deployment access verified'}).waitFor();
    assert.ok(await projects.isVisible());
    assert.ok(fs.readFileSync(trust,'utf8').includes(server(17)+key('first')));
    assert.ok(!fs.readFileSync(trust,'utf8').includes(server(17)+key('rotated')));
    assert.equal(await page.getByText('Retry ready deployments').count(),0);
    for (const path of ['/ui','/ui/host-keys']) {
      await page.goto(origin+path);
      const repository = page.locator('#repository');
      const checked = page.waitForResponse(r => r.url().endsWith('/ui/deployment') && r.status() === 302);
      await repository.getByRole('button',{name:'Check for updates'}).press('Enter');
      await checked;
      await repository.getByText('Repository up to date.').waitFor();
      assert.equal(new URL(page.url()).pathname,path);
      await repository.getByText('Compared revisions and deployment key').press('Enter');
      await repository.getByText(/Provider checkout/).waitFor();
      await noOverflow();
    }
    assert.deepEqual(errors,[]);
    console.log('Deployment access browser scenarios passed.');
  } finally {
    fs.writeFileSync(trust,original);
    fs.writeFileSync(plans,originalPlan);
    proxy.close();
    await browser.close();
  }
}
run().catch(e => { console.error(e); process.exitCode=1; });
