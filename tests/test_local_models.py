"""Real local HTTP transports and worker/account integration; synthetic fixtures only."""
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import copy
import json
import os
from pathlib import Path
import socket
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

from agents import contracts, provider, worker, linkedin, local_model
if os.environ.get('JAC_DB_URL'):
    raise RuntimeError('Local model verification requires the embedded disposable database; unset JAC_DB_URL first.')
os.environ['JAC_DB_SCRATCH'] = '1'

from jaclang.testing.testing import JacTestClient

FIT = {'summary':'Confirmed project experience.', 'strengths':['Built a tracker'],
       'gaps':[], 'unknowns':[], 'evidence':[{'source':'fact:resume.project',
       'quote':'Built a tracker', 'claim':'Has project experience'}]}
CONTEXT = {'facts':[{'key':'resume.project', 'value':'Built a tracker', 'verified':True}]}
ANSWER = ('In a class project, our team was missing deadlines. I made a task list, '
          'asked each teammate to own one task, and scheduled a short weekly check-in. '
          'We delivered the project on time. Next time I would agree on responsibilities at kickoff.')
COACH = {'verdict':'The answer explains ownership and a concrete result.',
         'scores':[{'name':'Ownership', 'score':3, 'why':'Clarify your personal contribution.'}],
         'work_on':'Practice explaining a tradeoff.',
         'follow_ups':['What did you change?', 'What would you do earlier?'], 'example':''}
COACH_TEXT = ('The answer explains ownership and a concrete result.\n\nScores:\nOwnership: 3/4 - Clarify your personal contribution.'
              '\n\nWork on: Practice explaining a tradeoff.\n\nFollow-up questions:\n1. What did you change?\n2. What would you do earlier?')

def envelope(name, artifact=FIT):
    msg={'role':'assistant', 'content':json.dumps(artifact)}
    if name=='ollama': return {'model':'qwen-test', 'done':True, 'done_reason':'stop', 'message':msg}
    return {'model':'qwen-test', 'id':'local-test', 'choices':[{'finish_reason':'stop', 'message':msg}]}

@contextmanager
def service(name, artifact=FIT, raw=None, status=200, content_type='application/json', drip=False, declared_extra=0, slow_headers=False):
    requests=[]
    body=raw if raw is not None else json.dumps(envelope(name, artifact)).encode()
    class Handler(BaseHTTPRequestHandler):
        def log_message(self,*args): pass
        def do_POST(self):
            requests.append((self.path, json.loads(self.rfile.read(int(self.headers['Content-Length']))), dict(self.headers)))
            if slow_headers:
                try:
                    self.wfile.write(b'HTTP/1.1 200 OK\r\nX-Slow: ');self.wfile.flush()
                    for _ in range(130): self.wfile.write(b' ');self.wfile.flush();time.sleep(.05)
                except (BrokenPipeError,ConnectionResetError): pass
                return
            self.send_response(status)
            self.send_header('Content-Type', content_type)
            if status==302: self.send_header('Location','http://127.0.0.1:9/secret')
            if not drip: self.send_header('Content-Length',str(len(body)+declared_extra))
            self.end_headers()
            try:
                if drip:
                    for _ in range(130): self.wfile.write(b' '); self.wfile.flush(); time.sleep(.05)
                else: self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError): pass
    server=ThreadingHTTPServer(('127.0.0.1',0),Handler)
    thread=threading.Thread(target=server.serve_forever,daemon=True);thread.start()
    try: yield 'http://127.0.0.1:'+str(server.server_port),requests
    finally: server.shutdown();server.server_close();thread.join(2)

def closed_url():
    probe=socket.socket();probe.bind(('127.0.0.1',0));port=probe.getsockname()[1];probe.close()
    return 'http://127.0.0.1:'+str(port)

class Overflow(unittest.TestCase):
    """Spill to a Stack-operated OpenAI-compatible GPU when the local GPU is busy, down or slow."""
    def setUp(self):
        self.tmp=tempfile.TemporaryDirectory();self.addCleanup(self.tmp.cleanup)
        self.path=Path(self.tmp.name)/'provider.json'
        env=patch.dict(os.environ,{'STACK_AGENT_CONFIG':str(self.path),'STACK_LOCAL_MODEL_API_KEY':'local-key',
            'STACK_OVERFLOW_API_KEY':'overflow-key','STACK_OVERFLOW_MODEL':'qwen3-4b-instruct','STACK_LOCAL_MAX_IN_FLIGHT':'2',
            'OPENAI_API_KEY':'do-not-send','STACK_FIRST_PARTY_AI_ONLY':'1'})
        env.start();self.addCleanup(env.stop)
        # The overflow is https in production; the fixture serves plain HTTP on loopback.
        plain=patch.object(local_model,'HTTPSConnection',local_model.HTTPConnection);plain.start();self.addCleanup(plain.stop)
    def run_fit(self,local_url,spill_url):
        self.path.write_text(json.dumps({'provider':'ollama','model':'qwen-test','local_model_url':local_url,'fallback_enabled':False}))
        with patch.dict(os.environ,{'STACK_OVERFLOW_URL':spill_url.replace('http://','https://')+'/v2/endpoint/openai/v1'}):
            return provider.generate('fit',CONTEXT,contracts.config())
    def assert_overflow_request(self,requests):
        path,payload,headers=requests[0]
        self.assertEqual(path,'/v2/endpoint/openai/v1/chat/completions')
        self.assertEqual(headers['Authorization'],'Bearer overflow-key')
        self.assertEqual(payload['model'],'qwen3-4b-instruct')
        self.assertEqual(payload['response_format']['json_schema']['schema'],provider.SCHEMAS['fit'])
    def test_unreachable_local_gpu_spills_with_the_overflow_key_and_model(self):
        with service('lmstudio') as (spill,requests):
            self.assertEqual(self.run_fit(closed_url(),spill)['artifact'],FIT)
        self.assert_overflow_request(requests)
    def test_busy_local_gpu_sends_new_requests_straight_to_overflow(self):
        slots=local_model._local_slots(2);slots.acquire();slots.acquire()
        try:
            with service('ollama') as (local,local_requests),service('lmstudio') as (spill,requests):
                self.assertEqual(self.run_fit(local,spill)['artifact'],FIT)
            self.assertEqual(local_requests,[]);self.assert_overflow_request(requests)
        finally: slots.release();slots.release()
        # With capacity back, requests stay local and the slot is returned.
        with service('ollama') as (local,local_requests),service('lmstudio') as (spill,requests):
            self.assertEqual(self.run_fit(local,spill)['artifact'],FIT)
        self.assertEqual(len(local_requests),1);self.assertEqual(requests,[])
        self.assertTrue(slots.acquire(blocking=False));slots.release()
    def test_filling_local_capacity_or_a_queue_warms_the_overflow_once(self):
        from agents import overflow_warm
        def pings_sent():
            for thread in threading.enumerate():
                if thread.name=='stack-overflow-warm': thread.join(5)
        plain=patch.object(overflow_warm,'HTTPSConnection',local_model.HTTPConnection);plain.start();self.addCleanup(plain.stop)
        # Another local request is already running, so this one fills the second local slot.
        overflow_warm._in_flight,overflow_warm._last_ping,overflow_warm._pinging=1,None,False
        self.addCleanup(setattr,overflow_warm,'_in_flight',0)
        with service('ollama') as (local,local_requests),service('lmstudio') as (spill,requests):
            self.assertEqual(self.run_fit(local,spill)['artifact'],FIT);pings_sent()
        self.assertEqual(len(local_requests),1);self.assertEqual(overflow_warm._in_flight,1)
        path,payload,headers=requests[0]
        self.assertEqual((len(requests),path,payload['max_tokens'],headers['Authorization']),
                         (1,'/v2/endpoint/openai/v1/chat/completions',1,'Bearer overflow-key'))
        # Queued AI tasks warm it too, from agent_claim; bad configuration never raises there.
        overflow_warm._last_ping=None
        with service('lmstudio') as (spill,requests),patch.dict(os.environ,{'STACK_OVERFLOW_URL':spill.replace('http://','https://')+'/v1'}):
            local_model.warm_for_queue(2);local_model.warm_for_queue(3);local_model.warm_for_queue(3);pings_sent()
        self.assertEqual(len(requests),1);self.assertEqual(requests[0][1]['max_tokens'],1)
        with patch.dict(os.environ,{'STACK_OVERFLOW_URL':'http://insecure.example.test/v1'}):
            self.assertIsNone(local_model.warm_for_queue(9))
    def test_failing_or_slow_local_gpu_spills_but_bad_output_and_cancellation_do_not(self):
        with service('ollama',status=503) as (local,_),service('lmstudio') as (spill,requests):
            self.assertEqual(self.run_fit(local,spill)['artifact'],FIT)
        self.assertEqual(len(requests),1)
        with patch.dict(os.environ,{'STACK_OVERFLOW_LOCAL_TIMEOUT':'5'}),service('ollama',drip=True) as (local,_),service('lmstudio') as (spill,requests):
            started=time.monotonic();self.assertEqual(self.run_fit(local,spill)['artifact'],FIT)
            self.assertLess(time.monotonic()-started,6.4)
        self.assertEqual(len(requests),1)
        with service('ollama',{'summary':'missing required fields'}) as (local,_),service('lmstudio') as (spill,requests):
            with self.assertRaises(ValueError): self.run_fit(local,spill)
        self.assertEqual(requests,[])
        cancellation=local_model.InferenceCancellation(gate=threading.Lock());cancellation.stop()
        with service('lmstudio') as (spill,requests),patch.dict(os.environ,{'STACK_OVERFLOW_URL':spill.replace('http://','https://')+'/v1'}):
            with self.assertRaisesRegex(ValueError,'Cancelled'):
                local_model.complete('fit','system','{}',provider.SCHEMAS['fit'],{'provider':'ollama','model':'qwen-test',
                    'local_model_url':closed_url(),'max_output_tokens':100},lambda *_: None,cancellation)
        self.assertEqual(requests,[])
    def test_overflow_is_off_without_a_key_and_requires_https(self):
        with patch.dict(os.environ,{'STACK_OVERFLOW_URL':'https://api.example.test/v2/x/openai/v1','STACK_OVERFLOW_API_KEY':''}):
            self.assertIsNone(local_model.overflow())
        with patch.dict(os.environ,{'STACK_OVERFLOW_URL':'http://api.example.test/v1'}):
            with self.assertRaisesRegex(ValueError,'https'): local_model.overflow()
        with patch.dict(os.environ,{'STACK_OVERFLOW_URL':'https://api.example.test/v2/x/openai/v1/'}):
            spill=local_model.overflow()
        self.assertEqual((spill['base'],spill['prefix'],spill['timeout'],spill['local_timeout']),
                         ('https://api.example.test:443','/v2/x/openai/v1',120,40))

class LocalModels(unittest.TestCase):
    def setUp(self):
        self.tmp=tempfile.TemporaryDirectory();self.addCleanup(self.tmp.cleanup)
        self.path=Path(self.tmp.name)/'provider.json'
        env=patch.dict(os.environ,{'STACK_AGENT_CONFIG':str(self.path), 'STACK_LOCAL_MODEL_API_KEY':'',
            'OPENAI_API_KEY':'do-not-send', 'MODEL_API_KEY':'do-not-send', 'STACK_AGENT_WORKER_TOKEN':'local-worker-token'})
        env.start();self.addCleanup(env.stop)
    def configure(self,name,url='',**changes):
        self.path.write_text(json.dumps({'provider':name,'model':'qwen-test','local_model_url':url,**changes}))
        return contracts.config()
    def run_model(self,name,url,**kwargs):
        return provider.generate('fit',CONTEXT,self.configure(name,url),**kwargs)
    def test_local_configuration_requires_model_and_private_origin_but_no_money_or_owner(self):
        for name in ('ollama','lmstudio'):
            c=self.configure(name,fallback_enabled=False)
            for account in ('alice','bob'): contracts.model_access(c,account)
            self.assertEqual(contracts.model_status('alice')['billing'],'local')
            with self.assertRaises(ValueError): contracts.model_access({**c,'model':''},'alice')
            for url in ('https://example.com:443','http://169.254.169.254:80','http://0.0.0.0:1234',
                        'http://127.0.0.1:1234/v1','http://user:secret@127.0.0.1:1234','http://127.0.0.1:0',
                        'http://127.0.0.1:1234?key=x','http://127.0.0.1:1234#x'):
                with self.subTest(name=name,url=url),self.assertRaises(ValueError): contracts.model_access({**c,'local_model_url':url},'alice')
    def test_both_actual_http_transports_keep_schema_sources_logs_and_zero_spend(self):
        for name in ('ollama','lmstudio'):
            with self.subTest(name=name),service(name) as (url,requests),patch.object(provider,'http') as paid:
                attempts=[];events=[]
                result=self.run_model(name,url,record=attempts.append,observe=lambda e,d:events.append((e,d)))
                self.assertEqual(result['artifact'],FIT);self.assertEqual(result['cost_cents'],0)
                self.assertEqual(attempts[-1]['status'],'accepted')
                self.assertEqual(json.loads(attempts[-1]['raw_response']),envelope(name))
                self.assertIn(('model_validation',True),[(e,d.get('valid')) for e,d in events])
                path,payload,headers=requests[0];self.assertNotIn('Authorization',headers)
                self.assertEqual(payload['model'],'qwen-test');self.assertFalse(payload['stream'])
                self.assertEqual(payload['messages'][0]['content'],provider.SYSTEM)
                if name=='ollama':
                    self.assertEqual(path,'/api/chat');self.assertEqual(payload['format'],provider.SCHEMAS['fit'])
                    self.assertEqual(payload['options']['num_ctx'],32768);self.assertEqual(payload['options']['num_predict'],6144)
                    self.assertFalse(payload['think'])
                else:
                    self.assertEqual(path,'/v1/chat/completions');self.assertEqual(payload['response_format']['json_schema']['schema'],provider.SCHEMAS['fit'])
                    self.assertEqual(payload['max_tokens'],6144)
                paid.assert_not_called()
    def test_dedicated_local_token_does_not_forward_paid_provider_credentials_or_proxy(self):
        with service('lmstudio') as (url,requests),patch.dict(os.environ,{'STACK_LOCAL_MODEL_API_KEY':'synthetic-local', 'HTTP_PROXY':'http://127.0.0.1:9', 'http_proxy':'http://127.0.0.1:9','NO_PROXY':'','no_proxy':''}):
            self.run_model('lmstudio',url)
            self.assertEqual(requests[0][2]['Authorization'],'Bearer synthetic-local')
    def test_rejects_bad_output_after_recording_without_api_fallback(self):
        bad=copy.deepcopy(FIT);bad['evidence'][0]['quote']='Invented work'
        for name in ('ollama','lmstudio'):
            partial=envelope(name)
            if name=='ollama': partial['done_reason']='length'
            else: partial['choices'][0]['finish_reason']='length'
            extra={**FIT,'unexpected':True}
            cases=[b'{bad',b'[]',json.dumps(partial).encode(),json.dumps(envelope(name,bad)).encode(),
                   json.dumps(envelope(name,extra)).encode(),json.dumps(envelope(name,{'summary':'Missing fields'})).encode(),
                   b'{"model":"one","model":"two"}',b'\xff',json.dumps({'error':'unavailable model'}).encode()]
            for raw in cases:
                with self.subTest(name=name,raw=raw[:40]),service(name,raw=raw) as (url,_),patch.object(provider,'http') as paid:
                    attempts=[]
                    with self.assertRaises(ValueError): self.run_model(name,url,record=attempts.append)
                    self.assertEqual(attempts[-1]['status'],'rejected');self.assertIn('raw_response',attempts[-1]);paid.assert_not_called()
    def test_bounds_transport_handles_truncation_redirect_and_service_failures(self):
        for opts in ({'raw':b'x'*262145},{'raw':json.dumps(envelope('lmstudio',{**FIT,'summary':'x'*65536})).encode()},
                     {'declared_extra':5},{'status':302},{'status':404},{'content_type':'text/html'}):
            with self.subTest(opts=list(opts)),service('lmstudio',**opts) as (url,_):
                with self.assertRaises(ValueError): self.run_model('lmstudio',url)
        with socket.socket() as listener:
            listener.bind(('127.0.0.1',0));port=listener.getsockname()[1]
        with self.assertRaisesRegex(ValueError,'unavailable'): self.run_model('lmstudio','http://127.0.0.1:'+str(port))
    def test_deadline_applies_to_dripping_response_and_context_does_not_truncate(self):
        with service('lmstudio',drip=True) as (url,requests):
            c=self.configure('lmstudio',url,local_model_timeout=5)
            start=time.monotonic()
            with self.assertRaisesRegex(ValueError,'timed out'): provider.generate('fit',CONTEXT,c)
            self.assertLess(time.monotonic()-start,6.5)
        with service('lmstudio',slow_headers=True) as (url,requests):
            c=self.configure('lmstudio',url,local_model_timeout=5);start=time.monotonic()
            with self.assertRaisesRegex(ValueError,'timed out'): provider.generate('fit',CONTEXT,c)
            self.assertLess(time.monotonic()-start,6.5)
        with service('lmstudio') as (url,requests):
            with self.assertRaisesRegex(ValueError,'context limit'):
                provider.generate('fit',{'session':{'answer':'x'*20000}},self.configure('lmstudio',url))
            self.assertEqual(requests,[])
    def test_coach_scores_are_bounded_and_non_numbers_dropped(self):
        for score,kept in ((-1,0),(5,4),(2.6,3),(True,None),(float('nan'),None),(float('inf'),None),('3',None)):
            artifact=copy.deepcopy(COACH);artifact['scores'][0]['score']=score
            with self.subTest(score=score),service('lmstudio',artifact) as (url,_):
                result=provider.generate('coach',{'session':{'answer':ANSWER}},self.configure('lmstudio',url))['artifact']
                self.assertEqual([s['score'] for s in result['scores']],[] if kept is None else [kept])
                self.assertEqual(result['summary'],COACH['verdict'])
    def test_arbitrary_plain_coaching_and_length_finish_on_both_local_transports(self):
        for name in ('lmstudio','ollama'):
            for text in ('Plain prose.', '{broken JSON', '<script>alert(1)</script>', 'unsupported claims', 'Partial:'):
                value=envelope(name)
                message=value['message'] if name=='ollama' else value['choices'][0]['message']
                message['content']=text
                if name=='ollama': value.update(done_reason='length')
                else: value['choices'][0]['finish_reason']='length'
                value.pop('model',None)
                with service(name,raw=json.dumps(value).encode()) as (url,requests):
                    result=provider.generate('coach',{'session':{'answer':ANSWER}},self.configure(name,url))
                    # The schema is sent (#112), but a reply that is not JSON is still kept as prose.
                    self.assertEqual(result['artifact']['text'],text);self.assertEqual(result['artifact']['format'],'text')
                    self.assertIn('format' if name=='ollama' else 'response_format',requests[0][1])

    def test_linkedin_uses_raw_text_on_both_local_transports_without_a_context_gate(self):
        text = 'Profile coaching. {Plain prose; no source quotations or JSON.}'
        capture = {'url': 'https://www.linkedin.com/in/fixture/', 'captured_at': 123,
                   'sections': {'intro': 'Candidate', 'about': 'A' * 9000}}
        for name in ('ollama', 'lmstudio'):
            value = envelope(name)
            message = value['message'] if name == 'ollama' else value['choices'][0]['message']
            message['content'] = text
            with service(name, raw=json.dumps(value).encode()) as (url, requests):
                result = linkedin.review(capture, {}, self.configure(name, url))
            self.assertEqual(result['artifact']['summary'], text)
            self.assertEqual(result['artifact']['captured_at'], 123)
            self.assertNotIn('format', requests[0][1])
            self.assertNotIn('response_format', requests[0][1])
            self.assertEqual(json.loads(requests[0][1]['messages'][1]['content'])['profile'], capture['sections'])

    def test_worker_pauses_local_errors_and_configuration_changes(self):
        for name in ('ollama','lmstudio'):
            with service(name,raw=b'{invalid') as (url,_):
                c=self.configure(name,url)
                work={'id':'run','owner':'alice','lease':'lease','step':'fit','context':CONTEXT,'artifacts':{},'provider_config_hash':contracts.digest(c)}
                with patch.object(worker,'call',return_value={'saved':True}),patch.object(provider,'http') as paid:
                    self.assertTrue(worker.dispatch(work,'worker-token')['needs_input']);paid.assert_not_called()
                self.configure(name,url,model='different')
                with patch.object(provider,'generate') as gen:
                    self.assertTrue(worker.dispatch(work,'worker-token')['needs_input']);gen.assert_not_called()

    def test_practice_changed_inflight_does_not_store_stale_coaching(self):
        with service('lmstudio',COACH) as (url,_):
            self.configure('lmstudio',url)
            client=JacTestClient.from_file(str(Path('main.jac').resolve()),base_path=self.tmp.name+'/stale')
            def rpc(name,args=None):
                response=client.post('/function/'+name,json=args or {});self.assertTrue(response.ok,response.text)
                result=response.data['result'];self.assertNotIn('error',result);return result
            try:
                registered=client.register_user('practice-stale','Synthetic-local-password-123');self.assertTrue(registered.ok)
                token=registered.data['token'];rpc('agent_settings');rpc('agent_save_policy',{'policy':{'enabled':True,'expires_at':time.time()+3600,'actions':['model']}})
                current=rpc('prep_create',{'problem_id':'project'});run=rpc('agent_start',{'kind':'prep','target_id':current['id']})
                client.clear_auth();claim=rpc('agent_claim',{'token':'local-worker-token'})
                with patch.object(worker,'call',side_effect=rpc): result=worker.dispatch(claim,'local-worker-token')
                client.set_auth_token(token);data=current['data'];data['answer']='Newer answer'
                updated=rpc('prep_save',{'id':current['id'],'revision':current['revision'],'data':data})
                client.clear_auth();done=rpc('agent_finish',{'token':'local-worker-token',**{k:claim[k] for k in ('id','owner','lease')},'result':result})
                self.assertEqual(done['status'],'needs_input')
                client.set_auth_token(token);saved=rpc('prep_get',{'id':current['id']})
                self.assertEqual(saved['feedback'],[]);self.assertEqual(saved['data']['answer'],'Newer answer')
            finally:client.close()

    def test_worker_account_workflow_persists_without_subscription_cap_or_api_money(self):
        for name in ('ollama','lmstudio'):
            with self.subTest(name=name),service(name,COACH) as (url,requests):
                self.configure(name,url,local_cli_daily_limit=1,monthly_cents=0,user_monthly_cents=0,capture_agent_content=True)
                client=JacTestClient.from_file(str(Path('main.jac').resolve()),base_path=self.tmp.name+'/'+name)
                def rpc(endpoint,args=None,allow_error=False):
                    response=client.post('/function/'+endpoint,json=args or {});self.assertTrue(response.ok,response.text)
                    result=response.data['result']
                    if not allow_error: self.assertNotIn('error',result,result)
                    return result
                try:
                    accounts=[]
                    for username in ('local-owner','local-other'):
                        registered=client.register_user(username+'-'+name,'Synthetic-local-password-123');self.assertTrue(registered.ok,registered.text)
                        accounts.append((registered.data['token'],rpc('agent_settings')['account_id']))
                    token,owner=accounts[0];other_token,other_owner=accounts[1]
                    client.set_auth_token(token)
                    self.assertTrue(rpc('agent_settings')['activity']['model_provider']['configured'])
                    # Model work starts without a separate standing permission.
                    session=rpc('prep_create',{'problem_id':'project'})
                    data=session['data'];data['answer']=ANSWER
                    session=rpc('prep_save',{'id':session['id'],'revision':session['revision'],'data':data})
                    denied=rpc('agent_start',{'kind':'prep','target_id':session['id']})
                    runs=[]
                    # Repeated requests and another account can use local inference without Stack caps.
                    for index,(auth,account) in enumerate((accounts[0],accounts[0],accounts[1])):
                        client.set_auth_token(auth)
                        if index==0: current=session;run=denied
                        else:
                            current=rpc('prep_create',{'problem_id':'project'})
                            data=current['data'];data['answer']=ANSWER
                            current=rpc('prep_save',{'id':current['id'],'revision':current['revision'],'data':data})
                            run=rpc('agent_start',{'kind':'prep','target_id':current['id']})
                        client.clear_auth();claim=rpc('agent_claim',{'token':'local-worker-token'})
                        self.assertEqual(claim['id'],run['id']);self.assertEqual(claim['owner'],account)
                        def api(name,args): return rpc(name,args)
                        def observe(event,data): return rpc('agent_trace',{'token':'local-worker-token',**{k:claim[k] for k in ('id','owner','lease')},'event':event,'data':data})
                        with patch.object(worker,'call',side_effect=api),patch.object(provider,'http') as paid:
                            result=worker.dispatch(claim,'local-worker-token',observe=observe);paid.assert_not_called()
                        self.assertEqual(result['artifact']['text'],COACH_TEXT);self.assertEqual(result['artifact']['scores'],COACH['scores'])
                        rpc('agent_finish',{'token':'local-worker-token',**{k:claim[k] for k in ('id','owner','lease')},'result':result})
                        client.set_auth_token(auth)
                        done=rpc('agent_run',{'id':run['id']});self.assertEqual(done['status'],'completed')
                        self.assertEqual(done['subscription_calls'],0);self.assertEqual(done['cost_cents'],0);self.assertEqual(done['provider'],name)
                        self.assertEqual(rpc('agent_model_logs',{'id':run['id']})['attempts'][0]['status'],'accepted')
                        runs.append((auth,current['id'],run['id']))
                    self.assertEqual(len(requests),3)
                    paused=[]
                    with service(name,raw=b'{invalid JSON') as (bad_url,_):
                        with socket.socket() as unused:
                            unused.bind(('127.0.0.1',0));missing_url='http://127.0.0.1:'+str(unused.getsockname()[1])
                        for failure in ('malformed','unavailable','config-change'):
                            self.configure(name,missing_url if failure=='unavailable' else bad_url)
                            client.set_auth_token(token)
                            current=rpc('prep_create',{'problem_id':'project'})
                            run=rpc('agent_start',{'kind':'prep','target_id':current['id']})
                            client.clear_auth();claim=rpc('agent_claim',{'token':'local-worker-token'})
                            self.assertEqual(claim['id'],run['id'])
                            if failure=='config-change': self.configure(name,bad_url,max_output_tokens=1536)
                            with patch.object(worker,'call',side_effect=lambda endpoint,args:rpc(endpoint,args)),patch.object(provider,'http') as paid:
                                result=worker.dispatch(claim,'local-worker-token');paid.assert_not_called()
                            self.assertTrue(result.get('needs_input'),result)
                            rpc('agent_finish',{'token':'local-worker-token',**{k:claim[k] for k in ('id','owner','lease')},'result':result})
                            client.set_auth_token(token)
                            view=rpc('agent_run',{'id':run['id']});self.assertEqual(view['status'],'needs_input')
                            self.assertEqual(view['cost_cents'],0);self.assertEqual(view['subscription_calls'],0)
                            self.assertEqual(rpc('prep_get',{'id':current['id']})['feedback'],[])
                            attempts=rpc('agent_model_logs',{'id':run['id']})['attempts']
                            if failure=='config-change': self.assertEqual(attempts,[])
                            else: self.assertEqual(attempts[0]['status'],'rejected' if failure=='malformed' else 'error')
                            paused.append(run['id'])
                    client.reload()
                    client.set_auth_token(token)
                    for rid in paused: self.assertEqual(rpc('agent_run',{'id':rid})['status'],'needs_input')
                    for auth,sid,rid in runs:
                        client.set_auth_token(auth)
                        saved=rpc('prep_get',{'id':sid});self.assertEqual(saved['feedback'][0]['data']['text'],COACH_TEXT);self.assertEqual(saved['feedback'][0]['data']['verdict'],COACH['verdict'])
                        self.assertIn('raw_response',rpc('agent_model_logs',{'id':rid})['attempts'][0])
                        self.assertTrue(rpc('agent_traces',{'id':rid})['events'])
                    client.set_auth_token(other_token)
                    for endpoint,args in [('prep_get',{'id':runs[0][1]}),('agent_run',{'id':runs[0][2]}),('agent_model_logs',{'id':runs[0][2]}),('agent_traces',{'id':runs[0][2]})]:
                        self.assertIn('error',rpc(endpoint,args,allow_error=True))
                finally: client.close()

if __name__=='__main__': unittest.main(verbosity=2)
