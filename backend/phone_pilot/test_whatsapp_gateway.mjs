import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {once} from 'node:events';
import {pathToFileURL} from 'node:url';
const adapter=process.env.ORBIT_WHATSAPP_ADAPTER;

test('private SMS forwarding: authentication, exact owner, original text, limits and no replay',{skip:!adapter},async()=>{
 const {startNotifications}=await import(pathToFileURL(adapter).href);
 const directory=fs.mkdtempSync(path.join(os.tmpdir(),'orbit-wa-forwards-'));
 const recipient='201000000001',key='b'.repeat(64),sent=[];let online=true,fail=false;
 const server=startNotifications({key,recipient,file:path.join(directory,'seen.json'),port:0,getSocket:()=>online?{sendMessage:async(jid,message)=>{assert.equal(jid,recipient+'@s.whatsapp.net');sent.push(message.text);if(fail)throw Error('synthetic unknown');}}:null});
 await once(server,'listening');const url='http://127.0.0.1:'+server.address().port;
 const id=n=>'10000000-0000-4000-8000-'+String(n).padStart(12,'0');
 const send=async(body,token=key)=>{const encoded=JSON.stringify(body).replace(/[^\x00-\x7f]/g,c=>'\\u'+c.charCodeAt(0).toString(16).padStart(4,'0'));const response=await fetch(url+'/forward-sms',{method:'POST',headers:{Authorization:'Bearer '+token},body:encoded});return [response.status,await response.json()];};
 const item=n=>({id:id(n),sender:'Synthetic provider',body:'اختبار '.repeat(80)+'123456',expectedRecipient:recipient});
 try{
   assert.equal((await send(item(1),'wrong'))[0],403);assert.equal(sent.length,0);
   assert.equal((await send({...item(1),expectedRecipient:'201000000002'}))[0],409);assert.equal(sent.length,0);
   const missing=item(1);delete missing.expectedRecipient;assert.equal((await send(missing))[0],409);
   assert.equal((await send(item(1)))[1].status,'accepted');assert.equal(sent[0],'[Forwarded SMS]\nFrom Synthetic provider\n'+item(1).body);
   await send(item(1));assert.equal(sent.length,1);
   assert.equal((await send({...item(2),body:'x'.repeat(6001)}))[0],400);
   assert.equal((await send({...item(2),sender:'bad\nname'}))[0],400);
   fail=true;assert.equal((await send(item(2)))[1].status,'unknown');fail=false;await send(item(2));assert.equal(sent.length,2);
   online=false;assert.equal((await send(item(3)))[1].status,'unavailable');online=true;await send(item(3));assert.equal(sent.length,3);
   const long={...item(4),body:'ع'.repeat(2400)+'123456'};assert.equal((await send(long))[1].status,'accepted');assert.equal(sent[3],'[Forwarded SMS]\nFrom Synthetic provider\n'+long.body);
 }finally{await new Promise(resolve=>server.close(resolve));fs.rmSync(directory,{recursive:true,force:true});}
});
