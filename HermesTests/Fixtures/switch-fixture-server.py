import asyncio, json, uuid
from aiohttp import web

records = []
sockets = {}
subscriptions = {}
options = {}
next_socket = 0

def record(**entry):
    records.append(entry)
    print(json.dumps(entry), flush=True)

async def handler(request):
    global next_socket
    path = request.path
    if path == '/fixture/control' and request.method == 'POST':
        data = await request.json()
        if data.get('reset'):
            if sockets:
                return web.json_response({'error': 'sockets still open'}, status=409)
            records.clear()
            subscriptions.clear()
            options.clear()
        options.update({k: v for k, v in data.items() if k not in ('reset', 'disconnect', 'event')})
        if 'event' in data:
            event = data['event']
            for sid, ws in list(sockets.items()):
                if event.get('session_id') in subscriptions.get(sid, {}):
                    await ws.send_json({'jsonrpc':'2.0','method':'event','params':event})
        if data.get('disconnect'):
            for ws in list(sockets.values()):
                await ws.close(code=1011, message=b'fixture loss')
        return web.json_response({'ok': True})
    if path == '/fixture/events': return web.json_response(records)
    if path == '/fixture/subscriptions':
        return web.json_response([{'socket': sid, 'session_id': key, 'subscription_id': token}
                                  for sid, entries in subscriptions.items() for key, token in entries.items()])
    if path == '/api/ws':
        next_socket += 1
        sid = next_socket
        ws = web.WebSocketResponse()
        await ws.prepare(request)
        sockets[sid] = ws
        subscriptions[sid] = {}
        tasks = set()
        record(event='open', socket=sid)
        await ws.send_json({'jsonrpc':'2.0','method':'event','params':{'type':'gateway.ready','payload':{'session_authority':True,'replay_epoch':'fixture'}}})
        async def rpc(frame):
            method = frame.get('method')
            params = frame.get('params', {})
            record(event='rpc', socket=sid, method=method, params=params)
            if 'id' not in frame: return
            error = None
            if method == 'session.list':
                result = {'sessions':[{'id':'fixture-a', 'title':'Bot Chat'}]}
            elif method == 'session.resume':
                if options.get('resume_delay'): await asyncio.sleep(float(options['resume_delay']))
                key = params['session_id']
                token = str(uuid.uuid4())
                if ws.closed: return
                subscriptions[sid][key] = token
                running = key in options.get('running_sessions', [])
                result = {'session_id':key, 'stored_session_id':key, 'subscription_id':token,
                          'messages':options.get('transcripts', {}).get(key, []), 'running':running, 'status':'running' if running else 'idle'}
                record(event='subscribed', socket=sid, session_id=key, subscription_id=token)
            elif method == 'session.detach':
                if options.get('detach_delay'): await asyncio.sleep(float(options['detach_delay']))
                key, token = params.get('session_id'), params.get('subscription_id')
                if set(params) - {'end_reason'} != {'session_id', 'subscription_id'} or not isinstance(key, str) or not key or not isinstance(token, str) or not token:
                    error = {'code':-32602, 'message':'invalid_params'}
                    result = None
                else:
                    detached = subscriptions.get(sid, {}).get(key) == token
                    if detached: del subscriptions[sid][key]
                    result = {'session_id':key, 'subscription_id':token, 'detached':detached}
                    record(event='detached', socket=sid, **result)
                if options.get('drop_detach_reply'):
                    record(event='reply_dropped', socket=sid, method=method)
                    return
            elif method == 'model.options':
                if options.get('model_delay'): await asyncio.sleep(float(options['model_delay']))
                result = {'model':'fixture-model','provider':'fixture','providers':[{'slug':'fixture','name':'Fixture','models':['fixture-model','fixture-other']}]}
            elif method == 'process.list': result = {'processes':[]}
            else: result = {}
            if not ws.closed:
                reply = {'jsonrpc':'2.0','id':frame['id']}
                reply['error' if error else 'result'] = error if error else result
                await ws.send_json(reply)
        try:
            async for message in ws:
                if message.type != web.WSMsgType.TEXT: continue
                task = asyncio.create_task(rpc(json.loads(message.data)))
                tasks.add(task)
                task.add_done_callback(tasks.discard)
        finally:
            for task in tasks: task.cancel()
            if tasks: await asyncio.gather(*tasks, return_exceptions=True)
            sockets.pop(sid, None)
            subscriptions.pop(sid, None)
            record(event='close', socket=sid)
        return ws
    if path == '/api/status': return web.json_response({'version':'0.21.4','install_id':'fixture-only','auth_required':False})
    if path == '/': return web.Response(text='__HERMES_SESSION_TOKEN__ = "fixture-token"')
    if path == '/api/profiles/active': return web.json_response({'profile':'default'})
    if path == '/api/sessions':
        record(event='session_list', profile=request.query.get('profile'))
        if options.get('session_list_delay'): await asyncio.sleep(float(options['session_list_delay']))
        return web.json_response({'sessions':options.get('session_rows', [])})
    if path.startswith('/api/sessions/') and path.endswith('/messages'):
        key = path.split('/')[-2]
        data = options.get('transcripts', {}).get(key, [])
        record(event='transcript', session_id=key, profile=request.query.get('profile'))
        if options.get('transcript_delay'): await asyncio.sleep(float(options['transcript_delay']))
        return web.json_response({'messages': data})
    return web.json_response({}, status=404)

app = web.Application()
app.router.add_route('*', '/{tail:.*}', handler)
web.run_app(app, host='127.0.0.1', port=43891, print=None)
