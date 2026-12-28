// Keep the browser open across the change of server. The VM switches the
// TLS proxy only once both clients have seen progress on the source.
const {chromium} = require(process.env.PLAYWRIGHT_CORE);
const {writeFileSync,readFileSync,existsSync} = require('node:fs');
const assert = require('node:assert/strict');

async function check() {
  const [url, request, prepared] = process.argv.slice(2);
  const browser = await chromium.launch({executablePath:process.env.CHROMIUM});
  const context = await browser.newContext({ignoreHTTPSErrors:true});
  const page = await context.newPage();
  const sent = [];
  const storageErrors = [];
  page.on('pageerror', error=>{
    console.error(error);
    if (/IDBTransaction|IDBObjectStore/.test(error.message)) storageErrors.push(error.message);
  });
  page.on('websocket', socket=>socket.on('framesent', ({payload})=>sent.push(JSON.parse(payload))));
  try {
    await context.addCookies([{url,name:'hostenv_session',value:'review'}]);
    if(request==='reports'){
      // Delay delivery of the first snapshot to the UI until a newer
      // result commits. Leaving the connection open tests the actual
      // subscription cursor across the gap.
      await page.addInitScript(()=>{
        const Socket=window.WebSocket;
        window.WebSocket=class extends Socket {
          constructor(...args){
            super(...args);
            const queued=[];
            let ready=false;
            this.addEventListener('message',event=>{
              const [key,reply]=JSON.parse(event.data);
              if(ready || key!=='projects' || (!queued.length && reply.tag!=='View')) return;
              event.stopImmediatePropagation();
              queued.push(event.data);
              window.releaseSnapshot=()=>{
                ready=true;
                for(const data of queued) this.dispatchEvent(new MessageEvent('message',{data}));
              };
            });
          }
        };
      });
      await page.goto(url+'/api/v1/projects');
      await page.waitForFunction(()=>typeof window.releaseSnapshot==='function');
      const detail=await context.newPage();
      writeFileSync('/run/reports-loading','');
      for(const stage of ['release','health','unreachable','missing','health-retry','dns','verify','dns-retry']){
        const expected='/run/expect-'+stage;
        for(let retry=0;!existsSync(expected) && retry<600;retry++) await page.waitForTimeout(100);
        const text=readFileSync(expected,'utf8');
        if(stage==='release') await page.evaluate(()=>window.releaseSnapshot());
        // The DNS error should still be visible in the new snapshot.
        if(stage==='verify') await page.getByRole('listitem').filter({hasText:/^shop-verify /}).waitFor();
        const row=page.getByRole('listitem').filter({hasText:/^node-b[.]shop +Configured /});
        // Only the live Deployments page may show command output. The
        // saved view identifies the failed stage without the diagnostic.
        const saved=text.replace('Shop DNS update failed','DNS update failed')
          .replace('Shop health check failed','Verification failed');
        await row.filter({hasText:saved}).waitFor({timeout:30000});
        assert.equal(await row.count(),1);
        assert.equal((await row.innerText()).replace(/\s+/g,' '),saved);
        await detail.goto(url+'/ui/deployments');
        const live=detail.locator('p').filter({hasText:/^node-b[.]shop +Configured /});
        await live.filter({hasText:text}).waitFor({timeout:30000});
        assert.equal((await live.innerText()).replace(/\s+/g,' '),text);
        writeFileSync('/run/observed-'+stage,'');
      }
      return;
    }
    await page.goto(url+'/api/v1/projects');
    await page.getByRole('heading',{name:'Projects',exact:true}).waitFor();
    const generation = page.getByLabel('Generation').locator('option');
    assert((await generation.evaluateAll(opts=>opts.map(o=>o.value))).includes(prepared));
    await page.getByText(/earlier-result.*Completed/).waitFor();
    await page.getByLabel('Request identifier').fill(request);
    await page.getByRole('button',{name:'Follow request'}).click();
    await page.locator('pre').filter({hasText:'Saved on the source'}).waitFor();
    writeFileSync('/run/browser-following',request);
    // The VM allows 60 seconds for reconnection once it switches the proxy.
    // Keep following the request throughout the copy and ownership transfer.
    while (!existsSync('/run/new-endpoint-ready')) await page.waitForTimeout(100);
    await page.locator('pre').filter({hasText:'Resumed at the destination'}).waitFor({timeout:60000});
    await page.getByText(/destination.east is responsible for deployments/).waitFor();
    await page.getByText(/waiting for SSH host key approval/).first().waitFor();
    const messages = await page.locator('pre').filter({hasText:'Saved on the source'}).textContent();
    assert.equal(messages.match(/Saved on the source/g).length,1);
    assert((await generation.evaluateAll(opts=>opts.map(o=>o.value))).includes(prepared));
    await page.getByText(/earlier-result.*Completed/).waitFor();
    const commands = sent.map(frame=>frame.command).filter(Boolean);
    assert(commands.some(c=>c.tag==='Watch' && c.contents));
    assert(commands.some(c=>c.tag==='Follow' && c.contents[0]===request && c.contents[1]>0));
    assert(!commands.some(c=>c.tag==='Submit'));
    assert.deepEqual(storageErrors,[]);
    writeFileSync('/run/browser-reconnected',request);
  } catch(err) {
    console.error(await page.locator('body').innerText(),sent.map(f=>f.command).filter(Boolean));
    throw err;
  } finally {
    await browser.close();
  }
}
check().catch(err=>{console.error(err);process.exitCode=1});
