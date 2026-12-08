import from "./transport.js" { rpc, login, logout, errorText, oauthResult, googleSignIn, googleSignInResult, appleSignIn, downloadJSON, downloadPDF, Timer, Diagram, BrowserView, Recorder, LiveInterview, confirmAccountDelete, Poll, isoTime }
import "./style.css";
# Make the transport helper's relative dependency visible to Jac's asset staging.
import "./google-auth.js";
import "./apple-auth.js";
import "./request-trace.js";
import from "react" { useRef }
import from .Feedback { AgentFeedback }
import from .BulletBank { BulletBank }
import from "./Interview.js" { Interview }
import from "./Workspace.js" { Navigation, WorkspacePages, NetworkTools, AgentControls, AgentGuide, Toast }

def:pub app -> JsxElement {
    has logged: bool = False, username: str = "", password: str = "", invite: str = "", error: str = "", notice: str = "",
        signup: bool = False, busy: bool = False, starting: bool = True, sessionReady: bool = False, page: str = "Jobs", problems: list[dict[str, any]] = [], sessions: list[dict[str, any]] = [],
        current: dict[str, any] = {}, data: dict[str, any] = {}, activity: dict[str, any] = {}, selected: dict[str, any] = {}, browser: dict[str, any] = {},
        values: dict[str, str] = {}, oauth: dict[str, any] = {}, settings: dict[str, any] = {}, mail: list[dict[str, any]] = [], interviews: list[dict[str, any]] = [], applications: list[dict[str, any]] = [], mailSelected: dict[str, any] = {}, eventApplication: str = "", eventStatus: str = "", deletePassword: str = "",
        linkedinUrl: str = "", targetRole: str = "", features: list[dict[str, any]] = [], subject: str = "", body: str = "", editsFor: str = "";
    practice=useRef({"epoch":0,"busy":False,"id":"","run":""});
    has coachingRun: dict[str, any] = {}, snapshot: dict[str, any] = {}, refreshTick: int = 0;
    def adoptSnapshot(result: dict[str, any]) -> None {
        snapshot=result;applications=[a for a in result.get("applications",[]) if not a["demo"]];features=result.get("agents",{}).get("features",[]);
    }
    def viewRun(run: dict[str, any]) -> None { showRun(run);page="Activity"; }
    async def refreshAccount -> None {
        busy=True;error="";
        try { await refresh();refreshTick+=1; } except Exception as e { error=errorText(e); }
        busy=False;
    }
    def signout -> None {
        practice.current["epoch"]+=1;practice.current["busy"]=False;practice.current["id"]="";practice.current["run"]="";
        logout();logged=False;sessionReady=False;signup=False;busy=False;username="";password="";invite="";error="";notice="";deletePassword="";
        linkedinUrl="";targetRole="";current={};selected={};settings={};snapshot={};data={};coachingRun={};activity={};mailSelected={};values={};browser={};
        mail=[];interviews=[];applications=[];features=[];problems=[];sessions=[];page="Jobs";
    }
    async can with entry {
        oauth=oauthResult();busy=True;
        try {
            result=await googleSignInResult();
            if result {
                sessionReady=True;invite=result.get("invite","");
                if result.get("linked") { notice="Google sign-in is linked to this Stack account.";page="Account"; }
                await completeSignin(result.get("invite",""));
            }
        } except Exception as e { error=errorText(e); }
        busy=False;starting=False;
    }
    async def refresh(initializeLinkedIn: bool = False) -> None {
        epoch=practice.current["epoch"];
        result=await rpc("agent_settings",{});if epoch!=practice.current["epoch"] { return; }settings=result;activity=settings["activity"];
        result=await rpc("prep_catalog",{});if epoch!=practice.current["epoch"] { return; }problems=result["problems"];
        result=await rpc("prep_sessions",{});if epoch!=practice.current["epoch"] { return; }sessions=result["sessions"];
        result=await rpc("agent_events",{});if epoch!=practice.current["epoch"] { return; }mail=result["events"];interviews=result["interviews"];
        result=await rpc("bootstrap",{});if epoch!=practice.current["epoch"] { return; }adoptSnapshot(result);
        if initializeLinkedIn {
            profile=result["profile"];
            linkedinUrl=profile.get("linkedin_url","");
            targetRole=profile.get("linkedin_target_role","");
        }
    }
    """Keep progress current without replacing answers or email edits being typed."""
    async def poll -> None {
        if not logged or busy { return; }
        try {
            if page=="Practice" and practice.current["id"] and not practice.current["busy"] {
                id=practice.current["id"];epoch=practice.current["epoch"];runId=practice.current["run"];
                result=await rpc("prep_get",{"id":id});
                run=await rpc("agent_run",{"id":runId}) if runId else {};
                if epoch==practice.current["epoch"] and id==practice.current["id"] {
                    current={**current,"feedback":result["feedback"],"results":result["results"]};coachingRun=run;
                }
            }
            if page in ["Activity","Account"] { settings=await rpc("agent_settings",{});activity=settings["activity"]; }
            if len(selected)>0 and selected["status"] not in ["completed","cancelled","failed"] { showRun(await rpc("agent_run",{"id":selected["id"]})); }
        } except Exception as e { error=errorText(e); }
    }
    def showRun(run: dict[str, any]) -> None {
        review=run.get("review",{});
        if review.get("step")=="send" and review.get("hash")!=editsFor { subject=review.get("subject","");body=review.get("body","");editsFor=review["hash"]; }
        selected=run;
    }
    async def act(endpoint: str, args: dict[str, any], done: str) -> None {
        busy=True;error="";notice="";
        try { showRun(await rpc(endpoint,args));notice=done;await refresh(); }
        except Exception as e { error=errorText(e); }
        busy=False;
    }
    async def approve -> None {
        review=selected["review"];edits={};
        if review["step"]=="send" and (subject!=review.get("subject","") or body!=review.get("body","")) { edits={"subject":subject,"body":body}; }
        await act("agent_approve",{"id":selected["id"],"step":review["step"],"review_hash":review["hash"],"edits":edits},"Approved. Stack continues with exactly what you reviewed.");
    }
    async def signin -> None {
        busy=True;error="";
        try {
            await login(username,password,signup);password="";sessionReady=True;
            if oauth.get("code") {
                try { await rpc("agent_google_finish",{"code":oauth["code"],"state":oauth["state"]});notice="Google connected."; }
                except Exception as e { error=errorText(e); }
                oauth={};page="Account";
            }
            await completeSignin();
        } except Exception as e { error=errorText(e); }
        busy=False;
    }
    async def openSession(id: str) -> None {
        if practice.current["busy"] { return; }
        practice.current["busy"]=True;practice.current["epoch"]+=1;epoch=practice.current["epoch"];busy=True;
        try { result=await rpc("prep_get",{"id":id});if epoch!=practice.current["epoch"] { return; }current=result;practice.current["id"]=id;practice.current["run"]="";coachingRun={};data=current["data"];page="Practice"; }
        except Exception as e { error=errorText(e); }
        finally { if epoch==practice.current["epoch"] { practice.current["busy"]=False;busy=False; } }
    }
    async def create(id: str, language: str) -> None {
        if practice.current["busy"] { return; }
        practice.current["busy"]=True;practice.current["epoch"]+=1;epoch=practice.current["epoch"];busy=True;
        try { result=await rpc("prep_create",{"problem_id":id,"language":language});if epoch!=practice.current["epoch"] { return; }current=result;practice.current["id"]=current["id"];practice.current["run"]="";coachingRun={};data=current["data"];await refresh(); }
        except Exception as e { error=errorText(e); }
        finally { if epoch==practice.current["epoch"] { practice.current["busy"]=False;busy=False; } }
    }
    async def save(kind: str = "") -> None {
        if practice.current["busy"] { return; }
        practice.current["busy"]=True;practice.current["epoch"]+=1;epoch=practice.current["epoch"];
        busy=True;error="";
        try {
            result=await rpc("prep_save",{"id":current["id"],"revision":current["revision"],"data":data});if epoch!=practice.current["epoch"] { return; }current=result;data=current["data"];
            if kind { run=await rpc("agent_start",{"kind":kind,"target_id":current["id"]});if epoch!=practice.current["epoch"] { return; }practice.current["id"]=current["id"];practice.current["run"]=run["id"];coachingRun=run;notice="Coaching is running. Results appear here when ready."; }
            else { notice="Saved. Continue on either device."; }
            await refresh();
        } except Exception as e { error=errorText(e); }
        finally { if epoch==practice.current["epoch"] { practice.current["busy"]=False;busy=False; } }
    }
    async def retryCoaching -> None {
        if practice.current["busy"] { return; }
        practice.current["busy"]=True;practice.current["epoch"]+=1;epoch=practice.current["epoch"];busy=True;
        try {
            result=await rpc("agent_respond",{"id":coachingRun["id"],"values":[],"reuse":False}) if coachingRun["status"]=="needs_input" else await rpc("agent_retry",{"id":coachingRun["id"]});
            if epoch==practice.current["epoch"] { coachingRun=result; }
        } except Exception as e { error=errorText(e); }
        if epoch==practice.current["epoch"] { practice.current["busy"]=False;busy=False; }
    }
    async def openRun(id: str) -> None {
        try { showRun(await rpc("agent_run",{"id":id}));values={};browser={}; }
        except Exception as e { error=errorText(e); }
    }
    async def exportTrace -> None {
        try { downloadJSON(await rpc("agent_traces",{"id":selected["id"]})); }
        except Exception as e { error=errorText(e); }
    }
    async def handoff(event: dict[str, any]) -> dict[str, any] {
        try { result=await rpc("agent_browser",{"id":selected["id"],"event":event});browser={**browser,**result};return result; }
        except Exception as e { error=errorText(e);return {"error":error}; }
    }
    async def startLinkedIn -> None {
        busy=True;error="";
        try { showRun(await rpc("agent_linkedin_start",{"url":linkedinUrl,"target_role":targetRole}));browser={};values={};page="Activity";await refresh(); }
        except Exception as e { error=errorText(e); }
        busy=False;
    }
    async def respond -> None {
        try { showRun(await rpc("agent_respond",{"id":selected["id"],"values":[{"key":k,"value":v,"verified":True,"source":"User confirmed"} for (k,v) in values.items() if v.strip()],"reuse":True}));await refresh(); }
        except Exception as e { error=errorText(e); }
    }
    async def reconcile(outcome: str) -> None {
        try { showRun(await rpc("agent_reconcile",{"id":selected["id"],"outcome":outcome,"evidence":values.get("evidence","")}));await refresh(); }
        except Exception as e { error=errorText(e); }
    }
    async def exportData -> None {
        try { result=await rpc("account_export",{});downloadJSON(result); }
        except Exception as e { error=errorText(e); }
    }
    async def connectGoogle(capabilities: list[str]) -> None {
        busy=True;error="";notice="";
        try { result=await rpc("agent_google_start",{"capabilities":capabilities});window.location.assign(result["url"]); }
        except Exception as e { error=errorText(e); }
        busy=False;
    }
    async def completeSignin(invitation: str = "") -> None {
        selectedInvite=invitation or invite;
        if selectedInvite { await rpc("agent_accept_invite",{"invite":selectedInvite});invite=""; }
        admitted=await rpc("agent_admission",{});
        if not admitted.get("admitted") { error="Enter your beta invitation to continue.";return; }
        await refresh(initializeLinkedIn=True);logged=True;signup=False;
    }
    async def acceptInvitation -> None {
        busy=True;error="";
        try { await completeSignin(); } except Exception as e { error=errorText(e); }
        busy=False;
    }
    async def appleLogin -> None {
        busy=True;error="";notice="";
        try { result=await appleSignIn();username=result.get("username","");password="";sessionReady=True;await completeSignin(); }
        except Exception as e { error=errorText(e); }
        busy=False;
    }
    async def googleLogin(link: bool = False) -> None {
        busy=True;error="";
        try { await googleSignIn(invite,link); } except Exception as e { error=errorText(e);busy=False; }
    }
    async def resolveMail -> None {
        try { result=await rpc("agent_resolve_event",{"id":mailSelected["id"],"application_id":eventApplication,"status":eventStatus});mail=result["events"];mailSelected={};await refresh(); }
        except Exception as e { error=errorText(e); }
    }
    async def deleteAccount -> None {
        if not confirmAccountDelete() { return; }
        try { await rpc("account_delete",{"username":username,"password":deletePassword});signout();notice="Your account and active data were deleted."; }
        except Exception as e { error=errorText(e); }
    }
    <main className={"signed-in" if logged else "signed-out"}>
        <Poll onTick={poll}/>
        {<Navigation page={page} onNavigate={lambda (next: str) { page=next; }} snapshot={snapshot} busy={busy} onRefresh={refreshAccount}/> if logged else <header className="access-header"><span className="brand">stack</span><span>Your next chapter.</span></header>}
        {<p className="error" role="alert">{error}</p> if error else <div/>}<Toast text={notice} onDone={lambda { notice=""; }}/>
        {<section className="login"><h2>Checking your sign-in…</h2></section> if starting else (<section className="login"><h2>{"Join Stack" if signup else "Welcome back"}</h2>{<p>Sign in to the same Stack account you used to start connecting Google. Your connection will finish after sign-in.</p> if oauth.get("code") else <span/>}
            {<div><button className="apple-signin" disabled={busy} onClick={appleLogin}>Continue with Apple</button><button className="google-signin" disabled={busy} onClick={lambda { googleLogin(); }}>Continue with Google</button><p>Google sign-in uses your basic identity. Gmail and Calendar are optional.</p><p>Already use Stack? Sign in with your password, then choose “Link Google sign-in” in Account to keep your data.</p><label>Username<input autoComplete="username" value={username} onChange={lambda (e: any) { username=e.target.value; }}/></label><label>Password<input type="password" autoComplete={"new-password" if signup else "current-password"} value={password} onChange={lambda (e: any) { password=e.target.value; }}/></label></div> if not sessionReady else <p>You are signed in. Accept your invitation to open Stack.</p>}
            <label>Invitation (first visit)<input value={invite} onChange={lambda (e: any) { invite=e.target.value; }}/></label><button className="primary" disabled={busy} onClick={acceptInvitation if sessionReady else signin}>{"Accept invitation" if sessionReady else "Continue"}</button>
            {<button onClick={lambda { logout();sessionReady=False;error=""; }}>Use another account</button> if sessionReady else <button disabled={busy} onClick={lambda { signup=not signup; }}>{"I already have an account" if signup else "Create an account"}</button>}
        </section> if not logged else <div/>)}
        {<div>
            <WorkspacePages page={page} snapshot={snapshot} onSnapshot={adoptSnapshot} onNavigate={lambda (next: str) { page=next; }} onRun={viewRun} onSession={openSession} refreshTick={refreshTick}/>
            <div hidden={page!="Network"}><NetworkTools onRun={viewRun} active={page=="Network"}/>
            <details className="linkedin-review"><summary>Review your LinkedIn profile</summary><section><h2>Strengthen your LinkedIn profile</h2><p>Get prioritized recruiter-focused weaknesses and suggested rewrites based on your visible profile and confirmed facts.</p>
                <p>Your profile URL is saved to your Stack account when you start a review.</p><label>Your LinkedIn profile URL<input value={linkedinUrl} placeholder="https://www.linkedin.com/in/your-name/" onChange={lambda (e: any) { linkedinUrl=e.target.value; }}/></label>
                <label>Target role (optional)<input value={targetRole} onChange={lambda (e: any) { targetRole=e.target.value; }}/></label>
                <p>Sign in through the browser handoff, confirm the profile is yours, then start analysis. Captured profile text goes to your configured model. Login details stay in a temporary browser session. You apply suggested edits yourself.</p>
                <button className="primary" disabled={busy or not linkedinUrl.strip()} onClick={startLinkedIn}>Review my LinkedIn profile</button>
            </section></details></div>
            {<BulletBank/> if page=="Bullet bank" else <div/>}
            {<Interview applications={applications}/> if page=="Interview" else <div/>}
            {<div className="workspace"><aside><h2>Practice library</h2>{[<article key={p["id"]}><strong>{p["title"]}</strong><p>{p["topic"]+" · "+str(p["minutes"])+" minutes"}</p>{[<button key={lang} onClick={lambda { create(p["id"],lang); }}>{"C++" if lang=="cpp" else lang.upper()}</button> for lang in p["languages"]]}{<button onClick={lambda { create(p["id"],""); }}>Start</button> if len(p["languages"])==0 else <span/>}</article> for p in problems]}<h2>Continue</h2>{[<button key={p["id"]} onClick={lambda { openSession(p["id"]); }}>{p["data"]["problem_id"]}</button> for p in sessions]}</aside>
                <section>{<div><div className="toolbar"><Timer key={current["id"]} seconds={data.get("elapsed_seconds",0)} onChange={lambda (v: int) { data={**data,"elapsed_seconds":v}; }}/><button disabled={busy} onClick={lambda { save(); }}>Save</button><button onClick={lambda { openSession(current["id"]); }}>Refresh results</button></div>
                    {[<article key={p["id"]}><h2>{p["title"]}</h2><p>{p["prompt"]}</p><details><summary>Hints</summary>{[<p key={hint}>{hint}</p> for hint in p["hints"]]}</details></article> for p in problems if p["id"]==data["problem_id"]]}
                    <label>Your reasoning<textarea value={data["answer"]} onChange={lambda (e: any) { data={**data,"answer":e.target.value}; }}/></label>
                    {<label>{data["language"].upper()+" editor"}<textarea className="code" spellCheck={False} value={data["code"]} onChange={lambda (e: any) { data={**data,"code":e.target.value}; }}/></label> if data["language"] else <Diagram value={data["canvas"]} onChange={lambda (v: dict[str, any]) { data={**data,"canvas":v}; }}/>}
                    <div className="toolbar">{<button disabled={busy} onClick={lambda { save("code"); }}>Run tests</button> if data["language"] else <span/>}<button className="primary" disabled={busy} onClick={lambda { save("prep"); }}>Get coaching</button></div>
                    {<div><p role="status">{coachingRun.get("message","")}</p>{<button disabled={busy} onClick={lambda { retryCoaching(); }}>Retry coaching</button> if coachingRun.get("status","") in ["needs_input","blocked","failed"] else <span/>}</div> if coachingRun.get("id") else <span/>}
                    <Recorder onTranscript={lambda (text: str) { data={**data,"transcript":text}; }}/><label>Review your transcript<textarea value={data["transcript"]} onChange={lambda (e: any) { data={**data,"transcript":e.target.value}; }}/></label><LiveInterview sessionId={current["id"]} onTranscript={lambda (text: str) { data={**data,"transcript":text}; }}/>
                    {[<article key={str(r["at"])}><h3>{"Tests: "+str(r["data"].get("passed",0))+" / "+str(r["data"].get("total",0))}</h3><pre>{r["data"].get("error","")}</pre><p>{"Attempt revision "+str(r["revision"])}</p></article> for r in current["results"]]}
                    {[<article key={str(f["at"])}><h3>Coaching</h3><pre>{f["data"].get("text",f["data"].get("summary",""))}</pre>{[<p key={row["criterion"]}><strong>{row["criterion"]+" · "+str(row["score"])+"/4"}</strong>{" — "+row["feedback"]}</p> for row in f["data"].get("rubric",[])]}{[<p key={q}>{q}</p> for q in f["data"].get("followup_questions",[])]}{<AgentFeedback key={f["run_id"]+f["output_version"]} runId={f["run_id"]} outputVersion={f["output_version"]}/> if f.get("run_id") and f.get("output_version") else <span/>}</article> for f in current["feedback"]]}
                </div> if len(current)>0 else <article><h2>Choose a session.</h2><p>Start on your phone or here. Your answers, code, and feedback stay together.</p></article>}</section>
            </div> if page=="Practice" else <div/>}
            {<AgentGuide features={features} onNavigate={lambda (next: str) { page=next; }}/> if page=="Activity" else <div/>}
            {<section><h2>Messages needing review</h2>{[<article key={e["id"]}><strong>{e["subject"]}</strong><p>{e["excerpt"]}</p><button onClick={lambda { mailSelected=e;eventApplication=e.get("application_id","");eventStatus=e.get("status",""); }}>Associate this message</button></article> for e in mail if e.get("ambiguous")]}
                {<article><h3>Confirm the message outcome</h3><label>Application<select value={eventApplication} onChange={lambda (e: any) { eventApplication=e.target.value; }}><option value="">Choose an application</option>{[<option key={a["id"]} value={a["id"]}>{a["job"]["company"]+" · "+a["job"]["title"]}</option> for a in applications]}</select></label><label>Confirmed status<select value={eventStatus} onChange={lambda (e: any) { eventStatus=e.target.value; }}><option value="">Choose a status</option>{[<option key={s} value={s}>{s}</option> for s in ["Submitted","Assessment","Interview","Rejected"]]}</select></label><button onClick={resolveMail}>Save association</button></article> if len(mailSelected)>0 else <span/>}
                <h2>Upcoming interviews and practice</h2>{[<article key={i["id"]}><h3>{i.get("summary","Interview")}</h3><p>{i.get("start",{}).get("dateTime","")}</p>{[<button key={q["session_id"]} onClick={lambda { openSession(q["session_id"]); }}>{q["problem_id"]+" · "+q["reason"]}</button> for q in i.get("study_plan",[])]}</article> for i in interviews]}
                <h2>{"Agent activity · "+str(activity.get("active",0))+" in progress · "+str(activity.get("attention",0))+" need you"}</h2><p>Updates every few seconds. Stack never sends email or changes your calendar without your approval.</p>
                {[<article key={r["id"]} className={"attention" if r["attention"] else ""}><strong>{r["title"]+" · "+r["status"].replace("_"," ")}</strong><p>{r["context_label"]}</p><p>{("Step "+str(r["step_number"])+" of "+str(r["step_total"])+" · " if r["step_total"]>1 else "")+r["step_label"]+" — "+r["explanation"]}</p><button onClick={lambda { openRun(r["id"]); }}>{"Review" if r["next_action"]=="review" else "Open task"}</button></article> for r in activity.get("runs",[])]}
                {<article><h2>{selected["title"]+(" · "+selected["context_label"] if selected.get("context_label") else "")}</h2><p>{selected["explanation"]}</p><p>{selected["message"]}</p><ol>{[<li key={label}>{label}</li> for label in selected.get("steps",[])]}</ol>
                    {<section className="review"><h3>{selected["review"]["title"]}</h3>
                        {<p>{"Destination: "+selected["review"]["destination"]}</p> if selected["review"].get("destination") else <span/>}
                        {[<p key={a["label"]}><strong>{a["label"]+": "}</strong>{a["value"]}</p> for a in selected["review"].get("answers",[])]}
                        {[<p key={d["name"]}><strong>{d["label"]+": "}</strong>{d["name"]}</p> for d in selected["review"].get("documents",[])]}
                        {<pre>{selected["review"]["diff"]}</pre> if selected["review"].get("diff") else <span/>}
                        {[<p key={c["id"]}><strong>{{"rewrite":"Reworded","omit":"Removed","reorder":"Reordered"}.get(c["kind"],c["kind"])+" · "+c["where"]+": "}</strong>{(c.get("before","")+" → " if c["kind"]!="omit" and c.get("before") else "")+(c.get("after","") or c.get("before",""))}</p> for c in selected["review"].get("changes",[])]}
                        {<p>{"Left out to fit one page: "+", ".join([d["text"] for d in selected["review"]["dropped"]])}</p> if selected["review"].get("dropped") else <span/>}
                        {<div><p>{"To: "+selected["review"].get("to","")}</p><label>Subject<input value={subject} onChange={lambda (e: any) { subject=e.target.value; }}/></label><label>Message<textarea value={body} onChange={lambda (e: any) { body=e.target.value; }}/></label></div> if selected["review"]["step"]=="send" else <span/>}
                        {<p>{selected["review"]["event"].get("summary","")+" · "+isoTime(selected["review"]["event"].get("start",""))+" – "+isoTime(selected["review"]["event"].get("end",""))}</p> if selected["review"]["step"]=="calendar" else <span/>}
                        {[<p key={n}>{n}</p> for n in selected["review"].get("notes",[])]}
                        <p><strong>{selected["review"]["consequence"]}</strong></p>
                        <button className="primary" disabled={busy or bool(selected["review"].get("blocked"))} onClick={approve}>Approve</button><button disabled={busy} onClick={lambda { act("agent_cancel",{"id":selected["id"]},"Cancelled. Nothing was shared."); }}>Cancel task</button>
                    </section> if selected["status"]=="review" else <span/>}
                    {<button disabled={busy} onClick={lambda { act("agent_retry",{"id":selected["id"]},"Retrying."); }}>Retry</button> if selected["status"] in ["blocked","failed"] else <span/>}
                    {<button disabled={busy} onClick={lambda { act("agent_dismiss",{"id":selected["id"]},"Dismissed."); }}>Dismiss</button> if selected["status"]=="failed" and not selected.get("dismissed") else <span/>}
                    <p>{"Where results appear: "+selected.get("results_where","")}</p>{[<label key={q["key"]}>{q["label"]}<input value={values.get(q["key"],"")} onChange={lambda (e: any) { updated={**values};updated[q["key"]]=e.target.value;values=updated; }}/></label> for q in selected.get("requests",[]) if q["key"]!="browser"]}
                    {<button onClick={respond}>{("Retry analysis" if selected.get("step")=="linkedin_review" else "Analyze my profile") if selected["kind"]=="linkedin" else "Save answers and resume"}</button> if selected["status"] in ["needs_input","blocked"] else <span/>}
                    {<div><button onClick={lambda { handoff({"type":"snapshot"}); }}>Open same browser session</button><BrowserView image={browser} onEvent={handoff} sessionId={selected["id"]} onFrame={lambda (value: any) { browser={**browser,**value}; }}/></div> if selected.get("browser",{}).get("available",False) else <span/>}
                    {<button disabled={busy} onClick={lambda { browser={};act("agent_cancel",{"id":selected["id"]},"Task cancelled."); }}>Cancel profile review</button> if selected["kind"]=="linkedin" and selected["status"] not in ["completed","cancelled","failed"] else <span/>}
                    {<div><label>Reconciliation evidence<textarea value={values.get("evidence","")} onChange={lambda (e: any) { values={**values,"evidence":e.target.value}; }}/></label><button onClick={lambda { reconcile("confirmed"); }}>I verified it completed</button><button onClick={lambda { reconcile("not_sent"); }}>I verified nothing was sent</button></div> if selected["status"]=="uncertain" else <span/>}
                    {[<article key={k}><h3>{k.title()}</h3><p>{v.get("summary",v.get("body",v.get("receipt","Artifact saved")))}</p>{[<p key={"s"+t}>{"✓ "+t}</p> for t in v.get("strengths",[])]}{[<p key={"g"+t}>{"~ "+t}</p> for t in v.get("gaps",[])]}{[<p key={"u"+t}>{"? "+t}</p> for t in v.get("unknowns",[])]}{[<p key={"e"+t}>{"• "+t}</p> for t in v.get("edits",[])]}{[<p key={"x"+t}>{"• "+t}</p> for t in v.get("suggested_edits",[])]}{[<section key={str(i)}><h4>{f["priority"].title()+" priority · "+f["section"].title()+": "+f["weakness"]}</h4><blockquote>{f["quote"]}</blockquote><p>{f["why_it_matters"]}</p><p>{f["recommendation"]}</p></section> for (i,f) in enumerate(v.get("findings",[]))]}
                        {[<section key={str(i)}><h4>{"Suggested "+r["section"]}</h4><p style={{whiteSpace:"pre-wrap"}}>{r["text"]}</p></section> for (i,r) in enumerate(v.get("rewrites",[]))]}
                        {[<p key={str(i)}>{"To strengthen this: "+q}</p> for (i,q) in enumerate(v.get("questions",[]))]}
                        {<p>{v["limitations"]+" Sections not read: "+", ".join(v.get("unread_sections",[]))}</p> if v.get("limitations") else <span/>}
                        <p>{v.get("suggested_headline","")}</p><p>{v.get("suggested_about","")}</p>{<button onClick={lambda { downloadPDF(v["pdf"]); }}>Download tailored PDF</button> if v.get("pdf") else <span/>}{<pre>{v["pdf"]["diff"]}</pre> if v.get("pdf") else <span/>}</article> for (k,v) in selected.get("artifacts",{}).items()]}
                    <button onClick={exportTrace}>Download execution trace</button>
                    {<AgentFeedback key={selected["id"]+selected["output_version"]} runId={selected["id"]} outputVersion={selected["output_version"]}/> if selected.get("artifacts") and selected.get("output_version") else <span/>}
                    {[<p key={f["id"]}><strong>{"Your feedback · "+f["rating"].title()+": "}</strong>{f["note"]}</p> for f in selected.get("feedback",[])]}
                </article> if len(selected)>0 else <div/>}
            </section> if page=="Activity" else <div/>}
            {<section><h2>Agent features</h2>{[<article key={f["key"]}><strong>{f["title"]+" · "+{"ready":"Ready","setup":"Needs setup","unavailable":"Unavailable"}.get(f["state"],f["state"])}</strong><p>{f["summary"]}</p><p>{"Your control: "+f["review"]}</p>{[<p key={c["key"]}>{"✕ "+c["label"]+" — "+c["fix"]}</p> for c in f["checks"] if not c["ok"] and not c["optional"]]}{<p>{"Meanwhile: "+f["alternative"]}</p> if f["state"]!="ready" else <span/>}</article> for f in features]}</section> if page=="Features" else <div/>}
            {<section className="account-security"><AgentControls onConnect={connectGoogle} settings={settings} onSettings={lambda (value: dict[str, any]) { settings=value;activity=value["activity"]; }}/><h2>Account & security</h2><button onClick={signout}>Sign out</button><p>Link Google sign-in to keep using this Stack account and its saved data.</p><button disabled={busy} onClick={lambda { googleLogin(True); }}>Link Google sign-in</button><p>{"Model provider: "+activity.get("model_provider",{}).get("provider","Not configured")}</p><p>{activity.get("model_provider",{}).get("message","")}</p><p>Local subscription providers use the CLI login on this Stack server. Model tasks do not require a separate Stack permission or request cap.</p><button onClick={exportData}>Export account data</button><label>Confirm password to delete account<input type="password" value={deletePassword} onChange={lambda (e: any) { deletePassword=e.target.value; }}/></label><button onClick={deleteAccount}>Delete my account and data</button><p>API providers require separately configured credentials.</p></section> if page=="Account" else <div/>}
        </div> if logged else <div/>}
    </main>
}
