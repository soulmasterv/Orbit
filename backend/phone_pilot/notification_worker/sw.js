'use strict';
const CACHE='school-alerts-shell-v8-orbit-receipts';
const SHELL=['/notify/', '/notify/app.css', '/notify/app.js', '/notify/icon.jpg'];
self.addEventListener('install',event=>event.waitUntil(caches.open(CACHE).then(cache=>cache.addAll(SHELL)).then(()=>self.skipWaiting())));
self.addEventListener('activate',event=>event.waitUntil(caches.keys().then(keys=>Promise.all(keys.filter(k=>k.startsWith('school-alerts-shell-')&&k!==CACHE).map(k=>caches.delete(k)))).then(()=>self.clients.claim())));
self.addEventListener('fetch',event=>{const url=new URL(event.request.url);if(event.request.method==='GET'&&url.origin===self.location.origin&&SHELL.includes(url.pathname)){event.respondWith(fetch(event.request).then(response=>{if(response.ok){const cloned=response.clone();caches.open(CACHE).then(cache=>cache.put(url.pathname,cloned));}return response;}).catch(()=>caches.match(event.request)));}});

function receiptDatabase(){return new Promise((resolve,reject)=>{
  const request=indexedDB.open('orbit-notification-receipts',1);
  request.onupgradeneeded=()=>request.result.createObjectStore('shown',{keyPath:'id'});
  request.onsuccess=()=>resolve(request.result);request.onerror=()=>reject(request.error);
});}
async function claimNotification(id){
  const db=await receiptDatabase();
  try{return await new Promise((resolve,reject)=>{
    const transaction=db.transaction('shown','readwrite'),store=transaction.objectStore('shown');let claimed=false;
    transaction.oncomplete=()=>resolve(claimed);transaction.onerror=()=>reject(transaction.error);transaction.onabort=()=>reject(transaction.error);
    const request=store.getAll();request.onsuccess=()=>{
      const now=Date.now(),rows=request.result;
      if(rows.some(row=>row.id===id&&row.at>now-7*86400000))return;
      const keep=rows.filter(row=>row.at>now-7*86400000).sort((a,b)=>b.at-a.at).slice(0,511);
      const ids=new Set(keep.map(row=>row.id));for(const row of rows)if(!ids.has(row.id))store.delete(row.id);
      store.put({id,at:now});claimed=true;
    };
  });}finally{db.close();}
}
async function releaseNotification(id){
  const db=await receiptDatabase();try{await new Promise((resolve,reject)=>{
    const transaction=db.transaction('shown','readwrite');transaction.objectStore('shown').delete(id);
    transaction.oncomplete=resolve;transaction.onerror=()=>reject(transaction.error);
  });}finally{db.close();}
}
function notificationKey(data){
  const uuid=value=>typeof value==='string'&&/^[a-f0-9-]{36}$/i.test(value);
  if(data.kind==='jarvis_phone_alert'&&uuid(data.incident)&&['error','recovery','notice'].includes(data.phase))return data.incident+':'+data.phase;
  return uuid(data.event_id)?data.event_id:null;
}
self.addEventListener('push',event=>event.waitUntil((async()=>{
  let data={};try{data=event.data.json();}catch{}
  if(Number.isFinite(data.expires_at)&&data.expires_at<Date.now()/1000)return;
  const id=notificationKey(data),tag=id?'orbit:'+id:'school-alert';
  let claimed=false;
  if(id){
    try{if(!await claimNotification(id))return;claimed=true;}
    catch{if((await self.registration.getNotifications({tag})).length)return;}
  }
  const kinds={classera_onboarding_completed:['Classera student onboarded','A student completed Classera onboarding.'],onboarding_completed:['Student onboarded','A student completed onboarding.'],answer_flagged:['Answer flagged','New feedback is ready to review.'],web_push_test:['Orbit','Your test notification has arrived.']};
  const [title,body]=data.kind==='jarvis_phone_alert'?[typeof data.title==='string'&&data.title.startsWith('Orbit')?data.title.slice(0,80):'Orbit',typeof data.body==='string'?data.body.slice(0,300):'Phone service needs attention.']:kinds[data.kind]||['Orbit','New activity is ready to review.'];
  try{await self.registration.showNotification(title,{body,icon:'/notify/icon.jpg',badge:'/notify/icon.jpg',tag,renotify:false,data:{path:'/notify/',event_id:data.event_id}});}
  catch(error){if(claimed)await releaseNotification(id);throw error;}
})()));
self.addEventListener('notificationclick',event=>{event.notification.close();event.waitUntil((async()=>{const windows=await self.clients.matchAll({type:'window',includeUncontrolled:true});for(const client of windows){if(new URL(client.url).origin===self.location.origin&&new URL(client.url).pathname.startsWith('/notify/')){await client.focus();client.postMessage({type:'refresh'});return;}}await self.clients.openWindow('/notify/');})());});
