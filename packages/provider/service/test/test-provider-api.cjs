// The packaged check uses TLS through both generated Nginx proxies.
const {ws: WebSocket} = require(process.env.PLAYWRIGHT_CORE + '/lib/utilsBundle');
const assert = require('node:assert/strict');
const {execFileSync} = require('node:child_process');
const [dir] = process.argv.slice(2);
const fs = require('node:fs');
const db = sql => execFileSync('psql',['-XqAt','-h',dir,'-d','hostenv_provider','-v','ON_ERROR_STOP=1','-c',sql],{encoding:'utf-8'}).trim();
const {createHash,randomBytes} = require('node:crypto');
const {repository} = JSON.parse(fs.readFileSync(dir+'/config.json','utf8'));
const curl = (...args) => execFileSync('curl',['-sS','--unix-socket',dir+'/service.sock','-o','/dev/null','-w','%{http_code}',...args],{encoding:'utf8'});
const deadline = setTimeout(() => { console.error("Timed out waiting for the provider protocol"); process.exit(1); }, 420000);
function connect(session='admin',origin='https://hosting.test',secret='csrf',hello) {
  return new Promise((resolve,reject)=>{
    const options = hello ? {} : {origin,headers:{Cookie:'hostenv_session='+session}};
    const ws = process.env.PROXIES
      ? new WebSocket('wss://hosting.test/api/v1',{...options,createConnection:()=>require('node:tls').connect({
          path:dir+'/public.sock',servername:'hosting.test',ca:fs.readFileSync(dir+'/server.crt')})})
      : new WebSocket('ws+unix:'+dir+'/service.sock:/api/v1',options);
    const replies=[], pending=[];
    ws.on('error',reject);
    ws.on('message',raw=>{
      const data=JSON.parse(raw);
      if (pending.length) pending.shift()(data);
      else replies.push(data);
    });
    ws.on('open',()=>{
      ws.send(JSON.stringify(hello ?? {tag:'Browser',contents:secret}));
      resolve({ws,next:()=>replies.length?Promise.resolve(replies.shift()):new Promise(done=>pending.push(done)),
        send:(identifier,command)=>ws.send(JSON.stringify({identifier,command}))});
    });
  });
}
async function workstation() {
  const {url,branch} = repository;
  const secret = randomBytes(32).toString('hex');
  const device = createHash('sha256').update(secret).digest('hex');
  const admin = async (tag,user='admin',csrf='csrf') => {
    const client = await connect(user,'https://hosting.test',csrf);
    try {
      const [,session] = await client.next();
      if (session.tag === 'Refused') return session;
      client.send('workstation',{tag:'Admin',contents:{tag,contents:device}});
      const [,reply] = await client.next();
      assert.equal(reply.tag,'Report');
      return reply.contents[1];
    } finally { client.ws.close(); }
  };
  const open = (tag,contents) => connect(null,null,null,{tag,contents});
  for (const [repo,ref,expected] of [[url,branch,'Finished'],[url,'other','Refused'],[url+'-other',branch,'Refused']]) {
    const probe = await open('Probe',[repo,ref]);
    assert.equal((await probe.next())[1].tag,expected);
    probe.ws.close();
  }
  const login = () => open('Workstation',[url,branch,secret]);
  assert.equal((await admin('GrantWorkstation','admin','wrong')).tag,'Refused');
  const denied = await login();
  assert.equal((await denied.next())[1].tag,'Refused');
  denied.ws.close();
  assert.equal((await admin('GrantWorkstation')).tag,'WorkstationGranted');
  db("UPDATE provider_workstation SET expires_at=now()+interval '1 minute'");
  const station = await login();
  station.send('status',{tag:'Status'});
  assert.equal((await station.next())[1].tag,'View');
  assert.equal(db("SELECT expires_at>now()+interval '29 days' FROM provider_workstation"),'t');
  const listed = async () => (await admin('ListWorkstations')).contents.some(([key])=>key===device);
  assert(await listed());
  assert.equal((await admin('ListWorkstations','user')).tag,'Refused');
  assert.equal((await admin('RevokeWorkstation')).tag,'WorkstationRevoked');
  assert(!await listed());
  station.send('check',{tag:'Status'});
  assert.equal((await station.next())[1].tag,'Refused');
  station.ws.close();
  assert.equal((await admin('GrantWorkstation')).tag,'WorkstationGranted');
  db("UPDATE provider_workstation SET expires_at=now()-interval '1 minute'");
  const expired = await login();
  assert.equal((await expired.next())[1].tag,'Refused');
  expired.ws.close();
  assert.equal((await admin('GrantWorkstation')).tag,'WorkstationGranted');
  return {login,admin};
}
async function test() {
  assert.equal(curl('http://localhost/api/v2'),'400');
  const {login,admin}=await workstation();
  await assert.rejects(connect('admin','https://unrelated.test'),/403/);
  for(const client of [await connect('user'),await connect('admin','https://hosting.test','wrong')]){
    assert.equal((await client.next())[1].tag,'Refused');
    client.ws.close();
  }
  // The fixture deliberately gives both accounts the same CSRF value.
  // A new browser connection must match the account that supplied its view.
  const session = JSON.parse(execFileSync('curl',['-fsS','--unix-socket',dir+'/service.sock',
    '--cookie','hostenv_session=admin','http://localhost/ui/session'],{encoding:'utf8'}));
  assert(session.socketToken && session.socketToken !== session.csrf);
  db("UPDATE users SET role='admin' WHERE username='user'");
  const changed = await connect('user','https://hosting.test',session.socketToken);
  assert.equal((await changed.next())[1].tag,'Refused');
  changed.ws.close();
  db("UPDATE users SET role='user' WHERE username='user'");
  const client=await connect('admin','https://hosting.test',session.socketToken);
  assert.equal((await client.next())[1].tag,'Accepted');
  client.send('bad',{tag:'Submit',contents:['',{tag:'Deploy',contents:[null,{tag:'Server',contents:''}]}]});
  assert.equal((await client.next())[1].tag,'Refused');
  client.send('read',{tag:'Status'});
  const [id,reply]=await client.next();
  assert.equal(id,'read');
  assert.equal(reply.tag,'View',JSON.stringify(reply));
  const [cursor,view]=reply.contents;
  assert.equal(view.revision.length,40);
  client.send('branch',{tag:'CheckBranch'});
  assert.deepEqual((await client.next())[1],{tag:'Revision',contents:view.revision});
  const command={tag:'Submit',contents:[view.revision,{tag:'Prepare'}]};
  fs.writeFileSync(dir+'/publisher-local','');
  client.send('fixture-review',command);
  // Drop the reply and find the committed request through the workstation.
  while(!db("SELECT operation_id FROM provider_request WHERE id='fixture-review'")){
    await new Promise(resolve=>setTimeout(resolve,100));
  }
  client.ws.terminate();
  const station=await login();
  station.send('fixture-review',command);
  assert.equal((await station.next())[1].tag,'Accepted');
  station.ws.terminate();
  db("UPDATE users SET role='admin' WHERE username='user'");
  const colleague=await connect('user');
  assert.equal((await colleague.next())[1].tag,'Accepted');
  colleague.send('fixture-review',command);
  assert.equal((await colleague.next())[1].tag,'Refused');
  colleague.ws.close();
  db("UPDATE users SET role='user' WHERE username='user'");
  while(!db("SELECT status FROM provider_worker WHERE status LIKE '%local deployment%'")){
    await new Promise(resolve=>setTimeout(resolve,100));
  }
  assert.equal(db('SELECT count(*) FROM provider_request WHERE started IS NOT NULL'),'0');
  const observer = await connect();
  await observer.next();
  for (let i=0; i<12; i++) {
    const stream = 'stream-'+i;
    observer.send(stream,{tag:'Follow',contents:['fixture-review',0]});
    assert.deepEqual(await observer.next(),[stream,{tag:'Accepted'}]);
    observer.send(stream,{tag:'StopFollowing',contents:stream});
  }
  observer.ws.close();
  assert.equal(db("SELECT count(*) FROM provider_request WHERE id='fixture-review' AND started IS NULL"),'1');
  fs.unlinkSync(dir+'/publisher-local');
  let retry=await connect();
  await retry.next();
  retry.send('fixture-review',command);
  assert.equal((await retry.next())[1].tag,'Accepted');
  retry.send('other',{tag:'Status'});
  let done=false,status=false,last=0;
  while (!done || !status) {
    const [key,message]=await retry.next();
    if (key==='other') {assert.equal(message.tag,'View');status=true;continue;}
    if(message.tag==='Progress'){
      assert(message.contents[0]>last);
      last=message.contents[0];
    } else {
      assert.equal(message.tag,'Finished',JSON.stringify(message));
      assert.equal(message.contents[0],true,message.contents[1]);
      done=true;
    }
  }
  assert.equal(db("SELECT count(*) FROM provider_request WHERE id='fixture-review'"),'1');
  retry.send('fixture-review',{tag:'Submit',contents:[view.revision,{tag:'Preview',contents:{tag:'Fleet'}}]});
  assert.equal((await retry.next())[1].tag,'Refused');
  retry.send('resume',{tag:'Follow',contents:['fixture-review',last]});
  assert.equal((await retry.next())[1].tag,'Finished');
  const reconnect=await login();
  reconnect.send('resume',{tag:'Follow',contents:['fixture-review',last]});
  assert.equal((await reconnect.next())[1].tag,'Finished');
  assert.equal((await admin('RevokeWorkstation')).tag,'WorkstationRevoked');
  reconnect.send('history',{tag:'Follow',contents:['fixture-review',0]});
  assert.equal((await reconnect.next())[1].tag,'Refused');
  reconnect.ws.close();
  retry.send('status',{tag:'Status'});
  const saved=(await retry.next())[1].contents[1].prepared;
  assert.equal(saved.length,1);
  const deploy={tag:'Submit',contents:[view.revision,{tag:'Deploy',contents:[saved[0],{tag:'Server',contents:'node1'}]}]};
  for(let i=0; i<2; i++){
    retry.send('deployment',deploy);
    const ack=(await retry.next())[1];
    assert.equal(ack.tag,'Accepted',JSON.stringify(ack));
    if (i===0) {
      retry.ws.close();
      retry=await connect();
      assert.equal((await retry.next())[1].tag,'Accepted');
      continue;
    }
    let event;
    do {
      event=(await retry.next())[1];
    } while(event.tag==='Progress');
    assert.equal(event.tag,'Finished',JSON.stringify(event));
    assert.equal(event.contents[0],true,event.contents[1]);
  }
  assert.equal(db("SELECT count(*) FROM provider_attempt JOIN deployment.deployments USING (operation_id)"),'1');
  const activations=fs.readFileSync(dir+'/activated','utf8').trim().split('\n');
  assert.deepEqual(activations.filter(s=>s==='"node1"."system"'),['"node1"."system"']);
  assert(!activations.some(target=>target.includes('node2')));
  const second={tag:'Submit',contents:[view.revision,{tag:'Deploy',contents:[saved[0],{tag:'Server',contents:'node2'}]}]};
  retry.send('deployment',second);
  assert.equal((await retry.next())[1].tag,'Refused');
  fs.writeFileSync(dir+'/node2-failure','');
  for(const key of ['failed','failed','retry']){
    retry.send(key,second);
    assert.equal((await retry.next())[1].tag,'Accepted');
    let event;
    do { event=(await retry.next())[1]; } while(event.tag==='Progress');
    assert.equal(event.tag,'Finished',JSON.stringify(event));
    assert.equal(event.contents[0],key==='retry',event.contents[1]);
    if(fs.existsSync(dir+'/node2-failure')) fs.unlinkSync(dir+'/node2-failure');
    retry.send('snapshot',{tag:'Status'});
    const updated=(await retry.next())[1].contents[1];
    assert.equal(updated.selected,saved[0]);
    assert(updated.deployments.some(row=>row.includes('failed') && row.includes(saved[0])));
  }
  const targets=fs.readFileSync(dir+'/activated','utf8').trim().split('\n');
  assert.equal(targets.filter(s=>s==='"node1"."system"').length,1);
  assert.equal(targets.filter(s=>s==='"node2"."system"').length,2);
  assert.equal(db("SELECT count(*) FROM provider_attempt JOIN deployment.deployments USING (operation_id)"),'3');
  // The matching automatic delivery can reuse this confirmation. A new
  // explicit submission or a different revision still needs its own check.
  const revision = ref => execFileSync('git',['-C',dir+'/repository','rev-parse',ref],{encoding:'utf8'}).trim();
  const base=revision('HEAD^');
  db("INSERT INTO provider_branch_deployment (singleton,provider_url,provider_branch,seen_commit,retry_at) "+
    "SELECT TRUE,provider_url,provider_branch,'"+base+"',now() FROM provider_request WHERE id='deployment'");
  for(let i=0;i<100;i++){
    if(db('SELECT deployed_commit FROM provider_branch_deployment')===view.revision) break;
    await new Promise(resolve=>setTimeout(resolve,150));
  }
  assert.equal(db('SELECT deployed_commit FROM provider_branch_deployment'),view.revision,
    db('SELECT status,details FROM provider_branch_deployment'));
  assert.equal(db('SELECT count(*) FROM provider_attempt JOIN deployment.deployments USING (operation_id)'),'3');
  for(const preview of [true,false]) {
    retry.send('update-'+preview,{tag:'Submit',contents:[view.revision,{tag:'Update',contents:[preview,['acme__site']]}]});
    assert.equal((await retry.next())[1].tag,'Accepted');
    let event;
    do { event=(await retry.next())[1]; } while(event.tag==='Progress');
    assert.equal(event.tag,'Finished',JSON.stringify(event));
    assert.equal(event.contents[0],true,event.contents[1]);
    assert.equal(revision('HEAD')===view.revision,preview);
  }
  retry.send('stale',{tag:'Submit',contents:[view.revision,{tag:'Prepare'}]});
  assert.equal((await retry.next())[1].tag,'Accepted');
  const stale=(await retry.next())[1];
  assert.equal(stale.tag,'Finished');
  assert.equal(stale.contents[0],false);
  assert(stale.contents[1].includes(view.revision) && stale.contents[1].includes(revision('HEAD')));
  assert.equal(db("SELECT count(*) FROM provider_attempt JOIN deployment.deployments USING (operation_id)"),'3');
  retry.send('projects',{tag:'Subscribe',contents:cursor});
  assert(['View','Current'].includes((await retry.next())[1].tag));
  db("UPDATE users SET role='user' WHERE username='admin'");
  let access;
  do { access=await retry.next(); } while (access[0] !== 'access');
  assert.equal(access[1].tag,'Refused');
  retry.ws.close();
  console.log('WebSocket checks passed');
}
const run = process.argv[3] === '--pwa-only'
  ? () => require('./test-provider-ui.cjs')({dir,db,connect,repository,curl})
  : process.argv[3] === '--requests-only'
  ? () => require('./test-provider-requests.cjs')({dir,db,connect,repository,curl})
  : test;
run().then(()=>clearTimeout(deadline)).catch(e=>{console.error(e);process.exit(1)});
