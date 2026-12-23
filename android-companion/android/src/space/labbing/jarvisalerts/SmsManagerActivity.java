package space.labbing.jarvisalerts;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.ContentValues;
import android.content.Intent;
import android.database.Cursor;
import android.net.Uri;
import android.os.Bundle;
import android.provider.Telephony;
import android.view.View;
import android.widget.*;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;
import org.json.JSONArray;
import org.json.JSONObject;

public final class SmsManagerActivity extends Activity {
    private static final int EXPORT_JSON = 940, EXPORT_CSV = 941;
    private LinearLayout list;
    private TextView summary;
    private String exportFormat = "json";

    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setPadding(20,20,20,16);
        TextView heading = new TextView(this);
        heading.setText("SMS inbox & export");
        heading.setTextSize(24);
        heading.setTypeface(null, android.graphics.Typeface.BOLD);
        root.addView(heading);
        summary = new TextView(this);
        summary.setPadding(0,10,0,12);
        root.addView(summary);
        Button refresh = new Button(this);
        refresh.setText("Refresh messages");
        root.addView(refresh);
        Button json = new Button(this);
        json.setText("Export all SMS · JSON");
        root.addView(json);
        Button csv = new Button(this);
        csv.setText("Export all SMS · CSV");
        root.addView(csv);
        ScrollView scroll = new ScrollView(this);
        list = new LinearLayout(this);
        list.setOrientation(LinearLayout.VERTICAL);
        scroll.addView(list);
        root.addView(scroll, new LinearLayout.LayoutParams(-1,0,1));
        setContentView(root);
        refresh.setOnClickListener(v -> loadMessages());
        json.setOnClickListener(v -> chooseExport("json"));
        csv.setOnClickListener(v -> chooseExport("csv"));
        loadMessages();
    }

    private boolean isDefaultSms() {
        return android.os.Build.VERSION.SDK_INT < 19 || getPackageName().equals(Telephony.Sms.getDefaultSmsPackage(this));
    }

    private void loadMessages() {
        list.removeAllViews();
        if (!isDefaultSms()) {
            summary.setText("Orbit is not the default SMS app. Choose “Make Orbit the default SMS app” in Forwarding first. Android restricts full SMS access for companion apps.");
            return;
        }
        int count = 0;
        Cursor c = null;
        try {
            c = getContentResolver().query(Telephony.Sms.CONTENT_URI,
                new String[]{Telephony.Sms.ADDRESS,Telephony.Sms.BODY,Telephony.Sms.DATE,Telephony.Sms.TYPE,Telephony.Sms.STATUS},
                null,null,Telephony.Sms.DATE + " DESC");
            if (c != null) while (c.moveToNext()) {
                String address = c.getString(0);
                String body = c.getString(1);
                long date = c.getLong(2);
                int type = c.getInt(3);
                String direction = type == Telephony.Sms.MESSAGE_TYPE_INBOX ? "INCOMING" :
                    type == Telephony.Sms.MESSAGE_TYPE_SENT ? "OUTGOING" :
                    type == Telephony.Sms.MESSAGE_TYPE_DRAFT ? "DRAFT" : "OTHER";
                TextView item = new TextView(this);
                item.setText(direction + " · " + (address == null ? "Unknown" : address) + "\n" +
                    android.text.format.DateFormat.format("yyyy-MM-dd HH:mm:ss",date) + "\n" + (body == null ? "" : body));
                item.setTextSize(14);
                item.setPadding(0,12,0,12);
                list.addView(item);
                View divider = new View(this);
                divider.setBackgroundColor(0xffcccccc);
                list.addView(divider,new LinearLayout.LayoutParams(-1,1));
                count++;
                if (count >= 300) break;
            }
            summary.setText("Showing latest " + count + " messages. Export includes the complete SMS provider history.");
        } catch (SecurityException e) {
            summary.setText("SMS access denied. Set Orbit as the default SMS app, then reopen this screen.");
        } catch (Exception e) {
            summary.setText("Could not read SMS database: " + e.getClass().getSimpleName());
        } finally { if (c != null) c.close(); }
    }

    private void chooseExport(String format) {
        if (!isDefaultSms()) {
            new AlertDialog.Builder(this).setMessage("Orbit must be the default SMS app before Android permits full SMS export.")
                .setPositiveButton("OK",null).show();
            return;
        }
        exportFormat = format;
        Intent intent = new Intent(Intent.ACTION_CREATE_DOCUMENT);
        intent.addCategory(Intent.CATEGORY_OPENABLE);
        intent.setType(format.equals("json") ? "application/json" : "text/csv");
        intent.putExtra(Intent.EXTRA_TITLE,"orbit-sms-export." + format);
        startActivityForResult(intent, format.equals("json") ? EXPORT_JSON : EXPORT_CSV);
    }

    @Override protected void onActivityResult(int request, int result, Intent data) {
        super.onActivityResult(request,result,data);
        if (result != RESULT_OK || data == null || data.getData() == null) return;
        try {
            JSONArray rows = new JSONArray();
            Cursor c = getContentResolver().query(Telephony.Sms.CONTENT_URI,
                new String[]{"_id","thread_id","address","body","date","date_sent","type","status","read","seen"},
                null,null,Telephony.Sms.DATE + " ASC");
            if (c != null) {
                while(c.moveToNext()) {
                    JSONObject row = new JSONObject();
                    for(int i=0;i<c.getColumnCount();i++) {
                        String name=c.getColumnName(i);
                        if(c.isNull(i)) row.put(name,JSONObject.NULL);
                        else if(name.equals("body") || name.equals("address")) row.put(name,c.getString(i));
                        else row.put(name,c.getLong(i));
                    }
                    rows.put(row);
                }
                c.close();
            }
            String output;
            if(request == EXPORT_JSON) output=rows.toString(2);
            else {
                StringBuilder csv=new StringBuilder("id,thread_id,address,body,date,date_sent,type,status,read,seen\r\n");
                for(int i=0;i<rows.length();i++) {
                    JSONObject row=rows.getJSONObject(i);
                    String[] keys={"_id","thread_id","address","body","date","date_sent","type","status","read","seen"};
                    for(int k=0;k<keys.length;k++) {
                        if(k>0) csv.append(',');
                        String value=row.optString(keys[k],"");
                        csv.append('"').append(value.replace("\"","\"\"")).append('"');
                    }
                    csv.append("\r\n");
                }
                output=csv.toString();
            }
            OutputStream stream=getContentResolver().openOutputStream(data.getData());
            if(stream==null) throw new IllegalStateException("Cannot open export destination");
            stream.write(output.getBytes(StandardCharsets.UTF_8));
            stream.close();
            Toast.makeText(this,"Export complete · "+rows.length()+" SMS records",Toast.LENGTH_LONG).show();
        } catch(Exception e) {
            Toast.makeText(this,"Export failed: "+e.getClass().getSimpleName(),Toast.LENGTH_LONG).show();
        }
    }
}
