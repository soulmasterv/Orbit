package space.labbing.jarvisalerts;

import android.content.Context;
import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyProperties;
import android.util.Base64;
import java.nio.charset.StandardCharsets;
import java.security.KeyStore;
import java.util.Arrays;
import javax.crypto.Cipher;
import javax.crypto.KeyGenerator;
import javax.crypto.SecretKey;
import javax.crypto.spec.GCMParameterSpec;
import org.json.*;

/** Bounded encrypted WhatsApp handoff. SMS contents never enter history or settings exports. */
final class ForwardOutbox {
    private static final String ALIAS="OrbitSmsForwardQueue";
    private static JSONArray rows(Context c){try{return new JSONArray(AlertService.prefs(c).getString("whatsappForwardQueue","[]"));}catch(Exception e){return new JSONArray();}}
    private static SecretKey key() throws Exception {
        KeyStore store=KeyStore.getInstance("AndroidKeyStore");store.load(null);
        if(!store.containsAlias(ALIAS)) {
            KeyGenerator generator=KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES,"AndroidKeyStore");
            generator.init(new KeyGenParameterSpec.Builder(ALIAS,KeyProperties.PURPOSE_ENCRYPT|KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).build());generator.generateKey();
        }
        return (SecretKey)store.getKey(ALIAS,null);
    }
    private static String encrypt(String text) throws Exception {
        Cipher cipher=Cipher.getInstance("AES/GCM/NoPadding");cipher.init(Cipher.ENCRYPT_MODE,key());
        byte[] encrypted=cipher.doFinal(text.getBytes(StandardCharsets.UTF_8)),iv=cipher.getIV(),all=new byte[iv.length+encrypted.length];
        System.arraycopy(iv,0,all,0,iv.length);System.arraycopy(encrypted,0,all,iv.length,encrypted.length);
        return Base64.encodeToString(all,Base64.NO_WRAP);
    }
    private static JSONObject decrypt(String text) throws Exception {
        byte[] all=Base64.decode(text,Base64.NO_WRAP);if(all.length<28)throw new Exception();
        Cipher cipher=Cipher.getInstance("AES/GCM/NoPadding");cipher.init(Cipher.DECRYPT_MODE,key(),new GCMParameterSpec(128,Arrays.copyOfRange(all,0,12)));
        return new JSONObject(new String(cipher.doFinal(Arrays.copyOfRange(all,12,all.length)),StandardCharsets.UTF_8));
    }
    static void enqueue(Context c,String localId,String sender,String body) {
        synchronized(AlertService.LOCK) {
            try {
                JSONArray queue=rows(c);
                if(queue.length()>=8||body.getBytes(StandardCharsets.UTF_8).length>6000)throw new Exception();
                String safe=sender.replaceAll("[\\p{Cntrl}]","");if(safe.length()>80)safe=safe.substring(0,80);
                long now=System.currentTimeMillis();
                queue.put(new JSONObject().put("id",localId.substring(6)).put("at",now)
                    .put("encrypted",encrypt(new JSONObject().put("sender",safe).put("body",body).toString())));
                if(!AlertService.prefs(c).edit().putString("whatsappForwardQueue",queue.toString())
                    .putString("lastForwardId",localId).putString("lastForwardTransport","whatsapp").putLong("lastForwardAt",now)
                    .putInt("lastForwardParts",0).putString("lastForwardResult","whatsapp_queued")
                    .putString("forwardStatus","WhatsApp queued; monitoring and internet are required.").commit())throw new Exception();
                ForwardHistory.record(c,localId,"whatsapp_queued",0,0,"whatsapp");
            } catch(Exception e) {
                ForwardHistory.record(c,localId,"whatsapp_failed",0,0,"whatsapp");
                AlertService.prefs(c).edit().putString("lastForwardId",localId).putLong("lastForwardAt",System.currentTimeMillis()).putString("lastForwardTransport","whatsapp").putString("lastForwardResult","whatsapp_failed").putString("forwardStatus","WhatsApp queue unavailable, full, or message too large. Original SMS remains on Samsung; no SMS fallback.").apply();
            }
        }
    }
    static JSONArray next(Context c) {
        synchronized(AlertService.LOCK) {
            if(!"whatsapp".equals(AlertService.prefs(c).getString("forwardDelivery","sms"))||ForwardControls.whatsappReason(c)!=null)return new JSONArray();
            JSONArray queue=rows(c),keep=new JSONArray(),upload=new JSONArray();long now=System.currentTimeMillis();
            for(int i=0;i<queue.length();i++) {
                JSONObject row=queue.optJSONObject(i);if(row==null)continue;
                if(now-row.optLong("at")>600000) {
                    String local="local-"+row.optString("id");ForwardHistory.record(c,local,"whatsapp_expired",0,0,"whatsapp");
                    if(local.equals(AlertService.prefs(c).getString("lastForwardId","")))AlertService.prefs(c).edit().putString("lastForwardResult","whatsapp_expired").apply();continue;
                }
                try {
                    if(upload.length()==0)upload.put(decrypt(row.getString("encrypted")).put("id",row.getString("id")).put("at",row.getLong("at")/1000.0));
                    keep.put(row);
                } catch(Exception e){ForwardHistory.record(c,"local-"+row.optString("id"),"whatsapp_failed",0,0,"whatsapp");}
            }
            AlertService.prefs(c).edit().putString("whatsappForwardQueue",keep.toString()).commit();return upload;
        }
    }
    static void accept(Context c,JSONArray results) {
        if(results==null)return;
        synchronized(AlertService.LOCK) {
            JSONArray queue=rows(c),keep=new JSONArray(),history;
            try{history=new JSONArray(AlertService.prefs(c).getString("forwardHistory","[]"));}catch(Exception e){history=new JSONArray();}
            java.util.Set<String> acknowledged=new java.util.HashSet<>();
            for(int i=0;i<results.length();i++) {
                JSONObject result=results.optJSONObject(i);if(result==null)continue;
                String id=result.optString("id"),status=result.optString("status"),local="local-"+id,previous=null;
                for(int j=0;j<history.length();j++){JSONObject h=history.optJSONObject(j);if(h!=null&&local.equals(h.optString("id")))previous=h.optString("status");}
                if(previous==null||status.equals("busy"))continue;
                acknowledged.add(id);
                String state=status.equals("accepted")?"whatsapp_accepted":status.equals("unknown")?"whatsapp_unknown":status.equals("expired")?"whatsapp_expired":status.equals("cancelled")?"cancelled":status.equals("queued")||status.equals("sending")?"whatsapp_queued":"whatsapp_failed";
                if(!state.equals(previous))ForwardHistory.record(c,local,state,0,0,"whatsapp");
                if(local.equals(AlertService.prefs(c).getString("lastForwardId","")))AlertService.prefs(c).edit().putString("lastForwardResult",state).putString("forwardStatus",ForwardHistory.label(state)).apply();
            }
            for(int i=0;i<queue.length();i++){JSONObject row=queue.optJSONObject(i);if(row!=null&&!acknowledged.contains(row.optString("id")))keep.put(row);}
            AlertService.prefs(c).edit().putString("whatsappForwardQueue",keep.toString()).commit();
        }
    }
}
