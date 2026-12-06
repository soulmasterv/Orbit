package space.labbing.jarvisinternet;
import android.app.*;import android.os.*;import android.content.*;import android.database.*;import android.database.sqlite.*;import android.telephony.*;import android.provider.Telephony;import android.widget.*;import java.util.*;import java.util.concurrent.*;import java.net.*;import java.io.*;import java.security.*;import org.json.*;
public class Bridge extends Activity {
 static final String ENDPOINT="http://127.0.0.1:18085/internet-sms/";
 static android.content.SharedPreferences prefs(Context c){return c.getSharedPreferences("internet",0);}
 static void start(Context c){if(!prefs(c).getBoolean("enabled",false))return;Intent i=new Intent(c,Worker.class);try{if(Build.VERSION.SDK_INT>=26)Context.class.getMethod("startForegroundService",Intent.class).invoke(c,i);else c.startService(i);}catch(Exception ignored){}}
 public void onCreate(Bundle b){super.onCreate(b);LinearLayout layout=new LinearLayout(this);layout.setOrientation(1);layout.setPadding(28,40,28,28);TextView text=new TextView(this);text.setText("JARVIS Internet SMS\n\nInternet - setup/settings\nInternet 1 / 2 - check a line\nInternet 1 / 2 add <number>\nInternet delete 1 / 2\nSchedule 1 / 2 - weekly\nSchedule 1 / 2 off - stop\n\nOnly Internet commands and setup replies are processed. SMS replies use SIM credit. USB connection to JARVIS is required.");layout.addView(text);Button on=new Button(this);on.setText("Enable SMS");on.setOnClickListener(v->{prefs(this).edit().putBoolean("enabled",true).apply();start(this);});layout.addView(on);Button off=new Button(this);off.setText("Pause SMS");off.setOnClickListener(v->{prefs(this).edit().putBoolean("enabled",false).apply();stopService(new Intent(this,Worker.class));});layout.addView(off);setContentView(layout);start(this);}
 static String number(String s){if(s==null)return null;s=s.replaceAll("[ ()-]","");if(s.startsWith("+"))s=s.substring(1);else if(s.startsWith("00"))s=s.substring(2);if(s.matches("01[0-9]{9}"))s="20"+s.substring(1);return s.matches("[1-9][0-9]{7,14}")?s:null;}
 static String hash(String s)throws Exception{byte[] a=MessageDigest.getInstance("SHA-256").digest(s.getBytes("UTF-8"));StringBuilder b=new StringBuilder();for(byte x:a)b.append(String.format("%02x",x&255));return b.toString();}
 public static class Setup extends BroadcastReceiver {public void onReceive(Context c,Intent i){String token=i.getStringExtra("token"),device=i.getStringExtra("device");if(token==null||!token.matches("[a-f0-9]{64}")||device==null||!device.matches("[a-f0-9-]{36}"))return;prefs(c).edit().putString("token",token).putString("device",device).putBoolean("enabled",true).commit();start(c);setResultCode(Activity.RESULT_OK);}}
 public static class Boot extends BroadcastReceiver {public void onReceive(Context c,Intent i){if(Intent.ACTION_BOOT_COMPLETED.equals(i.getAction()))start(c);}}
 public static class Incoming extends BroadcastReceiver {public void onReceive(Context c,Intent i){
  if(!Telephony.Sms.Intents.SMS_RECEIVED_ACTION.equals(i.getAction())||!prefs(c).getBoolean("enabled",false))return;
  try{SmsMessage[] messages=Telephony.Sms.Intents.getMessagesFromIntent(i);if(messages==null||messages.length==0)return;String from=number(messages[0].getOriginatingAddress());if(from==null)return;StringBuilder body=new StringBuilder();long at=messages[0].getTimestampMillis();for(SmsMessage m:messages){if(!from.equals(number(m.getOriginatingAddress())))return;body.append(m.getMessageBody());}String text=body.toString().trim();if(text.length()>500)return;
   boolean command=text.matches("(?is)^/?(?:internet(?:\\s.*)?|schedule(?:\\s*[12](?:\\s.*)?)?)$");boolean pending=prefs(c).getLong("pending-"+from,0)>System.currentTimeMillis();if(!command&&!pending)return;
   Db db=new Db(c);ContentValues v=new ContentValues();v.put("id",hash(from+"\n"+at+"\n"+text));v.put("sender",from);v.put("body",text);v.put("at",at);v.put("status","pending");db.getWritableDatabase().insertWithOnConflict("incoming",null,v,SQLiteDatabase.CONFLICT_IGNORE);db.close();start(c);
  }catch(Exception ignored){}
 }}
 static class Db extends SQLiteOpenHelper {Db(Context c){super(c,"internet-sms.db",null,2);}public void onCreate(SQLiteDatabase d){d.execSQL("CREATE TABLE incoming(id TEXT PRIMARY KEY,sender TEXT,body TEXT,at INTEGER,status TEXT)");d.execSQL("CREATE TABLE outgoing(id TEXT PRIMARY KEY,status TEXT,at INTEGER,parts INTEGER,error_code INTEGER,error_phase TEXT,error_part INTEGER,error_detail TEXT)");d.execSQL("CREATE TABLE receipts(id TEXT,phase TEXT,part INTEGER,PRIMARY KEY(id,phase,part))");}public void onUpgrade(SQLiteDatabase d,int a,int b){if(a<2){d.execSQL("ALTER TABLE outgoing ADD COLUMN error_code INTEGER");d.execSQL("ALTER TABLE outgoing ADD COLUMN error_phase TEXT");d.execSQL("ALTER TABLE outgoing ADD COLUMN error_part INTEGER");d.execSQL("ALTER TABLE outgoing ADD COLUMN error_detail TEXT");}}}
 public static class Status extends BroadcastReceiver {public void onReceive(Context c,Intent i){String id=i.getStringExtra("id"),phase=i.getStringExtra("phase");if(id==null||!id.matches("[a-f0-9-]{36}")||!("submitted".equals(phase)||"delivered".equals(phase)))return;Db helper=new Db(c);SQLiteDatabase db=helper.getWritableDatabase();try{
  if(getResultCode()!=Activity.RESULT_OK){db.execSQL("UPDATE outgoing SET status='failed',error_code=?,error_phase=?,error_part=? WHERE id=? AND status!='delivered'",new Object[]{getResultCode(),phase,i.getIntExtra("part",0),id});return;}
  ContentValues v=new ContentValues();v.put("id",id);v.put("phase",phase);v.put("part",i.getIntExtra("part",0));db.insertWithOnConflict("receipts",null,v,SQLiteDatabase.CONFLICT_IGNORE);
  Cursor r=db.rawQuery("SELECT (SELECT count(*) FROM receipts WHERE id=? AND phase=?),parts,status FROM outgoing WHERE id=?",new String[]{id,phase,id});if(r.moveToFirst()&&r.getInt(0)>=r.getInt(1)&&!"delivered".equals(r.getString(2)))db.execSQL("UPDATE outgoing SET status=? WHERE id=?",new Object[]{phase,id});r.close();
 }finally{helper.close();}}}

 // Shell-only entry point; no HTTP endpoint or unprotected exported sender.
 public static class Direct extends BroadcastReceiver {
  public void onReceive(Context c,Intent i){synchronized(Bridge.class){
   String id=i.getStringExtra("id"),mode=i.getStringExtra("mode");
   if(id==null||!id.matches("[a-f0-9-]{36}")){setResultData("invalid_id");return;}
   Db helper=new Db(c);SQLiteDatabase db=helper.getWritableDatabase();
   try{
    Cursor r=db.rawQuery("SELECT status,parts FROM outgoing WHERE id=?",new String[]{id});
    if(r.moveToFirst()){String result=r.getString(0)+":"+r.getInt(1);r.close();setResultData(result);return;}r.close();
    if(!"send".equals(mode)){setResultData("absent");return;}
    String to=number(i.getStringExtra("recipient"));
    // Production approval is enforced by the authenticated Ubuntu SMS service
    // before a job reaches this bridge. Do not hard-code the owner number here:
    // that made every verified Classera subscriber remain in an ambiguous state.
    if(i.getLongExtra("expires",0)<System.currentTimeMillis()){setResultData("expired");return;}
    if(!prefs(c).getBoolean("enabled",false)){setResultData("phone_paused");return;}
    String body=new String(android.util.Base64.decode(i.getStringExtra("body64"),android.util.Base64.NO_WRAP),"UTF-8");
    SmsManager manager=SmsManager.getDefault();ArrayList<String> parts=manager.divideMessage(body);
    if(body.length()==0||parts.isEmpty()||parts.size()>3){setResultData("segment_limit");return;}
    ContentValues v=new ContentValues();v.put("id",id);v.put("status","claimed");v.put("at",System.currentTimeMillis());v.put("parts",parts.size());
    if(db.insertWithOnConflict("outgoing",null,v,SQLiteDatabase.CONFLICT_IGNORE)==-1){setResultData("unknown");return;}
    ArrayList<PendingIntent> sent=new ArrayList<>(),delivered=new ArrayList<>();
    for(int n=0;n<parts.size();n++){sent.add(receipt(c,id,"submitted",n));delivered.add(receipt(c,id,"delivered",n));}
    try{manager.sendMultipartTextMessage("+"+to,null,parts,sent,delivered);setResultData("claimed:"+parts.size());}
    catch(Exception e){db.execSQL("UPDATE outgoing SET status='unknown',error_phase='local',error_detail=? WHERE id=?",new Object[]{e.getClass().getSimpleName(),id});setResultData("unknown");}
   }catch(Exception e){setResultData("unknown");}finally{helper.close();}
  }}
  PendingIntent receipt(Context c,String id,String phase,int part){Intent i=new Intent(c,Status.class);i.setAction(c.getPackageName()+"."+id+"."+phase+"."+part);i.putExtra("id",id);i.putExtra("phase",phase);i.putExtra("part",part);return PendingIntent.getBroadcast(c,(id+phase+part).hashCode(),i,PendingIntent.FLAG_UPDATE_CURRENT|0x04000000);}
 }

 public static class Worker extends Service {
  ScheduledExecutorService executor;Db helper;
  public IBinder onBind(Intent i){return null;}
  public void onCreate(){super.onCreate();helper=new Db(this);Notification.Builder builder=new Notification.Builder(this).setSmallIcon(android.R.drawable.stat_notify_sync_noanim).setContentTitle("JARVIS Internet SMS").setContentText("Internet commands and replies enabled").setOngoing(true);if(Build.VERSION.SDK_INT>=26)try{Class<?> type=Class.forName("android.app.NotificationChannel");Object channel=type.getConstructor(String.class,CharSequence.class,int.class).newInstance("internet-sms","Internet SMS",2);Object manager=getSystemService(NOTIFICATION_SERVICE);manager.getClass().getMethod("createNotificationChannel",type).invoke(manager,channel);builder.getClass().getMethod("setChannelId",String.class).invoke(builder,"internet-sms");}catch(Exception ignored){}startForeground(1948,builder.build());executor=Executors.newSingleThreadScheduledExecutor();executor.scheduleWithFixedDelay(()->{try{cycle();}catch(Exception ignored){}},0,5,TimeUnit.SECONDS);}
  public int onStartCommand(Intent i,int flags,int startId){return START_STICKY;}
  public void onDestroy(){if(executor!=null)executor.shutdownNow();if(helper!=null)helper.close();super.onDestroy();}
  JSONObject post(String route,JSONObject body)throws Exception{String key=prefs(this).getString("token","");body.put("deviceId",prefs(this).getString("device",""));HttpURLConnection h=(HttpURLConnection)new URL(ENDPOINT+route).openConnection();h.setRequestMethod("POST");h.setDoOutput(true);h.setConnectTimeout(5000);h.setReadTimeout(6000);h.setInstanceFollowRedirects(false);h.setRequestProperty("Authorization","Bearer "+key);h.setRequestProperty("Content-Type","application/json");try{OutputStream out=h.getOutputStream();out.write(body.toString().getBytes("UTF-8"));out.close();if(h.getResponseCode()!=200)throw new IOException("Gateway unavailable");ByteArrayOutputStream b=new ByteArrayOutputStream();InputStream in=h.getInputStream();byte[] buf=new byte[2048];int n;while((n=in.read(buf))!=-1){b.write(buf,0,n);if(b.size()>60000)throw new IOException("Response too large");}in.close();return new JSONObject(b.toString("UTF-8"));}finally{h.disconnect();}}
  void cycle()throws Exception{if(!prefs(this).getBoolean("enabled",false)||prefs(this).getString("token","").length()!=64)return;SQLiteDatabase db=helper.getWritableDatabase();long now=System.currentTimeMillis();db.execSQL("UPDATE outgoing SET status='unknown' WHERE status='claimed' AND at<?",new Object[]{now-120000});db.execSQL("DELETE FROM incoming WHERE at<?",new Object[]{now-86400000});db.execSQL("DELETE FROM receipts WHERE id IN (SELECT id FROM outgoing WHERE at<?)",new Object[]{now-7L*86400000});db.execSQL("DELETE FROM outgoing WHERE at<?",new Object[]{now-7L*86400000});
   Cursor r=db.rawQuery("SELECT id,sender,body,at FROM incoming WHERE status='pending' ORDER BY at LIMIT 5",null);
   try{while(r.moveToNext()){String id=r.getString(0);if(now-r.getLong(3)>300000){db.execSQL("UPDATE incoming SET status='expired' WHERE id=?",new Object[]{id});continue;}JSONObject b=new JSONObject();b.put("id",id);b.put("sender",r.getString(1));b.put("body",r.getString(2));b.put("receivedAt",r.getLong(3));JSONObject result=post("incoming",b);prefs(this).edit().putLong("pending-"+r.getString(1),result.optBoolean("awaitingReply")?now+15*60000:0).apply();db.execSQL("UPDATE incoming SET status='done' WHERE id=?",new Object[]{id});}}finally{r.close();}
   JSONArray acks=new JSONArray();r=db.rawQuery("SELECT id,status,error_code,error_phase,error_part,error_detail FROM outgoing WHERE status!='claimed' ORDER BY at DESC LIMIT 30",null);try{while(r.moveToNext()){JSONObject a=new JSONObject();a.put("id",r.getString(0));a.put("status",r.getString(1));if(!r.isNull(2)){a.put("errorCode",r.getInt(2));a.put("errorPhase",r.getString(3));a.put("errorPart",r.getInt(4));a.put("errorDetail",r.getString(5));}acks.put(a);}}finally{r.close();}JSONObject request=new JSONObject();request.put("acks",acks);JSONArray jobs=post("poll",request).optJSONArray("jobs");if(jobs==null)return;
   synchronized(Bridge.class){for(int j=0;j<jobs.length();j++){if(!prefs(this).getBoolean("enabled",false))break;JSONObject job=jobs.getJSONObject(j);String id=job.getString("id"),to=number(job.getString("recipient")),body=job.getString("body");if(!id.matches("[a-f0-9-]{36}")||to==null||job.optLong("expires")<System.currentTimeMillis())continue;
    ContentValues v=new ContentValues();v.put("id",id);v.put("status","claimed");v.put("at",System.currentTimeMillis());v.put("parts",1);if(db.insertWithOnConflict("outgoing",null,v,SQLiteDatabase.CONFLICT_IGNORE)==-1)continue;
    try{SmsManager manager=SmsManager.getDefault();ArrayList<String> parts=manager.divideMessage(body);if(parts.isEmpty()||parts.size()>3)throw new IOException("SMS length limit");db.execSQL("UPDATE outgoing SET parts=? WHERE id=?",new Object[]{parts.size(),id});ArrayList<PendingIntent> sent=new ArrayList<>(),delivered=new ArrayList<>();for(int part=0;part<parts.size();part++){sent.add(receipt(id,"submitted",part));delivered.add(receipt(id,"delivered",part));}manager.sendMultipartTextMessage("+"+to,null,parts,sent,delivered);}catch(Exception error){db.execSQL("UPDATE outgoing SET status='failed',error_code=-1,error_phase='local',error_part=-1,error_detail=? WHERE id=?",new Object[]{error.getClass().getSimpleName(),id});}
   }}
  }
  PendingIntent receipt(String id,String phase,int part){Intent i=new Intent(this,Status.class);i.setAction(getPackageName()+"."+id+"."+phase+"."+part);i.putExtra("id",id);i.putExtra("phase",phase);i.putExtra("part",part);return PendingIntent.getBroadcast(this,(id+phase+part).hashCode(),i,PendingIntent.FLAG_UPDATE_CURRENT|0x04000000);}
 }
}
