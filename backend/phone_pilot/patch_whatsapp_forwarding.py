import ast


def patch(source):
    def replace(old,new):
        nonlocal source
        if source.count(old)!=1:raise ValueError('Broker changed near '+old[:60])
        source=source.replace(old,new)
    replace('import phone_push_delivery','import phone_push_delivery\nimport whatsapp_forwarding')
    replace('    phone_push_delivery.init(c)','    phone_push_delivery.init(c)\n    whatsapp_forwarding.init(c)')
    replace('phone_fallback=None):','phone_fallback=None,forwards=None,forward_active=None):')
    replace("        put(c,'last_phone',now)","        put(c,'last_phone',now)\n        forward_rejected=whatsapp_forwarding.accept(c,[] if forwards is None else forwards,KEY.read_text().strip(),now,forward_active)")
    replace('        notification_history=notifications.history(c,now)','        forward_results=whatsapp_forwarding.results(c,now)+forward_rejected\n        notification_history=notifications.history(c,now)')
    replace("'notification_history':notification_history}","'notification_history':notification_history,'forward_results':forward_results}")
    replace("phone_fallback=value.get('phone_fallback'))","phone_fallback=value.get('phone_fallback'),forwards=value.get('forwards'),forward_active=value.get('forward_active'))")
    replace('if len(content)>16000:','if len(content)>48000:')
    replace('        try:push_fallback()',"        try:\n            whatsapp_forwarding.process(connect,KEY.read_text().strip(),RECIPIENT,whatsapp_request,time.time())\n            push_fallback()")
    ast.parse(source);return source


def adapter(source):
    def replace(old,new):
        nonlocal source
        if source.count(old)!=1:raise ValueError('Adapter changed near '+old[:60])
        source=source.replace(old,new)
    replace("  if(req.method!=='POST'||req.url!=='/notify')return reply(404,{});",
            "  const forwarding=req.url==='/forward-sms';\n  if(req.method!=='POST'||(!forwarding&&req.url!=='/notify'))return reply(404,{});")
    replace("if(raw.length>2048)return reply(413,{});","if(Buffer.byteLength(raw)>(forwarding?40000:2048))return reply(413,{});")
    replace("m.body.length>300", "(forwarding?Buffer.byteLength(m.body)>6000:m.body.length>300)")
    replace("   if(m.expectedRecipient!==undefined&&m.expectedRecipient!==recipient)return reply(409,{});",
            "   if((forwarding&&m.expectedRecipient===undefined)||(m.expectedRecipient!==undefined&&m.expectedRecipient!==recipient))return reply(409,{});\n"
            "   if(forwarding&&(typeof m.sender!=='string'||m.sender.length>80||/[\\u0000-\\u001f]/.test(m.sender)))return reply(400,{});\n"
            "   const ledger=forwarding?'forward:'+m.id:m.id;")
    replace("   if(seen[m.id])return reply(200,{status:seen[m.id]});", "   if(seen[ledger])return reply(200,{status:seen[ledger]});")
    replace("   seen[m.id]='unknown';save();", "   seen[ledger]='unknown';save();")
    replace("await socket.sendMessage(recipient+'@s.whatsapp.net',{text:m.body});seen[m.id]='accepted';", "await socket.sendMessage(recipient+'@s.whatsapp.net',{text:forwarding?'[Forwarded SMS]\\nFrom '+m.sender+'\\n'+m.body:m.body});seen[ledger]='accepted';")
    return source
