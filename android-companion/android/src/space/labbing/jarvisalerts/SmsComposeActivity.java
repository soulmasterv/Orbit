package space.labbing.jarvisalerts;

import android.app.Activity;
import android.os.Bundle;
import android.telephony.SmsManager;
import android.net.Uri;
import android.content.ContentValues;
import android.provider.Telephony;
import android.widget.*;
import android.view.View;

public final class SmsComposeActivity extends Activity {
    private EditText recipient, body;
    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        LinearLayout root=new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setPadding(20,20,20,20);
        TextView title=new TextView(this);
        title.setText("New SMS");
        title.setTextSize(24);
        title.setTypeface(null,android.graphics.Typeface.BOLD);
        root.addView(title);
        recipient=new EditText(this);
        recipient.setSingleLine(true);
        recipient.setHint("Phone number");
        Uri data=getIntent()==null?null:getIntent().getData();
        if(data!=null) recipient.setText(data.getSchemeSpecificPart());
        root.addView(recipient);
        body=new EditText(this);
        body.setHint("Message");
        body.setMinLines(4);
        body.setGravity(android.view.Gravity.TOP);
        root.addView(body);
        Button send=new Button(this);
        send.setText("Send SMS");
        root.addView(send);
        setContentView(root);
        send.setOnClickListener(v -> sendMessage());
    }
    private void sendMessage() {
        String to=recipient.getText().toString().trim();
        String text=body.getText().toString();
        if(to.isEmpty()||text.trim().isEmpty()) {
            Toast.makeText(this,"Enter a recipient and message.",Toast.LENGTH_LONG).show();
            return;
        }
        if(!getPackageName().equals(Telephony.Sms.getDefaultSmsPackage(this))) {
            Toast.makeText(this,"Set Orbit as the default SMS app first.",Toast.LENGTH_LONG).show();
            return;
        }
        try {
            SmsManager sms=SmsManager.getDefault();
            java.util.ArrayList<String> parts=sms.divideMessage(text);
            if(parts.size()==1) sms.sendTextMessage(to,null,text,null,null);
            else sms.sendMultipartTextMessage(to,null,parts,null,null);
            ContentValues row=new ContentValues();
            row.put(Telephony.Sms.ADDRESS,to);
            row.put(Telephony.Sms.BODY,text);
            row.put(Telephony.Sms.DATE,System.currentTimeMillis());
            row.put(Telephony.Sms.TYPE,Telephony.Sms.MESSAGE_TYPE_SENT);
            row.put(Telephony.Sms.READ,1);
            try { getContentResolver().insert(Telephony.Sms.Sent.CONTENT_URI,row); } catch(Exception ignored) {}
            Toast.makeText(this,"SMS submitted to Android.",Toast.LENGTH_LONG).show();
            finish();
        } catch(Exception e) {
            Toast.makeText(this,"SMS could not be sent: "+e.getClass().getSimpleName(),Toast.LENGTH_LONG).show();
        }
    }
}
