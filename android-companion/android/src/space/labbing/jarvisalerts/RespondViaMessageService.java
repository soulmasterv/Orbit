package space.labbing.jarvisalerts;

import android.app.Service;
import android.content.Intent;
import android.content.ContentValues;
import android.os.IBinder;
import android.provider.Telephony;
import android.telephony.SmsManager;
import android.net.Uri;
import android.widget.Toast;
import java.util.ArrayList;

public final class RespondViaMessageService extends Service {
    @Override public int onStartCommand(Intent intent,int flags,int startId) {
        try {
            Uri data=intent==null?null:intent.getData();
            String to=data==null?"":data.getSchemeSpecificPart();
            String body=intent==null?"":intent.getStringExtra(Intent.EXTRA_TEXT);
            if(to!=null&&!to.trim().isEmpty()&&body!=null&&!body.trim().isEmpty()
                &&getPackageName().equals(Telephony.Sms.getDefaultSmsPackage(this))) {
                SmsManager manager=SmsManager.getDefault();
                ArrayList<String> parts=manager.divideMessage(body);
                if(parts.size()==1) manager.sendTextMessage(to,null,body,null,null);
                else manager.sendMultipartTextMessage(to,null,parts,null,null);
                ContentValues row=new ContentValues();
                row.put(Telephony.Sms.ADDRESS,to);
                row.put(Telephony.Sms.BODY,body);
                row.put(Telephony.Sms.DATE,System.currentTimeMillis());
                row.put(Telephony.Sms.TYPE,Telephony.Sms.MESSAGE_TYPE_SENT);
                row.put(Telephony.Sms.READ,1);
                getContentResolver().insert(Telephony.Sms.Sent.CONTENT_URI,row);
            }
        } catch(Exception e) {
            android.util.Log.e("OrbitSms","Respond-via-message failed",e);
        } finally { stopSelf(startId); }
        return START_NOT_STICKY;
    }
    @Override public IBinder onBind(Intent intent) { return null; }
}
