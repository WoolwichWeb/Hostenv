// Keep the browser open across the change of server. The VM switches the
// TLS proxy only once both clients have seen progress on the source.
const {chromium} = require(process.env.PLAYWRIGHT_CORE);
const {writeFileSync} = require('node:fs');
const assert = require('node:assert/strict');

async function check() {
  const [url, request, prepared] = process.argv.slice(2);
  const browser = await chromium.launch({executablePath:process.env.CHROMIUM});
  const page = await browser.newPage({ignoreHTTPSErrors:true});
  const sent = [];
  page.on('pageerror', error=>console.error(error));
  page.on('websocket', socket=>socket.on('framesent', ({payload})=>sent.push(JSON.parse(payload))));
  try {
    await page.context().addCookies([{url,name:'hostenv_session',value:'review'}]);
    await page.goto(url+'/api/v1/projects');
    await page.getByRole('heading',{name:'Projects'}).waitFor();
    const generation = page.getByLabel('Generation').locator('option');
    assert((await generation.evaluateAll(opts=>opts.map(o=>o.value))).includes(prepared));
    await page.getByText(/earlier-result.*Confirmed before the move/).waitFor();
    await page.getByLabel('Request identifier').fill(request);
    await page.getByRole('button',{name:'Follow request'}).click();
    await page.locator('pre').filter({hasText:'Saved on the source'}).waitFor();
    writeFileSync('/run/browser-following',request);
    await page.locator('pre').filter({hasText:'Resumed at the destination'}).waitFor({timeout:180000});
    await page.getByText(/destination.east is responsible for deployments/).waitFor();
    await page.getByText(/waiting for SSH host key approval/).first().waitFor();
    const messages = await page.locator('pre').filter({hasText:'Saved on the source'}).textContent();
    assert.equal(messages.match(/Saved on the source/g).length,1);
    assert((await generation.evaluateAll(opts=>opts.map(o=>o.value))).includes(prepared));
    await page.getByText(/earlier-result.*Confirmed before the move/).waitFor();
    const commands = sent.map(frame=>frame.command).filter(Boolean);
    assert(commands.some(c=>c.tag==='Subscribe' && c.contents));
    assert(commands.some(c=>c.tag==='Follow' && c.contents[0]===request && c.contents[1]>0));
    assert(!commands.some(c=>c.tag==='Submit'));
    writeFileSync('/run/browser-reconnected',request);
  } catch(err) {
    console.error(await page.locator('body').innerText(),sent.map(f=>f.command).filter(Boolean));
    throw err;
  } finally {
    await browser.close();
  }
}
check().catch(err=>{console.error(err);process.exitCode=1});
