// The deployment fixture supplies the provider checkout, Nix and the test servers.
const {chromium} = require(process.env.PLAYWRIGHT_CORE);
const {readFileSync,writeFileSync,realpathSync} = require('node:fs');
const {execFileSync} = require('node:child_process');
const assert = require('node:assert/strict');

async function check() {
  const url = new URL(readFileSync('session.log','utf8').split('\n')[1]);
  assert.equal(url.hostname, '127.0.0.1');
  const browser = await chromium.launch({executablePath:process.env.CHROMIUM});
  try {
    const page = await browser.newPage();
    page.setDefaultTimeout(30000);
    page.on('pageerror', err => console.error(err));
    page.on("websocket", ws => ws.on("framereceived", ({payload}) => {
      const [,reply] = JSON.parse(payload);
      if (reply.tag === "Finished" && !reply.contents[0]) console.error(reply.contents);
    }));
    await page.goto(url.origin + '/#unrecognised');
    await page.getByRole('status').filter({hasText:'refused'}).waitFor();
    await page.goto('about:blank');
    await page.goto(url.href);
    await page.getByRole('heading',{name:'Projects',exact:true}).waitFor();
    assert.equal(new URL(page.url()).hash,'');
    assert.equal(await page.locator('link[rel=manifest]').count(),0);
    assert.equal(await page.evaluate(async () => (await navigator.serviceWorker.getRegistrations()).length),0);
    await page.getByRole('button',{name:'Prepare generation'}).click();
    await page.getByRole('status').filter({hasText:'Completed.'}).waitFor();
    const option = page.getByLabel('Generation').locator('option').nth(1);
    const id = await option.getAttribute('value');
    assert.match(id,/^[a-z0-9]+-hostenv-provider$/);
    const cli = (...args) => execFileSync(process.argv[2],args,{encoding:'utf8'});
    assert(cli('status').includes(id));
    cli('deploy','--generation',id,'--environment','first','--expected-node','a');
    await page.getByText('Selected generation  '+id,{exact:true}).waitFor();
    await page.getByLabel('Deploy to').selectOption({label:'first on a'});
    assert(cli('status').includes('a.first'));
    writeFileSync('value.nix','"moved"\n');
    cli('deploy','--prepare-only');
    const generation = page.getByLabel('Generation');
    await generation.locator('option').nth(2).waitFor({state:'attached'});
    const next = (await generation.locator('option').evaluateAll(options=>options.map(o=>o.value)))
      .find(name=>name && name!==id);
    assert(next);
    await generation.selectOption(next);
    const targets = page.getByLabel('Deploy to');
    await targets.getByText('first on b',{exact:true}).waitFor({state:'attached'});
    assert.equal(await targets.getByText('first on a',{exact:true}).count(),0);
    assert.equal(await page.getByRole('button',{name:'Deploy',exact:true}).count(),0);
    await targets.selectOption({label:'first on b'});
    await page.getByRole('button',{name:'Deploy',exact:true}).waitFor();
    console.log('Checked the private session and deployed the browser generation through the CLI.');

    writeFileSync(process.env.TEST_DIR+'/fleet','');
    writeFileSync('value.nix','"reviewed"\n');
    await generation.selectOption('');
    await targets.selectOption({label:'All servers'});
    await page.getByRole('button',{name:'Preview changes'}).click();
    const cancel = page.getByRole('button',{name:'Cancel review'});
    await cancel.waitFor();
    const reviewed = await generation.inputValue();
    assert.match(reviewed,/^[a-z0-9]+-hostenv-provider$/);
    const selected = '.hostenv-provider/provider-plan';
    assert(realpathSync(selected).endsWith('/'+id));
    writeFileSync('value.nix','"edited after preview"\n');
    await page.goto('about:blank');
    await page.goto(url.href);
    await cancel.waitFor();
    assert.equal(await generation.inputValue(),reviewed);
    await page.getByRole('button',{name:'Deploy',exact:true}).click();
    await page.getByText('Selected generation  '+reviewed,{exact:true}).waitFor();
    await page.locator('#deployment header').getByText('Completed.').waitFor();
    assert(realpathSync(selected).endsWith('/'+reviewed));
    assert.equal(readFileSync(selected+'/value.nix','utf8'),'"reviewed"\n');
    assert.equal(readFileSync('value.nix','utf8'),'"edited after preview"\n');
    console.log('Deployed the reviewed generation after reopening and preserved the later working edit.');
  } finally {
    await browser.close();
  }
}
check().catch(err => {console.error(err);process.exitCode=1;});
