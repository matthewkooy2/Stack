"""Stack API. All personal data endpoints require Jac authentication."""
import time;
import from jaclang.runtime.runtime { JacRuntime }
import from core.catalog { _worker_allowed, _fresh, _criteria, _catalog_job, _saved_search, _retained_snapshot, _drop_overrides, _compute_matches, _store_matches, _match_records, _rebuild_title_index, _search_or_saved, _deactivate_missing, _retire_shared, _retire_account, _sweep_run, _stored_match_ids, SweepRun, job_feed, search_jobs, get_job, save_search, reset_search, import_job_url, get_import_status, source_status, jobs_sweep_begin, jobs_sweep_source, discovery_manage, discovery_report }
import from core.preferences { MatchPreferences, _match_preferences, _save_match_preferences }
import from core.timeline { _timeline_preferences, _save_timeline }
import from discovery.timeline { validate_month }
import from discovery.matching { validate_preferences }
import from discovery.normalize { validate_filters }
import core.locks as locks;
import base64;
import hashlib;
import from uuid { uuid4, UUID }
import from pathlib { Path }
import importlib;
import logging;
import agents.mail_scan as mail_scan;
import agents.worker as browser_worker;
import from core.fixtures { JOBS, PEOPLE }
import from core.agents { _demo_status }
import from core.automation {
    AgentMemory, AgentAction, AgentNotification, AgentPushDevice, AgentTicket, AgentRun, AgentContact, AgentConnection, AgentEvent, AgentAdmission, AgentInterview, PrepSession,
    _agent_access, _agent_memory, _agent_summary, _agent_start, _linkedin_execute, _agent_fresh, _agent_system, _agent_owner, _owned_run, _agent_leased, _run_view, _steps, agent_upgrade_workflows,
    agent_settings, agent_save_model, agent_report, agent_admission, agent_register_push, agent_remove_push, agent_notification_claim, agent_notification_begin, agent_notification_finish, agent_notification_status, agent_save_facts, agent_save_policy, agent_activity, agent_run, agent_cancel, agent_respond, agent_reconcile,
    agent_contacts, agent_save_contact, agent_stop_contact, agent_import_contacts, agent_events, agent_claim, agent_lease_active, agent_model_log, agent_model_logs, agent_authorize, _agent_complete, agent_worker_connection, agent_approve, agent_retry, agent_dismiss, agent_trace, agent_traces, agent_feedback,
    agent_invite, agent_accept_invite, agent_google_start, agent_google_start_native, agent_google_finish, agent_disconnect, agent_export,
    prep_progress, prep_live, agent_live_claim, agent_live_check, agent_live_finish, prep_catalog, prep_sessions, prep_create, prep_get, prep_save, prep_coach, prep_save_coaching,
    linkedin_pdf_review
}
import from agents.contracts { authorize, config, digest, model_status, model_access, validate_facts, STEPS }
import from agents.latex { load as latex_load, pack as latex_pack, unpack as latex_unpack, encode as latex_encode, compile as latex_compile, parse as latex_parse, summary as latex_summary, outline as latex_outline }
import from agents.scoring { quality as resume_quality }
import from agents.job_score { score as job_score, legacy_summary as job_score_summary }
import from agents.pdf_safety { inspect_pdf, inspect_file }
import from agents.resume_templates { TEMPLATES as LATEX_TEMPLATES, fill as fill_template }
import from agents.record_resume { validate_upload, validate_records, check_documents, prepare as record_outline, documents as record_documents }
import from agents.resume_details { view as details_view, save as details_save, facts_for as details_facts, is_resume_fact, attach_import, DetailsError }
import from agents.bullet_bank { save_review as bank_save_review, compose as bank_compose, KIND as BANK_KIND }
import from agents.memory_bank { definitions as bank_definitions, context_lines as bank_context }
import from agents.memory_access { collect as memory_collect, interview_facts as memory_interview_facts }
import from agents.linkedin { profile_url }
import from agents.autofill { application_url }
import from agents.voice { voice_settings }
import from agents.prep { problem, validate_session }
import from agents.study { plan as study_plan }
import from agents.experience { feature_status }
import from agents.google { SCOPES }
import from core.transcription { transcription_upload, transcription_list, transcription_get, transcription_audio, transcription_action, transcription_transfer_complete, transcription_processing_claim, transcription_processing_progress, transcription_processing_finish, transcription_retry_setup, transcription_processing_runtime }
import from agents.transcription_store { Store as TranscriptionStore }
import from core.stories { story_get, story_list, story_save, story_generate, story_delete }
import from core.automation { BehavioralStory }
import from agents.stories { empty as empty_story }
import os;
import agents.interview as interview_flow;
import agents.practice as practice;
import agents.apple_auth as apple_auth;
import agents.accounts as accounts;

with entry { accounts.install(); }

# Native and browser Apple identity become ordinary Stack sessions.
def:pub auth_apple_begin() -> dict[str, any] {
    return apple_auth.begin();
}
def:pub auth_apple_web_begin() -> dict[str, any] {
    return apple_auth.begin("web");
}
def:pub auth_apple_finish(state: str, identity_token: str, authorization_code: str = "", name: str = "") -> dict[str, any] {
    return apple_auth.finish(state,identity_token,authorization_code,locks.account);
}

def _owned_interview(id: str) -> PrepSession {
    _agent_access();
    for p in [root -->][?:PrepSession] { if jid(p)==id and p.data.get("mode")=="interview" { return p; } }
    raise ValueError("Interview session not found.");
}

def:priv interview_create(application_id: str, client_id: str) -> dict[str, any] {
    _agent_access();
    if not client_id or len(client_id)>100 { return {"error":"A bounded request ID is required."}; }
    with locks.account() {
        _agent_fresh();
        for p in [root -->][?:PrepSession] { if p.data.get("mode")=="interview" and p.data.get("client_id")==client_id { return interview_get(jid(p)); } }
        apps=[a for a in [root -->][?:Application] if jid(a)==application_id and not a.demo];
        if not apps { return {"error":"Choose one of your saved roles."}; }
        a=apps[0];resume=_application_resume(a);resume_id=jid(resume) if resume is not None else "";
        # A resume confirmed as reviewed records has no facts; its records supply the resume questions.
        records=resume.review.get("records",[]) if resume is not None and resume.review_confirmed else [];
        # Confirmed memory bank entries add grounded experience beyond this resume.
        job=_application_job(a);memory=memory_interview_facts(_memory_snapshot(),job,6000,("resume:"+resume_id,));
        try { data=interview_flow.create(job,_agent_memory().facts,application_id,resume_id,records,memory["facts"]); }
        except ValueError as e { return {"error":str(e)}; }
        data["memory_coverage"]=memory["coverage"];
        data["client_id"]=client_id;
        p=root ++> PrepSession(data=data,created_at=time.time(),updated_at=time.time());commit();return interview_get(jid(p));
    }
}

def:priv interview_get(id: str) -> dict[str, any] {
    try {
        p=_owned_interview(id);out=prep_get(id);out["data"]=interview_flow.client_data(p.data);
        pending=p.data.get("pending","");r=_owned_run(pending) if pending else None;
        out["run"]=_run_view(r,True) if r is not None else {};return out;
    } except ValueError as e { return {"error":str(e)}; }
}

def:priv interview_sessions() -> dict[str, any] {
    _agent_access();
    sessions=[p for p in [root --> [?:PrepSession, -updated_at]] if p.data.get("mode")=="interview"];
    return {"sessions":[{"id":jid(p),"data":p.data,"revision":p.revision,"updated_at":p.updated_at} for p in sessions[:50]]};
}

def _interview_queue(p: PrepSession, final: bool = False, index: int = -1) -> None {
    kind="interview_coach" if final else "interview_turn";
    attempt=int(p.data.get("model_attempt",0))+1;
    turn=index if index>=0 else interview_flow.target(p.data);
    run=_agent_start(kind,jid(p),interview_flow.context(p.data,p.revision,final,turn),str(p.revision)+":"+str(attempt),False);
    p.data={**p.data,"pending":run["id"],"model_attempt":attempt};
}

def:priv interview_answer(id: str, revision: int, answer: str, client_id: str, recording_id: str = "") -> dict[str, any] {
    with locks.account() {
        _agent_fresh();
        try {
            p=_owned_interview(id);text=interview_flow.answer_text(answer);
            if not client_id or len(client_id)>100 { raise ValueError("A bounded answer request ID is required."); }
            if any(t.get("client_id")==client_id for t in p.data["turns"]) { return interview_get(id); }
            if revision!=p.revision { raise ValueError("This transcript changed. Reopen it before saving; your typed draft is retained."); }
            if p.data["status"]!="active" or p.data.get("pending") or len(p.data["turns"])>=len(p.data["questions"]) { raise ValueError("Continue or finish the saved interview before answering."); }
            if len(p.data["turns"])>=interview_flow.LIMIT { raise ValueError("Finish this short interview after six answers."); }
            original=text;
            if recording_id {
                recording=TranscriptionStore().get(jid(root),recording_id);
                if recording["status"]!="completed" { raise ValueError("Wait for local transcription, or type your answer."); }
                original=recording["original_transcript"];
            }
            question=p.data["questions"][len(p.data["turns"])];
            p.data={**p.data,"turns":p.data["turns"]+[{"question":question,"original":original,"answer":text,"recording_id":recording_id,"client_id":client_id}],"coaching":{}};
            p.revision+=1;p.updated_at=time.time();_interview_queue(p);commit();return interview_get(id);
        } except ValueError as e { return {"error":str(e)}; }
    }
}

def:priv interview_correct(id: str, revision: int, index: int, answer: str) -> dict[str, any] {
    with locks.account() {
        _agent_fresh();
        try {
            p=_owned_interview(id);text=interview_flow.answer_text(answer);
            if p.revision!=revision or index<0 or index>=len(p.data["turns"]) { raise ValueError("This transcript changed. Reopen it before correcting."); }
            # Cancel any claimed attempt before changing its evidence.
            pending=_owned_run(p.data.get("pending",""));
            if pending is not None and pending.status not in ["completed","cancelled","failed"] { pending.status="cancelled";pending.lease="";pending.lease_until=0; }
            p.data=interview_flow.correct(p.data,index,text);p.revision+=1;p.updated_at=time.time();
            # A retried answer is coached again at once; a finished interview waits for its new final coaching request.
            if p.data["status"]=="active" { _interview_queue(p,False,index); }
            commit();return interview_get(id);
        } except ValueError as e { return {"error":str(e)}; }
    }
}

def:priv interview_continue(id: str, revision: int, action: str = "followup") -> dict[str, any] {
    with locks.account() {
        _agent_fresh();
        try {
            p=_owned_interview(id);
            if revision!=p.revision { raise ValueError("This interview changed. Reopen it before continuing."); }
            if action=="finish" {
                if p.data["status"]=="finished" { return interview_get(id); }
                # One answer is a useful shortened interview. With none there is nothing to assess.
                if not p.data["turns"] { raise ValueError("Answer at least one question before finishing. An interview without answers gets no assessment."); }
                pending=_owned_run(p.data.get("pending",""));
                # Coaching of the last answer that is still being written keeps going, so finishing early never
                # loses it; it is re-bound to the finished revision. Anything else pending is cancelled.
                live=pending is not None and pending.status in ["queued","running"] and pending.kind=="interview_turn";
                if pending is not None and not live and pending.status not in ["completed","cancelled","failed"] { pending.status="cancelled";pending.lease="";pending.lease_until=0; }
                p.data={**p.data,"status":"finished","pending":p.data["pending"] if live else "","finished_at":time.time()};p.revision+=1;
                if live and pending is not None { pending.context={**pending.context,"session_revision":p.revision}; }
            } elif action=="analyze" {
                if not p.data["turns"] { raise ValueError("Wait for the current task, or retry it below."); }
                pending=_owned_run(p.data.get("pending",""));
                if p.data.get("pending") {
                    # Final coaching asked for while the last answer is still being coached starts right after it.
                    if p.data["status"]=="finished" and pending is not None and pending.kind=="interview_turn" and pending.status in ["queued","running"] {
                        p.data={**p.data,"final_after":True};p.updated_at=time.time();commit();return interview_get(id);
                    }
                    raise ValueError("Wait for the current task, or retry it below.");
                }
                _interview_queue(p,p.data["status"]=="finished");
            } elif action in ["followup","next"] {
                if p.data["status"]!="active" or not p.data["turns"] { raise ValueError("Save a reviewed answer before continuing."); }
                if action=="next" {
                    pending=_owned_run(p.data.get("pending",""));
                    if pending is not None and pending.status not in ["completed","cancelled","failed"] { pending.status="cancelled";pending.lease="";pending.lease_until=0; }
                    p.data={**p.data,"pending":""};
                } elif p.data.get("pending") { raise ValueError("Wait for analysis before requesting a follow-up."); }
                count=len(p.data["turns"]);
                if action=="followup" {
                    analysis=p.data["analysis"].get(str(count));
                    if not analysis { raise ValueError("Analyze the reviewed answer first, or continue with the saved role question."); }
                    if count>=interview_flow.LIMIT { raise ValueError("This short interview has reached six answers. Finish and review it."); }
                    question={"question":interview_flow.followup(analysis,p.data),"evidence":[],"kind":"followup","basis_revision":p.revision};
                    questions=p.data["questions"][:count]+[question]+[q for q in p.data["questions"][count:] if q["kind"]!="followup"];
                    p.data={**p.data,"questions":questions};p.revision+=1;
                } elif count>=len(p.data["questions"]) { raise ValueError("All saved role questions are answered. Finish, or request a follow-up."); }
            } else { raise ValueError("Unknown interview action."); }
            p.updated_at=time.time();commit();return interview_get(id);
        } except ValueError as e { return {"error":str(e)}; }
    }
}

def _library_attempt(id: str) -> PrepSession {
    _agent_access();
    for p in [root -->][?:PrepSession] { if jid(p)==id and p.data.get("mode")=="library" { return p; } }
    raise ValueError("Practice attempt not found.");
}

"""Latest coaching run per attempt. Runs are found by target, so attempts never store a run ID."""
def _library_runs() -> dict[str, AgentRun] {
    latest: dict[str, AgentRun] = {};
    for r in [root -->][?:AgentRun] {
        if r.kind=="prep" and (r.target_id not in latest or r.created_at>=latest[r.target_id].created_at) { latest[r.target_id]=r; }
    }
    return latest;
}

"""Coaching for the attempt's current revision, with its parsed 0-100 score when the model followed the SCORES format."""
def _library_view(p: PrepSession, runs: dict[str, AgentRun] | None = None) -> dict[str, any] {
    coached=[f["data"] for f in p.feedback if f.get("revision")==p.revision];
    parsed=practice.parse_score(str(coached[-1].get("text",""))) if coached else {"score":None,"rubric":{},"feedback":""};
    r=(runs if runs is not None else _library_runs()).get(jid(p));
    status="scored" if parsed["score"] is not None else "unscored" if coached else r.status if r is not None else "not_started";
    return {"id":jid(p),"question_id":p.data["problem_id"],"created_at":p.created_at,"revision":p.revision,"transcript":p.data.get("answer",""),
        "video_id":p.data.get("video_id",""),"recording_id":p.data.get("recording_id",""),"duration":p.data.get("duration",0.0),
        "score":parsed["score"],"rubric":parsed["rubric"],"feedback":parsed["feedback"],"status":status,"run":_run_view(r,True) if r is not None else {}};
}

def _library_views() -> list[dict[str, any]] {
    runs=_library_runs();
    return [_library_view(p,runs) for p in [root -->][?:PrepSession] if p.data.get("mode")=="library"];
}

def:priv practice_options() -> dict[str, any] {
    _agent_access();return {"industries":practice.industries(),"tracks":practice.tracks(),"industry":_profile().industry};
}

def:priv practice_profile(industry: str) -> dict[str, any] {
    _agent_access();
    if not practice.valid_industry(industry) { return {"error":"Choose one of the listed industries."}; }
    with _write_lock { _agent_fresh();p=_profile();p.industry=industry;commit(); }
    return practice_options();
}

"""One slot per curated question for the profile's industry, each opening on its best attempt."""
def:priv practice_slots(track: str = "behavioral") -> dict[str, any] {
    _agent_access();industry=_profile().industry;
    if not industry { return {"industry":"","slots":[],"needs_industry":True}; }
    if not any(t["id"]==track and t["available"] for t in practice.tracks()) { return {"error":"This practice track is not available yet."}; }
    views=_library_views();slots=[];
    for q in practice.questions_for(industry,track) {
        ranked=practice.rank([v for v in views if v["question_id"]==q["id"]]);
        slots.append({"question":q,"attempt_count":len(ranked),"best":ranked[0] if ranked else {}});
    }
    return {"industry":industry,"track":track,"slots":slots};
}

def:priv practice_attempts(question_id: str) -> dict[str, any] {
    _agent_access();
    try { q=practice.question(question_id); } except ValueError as e { return {"error":str(e)}; }
    return {"question":q,"attempts":practice.rank([v for v in _library_views() if v["question_id"]==question_id])};
}

def:priv practice_attempt_get(id: str) -> dict[str, any] {
    try { return _library_view(_library_attempt(id)); } except ValueError as e { return {"error":str(e)}; }
}

"""Saves a reviewed answer transcript and starts coaching. The video itself stays on the device."""
def:priv practice_attempt_create(question_id: str, client_id: str, answer: str, recording_id: str = "", video_id: str = "", duration: float = 0.0) -> dict[str, any] {
    _agent_access();
    if not client_id or len(client_id)>100 { return {"error":"A bounded request ID is required."}; }
    if not answer.strip() { return {"error":"Review your answer transcript before scoring."}; }
    if len(answer)>30000 or len(recording_id)>100 or len(video_id)>100 { return {"error":"This answer is too long."}; }
    try { q=practice.question(question_id); } except ValueError as e { return {"error":str(e)}; }
    with _write_lock {
        _agent_fresh();
        for p in [root -->][?:PrepSession] { if p.data.get("mode")=="library" and p.data.get("client_id")==client_id { return _library_view(p); } }
        data={"problem_id":q["id"],"mode":"library","track":"behavioral","industry":_profile().industry,"language":"","answer":answer.strip(),
            "code":"","notes":"","transcript":"","canvas":{},"elapsed_seconds":0,"client_id":client_id,"recording_id":recording_id,
            "video_id":video_id,"duration":max(0.0,min(float(duration),3600.0))};
        p=root ++> PrepSession(data=data,created_at=time.time(),updated_at=time.time());commit();
        run=agent_start("prep",jid(p));
        view=_library_view(p);
        if run.get("error") { view["error"]=run["error"]; }
        return view;
    }
}

"""Removes the attempt and its uploaded answer audio. The client deletes its local video."""
def:priv practice_attempt_delete(id: str) -> dict[str, any] {
    with _write_lock {
        try { p=_library_attempt(id); } except ValueError as e { return {"error":str(e)}; }
        rid=str(p.data.get("recording_id",""));
        if rid { try { TranscriptionStore().action(jid(root),rid,"delete"); } except ValueError { } }
        del p;commit();return {"deleted":True,"id":id};
    }
}

node Profile {
    has industry: str = "";
    has linkedin_url: str = "", linkedin_target_role: str = "";
    has name: str = "", role: str = "", location: str = "United States", mode: str = "Any", onboarded: bool = False, notifications: bool = True;
}
node Decision { has job_id: str, action: str; }
node Application { has job_id: str, created_at: float, status: str = "", notes: str = "", resume_id: str = "", demo: bool = True, snapshot: dict[str, any] = {}, status_at: float = 0.0, history: list[dict[str, any]] = []; }
node Contact { has person_id: str, saved: bool = False, draft: str = "", notes: str = ""; }
node Resume { has name: str, file_key: str, size: int, created_at: float, review: dict[str, any] = {}, review_revision: int = 0, review_confirmed: bool = False, template: dict[str, any] = {}, processing: dict[str, any] = {}, upload_digest: str = ""; }
"""A final tailored resume: saved once per tailoring task, kept separate from the user's uploads."""
node TailoredResume {
    has name: str, run_id: str, application_id: str, job_title: str, company: str, source_resume_id: str, source_name: str,
        pdf_key: str, tex: str, created_at: float, outline: list[dict[str, any]] = [], pages: int = 1, format: str = "", parse: dict[str, any] = {},
        score: dict[str, any] = {}, docx_key: str = "", change_record: dict[str, any] = {}, records: list[dict[str, any]] = [];
}
node ResumeTicket {
    has owner: str, resume_id: str, kind: str, input_key: str, fingerprint: str,
        created_at: float, status: str = "queued", lease: str = "", lease_until: float = 0.0,
        attempts: int = 0, timings: dict[str, any] = {}, stage_at: float = 0.0, message: str = "";
}
node Reminder { has target_type: str, target_id: str, title: str, due_at: float, done: bool = False; }
node Settings { has selected_resume: str = "", tailored_backfilled: bool = False; }

def:pub health() -> dict[str, str] { return {"status":"ok","app":"Stack"}; }

def _error(message: str) -> dict[str, any] { return {"error": message}; }
def _refresh_transaction() -> None {
    # A request can begin its snapshot before it acquires the process lock.
    # Discard that untouched snapshot before making an idempotency decision.
    ctx = JacRuntime.get_context();
    owner = str(ctx.user_root.id);
    ctx.mem.abort();
    ctx.set_user_root(owner);
}
def _profile() -> Profile { _agent_access();return _profile_data(); }
def _profile_data() -> Profile {
    items = [root -->][?:Profile];
    if items and [root -->][?:MatchPreferences] { return items[0]; }
    with locks.account() {
        items = [root -->][?:Profile];
        if items and [root -->][?:MatchPreferences] { return items[0]; }
        _refresh_transaction();
        items = [root -->][?:Profile];
        if items {
            # Accounts created before matching preferences existed start from their profile.
            if not [root -->][?:MatchPreferences] {
                p=items[0];root ++> MatchPreferences(roles=p.role,location=p.location,modes=[] if p.mode=="Any" else [p.mode]);commit();
            }
            return items[0];
        }
        p = root ++> Profile();
        root ++> MatchPreferences();
        root ++> Settings();
        for person in PEOPLE { root ++> Contact(person_id=person["id"], draft=person["draft"]); }
        commit();
        return p;
    }
}
def _settings() -> Settings { _profile(); return [root -->][?:Settings][0]; }
def _owned_resume(id: str) -> Resume | None {
    for r in [root -->][?:Resume] { if jid(r) == id and r.review.get("kind")!=BANK_KIND { return r; } }
    return None;
}

def _bank_view(r: Resume) -> dict[str, any] {
    return {"id":jid(r),"name":r.name,"records":r.review.get("records",[]),"revision":r.review_revision,
        "schema_version":1,"entry_type":r.review.get("entry_type","other") if r.review.get("kind")==BANK_KIND else "imported_resume",
        "fields":r.review.get("fields",{}),"attachment":r.review.get("attachment",{}),
        "confirmed":r.review_confirmed,"editable":r.review.get("kind")==BANK_KIND,
        "upload_digest":r.upload_digest,"confirmed_at":r.review.get("confirmed_at",0.0),
        "source":r.review.get("source","Imported resume: "+r.name),"history":r.review.get("history",r.review.get("record_history",[]))};
}

def:priv resume_bank() -> dict[str, any] {
    _agent_access();
    return {"schema_version":1,"entry_types":bank_definitions(),
        "sources":[_bank_view(r) for r in [root -->][?:Resume] if r.review.get("records") or r.review.get("kind")==BANK_KIND],
        "resumes":[{"id":jid(r),"name":r.name,"revision":r.review_revision,"confirmed":r.review_confirmed,
            "selection":r.review.get("bank_selection",[])} for r in [root -->][?:Resume] if r.review.get("records") and r.review.get("kind")!=BANK_KIND and not r.template.get("kind")],
        "limits":{"groups":100,"records_per_group":300,"records_per_resume":300,"attachment_bytes":10485760,"attachments_per_group":1,"attachment_extensions":[".pdf",".docx"]}};
}

def:priv resume_bank_save(name: str, source: str, records: list[dict[str, any]], confirm: bool = False, id: str = "", revision: int = 0, entry_type: str = "", fields: dict[str, any] | None = None) -> dict[str, any] {
    _agent_access();
    # The pinned RPC adapter stringifies omitted defaults. Edits still require a revision.
    if id is None { id=""; }
    if not id and (revision is None or revision=="0") { revision=0; }
    if confirm is None or confirm=="False" { confirm=False; }
    if entry_type is None { entry_type=""; }
    if fields=="None" { fields=None; }
    with locks.account() {
        _agent_fresh();items=[r for r in [root -->][?:Resume] if r.review.get("kind")==BANK_KIND];
        current=[r for r in items if jid(r)==id];
        if id and not current { return _error("Experience not found."); }
        if not id and (revision!=0 or len(items)>=100) { return _error("Create up to 100 experience groups."); }
        r=current[0] if current else None;
        if r is not None and r.review_revision!=revision { return _error("Experience changed. Reload before saving."); }
        try { review=bank_save_review(r.review if r is not None else {},name,source,records,confirm,revision,time.time(),entry_type,fields); }
        except ValueError as e { return _error(str(e)); }
        if r is None { r=root ++> Resume(name=name.strip(),file_key="",size=0,created_at=time.time()); }
        r.name=name.strip();r.review=dict(review);r.review_revision=revision+1;r.review_confirmed=confirm;
        commit();return resume_bank();
    }
}

def:priv resume_bank_delete(id: str, revision: int) -> dict[str, any] {
    _agent_access();
    with locks.account() {
        _agent_fresh();items=[r for r in [root -->][?:Resume] if jid(r)==id and r.review.get("kind")==BANK_KIND];
        if not items { return _error("Experience not found."); }
        r=items[0];
        if r.review_revision!=revision { return _error("Experience changed. Reload before deleting."); }
        key=r.file_key;del r;commit();
        if key { _file_path(key).unlink(missing_ok=True); }
        return resume_bank();
    }
}

def:priv resume_bank_attachment_save(id: str, revision: int, name: str, content: str) -> dict[str, any] {
    _agent_access();
    # An empty name and content removes the current supporting document.
    if len(name)>160 or len(content)>13981016 { return _error("Use a filename under 160 characters and a file of 10 MB or less."); }
    raw=b"";suffix="";
    if name or content {
        try { raw=base64.b64decode(content,validate=True);suffix=validate_upload(name,raw); }
        except ValueError as e { return _error(str(e)); }
    }
    with locks.account() {
        _agent_fresh();items=[r for r in [root -->][?:Resume] if jid(r)==id and r.review.get("kind")==BANK_KIND];
        if not items { return _error("Memory bank entry not found."); }
        r=items[0];
        if r.review_revision!=revision { return _error("Entry changed. Reload before changing its file."); }
        attachment={"name":Path(name).name,"size":len(raw),"digest":hashlib.sha256(raw).hexdigest()} if raw else {};
        try { review=bank_save_review(r.review,r.name,r.review["source"],r.review["records"],False,revision,time.time(),attachment=attachment); }
        except ValueError as e { return _error(str(e)); }
        # Jac can replay a first write after a read-only snapshot; reuse its file key.
        old_key=r.file_key;key="bank-"+hashlib.sha256((id+":"+str(revision)).encode()+raw).hexdigest()+suffix if raw else "";
        if raw { _write_private(key,raw); }
        r.file_key=key;r.size=len(raw);r.review=dict(review);r.review_revision+=1;r.review_confirmed=False;
        commit();
        if old_key { _file_path(old_key).unlink(missing_ok=True); }
        return resume_bank();
    }
}

def:priv resume_bank_attachment(id: str) -> dict[str, any] {
    _agent_access();
    for r in [root -->][?:Resume] {
        if jid(r)==id and r.review.get("kind")==BANK_KIND and r.file_key {
            return {**r.review["attachment"],"content":base64.b64encode(_file_path(r.file_key).read_bytes()).decode()};
        }
    }
    return _error("Supporting document not found.");
}

def:priv resume_bank_select(id: str, revision: int, selection: list[dict[str, any]]) -> dict[str, any] {
    _agent_access();
    with locks.account() {
        _agent_fresh();r=_owned_resume(id);
        if r is None { return _error("Resume not found."); }
        if revision!=r.review_revision { return _error("Resume changed. Reload before choosing experience."); }
        if not r.review_confirmed or not r.review.get("records") or r.template.get("kind") { return _error("Use a confirmed PDF/DOCX record resume for bullet bank selection."); }
        try { bank_compose(r.review["records"],selection,[_bank_view(x) for x in [root -->][?:Resume] if jid(x)!=id and (x.review.get("records") or x.review.get("kind")==BANK_KIND)]); }
        except ValueError as e { return _error(str(e)); }
        checked=[{"id":x["id"],"revision":x["revision"],"record_ids":x["record_ids"]} for x in selection];
        r.review={**r.review,"bank_selection":checked};r.review_revision+=1;commit();return resume_bank();
    }
}
def _file_path(key: str) -> Path {
    directory = Path("storage/resumes") / hashlib.sha256(jid(root).encode()).hexdigest();
    directory.mkdir(parents=True, exist_ok=True, mode=448);
    return directory / key;
}
def _app_view(a: Application) -> dict[str, any] {
    resume=_application_resume(a);
    return {"id":jid(a), "job_id":a.job_id, "created_at":a.created_at, "status":a.status or _demo_status(a.created_at,time.time()), "notes":a.notes, "resume_id":a.resume_id, "demo":a.demo,"job":_application_job(a),"history":a.history,
        "tailor":{"resume_id":jid(resume) if resume is not None else "","resume_name":resume.name if resume is not None else "","ready":bool(_tailor_source(resume))}};
}
def _application_job(a: Application) -> dict[str, any] {
    if a.demo {
        for j in JOBS { if j["id"]==a.job_id { return dict(j, demo=True); } }
    }
    live=_catalog_job(a.job_id);
    return live if live else _retained_snapshot(a.snapshot);
}
"""Finishes the daily sweep in bounded steps: first closes listings the clean sources no longer list, then stores
each account's matches. Matching runs outside the write lock; each account's result is written on its own."""
def:pub jobs_sweep_finish(token: str, run: str) -> dict[str, any] {
    if not _worker_allowed(token) { return {"error":"Worker authorization required."}; }
    system=jid(root);
    with locks.collector() {
        _fresh();r=_sweep_run(run);
        if r is None or r.status not in ["collecting","matching"] { return {"error":"This sweep is not running."}; }
        if r.status=="collecting" {
            r.deactivated=_deactivate_missing(r);_rebuild_title_index();_retire_shared();r.status="matching";r.after="";
            commit();return {"done":False,"deactivated":r.deactivated};
        }
        after=r.after;
    }
    owners=sorted([a.owner for a in [root.shared -->][?:AgentAdmission] if a.owner>after]);
    records=_match_records();deadline=time.time()+30;last=after;count=0;
    for owner in owners {
        _agent_owner(owner);memories=[root -->][?:AgentMemory];
        if memories and not memories[0].deleted {
            ranked: dict[str, any]={};
            # A saved search that no longer validates keeps the account's previous matches.
            try { ranked=_compute_matches(_search_or_saved(None,None),records); } except ValueError { ranked={}; }
            with locks.account(owner) {
                _agent_fresh();
                if ranked { _store_matches(ranked);count+=1; }
                _retire_account();commit();
            }
        }
        last=owner;
        if time.time()>deadline { break; }
    }
    _agent_owner(system);
    with locks.collector() {
        _fresh();current=_sweep_run(run);
        if current is None { return {"error":"This sweep is not running."}; }
        done=last==(owners[-1] if owners else after);
        current.after=last;current.prepared=current.prepared+count;
        if done { current.status="done";current.finished_at=time.time(); }
        commit();return {"done":done,"prepared":current.prepared};
    }
}

def:priv bootstrap() -> dict[str, any] {
    p = _profile();_backfill_tailored();
    return {
      "user_id":jid(root),
      "profile":{"name":p.name,"role":p.role,"linkedin_url":p.linkedin_url,"linkedin_target_role":p.linkedin_target_role,"location":p.location,"mode":p.mode,"industry":p.industry,"onboarded":p.onboarded,"notifications":p.notifications,**_timeline_preferences(),"preferences":_match_preferences()},
      "jobs":[_application_job(a) for a in [root -->][?:Application]],
      "saved_search":_saved_search(),
      "decisions":[{"job_id":d.job_id,"action":d.action} for d in [root -->][?:Decision]],
      "applications":[_app_view(a) for a in [root -->][?:Application]],
      "people":PEOPLE,
      "contacts":[{"id":jid(c),"person_id":c.person_id,"saved":c.saved,"draft":c.draft,"notes":c.notes} for c in [root -->][?:Contact]],
      "resumes":[{"id":jid(r),"name":r.name,"size":r.size,"created_at":r.created_at,"details_status":"Confirmed" if r.review_confirmed else "Review" if r.review.get("records") else "Processing","review_revision":r.review_revision,"processing":r.processing,"format":_resume_format(r)} for r in [root -->][?:Resume] if r.review.get("kind")!=BANK_KIND],
      "selected_resume":_settings().selected_resume,
      "tailored_resumes":[_tailored_view(x) for x in [root --> [?:TailoredResume, -created_at]]],
      "agents":{**_agent_summary(),"features":_features()},
      "reminders":[{"id":jid(r),"target_type":r.target_type,"target_id":r.target_id,"title":r.title,"due_at":r.due_at,"done":r.done} for r in [root -->][?:Reminder]]
    };
}
def:priv save_profile(name: str, role: str, location: str, mode: str, notifications: bool, graduation_month: str | None = None, available_from: str | None = None, preferences: dict[str, any] | None = None) -> dict[str, any] {
    # The phone's "A little about your search" step sends only optional role, location and stage: it has no
    # name or work-arrangement field. A blank name keeps the saved name (empty for a new account) and a blank
    # mode means Any. Every value that is supplied is still validated, with a message naming its field.
    if not name.strip() { name=_profile().name; }
    if not mode.strip() { mode="Any"; }
    if len(name)>100 { return _error("Keep your name to 100 characters or fewer."); }
    if len(role)>160 { return _error("Keep your target roles to 160 characters or fewer."); }
    if len(location)>160 { return _error("Keep your location to 160 characters or fewer."); }
    if mode not in ["Any","Remote","Hybrid","On-site"] { return _error("Choose Any, Remote, Hybrid or On-site for work arrangement."); }
    timeline=_timeline_preferences();
    graduation=timeline["graduation_month"] if graduation_month in [None,"None"] else str(graduation_month);
    availability=timeline["available_from"] if available_from in [None,"None"] else str(available_from);
    # Older clients send only the single work-arrangement chip.
    current=_match_preferences();
    chosen={k:current[k] for k in ["stage","years","education","modes","employment_types","salary_min","salary_period","exclude_companies","exclude_terms","soft"]};
    if preferences is None or preferences in ["None","{}"] { chosen["modes"]=[] if mode=="Any" else [mode]; }
    else { chosen={**chosen,**preferences}; }
    try { validate_month(graduation);validate_month(availability);validate_preferences(chosen); } except Exception as e { return _error(str(e)); }
    p = _profile();
    with locks.account() {
        _refresh_transaction(); p=[root -->][?:Profile][0];
        _save_timeline(graduation,availability);
        changed=_save_match_preferences(role,location,chosen);
        _drop_overrides(changed);
        modes=_match_preferences()["modes"];
        p.name=name.strip(); p.role=role.strip(); p.location=location.strip(); p.mode=modes[0] if len(modes)==1 else "Any"; p.notifications=notifications; p.onboarded=True;
        commit();
    }
    return bootstrap();
}
def:priv save_timeline(graduation_month: str, available_from: str = "") -> dict[str, any] {
    try { validate_month(graduation_month);validate_month(available_from); } except Exception as e { return _error(str(e)); }
    with locks.account() { _refresh_transaction(); _save_timeline(graduation_month,available_from); commit(); }
    return bootstrap();
}
"""Save or pass a job. `start_agent` is accepted from older clients and ignored:
a right swipe only saves; agent help is offered afterwards and starts on request."""
def:priv swipe(job_id: str, action: str, start_agent: bool = False) -> dict[str, any] {
    with locks.account() {
        _refresh_transaction();
        _profile();
        job=_catalog_job(job_id); demo=job_id in [j["id"] for j in JOBS];
        if action not in ["pass","apply"] or (not job and not demo) { return _error("Invalid job or action."); }
        # Passing on a closed listing still records the pass so it leaves the deck; only saving is refused.
        if not demo and action == "apply" and (not job.get("active") or job.get("stale")) { return {"error": "That listing closed, so it was removed from your deck.", "code": "listing_inactive"}; }
        for d in [root -->][?:Decision] { if d.job_id == job_id { return bootstrap(); } }
        root ++> Decision(job_id=job_id, action=action);
        if action == "apply" {
            root ++> Application(job_id=job_id,created_at=time.time(),resume_id=_settings().selected_resume,demo=demo,status="" if demo else "Ready to apply",snapshot=job);
        }
        commit();
        return bootstrap();
    }
}
def:priv save_application(id: str, notes: str) -> dict[str, any] {
    if len(notes)>5000 { return _error("Notes must be under 5,000 characters."); }
    for a in [root -->][?:Application] { if jid(a)==id { a.notes=notes; return bootstrap(); } }
    return _error("Application not found.");
}
def:priv mark_application_submitted(id: str) -> dict[str, any] {
    for a in [root -->][?:Application] {
        if jid(a)==id and not a.demo { a.status="Submitted";a.status_at=time.time();a.history=a.history+[{"status":"Submitted","at":a.status_at,"source":"User confirmed"}]; return bootstrap(); }
    }
    return _error("Real application not found.");
}
def:priv select_application_resume(id: str, resume_id: str) -> dict[str, any] {
    if resume_id and _owned_resume(resume_id) is None { return _error("Resume not found."); }
    for a in [root -->][?:Application] {
        if jid(a)==id {
            a.resume_id=resume_id;
            return bootstrap();
        }
    }
    return _error("Application not found.");
}
def:priv save_contact(id: str, saved: bool, draft: str, notes: str) -> dict[str, any] {
    if len(draft)>5000 or len(notes)>5000 { return _error("Keep notes and drafts under 5,000 characters."); }
    for c in [root -->][?:Contact] { if jid(c)==id { c.saved=saved; c.draft=draft; c.notes=notes; return bootstrap(); } }
    return _error("Contact not found.");
}
def:priv upload_resume(name: str, content: str, transfer_ms: float = 0.0) -> dict[str, any] {
    _profile();
    if not name.strip() or len(name)>160 { return _error("Use a filename under 160 characters."); }
    if len(content)>13981016 { return _error("Resume must be 10 MB or smaller."); }
    try { raw = base64.b64decode(content,validate=True); } except Exception { return _error("Invalid resume encoding."); }
    try {
        suffix=validate_upload(name,raw);
    } except ValueError as e { return _error(str(e)); }
    except Exception { return _error("This resume could not be opened. Please export a new copy."); }
    fingerprint=hashlib.sha256(raw).hexdigest();
    with locks.account() {
        _agent_fresh();
        for existing in [root -->][?:Resume] {
            if existing.upload_digest==fingerprint and existing.name==Path(name).name { return bootstrap(); }
        }
        key = "upload-"+hashlib.sha256(Path(name).name.encode()+raw).hexdigest()+suffix;
        used_keys={existing.file_key for existing in [root -->][?:Resume]};
        while key in used_keys { key="upload-"+hashlib.sha256(key.encode()).hexdigest()+suffix; }
        _write_private(key,raw);
        r = root ++> Resume(name=Path(name).name, file_key=key, size=len(raw), created_at=time.time(),upload_digest=fingerprint);
        _queue_resume(r,"import",key,fingerprint,transfer_ms,Path(name).name);
        settings = _settings(); if not settings.selected_resume { settings.selected_resume=jid(r); }
        commit();
    }
    return bootstrap();
}
"""How Stack will format this resume: the user's own LaTeX, a chosen built-in template, or the default template."""
def _resume_format(r: Resume) -> dict[str, any] {
    t=r.template;
    if t.get("kind")=="upload" {
        return {"kind":"upload","label":"Your LaTeX","file":t.get("name",""),"pages":t.get("pages",0),"summary":t.get("summary",{}),"skipped":t.get("skipped",[])};
    }
    if r.review.get("records") {
        design=_record_template(r);
        return {"kind":"records","template":design,"label":LATEX_TEMPLATES.get(design,"Stack reviewed records"),"pages":0,"summary":{},"skipped":[]};
    }
    if t.get("kind")=="builtin" {
        return {"kind":"builtin","template":t["builtin"],"label":LATEX_TEMPLATES[t["builtin"]],"pages":t.get("pages",0),"summary":t.get("summary",{}),"skipped":[]};
    }
    return {"kind":"","template":"","label":"Review imported content","pages":0,"summary":{},"skipped":[]};
}
def _remove_template_files(r: Resume) -> None {
    for key in ["files_key","preview_key"] {
        if r.template.get(key) { _file_path(r.template[key]).unlink(missing_ok=True); }
    }
}
def _write_private(key: str, data: bytes) -> None {
    path=_file_path(key);path.write_bytes(data);path.chmod(384);
}
def _owned_tailored(id: str) -> TailoredResume | None {
    for x in [root -->][?:TailoredResume] { if jid(x)==id { return x; } }
    return None;
}
def _tailored_view(x: TailoredResume) -> dict[str, any] {
    return {"id":jid(x),"name":x.name,"job_title":x.job_title,"company":x.company,"application_id":x.application_id,"run_id":x.run_id,
        "source_name":x.source_name,"created_at":x.created_at,"pages":x.pages,"format":x.format,"parse":x.parse,"score":x.score,"has_docx":bool(x.docx_key)};
}
def _tailored_filename(x: TailoredResume) -> str {
    return "Resume - "+" - ".join([p for p in [x.company,x.job_title] if p])[:120].replace("/","-")+".pdf";
}
"""Saves a task's final tailored resume under Resume → Tailored resumes. Returns its id, or "" when there is none or it exists."""
def _save_tailored(r: AgentRun) -> str {
    t=r.artifacts.get("tailor",{});
    if not t.get("final") or not t.get("pdf",{}).get("content") { return ""; }
    for x in [root -->][?:TailoredResume] { if x.run_id==jid(r) { return ""; } }
    job=r.context.get("job",{});title=str(job.get("title",""));company=str(job.get("company",""));key=str(uuid4())+".pdf";
    _write_private(key,base64.b64decode(t["pdf"]["content"]));
    docx_key="";
    if t.get("docx",{}).get("content") { docx_key=key.replace(".pdf",".docx");_write_private(docx_key,base64.b64decode(t["docx"]["content"])); }
    x=root ++> TailoredResume(name=(title+" at "+company if title and company else title or company or "Tailored resume")[:200],run_id=jid(r),application_id=r.context.get("application_id",""),
        job_title=title[:200],company=company[:200],source_resume_id=r.context.get("resume_id",""),source_name=r.context.get("resume_name",""),
        pdf_key=key,tex=str(t.get("tex",""))[:400000],created_at=time.time(),outline=t.get("outline",[]),pages=int(t["pdf"].get("pages",1)),format=str(t.get("format","")),
        score=t.get("score",{}),docx_key=docx_key,change_record=t.get("change_record",{}),records=t.get("records",[]));
    return jid(x);
}
"""Once per account: saves tasks that finished before tailored resumes were kept separately.
Later ones are saved when they finish, so a deleted tailored resume is not brought back."""
def _backfill_tailored() -> None {
    if _settings().tailored_backfilled { return; }
    saved=[x.run_id for x in [root -->][?:TailoredResume]];
    if not [r for r in [root -->][?:AgentRun] if r.artifacts.get("tailor",{}).get("final") and jid(r) not in saved] {
        _settings().tailored_backfilled=True;return;
    }
    # bootstrap() follows other writes (such as an upload); keep them before re-reading under the lock.
    commit();
    with locks.account() {
        _agent_fresh();settings=_settings();
        if settings.tailored_backfilled { return; }
        for r in [root -->][?:AgentRun] { _save_tailored(r); }
        settings.tailored_backfilled=True;commit();
    }
}
"""Independently check approved record documents; legacy checks remain unavailable."""
def _check_tailored(id: str) -> None {
    with locks.account() {
        _agent_fresh();x=_owned_tailored(id);
        if x is not None {
            if x.format=="records" and x.docx_key {
                try { x.parse={**check_documents(_file_path(x.pdf_key).read_bytes(),_file_path(x.docx_key).read_bytes(),x.records),"checked_at":time.time()};x.parse.pop("text",None); }
                except (ValueError, OSError) as e { x.parse={"available":True,"ok":False,"error":str(e),"checked_at":time.time()}; }
            } else { x.parse={"available":False,"ok":False,"error":"PDF parser checks are temporarily unavailable.","checks":[],"passed":0,"total":0,"checked_at":time.time()}; }
            commit();
        }
    }
}

def:priv read_tailored_resume(id: str) -> dict[str, any] {
    x=_owned_tailored(id);
    if x is None { return _error("Tailored resume not found."); }
    path=_file_path(x.pdf_key);
    if not path.exists() { return _error("This file is unavailable."); }
    out={"id":id,"name":x.name,"pdf":{"name":_tailored_filename(x),"content":base64.b64encode(path.read_bytes()).decode()},"tex":x.tex,"change_record":x.change_record};
    if x.docx_key {
        docx=_file_path(x.docx_key);
        if not docx.exists() { return _error("The editable DOCX is unavailable."); }
        out["docx"]={"name":_tailored_filename(x).replace(".pdf",".docx"),"content":base64.b64encode(docx.read_bytes()).decode()};
    }
    return out;
}
def:priv check_tailored_resume(id: str) -> dict[str, any] {
    if _owned_tailored(id) is None { return _error("Tailored resume not found."); }
    _check_tailored(id);return bootstrap();
}
"""The records the user confirmed for this resume, with any confirmed bullet-bank experience they chose.
Empty when the resume is unconfirmed. Uploaded LaTeX and unreviewed imports are never included."""
def _confirmed_records(r: Resume) -> list[dict[str, any]] {
    if not r.review_confirmed or not r.review.get("records") { return []; }
    return bank_compose(r.review["records"],r.review.get("bank_selection",[]),[_bank_view(x) for x in [root -->][?:Resume] if jid(x)!=jid(r) and (x.review.get("records") or x.review.get("kind")==BANK_KIND)])["records"];
}
"""Job score for a saved job (docs/JOB_SCORE.md): only the job's resume's confirmed records, against the listing.
`as_of` ("YYYY-MM") ends roles marked Present; it defaults to this month. `score` keeps the earlier summary for older clients."""
def:priv score_resume(application_id: str, as_of: str = "") -> dict[str, any] {
    apps=[a for a in [root -->][?:Application] if jid(a)==application_id and not a.demo];
    if not apps { return _error("Saved job not found."); }
    found=_application_resume(apps[0]);
    if found is None { return _error("Upload your resume on the Resume tab first."); }
    r: Resume = found;
    try {
        records=_confirmed_records(r);
        if not records { return _error("Confirm your details for "+r.name+" on the Resume tab. The job score uses only information you confirmed."); }
        result=job_score(records,_application_job(apps[0]),None if as_of in [None,"","None"] else as_of);
        quality=resume_quality(record_outline({"records":records,"template":"classic","upload_digest":"","revision":0})["outline"]);
    } except ValueError as e { return _error(str(e)); }
    return {"application_id":application_id,"resume_id":jid(r),"resume_name":r.name,"source":"confirmed_records","job_score":result,"score":job_score_summary(result,quality)};
}

def:priv delete_tailored_resume(id: str) -> dict[str, any] {
    with locks.account() {
        _agent_fresh();x=_owned_tailored(id);
        if x is None { return _error("Tailored resume not found."); }
        if x.docx_key { _file_path(x.docx_key).unlink(missing_ok=True); }
        _file_path(x.pdf_key).unlink(missing_ok=True);del x;commit();
    }
    return bootstrap();
}
"""The design a confirmed import renders in. A design chosen before designs moved onto the records (a compiled
built-in template) is kept; otherwise the records' own design."""
def _record_template(r: Resume) -> str {
    if r.template.get("kind")=="builtin" and str(r.template.get("builtin","")) in LATEX_TEMPLATES { return str(r.template["builtin"]); }
    return str(r.review.get("template","classic"));
}
"""What Stack tailors: the user's uploaded LaTeX, or a confirmed import's records in its chosen design. A compiled
built-in template remains only for older resumes that have no confirmed records."""
def _resume_source(r: Resume) -> dict[str, any] {
    if r.template.get("kind")=="upload" {
        path=_file_path(r.template["files_key"]);
        if not path.exists() { raise ValueError("Your LaTeX source is unavailable. Upload it again on the Resume tab."); }
        return {**latex_unpack(path.read_bytes()),"format":"latex"};
    }
    # Confirmed PDF/DOCX imports always tailor from their current confirmed records; the chosen design only
    # changes how they render. The original upload is not read again and generated LaTeX is not reparsed.
    if r.review_confirmed and r.review.get("records") {
        composed=bank_compose(r.review["records"],r.review.get("bank_selection",[]),[_bank_view(x) for x in [root -->][?:Resume] if jid(x)!=jid(r) and (x.review.get("records") or x.review.get("kind")==BANK_KIND)]);
        return {"format":"records",**composed,"template":_record_template(r),"revision":r.review_revision,"upload_digest":r.upload_digest};
    }
    if r.template.get("kind")!="builtin" { raise ValueError("Review and confirm the imported records for "+r.name+" before tailoring."); }
    if not r.review_confirmed or not r.review.get("details",{}).get("confirmed") or r.review.get("records_source")!="details" { raise ValueError("Confirm the details for "+r.name+" to fill its built-in template."); }
    return {**fill_template(r.template["builtin"],r.review.get("values",{})),"format":"builtin"};
}
def _save_template(id: str, template: dict[str, any], files: dict[str, any]) -> dict[str, any] {
    key=str(uuid4());stored={};
    for (suffix,data) in files.items() { _write_private(key+suffix,data);stored[suffix]=key+suffix; }
    with locks.account() {
        _agent_fresh();r=_owned_resume(id);
        if r is None {
            for name in stored.values() { _file_path(name).unlink(missing_ok=True); }
            return _error("Resume not found.");
        }
        _remove_template_files(r);
        r.template={**template,"files_key":stored.get(".zip",""),"preview_key":stored.get(".pdf",""),"checked_at":time.time()};
        commit();
    }
    return bootstrap();
}
def:priv upload_resume_source(id: str, name: str, content: str, transfer_ms: float = 0.0) -> dict[str, any] {
    _agent_access();
    if not name.strip() or len(name)>160 or Path(name).suffix.lower() not in [".tex",".zip"] { return _error("Choose a .tex file or Overleaf source .zip."); }
    if len(content)>2796204 { return _error("Upload a LaTeX source of 2 MB or less."); }
    try { raw=base64.b64decode(content,validate=True); } except Exception { return _error("This file could not be read. Choose it again."); }
    if not raw or len(raw)>2097152 { return _error("Upload a LaTeX source of 2 MB or less."); }
    fingerprint=hashlib.sha256(name.encode()+raw).hexdigest();
    with locks.account() {
        _agent_fresh();r=_owned_resume(id);
        if r is None { return _error("Resume not found."); }
        current=r.processing.get("source",{});
        if current.get("fingerprint")==fingerprint { return bootstrap(); }
        key="source-"+id+"-"+fingerprint+Path(name).suffix.lower();_write_private(key,raw);
        _queue_resume(r,"source",key,fingerprint,transfer_ms,Path(name).name);
        commit();
    }
    return bootstrap();
}
def:priv use_resume_template(id: str, template: str) -> dict[str, any] {
    _agent_access();
    with locks.account() {
        _agent_fresh();r=_owned_resume(id);
        if r is None { return _error("Resume not found."); }
        if template=="" {
            _cancel_resume_work(r,"source");_remove_template_files(r);r.template={};commit();return bootstrap();
        }
        if template not in LATEX_TEMPLATES { return _error("Choose one of the built-in templates."); }
        if not r.review_confirmed { return _error("Confirm your resume details first, so Stack can fill the template."); }
        # Presentation only: no source generation is queued and the confirmed records are unchanged.
        if r.review.get("records") {
            _cancel_resume_work(r,"source");_remove_template_files(r);r.template={};
            r.review={**r.review,"template":template};r.review_revision+=1;commit();return bootstrap();
        }
        data=__import__("json").dumps({"template":template,"values":r.review.get("values",{})}).encode();
        fingerprint=hashlib.sha256(data).hexdigest();
        if r.processing.get("source",{}).get("fingerprint")==fingerprint { return bootstrap(); }
        key="template-"+id+"-"+fingerprint+".json";_write_private(key,data);
        _queue_resume(r,"source",key,fingerprint,0.0,template);
        commit();
    }
    return bootstrap();
}
def:priv read_resume_source(id: str) -> dict[str, any] {
    r=_owned_resume(id);
    if r is None { return _error("Resume not found."); }
    name=r.name;view=_resume_format(r);key=str(r.template.get("preview_key",""));
    try { source=_resume_source(r); } except ValueError as e { return _error(str(e)); }
    if source["format"]=="records" {
        try { output=record_documents(source["records"],source["template"]); }
        except ValueError as e { return _error(str(e)); }
        return {"id":id,"name":name,"format":view,"source":source,"preview":output["pdf"]};
    }
    data: bytes = b"";
    if key and _file_path(key).exists() { data=_file_path(key).read_bytes(); }
    else {
        with locks.account() {
            _agent_fresh();current=_owned_resume(id);
            if current is None { return _error("Resume not found."); }
            t=_resume_ticket(str(current.processing.get("source",{}).get("id","")));
            if t is None { return _error("The saved preview is unavailable. Upload your source again to rebuild it."); }
            if t.status in ["completed","failed"] {
                t.status="queued";t.lease="";t.lease_until=0.0;t.attempts=0;t.created_at=time.time();t.stage_at=0.0;
                _resume_progress(t,current);commit();
            }
        }
        return _error("The preview is being rebuilt. Check its processing status, then reopen the preview.");
    }
    return {"id":id,"name":name,"format":view,"preview":{"name":"Resume preview.pdf","content":base64.b64encode(data).decode()},"tex":source["files"][source["main"]].decode("utf-8")[:200000]};
}
"""The verified facts a confirmed-details resume would project from its current confirmed values, so memory can tell
facts derived from that exact revision apart from independent ones. Empty when the records do not come from details."""
def _derived_resume_facts(r: Resume) -> list[dict[str, any]] {
    if not r.review_confirmed or r.review.get("records_source")!="details" or not r.review.get("details",{}).get("confirmed") { return []; }
    try { facts=validate_facts(details_facts(jid(r),r.name,r.review.get("values",{}))); } except ValueError { return []; }
    return [{"key":f["key"],"value":f["value"],"source":f["source"]} for f in facts];
}
"""The signed-in or leased account's confirmed memory: memory bank entries, confirmed imported
resumes, verified facts and reviewed stories (agents/memory_access.py). Reads only this root's
nodes; drafts are listed as excluded. Shared by tailoring, interviews and other agent steps."""
def _memory_snapshot() -> dict[str, any] {
    resumes=[{"id":jid(r),"name":r.name,"kind":r.review.get("kind",""),"confirmed":r.review_confirmed,"revision":r.review_revision,
        "records":r.review.get("records",[]),"entry_type":r.review.get("entry_type","other"),"fields":r.review.get("fields",{}),
        "source":r.review.get("source",""),"derived_facts":_derived_resume_facts(r)} for r in [root -->][?:Resume] if r.review.get("records") or r.review.get("kind")==BANK_KIND];
    stories=[{"id":jid(s),"title":s.title,"content":s.content,"revision":s.revision} for s in [root -->][?:BehavioralStory]];
    return memory_collect(jid(root),resumes,_agent_memory().facts,stories);
}
"""Worker read of the leased owner's memory, for steps that ground model output in it."""
def:pub agent_worker_memory(token: str, id: str, owner: str, lease: str) -> dict[str, any] {
    if not _agent_system(token) { return {"error":"Worker authorization required."}; }
    with locks.account(owner) {
        _agent_fresh();
        try {
            r=_agent_leased(id,owner,lease);
            if _steps(r)[r.index] not in ["tailor","approve_resume","interview_turn","interview_coach","coach"] { return {"error":"This step cannot read the memory bank."}; }
            return _memory_snapshot();
        } except ValueError as e { return {"error":str(e)}; }
    }
}
def:pub agent_worker_resume_source(token: str, id: str, owner: str, lease: str) -> dict[str, any] {
    if not _agent_system(token) { return {"error":"Worker authorization required."}; }
    with locks.account(owner) {
        _agent_fresh();
        try {
            r=_agent_leased(id,owner,lease);
            if _steps(r)[r.index] not in ["tailor","approve_resume"] { return {"error":"This step cannot read resume sources."}; }
            resume=_owned_resume(r.context.get("resume_id",""));
            if resume is None or not _tailor_source(resume) {
                # The resume lost its LaTeX (or was deleted) after the task started. Record it so the task
                # pauses on the LaTeX step instead of asking a generic question.
                r.context={**r.context,"resume_format":""};commit();
                raise ValueError("Choose a resume for this application on the Resume tab, then try again." if resume is None else "Review and confirm the imported records for "+resume.name+" or upload its LaTeX.");
            }
            source=_resume_source(resume);
            return source if source["format"]=="records" else {**latex_encode(source),"format":source["format"]};
        } except ValueError as e { return {"error":str(e)}; }
    }
}
def:priv read_resume(id: str) -> dict[str, any] {
    r = _owned_resume(id); if r is None { return _error("Resume not found."); }
    if r.review.get("kind")==BANK_KIND { return _error("This experience has records, not an uploaded file."); }
    path = _file_path(r.file_key);
    if not path.exists() { return _error("This file is unavailable. Please upload it again."); }
    return {"name":r.name,"content":base64.b64encode(path.read_bytes()).decode(),"review":{**r.review,"revision":r.review_revision,"confirmed":r.review_confirmed}};
}
def:priv change_resume(id: str, action: str, name: str = "") -> dict[str, any] {
    r = _owned_resume(id); if r is None { return _error("Resume not found."); }
    if r.review.get("kind")==BANK_KIND { return _error("Manage this experience in the bullet bank."); }
    if action=="select" { _settings().selected_resume=id; }
    elif action=="rename" {
        if not name.strip() or len(name)>160 { return _error("Enter a name under 160 characters."); }
        r.name=name.strip();
    } elif action=="delete" {
        _cancel_resume_work(r);_file_path(r.file_key).unlink(missing_ok=True);_remove_template_files(r);_withdraw_resume_facts(r);
        if _settings().selected_resume==id { _settings().selected_resume=""; }
        for a in [root -->][?:Application] { if a.resume_id==id { a.resume_id=""; } }
        del r;
    } else { return _error("Invalid resume action."); }
    return bootstrap();
}
def:priv save_reminder(id: str, target_type: str, target_id: str, title: str, due_at: float) -> dict[str, any] {
    if not title.strip() or len(title)>160 or due_at<=time.time() { return _error("Choose a title and a future date."); }
    valid = False;
    if target_type=="application" { valid=target_id in [jid(a) for a in [root -->][?:Application]]; }
    elif target_type=="contact" { valid=target_id in [jid(c) for c in [root -->][?:Contact]]; }
    if not valid { return _error("Reminder target not found."); }
    if id {
        for r in [root -->][?:Reminder] {
            if jid(r)==id { r.title=title.strip(); r.due_at=due_at; r.done=False; return bootstrap(); }
        }
        return _error("Reminder not found.");
    }
    root ++> Reminder(target_type=target_type,target_id=target_id,title=title.strip(),due_at=due_at);
    return bootstrap();
}
def:priv change_reminder(id: str, action: str) -> dict[str, any] {
    for r in [root -->][?:Reminder] {
        if jid(r)==id {
            if action=="complete" { r.done=True; }
            elif action=="delete" { del r; }
            else { return _error("Invalid reminder action."); }
            return bootstrap();
        }
    }
    return _error("Reminder not found.");
}


"""The resume an application uses: its own, else the default, else the only one uploaded.
Jobs saved before any resume was uploaded have no resume of their own."""
def _application_resume(a: Application) -> Resume | None {
    r=_owned_resume(a.resume_id);
    if r is None { r=_owned_resume(_settings().selected_resume); }
    resumes=[r for r in [root -->][?:Resume] if r.review.get("kind")!=BANK_KIND];
    if r is None and len(resumes)==1 { r=resumes[0]; }
    return r;
}
"""What Stack tailors for this resume: "latex" (uploaded), "records" (a confirmed import, in any design), "builtin"
(an older compiled template without confirmed records), or "" when it has none.
A PDF alone is never tailored."""
def _tailor_source(r: Resume | None) -> str {
    if r is None { return ""; }
    if r.template.get("kind")=="upload" { return "latex"; }
    if r.review_confirmed {
        if r.review.get("records") { return "records"; }
        if r.template.get("kind")=="builtin" { return "builtin"; }
    }
    return "";
}
def _application_agent_context(a: Application) -> dict[str, any] {
    job=_application_job(a);p=_profile();resume=_application_resume(a);
    context={"application_id":jid(a),"job":job,"profile":{"name":p.name,"role":p.role,"location":p.location,"preferences":_match_preferences()},"resume_id":jid(resume) if resume is not None else "","resume_format":_tailor_source(resume)};
    if resume is not None {
        context["resume_name"]=resume.name;
        try {
            if _tailor_source(resume)=="records" { context["resume_text"]="\n".join(record["text"] for record in _resume_source(resume)["records"]); }
            else { context["resume_text"]=inspect_file(_file_path(resume.file_key),True)["text"]; }
        } except Exception { context["resume_text"]=""; }
    }
    return context;
}
def:priv agent_start(kind: str, target_id: str) -> dict[str, any] {
    _agent_access();
    if kind=="application" { return _error("The application assistant has been retired. Apply on the employer site yourself."); }
    with locks.account() {
        _agent_fresh();
        if kind in ["jobs","resume","autofill"] {
            for a in [root -->][?:Application] {
                if jid(a)==target_id and not a.demo {
                    job=_application_job(a);
                    if kind=="autofill" {
                        try { destination=application_url(job.get("url","")); }
                        except ValueError as e { return _error(str(e)); }
                        if not os.environ.get("STACK_BROWSER_URL","") or not os.environ.get("STACK_BROWSER_TOKEN","") { return _error("Autofill needs the isolated browser worker. Configure it before starting."); }
                        for old in [root -->][?:AgentRun] {
                            if old.kind=="autofill" and old.target_id==target_id and old.status not in ["completed","cancelled","failed"] { return _run_view(old,True); }
                        }
                        # No model, inferred facts, resume contents or credentials enter this task.
                        selected_resume=_application_resume(a);
                        profile=_profile();profile_facts=[{"key":"name","value":profile.name,"verified":True,"source":"Saved Profile name"}] if profile.onboarded and profile.name else [];
                        return _agent_start("autofill",target_id,{"application_id":jid(a),"job":job,"application_url":destination["url"],"autofill_profile":profile_facts,"resume_id":jid(selected_resume) if selected_resume is not None else "","resume_name":selected_resume.name if selected_resume is not None else ""},str(uuid4()));
                    }
                    context=_application_agent_context(a);
                    # Refuse unconfirmed or unavailable sources before queueing tailoring.
                    if kind=="resume" and not context["resume_id"] { return _error("Upload your resume on the Resume tab first."); }
                    if kind=="resume" and not context["resume_format"] { return _error("Review and confirm the imported records for "+context["resume_name"]+" or upload its LaTeX."); }
                    # Attach the resolved resume so the job shows, and keeps, the resume it was tailored from.
                    if context["resume_id"] and a.resume_id!=context["resume_id"] { a.resume_id=context["resume_id"]; }
                    return _agent_start(kind,target_id,context);
                }
            }
        } elif kind=="profile" {
            p=_profile();return _agent_start("profile","self",{"profile":{"name":p.name,"role":p.role,"location":p.location}});
        } elif kind=="network" {
            for c in [root -->][?:AgentContact] {
                if jid(c)==target_id and c.data.get("selected") and not c.data.get("stopped") { return _agent_start(kind,target_id,{"contact":c.data,"profile":{"name":_profile().name},"thread_id":c.thread_id}); }
            }
        } elif kind in ["prep","code"] {
            for p in [root -->][?:PrepSession] {
                if jid(p)==target_id {
                    if p.data.get("mode")=="interview" { return {"error":"Use the interview controls for this session."}; }
                    context={"session":p.data,"session_revision":p.revision,"problem":problem(str(p.data["problem_id"])),"test_results":[r for r in p.results if r["revision"]==p.revision]};
                    for a in [root -->][?:Application] { if jid(a)==p.data.get("application_id") { context["job"]=_application_job(a); } }
                    return _agent_start(kind,target_id,context,str(p.revision));
                }
            }
        }
    }
    return {"error":"This agent target was not found or is unavailable."};
}
"""Continues a task paused before tailoring, re-reading the job's resume after the user fixed it.
A chosen resume_id is attached to the job first."""
def:priv agent_continue_tailoring(id: str, resume_id: str = "") -> dict[str, any] {
    _agent_access();
    with locks.account() {
        _agent_fresh();r=_owned_run(id);
        if r is None { return _error("Task not found."); }
        steps=_steps(r);
        if r.status!="needs_input" or steps[min(r.index,len(steps)-1)]!="tailor" { return _error("This task is not waiting for a resume."); }
        apps=[a for a in [root -->][?:Application] if jid(a)==r.context.get("application_id",r.target_id)];
        if not apps { return _error("This saved job was removed. Start tailoring from another job."); }
        a=apps[0];
        if resume_id {
            if _owned_resume(resume_id) is None { return _error("Resume not found."); }
            a.resume_id=resume_id;
        }
        context=_application_agent_context(a);
        if context["resume_id"] { a.resume_id=context["resume_id"]; }
        r.context={**r.context,**{k:v for (k,v) in context.items() if k.startswith("resume_")}};r.updated_at=time.time();
        commit();
        if not context["resume_id"] { return _error("Upload a resume on the Resume tab first."); }
        if not context["resume_format"] { return _error("Review and confirm the imported records for "+context["resume_name"]+" or upload its LaTeX."); }
    }
    return agent_respond(id,[],False);
}

def:priv agent_linkedin_profile(url: str = "", target_role: str | None = None) -> dict[str, any] {
    if os.environ.get("STACK_LINKEDIN_ENABLED", "1") != "1" { return _error("LinkedIn review is unavailable."); }
    with locks.account() {
        _agent_fresh();p=_profile_data();
        if url { p.linkedin_url=profile_url(url); }
        if target_role is not None and target_role!="None" { p.linkedin_target_role=target_role.strip(); }
        commit();return {"url":p.linkedin_url,"target_role":p.linkedin_target_role,"model_selection":_agent_memory().model_selection};
    }
}

def:priv agent_linkedin_start(url: str = "", target_role: str = "") -> dict[str, any] {
    saved=agent_linkedin_profile(url,target_role);
    if saved.get("error") { return saved; }
    with locks.account() {
        _agent_fresh();now=time.time();
        r=root ++> AgentRun(workflow_version=2,kind="linkedin",target_id="self",
            context={"linkedin_url":saved["url"],"target_role":saved["target_role"]},
            model_selection=_agent_memory().model_selection,created_at=now,updated_at=now,key=str(uuid4()));
        id=jid(r);commit();
    }
    return _linkedin_execute(id);
}
"""Editable sections for an imported resume: the raw records plus structured details over immutable parser evidence."""
def _resume_review(r: Resume) -> dict[str, any] {
    plain={k:v for (k,v) in r.review.items() if k not in ["details","values"]};
    trusted=r.review.get("records_source","records") if r.review_confirmed else "";
    return {**plain,**details_view(r.review),"revision":r.review_revision,"confirmed":r.review_confirmed,"trusted_source":trusted,"processing":r.processing.get("import",{})};
}
def:priv agent_extract_resume(id: str) -> dict[str, any] {
    _agent_access();
    with locks.account() {
        _agent_fresh();r=_owned_resume(id);
        if r is None { return _error("Resume not found."); }
        if r.review.get("records") {
            # Uploads made before structured extraction get one details-only parse; reviewed records stay untouched.
            current=r.processing.get("import",{}).get("status","completed");
            if not r.review.get("details") and not r.review.get("details_error") and current=="completed" and Path(r.file_key).suffix in [".pdf",".docx"] {
                _queue_resume(r,"import",r.file_key,r.upload_digest,0.0,r.name);commit();
            }
            return _resume_review(r);
        }
        if not r.processing.get("import") { _queue_resume(r,"import",r.file_key,r.upload_digest,0.0,r.name);commit(); }
        return {"processing":r.processing.get("import",{}),"revision":r.review_revision,"confirmed":False,**details_view({}),"trusted_source":""};
    }
}

"""Save edited imported records with optimistic revision checks and explicit confirmation."""
def:priv resume_save_records(id: str, revision: int, records: list[dict[str, any]], confirm: bool = False, template: str = "classic") -> dict[str, any] {
    _agent_access();
    if template not in LATEX_TEMPLATES { return _error("Choose one of the built-in templates."); }
    try { checked=validate_records(records); } except ValueError as e { return _error(str(e)); }
    with locks.account() {
        _agent_fresh();r=_owned_resume(id);
        if r is None { return _error("Resume not found."); }
        if r.review_revision!=revision { return _error("Resume review changed. Reload it before saving."); }
        if not r.review.get("imported_records") { return _error("Wait for resume import before reviewing its records."); }
        history=r.review.get("record_history",[]);
        if not history {
            history=[{"revision":revision,"records":r.review["records"],"confirmed":r.review_confirmed,
                "source":"Previously reviewed import: "+r.name,"saved_at":r.review.get("confirmed_at",0.0)}];
        }
        if len(history)>=100 { return _error("This resume has 100 record revisions. Export before importing a new copy."); }
        _cancel_resume_work(r,"import");
        _invalidate_builtin_resume(r);
        r.review={**r.review,"records":checked,"template":template,"confirmed_at":time.time() if confirm else 0.0,"records_source":"records",
            "record_history":history+[{"revision":revision+1,"records":checked,"confirmed":confirm,"source":"User-reviewed import: "+r.name,"saved_at":time.time()}]};
        # Raw records and structured details are separate versions; the latest explicit confirmation is the only trusted one.
        if isinstance(r.review.get("details"),dict) { r.review["details"]={**r.review["details"],"confirmed":False,"confirmed_at":0.0}; }
        _withdraw_resume_facts(r);
        r.review_revision+=1;r.review_confirmed=confirm;commit();
        return {**{k:v for (k,v) in r.review.items() if k not in ["details","values"]},"revision":r.review_revision,"confirmed":r.review_confirmed,"trusted_source":"records" if confirm else ""};
    }
}

def:priv story_sources() -> dict[str, any] {
    _agent_access();sources=[];
    for r in [root -->][?:Resume] {
        if r.review_confirmed and (r.review.get("records") or r.review.get("kind")==BANK_KIND) {
            lines: list[str]=([r.name]+bank_context(r.review) if r.review.get("schema_version")==1 and r.review.get("fields") else [])+[record["text"] for record in r.review.get("records",[])];
            sources.append({"key":"resume:"+jid(r),"kind":"reviewed_resume_records","revision":digest({"revision":r.review_revision,"records":r.review.get("records",[])}),
                "text":"\n".join(lines),"resume_id":jid(r),"provenance":r.review.get("source","User-confirmed imported resume records"),"review_revision":r.review_revision});
        }
    }
    for f in _agent_memory().facts {
        if f.get("verified") and str(f["key"]).startswith("resume.") {
            sources.append({"key":"fact:"+f["key"],"kind":"reviewed_resume_fact","revision":digest(f),"text":f["value"],"resume_id":f.get("resume_id",""),"provenance":f.get("source","")});
        }
    }
    for r in TranscriptionStore().list(jid(root)) {
        if r["status"]=="completed" and r["transcript"].strip() {
            sources.append({"key":"recording:"+r["id"],"kind":"recorded_answer","revision":str(r["revision"]),"text":r["transcript"],"original_transcript":r["original_transcript"],"model":r["model"]});
        }
    }
    return {"sources":sources};
}

def:priv story_create(source_key: str, source_revision: str, excerpt: str, title: str, reviewed_single_event: bool = False) -> dict[str, any] {
    _agent_access();
    if not reviewed_single_event { return _error("Review the excerpt and confirm it describes one event before saving a story."); }
    if not title.strip() or len(title)>160 or not excerpt.strip() or len(excerpt)>8000 { return _error("Use a title under 160 characters and a single event excerpt under 8,000 characters."); }
    with locks.account() {
        _agent_fresh();sources=[s for s in story_sources()["sources"] if s["key"]==source_key];
        if not sources or sources[0]["revision"]!=source_revision { return _error("The source changed or is unavailable. Review its current version."); }
        source=sources[0];
        if excerpt not in source["text"] { return _error("Select an exact excerpt from the reviewed source."); }
        source={**source,"text":excerpt,"full_text":source["text"],"reviewed_single_event":True,"reviewed_at":time.time()};
        s=root ++> BehavioralStory(title=title.strip(),source=source,content=empty_story(source),created_at=time.time(),updated_at=time.time());
        commit();return story_get(jid(s));
    }
}

def _withdraw_resume_facts(r: Resume) -> None {
    m=_agent_memory();keep=[f for f in m.facts if not is_resume_fact(f,jid(r))];
    if len(keep)!=len(m.facts) { m.facts=keep;m.revision+=1; }
}
"""Withdraw previews and work generated from earlier details, preserving uploaded LaTeX sources."""
def _invalidate_builtin_resume(r: Resume) -> None {
    t=_resume_ticket(str(r.processing.get("source",{}).get("id","")));
    if t is not None and Path(t.input_key).suffix==".json" { _cancel_resume_work(r,"source"); }
    if r.template.get("kind")=="builtin" { _remove_template_files(r);r.template={}; }
}
"""Replace a resume's editable details with the complete map sent. Absent fields are deleted and indices renumbered.
Confirming makes these details the trusted resume (records and facts); any draft withdraws both."""
def:priv resume_save_details(id: str, revision: int, values: dict[str, any], confirm: bool = False) -> dict[str, any] {
    _agent_access();
    with locks.account() {
        _agent_fresh();r=_owned_resume(id);
        if r is None { return _error("Resume not found."); }
        if r.review_revision!=revision { return _error("Resume review changed. Reload it before saving."); }
        if not r.review.get("records") { return _error("Wait for resume import before editing its details."); }
        try {
            review=details_save(r.review,values,bool(confirm),revision,time.time(),r.name);
            facts=validate_facts(details_facts(jid(r),r.name,review["values"])) if confirm else [];
        } except ValueError as e { return _error(str(e)); }
        _cancel_resume_work(r,"import");
        _invalidate_builtin_resume(r);
        _withdraw_resume_facts(r);
        if facts { m=_agent_memory();m.facts=m.facts+facts;m.revision+=1; }
        r.review=dict(review);r.review_revision=revision+1;r.review_confirmed=bool(confirm);commit();
        return _resume_review(r);
    }
}

def _browser_run(id: str) -> AgentRun | None {
    r=_owned_run(id);
    if r is not None and r.kind=="linkedin" { return r; }
    _agent_access();
    if r is None or r.kind not in ["linkedin","autofill"] or r.status in ["completed","cancelled","failed"] { return None; }
    if r.kind=="linkedin" and r.index!=0 { return None; }
    return r;
}
def:priv agent_browser_subscribe(id: str) -> dict[str, any] {
    r=_owned_run(id);
    if r is not None and r.kind=="linkedin" {
        grant=browser_worker.browser_call("subscribe",{"owner":jid(root),"id":id,"linkedin":True});
        return {"ticket":grant["ticket"],"url":(os.environ.get("STACK_BROWSER_URL") or "http://127.0.0.1:8011").rstrip("/")+"/linkedin/stream","linkedin":True};
    }
    if _browser_run(id) is None { return {"error":"This task has no active browser."}; }
    try {
        grant=browser_worker.browser_call("subscribe",{"owner":jid(root),"id":id},5);
        return {"ticket":grant["ticket"],"url":os.environ["STACK_BROWSER_URL"].rstrip("/")+"/stream"};
    } except Exception { return {"error":"The browser stream is unavailable. Reconnect to try again."}; }
}
def _linkedin_browser_control(r: AgentRun, action: str, generation: int, controller: str, instance: str) -> dict[str, any] {
    id=jid(r);
    state=browser_worker.browser_call("control",{"owner":jid(root),"id":id,"action":action,
        "generation":generation,"controller":controller,"instance":instance,"linkedin":True});
    if action=="resume" { return {**_linkedin_execute(id),"control":state}; }
    with locks.account() {
        _agent_fresh();r=_owned_run(id) as AgentRun;
        if action=="take" { r.status="paused";r.message="You have browser control"; }
        elif action=="stop" { r.status="cancelled";r.message="Cancelled"; }
        commit();return {**_run_view(r,True),"control":state};
    }
}
def:priv agent_browser_control(id: str, action: str, generation: int = -1, controller: str = "", instance: str = "") -> dict[str, any] {
    selected=_owned_run(id);
    if selected is not None and selected.kind=="linkedin" { return _linkedin_browser_control(selected,action,generation,controller,instance); }
    _agent_access();r=_owned_run(id);
    if r is None or r.kind not in ["linkedin","autofill"] { return {"error":"This task has no browser."}; }
    if action=="stop" {
        result=agent_cancel(id);
        try { result["control"]=browser_worker.browser_call("control",{"owner":jid(root),"id":id,"action":"status"},2); }
        except Exception { result["control"]={"mode":"stopping","generation":generation}; }
        return result;
    }
    if _browser_run(id) is None { return {"error":"This browser task has ended."}; }
    if action not in ["take","resume","status"] { return {"error":"Unknown browser control."}; }
    if action=="take" and [a for a in [root -->][?:AgentAction] if a.run_id==id and a.status=="intent"] { return {"error":"An approved action is already being sent. Wait for its receipt before taking control."}; }
    previous=r.context.get("browser_return",r.status);
    if action=="take" {
        with locks.account() {
            _agent_fresh();r=_browser_run(id);
            if r is None { return {"error":"This browser step has ended."}; }
            if [a for a in [root -->][?:AgentAction] if a.run_id==id and a.status=="intent"] { return {"error":"Wait for the approved action's receipt before taking control."}; }
            previous=r.context.get("browser_return",r.status);r.context["browser_return"]=previous;
            r.status="paused";r.lease="";r.lease_until=0.0;commit();
        }
    }
    try { state=browser_worker.browser_call("control",{"owner":jid(root),"id":id,"action":action,"generation":generation,"controller":controller,"instance":instance},5); }
    except ValueError as e { return {"error":str(e)}; }
    except Exception { return {"error":"Control could not be confirmed. Reconnect before sending input."}; }
    with locks.account() {
        _agent_fresh();r=_owned_run(id);
        if r is None or r.status in ["completed","cancelled","failed"] or (r.kind=="linkedin" and r.index!=0) { return {"error":"The browser step ended while control was changing."}; }
        if action in ["take","resume"] and r.context.get("browser_instance","")==state["instance"] and r.context.get("browser_generation",0)>state["generation"] { return {"error":"Browser control changed while this request was finishing. Reconnect before continuing."}; }
        if action in ["take","resume"] { r.context["browser_generation"]=state["generation"];r.context["browser_instance"]=state["instance"]; }
        if action=="take" {
            r.context["browser_return"]=previous;r.status="paused";r.lease="";r.lease_until=0.0;
            r.message="Pausing browser activity. Your controls unlock when the browser confirms.";
        } elif action=="resume" {
            if r.status!="paused" { return {"error":"This task is not paused for browser control."}; }
            r.status=previous if previous in ["review","uncertain"] else "needs_input" if any(q["key"]!="browser" for q in r.requests) else "queued";
            if r.kind=="autofill" { r.status="queued"; }
            if r.status=="queued" { r.requests=[];r.attempts=0;r.next_at=0.0; }
            r.context.pop("browser_return",None);r.message="Browser returned to the agent.";
        }
        for t in [root.shared -->][?:AgentTicket] { if t.run_id==id { t.state=r.status;t.due_at=0.0; } }
        commit();return {**_run_view(r,True),"control":state};
    }
}
def:priv agent_browser(id: str, event: dict[str, any]) -> dict[str, any] {
    selected=_owned_run(id);
    if selected is not None and selected.kind=="linkedin" {
        kind=event.get("type","snapshot");
        if kind in ["take","resume","stop"] { return _linkedin_browser_control(selected,kind,event.get("generation",-1),event.get("controller",""),event.get("instance","")); }
        identity={"owner":jid(root),"id":id,"linkedin":True};
        result=browser_worker.browser_call("frame" if kind=="snapshot" else "handoff",{**identity,"event":event});
        result["control"]=browser_worker.browser_call("control",{**identity,"action":"status"});
        return result;
    }
    r=_browser_run(id);
    if r is None { return {"error":"This task has no active browser session."}; }
    kind=event.get("type","snapshot");
    if kind in ["take","resume","stop"] { return agent_browser_control(id,kind,event.get("generation",-1),event.get("controller",""),event.get("instance","")); }
    if kind!="snapshot" and r.status!="paused" { return {"error":"Take control before using the browser."}; }
    if kind=="upload_resume" {
        if r.kind!="autofill" { return _error("This task does not support application resume upload."); }
        selected_resume=_owned_resume(r.context.get("resume_id",""));
        if selected_resume is None or selected_resume.size>8*1024*1024 { return _error("Choose a PDF or DOCX resume up to 8 MB for this application, then start a new autofill task."); }
        document=read_resume(jid(selected_resume));
        if document.get("error") { return document; }
        # Never accept client-supplied file bytes or a cross-account resume ID.
        # Display names can be renamed; the validated stored extension remains authoritative.
        suffix=Path(selected_resume.file_key).suffix.lower();
        if suffix not in [".pdf",".docx"] { return _error("This application needs an uploaded PDF or DOCX resume."); }
        upload_name=Path(str(document["name"]).replace("\\","/")).stem+suffix;
        event={**event,"document":{"name":upload_name,"content":document["content"]}};
    }
    try {
        identity={"owner":jid(root),"id":id};
        result=browser_worker.browser_call("frame" if kind=="snapshot" else "handoff",{**identity,"event":event},10);
        result["control"]=browser_worker.browser_call("control",{**identity,"action":"status"},2);
        return result;
    } except ValueError as e { return {"error":str(e)}; }
    except Exception { return {"error":"Stack could not confirm browser input. Reconnect before continuing."}; }
}
def:pub agent_finish(token: str, id: str, owner: str, lease: str, result: dict[str, any]) -> dict[str, any] {
    if not _agent_system(token) { return {"error":"Worker authorization required."}; }
    created="";
    with locks.account(owner) {
        output=_agent_complete(token,id,owner,lease,result);
        if output.get("error") { return output; }
        _agent_owner(owner);r=_owned_run(id);
        if r is None { return output; }
        _project_agent(r);_notify_agent(r);created=_save_tailored(r);output=_run_view(r,True);
        commit();
    }
    # Parsing takes a second or two, so it runs after the lock is released.
    if created { _check_tailored(created); }
    return output;
}
def _notify_agent(r: AgentRun) -> None {
    if r.status not in ["needs_input","failed","uncertain","review","blocked"] and not (r.kind=="calendar" and r.status=="completed") { return; }
    # Read the preference without profile initialization aborting the pending completion.
    profiles=[root -->][?:Profile];
    if profiles and not profiles[0].notifications { return; }
    key=digest([jid(r),r.status,r.index]);
    if not [n for n in [root -->][?:AgentNotification] if n.key==key] { root ++> AgentNotification(key=key,run_id=jid(r)); }
}
def _create_study_plan(application_id: str) -> list[dict[str, any]] {
    applications=[a for a in [root -->][?:Application] if jid(a)==application_id and not a.demo];
    if not applications { return []; }
    feedback=[f["data"] for p in [root -->][?:PrepSession] if p.data.get("mode")!="interview" for f in p.feedback[-1:]];
    recommendations=study_plan(_application_job(applications[0]),feedback);out=[];
    for item in recommendations {
        existing=[p for p in [root -->][?:PrepSession] if p.data.get("mode")!="interview" and p.data.get("application_id")==application_id and p.data["problem_id"]==item["problem_id"]];
        if existing { session=existing[0]; }
        else {
            spec=problem(str(item["problem_id"]));data=validate_session({"problem_id":item["problem_id"],"language":item["language"],"code":spec.get("starter",{}).get(item["language"],"")});data["application_id"]=application_id;
            session=root ++> PrepSession(data=data,created_at=time.time(),updated_at=time.time());
        }
        out.append({**item,"session_id":jid(session)});
    }
    return out;
}
def:priv prep_for_application(application_id: str) -> dict[str, any] {
    _agent_access();
    with locks.account() { _agent_fresh();result=_create_study_plan(application_id);commit();return {"plan":result}; }
}
def _mail_context() -> dict[str, any] {
    applications=[];
    for a in [root -->][?:Application] {
        if not a.demo { job=_application_job(a);applications.append({"id":jid(a),"job":{"company":str(job.get("company","")),"title":str(job.get("title",""))}}); }
    }
    owned={a["id"] for a in applications};threads: dict[str, any]={};
    for e in [root -->][?:AgentEvent] {
        if e.data.get("application_id") in owned and not e.data.get("ambiguous") and e.data.get("thread_id") {
            key=e.data["thread_id"];threads[key]=list(set(threads.get(key,[])+[e.data["application_id"]]));
        }
    }
    return {"applications":applications,"contacts":[{"email":str(c.data.get("email",""))} for c in [root -->][?:AgentContact]],"interviews":[{"key":i.key,"application_id":i.application_id} for i in [root -->][?:AgentInterview]],"threads":{k:v[0] for (k,v) in threads.items() if len(v)==1}};
}
def:priv gmail_scan_status() -> dict[str, any] {
    _agent_access();runs=[r for r in [root --> [?:AgentRun, -created_at]] if r.kind=="sync" and r.context.get("manual_scan")];
    latest=runs[0] if runs else None;
    return {"scan":_run_view(latest) if latest is not None else {},"reviews":[{"id":jid(e),**e.data} for e in [root -->][?:AgentEvent] if e.data.get("discovery") and e.data.get("ambiguous") and not e.data.get("resolved")]};
}
def:priv gmail_scan_start(since: float) -> dict[str, any] {
    _agent_access();
    try { since=mail_scan.validate_since(since); } except ValueError as exc { return {"error":str(exc)}; }
    with locks.account() {
        _agent_fresh();m=_agent_memory();connections=[c for c in [root -->][?:AgentConnection] if c.tracks_mail(m.policy)];
        if not connections { return {"error":"Connect Gmail before starting a scan."}; }
        active=[r for r in [root -->][?:AgentRun] if r.kind=="sync" and r.context.get("manual_scan") and r.status in ["queued","running"]];
        if not active {
            c=connections[0];context={**_mail_context(),"manual_scan":True,"since":since,"until":time.time(),"scan_cursor":"","scanned":0,"imported":0,"updated":0,"to_review":0,"connection_id":jid(c),"connection_generation":c.generation,
                "known_messages":[e.key for e in [root -->][?:AgentEvent] if (e.data.get("application_id") and not e.data.get("ambiguous")) or e.data.get("dismissed")]};
            _agent_start("sync","google",context,str(uuid4()),False);commit();
        }
    }
    return gmail_scan_status();
}
def:priv gmail_scan_dismiss(id: str) -> dict[str, any] {
    _agent_access();
    with locks.account() {
        _agent_fresh();events=[e for e in [root -->][?:AgentEvent] if jid(e)==id and e.data.get("discovery")];
        if not events { return {"error":"This message was not found."}; }
        e=events[0];
        if e.data.get("ambiguous") { e.data={**e.data,"resolved":True,"ambiguous":False,"dismissed":True};commit(); }
    }
    return gmail_scan_status();
}
def _mail_application(event: dict[str, any]) -> Application | None {
    apps=[a for a in [root -->][?:Application] if not a.demo];
    if event.get("application_id") { return next((a for a in apps if jid(a)==event["application_id"]),None); }
    d=event.get("discovery",{});
    if not d.get("confirmed") { return None; }
    company=str(d.get("company",""));title=str(d.get("title",""));reference=str(d.get("reference",""));
    matches=[];
    for a in apps {
        job=_application_job(a);
        if mail_scan.identity(company,title)[:2]==mail_scan.identity(str(job.get("company","")),str(job.get("title","")))[:2] {
            existing_reference=str(a.snapshot.get("gmail_reference",job.get("gmail_reference","")));
            if reference and existing_reference and mail_scan.identity("","",reference)[2]!=mail_scan.identity("","",existing_reference)[2] { continue; }
            matches.append(a);
        }
    }
    if len(matches)>1 { return None; }
    if matches {
        a=matches[0];
        if a.snapshot.get("gmail_import") { a.created_at=min(a.created_at,float(event["at"])); }
        if reference { a.snapshot={**a.snapshot,"gmail_reference":reference}; }
        return a;
    }
    job=mail_scan.snapshot(company,title,reference,str(event.get("thread_id","")));
    return root ++> Application(job_id=job["id"],created_at=float(event["at"]),demo=False,snapshot=job);
}
def _project_mail_scan(r: AgentRun) -> None {
    connections=[c for c in [root -->][?:AgentConnection] if jid(c)==r.context.get("connection_id") and c.generation==r.context.get("connection_generation") and c.tracks_mail(_agent_memory().policy)];
    if not connections { r.status="cancelled";r.message="Gmail changed during this scan. Start a new scan.";return; }
    artifact=r.artifacts.get("sync",{});events=artifact.get("events",[]);
    try {
        if type(artifact.get("done")) is not bool or type(artifact.get("scanned")) is not int or not 0<=artifact["scanned"]<=1 or not isinstance(events,list) or len(events)>1 or not isinstance(artifact.get("scan_cursor"),str) or (not artifact["done"] and not artifact["scan_cursor"]) { raise ValueError("Gmail returned an invalid scan page. Start a new scan."); }
        for event in events {
            if not str(event.get("key","")) or not r.context["since"]<=float(event.get("at",-1))<=r.context["until"] { raise ValueError("Gmail returned a message outside the scan dates."); }
            if event.get("discovery") {
                d=event["discovery"];checked=mail_scan.validate_discovery({**d,"decision":"confirmed" if d.get("confirmed") else "uncertain"},str(event.get("excerpt","")));
                event["discovery"]=checked;event["ambiguous"]=not checked["confirmed"];event["status"]=checked["status"];event["quote"]=checked["quote"];
            }
        }
    } except (ValueError,TypeError,KeyError) as exc { r.status="failed";r.index=0;r.message=str(exc);return; }
    for event in events {
        previous=[e for e in [root -->][?:AgentEvent] if e.key==event["key"]];
        if previous and not previous[0].data.get("ambiguous") { continue; }
        existing={jid(a) for a in [root -->][?:Application]};a=_mail_application(event);
        event["scan_id"]=jid(r);
        if a is not None {
            event["application_id"]=jid(a);event["ambiguous"]=False;
            field="updated" if jid(a) in existing else "imported";r.context[field]=int(r.context.get(field,0))+1;
        } else { event["ambiguous"]=True;r.context["to_review"]=int(r.context.get("to_review",0))+1; }
        if previous { previous[0].data=event; }
        else { root ++> AgentEvent(key=str(event["key"]),data=event,created_at=time.time()); }
        _apply_confirmed_mail(event);
    }
    r.context["scanned"]=int(r.context.get("scanned",0))+artifact["scanned"];r.context["scan_cursor"]=artifact["scan_cursor"];
    r.context.update(_mail_context());r.projected=artifact["done"];
    if not artifact["done"] { r.index=0;r.status="queued";r.attempts=0;r.next_at=0; }
    r.message="Scan complete" if artifact["done"] else "Scanning email";
    for t in [root.shared -->][?:AgentTicket] { if t.run_id==jid(r) { t.state=r.status;t.due_at=time.time() if r.status=="queued" else 0; } }
}
def _apply_confirmed_mail(event: dict[str, any]) -> None {
    if not event.get("ambiguous") {
        if event.get("calendar") {
            calendar_event=event["calendar"];existing=[i for i in [root -->][?:AgentInterview] if i.key==calendar_event["uid"]];
            if existing { interview=existing[0];if float(event["at"])>interview.updated_at { interview.event=calendar_event;interview.updated_at=float(event["at"]); } }
            else { interview=root ++> AgentInterview(key=str(calendar_event["uid"]),application_id=str(event["application_id"]),event=calendar_event,updated_at=float(event["at"])); }
            interview.study_plan=_create_study_plan(str(event["application_id"]));
            _agent_start("calendar",jid(interview),{"event":interview.event},str(interview.updated_at),False);
        }
        for a in [root -->][?:Application] {
            if jid(a)==event.get("application_id") and not a.demo {
                status=str(event["status"]);
                if status in mail_scan.STATUSES {
                    if not any(h.get("message_id")==event.get("key") for h in a.history) { a.history=sorted(a.history+[{"status":status,"at":float(event["at"]),"source":"Gmail","evidence":event["quote"],"message_id":event.get("key","")}],key=lambda (h: dict[str, any]) { h["at"]; }); }
                    if event["at"]>a.status_at and not (status=="Submitted" and a.status in ["Assessment","Interview","Offer","Rejected"]) { a.status=status;a.status_at=float(event["at"]); }
                }
            }
        }
    }
}
def _project_agent(r: AgentRun) -> None {
    if r.projected or r.status!="completed" { return; }
    if r.kind=="sync" and r.context.get("manual_scan") { _project_mail_scan(r);return; }
    if r.status=="completed" and r.kind=="network" {
        for c in [root -->][?:AgentContact] {
            if jid(c)==r.target_id {
                c.thread_id=str(r.artifacts.get("send",{}).get("thread_id",""));
                if r.context.get("followup") { c.followups+=1; }
                c.next_at=time.time()+int(_agent_memory().policy.get("followup_days",7))*86400 if c.thread_id else 0.0;
            }
        }
    }
    if r.status=="completed" and r.kind=="calendar" {
        for c in [root -->][?:AgentConnection] { if c.provider=="google" and r.artifacts["calendar"].get("calendar_id") { c.calendar_id=str(r.artifacts["calendar"]["calendar_id"]); } }
        for i in [root -->][?:AgentInterview] { if jid(i)==r.target_id { i.calendar_receipt=str(r.artifacts["calendar"]["receipt"]); } }
    }
    if r.status=="completed" and r.kind=="sync" {
        artifact=r.artifacts.get("sync",{});
        for c in [root -->][?:AgentConnection] { if c.provider=="google" { c.checkpoint=__import__("json").dumps(artifact.get("checkpoint",{})); } }
        for event in artifact.get("events",[]) {
            if [e for e in [root -->][?:AgentEvent] if e.key==event["key"]] { continue; }
            root ++> AgentEvent(key=str(event["key"]),data=event,created_at=time.time());
            for c in [root -->][?:AgentContact] { if c.data.get("email")==event.get("sender") { c.data["stopped"]=True;c.next_at=0; } }
            _apply_confirmed_mail(event);
        }
    }
    r.projected=True;
}
def:pub agent_schedule(token: str, wake_key: str = "") -> dict[str, any] {
    if not _agent_system(token) { return {"error":"Worker authorization required."}; }
    with locks.sweep() {
        _agent_fresh();accounts=[a.owner for a in [root.shared -->][?:AgentAdmission]];count=0;
        for owner in accounts {
            commit();_agent_owner(owner);m=_agent_memory();
            if m.deleted { continue; }
            for r in [root -->][?:AgentRun] {
                if r.kind=="live" and r.status in ["waiting","running"] and r.lease_until<time.time() { r.status="failed";r.lease="";r.message="Live interview expired. Its reserved budget is retained."; }
                _project_agent(r);_notify_agent(r);
            }
            try { _agent_access(); } except ValueError { continue; }
            # Connecting Gmail enables read-only tracking independently of outbound rules.
            if any(c.tracks_mail(m.policy) for c in [root -->][?:AgentConnection]) {
                context=_mail_context();
                _agent_start("sync","google",context,"push:"+wake_key if wake_key else str(int(time.time()/300)));count+=1;
            }
            if not m.policy.get("enabled") or m.policy.get("expires_at",0)<time.time() { continue; }
            if m.policy.get("analyze_top_matches") {
                today=time.time()-86400;recent=[r for r in [root -->][?:AgentRun] if r.kind=="jobs" and r.created_at>today];
                if len(recent)<3 {
                    # The sweep's stored matches; never recompute inside this write transaction.
                    for candidate in _stored_match_ids()[:max(0,3-len(recent))] {
                        job=_catalog_job(candidate);p=_profile();
                        if job { _agent_start("jobs","job:"+candidate,{"job":job,"profile":{"name":p.name,"role":p.role,"preferences":_match_preferences()},"resume_id":_settings().selected_resume}); }
                    }
                }
            }
            for c in [root -->][?:AgentContact] {
                if c.next_at and c.next_at<=time.time() and c.data.get("selected") and not c.data.get("stopped") and c.followups<int(m.policy.get("followup_limit",0)) {
                    _agent_start("network",jid(c),{"contact":c.data,"thread_id":c.thread_id,"followup":True,"profile":{"name":_profile().name}},"followup-"+str(c.followups));
                }
            }
        }
        commit();return {"scheduled":count};
    }
}


def _features() -> list[dict[str, any]] {
    m=_agent_memory();c=config();scopes=[];
    for connection in [root -->][?:AgentConnection] {
        if connection.provider=="google" and connection.state=="connected" { scopes=[k for (k,v) in SCOPES.items() if v in connection.scopes]; }
    }
    try { voice_settings();voice_error=""; } except ValueError as e { voice_error=str(e); }
    if not voice_error and not (c["monthly_cents"]>0 and c["user_monthly_cents"]>0) { voice_error="Live interviews need an API budget; subscription providers cannot run them."; }
    facts=m.facts;real=[a for a in [root -->][?:Application] if not a.demo];
    # The resume a newly tailored job uses; see _application_resume.
    default_resume=_owned_resume(_settings().selected_resume);resumes=[r for r in [root -->][?:Resume] if r.review.get("kind")!=BANK_KIND];
    if default_resume is None and len(resumes)==1 { default_resume=resumes[0]; }
    return feature_status({
        "now":time.time(),"policy":m.policy,"model":model_status(jid(root),m.model_selection),"google_scopes":scopes,"google_tracking":any(c.tracks_mail(m.policy) for c in [root -->][?:AgentConnection]),
        "google_client":bool(os.environ.get("GOOGLE_CLIENT_ID","")) and os.environ.get("GOOGLE_REDIRECT_URI","").startswith("https://"),
        "browser":bool(os.environ.get("STACK_BROWSER_URL","")) and bool(os.environ.get("STACK_BROWSER_TOKEN","")),
        "sandbox":bool(os.environ.get("STACK_SANDBOX_URL","")) or c["sandbox_available"],"voice_error":voice_error,"web_url":c["web_url"],
        "operator_limits":c["action_daily_limits"],
        "resumes":len(resumes),"applications":len(real),
        "tailor_source":_tailor_source(default_resume),"tailor_resume":default_resume.name if default_resume is not None else "",
        "resume_facts":len([f for f in facts if f.get("verified") and str(f["key"]).startswith("resume.")]),
        "verified_facts":len([f for f in facts if f.get("verified")]),
        "contacts_selected":len([x for x in [root -->][?:AgentContact] if x.data.get("selected") and not x.data.get("stopped")])
    });
}
def:priv agent_features() -> dict[str, any] { _agent_access();return {"features":_features()}; }

def _export_resume(r: Resume) -> dict[str, any] {
    if r.review.get("kind")==BANK_KIND { return {**_bank_view(r),"review":r.review,"created_at":r.created_at,"supporting_document":resume_bank_attachment(jid(r)) if r.file_key else {}}; }
    out={"id":jid(r),**read_resume(jid(r)),"format":_resume_format(r)};
    if r.template {
        try {
            source=_resume_source(r);
            if source["format"]!="records" { out["source"]=latex_encode(source); }
        } except ValueError as e { out["source_error"]=str(e); }
    }
    return out;
}
def:priv account_export() -> dict[str, any] {
    _agent_access();return {"account":bootstrap(),"agents":agent_export(),"stories":story_list()["stories"],"recordings":TranscriptionStore().list(jid(root)),"resumes":[_export_resume(r) for r in [root -->][?:Resume]],"tailored_resumes":[read_tailored_resume(jid(x)) for x in [root -->][?:TailoredResume]]};
}
def:priv account_delete(username: str = "", password: str = "") -> dict[str, any] {
    manager=__import__("jaclang.server.identity.user_manager",fromlist=["UserManager"]).UserManager();
    if username or password {
        user=manager.authenticate(username,password);
        if not user or manager.get_root_id(user["user_id"])!=jid(root) { return {"error":"This sign-in belongs to another account."}; }
        return _delete_verified_account(user["user_id"]);
    }
    user_id=accounts.user_for_root(jid(root));
    if not user_id { return {"error":"Sign in before deleting your account."}; }
    return _delete_verified_account(str(user_id));
}

def _delete_verified_account(user_id: str) -> dict[str, any] {
    manager=__import__("jaclang.server.identity.user_manager",fromlist=["UserManager"]).UserManager();
    if manager.get_root_id(user_id)!=jid(root) { return {"error":"This account could not be confirmed."}; }
    with locks.account() {
        _agent_fresh();owner=jid(root);m=_agent_memory();m.deleted=True;m.policy={"enabled":False};m.facts=[];m.admitted=False;
        for r in [root -->][?:AgentRun] { r.lease="";r.status="cancelled"; }
        for t in [root.shared -->][?:AgentTicket] { if t.owner==owner { del t; } }
        commit();
        try { apple_auth.revoke_account(user_id); }
        except Exception { return {"error":"Could not disconnect Apple. Please retry account deletion."}; }
        for c in [root -->][?:AgentConnection] {
            if c.sealed {
                try { __import__("agents.google",fromlist=["revoke"]).revoke(__import__("agents.security",fromlist=["unseal"]).unseal(c.sealed)); }
                except Exception { return {"error":"Could not disconnect Google. Please retry account deletion."}; }
            }
        }
        if os.environ.get("STACK_BROWSER_URL","") {
            try {
                cleared=importlib.import_module("agents.worker").browser_call("purge",{"owner":owner});
                if not cleared.get("purged") { return {"error":"Could not clear browser data. Please retry account deletion."}; }
            }
            except Exception { return {"error":"Could not clear browser data. Please retry account deletion."}; }
        }
        for r in [root -->][?:Resume] { _cancel_resume_work(r);if r.file_key { _file_path(r.file_key).unlink(missing_ok=True); }_remove_template_files(r); }
        for x in [root -->][?:TailoredResume] {
            _file_path(x.pdf_key).unlink(missing_ok=True);
            if x.docx_key { _file_path(x.docx_key).unlink(missing_ok=True); }
        }
        for n in [root -->] { if jid(n)!=jid(m) { del n; } }
        TranscriptionStore().delete_owner(owner);
        accounts.purge_files(owner);
        commit();
        try { accounts.delete_identity(manager,user_id,owner); }
        except Exception { return {"error":"Account cleanup could not finish. Please try again."}; }
        return {"deleted":True};
    }
}


def:priv agent_resolve_event(id: str, application_id: str, status: str, company: str = "", title: str = "") -> dict[str, any] {
    _agent_access();
    if status not in mail_scan.STATUSES { return {"error":"Choose the status confirmed by this message."}; }
    with locks.account() {
        _agent_fresh();events=[e for e in [root -->][?:AgentEvent] if jid(e)==id];
        applications=[a for a in [root -->][?:Application] if jid(a)==application_id and not a.demo];
        if not events { return {"error":"This message was not found."}; }
        if events[0].data.get("resolved") { return agent_events(); }
        if not applications and not application_id and events[0].data.get("discovery") {
            company=company.strip();title=title.strip();
            if not company or not title or len(company)>200 or len(title)>300 { return {"error":"Enter the company and job title from this message."}; }
            event={**events[0].data,"discovery":{**events[0].data["discovery"],"company":company,"title":title,"confirmed":True}};a=_mail_application(event);
            if a is None { return {"error":"Choose which existing application this message belongs to."}; }
            applications=[a];application_id=jid(a);
        }
        if not applications { return {"error":"This application was not found."}; }
        e=events[0];e.data={**e.data,"application_id":application_id,"status":status,"ambiguous":False,"resolved":True};
        _apply_confirmed_mail(e.data);commit();return agent_events();
    }
}

"""Durable resume work. The shared ticket contains identifiers only; files stay account-owned."""
def _resume_ticket(id: str) -> ResumeTicket | None {
    for t in [root.shared -->][?:ResumeTicket] { if jid(t)==id { return t; } }
    return None;
}
def _resume_progress(t: ResumeTicket, r: Resume) -> None {
    r.processing={**r.processing,t.kind:{"id":jid(t),"status":t.status,"message":t.message,
        "fingerprint":t.fingerprint,"attempt":t.attempts,"queued_at":t.created_at,"stage_at":t.stage_at,"timings":t.timings}};
}
def _resume_log(t: ResumeTicket, stage: str, elapsed_ms: float) -> None {
    logging.getLogger("stack.resume").info(__import__("json").dumps({"event":"resume_processing","job_id":jid(t),"kind":t.kind,"attempt":t.attempts,"stage":stage,"elapsed_ms":round(elapsed_ms,2)}));
}
def _cancel_resume_work(r: Resume, kind: str = "", keep_key: str = "") -> None {
    for t in [root.shared -->][?:ResumeTicket] {
        if t.owner==jid(root) and t.resume_id==jid(r) and (not kind or t.kind==kind) {
            t.status="cancelled";t.lease="";
            if t.kind=="source" and t.input_key!=keep_key { _file_path(t.input_key).unlink(missing_ok=True); }
        }
    }
    r.processing={k:v for (k,v) in r.processing.items() if kind and k!=kind};
}
def _queue_resume(r: Resume, kind: str, key: str, fingerprint: str, transfer_ms: float, name: str = "") -> None {
    _cancel_resume_work(r,kind,key);
    elapsed=max(0.0,min(float(transfer_ms),86400000.0));
    t=root.shared ++> ResumeTicket(owner=jid(root),resume_id=jid(r),kind=kind,input_key=key,fingerprint=fingerprint,created_at=time.time(),timings={"transfer_ms":elapsed if elapsed else None,"queue_ms":0.0,"parse_ms":0.0,"compile_ms":0.0},message=name);
    JacRuntime.allow_root(t,__import__("uuid").UUID(jid(root.shared)),AccessLevel.WRITE); # jac:ignore[E1053]
    _resume_progress(t,r);
    if elapsed { _resume_log(t,"transfer",elapsed); }
}
def:priv retry_resume_processing(id: str, kind: str) -> dict[str, any] {
    _agent_access();
    with locks.account() {
        _agent_fresh();r=_owned_resume(id);
        if r is None or kind not in ["pdf","source","import"] { return _error("Resume processing not found."); }
        if kind=="pdf" { return _error("PDF detail extraction is temporarily unavailable."); }
        t=_resume_ticket(str(r.processing.get(kind,{}).get("id","")));
        if t is None or t.owner!=jid(root) { return _error("Resume processing not found."); }
        if t.status=="failed" {
            t.status="queued";t.created_at=time.time();t.attempts=0;t.lease="";t.lease_until=0.0;t.stage_at=0.0;
            t.timings={**t.timings,"queue_ms":0.0,"parse_ms":0.0,"compile_ms":0.0};
            _resume_progress(t,r);commit();
        }
    }
    return bootstrap();
}
def _resume_leased(id: str, owner: str, lease: str) -> ResumeTicket {
    t=_resume_ticket(id);
    if t is None or t.owner!=owner or not lease or t.lease!=lease or t.lease_until<time.time() or t.status not in ["parsing","compiling"] { raise ValueError("Resume processing lease expired or cancelled."); }
    _agent_owner(owner);r=_owned_resume(t.resume_id);
    if r is None or r.processing.get(t.kind,{}).get("id")!=id { raise ValueError("Resume processing was replaced or deleted."); }
    return t;
}
def:pub resume_processing_claim(token: str) -> dict[str, any] {
    if not _agent_system(token) { return _error("Worker authorization required."); }
    with locks.sweep() {
        _agent_fresh();now=time.time();
        tickets=[t for t in [root.shared --> [?:ResumeTicket, created_at]] if t.status in ["queued","parsing","compiling"] and t.lease_until<=now];
        for t in tickets {
            commit();_agent_owner(t.owner);r=_owned_resume(t.resume_id);
            if r is None or _agent_memory().deleted or r.processing.get(t.kind,{}).get("id")!=jid(t) { t.status="cancelled";commit();continue; }
            if t.kind=="pdf" {
                t.status="cancelled";_resume_progress(t,r);commit();continue;
            }
            if t.attempts>=3 {
                t.status="failed";_resume_progress(t,r);r.processing[t.kind]["error"]="Processing was interrupted three times. Retry when the worker is available.";commit();continue;
            }
            waiting_since=max(t.created_at,t.lease_until);
            t.attempts+=1;t.lease=str(uuid4());t.lease_until=now+180;t.status="parsing";t.stage_at=now;
            t.timings={**t.timings,"queue_ms":max(0.0,now-waiting_since)*1000.0,"parse_ms":0.0,"compile_ms":0.0};
            _resume_progress(t,r);_resume_log(t,"queue",t.timings["queue_ms"]);commit();
            try { content=base64.b64encode(_file_path(t.input_key).read_bytes()).decode(); }
            except OSError {
                t.status="failed";_resume_progress(t,r);r.processing[t.kind]["error"]="The uploaded file is unavailable. Upload it again.";commit();continue;
            }
            return {"id":jid(t),"owner":t.owner,"lease":t.lease,"kind":t.kind,"name":t.message,"input_key":t.input_key,"content":content};
        }
        commit();return {"idle":True};
    }
}
def:pub resume_processing_stage(token: str, id: str, owner: str, lease: str, parse_ms: float) -> dict[str, any] {
    if not _agent_system(token) { return _error("Worker authorization required."); }
    with locks.account(owner) {
        _agent_fresh();
        try { t=_resume_leased(id,owner,lease); } except ValueError as e { return _error(str(e)); }
        if t.kind!="source" or t.status!="parsing" { return _error("Invalid processing stage."); }
        t.timings={**t.timings,"parse_ms":max(0.0,parse_ms)};_resume_log(t,"parse",t.timings["parse_ms"]);
        t.status="compiling";t.stage_at=time.time();r=_owned_resume(t.resume_id);
        if r is None { return _error("Resume not found."); }
        _resume_progress(t,r);commit();return {"saved":True};
    }
}
def:pub resume_processing_finish(token: str, id: str, owner: str, lease: str, result: dict[str, any]) -> dict[str, any] {
    if not _agent_system(token) { return _error("Worker authorization required."); }
    with locks.account(owner) {
        _agent_fresh();
        try { t=_resume_leased(id,owner,lease); } except ValueError as e { return _error(str(e)); }
        r=_owned_resume(t.resume_id);
        if r is None { return _error("Resume not found."); }
        t.timings={**t.timings,**{k:max(0.0,float(str(result.get(k,t.timings.get(k,0.0))))) for k in ["parse_ms","compile_ms"]}};
        if t.kind=="pdf" or t.status=="parsing" { _resume_log(t,"parse",t.timings["parse_ms"]); }
        if t.kind=="source" and t.status=="compiling" { _resume_log(t,"compile",t.timings["compile_ms"]); }
        if t.kind=="pdf" {
            t.status="cancelled";t.lease="";t.lease_until=0.0;_resume_progress(t,r);commit();return {"saved":True};
        }
        if result.get("error") {
            t.status="failed";_resume_progress(t,r);r.processing[t.kind]["error"]=str(result["error"])[:500];
        } elif t.kind=="import" {
            try { records=validate_records(result.get("records",[])); } except ValueError as e { return _error(str(e)); }
            # New parses are drafts. A details-only re-parse of an older upload keeps reviewed records and confirmation.
            merged=attach_import(r.review,result,records,r.upload_digest);
            r.review=dict(merged[0]);r.review_revision+=1;
            if merged[1] { r.review_confirmed=False; }
            t.status="completed";_resume_progress(t,r);
        } else {
            files={suffix:base64.b64decode(data,validate=True) for (suffix,data) in result["files"].items()};
            if set(files)-{".zip",".pdf"} or ".pdf" not in files { return _error("Invalid compiler output."); }
            key="compiled-"+jid(t);stored={};
            for (suffix,data) in files.items() { _write_private(key+suffix,data);stored[suffix]=key+suffix; }
            for old in [r.template.get("files_key",""),r.template.get("preview_key","")] {
                if old and old not in stored.values() { _file_path(old).unlink(missing_ok=True); }
            }
            r.template={**result["template"],"files_key":stored.get(".zip",""),"preview_key":stored[".pdf"],"checked_at":time.time()};
            t.status="completed";_resume_progress(t,r);
        }
        t.lease="";t.lease_until=0.0;commit();return {"saved":True};
    }
}
def:priv resume_transfer_complete(id: str, job_id: str, elapsed_ms: float) -> dict[str, any] {
    _agent_access();
    with locks.account() {
        _agent_fresh();r=_owned_resume(id);t=_resume_ticket(job_id);
        if r is None or t is None or t.owner!=jid(root) or t.resume_id!=id { return _error("Resume processing not found."); }
        if r.processing.get(t.kind,{}).get("id")!=job_id { return _error("Upload was replaced."); }
        t.timings={**t.timings,"transfer_ms":max(0.0,min(elapsed_ms,86400000.0))};
        r.processing={**r.processing,t.kind:{**r.processing[t.kind],"timings":t.timings}};
        _resume_log(t,"transfer",t.timings["transfer_ms"]);commit();return {"saved":True};
    }
}
