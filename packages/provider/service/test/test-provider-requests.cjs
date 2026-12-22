const assert = require('node:assert/strict');
const {execFileSync,spawn} = require('node:child_process');
const {once} = require('node:events');
const fs = require('node:fs');
const delay = ms => new Promise(done => setTimeout(done,ms));

module.exports = async args => {
  const log = fs.openSync(args.dir+'/service.log','a');
  const start = () => spawn(process.env.WEBHOOK_TEST_SERVICE,['--worker','--config',args.dir+'/config.json'],
                           {stdio:['ignore',log,log]});
  let worker = start();
  const stop = async signal => {
    const exited = once(worker,'exit');
    assert(worker.kill(signal),'The fixture worker exited unexpectedly. Check service.log.');
    await exited;
  };
  process.on('exit',()=>worker.kill());
  try {
    await requests(args,async release=>{
      await stop('SIGKILL');
      release();
      worker = start();
    });
  } finally {
    if (worker.exitCode===null && worker.signalCode===null) await stop('SIGTERM');
    fs.closeSync(log);
  }
};

async function requests({dir,db,connect,repository,curl},restart) {
  const file = name => dir+'/'+name;
  const read = name => fs.readFileSync(file(name),'utf8');
  const write = (name,value='') => fs.writeFileSync(file(name),value);
  const clear = name => fs.unlinkSync(file(name));
  const git = (...args) => execFileSync('git',['-C',file('repository'),...args],{encoding:'utf8'}).trim();
  const original = JSON.parse(read('repository/generated/plan.json'));
  const publish = (plan,message) => {
    write('repository/generated/plan.json',JSON.stringify(plan));
    git('-c','user.name=Fixture','-c','user.email=fixture@example.test','commit','-qam',message);
    return git('rev-parse','HEAD');
  };
  const wait = async (condition,why) => {
    for(let i=0;i<250;i++) {
      if(condition()) return;
      await delay(100);
    }
    assert.fail(why+'\n'+db('SELECT status FROM provider_worker')+'\n'+db('SELECT id,result FROM provider_request ORDER BY submitted DESC LIMIT 2'));
  };
  const open = async () => {
    const client = await connect();
    assert.equal((await client.next())[1].tag,'Accepted');
    return client;
  };
  const client = await open();
  const view = async () => {
    client.send('snapshot',{tag:'Status'});
    const [,reply] = await client.next();
    assert.equal(reply.tag,'View',JSON.stringify(reply));
    return reply.contents[1];
  };
  const checkedView = async () => {
    const first = await view();
    if(!first.publisher.startsWith('unknown ')) return first;
    await wait(()=>db('SELECT revision FROM provider_worker WHERE publisher IS NOT NULL')===first.revision,
               'The worker did not check the publisher of '+first.revision+'.');
    return view();
  };
  const submit = async (key,revision,task,session=client) => {
    session.send(key,{tag:'Submit',contents:[revision,task]});
    const [,reply] = await session.next();
    assert.equal(reply.tag,'Accepted',JSON.stringify(reply));
  };
  const finish = async (success=true,session=client) => {
    let reply;
    do { [,reply] = await session.next(); } while (reply.tag==='Progress');
    assert.equal(reply.tag,'Finished',JSON.stringify(reply));
    assert.equal(reply.contents[0],success,reply.contents[1]);
    return reply.contents[1];
  };
  const deploy = (node,saved=null) => ({tag:'Deploy',contents:[saved,node ? {tag:'Server',contents:node} : {tag:'Fleet'}]});
  const preview = {tag:'Preview',contents:{tag:'Server',contents:'node2'}};
  const base = git('rev-parse','HEAD');
  const probe = async expected => {
    const check = await connect(null,null,null,{tag:'Probe',contents:[repository.url,repository.branch]});
    assert.equal((await check.next())[1].tag,expected);
    check.ws.close();
  };
  await wait(()=>db('SELECT heartbeat FROM provider_worker'),'Worker did not start.');
  write('publisher-failed');
  await probe('Refused');
  // A cold check can outlast the probe. The service must refuse readiness
  // while the worker is still checking as well as after the failure.
  await wait(()=>db("SELECT status FROM provider_worker WHERE status LIKE '%Fixture publisher evaluation failed%'"),
             'The idle worker did not report the publisher failure.');
  await probe('Refused');
  assert.match((await view()).publisher,/^unknown /);
  clear('publisher-failed');
  write('publisher-local');
  db("UPDATE provider_worker SET recheck_at=now()");
  assert.match((await checkedView()).publisher,/^local /);
  await probe('Finished');
  assert.equal(db('SELECT count(*) FROM provider_request'),'0');
  clear('publisher-local');
  console.log('Checked publisher evaluation and local readiness before the first request.');

  const removed = structuredClone(original);
  delete removed.environments.manual;
  const changed = publish(removed,'Remove a profile from node1.');
  const snapshot = await checkedView();
  assert.equal(snapshot.checkoutRevision,base);
  assert.equal(snapshot.revision,changed);
  assert.match(snapshot.publisher,/^service /);
  await submit('first-preview',changed,preview);
  assert.match(await finish(false),/fleet deployment/);
  assert.equal((await view()).selected,null);
  await submit('first-preparation',changed,{tag:'Prepare'});
  await finish();
  const [saved] = (await view()).prepared;
  await submit('first-deployment',changed,deploy('node2',saved));
  assert.match(await finish(false),/fleet deployment/);
  assert(!fs.existsSync(file('activated')));
  console.log('Checked the scope of the first preview and saved deployment.');

  const revision = publish(original,'Restore the profile.');
  const extra = structuredClone(original);
  extra.nodes.node3 = {};
  write('access-plan',JSON.stringify(extra));
  await submit('mismatch',revision,preview);
  assert.match(await finish(false),/differs from generated/);
  clear('access-plan');

  write('abandoned-copy');
  await submit('preview-observed-move',revision,preview);
  assert.match(await finish(false),/fleet deployment/);
  clear('abandoned-copy');
  assert(!fs.existsSync(file('activated')));

  write('publisher-failed');
  db("INSERT INTO provider_branch_deployment (singleton,provider_url,provider_branch,seen_commit,retry_at) "+
     "SELECT TRUE,provider_url,provider_branch,'',now() FROM provider_request LIMIT 1");
  await wait(()=>db("SELECT status FROM provider_worker WHERE status LIKE '%Fixture publisher evaluation failed%'"),'Missing publisher failure.');
  await delay(2300);
  await probe('Refused');
  clear('publisher-failed');
  write('publisher-local');
  db("UPDATE provider_branch_deployment SET retry_at=now()");
  await submit('one-server',revision,deploy('node1'));
  await wait(()=>db("SELECT status FROM provider_worker WHERE status LIKE '%local deployment%'"),'Missing local pause.');
  assert.match((await checkedView()).publisher,/^local /);
  const checks = () => read('nix.log').split('#lib.provider --apply').length;
  const count = checks();
  await delay(2400);
  assert.equal(checks(),count);
  clear('publisher-local');
  // Expire only the timer. No notification arrives to resume the delivery.
  db("UPDATE provider_worker SET recheck_at=now()");
  await finish();
  await wait(()=>db('SELECT deployed_commit FROM provider_branch_deployment')===revision,'Lost the first fleet delivery.');
  const activations = node => read('activated').split('\n').filter(s=>s===`"${node}"."system"`).length;
  assert.equal(activations('node1'),1);
  assert.equal(activations('node2'),1);
  console.log('Checked readiness, backoff and resumption of the first fleet delivery.');

  assert.match((await view()).publisher,/^service /);
  const second = await open();
  write('hold');
  await submit('overlap-first',revision,deploy('node1'));
  await wait(()=>activations('node1')===2,'First server did not start.');
  await submit('overlap-second',revision,deploy('node2'),second);
  clear('hold');
  await finish();
  await finish(true,second);
  assert.equal(activations('node2'),2);

  // Keep the WebSocket open across an interruption. A second submission
  // with the original ID must retrieve the result without another activation.
  for (const boundary of ['before-switch','after-switch','before','after']) {
    const id = 'restart-'+boundary;
    const before = activations('node1');
    let generation = null;
    if (boundary.endsWith('-switch')) {
      const existing = (await view()).prepared;
      await submit('save-'+id,revision,{tag:'Prepare'});
      await finish();
      generation = (await view()).prepared.find(name=>!existing.includes(name));
      assert(generation);
    }
    const start = checks();
    write('pause-'+boundary);
    await submit(id,revision,deploy('node1',generation));
    await wait(()=>fs.existsSync(file('paused')),'Worker did not reach '+boundary+'.');
    await restart(()=>{clear('pause-'+boundary);clear('paused');});
    await finish();
    assert(checks() >= start+2,'The restarted worker did not recheck the publisher.');
    assert.equal(db("SELECT count(*) FROM provider_attempt WHERE request_id='"+id+"' AND finished_at IS NOT NULL"),'2');
    const events = db("SELECT event->>'tag' FROM provider_progress WHERE attempt="+
                      "(SELECT max(id) FROM provider_attempt WHERE request_id='"+id+"') ORDER BY sequence").split('\n');
    assert(events.includes('ProfileInspected') && events.indexOf('ProfileInspected')<events.indexOf('ActivationStarted'),events);
    const completed = activations('node1');
    if(boundary==='after') assert(completed>before);
    else assert.equal(completed,before+1);
    if(generation) {
      const status = await view();
      assert.equal(status.selected,generation);
      assert(!status.prepared.includes(generation),'The selected generation is still listed as a preparation.');
    }
    await submit(id,revision,deploy('node1',generation));
    await finish();
    assert.equal(activations('node1'),completed);
  }
  const countBeforeFailure = activations('node1');
  write('pause-before');
  await submit('restart-inspection',revision,deploy('node1'));
  await wait(()=>fs.existsSync(file('paused')),'Worker did not reach activation.');
  await restart(()=>{write('fail-inspection');clear('pause-before');clear('paused');});
  assert.match(await finish(false),/Inspection unavailable/);
  clear('fail-inspection');
  assert.equal(activations('node1'),countBeforeFailure);
  console.log('Checked interruptions during selection and activation, including failed inspection.');

  const third = await open();
  const selected = (await view()).selected;
  const beforeShared = activations('node1');
  write('hold');
  write('node2-failure');
  await submit('provides-node1',revision,deploy('node1',selected));
  await wait(()=>activations('node1')===beforeShared+1,'Node1 did not start.');
  await submit('partial-fleet',revision,deploy(null,selected),second);
  await submit('covered-node1',revision,deploy('node1',selected),third);
  clear('hold');
  await finish();
  await finish(false,second);
  await finish(true,third);
  second.ws.close();
  third.ws.close();
  clear('node2-failure');
  assert.equal(activations('node1'),beforeShared+1);
  const rows = (await view()).deployments;
  for(const id of ['partial-fleet','covered-node1']){
    const row = rows.find(row=>row.startsWith(id+' '));
    const recorded = db("SELECT message FROM provider_request_output WHERE request='"+id+"' ORDER BY sequence");
    for(const detail of [selected,'node1.system','node1.main']){
      assert(row.includes(detail),row);
      assert(recorded.includes(detail),recorded);
    }
  }
  const result = rows.find(row=>row.startsWith('partial-fleet '));
  const page = path => execFileSync('curl',['-fsS','--unix-socket',file('service.sock'),'--cookie',
    'hostenv_session=admin','http://localhost/ui/'+path],{encoding:'utf8'});
  const deployments = page('deployments');
  for(const detail of ['partial-fleet',(await view()).selected,'Confirmed node1.','node1.system','Outstanding node2.system']){
    assert(result.includes(detail),result);
    assert(deployments.includes(detail),detail);
  }
  console.log('Checked concurrent redeployment and partial fleet results.');

  // Simulate losing the reply to a profile switch. Only an operation
  // allowed to recover the selection can record how the switch ended.
  const records = 'checkout/.hostenv-provider/';
  const link = records+'provider-plan';
  const numbered = fs.readlinkSync(file(link));
  const store = fs.realpathSync(file(link));
  const activated = read('activated');
  db("INSERT INTO provider_progress (attempt,event) SELECT attempt,event FROM provider_progress "+
     "WHERE event->>'tag'='DeploymentPlanned' ORDER BY sequence DESC LIMIT 1");
  const progress = () => db("SELECT count(*) FROM provider_progress");
  const prior = progress();
  await submit('inspect-switch',revision,preview);
  await finish();
  assert.equal(progress(),prior);
  assert.equal(fs.readlinkSync(file(link)),numbered);
  clear(link);
  const updatePreview = {tag:'Update',contents:[true,['acme__site']]};
  for (const task of [preview,updatePreview]) {
    await submit('missing-selection-'+task.tag,revision,task);
    const message = await finish(false);
    assert.match(message,/provider-plan/);
    assert.match(message,/hostenv repair/);
    assert.doesNotMatch(message,/HOSTENV_PROVIDER_ARCHIVE/);
    assert(message.includes(store),message);
    assert(!fs.readdirSync(file(records)).includes('provider-plan'));
    assert.equal(fs.realpathSync(file(records+numbered)),store);
    assert.equal(progress(),prior);
  }
  await submit('recover-selection',revision,{tag:'Prepare'});
  await finish();
  assert.equal(fs.realpathSync(file(link)),store);
  assert.equal(db("SELECT event->>'tag' FROM provider_progress ORDER BY sequence DESC LIMIT 1"),'DeploymentStarted');
  assert.equal(read('activated'),activated);
  console.log('Checked preview and recovery of an interrupted profile switch.');

  const candidate = plan => write('candidate-plan.json',JSON.stringify(plan));
  const moved = structuredClone(original);
  moved.environments.main.node = 'node2';
  candidate(moved);
  const update = {tag:'Update',contents:[false,['acme__site']]};
  await submit('move',revision,update);
  assert.match(await finish(false),/handoff/);
  assert.equal(git('rev-parse','HEAD'),revision);
  write('plan-failure');
  const both = {tag:'Update',contents:[false,['acme__site','manual__site']]};
  await submit('partial-move',revision,both);
  assert.match(await finish(false),/handoff/);
  assert.equal(git('rev-parse','HEAD'),revision);
  clear('plan-failure');
  candidate(original);
  write('lose-push-reply');
  const before = read('activated');
  await submit('update',revision,update);
  await finish();
  const updated = git('rev-parse','HEAD');
  assert.notEqual(updated,revision);
  assert(!fs.existsSync(file('lose-push-reply')));
  assert.equal(db("SELECT proposed_commit FROM provider_request WHERE id='update'"),updated);
  db("UPDATE provider_branch_deployment SET retry_at=now(),delivery_generation=delivery_generation+1");
  await wait(()=>db("SELECT seen_commit FROM provider_branch_deployment WHERE retry_at IS NULL")===updated,
             'The worker did not recognise its own push.');
  assert.equal(read('activated'),before);
  console.log('Checked placement and a lost Git push acknowledgement.');

  write('diagnostic');
  await submit('profile',updated,{tag:'Deploy',contents:[null,{tag:'Environment',contents:['main','node1']} ]});
  await finish(false);
  clear('diagnostic');
  assert(db("SELECT message FROM provider_request_output WHERE request='profile'").includes('Fixture derivation error.'));

  db("INSERT INTO provider_cancelled_destination VALUES ('node2')");
  write('abandoned-copy');
  await submit('cleanup',updated,deploy());
  await finish(false);
  assert(db("SELECT pause FROM provider_request WHERE id='cleanup'"));
  assert(page('deployments').includes('Resume deployments'));
  await submit('after-cleanup',updated,deploy('node1'));
  await delay(2000);
  assert.equal(db("SELECT started IS NULL FROM provider_request WHERE id='after-cleanup'"),'t');
  clear('abandoned-copy');
  assert.equal(curl('--cookie','hostenv_session=admin','--data','csrf=csrf&action=resume&request=cleanup',
    'http://localhost/ui/deployment'),'302');
  await finish();
  console.log('Checked diagnostics and the queue-wide cleanup hold.');

  const work = read('activated');
  write('plan-failure');
  const lock = JSON.parse(read('lock-content'));
  lock.rev = 'd'.repeat(40);
  write('lock-content',JSON.stringify(lock));
  await submit('partial-update',updated,both);
  assert.match(await finish(false),/manual__site/);
  clear('plan-failure');
  const partial = git('rev-parse','HEAD');
  assert.notEqual(partial,updated);
  const pins = JSON.parse(read('repository/.tack/pins.lock.json'));
  assert.equal(pins.acme__site.rev,lock.rev);
  assert.notEqual(pins.manual__site.rev,lock.rev);
  assert.equal(read('activated'),work);
  console.log('Partial updates retained the rejected project and refused service moves.');

  const plan = JSON.parse(read('repository/generated/plan.json'));
  // Hold the automatic deployment while a manual request for node1
  // arrives. The fleet will confirm node1 and fail on node2.
  plan.nodes.node2.fixedSetting = 'changed';
  const fleet = publish(plan,'Change the provider settings.');
  const firstCount = activations('node1');
  const secondCount = activations('node2');
  write('hold');
  write('node2-failure');
  db("UPDATE provider_branch_deployment SET retry_at=now(),delivery_generation=delivery_generation+1");
  await wait(()=>activations('node1')===firstCount+1,'The fleet did not start deploying node1.');
  await submit('during-fleet',fleet,deploy('node1'));
  clear('hold');
  await finish();
  assert.equal(activations('node1'),firstCount+1);
  assert.equal(activations('node2'),secondCount+1);
  const shared = (await view()).deployments.find(row=>row.startsWith('during-fleet '));
  assert(shared.includes('node1.system') && shared.includes('node1.main'),shared);
  assert.equal(db("SELECT count(*) FROM provider_attempt WHERE request_id='during-fleet'"),'0');
  clear('node2-failure');
  db("UPDATE provider_branch_deployment SET retry_at=now()");
  await wait(()=>db('SELECT deployed_commit FROM provider_branch_deployment')===fleet,'The fleet did not finish node2.');
  assert.equal(activations('node2'),secondCount+2);
  assert.equal(activations('node1'),firstCount+1);
  await submit('after-fleet',fleet,deploy('node1'));
  await finish();
  assert.equal(activations('node1'),firstCount+2);
  console.log('Checked a request during a failed fleet deployment, fleet retry and a later redeployment.');

  plan.nodes.node3 = {};
  plan.nodeConnections.node3 = {hostname:'pending.test',sshOpts:['-p','2222']};
  const pending = publish(plan,'Add another server.');
  await submit('prepare-new',pending,{tag:'Prepare'});
  await finish();
  const status = await view();
  const [generation] = status.inventories.find(([,inventory])=>inventory.serversInPlan.includes('node3'));
  assert(!status.nodes.includes('node3'));
  await submit('new-server',pending,deploy('node3',generation));
  assert.match(await finish(false),/SSH host key/);
  assert(page('host-keys').includes('[pending.test]:2222'));
  console.log('Checked the prepared inventory and pending SSH connection.');
  client.ws.close();
};
