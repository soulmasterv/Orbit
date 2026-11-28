const fs=require('node:fs');
const path=require('node:path');
const assert=require('node:assert/strict');
const {chromium}=require(process.env.ORBIT_PLAYWRIGHT||'playwright');
const source=fs.readFileSync(path.join(__dirname,'sw.js'),'utf8');
(async()=>{
  const browser=await chromium.launch({channel:'chrome',headless:true});
  try{
    const page=await browser.newPage();
    await page.route('http://orbit.test/**',route=>route.fulfill({contentType:'text/html',body:'<!doctype html><title>Orbit notification tests</title>'}));
    await page.goto('http://orbit.test/');
    async function worker(){
      await page.evaluate(()=>{
        self.listeners={};self.shown=[];self.failNext=false;
        self.addEventListener=(kind,handler)=>self.listeners[kind]=handler;
        self.registration={showNotification:async(title,options)=>{if(self.failNext){self.failNext=false;throw Error('Synthetic display failure');}self.shown.push({title,...options});},getNotifications:async({tag})=>self.shown.filter(n=>n.tag===tag)};
      });
      await page.addScriptTag({content:source});
    }
    await worker();
    const event=(id,phase='error')=>({kind:'jarvis_phone_alert',event_id:id,incident:'11111111-1111-4111-8111-111111111111',phase,title:'Orbit',body:'Synthetic test'});
    const first=event('22222222-2222-4222-8222-222222222222');
    async function push(data){return page.evaluate(async data=>{let waiting;self.listeners.push({data:{json:()=>data},waitUntil:p=>waiting=p});await waiting;return self.shown.length;},data);}
    assert.equal(await push(first),1);assert.equal(await push(first),1);
    assert.equal(await push(event('33333333-3333-4333-8333-333333333333')),1,'same incident/phase dedup across event IDs');
    assert.equal(await push(event('44444444-4444-4444-8444-444444444444','recovery')),2);
    await page.reload();await worker();assert.equal(await push(first),0,'persistent receipt across worker restart');
    const concurrent={...event('55555555-5555-4555-8555-555555555555'),incident:'66666666-6666-4666-8666-666666666666'};
    await Promise.all([push(concurrent),push(concurrent)]);
    assert.equal(await page.evaluate(()=>self.shown.length),1,'concurrent transaction dedup');
    const expired={...concurrent,incident:'77777777-7777-4777-8777-777777777777',expires_at:1};
    assert.equal(await push(expired),1,'expired push ignored');
    const failed={...concurrent,incident:'88888888-8888-4888-8888-888888888888'};
    await page.evaluate(()=>self.failNext=true);await assert.rejects(()=>push(failed));
    assert.equal(await push(failed),2,'failed display releases claim');
    const keys=await page.evaluate(async()=>{const db=await new Promise((resolve,reject)=>{const r=indexedDB.open('orbit-notification-receipts',1);r.onsuccess=()=>resolve(r.result);r.onerror=reject;});try{return await new Promise(resolve=>{const r=db.transaction('shown').objectStore('shown').getAll();r.onsuccess=()=>resolve(r.result.flatMap(Object.keys));});}finally{db.close();}});
    assert.deepEqual([...new Set(keys)].sort(),['at','id']);
    console.log('8 service-worker checks passed in headless Chrome with real IndexedDB; no live push sent.');
  }finally{await browser.close();}
})().catch(error=>{console.error(error.message);process.exitCode=1;});
