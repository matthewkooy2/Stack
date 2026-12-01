"""Durable private agent memory. One API writer owns all transitions and reservations."""
import os;
import time;
import json;
import agents.worker as browser_worker;
import agents.linkedin as linkedin;
import agents.linkedin_pdf as linkedin_pdf;
import agents.provider as coaching_provider;
import secrets;
import from uuid { uuid4, UUID }
import from threading { Lock }
import from agents.local_model { InferenceCancellation, warm_for_queue as warm_overflow }
import from pathlib { Path }
import from jaclang.runtime.runtime { JacRuntime }
import from jaclang.server.session { Session }
import core.locks as locks;
import from agents.contracts { VERSION, STEPS, workflow_steps, MODEL_STEPS, EXTERNAL, TERMINAL, LOCAL_PROVIDERS, config, first_party_ai_only, model_access, model_status, digest, default_policy, validate_policy, validate_facts, context_facts, authorize, validate_contact }
import from agents.voice { voice_settings, voice_reservation, SECONDS }
import from agents.prep { catalog, problem, validate_session }
import from agents.stories { validate as validate_story, corrected as correct_story, missing as story_missing, TOPICS }
import from agents.security { seal, unseal }
import agents.notifications as push;
import from agents.contacts { parse_contacts }
import from agents.experience { REVIEWED, ATTENTION, ACTIVE, review_payload, review_summary, present }
import from agents.google { authorization_url, exchange, refreshed, SCOPES }
import from agents.tracing { capture_enabled, trace_data }
import from agents.browser_control { BROWSER_ERROR_MESSAGE, sanitize_browser_diagnostic }
import agents.interview as interview;
import agents.coaching as coaching;
import from jaclang.server.identity.app_tokens { token_create, token_peek, token_consume }


# Direct coaching runs inside a request and has no queue ticket. The account lock
# protects its registration and the model preference change.
glob _direct_coaching: dict[str, list[InferenceCancellation]] = {};

node AgentMemory { has facts: list[dict[str, any]] = [], policy: dict[str, any] = {}, revision: int = 0, admitted: bool = False, deleted: bool = False, model_selection: str = ""; }
node AgentRun {
    has kind: str, target_id: str, context: dict[str, any], created_at: float,
        key: str, status: str = "queued", index: int = 0, updated_at: float = 0.0,
        message: str = "Queued", requests: list[dict[str, any]] = [], artifacts: dict[str, any] = {},
        cost_cents: int = 0, lease: str = "", lease_until: float = 0.0, attempts: int = 0,
        policy_revision: int = 0, next_at: float = 0.0, projected: bool = False, ticket_hash: str = "",
        provider: str = "", subscription_calls: int = 0,
        trace_attempt: str = "", requested_model: str = "", stage_started_at: float = 0.0,
        approvals: dict[str, any] = {}, review: dict[str, any] = {}, dismissed: bool = False;
    has workflow_version: int = 1, upgrade_pending: bool = False, model_selection: str = "";
    has stopped_for_model_switch: bool = False;
}
node AgentTrace { has run_id: str, attempt: str, step: str, event: str, at: float, data: dict[str, any]; }
node AgentFeedback { has run_id: str, output_version: str, rating: str, note: str, at: float, snapshot: dict[str, any]; }
node AgentModelLog { has run_id: str, attempt_id: str, step: str, created_at: float, updated_at: float, data: dict[str, any]; }
node AgentTicket { has owner: str, run_id: str, state: str = "queued", due_at: float = 0.0; }
node AgentAction { has run_id: str, step: str, key: str, payload_hash: str, policy_revision: int, created_at: float, status: str = "intent", receipt: dict[str, any] = {}; }
node AgentUsage { has key: str, cents: int = 0, actions: int = 0; }
node AgentContact { has data: dict[str, any], created_at: float, followups: int = 0, next_at: float = 0.0, thread_id: str = ""; }
node AgentConnection {
    has provider: str, sealed: str, scopes: list[str], state: str = "connected", checkpoint: str = "", updated_at: float = 0.0, calendar_id: str = "", tracking: bool = False, generation: str = "";

    def tracks_mail(policy: dict[str, any]) -> bool {
        # Existing, unexpired read permissions continue to work until reconnected.
        legacy=policy.get("enabled",False) and policy.get("expires_at",0)>time.time() and "gmail_read" in policy.get("actions",[]);
        return self.provider=="google" and self.state=="connected" and SCOPES["read"] in self.scopes and (self.tracking or bool(legacy));
    }
}
node AgentInterview { has key: str, application_id: str, event: dict[str, any], updated_at: float, calendar_receipt: str = "", study_plan: list[dict[str, any]] = []; }
node AgentEvent { has key: str, data: dict[str, any], created_at: float; }
node PrepSession { has data: dict[str, any], created_at: float, updated_at: float, revision: int = 0, results: list[dict[str, any]] = [], feedback: list[dict[str, any]] = [], recordings: list[dict[str, any]] = []; }
node BehavioralStory { has title: str, source: dict[str, any], content: dict[str, any], created_at: float, updated_at: float, revision: int = 0, history: list[dict[str, any]] = []; }
node AgentPushDevice { has key: str, sealed: str; }
node AgentNotification {
    has key: str, run_id: str, state: str = "queued", receipt: str = "";
    has initialized: bool = False, deliveries: list[dict[str, any]] = [];
}
node AgentAdmission { has owner: str, created_at: float; }

def _agent_fresh() -> None {
    ctx=JacRuntime.get_context(); owner=str(ctx.user_root.id);ctx.mem.abort();ctx.set_user_root(owner);
}
def _agent_memory() -> AgentMemory {
    # Existing accounts are reads: discovery must not block admission on its write lock.
    values=[root -->][?:AgentMemory];
    if values { return values[0]; }
    with locks.account() {
        values=[root -->][?:AgentMemory];
        if values { return values[0]; }
        _agent_fresh();values=[root -->][?:AgentMemory];
        if values { return values[0]; }
        memory=root ++> AgentMemory(policy=default_policy());
        account=root.shared ++> AgentAdmission(owner=jid(root),created_at=time.time());
        JacRuntime.allow_root(account,UUID(jid(root.shared)),AccessLevel.READ); # jac:ignore[E1053]
        commit();return memory;
    }
}
def _agent_access() -> None {
    if _agent_memory().deleted { raise ValueError("This account has been deleted."); }
    if config()["invite_only"] and not _agent_memory().admitted { raise ValueError("An invitation is required for this beta."); }
}
def _agent_system(token: str) -> bool {
    expected=os.environ.get("STACK_AGENT_WORKER_TOKEN","");
    path=Path("storage/agents/worker-token");
    if not expected and path.exists() { expected=path.read_text().strip(); }
    return bool(expected) and secrets.compare_digest(expected,token) and jid(root)==jid(root.shared);
}
def _agent_owner(owner: str) -> None { JacRuntime.get_context().set_user_root(owner); }
def _owned_run(id: str) -> AgentRun | None {
    for r in [root -->][?:AgentRun] { if jid(r)==id { return r; } }
    return None;
}
def _steps(r: AgentRun) -> list[str] { return workflow_steps(r.kind, r.workflow_version); }

# Only explicit continuation changes an old run's workflow. Receipts keep their original step names.
def _pause_legacy(r: AgentRun, check_only: bool = False) -> bool {
    if r.status in TERMINAL { return False; }
    if r.kind=="application" {
        intents=[a for a in [root -->][?:AgentAction] if a.run_id==jid(r) and a.status=="intent"];
        status="uncertain" if intents else "cancelled";
        message="Application assistant retired. Reconcile the previously dispatched action." if intents else "Application assistant retired. Saved results remain available.";
        if r.status==status and r.message==message and not r.lease { return False; }
        if check_only { return True; }
        r.status=status;r.message=message;r.lease="";r.lease_until=0.0;r.next_at=0.0;r.review={};r.approvals={};r.requests=[];r.upgrade_pending=False;r.updated_at=time.time();
        for t in [root.shared -->][?:AgentTicket] { if t.run_id==jid(r) { t.state=status;t.due_at=0.0; } }
        return True;
    }
    if r.workflow_version != 1 or r.kind!="resume" { return False; }
    intents=[a for a in [root -->][?:AgentAction] if a.run_id==jid(r) and a.status=="intent"];
    status="uncertain" if intents else "blocked";
    if r.upgrade_pending and r.status==status { return False; }
    if check_only { return True; }
    r.upgrade_pending=True;r.status=status;r.lease="";r.lease_until=0.0;r.next_at=0.0;r.review={};r.approvals={};
    r.message="Reconcile the previously dispatched action before continuing after the update." if intents else "Stack was updated. Retry to prepare this task with the new resume review; nothing will be shared automatically.";
    r.updated_at=time.time();
    for t in [root.shared -->][?:AgentTicket] { if t.run_id==jid(r) { t.state=status;t.due_at=0.0; } }
    return True;
}
def _upgrade_legacy_runs() -> int {
    # Most bootstraps have nothing to migrate and need no catalog write turn.
    if not any(_pause_legacy(r,True) for r in [root -->][?:AgentRun]) { return 0; }
    changed=0;
    with locks.account() {
        for r in [root -->][?:AgentRun] { if _pause_legacy(r) { changed+=1; } }
        if changed { commit(); }
    }
    return changed;
}
def _continue_legacy(r: AgentRun) -> None {
    if r.workflow_version != 1 or r.kind!="resume" { return; }
    actions=[a for a in [root -->][?:AgentAction] if a.run_id==jid(r)];
    if any(a.status=="intent" for a in actions) { raise ValueError("Reconcile the dispatched action first."); }
    r.workflow_version=2;r.upgrade_pending=False;r.index=0;r.artifacts={};r.review={};r.approvals={};
    # The normal tailor blocker refreshes the current resume/source from the saved application.
    r.context={**r.context,"resume_format":""};
}

def _needs_attention(r: AgentRun) -> bool {
    return r.status in ATTENTION or r.status=="paused" or (r.status=="failed" and not r.dismissed);
}
"""Tailoring edits LaTeX: the user's upload or a built-in template they chose (resume_format is set by the app)."""
def _tailor_ready(context: dict[str, any]) -> bool {
    return context.get("resume_format","") in ["latex","builtin","records"];
}
def _run_view(r: AgentRun, detail: bool = False) -> dict[str, any] {
    steps=_steps(r);
    out={"id":jid(r),"kind":r.kind,"target_id":r.target_id,"status":r.status,"step":steps[min(r.index,len(steps)-1)],"message":r.message,"created_at":r.created_at,"updated_at":r.updated_at,"cost_cents":r.cost_cents,"provider":r.provider,"subscription_calls":r.subscription_calls,"dismissed":r.dismissed,"workflow_version":r.workflow_version,"upgrade_pending":r.upgrade_pending,
        **present(r.kind,r.status,r.index,steps,r.context,r.next_at)};
    out["attention"]=_needs_attention(r) or r.status=="paused";
    out["browser"]={"supported":r.kind in ["linkedin","autofill"],"available":r.index==0 and (r.kind=="linkedin" or (r.kind=="autofill" and r.status not in TERMINAL))};
    out["needs_resume_review"]=r.status=="needs_input" and out["step"]=="tailor" and not _tailor_ready(r.context);
    out["has_requests"]=len(r.requests)>0;
    if r.stopped_for_model_switch { out["stopped_for_model_switch"]=True; }
    out["retry_at"]=r.next_at if r.status=="queued" and r.attempts>0 else 0.0;
    if r.context.get("manual_scan") { out["scan"]={k:r.context.get(k,0) for k in ["since","until","scanned","imported","updated","to_review"]}; }
    if r.status=="review" { out["review"]=r.review; }
    if detail { out.update({"requests":r.requests,"artifacts":r.artifacts,"resume_id":r.context.get("resume_id",""),"resume_name":r.context.get("resume_name","")}); }
    if detail { out.update({"output_version":digest(r.artifacts),"feedback":[{"id":jid(f),"rating":f.rating,"note":f.note,"at":f.at,"output_version":f.output_version} for f in [root --> [?:AgentFeedback, run_id==jid(r), -at]][:50]]}); }
    return out;
}
def _agent_summary() -> dict[str, any] {
    m=_agent_memory();_upgrade_legacy_runs();
    ordered=[root --> [?:AgentRun, -created_at]];
    # Runs needing the user stay listed even when newer tasks push them past the recent window.
    shown=[r for r in ordered if _needs_attention(r)]+[r for r in ordered[:30] if not _needs_attention(r)];
    runs=[_run_view(r) for r in shown];
    attention=len([r for r in ordered if _needs_attention(r)]);
    return {"enabled":m.policy.get("enabled",False),"needs_input":attention,"attention":attention,"active":len([r for r in ordered if r.status in ACTIVE]),"runs":runs,"model_provider":model_status(jid(root),m.model_selection),"admitted":m.admitted or not config()["invite_only"],"expires_at":m.policy.get("expires_at",0)};
}
def:priv agent_admission() -> dict[str, any] {
    try { _agent_access();return {"admitted":True}; } except ValueError { return {"admitted":False}; }
}
def _active_model_runs() -> list[AgentRun] {
    return [r for r in [root -->][?:AgentRun] if r.status in ACTIVE and (
        r.kind in ["live", "linkedin"] or r.context.get("manual_scan")
        or any(step in MODEL_STEPS for step in _steps(r)[r.index:])
    )];
}
def:priv agent_settings() -> dict[str, any] {
    _agent_access();m=_agent_memory();
    choices = ["local"] if first_party_ai_only() else ["codex-cli", "local"];
    selection = "local" if first_party_ai_only() else m.model_selection;
    return {"account_id":jid(root),"active_model_tasks":len(_active_model_runs())+len(_direct_coaching.get(jid(root),[])),"model_selection":selection or ("local" if config()["provider"] in LOCAL_PROVIDERS else "codex-cli" if config()["provider"]=="codex-cli" else ""),"model_options":[{"selection":choice,**model_status(jid(root),choice)} for choice in choices],"facts":m.facts,"policy":m.policy,"revision":m.revision,"connections":[{"id":jid(c),"provider":c.provider,"state":c.state,"scopes":c.scopes,"tracking":c.tracks_mail(m.policy)} for c in [root -->][?:AgentConnection]],"web_url":config()["web_url"],"activity":_agent_summary()};
}
def:priv agent_save_model(selection: str, stop_tasks: bool = False) -> dict[str, any] {
    _agent_access();
    if first_party_ai_only() and selection != "local" { return {"error":"This deployment uses only Stack-hosted AI."}; }
    if selection not in ["codex-cli","local"] { return {"error":"Choose Codex CLI or Local model."}; }
    with locks.account() {
        _agent_fresh();m=_agent_memory();
        if selection != m.model_selection {
            active=_active_model_runs();coaching=_direct_coaching.get(jid(root),[]);
            if len(active)+len(coaching)>0 {
                if stop_tasks is not True {
                    return {"error":"Wait for your AI tasks to finish or stop them before changing models."};
                }
            }
            if any(r.kind=="linkedin" for r in active) {
                return {"error":"Stop the LinkedIn browser task in Tasks before changing models."};
            }
            if coaching {
                for request in coaching { request.stop(); }
                return {"error":"Practice coaching is stopping. Try changing models again in a moment."};
            }
            for r in active {
                r.status="cancelled";r.message="Stopped to change models.";r.stopped_for_model_switch=True;
                r.lease="";r.lease_until=0.0;r.updated_at=time.time();
            }
            ids={jid(r) for r in active};
            if ids {
                for ticket in [root.shared -->][?:AgentTicket] {
                    if ticket.run_id in ids { ticket.state="cancelled"; }
                }
            }
            m.model_selection=selection;commit();
        }
    }
    return agent_settings();
}

def:priv agent_save_facts(facts: list[dict[str, any]]) -> dict[str, any] {
    _agent_access();
    try { validated=validate_facts(facts); } except ValueError as e { return {"error":str(e)}; }
    with locks.account() {
        _agent_fresh();m=_agent_memory();keys=[f["key"] for f in validated];
        m.facts=[f for f in m.facts if f["key"] not in keys]+validated;m.revision+=1;commit();
    }
    return agent_settings();
}
def:priv agent_save_policy(policy: dict[str, any]) -> dict[str, any] {
    _agent_access();
    try { validated=validate_policy(policy); } except ValueError as e { return {"error":str(e)}; }
    with locks.account() { _agent_fresh();m=_agent_memory();m.policy=validated;m.revision+=1;commit(); }
    return agent_settings();
}
def:priv agent_activity() -> dict[str, any] { _agent_access();return _agent_summary(); }
def:priv agent_events() -> dict[str, any] { _agent_access();return {"events":[{"id":jid(e),**e.data} for e in [root --> [?:AgentEvent, -created_at]] if not e.data.get("dismissed")][:100],"interviews":[{"id":jid(i),"application_id":i.application_id,"study_plan":i.study_plan,**i.event} for i in [root -->][?:AgentInterview]]}; }
def:priv agent_run(id: str) -> dict[str, any] {
    r=_owned_run(id);
    if r is not None and r.kind=="linkedin" { return _run_view(r,True); }
    _agent_access();_upgrade_legacy_runs();r=_owned_run(id);return _run_view(r,True) if r is not None else {"error":"Run not found."};
}
def _trace(r: AgentRun, event: str, data: dict[str, any]) -> None {
    root ++> AgentTrace(run_id=jid(r),attempt=r.trace_attempt,step=_steps(r)[min(r.index,len(_steps(r))-1)],event=event,at=time.time(),data=trace_data(data));
}
def:pub agent_trace(token: str, id: str, owner: str, lease: str, event: str, data: dict[str, any]) -> dict[str, any] {
    if not _agent_system(token) { return {"error":"Worker authorization required."}; }
    if event not in ["model_request","model_response","model_validation","provider_fallback"] { return {"error":"Unsupported trace event."}; }
    with locks.account(owner) {
        _agent_fresh();
        try { r=_agent_leased(id,owner,lease);_agent_access(); }
        except ValueError as e { return {"error":str(e)}; }
        if not capture_enabled() { data={k:v for (k,v) in data.items() if k in ["provider","requested_model","reported_models","exit_code","valid","model_attempt"]}; }
        _trace(r,event,data);commit();return {"saved":True};
    }
}
def:priv agent_traces(id: str) -> dict[str, any] {
    _agent_access();
    if _owned_run(id) is None { return {"error":"Run not found."}; }
    return {"events":[{"id":jid(t),"attempt":t.attempt,"step":t.step,"event":t.event,"at":t.at,"data":t.data} for t in [root --> [?:AgentTrace, run_id==id, at]]]};
}
def:priv agent_feedback(id: str, output_version: str, rating: str, note: str) -> dict[str, any] {
    _agent_access();note=note.strip();
    if rating not in ["good","mixed","bad"] or not note or len(note)>4000 { return {"error":"Choose a rating and enter feedback (1-4,000 characters)."}; }
    note=str(trace_data({"note":note})["note"]);
    with locks.account() {
        _agent_fresh();r=_owned_run(id);
        if r is None { return {"error":"Run not found."}; }
        if not r.artifacts or digest(r.artifacts)!=output_version { return {"error":"The output changed. Refresh the task before leaving feedback."}; }
        existing=[f for f in [root -->][?:AgentFeedback] if f.run_id==id and f.output_version==output_version and f.rating==rating and f.note==note];
        if not existing {
            root ++> AgentFeedback(run_id=id,output_version=output_version,rating=rating,note=note,at=time.time(),snapshot=trace_data({"artifacts":r.artifacts,"provider":r.provider,"requested_model":r.requested_model,"attempt":r.trace_attempt}));
            commit();
        }
        return _run_view(r,True);
    }
}
def _agent_start(kind: str, target_id: str, context: dict[str, any], nonce: str = "", persist: bool = True) -> dict[str, any] {
    _agent_access();
    if kind not in STEPS { return {"error":"Unknown agent."}; }
    m=_agent_memory();context={**context,"facts":context_facts(m.facts,context),"prompt_version":VERSION};
    identity=nonce or ("once" if kind=="network" else context);
    legacy_key=digest([kind,target_id,identity]);key=digest([kind,target_id,identity,m.model_selection]);
    for old in [root -->][?:AgentRun] {
        if old.stopped_for_model_switch { continue; }
        if old.key==key or (old.key==legacy_key and old.model_selection==m.model_selection) { return _run_view(old,True); }
    }
    r=root ++> AgentRun(workflow_version=2,kind=kind,target_id=target_id,context=context,model_selection=m.model_selection,created_at=time.time(),updated_at=time.time(),key=key,policy_revision=m.revision);
    ticket=root.shared ++> AgentTicket(owner=jid(root),run_id=jid(r));
    JacRuntime.allow_root(ticket,UUID(jid(root.shared)),AccessLevel.WRITE); # jac:ignore[E1053]
    if persist { commit(); }
    return _run_view(r,True);
}
def:priv agent_cancel(id: str) -> dict[str, any] {
    selected=_owned_run(id);
    if selected is not None and selected.kind=="linkedin" {
        with locks.account() {
            _agent_fresh();linkedin_run=_owned_run(id) as AgentRun;
            linkedin_run.status="cancelled";linkedin_run.message="Cancelled";commit();out=_run_view(linkedin_run,True);
        }
        browser_worker.browser_call("control",{"owner":jid(root),"id":id,"action":"stop","linkedin":True});
        return out;
    }
    _agent_access();
    with locks.account() {
        _agent_fresh();r=_owned_run(id);
        if r is None { return {"error":"Run not found."}; }
        if r.status in TERMINAL { return _run_view(r,True); }
        # A dispatched side effect cannot be recalled; keep the uncertain receipt path.
        intents=[a for a in [root -->][?:AgentAction] if a.run_id==id and a.status=="intent"];
        r.status="uncertain" if intents else "cancelled";
        r.message="Cancellation requested; reconcile the dispatched action." if intents else "Cancelled";
        r.lease="";r.updated_at=time.time();commit();
        close_browser=r.kind in ["linkedin","autofill"];owner=jid(root);out=_run_view(r,True);
    }
    # Closing a remote browser must not hold up every account's database writer.
    if close_browser {
        try { browser_worker.browser_call("control",{"owner":owner,"id":id,"action":"stop"},2); }
        except Exception { out["message"]="Cancelled. The browser could not be reached; its session expires after one idle hour."; }
    }
    return out;
}
def _linkedin_execute(id: str) -> dict[str, any] {
    if os.environ.get("STACK_LINKEDIN_ENABLED", "1") != "1" { return {"error":"LinkedIn review is unavailable."}; }
    # Execute in the authenticated request; LinkedIn has no worker ticket or lease.
    with locks.account() {
        _agent_fresh();r=_owned_run(id) as AgentRun;
        owner=jid(root);context=r.context;selection=r.model_selection;
        capture=r.artifacts.get("linkedin_scan");
        r.status="running";r.message="Analyzing your profile";r.requests=[];r.updated_at=time.time();
        commit();
    }
    try {
        if capture is None {
            result=browser_worker.browser_call("linkedin_scan",{"owner":owner,"id":id,"context":context,"linkedin":True});
            if result.get("needs_input") or result.get("interrupted") or result.get("error") {
                with locks.account() {
                    _agent_fresh();r=_owned_run(id) as AgentRun;
                    r.status="failed" if result.get("error") else "paused" if result.get("interrupted") else "needs_input";
                    r.message=str(result.get("error",result.get("message","Browser paused")));r.requests=result.get("requests",[]);
                    r.updated_at=time.time();commit();return _run_view(r,True);
                }
            }
            capture=result["artifact"];
            with locks.account() {
                _agent_fresh();r=_owned_run(id) as AgentRun;
                r.artifacts["linkedin_scan"]=capture;r.index=1;commit();
            }
        }
        output=linkedin.review(capture,context,linkedin.model_config(selection))["artifact"];
        with locks.account() {
            _agent_fresh();r=_owned_run(id) as AgentRun;
            r.artifacts["linkedin_review"]=output;r.index=2;r.status="completed";r.message="Profile analysis complete";
            r.updated_at=time.time();commit();return _run_view(r,True);
        }
    } except Exception as exc {
        with locks.account() {
            _agent_fresh();r=_owned_run(id) as AgentRun;
            r.status="failed";r.message=str(exc);r.updated_at=time.time();commit();return _run_view(r,True);
        }
    }
}
# Parse the member's export once, then use the shared leased model worker.
def:priv linkedin_pdf_review(name: str = "", content: str = "", target_role: str = "") -> dict[str, any] {
    _agent_access();
    try { capture=linkedin_pdf.parse_encoded(name,content); }
    except ValueError as exc { return {"error":str(exc)}; }
    with locks.account() {
        _agent_fresh();m=_agent_memory();
        r=root ++> AgentRun(workflow_version=2,kind="linkedin_pdf",target_id="self",
            context={"target_role":str(target_role or "").strip()[:120],"file":capture["file"]},
            model_selection=m.model_selection,created_at=time.time(),updated_at=time.time(),
            key="linkedin_pdf:"+uuid4().hex,policy_revision=m.revision,artifacts={"linkedin_pdf":capture},
            index=1,status="queued",message="Queued for profile review");
        ticket=root.shared ++> AgentTicket(owner=jid(root),run_id=jid(r));
        JacRuntime.allow_root(ticket,UUID(jid(root.shared)),AccessLevel.WRITE); # jac:ignore[E1053]
        commit();return _run_view(r,True);
    }
}
def:priv agent_respond(id: str, values: list[dict[str, any]] = [], reuse: bool = True, target_role: str | None = None) -> dict[str, any] {
    r=_owned_run(id);
    if r is not None and r.kind=="linkedin" {
        if target_role is not None and target_role!="None" {
            with locks.account() {
                _agent_fresh();r=_owned_run(id) as AgentRun;
                r.context["target_role"]=target_role;commit();
            }
        }
        return _linkedin_execute(id);
    }
    _agent_access();
    try { validated=validate_facts(values); } except ValueError as e { return {"error":str(e)}; }
    with locks.account() {
        _agent_fresh();r=_owned_run(id);
        if r is None or r.status not in ["needs_input","blocked"] { return {"error":"This run is not waiting for input."}; }
        if r.kind=="application" { return {"error":"The application assistant has been retired."}; }
        _continue_legacy(r);
        if r.status=="completed" { commit();return _run_view(r,True); }
        m=_agent_memory();keys=[f["key"] for f in validated];
        if reuse { m.facts=[f for f in m.facts if f["key"] not in keys]+validated;m.revision+=1; }
        r.context["facts"]=[f for f in m.facts if f["key"] not in keys]+validated;
        r.context["fact_overrides"]=[] if reuse else validated;
        if validated and r.kind in ["resume","jobs"] { r.index=0;r.artifacts={}; }
        r.status="queued";r.message="Ready to resume";r.requests=[];r.attempts=0;r.updated_at=time.time();
        for t in [root.shared -->][?:AgentTicket] { if t.run_id==id { t.state="queued";t.due_at=0; } }
        commit();return _run_view(r,True);
    }
}
def _usage(key: str) -> AgentUsage {
    # Global quotas are service-owned, never owned by the first consuming account.
    _agent_owner(jid(root.shared));
    for u in [root.shared -->][?:AgentUsage] { if u.key==key { return u; } }
    u=root.shared ++> AgentUsage(key=key);return u;
}
def:pub agent_claim(token: str) -> dict[str, any] {
    if not _agent_system(token) { return {"error":"Worker authorization required."}; }
    with locks.sweep() {
        _agent_fresh();now=time.time();
        tickets=sorted([t for t in [root.shared -->][?:AgentTicket] if t.state in ["queued","running"] and t.due_at<=now],key=lambda (t: AgentTicket) { t.due_at; });
        # Start an overflow GPU worker when AI work piles up (#191). Returns at once.
        warm_overflow(len([t for t in tickets if t.state=="queued"]));
        for t in tickets {
            commit();_agent_owner(t.owner);r=_owned_run(t.run_id);
            if r is None { t.state="cancelled";continue; }
            if r.kind=="linkedin" { t.state="cancelled";commit();continue; }
            if _pause_legacy(r) { commit();continue; }
            if r.status in TERMINAL or r.status in ["needs_input","blocked","uncertain","review","paused"] { t.state=r.status;continue; }
            step=_steps(r)[r.index];
            if r.lease_until>now { continue; }
            if r.status=="running" {
                intents=[a for a in [root -->][?:AgentAction] if a.run_id==jid(r) and a.step==step and a.status=="intent"];
                if intents { r.status="uncertain";r.message="The action may have completed. Verify its receipt before continuing.";t.state="uncertain";continue; }
            }
            if r.attempts>=3 { r.status="failed";r.message="This step failed three times. Review the error before retrying.";t.state="failed";continue; }
            m=_agent_memory();overrides=r.context.get("fact_overrides",[]);override_keys=[f["key"] for f in overrides];
            current_facts=context_facts([f for f in m.facts if f["key"] not in override_keys]+overrides,r.context);
            if digest(r.context.get("facts",[]))!=digest(current_facts) and r.kind in ["resume","jobs"] {
                r.index=0;r.artifacts={};step=_steps(r)[0];
            }
            r.context["facts"]=current_facts;
            if step=="tailor" and not _tailor_ready(r.context) {
                r.status="needs_input";r.requests=[];r.updated_at=now;t.state="needs_input";
                r.message="Upload a resume before tailoring." if not r.context.get("resume_id") else "Review and confirm this resume's imported records or add its LaTeX before tailoring.";
                continue;
            }
            try {
                _agent_access();c=config(r.model_selection);
                if step in REVIEWED {
                    # Surface missing permissions before asking for review; agent_authorize rechecks at dispatch.
                    if step in EXTERNAL { authorize(m.policy,EXTERNAL[step],r.context.get("contact",{}).get("email","") if step=="send" else ""); }
                    reviewed=digest(review_payload(step,r.context,r.artifacts));
                    if r.approvals.get(step)!=reviewed {
                        r.status="review";r.review={**review_summary(step,r.context,r.artifacts),"hash":reviewed};
                        missing=_google_missing(step);
                        if missing { r.review["notes"]=r.review["notes"]+[missing];r.review["blocked"]=missing; }
                        r.message="Review before Stack continues: "+r.review["title"];r.updated_at=now;t.state="review";continue;
                    }
                }
                if step=="linkedin_scan" { model_access(c,t.owner); }
                if step in MODEL_STEPS {
                    model_access(c,t.owner);
                    r.provider=c["provider"];
                }
            } except ValueError as e { _agent_owner(t.owner);r.status="blocked";r.message=str(e);t.state="blocked";_trace(r,"blocked",{"message":str(e)});continue; }
            # A manual email page can include Gmail reads, an invite attachment and local inference.
            # Memory tailoring can screen, compose and verify in several model calls.
            lease_seconds=300 if r.context.get("manual_scan") else 900 if step=="tailor" else 600 if c.get("fallback_enabled") and c["provider"] in LOCAL_PROVIDERS else 180;
            r.status="running";r.lease=secrets.token_urlsafe(32);r.lease_until=now+lease_seconds;r.attempts+=1;r.updated_at=now;r.message="Working on "+step;t.state="running";
            r.trace_attempt=str(uuid4());r.requested_model=(c.get("coach_models",{}).get(c["provider"],"") if step=="coach" else "") or c["model"] or "provider default";r.stage_started_at=time.time();
            _trace(r,"stage_start",{"provider":c["provider"],"requested_model":r.requested_model,"attempt_number":r.attempts,"prompt_version":r.context.get("prompt_version"),"context":r.context if capture_enabled() else {"content_capture":False}});
            commit();return {"id":jid(r),"owner":t.owner,"lease":r.lease,"step":step,"context":r.context,"artifacts":r.artifacts,"provider_config_hash":digest(c),"model_selection":r.model_selection};
        }
        commit();return {"idle":True};
    }
}
def _agent_leased(id: str, owner: str, lease: str) -> AgentRun {
    _agent_owner(owner);r=_owned_run(id);
    if r is None or r.kind=="application" or not lease or r.lease!=lease or r.lease_until<time.time() or r.status!="running" { raise ValueError("Run lease expired or cancelled."); }
    _agent_access();
    return r;
}
def:pub agent_lease_active(token: str, id: str, owner: str, lease: str) -> dict[str, any] {
    if not _agent_system(token) { return {"error":"Worker authorization required."}; }
    with locks.account(owner) {
        _agent_fresh();
        try { _agent_leased(id,owner,lease);return {"active":True}; }
        except ValueError { return {"active":False}; }
    }
}
def:pub agent_model_log(token: str, id: str, owner: str, lease: str, record: dict[str, any]) -> dict[str, any] {
    if not _agent_system(token) { return {"error":"Worker authorization required."}; }
    with locks.account(owner) {
        _agent_fresh();
        try { r=_agent_leased(id,owner,lease); } except ValueError as e { return {"error":str(e)}; }
        step=_steps(r)[r.index];
        if (step not in MODEL_STEPS and step!="interview") or record.get("status") not in ["started","received","accepted","rejected","error","completed"] { return {"error":"Invalid model log."}; }
        attempt=str(record.get("attempt_id",""));
        if not attempt or len(attempt)>64 { return {"error":"Invalid model attempt."}; }
        # Only response diagnostics belong here: never worker tokens or request input.
        data={k:record[k] for k in ["provider","model","status","raw_response","response_format","error"] if k in record};
        previous=[n for n in [root -->][?:AgentModelLog] if n.run_id==id and n.attempt_id==attempt];
        if previous {
            n=previous[0];
            if n.step!=step { return {"error":"Model attempt belongs to another step."}; }
            n.data=data;n.updated_at=time.time();
        } else {
            root ++> AgentModelLog(run_id=id,attempt_id=attempt,step=step,created_at=time.time(),updated_at=time.time(),data=data);
        }
        if record.get("status")=="accepted" { r.provider=str(record.get("provider","")); }
        commit();return {"saved":True};
    }
}
def _model_log_view(n: AgentModelLog) -> dict[str, any] {
    return {"run_id":n.run_id,"attempt_id":n.attempt_id,"step":n.step,"created_at":n.created_at,"updated_at":n.updated_at,**n.data};
}
def:priv agent_model_logs(id: str) -> dict[str, any] {
    _agent_access();
    if _owned_run(id) is None { return {"error":"Task not found."}; }
    return {"attempts":[_model_log_view(n) for n in [root --> [?:AgentModelLog, created_at]] if n.run_id==id]};
}
def:pub agent_authorize(token: str, id: str, owner: str, lease: str, payload_hash: str) -> dict[str, any] {
    if not _agent_system(token) { return {"error":"Worker authorization required."}; }
    with locks.account(owner) {
        _agent_fresh();
        try {
            r=_agent_leased(id,owner,lease);step=_steps(r)[r.index];m=_agent_memory();
            if step not in EXTERNAL { return {"error":"This step has no external action."}; }
            if step in REVIEWED and (not r.approvals.get(step) or r.approvals.get(step)!=payload_hash) { raise ValueError("This action does not match what you approved. Review it again."); }
            action=EXTERNAL[step];destination=r.context.get("contact",{}).get("email","") if step=="send" else "";
            authorize(m.policy,action,destination);
            if step in ["send","calendar"] and not [c for c in [root -->][?:AgentConnection] if c.provider=="google" and c.state=="connected"] { raise ValueError("Google authorization was revoked or is unavailable."); }
            if step=="send" {
                contacts=[c for c in [root -->][?:AgentContact] if jid(c)==r.target_id];
                if not contacts or contacts[0].data.get("email")!=r.context.get("contact",{}).get("email") or not contacts[0].data.get("selected") or contacts[0].data.get("stopped") { raise ValueError("This contact is not selected or outreach has stopped."); }
            }
            key=digest([id,step]);
            for old in [root -->][?:AgentAction] { if old.key==key { return {"error":"This action was already dispatched; reconcile its receipt."}; } }
            commit();day=time.strftime("%Y-%m-%d",time.gmtime());gu=_usage("action:"+day+":"+action);uu=_usage("action:"+day+":"+action+":"+owner);
            cap=config()["action_daily_limits"].get(action,0);
            if not cap or gu.actions>=cap or uu.actions>=m.policy["daily_limits"].get(action,0) { raise ValueError("Set an available operator and user daily limit for this action."); }
            gu.actions+=1;uu.actions+=1;commit();
            _agent_owner(owner);
            a=root ++> AgentAction(run_id=id,step=step,key=key,payload_hash=payload_hash,policy_revision=m.revision,created_at=time.time());
            r.policy_revision=m.revision;commit();return {"authorized":True,"action_id":jid(a),"policy_revision":m.revision};
        } except ValueError as e { return {"error":str(e)}; }
    }
}
def _agent_complete(token: str, id: str, owner: str, lease: str, result: dict[str, any]) -> dict[str, any] {
    if not _agent_system(token) { return {"error":"Worker authorization required."}; }
    with locks.account(owner) {
        _agent_fresh();
        try { r=_agent_leased(id,owner,lease); } except ValueError as e { return {"error":str(e)}; }
        step=_steps(r)[r.index];
        if step=="story" and not result.get("error") and not result.get("needs_input") and not result.get("blocked") {
            stories=[s for s in [root -->][?:BehavioralStory] if jid(s)==r.target_id];
            if not stories or stories[0].revision!=r.context.get("story_revision") {
                result={"blocked":True,"message":"The story changed or was deleted. Your corrections are preserved; generate a new draft if needed."};
            } else {
                try { result={**result,"artifact":validate_story(result.get("artifact",{}),stories[0].source)}; }
                except ValueError as e { result={"blocked":True,"message":str(e)}; }
            }
        }
        traced_result=result if capture_enabled() else {"error":result.get("error",""),"message":result.get("message","")};
        diagnostic=sanitize_browser_diagnostic(result.get("browser_diagnostic"));
        if result.get("error") and "browser_diagnostic" in result {
            # Retain operational evidence even with content capture disabled.
            # Never retain raw exception text or extra adapter fields here.
            traced_result={"error":BROWSER_ERROR_MESSAGE};
            if diagnostic and diagnostic["operation"]==step { traced_result["browser_diagnostic"]=diagnostic; }
        }
        _trace(r,"stage_end",{"outcome":"error" if result.get("error") else "needs_input" if result.get("needs_input") else "result_received","duration_ms":max(0,int((time.time()-r.stage_started_at)*1000)) if r.stage_started_at else 0,"result":traced_result});
        r.lease="";r.lease_until=0;r.updated_at=time.time();
        intents=[a for a in [root -->][?:AgentAction] if a.run_id==id and a.step==step and a.status=="intent"];
        if result.get("interrupted") {
            r.status="uncertain" if intents else "cancelled" if result.get("control",{}).get("mode") in ["stopping","stopped"] else "paused";
            r.message="Browser activity paused." if r.status=="paused" else "Browser task stopped.";
        } elif result.get("error") {
            r.status="uncertain" if intents else "queued";r.message=str(result["error"])[:1000];r.next_at=time.time()+min(300.0,15.0*(2**r.attempts));
        } elif result.get("blocked") {
            r.status="uncertain" if intents else "blocked";r.requests=[];r.message=str(result.get("message","This step could not complete. Retry when ready."))[:1000];
        } elif result.get("needs_input") {
            r.status="needs_input";r.requests=result.get("requests",[]);r.message=str(result.get("message","Your input is needed."))[:1000];
            if step=="browser_autofill" { r.artifacts[step]=result.get("artifact",{}); }
            # A dispatched action still needs reconciliation.
            if intents { r.status="uncertain";r.message="An action was dispatched; reconcile it before resuming."; }
        } else {
            artifact=result.get("artifact",{});
            if step in ["send","calendar"] and not artifact.get("receipt") {
                r.status="uncertain";r.message="No confirmation receipt was returned.";
            } else {
                if step=="approve_resume" {
                    # The approved, rebuilt resume replaces the proposal wherever the tailored PDF is used.
                    r.artifacts["tailor"]={**r.artifacts.get("tailor",{}),**artifact.get("tailor",{})};
                    artifact={k:v for (k,v) in artifact.items() if k!="tailor"};
                }
                if step in interview.STEPS {
                    sessions=[p for p in [root -->][?:PrepSession] if jid(p)==r.target_id and p.data.get("mode")=="interview"];
                    try {
                        if not sessions { raise ValueError("Interview session not found."); }
                        # A worker result is untrusted: re-check structured coaching before storing it.
                        artifact=coaching.stored(artifact);
                        p=sessions[0];p.data=interview.apply(p.data,p.revision,step,artifact,r.context);p.updated_at=time.time();
                        # Final coaching requested while this answer was being coached starts now (#133).
                        if step=="interview_turn" and p.data.get("final_after") and p.data["status"]=="finished" and not p.data.get("pending") {
                            attempt=int(p.data.get("model_attempt",0))+1;
                            final=_agent_start("interview_coach",jid(p),interview.context(p.data,p.revision,True),str(p.revision)+":"+str(attempt),False);
                            p.data={**p.data,"pending":final.get("id",""),"model_attempt":attempt,"final_after":False};
                        }
                    } except ValueError as exc { r.status="needs_input";r.message=str(exc);commit();return _run_view(r,True); }
                }
                if step=="coach" {
                    sessions=[p for p in [root -->][?:PrepSession] if jid(p)==r.target_id];
                    if not sessions or sessions[0].revision!=r.context.get("session_revision",0) { r.status="needs_input";r.message="Practice changed while coaching was running. Request coaching again for your saved answer.";commit();return _run_view(r,True); }
                    # A worker result is untrusted: re-check structured coaching before storing it.
                    try { artifact=coaching.stored(artifact); }
                    except ValueError as exc { r.status="needs_input";r.message=str(exc);commit();return _run_view(r,True); }
                }
                r.artifacts[step]=artifact;
                for a in intents { a.status="confirmed";a.receipt=artifact; }
                r.index+=1;r.attempts=0;r.status="completed" if r.index>=len(_steps(r)) else "queued";r.message="Completed" if r.status=="completed" else "Ready for next step";
                if step=="coach" {
                    for p in [root -->][?:PrepSession] { if jid(p)==r.target_id { p.feedback=p.feedback+[{"at":time.time(),"revision":r.context.get("session_revision",0),"run_id":jid(r),"output_version":digest(r.artifacts),"data":artifact}]; } }
                }
                if step=="story" {
                    s=stories[0];s.history=s.history+[{"revision":s.revision,"content":s.content,"at":time.time(),"kind":"generation","run_id":jid(r)}];
                    s.content=artifact;s.revision+=1;s.updated_at=time.time();
                }
                if step=="execute" {
                    for p in [root -->][?:PrepSession] { if jid(p)==r.target_id { p.results=p.results+[{"at":time.time(),"revision":r.context.get("session_revision",0),"data":artifact}]; } }
                }
            }
        }
        for t in [root.shared -->][?:AgentTicket] { if t.run_id==id { t.state=r.status;t.due_at=r.next_at; } }
        return _run_view(r,True);
    }
}
def:priv agent_reconcile(id: str, outcome: str, evidence: str) -> dict[str, any] {
    _agent_access();
    if outcome not in ["confirmed","not_sent"] or len(evidence.strip())<10 { return {"error":"Provide the confirmation or evidence that nothing was sent."}; }
    with locks.account() {
        _agent_fresh();r=_owned_run(id);
        if r is None or r.status!="uncertain" { return {"error":"This run does not need reconciliation."}; }
        step=_steps(r)[r.index];
        for a in [root -->][?:AgentAction] {
            if a.run_id==id and a.step==step and a.status=="intent" {
                a.status=outcome;a.receipt={"user_confirmed":True,"evidence":evidence};
                if outcome=="not_sent" { a.key=a.key+":"+jid(a); }
            }
        }
        if outcome=="confirmed" { r.artifacts[step]={"receipt":evidence,"user_confirmed":True};r.index+=1; }
        r.status="completed" if r.index>=len(_steps(r)) else "queued";r.message="Reconciled by you";r.attempts=0;
        _pause_legacy(r);
        for t in [root.shared -->][?:AgentTicket] { if t.run_id==id { t.state=r.status;t.due_at=0; } }
        commit();return _run_view(r,True);
    }
}
"""Why a Google step cannot be dispatched right now, or "" when it can."""
def _google_missing(step: str) -> str {
    if step not in ["send","calendar"] { return ""; }
    scope=str(SCOPES["send" if step=="send" else "calendar"]);
    if [c for c in [root -->][?:AgentConnection] if c.provider=="google" and c.state=="connected" and scope in c.scopes] { return ""; }
    if step=="send" { return "Gmail sending is not connected. Connect it in your email settings to send from Stack, or copy this draft into your own email and cancel the task."; }
    return "Google Calendar is not connected. Connect it in your email settings, or add the event yourself and cancel the task.";
}
def:priv agent_approve(id: str, step: str, review_hash: str, edits: dict[str, any] | None = None) -> dict[str, any] {
    _agent_access();
    with locks.account() {
        _agent_fresh();r=_owned_run(id);
        if r is None or r.status!="review" { return {"error":"This task is not waiting for your review."}; }
        if r.kind=="application" { return {"error":"The application assistant has been retired."}; }
        # The approval covers exactly the version the user saw; a newer version needs a new look.
        if r.review.get("step")!=step or r.review.get("hash")!=review_hash or _steps(r)[r.index]!=step { return {"error":"This review changed. Look it over again before approving."}; }
        # Approving something Stack cannot deliver would only fail later; keep the review and say why.
        missing=_google_missing(step);
        if missing { return {"error":missing}; }
        # Omitted optional arguments can arrive as the text "None"; only a non-empty object is an edit.
        if isinstance(edits,dict) and len(edits)>0 and step=="approve_resume" {
            ids=[c["id"] for c in r.artifacts.get("tailor",{}).get("changes",[])];
            rejected=edits.get("rejected",[]);
            if not isinstance(rejected,list) or any(str(x) not in ids for x in rejected) { return {"error":"Choose changes from this review."}; }
            r.artifacts["tailor"]={**r.artifacts.get("tailor",{}),"rejected":sorted({str(x) for x in rejected})};
        } elif isinstance(edits,dict) and len(edits)>0 {
            if step!="send" { return {"error":"Only email subject and body can be edited here."}; }
            subject=str(edits.get("subject","")).strip();body=str(edits.get("body","")).strip();
            if not subject or not body or len(subject)>200 or len(body)>10000 or "\n" in subject or "\r" in subject { return {"error":"Enter a one-line subject under 200 characters and a message under 10,000 characters."}; }
            r.artifacts["draft"]={**r.artifacts.get("draft",{}),"subject":subject,"body":body,"edited_by_user":True};
        }
        r.approvals[step]=digest(review_payload(step,r.context,r.artifacts));
        r.review={};r.status="queued";r.message="Approved by you. Continuing.";r.attempts=0;r.next_at=0.0;r.updated_at=time.time();
        for t in [root.shared -->][?:AgentTicket] { if t.run_id==id { t.state="queued";t.due_at=0; } }
        commit();return _run_view(r,True);
    }
}
def:priv agent_retry(id: str) -> dict[str, any] {
    r=_owned_run(id);
    if r is not None and r.kind=="linkedin" {
        return _linkedin_execute(id);
    }
    _agent_access();
    with locks.account() {
        _agent_fresh();r=_owned_run(id);
        if r is None { return {"error":"Run not found."}; }
        if r.kind=="application" { return {"error":"The application assistant has been retired."}; }
        if r.status=="cancelled" and r.stopped_for_model_switch and r.kind in interview.STEPS {
            sessions=[p for p in [root -->][?:PrepSession] if jid(p)==r.target_id and p.data.get("mode")=="interview"];
            if not sessions { return {"error":"Interview session not found."}; }
            p=sessions[0];
            if p.data.get("pending")!=id or p.revision!=r.context.get("session_revision") {
                return {"error":"This interview changed. Reopen it to continue with your saved answers."};
            }
            run=_agent_start(r.kind,r.target_id,r.context,"model-switch:"+id,False);
            p.data={**p.data,"pending":run["id"],"model_attempt":int(p.data.get("model_attempt",0))+1};
            p.updated_at=time.time();commit();return run;
        }
        # Uncertain runs must be reconciled; completed or cancelled work is never replayed.
        stale_pdf = r.kind=="linkedin_pdf" and r.status=="running" and r.lease_until<time.time() and r.updated_at<time.time()-300;
        if (r.status not in ["failed","blocked"] and not stale_pdf) or r.kind=="live" { return {"error":"Only a failed or paused task can be retried."}; }
        if [a for a in [root -->][?:AgentAction] if a.run_id==id and a.status=="intent"] { return {"error":"An action may have been dispatched. Reconcile it first."}; }
        _continue_legacy(r);
        if r.status=="completed" { commit();return _run_view(r,True); }
        r.status="queued";r.message="Retry requested";r.attempts=0;r.next_at=0.0;r.dismissed=False;r.lease="";r.updated_at=time.time();
        tickets=[t for t in [root.shared -->][?:AgentTicket] if t.run_id==id];
        for t in tickets { t.state="queued";t.due_at=0; }
        if not tickets and r.kind=="linkedin_pdf" {
            ticket=root.shared ++> AgentTicket(owner=jid(root),run_id=id);
            JacRuntime.allow_root(ticket,UUID(jid(root.shared)),AccessLevel.WRITE); # jac:ignore[E1053]
        }
        commit();return _run_view(r,True);
    }
}
def:priv agent_dismiss(id: str) -> dict[str, any] {
    _agent_access();
    with locks.account() {
        _agent_fresh();r=_owned_run(id);
        if r is None { return {"error":"Run not found."}; }
        if r.status not in TERMINAL { return {"error":"Cancel or finish this task before dismissing it."}; }
        r.dismissed=True;commit();return _run_view(r,True);
    }
}
def:priv agent_contacts() -> dict[str, any] { _agent_access();return {"contacts":[{"id":jid(c),**c.data,"followups":c.followups,"next_at":c.next_at} for c in [root -->][?:AgentContact]]}; }
def:priv agent_save_contact(data: dict[str, any], id: str = "") -> dict[str, any] {
    _agent_access();
    try { validated=validate_contact(data); } except ValueError as e { return {"error":str(e)}; }
    with locks.account() {
        _agent_fresh();
        if id {
            items=[c for c in [root -->][?:AgentContact] if jid(c)==id];
            if not items { return {"error":"Contact not found."}; }
            validated["stopped"]=items[0].data.get("stopped",False);items[0].data=validated;saved_contact=items[0];
        } else { saved_contact=root ++> AgentContact(data=validated,created_at=time.time()); }
        # Saving or selecting a contact never contacts them; outreach starts only from an explicit request.
        commit();return agent_contacts();
    }
}
def:priv agent_stop_contact(id: str) -> dict[str, any] {
    _agent_access();
    with locks.account() {
        _agent_fresh();
        for c in [root -->][?:AgentContact] { if jid(c)==id { c.data["stopped"]=True;c.next_at=0;commit();return agent_contacts(); } }
    }
    return {"error":"Contact not found."};
}
def:priv prep_catalog() -> dict[str, any] { _agent_access();return {"problems":catalog()}; }
def:priv prep_sessions() -> dict[str, any] {
    _agent_access();
    sessions=[p for p in [root --> [?:PrepSession, -updated_at]] if p.data.get("mode") not in ["interview","library"]];
    return {"sessions":[{"id":jid(p),"data":p.data,"revision":p.revision,"updated_at":p.updated_at} for p in sessions[:50]]};
}
def:priv prep_create(problem_id: str, language: str = "", application_id: str = "") -> dict[str, any] {
    _agent_access();
    try { spec=problem(problem_id);data=validate_session({"problem_id":problem_id,"language":language,"code":spec.get("starter",{}).get(language,"")}); }
    except ValueError as e { return {"error":str(e)}; }
    data["application_id"]=application_id;
    p=root ++> PrepSession(data=data,created_at=time.time(),updated_at=time.time());commit();return {"id":jid(p),"data":p.data,"revision":p.revision,"results":[],"feedback":[]};
}
def:priv prep_get(id: str) -> dict[str, any] {
    _agent_access();
    for p in [root -->][?:PrepSession] { if jid(p)==id { return {"id":jid(p),"data":p.data,"revision":p.revision,"results":p.results,"feedback":p.feedback,"recordings":p.recordings}; } }
    return {"error":"Practice session not found."};
}
# Coaching consumes the submitted snapshot directly. Draft/session writes are separate.
def:priv prep_coach(id: str, data: dict[str, any]) -> dict[str, any] {
    _agent_access();
    try { snapshot=validate_session(data); }
    except ValueError as exc { return {"error":str(exc)}; }
    if not snapshot["answer"].strip() { return {"error":"Type or transcribe your answer first."}; }
    sessions=[p for p in [root -->][?:PrepSession] if jid(p)==id and p.data.get("mode")!="interview"];
    if not sessions { return {"error":"Practice session not found."}; }
    p=sessions[0];snapshot["application_id"]=p.data.get("application_id","");revision=p.revision;
    owner=jid(root);cancellation=InferenceCancellation(gate=Lock());
    with locks.account(owner) {
        _agent_fresh();c=config(_agent_memory().model_selection);
        _direct_coaching.setdefault(owner,[]).append(cancellation);
    }
    try {
        model_access(c,owner);
        if c["provider"] not in LOCAL_PROVIDERS { raise ValueError("Practice coaching requires the configured local model."); }
        question=problem(snapshot["problem_id"]);workflow=snapshot["canvas"].get("stack_prep_workflow_v1",{});
        question={**question,"prompt":workflow.get("prompt",question["prompt"])};
        result=coaching_provider.generate("coach",{"session":{"answer":snapshot["answer"]},"problem":question},c,cancellation=cancellation);
        cancellation.check();
    } except Exception as exc { return {"error":str(exc)}; }
    finally {
        with locks.account(owner) {
            requests=_direct_coaching[owner];requests.remove(cancellation);
            if not requests { _direct_coaching.pop(owner); }
        }
    }
    return {"id":id,"data":snapshot,"revision":revision,"feedback":result["artifact"]};
}

# Persist one answer/feedback pair atomically; never replace newer session edits.
def:priv prep_save_coaching(id: str, submission: dict[str, any]) -> dict[str, any] {
    _agent_access();
    try {
        snapshot=validate_session(submission["data"]);feedback=submission["feedback"];key=str(submission["key"]);
        if not key or len(key)>100 or not isinstance(feedback,dict) or len(json.dumps(feedback))>50000 { raise ValueError("Invalid coaching result."); }
    } except (ValueError,KeyError) as exc { return {"error":str(exc)}; }
    with locks.account() {
        _agent_fresh();
        for p in [root -->][?:PrepSession] {
            if jid(p)==id and p.data.get("mode")!="interview" {
                snapshot["application_id"]=p.data.get("application_id","");
                for f in p.feedback {
                    if f.get("submission_id")==key {
                        if f["session"]!=snapshot or f["data"]!=feedback { return {"error":"This coaching result was already saved with different content."}; }
                        return prep_get(id);
                    }
                }
                if p.revision==submission.get("revision") { p.data=snapshot;p.revision+=1; }
                p.feedback=p.feedback+[{"at":time.time(),"revision":p.revision,"submission_id":key,"session":snapshot,"answer":snapshot["answer"],"data":feedback}];p.updated_at=time.time();commit();return prep_get(id);
            }
        }
    }
    return {"error":"Practice session not found."};
}

def:priv prep_save(id: str, revision: int, data: dict[str, any]) -> dict[str, any] {
    _agent_access();
    try { validated=validate_session(data); } except ValueError as e { return {"error":str(e)}; }
    with locks.account() {
        _agent_fresh();
        for p in [root -->][?:PrepSession] {
            if jid(p)==id {
                if p.data.get("mode")=="interview" { return {"error":"Use interview controls to preserve the conversation."}; }
                if p.data.get("mode")=="library" { return {"error":"Practice library answers are saved as attempts. Record a new attempt instead."}; }
                if p.revision!=revision { return {"error":"This session changed on another device. Reload before saving."}; }
                validated["application_id"]=p.data.get("application_id","");p.data=validated;p.revision+=1;p.updated_at=time.time();commit();return prep_get(id);
            }
        }
    }
    return {"error":"Practice session not found."};
}

def:pub agent_invite(token: str) -> dict[str, any] {
    if not _agent_system(token) { return {"error":"Operator authorization required."}; }
    return {"invite":token_create("stack-beta",subject="operator",ttl_seconds=604800,payload={"admitted":True})};
}
def:priv agent_accept_invite(invite: str) -> dict[str, any] {
    with locks.account() {
        _agent_fresh();if _agent_memory().deleted { return {"error":"This account was deleted."}; }
        # The read-tier retry must happen before this one-time token is consumed.
        session=JacRuntime.get_context().mem;
        if isinstance(session,Session) { session.ensure_writable_txn(); }
        accepted=token_consume("stack-beta",invite);
        if accepted is None { return {"error":"Invitation is invalid, expired, or already used."}; }
        _agent_memory().admitted=True;commit();return {"admitted":True};
    }
}
def _google_start(capabilities: list[str], native: bool) -> dict[str, any] {
    _agent_access();verifier=secrets.token_urlsafe(48);
    try {
        encrypted=seal({"verifier":verifier});
        state=token_create("stack-google",subject=jid(root),ttl_seconds=600,payload={"owner":jid(root),"sealed":encrypted,"native":native,"capabilities":capabilities});
        if native { state="native."+state; }
        return {"url":authorization_url(state,verifier,capabilities)};
    } except ValueError as e { return {"error":str(e)}; }
}

def:priv agent_google_start(capabilities: list[str]) -> dict[str, any] {
    return _google_start(capabilities,False);
}

def:priv agent_google_start_native(capabilities: list[str]) -> dict[str, any] {
    return _google_start(capabilities,True);
}
def:priv agent_google_finish(state: str, code: str) -> dict[str, any] {
    _agent_access();
    native=state.startswith("native.");state=state.removeprefix("native.");
    pending=token_peek("stack-google",state);
    if pending is None or pending["payload"]["owner"]!=jid(root) or pending["payload"].get("native",False)!=native { return {"error":"Google connection belongs to another account or has expired."}; }
    with locks.account() {
        _agent_fresh();_agent_access();items=[root -->][?:AgentConnection];
        # Refresh first: aborting after this boundary would reopen the read-only tier.
        # Any retry must happen before consuming state or exchanging Google's one-time code.
        session=JacRuntime.get_context().mem;
        if isinstance(session,Session) { session.ensure_writable_txn(); }
        consumed=token_consume("stack-google",state);
        if consumed is None { return {"error":"This authorization was already used."}; }
        try { tokens=exchange(code,str(unseal(str(consumed["payload"]["sealed"]))["verifier"]));encrypted=seal(tokens); }
        except Exception { return {"error":"Google authorization failed. Start a new connection."}; }
        capabilities=consumed["payload"].get("capabilities",[]);scopes=str(tokens.get("scope","")).split();
        if any(SCOPES[cap] not in scopes for cap in capabilities) { return {"error":"Google did not grant the requested access. Connect again and allow access to continue."}; }
        tracking="read" in capabilities;
        for old in items { if old.provider=="google" { old.sealed=encrypted;old.scopes=scopes;old.state="connected";old.tracking=old.tracking or tracking;old.updated_at=time.time();old.generation=str(uuid4());commit();return agent_settings(); } }
        root ++> AgentConnection(provider="google",sealed=encrypted,scopes=scopes,tracking=tracking,generation=str(uuid4()),updated_at=time.time());commit();
    }
    return agent_settings();
}
def:priv agent_disconnect(id: str) -> dict[str, any] {
    _agent_access();
    with locks.account() {
        _agent_fresh();
        for c in [root -->][?:AgentConnection] {
            if jid(c)==id { c.state="revoked";c.sealed="";c.checkpoint="";c.tracking=False;commit();return agent_settings(); }
        }
    }
    return {"error":"Connection not found."};
}
def:pub agent_worker_connection(token: str, id: str, owner: str, lease: str) -> dict[str, any] {
    if not _agent_system(token) { return {"error":"Worker authorization required."}; }
    with locks.account(owner) {
        _agent_fresh();
        try {
            r=_agent_leased(id,owner,lease);step=_steps(r)[r.index];
            if step not in ["send","sync","calendar"] { return {"error":"This step cannot access Google."}; }
            for c in [root -->][?:AgentConnection] {
                scope=str(SCOPES["read" if step=="sync" else ("calendar" if step=="calendar" else "send")]);
                if c.provider=="google" and c.state=="connected" and scope in c.scopes {
                    if step=="sync" {
                        if not c.tracks_mail(_agent_memory().policy) { return {"error":"Connect Gmail to turn on application tracking."}; }
                        if r.context.get("manual_scan") and (r.context.get("connection_id")!=jid(c) or r.context.get("connection_generation")!=c.generation) { return {"error":"Gmail changed during this scan. Start a new scan."}; }
                    } else { authorize(_agent_memory().policy,"calendar_write" if step=="calendar" else "send_email"); }
                    tokens=refreshed(unseal(c.sealed));c.sealed=seal(tokens);c.updated_at=time.time();commit();
                    return {"tokens":{"access_token":tokens["access_token"],"expires_at":tokens.get("expires_at",0)},"checkpoint":json.loads(c.checkpoint) if c.checkpoint else {},"calendar_id":c.calendar_id};
                }
            }
            return {"error":"Connect Google with the required email permission."};
        } except ValueError as e { return {"error":str(e)}; }
    }
}
def:priv agent_export() -> dict[str, any] {
    _agent_access();return {"settings":agent_settings(),"model_logs":[_model_log_view(n) for n in [root -->][?:AgentModelLog]],"runs":[{**_run_view(r,True),"trace":agent_traces(jid(r))["events"]} for r in [root -->][?:AgentRun]],"feedback":[{"run_id":f.run_id,"output_version":f.output_version,"rating":f.rating,"note":f.note,"at":f.at,"snapshot":f.snapshot} for f in [root -->][?:AgentFeedback]],"contacts":agent_contacts(),"sessions":[prep_get(jid(p)) for p in [root -->][?:PrepSession]],"events":[e.data for e in [root -->][?:AgentEvent]]};
}


def:priv agent_import_contacts(content: str) -> dict[str, any] {
    _agent_access();
    try { values=parse_contacts(content); } except ValueError as e { return {"error":str(e)}; }
    with locks.account() {
        _agent_fresh();known=[c.data.get("email") for c in [root -->][?:AgentContact]];
        for data in values {
            if data.get("email") and data["email"] in known { continue; }
            root ++> AgentContact(data=data,created_at=time.time());known.append(data.get("email"));
        }
        commit();return agent_contacts();
    }
}


def:priv agent_register_push(device_token: str) -> dict[str, any] {
    _agent_access();
    if not device_token.startswith("ExponentPushToken[") and not device_token.startswith("ExpoPushToken[") { return {"error":"Unsupported push token."}; }
    if len(device_token)>200 { return {"error":"Invalid push token."}; }
    try { encrypted=seal({"token":device_token}); } except ValueError as e { return {"error":str(e)}; }
    with locks.account() {
        _agent_fresh();key=digest(device_token);
        for d in [root -->][?:AgentPushDevice] { if d.key==key { return {"registered":True}; } }
        root ++> AgentPushDevice(key=key,sealed=encrypted);commit();return {"registered":True};
    }
}
def:priv agent_remove_push(device_token: str) -> dict[str, any] {
    with locks.account() {
        _agent_fresh();key=digest(device_token);
        for d in [root -->][?:AgentPushDevice] { if d.key==key { del d; } }
        commit();return {"removed":True};
    }
}
def _notification_refresh(n: AgentNotification, now: float) -> None {
    if n.state=="cancelled" { return; }
    if not n.initialized {
        if n.state=="queued" {
            n.deliveries=[push.new_delivery(device_node.key) for device_node in [root -->][?:AgentPushDevice]];
        } elif n.state=="sent" and n.receipt {
            # Legacy send tickets had no durable device mapping. Poll them, but
            # never use their position to retire a current registered device.
            n.deliveries=[];
            for ticket in n.receipt.split(",") {
                d=push.new_delivery("legacy:"+str(len(n.deliveries)));
                d.update(state="accepted",ticket=ticket,accepted_at=now,due_at=now);
                n.deliveries.append(d);
            }
        } else {
            if n.state=="dispatched" or n.state=="sent" { n.state="uncertain"; }
            n.initialized=True;return;
        }
        n.initialized=True;
    }
    if n.deliveries {
        n.deliveries=push.recover(n.deliveries,now);n.state=push.status(n.deliveries);
    } elif n.state=="queued" { n.state="no_devices"; }
}

def _notification_owned(id: str) -> AgentNotification | None {
    for n in [root -->][?:AgentNotification] { if jid(n)==id { return n; } }
    return None;
}

def _notification_view(n: AgentNotification) -> dict[str, any] {
    return {"id":jid(n),"run_id":n.run_id,"state":n.state,
        "devices":[{k:d[k] for k in ["state","attempts","receipt_attempts","ticket","error"]} for d in n.deliveries]};
}

def:priv agent_notification_status(id: str = "") -> dict[str, any] {
    _agent_access();
    if not id { return {"notifications":[_notification_view(n) for n in [root -->][?:AgentNotification]]}; }
    n=_notification_owned(id);
    if n is None { return {"error":"Notification not found."}; }
    return _notification_view(n);
}

def:pub agent_notification_claim(token: str) -> dict[str, any] {
    if not _agent_system(token) { return {"error":"Worker authorization required."}; }
    with locks.sweep() {
        _agent_fresh();owners=[a.owner for a in [root.shared -->][?:AgentAdmission]];now=time.time();
        for owner in owners {
            _agent_owner(owner);
            for n in [root -->][?:AgentNotification] {
                _notification_refresh(n,now);
                if n.state=="cancelled" { continue; }
                for index in range(len(n.deliveries)) {
                    d=dict(n.deliveries[index]);
                    if d["state"] not in ["queued","accepted"] or d["lease"] or d["due_at"]>now { continue; }
                    phase="receipt" if d["state"]=="accepted" else "send";device="";
                    if phase=="send" {
                        devices=[v for v in [root -->][?:AgentPushDevice] if v.key==d["key"]];
                        if not devices { d.update(state="failed",error="DeviceRemoved");n.deliveries[index]=d;continue; }
                        try { device=unseal(devices[0].sealed)["token"]; }
                        except ValueError { d.update(state="failed",error="DeviceLocked");n.deliveries[index]=d;continue; }
                        d["state"]="claimed";
                    } else { d["receipt_attempts"]+=1; }
                    d.update(lease=secrets.token_urlsafe(24),lease_until=now+push.LEASE_SECONDS);
                    n.deliveries[index]=d;n.state=push.status(n.deliveries);commit();
                    return {"owner":owner,"id":jid(n),"run_id":n.run_id,"key":d["key"],
                        "lease":d["lease"],"phase":phase,"device":device,"ticket":d["ticket"]};
                }
                if n.deliveries { n.state=push.status(n.deliveries); }
            }
            commit();
        }
        return {"idle":True};
    }
}

def:pub agent_notification_begin(token: str, owner: str, id: str, key: str, lease: str) -> dict[str, any] {
    if not _agent_system(token) { return {"error":"Worker authorization required."}; }
    with locks.account(owner) {
        _agent_fresh();_agent_owner(owner);n=_notification_owned(id);now=time.time();
        if n is None or n.state=="cancelled" { return {"error":"Notification not found."}; }
        for index in range(len(n.deliveries)) {
            d=dict(n.deliveries[index]);
            if d["key"]==key and lease and d["lease"]==lease and d["lease_until"]>now and d["state"]=="claimed" {
                if not [v for v in [root -->][?:AgentPushDevice] if v.key==key] {
                    d.update(state="failed",error="DeviceRemoved",lease="",lease_until=0.0);
                    n.deliveries[index]=d;n.state=push.status(n.deliveries);commit();
                    return {"error":"Notification device was removed."};
                }
                # Commit the uncertainty boundary before contacting Expo.
                d.update(state="dispatching",attempts=d["attempts"]+1);n.deliveries[index]=d;commit();
                return {"started":True};
            }
        }
        return {"error":"Notification lease is no longer active."};
    }
}

def:pub agent_notification_finish(token: str, owner: str, id: str, key: str, lease: str, result: dict[str, any]) -> dict[str, any] {
    if not _agent_system(token) { return {"error":"Worker authorization required."}; }
    with locks.account(owner) {
        _agent_fresh();_agent_owner(owner);n=_notification_owned(id);now=time.time();
        if n is None or n.state=="cancelled" { return {"error":"Notification not found."}; }
        if set(result)-{"state","error","ticket"} { return {"error":"Invalid notification result."}; }
        for index in range(len(n.deliveries)) {
            d=n.deliveries[index];
            if d["key"]!=key { continue; }
            if lease and d["last_lease"]==lease and d["last_result"]==result { return {"saved":True}; }
            if not lease or d["lease"]!=lease or d["lease_until"]<=now or d["state"] not in ["dispatching","accepted"] {
                return {"error":"Notification lease is no longer active."};
            }
            try { updated=push.complete(d,result,now); }
            except ValueError as e { return {"error":str(e)}; }
            n.deliveries[index]=updated;n.state=push.status(n.deliveries);
            if updated["error"]=="DeviceNotRegistered" {
                for device in [root -->][?:AgentPushDevice] { if device.key==key { del device; } }
            }
            commit();return {"saved":True};
        }
        return {"error":"Notification device not found."};
    }
}


def:pub agent_report(token: str) -> dict[str, any] {
    if not _agent_system(token) { return {"error":"Operator authorization required."}; }
    with locks.sweep() {
        _agent_fresh();return {"usage":[{"key":u.key,"cents":u.cents,"actions":u.actions} for u in [root.shared -->][?:AgentUsage]],"queue":[{"state":t.state,"due_at":t.due_at} for t in [root.shared -->][?:AgentTicket]]};
    }
}


def:priv prep_live(id: str) -> dict[str, any] {
    _agent_access();
    with locks.account() {
        _agent_fresh();owner=jid(root);m=_agent_memory();
        sessions=[p for p in [root -->][?:PrepSession] if jid(p)==id];
        if not sessions { return {"error":"Practice session not found."}; }
        p=sessions[0];
        if p.data.get("mode")=="interview" { return {"error":"This interview uses recorded answers and agent coaching. Live voice is not enabled."}; }
        context={"session":p.data,"problem":problem(str(p.data["problem_id"])),"results":p.results[-3:]};
        for old in [root -->][?:AgentRun] {
            if old.kind=="live" and old.target_id==id and old.status in ["waiting","running"] {
                if old.lease_until>time.time() { return {"error":"A live interview is already open. End or cancel it first."}; }
                old.status="failed";old.message="Live session expired; its reserved budget is retained.";
            }
        }
        try {
            settings=voice_settings();reservation=voice_reservation(context);commit();
            month=time.strftime("%Y-%m",time.gmtime());c=config();g=_usage("cost:"+month);u=_usage("cost:"+month+":"+owner);
            if g.cents+reservation>c["monthly_cents"] or u.cents+reservation>c["user_monthly_cents"] { _agent_owner(owner);return {"error":"The live interview exceeds the available budget."}; }
            g.cents+=reservation;u.cents+=reservation;commit();_agent_owner(owner);
            context["voice_settings"]=settings;
            ticket=secrets.token_urlsafe(32);r=root ++> AgentRun(workflow_version=2,kind="live",target_id=id,context=context,model_selection=m.model_selection,created_at=time.time(),updated_at=time.time(),key=digest(ticket),ticket_hash=digest(ticket),status="waiting",message="Ready to start live interview",lease_until=time.time()+60,cost_cents=reservation);
            commit();return {"id":jid(r),"owner":owner,"ticket":ticket,"url":settings["url"],"reserved_cents":reservation};
        } except ValueError as e { _agent_owner(owner);return {"error":str(e)}; }
    }
}
def:pub agent_live_claim(token: str, owner: str, id: str, ticket: str) -> dict[str, any] {
    if not _agent_system(token) { return {"error":"Voice service authorization required."}; }
    with locks.account(owner) {
        _agent_fresh();_agent_owner(owner);_agent_access();r=_owned_run(id);
        if r is None or r.kind!="live" or r.status!="waiting" or r.lease_until<time.time() or not secrets.compare_digest(r.ticket_hash,digest(ticket)) { return {"error":"This live ticket expired or was already used."}; }
        try {
            if r.context.get("voice_settings")!=voice_settings() { return {"error":"Voice pricing or configuration changed. Start a new interview."}; }
        } except ValueError as e { return {"error":str(e)}; }
        r.ticket_hash="";r.status="running";r.message="Live practice interview";r.lease=secrets.token_urlsafe(32);r.lease_until=time.time()+SECONDS+20;commit();
        return {"id":id,"owner":owner,"lease":r.lease,"context":r.context};
    }
}
def:pub agent_live_check(token: str, owner: str, id: str, lease: str) -> dict[str, any] {
    if not _agent_system(token) { return {"error":"Voice service authorization required."}; }
    try {
        r=_agent_leased(id,owner,lease);
        return {"active":True,"practice":prep_get(r.target_id)};
    } except ValueError as e { return {"error":str(e)}; }
}
def:pub agent_live_finish(token: str, owner: str, id: str, lease: str, transcript: str, usage: list[dict[str, any]]) -> dict[str, any] {
    if not _agent_system(token) { return {"error":"Voice service authorization required."}; }
    with locks.account(owner) {
        _agent_fresh();_agent_owner(owner);r=_owned_run(id);
        if r is None or r.kind!="live" or r.status!="running" or r.lease!=lease { return {"error":"Live session ended or was cancelled."}; }
        r.status="completed";r.lease="";r.message="Interview saved. Review your transcript before coaching.";r.artifacts={"interview":{"transcript":transcript[:30000],"usage":usage[:8]}};
        for p in [root -->][?:PrepSession] { if jid(p)==r.target_id { p.recordings=p.recordings+[{"run_id":id,"transcript":transcript[:30000],"at":time.time()}]; } }
        commit();return _run_view(r,True);
    }
}


def:priv prep_progress() -> dict[str, any] {
    _agent_access();return {"attempts":[{"id":jid(p),"problem_id":p.data["problem_id"],"revision":p.revision,"test_results":p.results,"feedback":p.feedback,"updated_at":p.updated_at} for p in [root -->][?:PrepSession]]};
}

def:pub agent_upgrade_workflows(token: str) -> dict[str, any] {
    if not _agent_system(token) { return {"error":"Worker authorization required."}; }
    owners=[a.owner for a in [root.shared -->][?:AgentAdmission]];changed=0;
    for owner in owners { _agent_owner(owner);changed+=_upgrade_legacy_runs(); }
    return {"paused":changed};
}
