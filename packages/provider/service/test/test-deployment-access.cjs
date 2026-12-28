// Exercise the packaged UI on the fixture's Unix socket. No browser request
// reaches a public server and the fixture cookie stays in this process.
const assert = require('node:assert/strict');
const fs = require('node:fs');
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
  const {proxy,origin} = await require('./browser-proxy.cjs')(dir);
  try {
    const context = await browser.newContext({viewport:{width:320,height:800},permissions:['clipboard-read','clipboard-write']});
    await context.addCookies([{name:'hostenv_session', value:session, url:origin}]);
    const page = await context.newPage();
    const errors = [];
    const ready = page => page.waitForFunction(() => {
      const admin = document.querySelector('#administration');
      return admin?.dataset.ready && admin.dataset.path === location.pathname+location.search && !admin.hidden;
    });
    page.on('console', msg => { if (msg.type() === 'error') console.error(msg.text()); });
    page.on('pageerror',console.error);
    page.on('pageerror', e => errors.push(e.message));
    page.setDefaultTimeout(16000);
    const noOverflow = async () => assert.deepEqual(await page.evaluate(() =>
      [...document.querySelectorAll('html, body, header, header *, main, main *')].filter(el => el.clientWidth &&
        el.tagName !== 'PRE' && !el.closest('.sr') &&
        !(el.closest('thead') && getComputedStyle(el.closest('thead')).clipPath !== 'none') &&
        el.scrollWidth > el.clientWidth + 1).map(el => el.outerHTML.slice(0,100))), []);
    const navigate = async name => {
      const link = page.getByRole('navigation').getByRole('link',{name,exact:true});
      await link.press('Enter');
      await page.getByRole('heading',{level:1,name,exact:true}).waitFor();
      assert.equal(await page.locator('nav [aria-current=page]').innerText(), name);
      await noOverflow();
    };
    const singleDecision = async name => {
      const decision = page.locator('#permissions');
      await decision.getByRole('button',{name:'Allow read access to '+name,exact:true}).waitFor();
      assert.equal(await decision.locator('input[type=hidden][name=use]').count(),1);
      assert.equal(await decision.locator('input[type=checkbox],.sources,code:visible').count(),0);
      assert.equal(await page.getByRole('link',{name:'Review all repositories'}).count(),0);
      const text = await decision.innerText();
      for (const fact of ['fixture/'+name,'@admin','until you remove it under Repository access','Automatic updates','No deployment is waiting']) {
        assert.ok(text.includes(fact),fact);
      }
      assert.doesNotMatch(text,/manual__site|subgroup\/imported/);
      assert.equal((await decision.boundingBox()).width, (await page.locator('main:visible').boundingBox()).width);
      await noOverflow();
      return text;
    };
    const cancel = () => page.getByRole('link',{name:'Back without changes'}).press('Enter');
    process.env.PGOPTIONS += ' -c search_path=fixture,public,local,deployment,repository,identity,handoff';
    const db = sql => require('node:child_process').execFileSync('psql',
      ['-XqAt','-h',dir,'-d','hostenv_managed','-v','ON_ERROR_STOP=1','-c',sql],{encoding:'utf8'}).trim();
    const posts = [];
    page.on('websocket', ws => ws.on('framesent', ({payload}) => {
      const cmd = JSON.parse(payload).command;
      if (cmd?.tag === 'Admin' && !cmd.contents.tag.startsWith('Get'))
        posts.push(cmd.contents.tag === 'ChangePermissions' ? '/ui/repository-access' : cmd.contents.tag);
    }));
    page.on('request', r => { if (r.method()==='POST') posts.push(new URL(r.url()).pathname); });
    const review = dir + '/access-review';
    fs.writeFileSync(review,'');
    try {
      const probe = await context.newPage();
      probe.on("pageerror",console.error);
      await probe.clock.install();
      for (const flag of ['access-outage','hide-manual']) fs.writeFileSync(dir+'/'+flag,'');
      try {
        await probe.goto(origin+'/ui/repository-access?all'); await ready(probe);
        const choice = probe.locator('[name=use]');
        assert.equal(await choice.count(),1);
        assert.ok(await choice.isChecked());
        assert.ok(await probe.locator('#retry-discovery').isVisible());
        await choice.press('Space');
        await probe.locator('#allow:disabled').waitFor();
        await probe.clock.fastForward(61000);
        assert.ok(await choice.evaluate(el => !el.checked && document.activeElement === el));
        assert.ok(await probe.locator('#allow').isDisabled());
        await probe.reload(); await ready(probe);
      } finally {
        for (const flag of ['access-outage','hide-manual']) fs.unlinkSync(dir+'/'+flag);
      }
      // Projects should still show the last observations until a fresh review.
      await page.goto(origin+'/ui'); await ready(page);
      const projects = await page.locator('table.sites').innerText();
      assert.match(projects, /Temporarily unavailable/);
      assert.match(projects, /Repository unavailable/);
      await probe.clock.fastForward(61000);
      await probe.locator('[name=use]:checked').nth(2).waitFor({state:'attached'});
      assert.equal(await probe.locator('#retry-discovery').count(),0);
      await probe.close();

      await page.goto(origin+'/ui'); await ready(page);
      const sites = page.locator('table.sites');
      const shop = sites.locator('tbody tr').filter({hasText:'fixture/acme__site'});
      const openShop = () => shop.getByRole('link',{name:/Review access/}).press('Enter');
      for (const width of [1271,320]) {
        await page.setViewportSize({width,height:800});
        await page.emulateMedia({forcedColors:width===320?'none':'active'});
        // A transparent border can become visible on every tab in forced colours.
        assert.deepEqual(await page.locator('nav a').evaluateAll(items => items
          .filter(item => parseFloat(getComputedStyle(item).borderBottomWidth) > 0)
          .map(item => item.innerText)),['Projects']);
        assert.match(await shop.locator('[data-label="Hostenv read access"]').innerText(), /Access required/);
        assert.match(await shop.locator('[data-label="Automatic updates"]').innerText(), /Off/);
        const add = page.getByRole('link',{name:'Add project from GitLab'});
        assert.ok((await add.boundingBox()).y < (await sites.boundingBox()).y);
        assert.ok(await sites.evaluate(el => el.getBoundingClientRect().top <
          document.querySelector('#repository').getBoundingClientRect().top));
        assert.equal(await page.locator('#permissions-form,#deployment-status').count(),0);
        await noOverflow();
        await shop.getByRole('link',{name:'Set up automatic updates'}).press('Enter');
        const submit = page.getByRole('button',{name:'Create GitLab webhook'});
        const back = page.getByRole('link',{name:'Cancel'});
        await submit.waitFor();
        if (width>1000) {
          const action = await submit.boundingBox();
          const cancelLink = await back.boundingBox();
          assert.ok(action.x + action.width < cancelLink.x && cancelLink.y < action.y + action.height);
        }
        await noOverflow();
        await back.press('Enter');
        await page.waitForURL(origin+'/ui'); await ready(page);
        await openShop();
        await page.waitForURL(/repository-access\?scope=/); await ready(page);
        assert.match(await singleDecision('acme__site'), /Project fixture\/acme__site only/);
        await cancel();
        await page.waitForURL(origin+'/ui'); await ready(page);
      }
      await navigate('Deployments');
      assert.equal(await page.locator('main form').count(),0);
      await page.getByRole('link',{name:'Manage automatic deployments'}).press('Enter');
      await page.getByRole('heading',{level:1,name:'Automatic deployments'}).waitFor();
      assert.match(await page.locator('main:visible').innerText(),/main[\s\S]*example\/provider[\s\S]*outstanding changes to all servers immediately/);
      assert.ok(await page.getByRole('button',{name:'Refresh provider webhook'}).isVisible());
      assert.equal(await page.locator('main form button').count(),1);
      assert.ok(await page.locator('main form').getByRole('link',{name:'Back without changes'}).isVisible());
      await noOverflow();
      await cancel();
      await page.waitForURL(origin+'/ui/deployments'); await ready(page);
      await page.getByRole('link',{name:'Manage automatic deployments'}).press('Enter');
      await page.getByRole('link',{name:'view the server configuration'}).press('Enter');
      await page.waitForURL(origin+'/ui/host-keys#repository'); await ready(page);
      assert.deepEqual(posts,[]);
      assert.equal(await page.locator('.task:visible, #access textarea:visible, .copy:visible').count(),0);
      await navigate('Repository access');
      assert.equal(await page.locator('[name=use],#allow').count(),0);
      assert.equal(await page.locator('#permissions code:visible').count(),0);
      const shopPermission = page.locator('#permissions section').filter({hasText:'fixture/acme__site'});
      await shopPermission.getByRole('link',{name:/Review access to fixture\/acme__site/}).press('Enter');
      await singleDecision('acme__site');
      await page.getByText('Pins and revisions',{exact:true}).press('Enter');
      assert.ok(await page.getByText(/GitLab project ID/).isVisible());
      await cancel();
      await page.waitForURL(origin+'/ui/repository-access'); await ready(page);
      await page.getByRole('link',{name:'Review all repositories'}).press('Enter');
      await page.waitForURL(origin+'/ui/repository-access?all'); await ready(page);
      assert.equal(await page.locator('[name=use]:checked').count(),3);
      assert.equal(await page.locator('.sources[open]').count(),1);
      const selection = page.locator('#selection');
      assert.match(await selection.innerText(), /fixture\/acme__site/);
      const permission = page.locator('.sources article').filter({hasText:'fixture/acme__site'}).getByRole('checkbox');
      await permission.press('Space');
      await selection.getByText(/2 repositories selected/).waitFor();
      assert.doesNotMatch(await selection.innerText(), /fixture\/acme__site/);
      await permission.press('Space');
      await selection.getByText(/3 repositories selected/).waitFor();
      assert.match(await selection.innerText(), /fixture\/acme__site/);
      await noOverflow();
      assert.ok(await page.locator('#permissions-form').getByRole('link',{name:'Back without changes'}).isVisible());
      await cancel();
      await page.waitForURL(origin+'/ui/repository-access'); await ready(page);
      assert.deepEqual(posts,[]);
      assert.deepEqual(fs.readFileSync(trust),original);

      // Change the queue after the administrator has chosen two repositories.
      // The next decision must use only those same permissions.
      await page.getByRole('link',{name:'Review all repositories'}).click();
      await page.waitForURL(origin+'/ui/repository-access?all'); await ready(page);
      await permission.press('Space');
      await selection.getByText(/2 repositories selected/).waitFor();
      const checked = () => page.locator('[name=use]:checked').evaluateAll(items => items.map(el=>el.value));
      const chosen = await checked();
      assert.equal(chosen.length,2);
      db(`WITH added AS (
            SELECT fixture.add_project('example','waiting','example.test',908,'https://example.test/example/waiting','example/waiting','example__waiting') AS id)
          INSERT INTO deployment.webhook_events (provider_id,project_id,waiting_for_access,access_scope,available_at)
          SELECT fixture.provider_id(),id,true,'waiting','infinity' FROM added`);
      const grants = () => db('SELECT repo_path FROM repository_permissions ORDER BY repo_path');
      await page.locator('#allow').click();
      await page.getByText(/Repository access has changed/).waitFor();
      assert.equal(grants(),'');
      assert.deepEqual(await checked(),chosen);
      assert.doesNotMatch(await selection.innerText(),/fixture\/acme__site/);
      await page.locator('#allow').click();
      await page.waitForURL(origin+'/ui/repository-access'); await ready(page);
      assert.deepEqual(posts.splice(0),['/ui/repository-access','/ui/repository-access']);
      assert.equal(grants(),'fixture/manual__site\nfixture/subgroup/imported');
      db("UPDATE repository.access_grants SET revoked_at=clock_timestamp() WHERE id IN (SELECT grant_id FROM repository.active_reads WHERE repo_path IN ('fixture/manual__site','fixture/subgroup/imported')); DELETE FROM deployment.webhook_events WHERE project_id IN (SELECT id FROM projects WHERE repo_id=908); UPDATE repository.projects SET retired_at=now() WHERE name='waiting'");
      console.log('Checked the selected permissions after a rejected review and a second submission.');
    } finally {
      fs.unlinkSync(review);
    }
    fs.appendFileSync(trust,server(20)+key('first')+'\n');
    await page.goto(origin+'/ui/host-keys'); await ready(page);
    const openTask = async id => {
      await page.locator('#sign-in a[href="#'+id+'"]').press('Enter');
      await page.locator('#'+id+':visible').waitFor();
      assert.equal(await page.locator('.task:visible').count(),1);
      assert.ok(await page.locator('#overview').isHidden());
      await noOverflow();
    };
    const back = async () => {
      await page.getByRole('link',{name:'Back to servers',exact:true}).press('Enter');
      await page.locator('#overview:visible').waitFor();
      assert.equal(await page.locator('.task:visible').count(),0);
    };
    const selectServer = async name => {
      await page.locator('#server-list').getByRole('link',{name,exact:true}).press('Enter');
      await page.locator('.server:visible').waitFor();
      assert.equal(await page.locator('.task:visible').count(),1);
    };
    assert.equal(await page.locator('#access .task:visible').count(),0);
    await openTask('authorise');
    await page.getByRole('button',{name:'Preview deployment key change'}).press('Enter');
    await page.locator('#key-setup').getByText(/couldn’t add the key/).waitFor();
    assert.equal(await page.locator('.server').count(),20);
    assert.match(await page.locator('#sign-in').textContent(), /19 server identities/);
    assert.equal(await page.locator('.task:visible').count(),1);
    assert.equal(await page.getByText(/couldn’t add the key/).filter({visible:true}).count(),1);
    assert.equal(await page.getByRole('button',{name:'Retry preview'}).count(),0);
    assert.ok(await page.locator('#public-key').isHidden());
    const recovery = await page.locator('#key-setup').innerText();
    for (const part of ['workstation','keys.nix','provider.deployPublicKeys','double quotes','once for all servers','verify the server identities']) assert.ok(recovery.includes(part),part);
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
      'nix run .#provider-cli -- deploy --dry-run',
      'nix run .#provider-cli -- deploy'
    ]);
    await page.locator('#manual details > summary').press('Enter');
    const manual = await page.locator('#manual').innerText();
    for (const part of [JSON.parse(read('config.json')).repository.url,'main','keys.nix','node-20','root state.json']) assert.ok(manual.includes(part),part);
    await noOverflow();
    await page.getByRole('link',{name:'verify the server identities'}).press('Enter');
    await page.locator('#identities:visible').waitFor();
    assert.equal(await page.locator('#server-list a:visible').count(),19);
    assert.ok(await page.locator('#verified-servers a').isHidden());
    assert.equal(await page.locator('.comparison:visible').count(),0);
    await selectServer('node-1');
    const row = page.locator('.server:visible');
    const form = row.locator('form').first();
    assert.match(await row.innerText(),/Run this command on node-1[\s\S]*Paste the full line/);
    assert.ok(await form.locator('.fingerprint').isHidden());
    await page.goBack();
    await page.locator('#identities:visible').waitFor();
    await selectServer('node-2');
    assert.match(await row.innerText(),/Run this command on node-2/);
    await page.getByRole('link',{name:'Back to server identities'}).press('Enter');
    await selectServer('node-1');
    await form.getByText('Copy command').press('Enter');
    await form.locator('.copy').getByText('Copied.').waitFor();
    assert.equal(await clipboard(),'sudo ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub');
    await page.evaluate(() => Object.defineProperty(navigator,'clipboard',{value:undefined}));
    await page.getByRole('link',{name:'Back to server identities'}).press('Enter');
    await back();
    await openTask('authorise');
    await copyKey.press('Enter');
    await page.locator('#public-key').waitFor();
    assert.equal(await page.evaluate(() => getSelection().toString()),publicKey);
    await back();
    await openTask('identities');
    await selectServer('node-1');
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
    await form.getByText(/Fingerprints do not match/).waitFor();
    for (const value of [fingerprint,'256 '+fingerprint+' node (ED25519)']) {
      await input.fill(value);
      await verify();
      await approve.waitFor();
      assert.equal(await form.locator('.fingerprint:visible').innerText(),fingerprint);
      assert.equal(await approve.innerText(),'Trust node-1');
      await checkComparison();
      assert.ok(await form.locator('.verify').isHidden());
      assert.ok(await form.locator('.match').evaluate(el => el === document.activeElement));
      await page.keyboard.press('Tab');
      assert.ok(await approve.evaluate(el => el === document.activeElement));
      await input.press('Backspace');
      await approve.waitFor({state:'hidden'});
      assert.ok(await form.locator('.verify').isVisible());
    }
    await form.getByText('Compare manually').press('Enter');
    assert.ok(await approve.isHidden());
    await input.waitFor({state:'hidden'});
    assert.ok(await form.locator('.verify').isHidden());
    assert.equal(await form.locator('.fingerprint:visible').innerText(),fingerprint);
    await form.getByRole('checkbox').press('Space');
    await approve.waitFor();
    await form.getByText('Paste instead').press('Enter');
    await input.fill(fingerprint);
    await verify();
    await input.focus();
    const rowId = await row.getAttribute('id');
    fs.writeFileSync(dir+'/allow-node-20.access.test','');
    await page.waitForFunction(() => document.querySelector('#sign-in').textContent.includes('1 of 20 servers'));
    assert.match(await page.locator('#sign-in').textContent(),/Hostenv can connect to every server you’ve verified/);
    assert.equal(await page.locator('.server:visible').count(),1);
    assert.ok(await input.evaluate(el => el === document.activeElement));
    assert.equal(await input.inputValue(),fingerprint);
    assert.equal(await row.getAttribute('id'),rowId);
    await approve.waitFor();
    const reopened = await context.newPage();
    await reopened.goto(origin+'/ui/host-keys'); await ready(reopened);
    assert.ok(await reopened.locator('#overview').isVisible());
    assert.equal(await reopened.locator('.task:visible').count(),0);
    assert.match(await reopened.locator('#sign-in').innerText(),/19 server identities/);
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
    const token = await (await context.request.get(origin+'/ui/session')).json();
    const rejection = await page.evaluate(({token,stale}) => new Promise((resolve,reject) => {
      const socket = new WebSocket('ws://'+location.host+'/api/v1');
      const fields = Object.fromEntries(new URLSearchParams(stale));
      socket.onerror = reject;
      socket.onopen = () => socket.send(JSON.stringify({tag:'Browser',contents:token.socketToken}));
      socket.onmessage = ({data}) => {
        const [id,reply] = JSON.parse(data);
        if (id === 'session') socket.send(JSON.stringify({identifier:'stale',command:{tag:'Admin',contents:{
          tag:'TrustHostKey',contents:[fields.server,fields.review,fields.fingerprint,fields.manual ?
            {tag:'ComparedManually'} : {tag:'Console',contents:fields.console}]}}}));
        else { socket.close(); resolve(reply); }
      };
    }),{token,stale});
    assert.equal(rejection.contents[1].contents[0].tag,'AccessFailed');
    assert.deepEqual(fs.readFileSync(trust),Buffer.concat([original,Buffer.from(server(20)+key('first')+'\n')]));
    assert.ok(await page.locator('#overview').isVisible());
    assert.equal(await page.locator('.server:visible').count(),0);
    await page.getByText(/This server or its address has changed/).waitFor();
    await openTask('identities');
    await selectServer('node-1');
    assert.equal(await input.inputValue(),'');
    assert.ok(await approve.isHidden());
    await noOverflow();
    fs.writeFileSync(plans,originalPlan);
    for (let i=1;i<20;i++) {
      if (i>2) fs.appendFileSync(trust,server(i)+key('first')+'\n');
      fs.writeFileSync(dir+'/allow-node-'+i+'.access.test','');
    }
    await page.goto(origin+'/ui/host-keys'); await ready(page);
    await openTask('identities');
    await selectServer('node-1');
    await input.fill(fingerprint);
    await verify();
    await approve.waitFor();
    await approve.press('Enter');
    const saved = page.locator('#notice .saved');
    await saved.waitFor();
    assert.ok(new URL(page.url()).searchParams.has('saved'));
    const submitted = posts.length;
    await page.reload(); await ready(page);
    assert.equal(posts.length,submitted);
    assert.match(await saved.innerText(),/saved the host key for node-1\. Next, verify node-2\./);
    assert.equal(await row.count(),0);
    const nextServer = await saved.locator('a').getAttribute('href');
    await saved.locator('a').press('Enter');
    await row.waitFor();
    assert.equal(nextServer,'#'+await row.getAttribute('id'));
    assert.match(await row.innerText(),/Run this command on node-2/);
    assert.equal(await input.inputValue(),'');
    await form.getByText('Compare manually').press('Enter');
    await form.getByRole('checkbox').press('Space');
    await approve.waitFor();
    await approve.press('Enter');
    await page.getByRole('heading',{name:'Deployment access verified'}).waitFor();
    assert.equal(await page.locator('.task:visible').count(),0);
    assert.equal(await saved.locator('a').count(),0);
    const deployments = page.getByRole('link',{name:'View deployment status',exact:true});
    assert.ok(await deployments.isVisible());
    await noOverflow();
    fs.writeFileSync(trust,fs.readFileSync(trust,'utf8').replace(server(17)+key('first'),server(17)+key('rotated')));
    await deployments.press('Enter');
    await page.getByRole('heading',{level:1,name:'Deployments'}).waitFor();
    await navigate('Projects');
    // Resolve just the settings permission, leaving the changed key alone.
    const privateSettings = dir+'/private-settings';
    const beforeReview = fs.readFileSync(trust);
    const accessPlan = fs.readFileSync(dir+'/access-plan');
    try {
      fs.writeFileSync(privateSettings,'');
      const configured = JSON.parse(accessPlan);
      for (const node of Object.values(configured.nodes)) node.provider.deployPublicKeys = [publicKey];
      fs.writeFileSync(dir+'/access-plan',JSON.stringify(configured));
      await page.locator('#repository').getByRole('button',{name:'Check configuration'}).press('Enter');
      await page.waitForURL(origin+'/ui#configuration-issue'); await ready(page);
      const issues = page.locator('.attention');
      const changedKey = issues.getByRole('link',{name:/Review key for node-17/});
      const reviewSettings = page.locator('#configuration-issue').getByRole('link',{name:'Review repository access'});
      await changedKey.waitFor();
      await reviewSettings.waitFor();
      assert.equal(await issues.count(),1);
      const partial = page.locator('#repository');
      assert.match(await partial.innerText(), /Hostenv read the latest change on GitLab/);
      assert.doesNotMatch(await partial.innerText(), /Server configuration checked|copy is up to date/);
      await partial.getByText('Check details').press('Enter');
      assert.match(await partial.innerText(), /Hostenv’s copy is up to date/);
      await noOverflow();
      // A changed identity has its own review. Anyone who starts there
      // can still reach the configuration check without trusting a key.
      assert.doesNotMatch(await issues.innerText(), /:2222/);
      await changedKey.press('Enter');
      await row.waitFor();
      assert.equal(await page.locator('.task:visible').count(),1);
      assert.match(await row.innerText(), /node-17.access.test.*2222/);
      const reviewUrl = page.url();
      await page.goBack();
      await changedKey.waitFor();
      await page.goForward();
      await page.waitForURL(reviewUrl); await ready(page);
      await page.reload(); await ready(page);
      await row.waitFor();
      assert.equal(await row.locator('.fingerprint:visible').count(),2);
      assert.ok(await row.getByRole('link',{name:/Leave the key unchanged/}).isVisible());
      await input.waitFor({state:'hidden'});
      const settings = row.getByRole('link',{name:'check the server configuration'});
      await settings.press('Enter');
      await page.waitForURL(origin+'/ui/host-keys#configuration-issue'); await ready(page);
      await page.locator('#overview:visible #configuration-issue').waitFor();
      for (const width of [947,1347,320]) {
        await page.setViewportSize({width,height:800});
        const warning = await page.locator('#progress .configuration-warning').boundingBox();
        const check = await page.locator('#repository form').boundingBox();
        assert.ok(check.y >= warning.y + warning.height, 'Keep the update check below the permission warning');
        assert.equal((await page.locator('#progress .attention').boundingBox()).width,
                     (await page.locator('#repository').boundingBox()).width);
        assert.equal(await page.locator('.task:visible').count(),0);
        await noOverflow();
      }
      const inspectKey = async () => {
        await openTask('authorise');
        const setup = page.locator('#key-setup');
        assert.equal(await setup.locator('form:visible').count(),0);
        await setup.getByText('Show public key',{exact:true}).press('Enter');
        assert.equal(await setup.locator('#public-key').innerText(),publicKey);
        await noOverflow();
        await back();
      };
      await inspectKey();
      await page.locator('#configuration-issue').getByRole('link',{name:'Review repository access'}).press('Enter');
      await page.waitForURL(/repository-access\?branch&scope=[a-f0-9]+&check&servers/); await ready(page);
      await singleDecision('env-extra');
      await cancel();
      await page.waitForURL(origin+'/ui/host-keys'); await ready(page);
      await navigate('Projects');
      assert.deepEqual(fs.readFileSync(trust),beforeReview);
      const decisions = () => posts.filter(path => path==='/ui/repository-access').length;
      const inspect = async () => {
        await reviewSettings.press('Enter');
        await page.waitForURL(/repository-access\?branch&scope=[a-f0-9]+&check/); await ready(page);
        const text = await singleDecision('env-extra');
        assert.match(text,/hosting provider/);
        assert.match(text,/repeat the server configuration check automatically/);
        assert.doesNotMatch(text,/acme__site/);
      };
      await inspect();
      await cancel();
      await page.waitForURL(origin+'/ui'); await ready(page);
      await changedKey.waitFor();
      assert.equal(decisions(),0);
      await inspect();
      await page.locator('#allow').press('Enter');
      await page.waitForURL(/\/ui\?checked&access=[a-f0-9]{64}$/); await ready(page);
      for (const reload of [false,true]) {
        if (reload) await page.reload(); await ready(page);
        await page.getByRole('heading',{level:1,name:'Server configuration checked'}).waitFor();
        const result = await page.locator('#repository .check-result').innerText();
        assert.match(result,/settings on GitLab authorise Hostenv’s SSH deployment key for all 20 servers/);
        assert.match(await page.locator('#repository').innerText(),/Hostenv can now read .*fixture\/env-extra for the hosting provider/);
        assert.equal(await page.locator('.attention h2').innerText(),'One separate issue remains');
        assert.match(result,/No further action is needed for this check/);
        assert.match(result,/Server sign-in is a separate check/);
        assert.equal(await reviewSettings.count(),0);
        assert.ok(await changedKey.isVisible());
        assert.equal(decisions(),1);
        assert.deepEqual(fs.readFileSync(trust),beforeReview);
        await noOverflow();
      }
      await navigate('Servers');
      const checked = page.locator('#repository');
      assert.match(await checked.innerText(), /Server configuration checked[\s\S]*all 20 servers[\s\S]*No further action is needed for this check/);
      assert.doesNotMatch(await checked.innerText(), /copy is up to date|won’t deploy changes/);
      await checked.getByText('View individual server results').press('Enter');
      assert.match(await checked.innerText(), /node-17 · Key configured · Review the changed key/);
      await inspectKey();
      assert.equal(decisions(),1);
      assert.deepEqual(fs.readFileSync(trust),beforeReview);
    } finally {
      fs.unlinkSync(privateSettings);
      fs.writeFileSync(dir+'/access-plan',accessPlan);
    }
    await page.getByRole('link',{name:/Review key for node-17/}).press('Enter');
    await page.getByRole('heading',{name:'Check why the server identity changed'}).waitFor();
    assert.equal(new URL(page.url()).hash,'#'+await row.getAttribute('id'));
    assert.ok(await page.locator('#authorise').isHidden());
    assert.equal(await row.locator('.key-change .fingerprint').count(),2);
    assert.equal(await row.locator('.fingerprint:visible').count(),2);
    await input.waitFor({state:'hidden'});
    await row.getByText(/I know why the key changed/).press('Enter');
    await input.waitFor();
    assert.match(await row.innerText(),/Check why the server identity changed[\s\S]*Run this command on node-17[\s\S]*new fingerprint above/);
    await input.fill(fingerprint);
    await verify();
    assert.equal(await approve.innerText(),'Replace trusted key for node-17');
    await approve.waitFor();
    assert.equal(await row.locator('.fingerprint:visible').count(),2);
    await checkComparison();
    await noOverflow();
    assert.ok(fs.readFileSync(trust,'utf8').includes(server(17)+key('rotated')));
    await approve.press('Enter');
    await page.getByText(/Hostenv saved the host key/).waitFor();
    await page.getByRole('heading',{name:'Deployment access verified'}).waitFor();
    await page.setViewportSize({width:947,height:800});
    assert.equal((await saved.boundingBox()).width,(await page.locator('#repository').boundingBox()).width);
    await page.setViewportSize({width:320,height:800});
    assert.ok(await deployments.isVisible());
    assert.ok(fs.readFileSync(trust,'utf8').includes(server(17)+key('first')));
    assert.ok(!fs.readFileSync(trust,'utf8').includes(server(17)+key('rotated')));
    assert.equal(await page.getByText('Retry ready deployments').count(),0);
    for (const path of ['/ui','/ui/host-keys']) {
      await page.goto(origin+path); await ready(page);
      const repository = page.locator('#repository');
      const previous = await page.locator('#administration').getAttribute('data-ready');
      await repository.getByRole('button',{name:'Check configuration'}).press('Enter');
      await page.waitForFunction(last => document.querySelector('#administration').dataset.ready !== last,previous);
      await ready(page);
      assert.equal(new URL(page.url()).pathname,path);
      if (path === '/ui') await page.waitForURL(origin+'/ui#repository'); await ready(page);
      // The original settings omit the key. Current sign-in still works.
      await repository.getByText(/Deployment key missing on 20 servers/).waitFor();
      assert.match(await repository.innerText(), /next deployment could remove SSH access/);
      assert.doesNotMatch(await repository.innerText(), /[0-9a-f]{40}|working copy|copy is up to date|No further action|won’t deploy changes/);
      const rows = repository.getByText('View individual server results');
      if (path === '/ui') {
        assert.equal(await rows.count(),0);
        await repository.getByRole('link',{name:'View server details'}).press('Enter');
        await page.waitForURL(origin+'/ui/host-keys#repository'); await ready(page);
      }
      await rows.press('Enter');
      assert.match(await repository.innerText(), /node-1 · Key missing · SSH sign-in successful/);
      assert.ok(await repository.getByText(/Provider checkout/).isHidden());
      await repository.getByText('Check details').press('Enter');
      await repository.getByText(/Provider checkout/).waitFor();
      assert.match(await repository.innerText(), /Hostenv’s copy is up to date/);
      await noOverflow();
    }
    const registered = () => db('SELECT flake_input FROM projects ORDER BY id');
    assert.equal(registered(),'','Cancelling registration created a project.');
    await page.goto(origin+'/ui/register-project?pin=acme__site');
    await ready(page);
    await page.getByRole('button',{name:'Create GitLab webhook'}).press('Enter');
    await page.getByRole('heading',{name:/Project added|Something went wrong/}).waitFor();
    assert.equal(registered(),'acme__site',await page.locator('body').innerText());
    await page.getByRole('link',{name:'Back to projects'}).press('Enter');
    await ready(page);
    await page.goBack();
    await ready(page);
    await page.reload();
    await ready(page);
    assert.equal(registered(),'acme__site');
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
