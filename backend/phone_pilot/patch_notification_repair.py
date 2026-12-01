"""Small guarded patch over Orbit Phone 0.6.0 backend; no owner credentials."""
import ast


def broker(source):
    def replace(old,new):
        nonlocal source
        if source.count(old)!=1:raise ValueError('Unsupported broker near '+old[:80])
        source=source.replace(old,new)
    replace('import phone_notifications as notifications','import phone_notifications as notifications\nimport phone_push_delivery')
    replace('    notifications.init(c)','    notifications.init(c)\n    phone_push_delivery.init(c)')
    replace('status,diagnostic=sender(subscription,',
            "event_key=(route['incident']+':'+route['phase']) if route is not None else row['id']\n                    status,diagnostic=phone_push_delivery.deliver(connect,event_key,subscription,")
    replace("'expires_at':int(row['expires'])})", "'expires_at':int(row['expires']),'incident':route['incident'] if route is not None else None,'phase':route['phase'] if route is not None else None},sender,now)")
    replace("diagnostic in ('transport_error','webpush_error')", "diagnostic in ('transport_error','webpush_error','uncertain_delivery','in_progress')")
    replace("state='accepted' if accepted else 'rejected' if terminal else 'pending'",
            "state='accepted' if accepted else 'unknown' if failure_reason=='uncertain_delivery' else 'rejected' if terminal else 'pending'")
    ast.parse(source)
    return source


def routing(source):
    old="elif target == 'web' and r['push'] in ('rejected','expired'): status = r['push']"
    if source.count(old)!=1:raise ValueError('Unsupported notification routing source')
    source=source.replace(old,old+"\n            elif target == 'web' and r['push']=='unknown': status='unconfirmed'")
    ast.parse(source)
    return source
