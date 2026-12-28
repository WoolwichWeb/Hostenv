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
  const withSecondWorker = async test => {
    const peer = start();
    try {
      await once(peer,'spawn');
      await test();
      for (const process of [worker,peer]) {
        assert.equal(process.exitCode,null,'A worker exited during the competing claims. Check service.log.');
        assert.equal(process.signalCode,null,'A worker was interrupted during the competing claims. Check service.log.');
      }
    } finally {
      if (peer.exitCode===null && peer.signalCode===null) {
        const exited=once(peer,'exit');
        peer.kill();
        await exited;
      }
    }
  };
  try {
    await requests(args,async release=>{
      await stop('SIGKILL');
      release();
      worker = start();
    },withSecondWorker);
  } finally {
    if (worker.exitCode===null && worker.signalCode===null) await stop('SIGTERM');
    fs.closeSync(log);
  }
};

async function requests({dir,db,connect,repository,curl},restart,withSecondWorker) {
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
  db("SELECT fixture.fleet()");
  await wait(()=>db("SELECT status FROM provider_worker WHERE status LIKE '%Fixture publisher evaluation failed%'"),'Missing publisher failure.');
  await delay(2300);
  await probe('Refused');
  clear('publisher-failed');
  write('publisher-local');
  db("SELECT fixture.elapse_retry(true)");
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
    let generation = null, selectedName;
    if (boundary.endsWith('-switch')) {
      const existing = (await view()).prepared;
      await submit('save-'+id,revision,{tag:'Prepare'});
      await finish();
      generation = (await view()).prepared.find(name=>!existing.includes(name));
      assert(generation);
      selectedName=generation;
      if(boundary==='before-switch'){
        const path=db(`SELECT store_path FROM deployment.open_preparations WHERE public_name='${generation}'`);
        write('same-output',path);
        await submit('repeat-preparation',revision,{tag:'Prepare'});
        await finish();
        clear('same-output');
        generation=(await view()).prepared.find(name=>!existing.includes(name) && name!==selectedName);
        assert(generation && generation!==selectedName,'Two reviews of the same output need different identifiers.');
        assert.equal(db(`SELECT count(*) FROM deployment.preparations r JOIN deployment.generations g ON g.id=r.generation_id WHERE g.store_path='${path}'`),'2');
      }
      await restart(()=>{});
      assert((await view()).prepared.includes(generation));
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
    if(boundary.endsWith('-switch')){
      const recovered=db("SELECT tag FROM deployment.progress p JOIN deployment.events e ON e.id=p.event_id "+
        "JOIN deployment.client_requests r ON r.operation_id=e.operation_id "+
        "WHERE r.public_request_id='"+id+"' AND e.attempt_number=1 AND tag IN ('DeploymentStarted','SelectionNotMade')");
      assert.equal(recovered,boundary==='before-switch'?'SelectionNotMade':'DeploymentStarted');
    }
    const completed = activations('node1');
    if(boundary==='after') assert(completed>before);
    else assert.equal(completed,before+1);
    if(generation) {
      const status = await view();
      assert.equal(status.selected,selectedName);
      assert(!status.prepared.includes(generation),'The selected generation is still listed as a preparation.');
      if(boundary==='before-switch'){
        const secondCount=activations('node2');
        await submit('second-server',revision,deploy('node2',generation));
        await finish();
        assert.equal(activations('node2'),secondCount+1);
        assert.equal(db("SELECT public_request_id,string_agg(DISTINCT server_name,',') FROM deployment.deployment_history "+
          "WHERE public_request_id IN ('restart-before-switch','second-server') AND store_path IS NOT NULL "+
          "GROUP BY public_request_id ORDER BY public_request_id"),'restart-before-switch|node1\nsecond-server|node2');
      }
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
  fs.mkdirSync(file('toplevel'));
  fs.symlinkSync('toplevel',file('current-system'));
  write('installed');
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
  const page = path => execFileSync('admin-client',['-fsS','--unix-socket',file('service.sock'),'--cookie',
    'hostenv_session=admin','http://localhost/ui/'+path],{encoding:'utf8'});
  const deployments = page('deployments');
  for(const detail of ['partial-fleet',(await view()).selected,'Confirmed node1.','node1.system','Outstanding node2.system']){
    assert(result.includes(detail),result);
    assert(deployments.includes(detail),detail);
  }
  console.log('Checked concurrent redeployment and partial fleet results.');

  // After recovering a switch, previews may inspect the selection but
  // only an authorised writer can repair a missing link.
  const records = 'checkout/.hostenv-provider/';
  const link = records+'provider-plan';
  const numbered = fs.readlinkSync(file(link));
  const store = fs.realpathSync(file(link));
  const activated = read('activated');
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
  assert.equal(progress(),prior,'Repairing a link duplicated deployment progress.');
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
  db("SELECT fixture.fleet()");
  await wait(()=>db("SELECT seen_commit FROM provider_branch_deployment WHERE retry_at IS NULL")===updated,
             'The worker did not recognise its own push.');
  assert.equal(read('activated'),before);
  console.log('Checked placement and a lost Git push acknowledgement.');

  write('diagnostic');
  await submit('profile',updated,{tag:'Deploy',contents:[null,{tag:'Environment',contents:['main','node1']} ]});
  await finish(false);
  clear('diagnostic');
  assert(db("SELECT message FROM provider_request_output WHERE request='profile'").includes('Fixture derivation error.'));

  db("INSERT INTO handoff.provider_cancelled_destination (provider_id,node) VALUES (fixture.provider_id(),'node2')");
  write('abandoned-copy');
  await submit('cleanup',updated,deploy());
  await finish(false);
  assert(db("SELECT pause FROM provider_request WHERE id='cleanup'"));
  assert(page('deployments').includes('Resume deployments'));
  await submit('after-cleanup',updated,deploy('node1'));
  await delay(2000);
  assert.equal(db("SELECT started IS NULL FROM provider_request WHERE id='after-cleanup'"),'t');
  clear('abandoned-copy');
  const admin = await connect();
  await admin.next();
  admin.send('resume',{tag:'Admin',contents:{tag:'ResumeRequest',contents:'cleanup'}});
  assert.equal((await admin.next())[1].contents[1].tag,'QueueUpdated');
  admin.ws.close();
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
  assert.equal(db("SELECT p.flake_input,u.outcome,old.commit_hash,new.commit_hash FROM deployment.project_update_results u "+
    "JOIN provider_attempt a USING(provider_id,operation_id,attempt_number) JOIN repository.projects p ON p.id=u.project_id "+
    "JOIN repository.revisions old ON old.id=u.previous_revision_id LEFT JOIN repository.revisions new ON new.id=u.proposed_revision_id "+
    "WHERE a.request_id='partial-update' ORDER BY p.flake_input"),
    'acme__site|succeeded|'+JSON.parse(git('show',updated+':.tack/pins.lock.json')).acme__site.rev+'|'+lock.rev+'\nmanual__site|failed|'+pins.manual__site.rev+'|');
  assert.equal(read('activated'),work);
  console.log('Partial updates retained the rejected project and refused service moves.');

  const plan = JSON.parse(read('repository/generated/plan.json'));
  // Hold the automatic deployment while a manual request for node1
  // arrives. The fleet will confirm node1 and fail on node2.
  plan.nodes.node2.fixedSetting = 'changed';
  plan.environments.main.deploymentVerification={checks:[{request:{virtualHost:'health.test'}}]};
  // Block the confirmation transaction after the separate health result
  // has committed. A request cannot share that result on its own.
  const barrier=spawn('psql',['-XqAt','-h',dir,'-d','hostenv_provider','-v','ON_ERROR_STOP=1']);
  barrier.stdin.write("SELECT pg_advisory_lock(4415); SELECT 'ready';\n");
  await once(barrier.stdout,'data');
  db(`CREATE FUNCTION wait_for_confirmation() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      IF EXISTS (SELECT FROM deployment.targets WHERE id=NEW.target_id AND server_name='node1' AND profile_name='main') THEN
        PERFORM pg_advisory_xact_lock(4415);
      END IF;
      RETURN NEW;
    END $$;
    CREATE TRIGGER pause_confirmation BEFORE INSERT ON deployment.confirmations
    FOR EACH ROW EXECUTE FUNCTION wait_for_confirmation()`);
  const fleet = publish(plan,'Change the provider settings.');
  const firstCount = activations('node1');
  const secondCount = activations('node2');
  write('hold');
  write('node2-failure');
  db("SELECT fixture.fleet()");
  await wait(()=>activations('node1')===firstCount+1,'The fleet did not start deploying node1.');
  await submit('during-fleet',fleet,deploy('node1'));
  clear('hold');
  await wait(()=>db("SELECT count(*) FROM pg_locks WHERE locktype='advisory' AND objid=4415 AND NOT granted")==='1',
    'The fleet did not reach the confirmation after the health check.');
  assert.equal(db("SELECT success IS NULL AND started IS NULL FROM provider_request WHERE id='during-fleet'"),'t');
  assert.equal(db(`SELECT v.result FROM deployment.verification_results v JOIN deployment.target_events e USING(provider_id,event_id)
    JOIN deployment.targets t ON t.id=e.target_id JOIN deployment.progress pr ON pr.event_id=e.event_id
    WHERE t.server_name='node1' AND t.profile_name='main' ORDER BY pr.sequence DESC LIMIT 1`),'passed');
  barrier.stdin.end();
  await once(barrier,'exit');
  await finish();
  db('DROP TRIGGER pause_confirmation ON deployment.confirmations; DROP FUNCTION wait_for_confirmation()');
  assert.equal(activations('node1'),firstCount+1);
  assert.equal(activations('node2'),secondCount+1);
  const shared = (await view()).deployments.find(row=>row.startsWith('during-fleet '));
  assert(shared.includes('node1.system') && shared.includes('node1.main'),shared);
  const fulfilled = db("SELECT t.profile_name FROM provider_attempt a JOIN deployment.attempt_plans ap USING(provider_id,operation_id,attempt_number) "+
    "JOIN deployment.targets t ON t.plan_id=ap.plan_id JOIN deployment.requirements r ON r.target_id=t.id "+
    "LEFT JOIN deployment.fulfilments f ON f.requirement_id=r.id WHERE request_id='during-fleet' AND t.server_name='node1' "+
    "GROUP BY t.profile_name HAVING bool_and(f.confirmation_id IS NOT NULL)").split('\n');
  assert.deepEqual(fulfilled.sort(),['system',...Object.keys(plan.environments)].sort());
  clear('node2-failure');
  db("SELECT fixture.elapse_retry(true)");
  await wait(()=>db('SELECT deployed_commit FROM provider_branch_deployment')===fleet,'The fleet did not finish node2.');
  assert.equal(activations('node2'),secondCount+2);
  assert.equal(activations('node1'),firstCount+1);
  await submit('after-fleet',fleet,deploy('node1'));
  await finish();
  assert.equal(activations('node1'),firstCount+2);
  console.log('Checked a request during a failed fleet deployment, fleet retry and a later redeployment.');

  // A second failure leaves a real fleet retry pending during the local repair.
  plan.nodes.node2.fixedSetting = 'repair';
  const repair = publish(plan,'Update a second server before a local repair.');
  write('node2-failure');
  db("SELECT fixture.fleet()");
  await wait(()=>db("SELECT attempted_commit FROM provider_branch_deployment WHERE status LIKE '%failed%'")===repair,
             'The worker did not retain the failed fleet request.');
  const address = db("SELECT webhook_address FROM projects WHERE repo_id=700");
  assert.equal(curl('-H','Content-Type: application/json','-H','X-Gitlab-Token: original-secret',
                    '--data','{}','http://localhost/webhook/'+address),'202');
  const later = db("SELECT e.id,e.generation FROM webhook_events e JOIN projects p ON p.id=e.project_id WHERE p.repo_id=700");
  assert(later);
  db("UPDATE webhook_events SET available_at=now()+interval '1 hour' WHERE project_id=(SELECT id FROM projects WHERE repo_id=700)");
  write('publisher-local');
  clear('node2-failure');
  db("SELECT fixture.elapse_retry(true)");
  await wait(()=>db('SELECT local_since FROM provider_worker'),'The worker ignored the switch to local.');
  const received = db('SELECT delivery_generation FROM provider_branch_deployment');
  const repaired = read('activated');
  clear('installed');
  clear('current-system');
  const checkApplications = before => {
    const activated = read('activated').slice(before.length).trim().split('\n');
    assert.deepEqual(activated.sort(),Object.keys(plan.environments).map(name=>`"node1"."${name}"`).sort());
    return read('activated');
  };
  const inventory = `SELECT relation_name,encode(key_digest,'hex'),encode(row_digest,'hex')
    FROM handoff.inventory() ORDER BY 1,2`;
  const backup = () => execFileSync('psql',['-XqAt','-v','ON_ERROR_STOP=1'],{
    cwd:dir, encoding:'utf8', env:{...process.env,PGHOST:dir,PGDATABASE:'hostenv_provider'},
    // Read the expected records and take the dump from the same committed state.
    input:String.raw`BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
      -- Only the test coordinator waits inside a transaction for the dump process.
      SET LOCAL idle_in_transaction_session_timeout = '60s';
      SELECT pg_export_snapshot() AS snapshot \gset
      \setenv SNAPSHOT :snapshot
      \! pg_dump -Fc --snapshot="$SNAPSHOT" -f backup
      \if :SHELL_ERROR
        DO $$ BEGIN RAISE EXCEPTION 'Could not dump the provider database'; END $$;
      \endif
      ${inventory};
      COMMIT;`
  }).trim();
  const ownership=db('SELECT installation_id,checkout_path FROM webhook_queue_checkout');
  const epoch=db('SELECT ownership_epoch FROM local.authority');
  const beforeLoss=db('SELECT count(*) FROM deployment.attempts');
  const retained=db('SELECT store_path FROM deployment.generations ORDER BY 1');
  assert(retained);
  await restart(()=>{
    const web = Number(process.env.PROVIDER_WEB_PID);
    const original=backup();
    process.kill(web,'SIGSTOP');
    execFileSync('pg_ctl',['-D',file('db'),'-m','fast','stop']);
    try {
      clear('publisher-local');
      const cwd = file('repair');
      execFileSync('git',['clone','-q',file('repository'),cwd]);
      const working = structuredClone(plan);
      working.environments.main.canonicalHost='127.0.0.1';
      write('repair/generated/plan.json',JSON.stringify(working));
      const env = {...process.env,LOCAL_PROFILE_TEST:'repair',XDG_STATE_HOME:file('personal')};
      const digest = value=>require('node:crypto').createHash('sha256').update(value).digest('hex');
      const identity = repository.url+' ('+repository.branch+') at https://127.0.0.1';
      fs.mkdirSync(file('personal/hostenv/workstations'),{recursive:true});
      write('personal/hostenv/workstations/'+digest(identity),'private-fixture');
      const cli = (...args)=>require('node:child_process').spawnSync(process.env.HOSTENV_TEST_CLI,args,
        {cwd,env,encoding:'utf8',timeout:30000});
      const outage=cli('deploy');
      assert.equal(outage.status,1,outage.stderr);
      assert.match(outage.stderr,/Could not communicate with 127.0.0.1/);
      assert(!fs.existsSync(file('local-activations')));
      assert(!fs.existsSync(file('repair/.hostenv-provider')));
      fs.appendFileSync(file('repair/flake.nix'),'\n# publisher = "local"\n');
      clear('repair/state.json');
      const missing=cli('deploy','--node','node2');
      assert.equal(missing.status,1,missing.stderr);
      assert.match(missing.stderr,/state.json/);
      assert(!fs.existsSync(file('local-activations')));
      execFileSync('git',['restore','state.json'],{cwd});
      const run=cli('deploy','--node','node2');
      assert.equal(run.status,0,run.stderr);
      assert.equal(read('local-activations').trim(),'"node2"."system"');
      working.nodes.node2.settingAfterRepair=true;
      write('repair-plan',JSON.stringify(working));
      const next=cli('deploy','--node','node2');
      assert.equal(next.status,0,next.stderr);
      assert.equal(JSON.parse(read('repair/generated/plan.json')).nodes.node2.settingAfterRepair,true);
      const ledger=JSON.parse(read('repair/state.json'));
      assert.equal(ledger.retired.uid,2100);
      assert.deepEqual(ledger.retired.virtualHosts,['retired.test']);
      assert(!read('repair/state.json').includes('private-fixture'));
      write('installed');
      fs.symlinkSync('toplevel',file('current-system'));
    } finally {
      execFileSync('pg_ctl',['-D',file('db'),'-o',"-h '' -k "+dir+" -c dynamic_shared_memory_type=mmap",'-l',file('postgres.log'),'-w','start']);
      try {
        execFileSync('psql',['-XqAt','-h',dir,'-d','postgres','-v','ON_ERROR_STOP=1',
          '-c','ALTER DATABASE hostenv_provider RENAME TO offline',
          '-c','CREATE DATABASE hostenv_provider']);
        execFileSync('pg_restore',['--no-owner','-f',file('restore.sql'),file('backup')]);
        execFileSync('psql',['-XqAt','-h',dir,'-d','hostenv_provider','-v','ON_ERROR_STOP=1','-1',
          '-f',file('restore.sql'),'-c','SELECT local.pause_restore()']);
        assert.deepEqual(db(inventory).split('\n'),original.split('\n'),'The backup changed the shared records.');
        assert.equal(db('SELECT store_path FROM deployment.generations ORDER BY 1'),retained);
      } finally { process.kill(web,'SIGCONT'); }
    }
  });
  const resumeOwner = n => db(`SELECT local.resume_restore(installation_id,checkout_path,${n}) FROM webhook_queue_checkout`);
  assert.equal(resumeOwner(Number(epoch)+1),'f');
  await delay(2200);
  assert.equal(db('SELECT mode FROM local.authority'),'paused');
  assert.equal(db('SELECT count(*) FROM deployment.attempts'),beforeLoss);
  assert.equal(read('activated'),repaired);
  assert.equal(db('SELECT installation_id,checkout_path FROM webhook_queue_checkout'),ownership);
  assert.equal(resumeOwner(epoch),'t');
  await wait(()=>db('SELECT deployed_commit FROM provider_branch_deployment')===repair,'The restarted worker lost the repaired deployment.');
  assert.equal(db('SELECT delivery_generation FROM provider_branch_deployment'),received);
  const reactivated = checkApplications(repaired);
  assert.equal(db("SELECT e.id,e.generation FROM webhook_events e JOIN projects p ON p.id=e.project_id WHERE p.repo_id=700"),later);
  const latest = db("SELECT event FROM provider_progress WHERE attempt=(SELECT max(id) FROM provider_attempt) ORDER BY sequence");
  for(const tag of ['ProfileInspected','VerificationFinished','TargetConfirmed']) assert(latest.includes(tag),latest);
  assert(latest.includes('node1') && latest.includes('node2'),latest);
  assert.equal(db('SELECT local_since FROM provider_worker'),'');
  clear('installed');
  clear('current-system');
  console.log('Checked the repaired fleet and accounted for the saved delivery after restart.');

  // A working edit affects the workstation immediately. The worker reads
  // only the publisher in the Git revision it checked, even after a restart.
  const localSetting = '{ provider.deployment.publisher = "local"; }\n';
  const hostedSetting = read('repository/flake.nix');
  write('repair/flake.nix',localSetting);
  plan.environments.main.deploymentVerification={checks:[{request:{virtualHost:'health.test'}}]};
  write('repair-plan',JSON.stringify(plan));
  await restart(()=>db("UPDATE provider_worker SET check_requested=true,checked_at=NULL,recheck_at=NULL,publisher=NULL"));
  await wait(()=>db("SELECT revision FROM provider_worker WHERE publisher='service'")===repair,
             'A workstation edit changed the worker publisher.');
  const deployLocally = extra => require('node:child_process').spawnSync(process.env.HOSTENV_TEST_CLI,['deploy','--node','node1'],
    {cwd:file('repair'),env:{...process.env,LOCAL_PROFILE_TEST:'repair',XDG_STATE_HOME:file('personal'),...extra},encoding:'utf8',timeout:30000});
  write('failed-check');
  const failedCheck=deployLocally({});
  assert.equal(failedCheck.status,1,failedCheck.stderr);
  assert.match(failedCheck.stdout+failedCheck.stderr,/Health fixture unavailable/);
  clear('failed-check');
  write('repository/flake.nix',localSetting);
  const localCommit=publish(plan,'Pause the worker for local verification.');
  const notifyBranch=()=>db("SELECT fixture.fleet()");
  notifyBranch();
  await wait(()=>db("SELECT revision FROM provider_worker WHERE publisher='local'")===localCommit,
             'The worker missed the local publisher on the branch.');
  assert.equal(read('activated'),reactivated);
  write('installed');
  fs.symlinkSync('toplevel',file('current-system'));
  let resumed, delivery;
  await restart(()=>{
    write('repository/flake.nix',hostedSetting);
    resumed=publish(plan,'Resume hosted deployment after a failed health check.');
    delivery=notifyBranch();
  });
  await wait(()=>db("SELECT deployed_commit FROM provider_branch_deployment WHERE retry_at IS NULL")===resumed,
             'The worker missed the publisher change during restart.');
  assert.equal(db("SELECT delivery_generation FROM provider_branch_deployment"),delivery);
  assert.equal(db("SELECT count(*) FROM provider_attempt WHERE revision='"+resumed+"'"),'1');
  const checked=db("SELECT event FROM provider_progress WHERE attempt=(SELECT id FROM provider_attempt WHERE revision='"+resumed+"') ORDER BY sequence");
  assert.match(checked,/ChecksPassed/);
  assert.match(checked,/ProfileInspected/);
  checkApplications(reactivated);
  assert.equal(db("SELECT e.id,e.generation FROM webhook_events e JOIN projects p ON p.id=e.project_id WHERE p.repo_id=700"),later);
  assert(!read('repository/state.json').includes('private-fixture'));
  console.log('Rechecked a failed local health check and handled the saved publisher change once.');

  // Leave automatic deployment idle. Check a second pause and a fresh
  // deliberate redeployment of the very same generation.
  write('publisher-local');
  db("UPDATE provider_worker SET check_requested=true,checked_at=NULL,recheck_at=NULL");
  await wait(()=>db("SELECT local_since FROM provider_worker"),'The worker missed the second local pause.');
  clear('installed');
  // Simulate disabled rollback. This profile has no mandatory health check.
  assert(!plan.environments.manual.deploymentVerification);
  const failedActivation=deployLocally({FAIL_LOCAL_ACTIVATION:'"node1"."manual"'});
  assert.equal(failedActivation.status,1,failedActivation.stderr);
  assert.match(failedActivation.stdout+failedActivation.stderr,/Activation failed after installing/);
  assert(fs.existsSync(file('installed')));
  clear('publisher-local');
  assert(Number(db('SELECT count(*) FROM deployment.reassessments WHERE resolved_event_id IS NULL'))>0);
  const beforeManual=read('activated');
  await submit('manual-repair',resumed,deploy());
  await finish();
  const afterManual=checkApplications(beforeManual);
  assert.equal(db("SELECT count(*) FROM deployment.reassessments r JOIN deployment.targets t ON t.id=r.target_id WHERE r.resolved_event_id IS NULL AND t.server_name IN ('node1','node2') AND t.profile_name='system'"),'0');
  await submit('repeat-manual',resumed,deploy());
  await finish();
  const repeated=read('activated').slice(afterManual.length);
  for(const target of ['"node1"."system"','"node2"."system"','"node1"."main"']) assert(repeated.includes(target),repeated);
  clear('current-system');
  console.log('A fresh fleet request activated the reassessed targets again.');

  // Another local pause must invalidate previous observations. The profile
  // still matches, but the system is now running a different closure.
  const previousPause=db("SELECT local_since FROM provider_worker");
  write('publisher-local');
  db("UPDATE provider_worker SET check_requested=true,checked_at=NULL,recheck_at=NULL");
  await wait(()=>db("SELECT publisher FROM provider_worker")==='local' &&
    db("SELECT local_since FROM provider_worker")!==previousPause,'The worker missed a later local pause.');
  clear('publisher-local');
  fs.symlinkSync('repair',file('current-system'));
  const beforeMismatch=activations('node2');
  await submit('different-running-system',resumed,deploy('node2'));
  await finish();
  assert.equal(activations('node2'),beforeMismatch+1);
  clear('current-system');
  clear('installed');

  plan.nodes.node3 = {};
  plan.nodeConnections.node3 = {hostname:'pending.test',sshOpts:['-p','2222']};
  const pending = publish(plan,'Add another server.');
  await submit('prepare-new',pending,{tag:'Prepare'});
  await finish();
  const status = await view();
  const [generation] = status.inventories.find(([,inventory])=>inventory.serversInPlan.includes('node3'));
  assert(!status.nodes.includes('node3'));
  await submit('new-server',pending,deploy('node3',generation));
  const heldRequest="SELECT operation_id FROM provider_request WHERE id='new-server'";
  await wait(()=>db("SELECT pending_ssh IS NOT NULL AND success IS NULL FROM provider_request WHERE id='new-server'")==='t',
    'The unapproved key should pause this request.');
  db("WITH waiting AS (INSERT INTO deployment.holds(provider_id,operation_id,reason) "+
     "VALUES(fixture.provider_id(),("+heldRequest+"),'repository') RETURNING provider_id,id) "+
     "INSERT INTO deployment.hold_explanations SELECT provider_id,id,'Review repository access' FROM waiting");
  const comparison = () => {
    const pageText=page('host-keys');
    assert(pageText.includes('[pending.test]:2222'));
    const fingerprint=execFileSync('ssh-keygen',['-lf',file('pending-key.pub')],{encoding:'utf8'}).split(' ')[1];
    for(const form of pageText.match(/<form [^>]*class="comparison"[^>]*>.*?<\/form>/gs)||[]){
      const values=Object.fromEntries([...form.matchAll(/type="hidden" name="(\w+)" value="([^"]*)"/g)].map(([,k,v])=>[k,v]));
      if(values.fingerprint===fingerprint) return new URLSearchParams({...values,action:'approve',console:fingerprint}).toString();
    }
    assert.fail('Missing review for '+fingerprint);
  };
  const approve = form => execFileSync('admin-client',['--silent','--unix-socket',file('service.sock'),
    '--cookie','hostenv_session=admin','--data','csrf=csrf&'+form,'--output','/dev/null','--write-out','%{http_code}',
    'http://localhost/ui/host-keys'],{encoding:'utf8'});
  await withSecondWorker(async () => {
    const stale=comparison();
    db("WITH resolution AS (INSERT INTO deployment.events(provider_id,operation_id,sequence_number,event_type) "+
       "SELECT provider_id,operation_id,max(sequence_number)+1,'released' FROM deployment.events "+
       "WHERE operation_id=("+heldRequest+") GROUP BY provider_id,operation_id RETURNING operation_id,sequence_number) "+
       "UPDATE deployment.holds h SET released_at=now(),resolution_sequence=r.sequence_number FROM resolution r "+
       "WHERE h.operation_id=r.operation_id AND h.reason='repository' AND h.released_at IS NULL");
    fs.copyFileSync(file('rotated-key.pub'),file('pending-key.pub'));
    assert.equal(approve(stale),'409');
    assert.equal(db(`SELECT count(*) FROM deployment.eligible_operations WHERE id=(${heldRequest})`),'0');
    assert.equal(db(`SELECT count(*) FROM deployment.attempts WHERE operation_id=(${heldRequest})`),'1');
    assert.equal(approve(comparison()),'302');
    await finish();
    assert.equal(db(`SELECT string_agg(outcome,',' ORDER BY attempt_number) FROM deployment.attempts WHERE operation_id=(${heldRequest})`),'paused,succeeded');
    assert.equal(db(`SELECT count(*) FROM deployment.ssh_approvals a JOIN deployment.reviews r ON a.review_id=r.id
      JOIN deployment.holds h ON h.id=r.hold_id WHERE h.operation_id=(${heldRequest})`),'1');
  });
  console.log('Checked the prepared inventory and pending SSH connection.');
  const movePlan = JSON.parse(read('repository/generated/plan.json'));
  movePlan.environments.main.node='node2';
  const move = publish(movePlan,'Move the service to node2.');
  candidate(movePlan);
  const selectedBefore = (await view()).selected, deployedBefore = read('activated');
  await submit('preview-move',move,{tag:'Preview',contents:{tag:'Fleet'}});
  await finish();
  await submit('save-move',move,{tag:'Prepare'});
  await finish();
  const output = db("SELECT message FROM provider_request_output WHERE request='save-move'");
  const name = (await view()).prepared.find(g=>output.includes(g));
  assert(name,'Missing prepared move.');
  assert.equal(db('SELECT count(*) FROM provider_handoff_source'),'0');
  assert.equal((await view()).selected,selectedBefore);
  assert.equal(read('activated'),deployedBefore);
  await restart(()=>{
    const settings=JSON.parse(read('config.json'));
    settings.handoffReservationFile=file('source-reservation.json');
    write('config.json',JSON.stringify(settings));
    write('test-worker-handoff');
  });
  const preparedBefore = (await view()).prepared;
  const unchanged = structuredClone(movePlan);
  unchanged.environments.main.node = 'node1';
  write('access-plan',JSON.stringify(unchanged));
  await submit('unprepared-mismatch',move,deploy());
  assert.match(await finish(false),/evaluated plan differs/);
  clear('access-plan');
  assert.equal(db('SELECT count(*) FROM provider_move'),'0');
  assert.deepEqual((await view()).prepared,preparedBefore);
  assert.equal((await view()).selected,selectedBefore);
  assert.equal(read('activated'),deployedBefore);
  await submit('deploy-move',move,deploy(null,name));
  await wait(()=>db("SELECT phase FROM provider_handoff_source")==='preparing','The reviewed service move did not start.');
  await wait(()=>db('SELECT preparation_error FROM provider_handoff_source'),'The fixture did not interrupt the destination deployment.');
  await restart(()=>{});
  client.ws.close();
  const fresh=await open();
  fresh.send('status',{tag:'Status'});
  const [,response]=await fresh.next();
  assert.equal(response.tag,'View',JSON.stringify(response));
  const during=response.contents[1];
  assert.equal(during.selected,selectedBefore);
  assert(during.deployments.some(row=>row.includes('from node1 to node2')),JSON.stringify(during.deployments));
  assert.equal(db("SELECT request_id FROM provider_move WHERE reviewed_commit='"+move+"'"),'deploy-move');
  assert.equal(db("SELECT proposed FROM provider_move WHERE reviewed_commit='"+move+"'").split('/').pop(),name);
  fresh.send('competing',{tag:'Submit',contents:[move,deploy()]});
  assert.equal((await fresh.next())[1].tag,'Refused');
  assert.equal(db("SELECT count(*) FROM provider_request WHERE id='competing'"),'0');
  fresh.ws.close();
  console.log('Preview and preparation left the selection unchanged. Deployment alone started a persistent move.');
};
