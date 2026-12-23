const assert = require('node:assert/strict');
const {chromium} = require(process.env.PLAYWRIGHT_CORE);
const [dir,session,task] = process.argv.slice(2);
async function setup() {
  const browser = await chromium.launch({executablePath:process.env.CHROMIUM});
  const {proxy,origin} = await require('./browser-proxy.cjs')(dir);
  const page = await browser.newPage();
  try {
    await page.context().addCookies([{name:'hostenv_session',value:session,url:origin}]);
    const actions = [];
    page.on('websocket',ws => ws.on('framesent',({payload}) => {
      const {command} = JSON.parse(payload);
      if (command?.tag === 'Admin' && ['ConnectRepository','PrepareMigration','PublishMigration'].includes(command.contents.tag)) actions.push(command.contents.tag);
    }));
    await page.goto(origin+'/ui');
    if (task === 'migration') {
      const revision = () => require('node:child_process').execFileSync('git',
        ['-C',dir+'/provider-origin','rev-parse','HEAD'],{encoding:'utf8'}).trim();
      const before = revision();
      const button = name => page.getByRole('button',{name,exact:true});
      const refresh = async busy => {
        for (let i=0; i<60; i++) {
          await page.locator('#administration[data-ready]').waitFor();
          if (!(await page.locator('#administration').innerText()).includes(busy)) return;
          await page.waitForTimeout(250);
          await page.reload();
        }
        assert.fail('The service did not finish '+busy);
      };
      await button('Prepare migration').press('Enter');
      await page.waitForFunction(()=>!document.querySelector('form button'));
      await page.waitForURL(origin+'/ui/migration');
      await refresh('Preparing the migration');
      assert.match(await page.locator('#administration').textContent(),/mkTackProvider/);
      assert.equal(revision(),before);
      await button('Commit and push').press('Enter');
      await page.waitForFunction(()=>!document.querySelector('[name=tree]'));
      await refresh('Publishing the reviewed migration');
      await page.getByRole('link',{name:'Set up deployment access'}).click();
      await page.locator('#access').waitFor();
      assert.deepEqual(actions,['PrepareMigration','PublishMigration']);
      assert.notEqual(revision(),before);
      console.log('Reviewed and published a migration, then opened Servers.');
      return;
    }
    await page.getByRole('heading',{name:'Connect provider repository'}).waitFor();
    assert.equal(page.url(),origin+'/ui/setup');
    await page.getByRole('button',{name:'Connect repository'}).press('Enter');
    await page.waitForURL(origin+'/ui/host-keys');
    await page.locator('#access').waitFor();
    assert.deepEqual(actions,['ConnectRepository']);
    console.log('http://localhost'+new URL(page.url()).pathname);
  } catch (error) {
    console.error(await page.locator('body').textContent());
    throw error;
  } finally {
    await browser.close();
    proxy.close();
  }
}
setup().catch(error => {console.error(error);process.exitCode=1;});
