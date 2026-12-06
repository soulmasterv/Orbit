"""Owner-reviewed channel policy. Changes preferences only; never dispatches."""
import json
import time
import uuid
from classera_channels import ChannelProblem,digest


class ChannelPolicy:
    def __init__(self,channels):self.channels=channels

    def migrate(self):
        with self.channels.connect() as c:
            c.executescript('''CREATE TABLE IF NOT EXISTS orbit_channel_policy(
                id INTEGER PRIMARY KEY CHECK(id=1),channel TEXT NOT NULL CHECK(channel IN ('whatsapp','sms')),revision INTEGER NOT NULL);
                INSERT OR IGNORE INTO orbit_channel_policy VALUES(1,'whatsapp',0);
                CREATE TABLE IF NOT EXISTS orbit_channel_bulk(
                id TEXT PRIMARY KEY,channel TEXT NOT NULL,state TEXT NOT NULL,plan TEXT NOT NULL,
                results TEXT NOT NULL,created_at INTEGER NOT NULL);''')

    def settings(self):
        with self.channels.connect(True) as c:
            row=c.execute('SELECT channel,revision FROM orbit_channel_policy WHERE id=1').fetchone()
        return {'version':1,'default_channel':row['channel'],'revision':digest(list(row))}

    def set_default(self,body):
        if set(body)!={'channel','expected_revision'} or body['channel'] not in ('whatsapp','sms'):
            raise ChannelProblem('invalid_request')
        with self.channels.directory.connect() as canonical:
            canonical.execute('BEGIN IMMEDIATE')
            rows=canonical.execute("SELECT phone,class_name FROM subscribers WHERE class_name IN ('12F','12E')").fetchall()
            with self.channels.connect() as c:
                c.execute('BEGIN IMMEDIATE')
                old=c.execute('SELECT channel,revision FROM orbit_channel_policy WHERE id=1').fetchone()
                if digest(list(old))!=body['expected_revision']:raise ChannelProblem('policy_changed',409)
                # Freeze current choices before changing the fallback for FUTURE rows.
                for row in rows:
                    c.execute('INSERT OR IGNORE INTO orbit_report_channels VALUES(?,?,?,?,?)',
                        (row['phone'],row['class_name'],old['channel'],0,int(time.time())))
                c.execute('UPDATE orbit_channel_policy SET channel=?,revision=revision+1 WHERE id=1',(body['channel'],))
        return self.settings()

    def preview(self,body):
        if set(body)!={'request_id','channel'} or body['channel'] not in ('whatsapp','sms'):
            raise ChannelProblem('invalid_request')
        try:
            if str(uuid.UUID(body['request_id']))!=body['request_id']:raise ValueError()
        except (ValueError,TypeError,AttributeError):raise ChannelProblem('invalid_request')
        with self.channels.connect() as c:
            existing=c.execute('SELECT channel FROM orbit_channel_bulk WHERE id=?',(body['request_id'],)).fetchone()
            if existing:
                if existing['channel']!=body['channel']:raise ChannelProblem('request_changed',409)
                return self.operation(body['request_id'])
        directory=self.channels.listing();plan=[];skipped=0;unchanged=0
        if len(directory['students'])>500:raise ChannelProblem('bulk_limit_exceeded',422)
        for identity in directory['students']:
            for sub in identity['subscriptions']:
                if sub['class_name'] not in ('12F','12E'):continue
                needs_review=(body['channel']=='sms' and (not sub['sms']['opted_in'] or not sub['sms']['verified_at']))
                if sub['channels']['selected']==body['channel'] and not needs_review:unchanged+=1;continue
                eligible=(identity['activity_status']=='allowed' and identity.get('signup_session') is None
                          and sub['status'] in ('active','paused'))
                if body['channel']=='sms':
                    eligible=eligible and sub['can_opt_in']
                if not eligible:skipped+=1;continue
                plan.append({'phone':identity['phone'],'name':identity.get('name',''),'body':{
                    'request_id':str(uuid.uuid5(uuid.UUID(body['request_id']),identity['phone']+':'+sub['class_name'])),
                    'class_name':sub['class_name'],'channel':body['channel'],
                    'expected_revision':sub['channels']['revision'],
                    'expected_identity_revision':identity['identity_revision'],'sms_confirmed':body['channel']=='sms'}})
        with self.channels.connect() as c:
            c.execute('INSERT OR IGNORE INTO orbit_channel_bulk VALUES(?,?,?,?,?,?)',
                (body['request_id'],body['channel'],'preview',json.dumps(plan),json.dumps({'changed':0,'skipped':skipped,'unchanged':unchanged,'failed':0}),int(time.time())))
            existing=c.execute('SELECT channel FROM orbit_channel_bulk WHERE id=?',(body['request_id'],)).fetchone()
            if existing['channel']!=body['channel']:raise ChannelProblem('request_changed',409)
        return self.operation(body['request_id'])

    def operation(self,identifier):
        with self.channels.connect(True) as c:
            row=c.execute('SELECT * FROM orbit_channel_bulk WHERE id=?',(identifier,)).fetchone()
        if not row:raise ChannelProblem('operation_not_found',404)
        plan=json.loads(row['plan'])
        return {'id':row['id'],'channel':row['channel'],'state':row['state'],
                'eligible':len(plan),'recipients':[{'phone':p['phone'],'name':p.get('name',''),'class_name':p['body']['class_name']} for p in plan],**json.loads(row['results'])}

    def apply(self,identifier,consent_reviewed=False):
        with self.channels.connect() as c:
            c.execute('BEGIN IMMEDIATE')
            row=c.execute('SELECT * FROM orbit_channel_bulk WHERE id=?',(identifier,)).fetchone()
            if not row:raise ChannelProblem('operation_not_found',404)
            if row['state'] in ('complete','partial'):return self.operation(identifier)
            if row['channel']=='sms' and consent_reviewed is not True:raise ChannelProblem('sms_review_required',422)
            if row['state']!='preview':raise ChannelProblem('operation_needs_review',409)
            if int(time.time())-row['created_at']>300:raise ChannelProblem('preview_expired',409)
            c.execute("UPDATE orbit_channel_bulk SET state='applying' WHERE id=?",(identifier,))
            plan=json.loads(row['plan']);results=json.loads(row['results'])
        for item in plan:
            try:
                # Each child reuses the established explicit consent/ownership
                # review and rechecks identity/status/revisions in one transaction.
                self.channels.update(item['phone'],item['body']);results['changed']+=1
            except ChannelProblem:results['failed']+=1
            with self.channels.connect() as c:
                c.execute('UPDATE orbit_channel_bulk SET results=? WHERE id=?',(json.dumps(results),identifier))
        with self.channels.connect() as c:
            c.execute('UPDATE orbit_channel_bulk SET state=? WHERE id=?',('partial' if results['failed'] else 'complete',identifier))
        return self.operation(identifier)


def register(app,protect,linked,production):
    from flask import request
    from classera_channels import Channels
    from sms_directory import DirectoryProblem
    def service():return ChannelPolicy(Channels(linked(),production))
    service().migrate()
    def directory_route(phone=None):
        try:
            channels = service().channels
            if request.method == 'GET':
                return channels.listing() if phone is None else channels.detail(phone)
            if phone is None or not request.is_json or request.content_length is None or request.content_length > 8192:
                raise ChannelProblem('invalid_request')
            return channels.update(phone, request.get_json(silent=True))
        except ChannelProblem as error:
            raise DirectoryProblem(error.code, error.status) from None
    app.add_url_rule('/api/classera/sms/subscribers/channels', 'classera_sms_channels', protect(directory_route), methods=['GET'])
    app.add_url_rule('/api/classera/sms/subscribers/<phone>/channels', 'classera_sms_channel_detail', protect(directory_route), methods=['GET', 'POST'])
    def route():
        try:
            if request.method=='GET':return service().settings()
            if not request.is_json or request.content_length is None or request.content_length>4096:
                raise ChannelProblem('invalid_request')
            body=request.get_json(silent=True)
            if not isinstance(body,dict):raise ChannelProblem('invalid_request')
            action=body.pop('action',None)
            if action=='default':return service().set_default(body)
            if action=='preview':return service().preview(body)
            if action=='apply' and set(body)=={'operation_id','consent_reviewed'}:
                if type(body['consent_reviewed']) is not bool:raise ChannelProblem('invalid_review')
                return service().apply(body['operation_id'],body['consent_reviewed'])
            raise ChannelProblem('invalid_request')
        except ChannelProblem as error:raise DirectoryProblem(error.code,error.status) from None
    app.add_url_rule('/api/classera/channel-policy','classera_channel_policy',protect(route),methods=['GET','POST'])
    def operation(identifier):
        try:return service().operation(identifier)
        except ChannelProblem as error:raise DirectoryProblem(error.code,error.status) from None
    app.add_url_rule('/api/classera/channel-policy/operations/<identifier>',
        'classera_channel_policy_operation',protect(operation),methods=['GET'])
