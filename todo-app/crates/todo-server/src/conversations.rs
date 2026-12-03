//! Computers and per-todo AI conversations.
//!
//! The server only stores which conversation belongs to which todo. Clients
//! SSH to the computer themselves and run `ai-todo-open` with the stored
//! `tmux_name`, `cwd`, `session_id` and `tool`.
//!
//! A conversation is started from a todo for Claude, Codex, or Cursor. Claude gets a
//! server-minted session id. Codex and Cursor start without one; the client stores the
//! id the tool assigns. An existing conversation can also be linked by its session id.

use crate::auth::{forbidden, resolve_scope, RequestHelper, RequestScope, ResourceScope};
use actix_web::{web, HttpResponse};
use rusqlite::{params, Connection, ErrorCode, OptionalExtension, Row, Transaction, TransactionBehavior};
use serde::{Deserialize, Serialize};
use todo_shared::{
    Computer, Conversation, ConversationSession, ConversationStatus, ConversationStatusRequest, WorkerStatus, CreateComputerRequest, DeleteResponse, PullRequest,
    DuplicateConversationRequest, Importance, LimitPause, LinkConversationRequest, OpenConversationRequest,
    ReportConversationMcpRequest, SetConversationMcpRequest, SetConversationSessionRequest,
    TodoFromConversationRequest, TodoWithConversation, UpdateComputerRequest,
};
use uuid::Uuid;

use crate::broadcast::Broadcaster;
use crate::db::DbPool;
use crate::handlers::{insert_todo, SELECT_COLS};
use crate::models::row_to_todo;
use crate::projects::project_for;
use crate::push::{PushNotifier, Transition};

/// Tools a conversation may use (matches `db::TOOLS_SQL`).
pub(crate) const SUPPORTED_TOOLS: &[&str] = &["claude", "codex", "cursor", "antigravity"];

pub(crate) const COMPUTER_COLS: &str = "id, name, hostname, port, username, created_at, updated_at, mcp_default";

/// Conversation columns (0..=11), its computer (12..=19), then whether its session is known
/// and that session's project (20, 21), its review state (22, 23), limit pause (24, 25),
/// worktree source and branch (26, 27), resume after the pause (28..=31), pull request
/// url and state (32, 33), model (34), worktree base (35), whether it's its todo's main
/// conversation (36), delegated workers (37), and whether its prompt is identifiable (38).
const CONVERSATION_SELECT: &str = "SELECT c.id, c.todo_id, c.cwd, c.tool, c.tmux_name, c.session_id, c.status,
        c.status_message, c.status_updated_at, c.created_at, c.label, c.mcp_servers,
        m.id, m.name, m.hostname, m.port, m.username, m.created_at, m.updated_at, m.mcp_default,
        s.session_id IS NOT NULL, s.project_id, c.status_revision, c.reviewed,
        c.paused_kind, c.paused_until, c.worktree_source, c.branch,
        c.resume_on_reset, c.resume_off_reason, c.resume_at, c.resume_offer, c.pr_url, c.pr_state,
        c.model, c.worktree_base, COALESCE(tm.main_conversation_id = c.id, 0), c.workers, c.status_prompt_id IS NOT NULL
     FROM conversations c JOIN computers m ON m.id = c.computer_id
     LEFT JOIN sessions s ON s.tool = c.tool AND s.session_id = c.session_id
     LEFT JOIN todos tm ON tm.id = c.todo_id";

pub(crate) fn error(status: actix_web::http::StatusCode, msg: impl ToString) -> HttpResponse {
    HttpResponse::build(status).json(serde_json::json!({"error": msg.to_string()}))
}

pub(crate) fn server_error(e: impl ToString) -> HttpResponse {
    error(actix_web::http::StatusCode::INTERNAL_SERVER_ERROR, e)
}

pub(crate) fn bad_request(msg: &str) -> HttpResponse {
    error(actix_web::http::StatusCode::BAD_REQUEST, msg)
}

pub(crate) fn not_found(msg: &str) -> HttpResponse {
    error(actix_web::http::StatusCode::NOT_FOUND, msg)
}

pub(crate) fn conflict(msg: impl ToString) -> HttpResponse {
    error(actix_web::http::StatusCode::CONFLICT, msg)
}

/// Most MCP servers one selection may hold.
const MAX_MCP_SERVERS: usize = 32;

/// A selection of MCP server names: each `[A-Za-z0-9._-]{1,64}` (a file name stem under
/// `~/.ai-remote/mcp/`, so never `.` or `..`), at most 32, duplicates dropped in first-seen order.
pub(crate) fn validate_mcp_names(names: Vec<String>) -> Result<Vec<String>, String> {
    const INVALID: &str = "invalid MCP server name";
    if names.len() > MAX_MCP_SERVERS {
        return Err(INVALID.into());
    }
    let mut kept: Vec<String> = Vec::with_capacity(names.len());
    for name in names {
        let valid = (1..=64).contains(&name.len())
            && name != "."
            && name != ".."
            && name.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'));
        if !valid {
            return Err(INVALID.into());
        }
        if !kept.contains(&name) {
            kept.push(name);
        }
    }
    Ok(kept)
}

/// Validate an optional selection (`None` stays `None`).
pub(crate) fn validate_mcp_option(names: Option<Vec<String>>) -> Result<Option<Vec<String>>, String> {
    names.map(validate_mcp_names).transpose()
}

/// A selection as stored: JSON text, NULL for none.
pub(crate) fn mcp_to_sql(names: Option<&[String]>) -> Option<String> {
    names.map(|n| serde_json::to_string(n).expect("a list of strings serializes"))
}

/// A stored selection; text that isn't a JSON list of strings reads as none.
pub(crate) fn mcp_from_sql(row: &Row, idx: usize) -> rusqlite::Result<Option<Vec<String>>> {
    let text: Option<String> = row.get(idx)?;
    Ok(text.and_then(|t| serde_json::from_str(&t).ok()))
}

pub(crate) fn computer_at(row: &Row, start: usize) -> rusqlite::Result<Computer> {
    Ok(Computer {
        id: row.get(start)?,
        name: row.get(start + 1)?,
        hostname: row.get(start + 2)?,
        port: row.get(start + 3)?,
        username: row.get(start + 4)?,
        created_at: row.get(start + 5)?,
        updated_at: row.get(start + 6)?,
        mcp_default: mcp_from_sql(row, start + 7)?,
        tools: None,
    })
}

/// A computer from `SELECT {COMPUTER_COLS}, tools`: with the tools its runner reported.
pub(crate) fn computer_with_tools(row: &Row) -> rusqlite::Result<Computer> {
    let mut computer = computer_at(row, 0)?;
    computer.tools = mcp_from_sql(row, 8)?;
    Ok(computer)
}

/// A conversation row and whether its session is known (`project_id` is then the session's).
fn row_to_conversation(row: &Row) -> rusqlite::Result<(Conversation, bool)> {
    let status: String = row.get(6)?;
    let tool: String = row.get(3)?;
    let session_id: Option<String> = row.get(5)?;
    let session_id = session_id.unwrap_or_default();
    let conversation = Conversation {
        id: row.get(0)?,
        todo_id: row.get(1)?,
        cwd: row.get(2)?,
        tmux_name: row.get(4)?,
        // Older apps and the 3-argument ai-todo-open treat this as a Claude id, so it is
        // only set for Claude conversations.
        claude_session_id: (tool == "claude").then(|| session_id.clone()),
        tool,
        session_id,
        status: ConversationStatus::parse(&status).unwrap_or(ConversationStatus::Unknown),
        status_message: row.get(7)?,
        status_updated_at: row.get(8)?,
        status_revision: row.get(22)?,
        has_prompt_identity: row.get(38)?,
        reviewed: row.get(23)?,
        created_at: row.get(9)?,
        label: row.get(10)?,
        mcp_servers: mcp_from_sql(row, 11)?,
        computer: computer_at(row, 12)?,
        project_id: row.get(21)?,
        worktree_source: row.get(26)?,
        branch: row.get(27)?,
        paused: pause_from_sql(row.get(24)?, row.get(25)?).map(|pause| LimitPause {
            resume_at: row.get(30).ok().flatten(),
            offer: row.get(31).unwrap_or(false),
            ..pause
        }),
        resume_on_reset: row.get(28)?,
        resume_off_reason: row.get(29)?,
        pull_request: match (row.get::<_, Option<String>>(32)?, row.get::<_, Option<String>>(33)?) {
            (Some(url), Some(state)) => Some(PullRequest { url, state }),
            _ => None,
        },
        model: row.get(34)?,
        worktree_base: row.get(35)?,
        main: row.get::<_, i64>(36)? != 0,
        workers: row.get::<_, Option<String>>(37)?.and_then(|text| serde_json::from_str(&text).ok()),
    };
    Ok((conversation, row.get(20)?))
}

/// The stored pause, if any. Only an idle conversation is paused: a closed one keeps the
/// columns but isn't shown as paused.
fn pause_from_sql(kind: Option<String>, resets_at: Option<String>) -> Option<LimitPause> {
    kind.map(|kind| LimitPause { kind, resets_at, ..Default::default() })
}

/// A known pause kind and, if given, an RFC 3339 reset time (stored as UTC `...Z`).
pub(crate) fn normalize_pause(pause: &LimitPause) -> Result<LimitPause, &'static str> {
    if !LimitPause::KINDS.contains(&pause.kind.as_str()) {
        return Err("paused.kind must be session, weekly or limit");
    }
    let resets_at = match pause.resets_at.as_deref() {
        None => None,
        Some(at) => Some(
            chrono::DateTime::parse_from_rfc3339(at)
                .map_err(|_| "paused.resets_at must be an RFC 3339 time")?
                .with_timezone(&chrono::Utc)
                .to_rfc3339_opts(chrono::SecondsFormat::Secs, true),
        ),
    };
    Ok(LimitPause { kind: pause.kind.clone(), resets_at, ..Default::default() })
}

/// A worker list as reported: ids `[A-Za-z0-9_-]{1,80}`, a known state, at most
/// `WorkerStatus::MAX`, duplicates dropped, messages cut to 200 characters. Empty is none.
pub(crate) fn normalize_workers(workers: &[WorkerStatus]) -> Result<Option<Vec<WorkerStatus>>, &'static str> {
    if workers.len() > WorkerStatus::MAX {
        return Err("at most 50 workers");
    }
    let mut kept: Vec<WorkerStatus> = Vec::with_capacity(workers.len());
    for worker in workers {
        let id_ok = (1..=80).contains(&worker.id.len())
            && worker.id.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'));
        if !id_ok {
            return Err("invalid worker id");
        }
        if !WorkerStatus::STATES.contains(&worker.state.as_str()) {
            return Err("worker state must be working or done");
        }
        if kept.iter().any(|k| k.id == worker.id) {
            continue;
        }
        let message = worker.message.as_deref().map(str::trim).filter(|m| !m.is_empty() && worker.needs_you)
            .map(|m| m.chars().take(200).collect());
        kept.push(WorkerStatus { id: worker.id.clone(), state: worker.state.clone(), needs_you: worker.needs_you, message });
    }
    Ok((!kept.is_empty()).then_some(kept))
}

/// A conversation whose session isn't known yet gets its project matched on the fly.
fn with_project(conn: &Connection, (mut conversation, session_known): (Conversation, bool)) -> rusqlite::Result<Conversation> {
    if !session_known {
        conversation.project_id = project_for(conn, &conversation.computer.id, &conversation.cwd)?;
    }
    Ok(conversation)
}

pub(crate) fn get_computer(conn: &Connection, id: &str) -> rusqlite::Result<Option<Computer>> {
    conn.query_row(&format!("SELECT {COMPUTER_COLS}, tools FROM computers WHERE id = ?1"), params![id], computer_with_tools)
        .optional()
}

pub(crate) fn most_urgent(conversations: &[Conversation]) -> Option<&Conversation> {
    conversations.iter().min_by(|left, right| {
        urgency(left).cmp(&urgency(right)).then_with(|| {
            let left_at = left.status_updated_at.as_deref().unwrap_or("");
            let right_at = right.status_updated_at.as_deref().unwrap_or("");
            right_at.cmp(left_at)
        }).then(right.created_at.cmp(&left.created_at))
        .then(left.id.cmp(&right.id))
    })
}

fn urgency(conversation: &Conversation) -> u8 {
    match conversation.status {
        ConversationStatus::Waiting => 0,
        ConversationStatus::Busy => 1,
        ConversationStatus::Idle if !conversation.reviewed => 2,
        ConversationStatus::Idle | ConversationStatus::Unknown => 3,
        ConversationStatus::Closed => 4,
    }
}

pub(crate) fn load_conversation(conn: &Connection, todo_id: &str) -> rusqlite::Result<Option<Conversation>> {
    let mut stmt = conn.prepare(&format!("{CONVERSATION_SELECT} WHERE c.todo_id = ?1"))?;
    let rows = stmt.query_map(params![todo_id], row_to_conversation)?.collect::<rusqlite::Result<Vec<_>>>()?;
    drop(stmt);
    let loaded = rows.into_iter().map(|row| with_project(conn, row)).collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(most_urgent(&loaded).cloned())
}

#[derive(Debug)]
pub(crate) enum OpenError {
    TodoNotFound,
    NoComputer,
    UnsupportedTool,
    NoProject,
    BadRequest(&'static str),
    NoTmuxName,
    Conflict(&'static str),
    Forbidden(&'static str),
    Db(rusqlite::Error),
}

impl From<rusqlite::Error> for OpenError {
    fn from(e: rusqlite::Error) -> Self {
        OpenError::Db(e)
    }
}

/// tmux names must match `[a-z0-9-]+` per segment (ai-session-remote's slug rule).
fn slug(id: &str) -> String {
    id.chars()
        .map(|c| c.to_ascii_lowercase())
        .filter(|c| c.is_ascii_alphanumeric() || *c == '-')
        .collect()
}

pub(crate) fn is_constraint_violation(e: &rusqlite::Error) -> bool {
    matches!(e, rusqlite::Error::SqliteFailure(f, _) if f.code == ErrorCode::ConstraintViolation)
}

/// Get the todo's conversation, creating it from its project's computer if missing.
/// Reopening a closed conversation resets its status to `unknown`.
///
/// Runs in one IMMEDIATE transaction so it can't interleave with a concurrent
/// close, status update or todo delete.
///
/// `mcp_servers` (already validated) is stored only when this call creates the row.
///
/// `worktrees`: the client can create worktrees. A conversation this call creates in a git
/// project (one with a `repo_url`) whose `worktrees` setting is on then gets its own worktree:
/// see `plan_worktree`.
#[cfg(test)]
pub(crate) fn open_conversation_db(
    conn: &Connection,
    todo_id: &str,
    tool: &str,
    mcp_servers: Option<&[String]>,
    worktrees: bool,
) -> Result<Conversation, OpenError> {
    open_conversation_with(conn, todo_id, tool, mcp_servers, &OpenOptions { worktrees, ..Default::default() })
}

/// What a todo's first open may ask for beyond the tool: several agents start with the first
/// one's `model` and `base_sha`, and `agents` (1–10) says how many will start.
pub(crate) struct OpenOptions<'a> {
    pub worktrees: bool,
    pub model: Option<&'a str>,
    pub base_sha: Option<&'a str>,
    pub agents: u32,
}

impl Default for OpenOptions<'_> {
    fn default() -> Self {
        OpenOptions { worktrees: false, model: None, base_sha: None, agents: 1 }
    }
}

#[cfg(test)]
pub(crate) fn open_conversation_with(
    conn: &Connection,
    todo_id: &str,
    tool: &str,
    mcp_servers: Option<&[String]>,
    options: &OpenOptions,
) -> Result<Conversation, OpenError> {
    open_or_create(conn, todo_id, tool, mcp_servers, options, None).map(|(conversation, _)| conversation)
}

/// The todo's conversation, and whether this call created it (else it already existed).
fn open_or_create(
    conn: &Connection,
    todo_id: &str,
    tool: &str,
    mcp_servers: Option<&[String]>,
    options: &OpenOptions,
    scope: Option<&ResourceScope>,
) -> Result<(Conversation, bool), OpenError> {
    let tx = Transaction::new_unchecked(conn, TransactionBehavior::Immediate)?;
    let scope = scope.map(|scope| scope.resolve_projects(&tx)).transpose()?;
    if let Some(scope) = &scope {
        let (project, computer): (Option<String>, Option<String>) = tx.query_row(
            "SELECT t.project_id, pc.computer_id FROM todos t
             LEFT JOIN project_computers pc ON pc.project_id = t.project_id WHERE t.id = ?1",
            [todo_id],
            |r| Ok((r.get(0)?, r.get(1)?)),
        ).optional()?.ok_or(OpenError::TodoNotFound)?;
        if !scope.allows_todo(todo_id, project.as_deref()) {
            return Err(OpenError::TodoNotFound);
        }
        if let Some(existing) = load_conversation(&tx, todo_id)? {
            authorize_scoped_conversation(&tx, scope, &existing)?;
        } else if !project.as_ref().is_some_and(|id| scope.project_ids.contains(id))
            || !computer.as_ref().is_some_and(|id| scope.computer_ids.contains(id))
        {
            return Err(OpenError::TodoNotFound);
        }
    }
    let opened = open_conversation_in(&tx, todo_id, tool, mcp_servers, options)?;
    if let Some(scope) = &scope {
        authorize_scoped_conversation(&tx, scope, &opened.0)?;
    }
    tx.commit()?;
    Ok(opened)
}

fn authorize_scoped_conversation(
    conn: &Connection,
    scope: &ResourceScope,
    conversation: &Conversation,
) -> Result<(), OpenError> {
    let project: Option<String> = conn.query_row(
        "SELECT project_id FROM todos WHERE id = ?1",
        [&conversation.todo_id],
        |row| row.get(0),
    ).optional()?.ok_or(OpenError::TodoNotFound)?;
    if scope.computer_ids.contains(&conversation.computer.id)
        && conversation.project_id.as_ref().is_none_or(|id| scope.project_ids.contains(id))
        && scope.allows_todo(&conversation.todo_id, project.as_deref())
    {
        Ok(())
    } else {
        Err(OpenError::TodoNotFound)
    }
}

pub(crate) fn authorize_conversation_id(
    conn: &Connection, scope: &ResourceScope, id: &str,
) -> Result<(), OpenError> {
    let conversation = load_conversation_by_id(conn, id)?.ok_or(OpenError::TodoNotFound)?;
    authorize_scoped_conversation(conn, scope, &conversation)
}

pub(crate) fn todo_conversations_within_scope(
    conn: &Connection, scope: &ResourceScope, todo_id: &str, open_only: bool,
) -> Result<bool, OpenError> {
    let mut stmt = conn.prepare(
        "SELECT id FROM conversations WHERE todo_id = ?1 AND (NOT ?2 OR status != 'closed')",
    )?;
    let ids = stmt.query_map(params![todo_id, open_only], |row| row.get::<_, String>(0))?;
    for id in ids {
        match authorize_conversation_id(conn, scope, &id?) {
            Ok(()) => {}
            Err(OpenError::TodoNotFound) => return Ok(false),
            Err(err) => return Err(err),
        }
    }
    Ok(true)
}

/// A commit sha as git prints it, short or full.
pub(crate) fn valid_base_sha(sha: &str) -> bool {
    (7..=40).contains(&sha.len()) && sha.chars().all(|c| c.is_ascii_hexdigit())
}

fn open_conversation_in(
    conn: &Connection,
    todo_id: &str,
    tool: &str,
    mcp_servers: Option<&[String]>,
    options: &OpenOptions,
) -> Result<(Conversation, bool), OpenError> {
    let tool = tool.trim();
    if !SUPPORTED_TOOLS.contains(&tool) {
        return Err(OpenError::UnsupportedTool);
    }
    if !(1..=MAX_AGENTS as u32).contains(&options.agents) {
        return Err(OpenError::BadRequest("agents must be 1 to 10"));
    }
    let model = options.model.map(str::trim).filter(|m| !m.is_empty());
    if model.is_some_and(|m| !valid_model(m)) {
        return Err(OpenError::BadRequest(MODEL_RULE));
    }
    let base_sha = options.base_sha.map(str::trim).filter(|b| !b.is_empty());
    if base_sha.is_some_and(|b| !valid_base_sha(b)) {
        return Err(OpenError::BadRequest("base_sha must be a commit sha"));
    }
    let several = options.agents > 1;
    if !conn.prepare("SELECT 1 FROM todos WHERE id = ?1")?.exists([todo_id])? {
        return Err(OpenError::TodoNotFound);
    }

    if let Some(existing) = load_conversation(conn, todo_id)? {
        if several {
            return Err(OpenError::Conflict("This todo already has a conversation. Use Add Agent to start another."));
        }
        if existing.status == ConversationStatus::Closed {
            conn.execute(
                "UPDATE conversations SET status = 'unknown', status_message = NULL, status_updated_at = datetime('now')
                 WHERE id = ?1",
                params![existing.id],
            )?;
            let reopened = load_conversation(conn, todo_id)?.ok_or(OpenError::Db(rusqlite::Error::QueryReturnedNoRows))?;
            return Ok((reopened, false));
        }
        return Ok((existing, false));
    }
    // A Research Now todo gets its conversations from its agents' runs; one started here
    // would be no attempt (and would share the project folder).
    let starting: bool = conn.query_row(
        "SELECT EXISTS (SELECT 1 FROM run_groups g JOIN job_runs r ON r.group_id = g.id
             WHERE g.todo_id = ?1 AND r.state IN ('due', 'waiting', 'running'))",
        params![todo_id],
        |r| r.get(0),
    )?;
    if starting {
        return Err(OpenError::Conflict("The research agents are starting; their conversations appear here in a minute"));
    }

    let (project_id, cwd, own_worktree, title, computer_id): (String, String, bool, String, Option<String>) = conn
        .query_row(
            "SELECT p.id, p.folder, p.worktrees = 1 AND COALESCE(TRIM(p.repo_url), '') <> '', t.title, pc.computer_id
             FROM todos t JOIN projects p ON p.id = t.project_id
             LEFT JOIN project_computers pc ON pc.project_id = p.id WHERE t.id = ?1",
            [todo_id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
        )
        .optional()?
        .ok_or(OpenError::NoProject)?;
    let computer_id = computer_id.ok_or(OpenError::NoComputer)?;
    let own_worktree = options.worktrees && own_worktree;
    if several && !own_worktree {
        return Err(OpenError::Conflict(
            "Several agents need their own copy of the project. This project doesn't use worktrees or has no repository. Start with one agent, or turn worktrees on in the project's settings.",
        ));
    }
    let session_id = (tool == "claude").then(|| Uuid::new_v4().to_string());
    let Some(id) = insert_conversation(conn, todo_id, &computer_id, &cwd, tool, session_id.as_deref(), false, None, mcp_servers)?
    else {
        return Err(OpenError::NoTmuxName);
    };
    if own_worktree {
        plan_worktree(conn, &id, &project_id, &cwd, &title)?;
        if base_sha.is_some() {
            conn.execute("UPDATE conversations SET worktree_base = ?2 WHERE id = ?1", params![id, base_sha])?;
        }
    }
    if model.is_some() {
        conn.execute("UPDATE conversations SET model = ?2 WHERE id = ?1", params![id, model])?;
    }
    Ok((load_conversation(conn, todo_id)?.ok_or(OpenError::TodoNotFound)?, true))
}

/// Where a conversation's own worktree lives on its computer.
pub(crate) fn worktree_path(project_id: &str, conversation_id: &str) -> String {
    format!("~/.ai-remote/worktrees/{project_id}/{conversation_id}")
}

/// The branch of a conversation's worktree: `ai/<title slug>-<first 8 of its id>`. It stays
/// the same for the conversation's life, so a PR opened from it stays linked.
pub(crate) fn worktree_branch(title: &str, conversation_id: &str) -> String {
    let mut words = String::new();
    for c in title.chars().map(|c| c.to_ascii_lowercase()) {
        if c.is_ascii_alphanumeric() {
            words.push(c);
        } else if !words.is_empty() && !words.ends_with('-') {
            words.push('-');
        }
        if words.len() >= 40 {
            break;
        }
    }
    let words = words.trim_end_matches('-');
    let short: String = slug(conversation_id).chars().take(8).collect();
    if words.is_empty() {
        format!("ai/{short}")
    } else {
        format!("ai/{words}-{short}")
    }
}

/// Moves a new conversation into its own worktree of `folder`: `cwd` becomes the worktree's
/// path and `folder` is kept as its source. The computer creates it when the conversation
/// first opens (`ai-todo-open --worktree`).
fn plan_worktree(conn: &Connection, id: &str, project_id: &str, folder: &str, title: &str) -> rusqlite::Result<()> {
    conn.execute(
        "UPDATE conversations SET cwd = ?2, worktree_source = ?3, branch = ?4 WHERE id = ?1",
        params![id, worktree_path(project_id, id), folder, worktree_branch(title, id)],
    )?;
    Ok(())
}

/// At most this many conversations on one todo.
pub(crate) const MAX_AGENTS: i64 = 10;

/// What Add agent asks for beyond a duplicate.
#[derive(Default)]
pub(crate) struct AddAgentOptions<'a> {
    pub own_worktree: bool,
    pub model: Option<&'a str>,
    pub base_sha: Option<&'a str>,
}

pub(crate) fn add_agent_db(
    conn: &Connection,
    todo_id: &str,
    source_id: &str,
    tool: &str,
    label: &str,
    options: &AddAgentOptions,
    scope: Option<&ResourceScope>,
) -> Result<Conversation, OpenError> {
    let tx = Transaction::new_unchecked(conn, TransactionBehavior::Immediate)?;
    let scope = scope.map(|scope| scope.resolve_projects(&tx)).transpose()?;
    let created = duplicate_in(&tx, todo_id, source_id, tool, label, options, scope.as_ref())?;
    if let Some(scope) = &scope {
        authorize_scoped_conversation(&tx, scope, &created)?;
    }
    tx.commit()?;
    Ok(created)
}

/// What a model name may contain (`opus[1m]` included).
pub(crate) const MODEL_RULE: &str = "model may only use letters, digits, '.', '_', '-', '[' and ']'";

/// A tool's model name as the tools take it: 1–80 of letters, digits and `._-[]`.
pub(crate) fn valid_model(model: &str) -> bool {
    (1..=80).contains(&model.len()) && model.chars().all(|c| c.is_ascii_alphanumeric() || "._-[]".contains(c))
}

fn duplicate_in(
    conn: &Connection,
    todo_id: &str,
    source_id: &str,
    tool: &str,
    label: &str,
    options: &AddAgentOptions,
    scope: Option<&ResourceScope>,
) -> Result<Conversation, OpenError> {
    let model = options.model.map(str::trim).filter(|m| !m.is_empty());
    if model.is_some_and(|m| !valid_model(m)) {
        return Err(OpenError::BadRequest(MODEL_RULE));
    }
    let base_sha = options.base_sha.map(str::trim).filter(|b| !b.is_empty());
    if base_sha.is_some_and(|b| !valid_base_sha(b)) {
        return Err(OpenError::BadRequest("base_sha must be a commit sha"));
    }
    let Some(source) = load_conversation_by_id(conn, source_id)? else {
        return Err(OpenError::TodoNotFound);
    };
    if source.todo_id != todo_id {
        return Err(OpenError::TodoNotFound);
    }
    if let Some(scope) = scope {
        authorize_scoped_conversation(conn, scope, &source)?;
    }
    let count: i64 = conn.query_row("SELECT COUNT(*) FROM conversations WHERE todo_id = ?1", params![todo_id], |r| r.get(0))?;
    if count >= MAX_AGENTS {
        return Err(OpenError::Conflict("A todo has at most 10 agents"));
    }
    let label = label.trim();
    if label.is_empty() {
        return Err(OpenError::BadRequest("label is required"));
    }
    let tool = tool.trim();
    if !SUPPORTED_TOOLS.contains(&tool) {
        return Err(OpenError::UnsupportedTool);
    }
    let session_id = (tool == "claude").then(|| Uuid::new_v4().to_string());
    let Some(id) = insert_conversation(
        conn,
        todo_id,
        &source.computer.id,
        &source.cwd,
        tool,
        session_id.as_deref(),
        true,
        Some(label),
        // Cursor has no MCP selection.
        if matches!(tool, "cursor" | "antigravity") { None } else { source.mcp_servers.as_deref() },
    )?
    else {
        return Err(OpenError::NoTmuxName);
    };
    // A source from before worktrees per conversation has none: its project's folder is the
    // source then, when the project is a git project with worktrees on.
    let own_folder = match (&source.worktree_source, options.own_worktree) {
        (Some(folder), true) => Some(folder.clone()),
        (None, true) => conn
            .query_row(
                "SELECT p.folder FROM todos t JOIN projects p ON p.id = t.project_id
                 WHERE t.id = ?1 AND p.worktrees = 1 AND COALESCE(TRIM(p.repo_url), '') <> ''",
                params![todo_id],
                |r| r.get::<_, String>(0),
            )
            .optional()?,
        (_, false) => None,
    };
    match (&source.worktree_source, own_folder) {
        // Add agent: a worktree of its own, from the given commit (the computer makes it).
        (_, Some(folder)) => {
            let (project_id, title, computer_id): (Option<String>, String, Option<String>) =
                conn.query_row(
                    "SELECT t.project_id, t.title, pc.computer_id FROM todos t
                     LEFT JOIN project_computers pc ON pc.project_id = t.project_id WHERE t.id = ?1",
                    params![todo_id],
                    |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
                )?;
            let project_id = project_id.ok_or(OpenError::NoProject)?;
            if scope.is_some_and(|scope| {
                !computer_id.as_deref().is_some_and(|computer| scope.allows_project_on_computer(&project_id, computer))
            }) {
                return Err(OpenError::TodoNotFound);
            }
            plan_worktree(conn, &id, &project_id, &folder, &title)?;
            conn.execute("UPDATE conversations SET worktree_base = ?2 WHERE id = ?1", params![id, base_sha])?;
        }
        // A duplicate works in the same folder, so it shares the source's worktree.
        (Some(_), None) => {
            conn.execute(
                "UPDATE conversations SET worktree_source = ?2, branch = ?3 WHERE id = ?1",
                params![id, source.worktree_source, source.branch],
            )?;
        }
        (None, None) => {}
    }
    if model.is_some() {
        conn.execute("UPDATE conversations SET model = ?2 WHERE id = ?1", params![id, model])?;
    }
    load_conversation_by_id(conn, &id)?.ok_or(OpenError::TodoNotFound)
}

pub(crate) fn set_conversation_session_db(
    conn: &Connection,
    todo_id: &str,
    session_id: &str,
    expected: Option<&str>,
) -> Result<Conversation, OpenError> {
    let id = require_single(conn, todo_id)?;
    set_session_on(conn, &id, session_id, expected, None)
}

fn set_session_on(
    conn: &Connection,
    conversation_id: &str,
    session_id: &str,
    expected: Option<&str>,
    scope: Option<&ResourceScope>,
) -> Result<Conversation, OpenError> {
    let session_id = session_id.trim();
    if session_id.is_empty() {
        return Err(OpenError::BadRequest("session_id is required"));
    }
    let tx = Transaction::new_unchecked(conn, TransactionBehavior::Immediate)?;
    let scope = scope.map(|scope| scope.resolve_projects(&tx)).transpose()?;
    if let Some(scope) = &scope {
        let conversation = load_conversation_by_id(&tx, conversation_id)?.ok_or(OpenError::TodoNotFound)?;
        authorize_scoped_conversation(&tx, scope, &conversation)?;
        let foreign_session: bool = tx.query_row(
            "SELECT EXISTS (SELECT 1 FROM sessions WHERE tool = ?1 AND session_id = ?2 AND computer_id != ?3)",
            params![conversation.tool, session_id, conversation.computer.id],
            |row| row.get(0),
        )?;
        if foreign_session {
            return Err(OpenError::TodoNotFound);
        }
    }
    let updated = tx.execute(
        "UPDATE conversations SET session_id = ?1 WHERE id = ?2
         AND (?3 IS NULL OR COALESCE(session_id, '') = ?3 OR session_id = ?1)",
        params![session_id, conversation_id, expected],
    )?;
    let conversation = load_conversation_by_id(&tx, conversation_id)?.ok_or(OpenError::TodoNotFound)?;
    if updated == 0 {
        return Err(OpenError::Conflict("The linked session changed while the conversation was opening"));
    }
    if let Some(scope) = &scope {
        authorize_scoped_conversation(&tx, scope, &conversation)?;
    }
    if conversation.tool == "antigravity" {
        crate::runner_api::reconcile_antigravity_link(&tx, conversation_id)?;
    }
    tx.commit()?;
    Ok(conversation)
}

/// The conversation id when the todo has exactly one. More than one is a conflict:
/// the caller has to name which conversation.
fn require_single(conn: &Connection, todo_id: &str) -> Result<String, OpenError> {
    let mut stmt = conn.prepare("SELECT id FROM conversations WHERE todo_id = ?1")?;
    let ids = stmt.query_map(params![todo_id], |row| row.get(0))?.collect::<rusqlite::Result<Vec<String>>>()?;
    match ids.len() {
        0 => Err(OpenError::TodoNotFound),
        1 => Ok(ids.into_iter().next().expect("len is 1")),
        _ => Err(OpenError::Conflict("conversation_id required")),
    }
}

pub(crate) fn load_conversation_by_id(conn: &Connection, id: &str) -> rusqlite::Result<Option<Conversation>> {
    let mut stmt = conn.prepare(&format!("{CONVERSATION_SELECT} WHERE c.id = ?1"))?;
    let row = stmt.query_row(params![id], row_to_conversation).optional()?;
    drop(stmt);
    row.map(|row| with_project(conn, row)).transpose()
}

fn tmux_name_taken(conn: &Connection, name: &str) -> rusqlite::Result<bool> {
    Ok(conn
        .query_row("SELECT 1 FROM conversations WHERE tmux_name = ?1", params![name], |_| Ok(()))
        .optional()?
        .is_some())
}

/// A free tmux session name for a todo's conversation.
///
/// The first conversation is `ai/<tool>/todo-<first 8 of todo id>`, or the full todo id
/// when another todo holds the short one. A conversation that *replaces* the todo's
/// previous one also carries its own session id (`…-<first 8 of session id>`): the old
/// conversation's tmux session may still be running under the old name, and
/// `ai-todo-open` attaches to whatever runs under the name it is given.
fn pick_tmux_name(
    conn: &Connection,
    tool: &str,
    todo_id: &str,
    session_id: &str,
    replacing: bool,
) -> rusqlite::Result<Option<String>> {
    let full = slug(todo_id);
    let short: String = full.chars().take(8).collect();
    let session: String = slug(session_id).chars().take(8).collect();
    let (first, second) = if replacing {
        (format!("ai/{tool}/todo-{short}-{session}"), format!("ai/{tool}/todo-{full}-{session}"))
    } else {
        (format!("ai/{tool}/todo-{short}"), format!("ai/{tool}/todo-{full}"))
    };
    let numbered: Vec<String> = (2..=50).map(|n| format!("{second}-r{n}")).collect();
    for name in [first, second].into_iter().chain(numbered) {
        if !tmux_name_taken(conn, &name)? {
            return Ok(Some(name));
        }
    }
    Ok(None)
}

/// Insert a conversation row under a free tmux name (see `pick_tmux_name`). Returns
/// `false` when no name is free. Any other constraint error is returned as is, for the
/// caller to report: names are checked first, so it is never mistaken for a name clash.
#[allow(clippy::too_many_arguments)]
pub(crate) fn insert_conversation(
    conn: &Connection,
    todo_id: &str,
    computer_id: &str,
    cwd: &str,
    tool: &str,
    session_id: Option<&str>,
    replacing: bool,
    label: Option<&str>,
    mcp_servers: Option<&[String]>,
) -> rusqlite::Result<Option<String>> {
    let Some(name) = pick_tmux_name(conn, tool, todo_id, session_id.unwrap_or(""), replacing)? else {
        return Ok(None);
    };
    let id = Uuid::new_v4().to_string();
    conn.execute(
        "INSERT INTO conversations (id, todo_id, computer_id, cwd, tool, tmux_name, session_id, label, mcp_servers)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
        params![id, todo_id, computer_id, cwd, tool, name, session_id, label, mcp_to_sql(mcp_servers)],
    )?;
    Ok(Some(id))
}

#[derive(Debug)]
pub(crate) enum LinkError {
    TodoNotFound,
    ComputerNotFound,
    /// The todo already has a different conversation (pass `replace` to swap it).
    TodoHasConversation,
    /// That conversation is already linked to another todo (its id).
    SessionTaken(String),
    NoTmuxName,
    /// The todo has more than one conversation, so a todo-scoped replace cannot pick one.
    Ambiguous,
    ProjectRequired,
    ProjectNotFound,
    Db(rusqlite::Error),
}

impl From<rusqlite::Error> for LinkError {
    fn from(e: rusqlite::Error) -> Self {
        LinkError::Db(e)
    }
}

/// The todo a (tool, session) conversation is linked to, other than `except_todo`.
fn todo_linked_to(conn: &Connection, tool: &str, session_id: &str, except_todo: &str) -> rusqlite::Result<Option<String>> {
    conn.query_row(
        "SELECT todo_id FROM conversations WHERE tool = ?1 AND session_id = ?2 AND todo_id != ?3",
        params![tool, session_id, except_todo],
        |r| r.get(0),
    )
    .optional()
}

/// Turn a failed conversation insert into the most specific link error: the session is
/// linked elsewhere (409), the todo or computer is gone (404), or a database error (500).
fn link_insert_error(conn: &Connection, e: rusqlite::Error, todo_id: &str, target: &LinkTarget) -> LinkError {
    if !is_constraint_violation(&e) {
        return LinkError::Db(e);
    }
    match todo_linked_to(conn, target.tool, target.session_id, todo_id) {
        Ok(Some(other)) => return LinkError::SessionTaken(other),
        Ok(None) => {}
        Err(e) => return LinkError::Db(e),
    }
    match conn.query_row("SELECT 1 FROM todos WHERE id = ?1", params![todo_id], |_| Ok(())).optional() {
        Ok(None) => return LinkError::TodoNotFound,
        Ok(Some(())) => {}
        Err(e) => return LinkError::Db(e),
    }
    match get_computer(conn, target.computer_id) {
        Ok(None) => LinkError::ComputerNotFound,
        Ok(Some(_)) => LinkError::Db(e),
        Err(e) => LinkError::Db(e),
    }
}

/// Validated, trimmed fields of a link request.
pub(crate) struct LinkTarget<'a> {
    pub computer_id: &'a str,
    pub tool: &'a str,
    pub session_id: &'a str,
    pub cwd: &'a str,
}

/// Checks a link request's fields; returns the 400 message on failure.
fn link_target<'a>(computer_id: &'a str, tool: &'a str, session_id: &'a str, cwd: &'a str) -> Result<LinkTarget<'a>, &'static str> {
    let tool = tool.trim();
    if !SUPPORTED_TOOLS.contains(&tool) {
        return Err("Unsupported tool");
    }
    let session_id = session_id.trim();
    if session_id.is_empty() || session_id.chars().any(char::is_whitespace) {
        return Err("session_id is required (no spaces)");
    }
    if !valid_text(cwd) {
        return Err("cwd is required");
    }
    Ok(LinkTarget { computer_id: computer_id.trim(), tool, session_id, cwd: cwd.trim() })
}

/// Link an existing conversation to a todo, in one IMMEDIATE transaction.
/// Linking the conversation the todo already has is a no-op; a different one needs `replace`.
pub(crate) fn link_conversation_db(
    conn: &Connection,
    todo_id: &str,
    target: &LinkTarget,
    replace: bool,
) -> Result<Conversation, LinkError> {
    let tx = Transaction::new_unchecked(conn, TransactionBehavior::Immediate)?;
    let todo_exists = tx
        .query_row("SELECT 1 FROM todos WHERE id = ?1", params![todo_id], |_| Ok(()))
        .optional()?
        .is_some();
    if !todo_exists {
        return Err(LinkError::TodoNotFound);
    }
    if get_computer(&tx, target.computer_id)?.is_none() {
        return Err(LinkError::ComputerNotFound);
    }
    if let Some(other) = todo_linked_to(&tx, target.tool, target.session_id, todo_id)? {
        return Err(LinkError::SessionTaken(other));
    }
    let mut replacing = false;
    if let Some(existing) = load_conversation(&tx, todo_id)? {
        let same = existing.tool == target.tool
            && existing.session_id == target.session_id
            && existing.computer.id == target.computer_id
            && existing.cwd == target.cwd;
        if same {
            return Ok(existing);
        }
        if !replace {
            return Err(LinkError::TodoHasConversation);
        }
        let count: i64 = tx.query_row("SELECT COUNT(*) FROM conversations WHERE todo_id = ?1", params![todo_id], |r| r.get(0))?;
        if count > 1 {
            return Err(LinkError::Ambiguous);
        }
        tx.execute("DELETE FROM conversations WHERE id = ?1", params![existing.id])?;
        replacing = true;
    }
    match insert_conversation(&tx, todo_id, target.computer_id, target.cwd, target.tool, Some(target.session_id), replacing, None, None) {
        Ok(Some(_)) => {}
        Ok(None) => return Err(LinkError::NoTmuxName),
        Err(e) => return Err(link_insert_error(&tx, e, todo_id, target)),
    }
    let conversation = load_conversation(&tx, todo_id)?.ok_or(LinkError::TodoNotFound)?;
    tx.commit()?;
    Ok(conversation)
}

/// The new todo's fields for `todo_from_conversation_db`.
pub(crate) struct NewTodo<'a> {
    pub title: &'a str,
    pub project_id: &'a str,
    pub importance: Option<Importance>,
    pub due_date: Option<&'a str>,
}

/// Create a todo linked to an existing conversation, in one IMMEDIATE transaction.
pub(crate) fn todo_from_conversation_db(
    conn: &Connection,
    new: &NewTodo,
    target: &LinkTarget,
) -> Result<TodoWithConversation, LinkError> {
    let tx = Transaction::new_unchecked(conn, TransactionBehavior::Immediate)?;
    if get_computer(&tx, target.computer_id)?.is_none() {
        return Err(LinkError::ComputerNotFound);
    }
    if let Some(other) = todo_linked_to(&tx, target.tool, target.session_id, "")? {
        return Err(LinkError::SessionTaken(other));
    }
    let project_id = new.project_id.trim();
    if project_id.is_empty() {
        return Err(LinkError::ProjectRequired);
    }
    if !crate::projects::project_exists(&tx, project_id)? {
        return Err(LinkError::ProjectNotFound);
    }
    let todo_id = insert_todo(&tx, new.title, new.importance, new.due_date, Some(project_id))?;
    match insert_conversation(&tx, &todo_id, target.computer_id, target.cwd, target.tool, Some(target.session_id), false, None, None) {
        Ok(Some(_)) => {}
        Ok(None) => return Err(LinkError::NoTmuxName),
        Err(e) => return Err(link_insert_error(&tx, e, &todo_id, target)),
    }
    let todo = tx.query_row(&format!("SELECT {SELECT_COLS} FROM todos WHERE id = ?1"), params![todo_id], row_to_todo)?;
    let conversation = load_conversation(&tx, &todo_id)?.ok_or(LinkError::TodoNotFound)?;
    tx.commit()?;
    Ok(TodoWithConversation { todo, conversation })
}

fn link_error_response(e: LinkError) -> HttpResponse {
    match e {
        LinkError::TodoNotFound => not_found("Todo not found"),
        LinkError::ComputerNotFound => not_found("Computer not found"),
        LinkError::TodoHasConversation => {
            conflict("Todo already has a different conversation; pass ?replace=true to replace it")
        }
        LinkError::SessionTaken(other) => conflict(format!("That conversation is already linked to todo {other}")),
        LinkError::NoTmuxName => conflict("No free tmux session name for this todo"),
        LinkError::Ambiguous => conflict("conversation_id required"),
        LinkError::ProjectRequired => bad_request("project_id is required"),
        LinkError::ProjectNotFound => not_found("Project not found"),
        LinkError::Db(e) => server_error(e),
    }
}

/// A status post that matched a conversation: whose it is and what it was before.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct StatusChange {
    pub todo_id: String,
    pub old: ConversationStatus,
    pub applied: bool,
    /// The update left the conversation paused by a usage limit.
    pub paused: bool,
}

/// Apply a hook status update to the `(tool, session_id)` conversation (UNIQUE, so at most
/// one). `None` when there is no such conversation or it is closed: a hook that lands after
/// the user closed the conversation must not make it look live again.
#[cfg(test)]
pub(crate) fn set_status_db(
    conn: &Connection,
    tool: &str,
    session_id: &str,
    req: &ConversationStatusRequest,
) -> rusqlite::Result<Option<StatusChange>> {
    set_status_for_computer(conn, tool, session_id, req, None)
}

fn set_status_for_computer(
    conn: &Connection,
    tool: &str,
    session_id: &str,
    req: &ConversationStatusRequest,
    computer: Option<&str>,
) -> rusqlite::Result<Option<StatusChange>> {
    // IMMEDIATE: take the write lock before reading, so a concurrent writer makes this wait
    // (busy timeout) instead of failing the update on a stale read snapshot.
    let tx = Transaction::new_unchecked(conn, TransactionBehavior::Immediate)?;
    type Current = (String, String, Option<i64>, Option<i64>, String, Option<String>, Option<String>);
    let current: Option<Current> = tx
        .query_row(
            "SELECT todo_id, status, status_event_ns, status_turn_ns, id, paused_kind, paused_until
             FROM conversations WHERE tool = ?1 AND session_id = ?2 AND status != 'closed'
             AND (?3 IS NULL OR computer_id = ?3)",
            params![tool, session_id, computer],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?, r.get(6)?)),
        )
        .optional()?;
    let Some((todo_id, old, event_ns, turn_ns, conversation_id, stored_kind, stored_until)) = current else { return Ok(None) };
    let old = ConversationStatus::parse(&old).unwrap_or(ConversationStatus::Unknown);
    if event_ns.is_some_and(|previous| req.event_timestamp_ns.is_some_and(|next| next < previous || (next == previous && req.status != old))
        || (matches!(tool, "codex" | "claude") && req.event_timestamp_ns.is_none())) {
        return Ok(Some(StatusChange { todo_id, old, applied: false, paused: false }));
    }
    let new_turn = req.turn_started_ns.is_some_and(|next| turn_ns.is_none_or(|previous| next > previous));
    // Only an idle conversation is paused; the caller validated the pause.
    let pause = req.paused.as_ref().filter(|_| req.status == ConversationStatus::Idle);
    // The same pause reported again (Codex's Stop hook and notify both send it) is not a new
    // limit hit: it keeps the plan, the offer and the lease, and isn't counted twice.
    let repeat = pause.is_some_and(|p| {
        old == ConversationStatus::Idle && !new_turn && stored_kind.as_deref() == Some(p.kind.as_str())
            && stored_until.as_deref() == p.resets_at.as_deref()
    });
    let fresh = pause.filter(|_| !repeat);
    let prompt_id = req.prompt_id.as_deref().filter(|id| !id.is_empty() && id.len() <= 128);
    // `reviewed` means the user has seen this turn's result. A change within the same turn
    // (Claude compacting an idle conversation on its own, a resumed tool reporting unknown)
    // isn't a new result; a new turn or a question for the user is. Without turn identity
    // every change counts, as before.
    tx.execute(
        "UPDATE conversations SET
         status_revision = status_revision + CASE WHEN status != ?1 OR (?1 = 'waiting' AND (status_message IS NOT ?2 OR status_prompt_id IS NOT ?12)) OR ?7 THEN 1 ELSE 0 END,
         reviewed = CASE WHEN ?7 THEN 0 WHEN status = ?1 THEN reviewed
                         WHEN ?1 != 'waiting' AND ?6 IS NOT NULL AND status_turn_ns = ?6 THEN reviewed
                         ELSE 0 END,
         status_updated_at = CASE WHEN status != ?1 OR status_message IS NOT ?2 OR ?7 THEN datetime('now') ELSE status_updated_at END,
         status_prompt_id = CASE WHEN ?1 = 'waiting' THEN ?12 ELSE NULL END,
         status = ?1, status_message = ?2, status_event_ns = COALESCE(?5, status_event_ns),
         status_turn_ns = CASE WHEN ?7 THEN ?6 ELSE status_turn_ns END,
         paused_kind = CASE WHEN ?8 IS NOT NULL THEN ?8 WHEN status != ?1 OR ?7 THEN NULL ELSE paused_kind END,
         paused_until = CASE WHEN ?8 IS NOT NULL THEN ?9 WHEN status != ?1 OR ?7 THEN NULL ELSE paused_until END,
         resume_at = CASE WHEN ?8 IS NOT NULL OR status != ?1 OR ?7 THEN NULL ELSE resume_at END,
         resume_offer = CASE WHEN ?8 IS NOT NULL OR status != ?1 OR ?7 THEN 0 ELSE resume_offer END,
         resume_token = CASE WHEN ?8 IS NOT NULL OR status != ?1 OR ?7 THEN NULL ELSE resume_token END,
         resume_lease_until = CASE WHEN ?8 IS NOT NULL OR status != ?1 OR ?7 THEN NULL ELSE resume_lease_until END,
         pending_approval = CASE WHEN ?1 != 'waiting' OR status != 'waiting' OR status_message IS NOT ?2 OR status_prompt_id IS NOT ?12 OR ?7 THEN NULL ELSE pending_approval END,
         workers = ?10
         WHERE tool = ?3 AND session_id = ?4 AND status != 'closed' AND (?11 IS NULL OR computer_id = ?11)",
        params![
            req.status.as_str(),
            req.message,
            tool,
            session_id,
            req.event_timestamp_ns,
            req.turn_started_ns,
            new_turn,
            fresh.map(|p| p.kind.as_str()),
            fresh.and_then(|p| p.resets_at.as_deref()),
            req.workers.as_ref().filter(|w| !w.is_empty()).map(|w| serde_json::to_string(w).expect("workers serialize")),
            computer,
            prompt_id,
        ],
    )?;
    if fresh.is_some() {
        crate::resume::note_limit_hit(&tx, &conversation_id, chrono::Utc::now())?;
    }
    tx.commit()?;
    Ok(Some(StatusChange { todo_id, old, applied: true, paused: pause.is_some() }))
}

pub(crate) fn valid_text(s: &str) -> bool {
    !s.trim().is_empty()
}

fn valid_hostname(s: &str) -> bool {
    valid_text(s) && !s.chars().any(char::is_whitespace)
}

fn valid_port(p: Option<u16>) -> bool {
    p != Some(0)
}

// ---------------------------------------------------------------------------
// Computers
// ---------------------------------------------------------------------------

pub async fn list_computers(pool: web::Data<DbPool>, scope: RequestScope, helper: RequestHelper) -> HttpResponse {
    let conn = match pool.get() {
        Ok(c) => c,
        Err(e) => return server_error(e),
    };
    let mut stmt = match conn.prepare(&format!("SELECT {COMPUTER_COLS}, tools FROM computers ORDER BY name")) {
        Ok(s) => s,
        Err(e) => return server_error(e),
    };
    let mut computers: Vec<Computer> = match stmt.query_map([], computer_with_tools) {
        Ok(rows) => match rows.collect::<rusqlite::Result<_>>() {
            Ok(v) => v,
            Err(e) => return server_error(e),
        },
        Err(e) => return server_error(e),
    };
    if let Some(scope) = scope {
        computers.retain(|computer| scope.computer_ids.contains(&computer.id));
    }
    if let Some(helper) = helper {
        computers.retain(|computer| computer.id == helper.0);
    }
    HttpResponse::Ok().json(computers)
}

pub async fn create_computer(
    pool: web::Data<DbPool>,
    body: web::Json<CreateComputerRequest>,
    broadcaster: web::Data<Broadcaster>,
) -> HttpResponse {
    if !valid_text(&body.name) || !valid_hostname(&body.hostname) || !valid_text(&body.username) {
        return bad_request("name, hostname and username are required (hostname without spaces)");
    }
    if !valid_port(body.port) {
        return bad_request("port must be 1-65535");
    }
    let conn = match pool.get() {
        Ok(c) => c,
        Err(e) => return server_error(e),
    };
    let id = Uuid::new_v4().to_string();
    if let Err(e) = conn.execute(
        "INSERT INTO computers (id, name, hostname, port, username) VALUES (?1, ?2, ?3, ?4, ?5)",
        params![id, body.name.trim(), body.hostname.trim(), body.port.unwrap_or(22), body.username.trim()],
    ) {
        return server_error(e);
    }
    broadcaster.send();
    match get_computer(&conn, &id) {
        Ok(Some(c)) => HttpResponse::Created().json(c),
        Ok(None) => not_found("Computer not found"),
        Err(e) => server_error(e),
    }
}

pub async fn update_computer(
    pool: web::Data<DbPool>,
    path: web::Path<String>,
    body: web::Json<UpdateComputerRequest>,
    broadcaster: web::Data<Broadcaster>,
    scope: RequestScope,
) -> HttpResponse {
    let id = path.into_inner();
    if let Some(scope) = scope {
        if !scope.computer_ids.contains(&id) {
            return not_found("Computer not found");
        }
        if body.hostname.is_some() || body.port.is_some() || body.username.is_some() {
            return forbidden("Changing a computer's SSH settings requires a full-access token");
        }
    }
    if body.name.as_deref().is_some_and(|s| !valid_text(s))
        || body.hostname.as_deref().is_some_and(|s| !valid_hostname(s))
        || body.username.as_deref().is_some_and(|s| !valid_text(s))
    {
        return bad_request("name, hostname and username cannot be empty (hostname without spaces)");
    }
    if !valid_port(body.port) {
        return bad_request("port must be 1-65535");
    }
    let mcp_default = match body.mcp_default.clone().map(validate_mcp_option).transpose() {
        Ok(names) => names,
        Err(msg) => return bad_request(&msg),
    };
    let conn = match pool.get() {
        Ok(c) => c,
        Err(e) => return server_error(e),
    };
    let affected = conn.execute(
        "UPDATE computers SET
            name = COALESCE(?1, name),
            hostname = COALESCE(?2, hostname),
            port = COALESCE(?3, port),
            username = COALESCE(?4, username),
            mcp_default = CASE WHEN ?5 THEN ?6 ELSE mcp_default END,
            updated_at = datetime('now')
         WHERE id = ?7",
        params![
            body.name.as_deref().map(str::trim),
            body.hostname.as_deref().map(str::trim),
            body.port,
            body.username.as_deref().map(str::trim),
            mcp_default.is_some(),
            mcp_default.as_ref().and_then(|d| mcp_to_sql(d.as_deref())),
            id
        ],
    );
    match affected {
        Ok(0) => return not_found("Computer not found"),
        Ok(_) => {}
        Err(e) => return server_error(e),
    }
    broadcaster.send();
    match get_computer(&conn, &id) {
        Ok(Some(c)) => HttpResponse::Ok().json(c),
        Ok(None) => not_found("Computer not found"),
        Err(e) => server_error(e),
    }
}

pub async fn delete_computer(
    pool: web::Data<DbPool>,
    path: web::Path<String>,
    broadcaster: web::Data<Broadcaster>,
) -> HttpResponse {
    let id = path.into_inner();
    let conn = match pool.get() {
        Ok(c) => c,
        Err(e) => return server_error(e),
    };
    let deleted = (|| -> rusqlite::Result<Option<usize>> {
        let tx = Transaction::new_unchecked(&conn, TransactionBehavior::Immediate)?;
        if tx.prepare("SELECT 1 FROM project_computers WHERE computer_id = ?1")?.exists([&id])? {
            return Ok(None);
        }
        let changes = tx.execute("DELETE FROM computers WHERE id = ?1", [&id])?;
        tx.commit()?;
        Ok(Some(changes))
    })();
    match deleted {
        Ok(Some(0)) => not_found("Computer not found"),
        Ok(Some(_)) => {
            broadcaster.send();
            HttpResponse::Ok().json(DeleteResponse { deleted: id })
        }
        Ok(None) => conflict("Computer is still used by a project"),
        Err(e) if is_constraint_violation(&e) => conflict("Computer is still used by a conversation"),
        Err(e) => server_error(e),
    }
}

// ---------------------------------------------------------------------------
// Conversations
// ---------------------------------------------------------------------------

#[derive(serde::Deserialize)]
pub struct ConversationsQuery {
    pub show: Option<String>,
}

/// Every conversation, newest first. By default it leaves out the conversations of
/// archived todos, the same todos `GET /api/todos` leaves out, so a list never shows
/// a conversation whose todo it can't name. `?show=all` includes them.
pub async fn list_conversations(pool: web::Data<DbPool>, query: web::Query<ConversationsQuery>, scope: RequestScope, helper: RequestHelper) -> HttpResponse {
    let conn = match pool.get() {
        Ok(c) => c,
        Err(e) => return server_error(e),
    };
    if let Some(helper) = helper {
        let result = (|| -> rusqlite::Result<Vec<_>> {
            let mut stmt = conn.prepare(
                "SELECT id, tool, session_id, status, tmux_name FROM conversations c
                 WHERE computer_id = ?1 AND status != 'closed'
                 AND NOT EXISTS (SELECT 1 FROM todos t WHERE t.id = c.todo_id
                     AND t.completed = 1 AND t.completed_at IS NOT NULL AND t.completed_at < datetime('now', '-1 day'))",
            )?;
            let rows = stmt.query_map([&helper.0], |row| Ok(serde_json::json!({
                "id": row.get::<_, String>(0)?,
                "tool": row.get::<_, String>(1)?,
                "session_id": row.get::<_, String>(2)?,
                "status": row.get::<_, String>(3)?,
                "tmux_name": row.get::<_, String>(4)?,
                "computer": {"id": helper.0}
            })))?;
            rows.collect()
        })();
        return match result {
            Ok(rows) => HttpResponse::Ok().json(rows),
            Err(err) => server_error(err),
        };
    }
    // Read linked todo grants and conversation metadata from the same snapshot.
    let _snapshot = if scope.is_some() {
        match conn.unchecked_transaction() {
            Ok(transaction) => Some(transaction),
            Err(err) => return server_error(err),
        }
    } else {
        None
    };
    let scope = match resolve_scope(&conn, scope) {
        Ok(scope) => scope,
        Err(response) => return response,
    };
    let filter = match query.show.as_deref() {
        None => {
            "WHERE NOT EXISTS (SELECT 1 FROM todos t WHERE t.id = c.todo_id
                 AND t.completed = 1 AND t.completed_at IS NOT NULL AND t.completed_at < datetime('now', '-1 day'))"
        }
        Some("all") => "",
        Some(_) => return error(actix_web::http::StatusCode::BAD_REQUEST, "Invalid show"),
    };
    let mut stmt = match conn.prepare(&format!("{CONVERSATION_SELECT} {filter} ORDER BY c.created_at DESC")) {
        Ok(s) => s,
        Err(e) => return server_error(e),
    };
    let rows: Vec<(Conversation, bool)> = match stmt.query_map([], row_to_conversation) {
        Ok(rows) => match rows.collect::<rusqlite::Result<_>>() {
            Ok(v) => v,
            Err(e) => return server_error(e),
        },
        Err(e) => return server_error(e),
    };
    let mut conversations: Vec<Conversation> = match rows.into_iter().map(|row| with_project(&conn, row)).collect() {
        Ok(v) => v,
        Err(e) => return server_error(e),
    };
    if let Some(scope) = scope {
        let mut todo_project = match conn.prepare("SELECT project_id FROM todos WHERE id = ?1") {
            Ok(stmt) => stmt,
            Err(err) => return server_error(err),
        };
        let mut visible = Vec::new();
        for conversation in conversations {
            if !scope.computer_ids.contains(&conversation.computer.id)
                || conversation.project_id.as_ref().is_some_and(|id| !scope.project_ids.contains(id))
            {
                continue;
            }
            let project: Option<String> = match todo_project.query_row([&conversation.todo_id], |row| row.get(0)) {
                Ok(project) => project,
                Err(rusqlite::Error::QueryReturnedNoRows) => continue,
                Err(err) => return server_error(err),
            };
            if scope.allows_todo(&conversation.todo_id, project.as_deref()) {
                visible.push(conversation);
            }
        }
        conversations = visible;
    }
    HttpResponse::Ok().json(conversations)
}

pub async fn list_todo_conversations(pool: web::Data<DbPool>, path: web::Path<String>) -> HttpResponse {
    let conn = match pool.get() {
        Ok(c) => c,
        Err(e) => return server_error(e),
    };
    let todo_id = path.into_inner();
    let mut stmt = match conn.prepare(&format!("{CONVERSATION_SELECT} WHERE c.todo_id = ?1 ORDER BY c.created_at")) {
        Ok(s) => s,
        Err(e) => return server_error(e),
    };
    let rows: Vec<(Conversation, bool)> = match stmt.query_map(params![todo_id], row_to_conversation) {
        Ok(rows) => match rows.collect::<rusqlite::Result<_>>() {
            Ok(v) => v,
            Err(e) => return server_error(e),
        },
        Err(e) => return server_error(e),
    };
    let conversations: Vec<Conversation> = match rows.into_iter().map(|row| with_project(&conn, row)).collect() {
        Ok(v) => v,
        Err(e) => return server_error(e),
    };
    HttpResponse::Ok().json(conversations)
}

pub async fn get_conversation(pool: web::Data<DbPool>, path: web::Path<String>) -> HttpResponse {
    let conn = match pool.get() {
        Ok(c) => c,
        Err(e) => return server_error(e),
    };
    match load_conversation(&conn, &path.into_inner()) {
        Ok(Some(c)) => HttpResponse::Ok().json(c),
        Ok(None) => not_found("Todo has no conversation"),
        Err(e) => server_error(e),
    }
}

pub async fn open_conversation(
    pool: web::Data<DbPool>,
    path: web::Path<String>,
    body: web::Json<OpenConversationRequest>,
    broadcaster: web::Data<Broadcaster>,
    scope: RequestScope,
) -> HttpResponse {
    let conn = match pool.get() {
        Ok(c) => c,
        Err(e) => return server_error(e),
    };
    let mcp_servers = match validate_mcp_option(body.mcp_servers.clone()) {
        Ok(names) => names,
        Err(msg) => return bad_request(&msg),
    };
    let options = OpenOptions {
        worktrees: body.worktrees,
        model: body.model.as_deref(),
        base_sha: body.base_sha.as_deref(),
        agents: body.agents.unwrap_or(1),
    };
    match open_or_create(&conn, &path.into_inner(), &body.tool, mcp_servers.as_deref(), &options,
        scope.as_ref().map(|scope| scope.as_ref()),
    ) {
        Ok((c, created)) => {
            broadcaster.send();
            // `created`: the app may start this conversation with a first message, or remove
            // it when that start fails; one that already existed is never touched.
            let mut body = match serde_json::to_value(&c) {
                Ok(v) => v,
                Err(e) => return server_error(e),
            };
            body["created"] = serde_json::Value::Bool(created);
            HttpResponse::Ok().json(body)
        }
        Err(err) => open_error(err),
    }
}

pub async fn duplicate_conversation(
    pool: web::Data<DbPool>,
    path: web::Path<String>,
    body: web::Json<DuplicateConversationRequest>,
    broadcaster: web::Data<Broadcaster>,
    scope: RequestScope,
) -> HttpResponse {
    let conn = match pool.get() {
        Ok(c) => c,
        Err(e) => return server_error(e),
    };
    let options = AddAgentOptions {
        own_worktree: body.own_worktree,
        model: body.model.as_deref(),
        base_sha: body.base_sha.as_deref(),
    };
    match add_agent_db(
        &conn,
        &path.into_inner(),
        &body.source_id,
        &body.tool,
        &body.label,
        &options,
        scope.as_ref().map(|scope| scope.as_ref()),
    ) {
        Ok(c) => {
            broadcaster.send();
            HttpResponse::Ok().json(c)
        }
        Err(OpenError::TodoNotFound) => not_found("Conversation not found"),
        Err(e) => open_error(e),
    }
}

pub async fn set_conversation_session(
    pool: web::Data<DbPool>,
    path: web::Path<String>,
    body: web::Json<SetConversationSessionRequest>,
    broadcaster: web::Data<Broadcaster>,
) -> HttpResponse {
    let conn = match pool.get() {
        Ok(c) => c,
        Err(e) => return server_error(e),
    };
    match set_conversation_session_db(
        &conn, &path.into_inner(), &body.session_id, body.expected_session_id.as_deref(),
    ) {
        Ok(c) => {
            broadcaster.send();
            HttpResponse::Ok().json(c)
        }
        Err(OpenError::TodoNotFound) => not_found("Todo has no conversation"),
        Err(OpenError::Db(e)) if is_constraint_violation(&e) => conflict("That conversation is already linked to another todo"),
        Err(e) => open_error(e),
    }
}

pub(crate) fn open_error(e: OpenError) -> HttpResponse {
    match e {
        OpenError::TodoNotFound => not_found("Todo not found"),
        OpenError::NoComputer => conflict("The project has no computer assigned"),
        OpenError::UnsupportedTool => bad_request("Unsupported tool"),
        OpenError::NoProject => bad_request("project_id is required"),
        OpenError::BadRequest(msg) => bad_request(msg),
        OpenError::NoTmuxName => conflict("No free tmux session name for this todo"),
        OpenError::Conflict(msg) => conflict(msg),
        OpenError::Forbidden(msg) => forbidden(msg),
        OpenError::Db(e) => server_error(e),
    }
}

#[derive(serde::Deserialize)]
pub struct LinkQuery {
    #[serde(default)]
    pub replace: bool,
}

pub async fn link_conversation(
    pool: web::Data<DbPool>,
    path: web::Path<String>,
    query: web::Query<LinkQuery>,
    body: web::Json<LinkConversationRequest>,
    broadcaster: web::Data<Broadcaster>,
) -> HttpResponse {
    let target = match link_target(&body.computer_id, &body.tool, &body.session_id, &body.cwd) {
        Ok(t) => t,
        Err(msg) => return bad_request(msg),
    };
    let conn = match pool.get() {
        Ok(c) => c,
        Err(e) => return server_error(e),
    };
    match link_conversation_db(&conn, &path.into_inner(), &target, query.replace) {
        Ok(c) => {
            broadcaster.send();
            HttpResponse::Ok().json(c)
        }
        Err(e) => link_error_response(e),
    }
}

pub async fn todo_from_conversation(
    pool: web::Data<DbPool>,
    body: web::Json<TodoFromConversationRequest>,
    broadcaster: web::Data<Broadcaster>,
) -> HttpResponse {
    let title = body.title.trim();
    if title.is_empty() {
        return bad_request("Title cannot be empty");
    }
    let target = match link_target(&body.computer_id, &body.tool, &body.session_id, &body.cwd) {
        Ok(t) => t,
        Err(msg) => return bad_request(msg),
    };
    let conn = match pool.get() {
        Ok(c) => c,
        Err(e) => return server_error(e),
    };
    let project_id = body.project_id.trim();
    if project_id.is_empty() {
        return bad_request("project_id is required");
    }
    let new = NewTodo {
        title,
        project_id,
        importance: body.importance,
        due_date: body.due_date.as_deref(),
    };
    match todo_from_conversation_db(&conn, &new, &target) {
        Ok(created) => {
            broadcaster.send();
            HttpResponse::Created().json(created)
        }
        Err(e) => link_error_response(e),
    }
}

fn close_conversation_id(conn: &Connection, id: &str) -> Result<Conversation, OpenError> {
    let updated = conn.execute(
        "UPDATE conversations SET status = 'closed', pending_approval = NULL, status_message = NULL, status_updated_at = datetime('now')
         WHERE id = ?1",
        params![id],
    )?;
    if updated == 0 {
        return Err(OpenError::TodoNotFound);
    }
    load_conversation_by_id(conn, id)?.ok_or(OpenError::TodoNotFound)
}

/// "Continue with this": `id` becomes its todo's main conversation and every other open
/// conversation of the todo is closed (rows, sessions, worktrees and branches are kept).
/// Returns the ones it closed, so the app can stop their tmux sessions.
fn continue_with_db(conn: &Connection, id: &str, scope: RequestScope) -> Result<Vec<Conversation>, OpenError> {
    let tx = Transaction::new_unchecked(conn, TransactionBehavior::Immediate)?;
    let (todo_id, status): (String, String) = tx
        .query_row("SELECT todo_id, status FROM conversations WHERE id = ?1", params![id], |r| Ok((r.get(0)?, r.get(1)?)))
        .optional()?
        .ok_or(OpenError::TodoNotFound)?;
    if let Some(scope) = &scope {
        let scope = scope.resolve_projects(&tx)?;
        authorize_conversation_id(&tx, &scope, id)?;
        if !todo_conversations_within_scope(&tx, &scope, &todo_id, true)? {
            return Err(OpenError::Forbidden("Continuing would close a conversation outside your grants"));
        }
    }
    if status == "closed" {
        return Err(OpenError::Conflict("This conversation is closed; reopen it first"));
    }
    tx.execute("UPDATE todos SET main_conversation_id = ?2 WHERE id = ?1", params![todo_id, id])?;
    // A research attempt: its findings become the idea's chosen findings.
    let attempt: Option<(String, String)> = tx
        .query_row("SELECT id, group_id FROM job_runs WHERE conversation_id = ?1 AND group_id IS NOT NULL", params![id], |r| {
            Ok((r.get(0)?, r.get(1)?))
        })
        .optional()?;
    if let Some((run_id, group_id)) = attempt {
        if scope.is_some() {
            return Err(OpenError::Forbidden("Selecting a research result requires a full-access token"));
        }
        tx.execute("UPDATE run_groups SET chosen_run_id = ?2 WHERE id = ?1", params![group_id, run_id])?;
        tx.execute(
            "UPDATE ideas SET findings = f.findings, updated_at = datetime('now')
             FROM idea_findings f WHERE f.run_id = ?2 AND ideas.group_id = ?1",
            params![group_id, run_id],
        )?;
    }
    let others: Vec<String> = {
        let mut stmt = tx.prepare("SELECT id FROM conversations WHERE todo_id = ?1 AND id != ?2 AND status != 'closed' ORDER BY created_at, id")?;
        let rows = stmt.query_map(params![todo_id, id], |r| r.get(0))?;
        rows.collect::<rusqlite::Result<_>>()?
    };
    let mut closed = Vec::new();
    for other in others {
        closed.push(close_conversation_id(&tx, &other)?);
    }
    tx.commit()?;
    Ok(closed)
}

/// A closed conversation opens again (its status is unknown until its hooks report).
pub(crate) fn reopen_db(conn: &Connection, id: &str) -> Result<Conversation, OpenError> {
    conn.execute(
        "UPDATE conversations SET status = 'unknown', status_message = NULL, status_updated_at = datetime('now')
         WHERE id = ?1 AND status = 'closed'",
        params![id],
    )?;
    load_conversation_by_id(conn, id)?.ok_or(OpenError::TodoNotFound)
}

pub async fn continue_with_conversation(
    pool: web::Data<DbPool>,
    path: web::Path<String>,
    broadcaster: web::Data<Broadcaster>,
    scope: RequestScope,
) -> HttpResponse {
    let conn = match pool.get() {
        Ok(c) => c,
        Err(e) => return server_error(e),
    };
    match continue_with_db(&conn, &path.into_inner(), scope) {
        Ok(closed) => {
            broadcaster.send();
            HttpResponse::Ok().json(closed)
        }
        Err(OpenError::TodoNotFound) => not_found("Conversation not found"),
        Err(e) => open_error(e),
    }
}

pub async fn reopen_conversation(
    pool: web::Data<DbPool>,
    path: web::Path<String>,
    broadcaster: web::Data<Broadcaster>,
    scope: RequestScope,
) -> HttpResponse {
    let conn = match pool.get() {
        Ok(c) => c,
        Err(e) => return server_error(e),
    };
    let id = path.into_inner();
    let reopened = (|| -> Result<Conversation, OpenError> {
        if let Some(scope) = scope {
            let tx = Transaction::new_unchecked(&conn, TransactionBehavior::Immediate)?;
            authorize_conversation_id(&tx, &scope.resolve_projects(&tx)?, &id)?;
            let conversation = reopen_db(&tx, &id)?;
            tx.commit()?;
            Ok(conversation)
        } else {
            reopen_db(&conn, &id)
        }
    })();
    match reopened {
        Ok(c) => {
            broadcaster.send();
            HttpResponse::Ok().json(c)
        }
        Err(OpenError::TodoNotFound) => not_found("Conversation not found"),
        Err(e) => open_error(e),
    }
}

fn review_conversation(conn: &Connection, id: &str, revision: i64) -> Result<Conversation, OpenError> {
    conn.execute(
        "UPDATE conversations SET reviewed = 1 WHERE id = ?1 AND status = 'idle' AND status_revision = ?2",
        params![id, revision],
    )?;
    load_conversation_by_id(conn, id)?.ok_or(OpenError::TodoNotFound)
}

pub async fn review_conversation_by_id(
    pool: web::Data<DbPool>, path: web::Path<String>,
    body: web::Json<todo_shared::ReviewConversationRequest>, broadcaster: web::Data<Broadcaster>,
    scope: RequestScope,
) -> HttpResponse {
    let conn = match pool.get() {
        Ok(c) => c,
        Err(e) => return server_error(e),
    };
    let id = path.into_inner();
    let reviewed = (|| -> Result<Conversation, OpenError> {
        if let Some(scope) = scope {
            let tx = Transaction::new_unchecked(&conn, TransactionBehavior::Immediate)?;
            authorize_conversation_id(&tx, &scope.resolve_projects(&tx)?, &id)?;
            let conversation = review_conversation(&tx, &id, body.status_revision)?;
            tx.commit()?;
            Ok(conversation)
        } else {
            review_conversation(&conn, &id, body.status_revision)
        }
    })();
    match reviewed {
        Ok(c) => { broadcaster.send(); HttpResponse::Ok().json(c) }
        Err(OpenError::TodoNotFound) => not_found("Conversation not found"),
        Err(e) => open_error(e),
    }
}

pub async fn close_conversation_by_id(
    pool: web::Data<DbPool>,
    path: web::Path<String>,
    broadcaster: web::Data<Broadcaster>,
    scope: RequestScope,
) -> HttpResponse {
    let conn = match pool.get() {
        Ok(c) => c,
        Err(e) => return server_error(e),
    };
    let id = path.into_inner();
    let closed = (|| -> Result<Conversation, OpenError> {
        if let Some(scope) = scope {
            let tx = Transaction::new_unchecked(&conn, TransactionBehavior::Immediate)?;
            authorize_conversation_id(&tx, &scope.resolve_projects(&tx)?, &id)?;
            let conversation = close_conversation_id(&tx, &id)?;
            tx.commit()?;
            Ok(conversation)
        } else {
            close_conversation_id(&conn, &id)
        }
    })();
    match closed {
        Ok(c) => {
            broadcaster.send();
            HttpResponse::Ok().json(c)
        }
        Err(OpenError::TodoNotFound) => not_found("Conversation not found"),
        Err(e) => open_error(e),
    }
}

pub async fn delete_conversation(
    pool: web::Data<DbPool>,
    path: web::Path<String>,
    broadcaster: web::Data<Broadcaster>,
) -> HttpResponse {
    let todo_id = path.into_inner();
    let conn = match pool.get() {
        Ok(c) => c,
        Err(e) => return server_error(e),
    };
    let id = match require_single(&conn, &todo_id) {
        Ok(id) => id,
        Err(OpenError::TodoNotFound) => return not_found("Todo has no conversation"),
        Err(e) => return open_error(e),
    };
    match conn.execute("DELETE FROM conversations WHERE id = ?1", params![id]) {
        Ok(0) => not_found("Todo has no conversation"),
        Ok(_) => {
            broadcaster.send();
            HttpResponse::Ok().json(DeleteResponse { deleted: todo_id })
        }
        Err(e) => server_error(e),
    }
}

/// Every session this conversation has been linked to, the current one included, newest
/// activity first. `session_todos` keeps each session's last conversation.
pub(crate) fn conversation_sessions_db(conn: &Connection, id: &str) -> rusqlite::Result<Vec<ConversationSession>> {
    let mut stmt = conn.prepare(
        "SELECT h.session_id, s.title, s.first_activity, s.last_activity, COALESCE(h.session_id = c.session_id, 0)
         FROM conversations c
         JOIN session_todos h ON h.conversation_id = c.id AND h.tool = c.tool
         LEFT JOIN sessions s ON s.tool = h.tool AND s.session_id = h.session_id AND s.computer_id = c.computer_id
         WHERE c.id = ?1
         ORDER BY COALESCE(h.session_id = c.session_id, 0) DESC,
                  COALESCE(s.last_activity, s.first_activity, h.linked_at) DESC, h.session_id",
    )?;
    let rows = stmt.query_map([id], |row| {
        Ok(ConversationSession {
            session_id: row.get(0)?,
            title: row.get(1)?,
            first_activity: row.get(2)?,
            last_activity: row.get(3)?,
            current: row.get::<_, i64>(4)? != 0,
        })
    })?;
    rows.collect()
}

pub async fn conversation_sessions(
    pool: web::Data<DbPool>,
    path: web::Path<String>,
    scope: RequestScope,
) -> HttpResponse {
    let id = path.into_inner();
    let conn = match pool.get() {
        Ok(c) => c,
        Err(e) => return server_error(e),
    };
    let listed = (|| -> Result<Vec<ConversationSession>, OpenError> {
        if let Some(scope) = scope {
            let scope = scope.resolve_projects(&conn)?;
            authorize_conversation_id(&conn, &scope, &id)?;
        } else if load_conversation_by_id(&conn, &id)?.is_none() {
            return Err(OpenError::TodoNotFound);
        }
        Ok(conversation_sessions_db(&conn, &id)?)
    })();
    match listed {
        Ok(sessions) => HttpResponse::Ok().json(sessions),
        Err(OpenError::TodoNotFound) => not_found("Conversation not found"),
        Err(e) => open_error(e),
    }
}

pub async fn delete_conversation_by_id(
    pool: web::Data<DbPool>,
    path: web::Path<String>,
    broadcaster: web::Data<Broadcaster>,
    scope: RequestScope,
) -> HttpResponse {
    let id = path.into_inner();
    let conn = match pool.get() {
        Ok(c) => c,
        Err(e) => return server_error(e),
    };
    let deleted = (|| -> Result<usize, OpenError> {
        let tx = Transaction::new_unchecked(&conn, TransactionBehavior::Immediate)?;
        if let Some(scope) = scope {
            let scope = scope.resolve_projects(&tx)?;
            authorize_conversation_id(&tx, &scope, &id)?;
        }
        let deleted = tx.execute("DELETE FROM conversations WHERE id = ?1", [&id])?;
        tx.commit()?;
        Ok(deleted)
    })();
    match deleted {
        Ok(0) | Err(OpenError::TodoNotFound) => not_found("Conversation not found"),
        Ok(_) => {
            broadcaster.send();
            HttpResponse::Ok().json(DeleteResponse { deleted: id })
        }
        Err(e) => open_error(e),
    }
}

#[derive(Debug, Deserialize, Serialize, Default)]
pub struct ApproveConversationRequest {
    #[serde(default)]
    pub key: Option<String>,
    #[serde(default)]
    pub text: Option<String>,
    pub status_revision: Option<i64>,
    pub reject: Option<bool>,
}

#[derive(Debug, Deserialize, Serialize)]
pub struct ClaimApprovalRequest {
    pub tool: String,
    pub session_id: String,
    #[serde(default)]
    pub action: Option<String>,
    pub supports_prompt_decisions: Option<bool>,
    pub pane_bound: Option<bool>,
    pub claim_id: Option<String>,
    pub prompt_id: Option<String>,
}

/// The only keys the hub will queue for the host to type into an agent's tmux pane.
const APPROVAL_KEYS: [&str; 6] = ["1", "2", "3", "y", "n", "Escape"];

fn approve_conversation_id(
    conn: &Connection,
    id: &str,
    request: &ApproveConversationRequest,
) -> Result<(String, String), OpenError> {
    if request.text.is_some() {
        return Err(OpenError::BadRequest("text is not accepted"));
    }
    if request.key.as_deref().is_some_and(|k| !APPROVAL_KEYS.contains(&k)) {
        return Err(OpenError::BadRequest("key is not an approval key"));
    }
    type ApprovalPrompt = (String, String, i64, Option<String>, Option<String>);
    let row: Option<ApprovalPrompt> = conn
        .query_row(
            "SELECT tool, status, status_revision, status_message, status_prompt_id FROM conversations WHERE id = ?1",
            params![id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
        )
        .optional()
        .map_err(OpenError::Db)?;
    let Some((tool, status, revision, message, prompt_id)) = row else {
        return Err(OpenError::TodoNotFound);
    };
    if status != "waiting" {
        return Err(OpenError::Conflict("Conversation is no longer waiting"));
    }
    if request.reject.is_some() && request.status_revision.is_none() {
        return Err(OpenError::Conflict("A decision requires the current permission prompt"));
    }
    if let Some(expected) = request.status_revision {
        if prompt_id.is_none() || expected != revision || request.key.is_some() || request.text.is_some()
            || !crate::push::live::is_permission_prompt(&tool, message.as_deref()) {
            return Err(OpenError::Conflict("Permission prompt changed"));
        }
    }
    let key = if request.reject == Some(true) {
        "Escape"
    } else {
        request.key.as_deref().unwrap_or(if tool == "codex" { "y" } else { "1" })
    };
    let payload = serde_json::json!({
        "key": key,
        "approved_at": chrono::Utc::now().to_rfc3339(),
        "status_revision": request.status_revision
    })
    .to_string();

    let updated = conn.execute(
        "UPDATE conversations SET pending_approval = ?2
         WHERE id = ?1 AND status = 'waiting' AND status_revision = ?3 AND status_message IS ?4 AND status_prompt_id IS ?6
           AND (pending_approval IS NULL OR CASE WHEN json_valid(pending_approval) THEN
               (?5 IS NULL AND json_extract(pending_approval, '$.status_revision') IS NULL)
               OR (json_extract(pending_approval, '$.key') IS NOT NULL
                   AND unixepoch(json_extract(pending_approval, '$.approved_at')) <= unixepoch() - 45
                   AND COALESCE(json_extract(pending_approval, '$.claim_until'), 0) <= unixepoch())
               ELSE 0 END)",
        params![id, payload, revision, message, request.status_revision, prompt_id],
    )?;
    if updated == 0 {
        return Err(OpenError::Conflict("Permission prompt changed or already has a decision"));
    }

    Ok((id.to_string(), key.to_string()))
}

pub async fn approve_conversation_by_id(
    pool: web::Data<DbPool>,
    path: web::Path<String>,
    body: web::Json<ApproveConversationRequest>,
    broadcaster: web::Data<Broadcaster>,
    scope: RequestScope,
) -> HttpResponse {
    let conn = match pool.get() {
        Ok(c) => c,
        Err(e) => return server_error(e),
    };
    let id = path.into_inner();
    let body = body.into_inner();
    let approved = (|| -> Result<(String, String), OpenError> {
        if let Some(scope) = scope {
            let tx = Transaction::new_unchecked(&conn, TransactionBehavior::Immediate)?;
            authorize_conversation_id(&tx, &scope.resolve_projects(&tx)?, &id)?;
            let res = approve_conversation_id(&tx, &id, &body)?;
            tx.commit()?;
            Ok(res)
        } else {
            approve_conversation_id(&conn, &id, &body)
        }
    })();
    match approved {
        Ok((conv_id, key)) => {
            broadcaster.send();
            HttpResponse::Ok().json(serde_json::json!({
                "id": conv_id,
                "status": "approved",
                "key": key
            }))
        }
        Err(OpenError::TodoNotFound) => not_found("Conversation not found"),
        Err(e) => open_error(e),
    }
}

#[derive(Deserialize)]
pub struct PermissionDecisionRequest {
    status_revision: i64,
    reject: bool,
}

pub async fn decide_permission_by_id(
    pool: web::Data<DbPool>,
    path: web::Path<String>,
    body: web::Json<PermissionDecisionRequest>,
    broadcaster: web::Data<Broadcaster>,
    scope: RequestScope,
) -> HttpResponse {
    let decision = ApproveConversationRequest {
        status_revision: Some(body.status_revision),
        reject: Some(body.reject),
        ..Default::default()
    };
    approve_conversation_by_id(pool, path, web::Json(decision), broadcaster, scope).await
}

pub async fn approve_todo_conversation(
    pool: web::Data<DbPool>,
    path: web::Path<String>,
    body: web::Json<ApproveConversationRequest>,
    broadcaster: web::Data<Broadcaster>,
    scope: RequestScope,
) -> HttpResponse {
    let conn = match pool.get() {
        Ok(c) => c,
        Err(e) => return server_error(e),
    };
    let todo_id = path.into_inner();
    let body = body.into_inner();
    let conv_id: Option<String> = match conn
        .query_row(
            "SELECT id FROM conversations WHERE todo_id = ?1 ORDER BY CASE WHEN status = 'waiting' THEN 0 WHEN status = 'busy' THEN 1 ELSE 2 END, created_at DESC LIMIT 1",
            params![todo_id],
            |r| r.get(0),
        )
        .optional()
    {
        Ok(res) => res,
        Err(e) => return server_error(e),
    };
    let Some(id) = conv_id else {
        return not_found("Todo has no conversation");
    };
    let approved = (|| -> Result<(String, String), OpenError> {
        if let Some(scope) = scope {
            let tx = Transaction::new_unchecked(&conn, TransactionBehavior::Immediate)?;
            authorize_conversation_id(&tx, &scope.resolve_projects(&tx)?, &id)?;
            let res = approve_conversation_id(&tx, &id, &body)?;
            tx.commit()?;
            Ok(res)
        } else {
            approve_conversation_id(&conn, &id, &body)
        }
    })();
    match approved {
        Ok((conv_id, key)) => {
            broadcaster.send();
            HttpResponse::Ok().json(serde_json::json!({
                "todo_id": todo_id,
                "conversation_id": conv_id,
                "status": "approved",
                "key": key
            }))
        }
        Err(OpenError::TodoNotFound) => not_found("Conversation not found"),
        Err(e) => open_error(e),
    }
}

pub async fn claim_conversation_approval(
    pool: web::Data<DbPool>,
    body: web::Json<ClaimApprovalRequest>,
    broadcaster: web::Data<Broadcaster>,
    helper: RequestHelper,
    scope: RequestScope,
) -> HttpResponse {
    let conn = match pool.get() {
        Ok(c) => c,
        Err(e) => return server_error(e),
    };
    let body = body.into_inner();
    let row: Option<(String, String, Option<String>, Option<String>)> = match conn
        .query_row(
            "SELECT id, tmux_name, pending_approval, status_prompt_id FROM conversations
             WHERE tool = ?1 AND session_id = ?2 AND status = 'waiting'
               AND (?3 IS NULL OR computer_id = ?3)",
            params![body.tool, body.session_id, helper.as_ref().map(|helper| helper.0.as_str())],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
        )
        .optional()
    {
        Ok(res) => res,
        Err(e) => return server_error(e),
    };

    let Some((id, tmux_name, pending, prompt_id)) = row else {
        return HttpResponse::Ok().json(serde_json::json!({"approved": false}));
    };

    if let Some(scope) = scope {
        let authorized = scope.resolve_projects(&conn).map_err(OpenError::from)
            .and_then(|projects| authorize_conversation_id(&conn, &projects, &id));
        if let Err(error) = authorized {
            return open_error(error);
        }
    }
    let Some(pending_str) = pending else {
        return HttpResponse::Ok().json(serde_json::json!({"approved": false}));
    };

    let Ok(parsed) = serde_json::from_str::<serde_json::Value>(&pending_str) else {
        return HttpResponse::Ok().json(serde_json::json!({"approved": false}));
    };
    let Some(key) = parsed.get("key").and_then(|value| value.as_str()) else {
        return HttpResponse::Ok().json(serde_json::json!({"approved": false}));
    };
    let text = parsed.get("text").and_then(|value| value.as_str());
    let revision = parsed.get("status_revision").and_then(|value| value.as_i64());
    let expired = revision.is_some() && parsed.get("approved_at").and_then(|value| value.as_str())
        .and_then(|value| chrono::DateTime::parse_from_rfc3339(value).ok())
        .is_none_or(|time| chrono::Utc::now().signed_duration_since(time).num_seconds() >= 45);

    const DELIVERY_SECONDS: i64 = 10;
    if body.pane_bound == Some(true) && (prompt_id.is_none() || body.prompt_id != prompt_id) {
        return HttpResponse::Ok().json(serde_json::json!({"approved": false}));
    }
    let mut claim_id = None;
    let action = body.action.as_deref().unwrap_or("claim");
    let next = if let Some(revision) = revision {
        let Some(token) = body.claim_id.as_deref().and_then(|id| uuid::Uuid::parse_str(id).ok())
            .filter(|_| body.supports_prompt_decisions == Some(true) && body.pane_bound == Some(true)) else {
            return HttpResponse::Ok().json(serde_json::json!({"approved": false}));
        };
        let token = token.to_string();
        let owner = parsed.get("claim_id").and_then(|value| value.as_str());
        match action {
            "sent" | "unknown" | "release" if owner == Some(token.as_str()) => {
                let replacement = (action != "release").then(|| serde_json::json!({
                    "status_revision": revision, "delivery": action
                }).to_string());
                match conn.execute(
                    "UPDATE conversations SET pending_approval = ?2 WHERE id = ?1 AND pending_approval = ?3",
                    params![id, replacement, pending_str],
                ) {
                    Ok(changed) => {
                        if changed > 0 { broadcaster.send(); }
                        return HttpResponse::Ok().json(serde_json::json!({"approved": false}));
                    }
                    Err(error) => return server_error(error),
                }
            }
            "claim" if !expired && owner.is_none() => {
                let mut reserved = parsed.clone();
                reserved["claim_id"] = serde_json::json!(token);
                reserved["claim_until"] = serde_json::json!(chrono::Utc::now().timestamp() + DELIVERY_SECONDS);
                claim_id = Some(token);
                Some(reserved.to_string())
            }
            _ => return HttpResponse::Ok().json(serde_json::json!({"approved": false})),
        }
    } else if action == "poll" {
        Some(pending_str.clone())
    } else if action == "claim" {
        None
    } else {
        return HttpResponse::Ok().json(serde_json::json!({"approved": false}));
    };
    if action != "poll" {
        match conn.execute(
            "UPDATE conversations SET pending_approval = ?5
             WHERE id = ?1 AND tool = ?2 AND session_id = ?3 AND status = 'waiting'
               AND pending_approval = ?4",
            params![id, body.tool, body.session_id, pending_str, next],
        ) {
            Ok(0) => return HttpResponse::Ok().json(serde_json::json!({"approved": false})),
            Ok(_) => broadcaster.send(),
            Err(error) => return server_error(error),
        }
    }

    if expired {
        return HttpResponse::Ok().json(serde_json::json!({"approved": false}));
    }
    HttpResponse::Ok().json(serde_json::json!({
        "approved": true,
        "id": id,
        "tool": body.tool,
        "session_id": body.session_id,
        "tmux_name": tmux_name,
        "status_revision": revision,
        "prompt_id": prompt_id,
        "claim_id": claim_id,
        "delivery_window_seconds": claim_id.as_ref().map(|_| DELIVERY_SECONDS),
        "key": key,
        "text": text
    }))
}

pub async fn set_conversation_session_by_id(
    pool: web::Data<DbPool>,
    path: web::Path<String>,
    body: web::Json<SetConversationSessionRequest>,
    broadcaster: web::Data<Broadcaster>,
    helper: RequestHelper,
    scope: RequestScope,
) -> HttpResponse {
    let conn = match pool.get() {
        Ok(c) => c,
        Err(e) => return server_error(e),
    };
    let id = path.into_inner();
    if let Some(helper) = helper {
        let session = body.session_id.trim();
        if session.is_empty() {
            return bad_request("session_id is required");
        }
        let updated = (|| -> rusqlite::Result<usize> {
            let tx = conn.unchecked_transaction()?;
            let changed = tx.execute(
            "UPDATE conversations AS c SET session_id = ?1
             WHERE c.id = ?2 AND c.computer_id = ?3 AND c.status != 'closed'
               AND (?4 IS NULL OR COALESCE(c.session_id, '') = ?4 OR c.session_id = ?1)
               AND NOT EXISTS (SELECT 1 FROM sessions s WHERE s.tool = c.tool
                   AND s.session_id = ?1 AND s.computer_id != ?3)",
            params![session, id, helper.0, body.expected_session_id.as_deref()],
            )?;
            if changed != 0 {
                crate::runner_api::reconcile_antigravity_link(&tx, &id)?;
            }
            tx.commit()?;
            Ok(changed)
        })();
        return match updated {
            Ok(0) => not_found("Conversation not found"),
            Ok(_) => {
                broadcaster.send();
                HttpResponse::NoContent().finish()
            }
            Err(e) if is_constraint_violation(&e) => conflict("That conversation is already linked to another todo"),
            Err(e) => server_error(e),
        };
    }
    match set_session_on(&conn, &id, &body.session_id, body.expected_session_id.as_deref(),
        scope.as_ref().map(|scope| scope.as_ref()),
    ) {
        Ok(c) => {
            broadcaster.send();
            HttpResponse::Ok().json(c)
        }
        Err(OpenError::TodoNotFound) => not_found("Conversation not found"),
        Err(OpenError::Db(e)) if is_constraint_violation(&e) => conflict("That conversation is already linked to another todo"),
        Err(e) => open_error(e),
    }
}

/// Replace a conversation's MCP selection (`null` clears it).
pub async fn set_conversation_mcp_by_id(
    pool: web::Data<DbPool>,
    path: web::Path<String>,
    body: web::Json<SetConversationMcpRequest>,
    broadcaster: web::Data<Broadcaster>,
) -> HttpResponse {
    let mcp_servers = match validate_mcp_option(body.mcp_servers.clone()) {
        Ok(names) => names,
        Err(msg) => return bad_request(&msg),
    };
    let conn = match pool.get() {
        Ok(c) => c,
        Err(e) => return server_error(e),
    };
    let id = path.into_inner();
    match conn.execute(
        "UPDATE conversations SET mcp_servers = ?1 WHERE id = ?2",
        params![mcp_to_sql(mcp_servers.as_deref()), id],
    ) {
        Ok(0) => return not_found("Conversation not found"),
        Ok(_) => {}
        Err(e) => return server_error(e),
    }
    broadcaster.send();
    match load_conversation_by_id(&conn, &id) {
        Ok(Some(c)) => HttpResponse::Ok().json(c),
        Ok(None) => not_found("Conversation not found"),
        Err(e) => server_error(e),
    }
}

/// The host script reports the servers it passed to a conversation, found by tool and
/// session id. Unknown sessions get a 404, which the script ignores (like status hooks).
pub async fn report_conversation_mcp(
    pool: web::Data<DbPool>,
    body: web::Json<ReportConversationMcpRequest>,
    broadcaster: web::Data<Broadcaster>,
    helper: RequestHelper,
) -> HttpResponse {
    let mcp_servers = match validate_mcp_names(body.mcp_servers.clone()) {
        Ok(names) => names,
        Err(msg) => return bad_request(&msg),
    };
    let conn = match pool.get() {
        Ok(c) => c,
        Err(e) => return server_error(e),
    };
    match conn.execute(
        "UPDATE conversations SET mcp_servers = ?1 WHERE tool = ?2 AND session_id = ?3 AND (?4 IS NULL OR computer_id = ?4)",
        params![mcp_to_sql(Some(&mcp_servers)), body.tool.trim(), body.session_id.trim(), helper.as_ref().map(|helper| helper.0.as_str())],
    ) {
        Ok(0) => not_found("Unknown session_id"),
        Ok(_) => {
            broadcaster.send();
            HttpResponse::NoContent().finish()
        }
        Err(e) => server_error(e),
    }
}

/// Status hook endpoint. Takes `session_id` or (older hooks) `claude_session_id`, plus an
/// optional `tool` (default `claude`: hooks from before multi-tool support are Claude hooks).
/// Unknown session ids (sessions that are not todo conversations) get a 404, which hooks ignore.
pub async fn post_conversation_status(
    pool: web::Data<DbPool>,
    body: web::Json<ConversationStatusRequest>,
    broadcaster: web::Data<Broadcaster>,
    notifier: web::Data<PushNotifier>,
    helper: RequestHelper,
) -> HttpResponse {
    if body.event_timestamp_ns.is_some_and(|timestamp| timestamp < 0) || body.turn_started_ns.is_some_and(|timestamp| timestamp < 0) {
        return bad_request("status timestamps must be nonnegative");
    }
    if body.status == ConversationStatus::Closed {
        return bad_request("Hooks cannot close a conversation; use POST /api/conversations/{id}/close");
    }
    let mut body = body.into_inner();
    if let Some(pause) = &body.paused {
        match normalize_pause(pause) {
            Ok(pause) => body.paused = Some(pause),
            Err(message) => return bad_request(message),
        }
    }
    if let Some(workers) = &body.workers {
        match normalize_workers(workers) {
            Ok(workers) => body.workers = workers,
            Err(message) => return bad_request(message),
        }
    }
    let Some(session_id) = body.session_id() else {
        return bad_request("session_id (or claude_session_id) is required");
    };
    let tool = body.tool();
    if !SUPPORTED_TOOLS.contains(&tool) {
        return bad_request("Unsupported tool");
    }
    let conn = match pool.get() {
        Ok(c) => c,
        Err(e) => return server_error(e),
    };
    match set_status_for_computer(&conn, tool, session_id, &body, helper.as_ref().map(|helper| helper.0.as_str())) {
        Ok(None) => not_found("Unknown or closed session_id"),
        Ok(Some(change)) => {
            if !change.applied {
                return HttpResponse::NoContent().finish();
            }
            broadcaster.send();
            notifier.notify(Transition {
                todo_id: change.todo_id,
                old: change.old,
                new: body.status,
                attended: body.attended.unwrap_or(false),
                paused: change.paused,
                at: std::time::SystemTime::now(),
            });
            HttpResponse::NoContent().finish()
        }
        Err(e) => server_error(e),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::db::TestDb;

    /// The test database (removed on drop) and its pool; the pool is dropped first.
    fn pool() -> (TestDb, DbPool) {
        let db = TestDb::new("conv");
        let pool = db.pool();
        (db, pool)
    }

    fn new_todo<'a>(title: &'a str, project_id: &'a str) -> NewTodo<'a> {
        NewTodo { title, project_id, importance: None, due_date: None }
    }

    fn seed(conn: &Connection) {
        conn.execute(
            "INSERT INTO computers (id, name, hostname, username) VALUES ('m1', 'Mac', 'mac.tailnet', 'me')",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO projects (id, name, computer_id, folder) VALUES ('p1', 'programming', (SELECT id FROM computers WHERE id = 'm1'), '~/programming')",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO todos (id, title, project_id) VALUES ('0f3a9c21-aaaa-4bbb-8ccc-123456789abc', 'with mapping', 'p1')",
            [],
        )
        .unwrap();
        conn.execute("INSERT INTO todos (id, title) VALUES ('t-p', 'no mapping')", []).unwrap();
    }

    const TODO: &str = "0f3a9c21-aaaa-4bbb-8ccc-123456789abc";

    fn sample(id: &str, status: ConversationStatus, updated: Option<&str>, created: &str) -> Conversation {
        Conversation {
            id: id.into(),
            todo_id: TODO.into(),
            computer: Computer {
                id: "m1".into(),
                name: "Mac".into(),
                hostname: "mac".into(),
                port: 22,
                username: "me".into(),
                created_at: String::new(),
                updated_at: String::new(),
                mcp_default: None,
                tools: None,
            },
            cwd: "~/programming".into(),
            tool: "claude".into(),
            tmux_name: format!("ai/claude/{id}"),
            session_id: id.into(),
            claude_session_id: Some(id.into()),
            status,
            status_message: None,
            status_updated_at: updated.map(str::to_string),
            status_revision: 0,
            has_prompt_identity: false,
            reviewed: false,
            created_at: created.into(),
            project_id: None,
            label: None,
            mcp_servers: None,
            paused: None,
            worktree_source: None,
            branch: None,
            resume_on_reset: false,
            resume_off_reason: None,
            pull_request: None,
            model: None,
            worktree_base: None,
            main: false,
            workers: None,
        }
    }

    #[test]
    fn most_urgent_picks_waiting_over_newer_idle() {
        let idle = sample("idle", ConversationStatus::Idle, Some("2026-10-20T12:00:00Z"), "2026-10-16T10:00:00Z");
        let waiting = sample("wait", ConversationStatus::Waiting, Some("2026-10-20T08:00:00Z"), "2026-10-16T09:00:00Z");
        assert_eq!(most_urgent(&[idle, waiting]).map(|c| c.id.as_str()), Some("wait"));

        let earlier = sample("a", ConversationStatus::Waiting, Some("2026-10-20T08:00:00Z"), "2026-10-16T09:00:00Z");
        let later = sample("b", ConversationStatus::Waiting, Some("2026-10-20T09:00:00Z"), "2026-10-16T08:00:00Z");
        assert_eq!(most_urgent(&[earlier, later]).map(|c| c.id.as_str()), Some("b"));
    }

    #[test]
    fn unread_result_outranks_newer_reviewed_and_unknown_conversations() {
        let unread = sample("unread", ConversationStatus::Idle, Some("2026-10-20T08:00:00Z"), "2026-10-16T08:00:00Z");
        let mut read = sample("read", ConversationStatus::Idle, Some("2026-10-20T12:00:00Z"), "2026-10-16T12:00:00Z");
        read.reviewed = true;
        let unknown = sample("unknown", ConversationStatus::Unknown, Some("2026-10-20T13:00:00Z"), "2026-10-16T13:00:00Z");
        assert_eq!(most_urgent(&[read, unread, unknown]).map(|c| c.id.as_str()), Some("unread"));
    }

    #[test]
    fn todo_status_follows_most_urgent() {
        let (_db, pool) = pool();
        let conn = pool.get().unwrap();
        seed(&conn);
        conn.execute(
            "INSERT INTO conversations (id, todo_id, computer_id, cwd, tool, tmux_name, session_id, status, status_updated_at, created_at)
             VALUES ('idle', ?1, 'm1', '~/programming', 'claude', 'ai/claude/idle', 'sess-idle', 'idle', '2026-10-20 12:00:00', '2026-10-16 10:00:00'),
                    ('wait', ?1, 'm1', '~/programming', 'codex', 'ai/codex/wait', 'sess-wait', 'waiting', '2026-10-20 08:00:00', '2026-10-16 09:00:00')",
            params![TODO],
        )
        .unwrap();
        let todo = conn
            .query_row(
                &format!("SELECT {} FROM todos WHERE id = ?1", crate::handlers::SELECT_COLS),
                params![TODO],
                crate::models::row_to_todo,
            )
            .unwrap();
        assert_eq!(todo.conversation_status, Some(ConversationStatus::Waiting));
    }

    #[actix_web::test]
    async fn list_leaves_out_archived_todos_unless_show_all() {
        let (_db, pool) = crate::test_support::pool("archived");
        let conn = pool.get().unwrap();
        seed(&conn);
        conn.execute_batch(
            "INSERT INTO todos (id, title, completed, completed_at) VALUES
                 ('t-old', 'archived', 1, datetime('now', '-2 days')),
                 ('t-new', 'done today', 1, datetime('now', '-1 hour'));
             INSERT INTO conversations (id, todo_id, computer_id, cwd, tool, tmux_name, session_id, status) VALUES
                 ('c-open', '0f3a9c21-aaaa-4bbb-8ccc-123456789abc', 'm1', '~', 'claude', 'ai/claude/a', 's-open', 'idle'),
                 ('c-old', 't-old', 'm1', '~', 'claude', 'ai/claude/b', 's-old', 'idle'),
                 ('c-new', 't-new', 'm1', '~', 'claude', 'ai/claude/c', 's-new', 'idle');",
        )
        .unwrap();
        drop(conn);
        let ids = |body: serde_json::Value| -> Vec<String> {
            let mut ids: Vec<String> =
                body.as_array().unwrap().iter().map(|c| c["id"].as_str().unwrap().to_string()).collect();
            ids.sort();
            ids
        };
        let (status, body) = crate::test_support::get(&pool, "/api/conversations").await;
        assert_eq!(status, actix_web::http::StatusCode::OK, "{body}");
        assert_eq!(ids(body), ["c-new", "c-open"]);
        let (_, body) = crate::test_support::get(&pool, "/api/conversations?show=all").await;
        assert_eq!(ids(body), ["c-new", "c-old", "c-open"]);
        let (status, _) = crate::test_support::get(&pool, "/api/conversations?show=nope").await;
        assert_eq!(status, actix_web::http::StatusCode::BAD_REQUEST);
    }

    async fn claude_on_mac(pool: &DbPool) -> serde_json::Value {
        let conn = pool.get().unwrap();
        crate::test_support::seed_computers(&conn);
        conn.execute(
            "INSERT INTO projects (id, name, computer_id, folder) VALUES ('p1', 'programming', (SELECT id FROM computers WHERE id = 'mac'), '~/programming')",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO todos (id, title, project_id) VALUES ('t1', 'keep going', 'p1')",
            [],
        )
        .unwrap();
        drop(conn);
        let (status, source) =
            crate::test_support::post(pool, "/api/todos/t1/conversation", serde_json::json!({"tool": "claude"})).await;
        assert_eq!(status, actix_web::http::StatusCode::OK, "{source}");
        source
    }

    #[actix_web::test]
    async fn duplicate_copies_computer_and_folder() {
        let (_db, pool) = crate::test_support::pool("dup");
        let source = claude_on_mac(&pool).await;
        let source_id = source["id"].as_str().unwrap();
        let (status, created) = crate::test_support::post(
            &pool,
            "/api/todos/t1/conversations",
            serde_json::json!({"source_id": source_id, "tool": "codex", "label": "duplicate"}),
        )
        .await;
        assert_eq!(status, actix_web::http::StatusCode::OK, "{created}");
        assert_ne!(created["id"], source["id"]);
        assert_ne!(created["tmux_name"], source["tmux_name"]);
        assert_eq!(created["tool"], "codex");
        assert_eq!(created["label"], "duplicate");
        assert_eq!(created["computer"]["id"], "mac");
        assert_eq!(created["cwd"], "~/programming");
        assert_eq!(created["session_id"], "");

        let (status, rows) = crate::test_support::get(&pool, "/api/todos/t1/conversations").await;
        assert_eq!(status, actix_web::http::StatusCode::OK, "{rows}");
        let kept = rows.as_array().unwrap().iter().find(|row| row["id"] == source["id"]).unwrap();
        assert_eq!(kept["tool"], "claude");
        assert_eq!(kept["tmux_name"], source["tmux_name"]);
        assert_eq!(kept["cwd"], "~/programming");
        assert_eq!(kept["computer"]["id"], "mac");
        assert!(kept.get("label").is_none() || kept["label"].is_null());
    }

    use crate::test_support::{post as post_json, put as put_json};

    #[actix_web::test]
    async fn duplicate_shares_the_worktree() {
        let (_db, pool) = crate::test_support::pool("dup-wt");
        {
            let conn = pool.get().unwrap();
            crate::test_support::seed_computers(&conn);
            conn.execute(
                "INSERT INTO projects (id, name, computer_id, folder, repo_url) VALUES ('p1', 'app', (SELECT id FROM computers WHERE id = 'mac'), '~/app', 'git@x:a.git')",
                [],
            )
            .unwrap();
            conn.execute("INSERT INTO todos (id, title, project_id) VALUES ('t1', 'Do it', 'p1')", []).unwrap();
        }
        let (status, source) = crate::test_support::post(
            &pool,
            "/api/todos/t1/conversation",
            serde_json::json!({"tool": "claude", "worktrees": true}),
        )
        .await;
        assert_eq!(status, actix_web::http::StatusCode::OK, "{source}");
        assert_eq!(source["worktree_source"], "~/app");
        let (status, created) = crate::test_support::post(
            &pool,
            "/api/todos/t1/conversations",
            serde_json::json!({"source_id": source["id"], "tool": "codex", "label": "second"}),
        )
        .await;
        assert_eq!(status, actix_web::http::StatusCode::OK, "{created}");
        assert_eq!(created["cwd"], source["cwd"]);
        assert_eq!(created["worktree_source"], "~/app");
        assert_eq!(created["branch"], source["branch"]);
    }

    /// A git project with worktrees on, todo t1 "Do it", and its first conversation (claude).
    async fn source_in_worktree(pool: &DbPool) -> serde_json::Value {
        {
            let conn = pool.get().unwrap();
            crate::test_support::seed_computers(&conn);
            conn.execute(
                "INSERT INTO projects (id, name, computer_id, folder, repo_url) VALUES ('p1', 'app', (SELECT id FROM computers WHERE id = 'mac'), '~/app', 'git@x:a.git')",
                [],
            )
            .unwrap();
            conn.execute("INSERT INTO todos (id, title, project_id) VALUES ('t1', 'Do it', 'p1')", []).unwrap();
        }
        let (status, source) =
            crate::test_support::post(pool, "/api/todos/t1/conversation", serde_json::json!({"tool": "claude", "worktrees": true})).await;
        assert_eq!(status, actix_web::http::StatusCode::OK, "{source}");
        source
    }

    async fn add_agent(pool: &DbPool, source: &serde_json::Value, body: serde_json::Value) -> (actix_web::http::StatusCode, serde_json::Value) {
        let mut body = body;
        body["source_id"] = source["id"].clone();
        crate::test_support::post(pool, "/api/todos/t1/conversations", body).await
    }

    #[actix_web::test]
    async fn add_agent_gets_own_worktree() {
        let (_db, pool) = crate::test_support::pool("add-wt");
        let source = source_in_worktree(&pool).await;
        let (status, created) = add_agent(
            &pool,
            &source,
            serde_json::json!({"tool": "codex", "label": "Codex", "own_worktree": true, "model": "gpt-6.1-terra", "base_sha": "abc1234"}),
        )
        .await;
        assert_eq!(status, actix_web::http::StatusCode::OK, "{created}");
        let id = created["id"].as_str().unwrap();
        assert_eq!(created["cwd"], format!("~/.ai-remote/worktrees/p1/{id}"));
        assert_ne!(created["branch"], source["branch"]);
        assert_eq!(created["branch"], format!("ai/do-it-{}", &id[..8]));
        assert_eq!(created["worktree_source"], "~/app");
        assert_eq!(created["worktree_base"], "abc1234");
        assert_eq!(created["model"], "gpt-6.1-terra");
    }

    /// A source from before worktrees per conversation records none. In a git project with
    /// worktrees on, the new agent still gets its own, made from the project's folder.
    #[actix_web::test]
    async fn add_agent_from_a_source_without_a_worktree_gets_one_from_the_project_folder() {
        let (_db, pool) = crate::test_support::pool("add-legacy");
        {
            let conn = pool.get().unwrap();
            crate::test_support::seed_computers(&conn);
            conn.execute(
                "INSERT INTO projects (id, name, computer_id, folder, repo_url) VALUES ('p1', 'app', (SELECT id FROM computers WHERE id = 'mac'), '~/app', 'git@x:a.git')",
                [],
            )
            .unwrap();
            conn.execute("INSERT INTO todos (id, title, project_id) VALUES ('t1', 'Do it', 'p1')", []).unwrap();
        }
        let (_, source) =
            crate::test_support::post(&pool, "/api/todos/t1/conversation", serde_json::json!({"tool": "claude"})).await;
        assert!(source["worktree_source"].is_null(), "{source}");
        let (status, created) =
            add_agent(&pool, &source, serde_json::json!({"tool": "codex", "label": "Codex", "own_worktree": true})).await;
        assert_eq!(status, actix_web::http::StatusCode::OK, "{created}");
        let id = created["id"].as_str().unwrap();
        assert_eq!(created["cwd"], format!("~/.ai-remote/worktrees/p1/{id}"));
        assert_eq!(created["worktree_source"], "~/app");
        assert_eq!(created["branch"], format!("ai/do-it-{}", &id[..8]));
    }

    /// Not a git project (no repo): nothing to make a worktree of, so it shares the folder.
    #[actix_web::test]
    async fn add_agent_outside_a_git_project_shares_the_folder() {
        let (_db, pool) = crate::test_support::pool("add-nogit");
        {
            let conn = pool.get().unwrap();
            crate::test_support::seed_computers(&conn);
            conn.execute("INSERT INTO projects (id, name, computer_id, folder) VALUES ('p1', 'notes', (SELECT id FROM computers WHERE id = 'mac'), '~/notes')", []).unwrap();
            conn.execute("INSERT INTO todos (id, title, project_id) VALUES ('t1', 'Do it', 'p1')", []).unwrap();
        }
        let (_, source) =
            crate::test_support::post(&pool, "/api/todos/t1/conversation", serde_json::json!({"tool": "claude"})).await;
        let (status, created) =
            add_agent(&pool, &source, serde_json::json!({"tool": "codex", "label": "Codex", "own_worktree": true})).await;
        assert_eq!(status, actix_web::http::StatusCode::OK, "{created}");
        assert_eq!(created["cwd"], source["cwd"]);
        assert!(created["worktree_source"].is_null(), "{created}");
    }

    #[actix_web::test]
    async fn add_agent_without_own_worktree_shares() {
        let (_db, pool) = crate::test_support::pool("add-share");
        let source = source_in_worktree(&pool).await;
        let (_, created) = add_agent(&pool, &source, serde_json::json!({"tool": "codex", "label": "Codex"})).await;
        assert_eq!((&created["cwd"], &created["branch"]), (&source["cwd"], &source["branch"]));
        assert!(created["worktree_base"].is_null() && created["model"].is_null(), "{created}");
    }

    #[actix_web::test]
    async fn add_agent_rejects_bad_model_and_sha() {
        let (_db, pool) = crate::test_support::pool("add-bad");
        let source = source_in_worktree(&pool).await;
        let (status, _) = add_agent(&pool, &source, serde_json::json!({"tool": "codex", "label": "x", "model": "a b"})).await;
        assert_eq!(status, actix_web::http::StatusCode::BAD_REQUEST);
        let (status, _) = add_agent(&pool, &source, serde_json::json!({"tool": "codex", "label": "x", "own_worktree": true, "base_sha": "not-hex"})).await;
        assert_eq!(status, actix_web::http::StatusCode::BAD_REQUEST);
    }

    #[actix_web::test]
    async fn add_agent_cap_is_10() {
        let (_db, pool) = crate::test_support::pool("add-cap");
        let source = source_in_worktree(&pool).await;
        for n in 2..=10 {
            let (status, v) = add_agent(&pool, &source, serde_json::json!({"tool": "codex", "label": format!("n{n}")})).await;
            assert_eq!(status, actix_web::http::StatusCode::OK, "{n}: {v}");
        }
        let (status, v) = add_agent(&pool, &source, serde_json::json!({"tool": "codex", "label": "eleven"})).await;
        assert_eq!(status, actix_web::http::StatusCode::CONFLICT, "{v}");
        assert_eq!(v["error"], "A todo has at most 10 agents");
    }

    #[actix_web::test]
    async fn continue_closes_the_others() {
        let (_db, pool) = crate::test_support::pool("continue");
        let one = source_in_worktree(&pool).await;
        let (_, two) = add_agent(&pool, &one, serde_json::json!({"tool": "codex", "label": "two", "own_worktree": true})).await;
        let (_, three) = add_agent(&pool, &one, serde_json::json!({"tool": "claude", "label": "three", "own_worktree": true})).await;
        let (status, closed) = crate::test_support::post(&pool, &format!("/api/conversations/{}/continue", two["id"].as_str().unwrap()), serde_json::json!({})).await;
        assert_eq!(status, actix_web::http::StatusCode::OK, "{closed}");
        let mut ids: Vec<String> = closed.as_array().unwrap().iter().map(|c| c["id"].as_str().unwrap().to_string()).collect();
        ids.sort();
        let mut want = vec![one["id"].as_str().unwrap().to_string(), three["id"].as_str().unwrap().to_string()];
        want.sort();
        assert_eq!(ids, want);
        let (_, rows) = crate::test_support::get(&pool, "/api/todos/t1/conversations").await;
        for row in rows.as_array().unwrap() {
            let is_two = row["id"] == two["id"];
            assert_eq!(row["status"] == "closed", !is_two, "{row}");
            assert_eq!(row["main"], is_two, "{row}");
            // Kept: the worktree, branch and session of a closed attempt.
            assert!(row["branch"].is_string(), "{row}");
        }
        let (status, _) = crate::test_support::post(&pool, "/api/conversations/nope/continue", serde_json::json!({})).await;
        assert_eq!(status, actix_web::http::StatusCode::NOT_FOUND);
    }

    #[actix_web::test]
    async fn reopen_by_id() {
        let (_db, pool) = crate::test_support::pool("reopen-id");
        let one = source_in_worktree(&pool).await;
        let (_, two) = add_agent(&pool, &one, serde_json::json!({"tool": "codex", "label": "two"})).await;
        crate::test_support::post(&pool, &format!("/api/conversations/{}/continue", two["id"].as_str().unwrap()), serde_json::json!({})).await;
        let (status, reopened) = crate::test_support::post(&pool, &format!("/api/conversations/{}/reopen", one["id"].as_str().unwrap()), serde_json::json!({})).await;
        assert_eq!(status, actix_web::http::StatusCode::OK, "{reopened}");
        assert_eq!(reopened["status"], "unknown");
        assert_eq!(reopened["main"], false);
        let (_, rows) = crate::test_support::get(&pool, "/api/todos/t1/conversations").await;
        let two_row = rows.as_array().unwrap().iter().find(|r| r["id"] == two["id"]).unwrap();
        assert_ne!(two_row["status"], "closed");
        assert_eq!(two_row["main"], true);
        let (status, _) = crate::test_support::post(&pool, "/api/conversations/nope/reopen", serde_json::json!({})).await;
        assert_eq!(status, actix_web::http::StatusCode::NOT_FOUND);
    }

    #[actix_web::test]
    async fn open_stores_mcp_only_when_creating() {
        let (_db, pool) = crate::test_support::pool("mcp-open");
        claude_on_mac(&pool).await;
        // `claude_on_mac` already created t1's row without a selection; use a second todo.
        let conn = pool.get().unwrap();
        conn.execute("INSERT INTO todos (id, title, project_id) VALUES ('t2', 'two', 'p1')", [])
            .unwrap();
        drop(conn);
        let first = post_json(
            &pool,
            "/api/todos/t2/conversation",
            serde_json::json!({"tool": "claude", "mcp_servers": ["grafana", "slack", "grafana"]}),
        )
        .await
        .1;
        assert_eq!(first["mcp_servers"], serde_json::json!(["grafana", "slack"]));
        let second = post_json(
            &pool,
            "/api/todos/t2/conversation",
            serde_json::json!({"tool": "claude", "mcp_servers": ["x"]}),
        )
        .await
        .1;
        assert_eq!(second["mcp_servers"], serde_json::json!(["grafana", "slack"]));
        assert_eq!(second["id"], first["id"]);
    }

    #[actix_web::test]
    async fn duplicate_copies_mcp_servers() {
        let (_db, pool) = crate::test_support::pool("mcp-dup");
        claude_on_mac(&pool).await;
        let conn = pool.get().unwrap();
        conn.execute("UPDATE conversations SET mcp_servers = '[\"grafana\"]'", []).unwrap();
        drop(conn);
        let (_, rows) = crate::test_support::get(&pool, "/api/todos/t1/conversations").await;
        let source_id = rows[0]["id"].as_str().unwrap().to_string();
        let (status, created) = post_json(
            &pool,
            "/api/todos/t1/conversations",
            serde_json::json!({"source_id": source_id, "tool": "codex", "label": "copy"}),
        )
        .await;
        assert_eq!(status, actix_web::http::StatusCode::OK, "{created}");
        assert_eq!(created["mcp_servers"], serde_json::json!(["grafana"]));
        let (status, cursor) = post_json(
            &pool,
            "/api/todos/t1/conversations",
            serde_json::json!({"source_id": source_id, "tool": "cursor", "label": "cursor copy"}),
        )
        .await;
        assert_eq!(status, actix_web::http::StatusCode::OK, "{cursor}");
        assert!(cursor.get("mcp_servers").is_none(), "{cursor}");
        let conn = pool.get().unwrap();
        let stored: Option<String> = conn
            .query_row("SELECT mcp_servers FROM conversations WHERE id = ?1", [cursor["id"].as_str().unwrap()], |r| r.get(0))
            .unwrap();
        assert_eq!(stored, None);
    }

    #[actix_web::test]
    async fn set_conversation_mcp_null_and_empty_differ() {
        let (_db, pool) = crate::test_support::pool("mcp-set");
        let source = claude_on_mac(&pool).await;
        let uri = format!("/api/conversations/{}/mcp", source["id"].as_str().unwrap());
        let (status, body) = put_json(&pool, &uri, serde_json::json!({"mcp_servers": []})).await;
        assert_eq!(status, actix_web::http::StatusCode::OK, "{body}");
        assert_eq!(body["mcp_servers"], serde_json::json!([]));
        let (_, rows) = crate::test_support::get(&pool, "/api/todos/t1/conversations").await;
        assert_eq!(rows[0]["mcp_servers"], serde_json::json!([]));
        let (status, body) = put_json(&pool, &uri, serde_json::json!({"mcp_servers": null})).await;
        assert_eq!(status, actix_web::http::StatusCode::OK, "{body}");
        assert!(body.get("mcp_servers").is_none());
        let (_, rows) = crate::test_support::get(&pool, "/api/todos/t1/conversations").await;
        assert!(rows[0].get("mcp_servers").is_none());
        let (status, _) = put_json(&pool, "/api/conversations/missing/mcp", serde_json::json!({"mcp_servers": []})).await;
        assert_eq!(status, actix_web::http::StatusCode::NOT_FOUND);
    }

    #[actix_web::test]
    async fn report_mcp_by_session() {
        let (_db, pool) = crate::test_support::pool("mcp-report");
        let source = claude_on_mac(&pool).await;
        let session = source["session_id"].as_str().unwrap();
        let (status, _) = post_json(
            &pool,
            "/api/conversations/mcp",
            serde_json::json!({"tool": "claude", "session_id": session, "mcp_servers": ["grafana"]}),
        )
        .await;
        assert_eq!(status, actix_web::http::StatusCode::NO_CONTENT);
        let (_, rows) = crate::test_support::get(&pool, "/api/todos/t1/conversations").await;
        assert_eq!(rows[0]["mcp_servers"], serde_json::json!(["grafana"]));
        let (status, _) = post_json(
            &pool,
            "/api/conversations/mcp",
            serde_json::json!({"tool": "claude", "session_id": "nope", "mcp_servers": ["grafana"]}),
        )
        .await;
        assert_eq!(status, actix_web::http::StatusCode::NOT_FOUND);
        let (status, _) = post_json(
            &pool,
            "/api/conversations/mcp",
            serde_json::json!({"tool": "claude", "session_id": session, "mcp_servers": ["../x"]}),
        )
        .await;
        assert_eq!(status, actix_web::http::StatusCode::BAD_REQUEST);
    }

    #[actix_web::test]
    async fn rejects_bad_mcp_names() {
        let (_db, pool) = crate::test_support::pool("mcp-bad");
        let source = claude_on_mac(&pool).await;
        let uri = format!("/api/conversations/{}/mcp", source["id"].as_str().unwrap());
        let too_long = "a".repeat(65);
        let too_many: Vec<String> = (0..33).map(|n| format!("s{n}")).collect();
        for bad in [serde_json::json!(["../x"]), serde_json::json!([too_long]), serde_json::json!(too_many), serde_json::json!([""])] {
            let (status, body) = put_json(&pool, &uri, serde_json::json!({"mcp_servers": bad})).await;
            assert_eq!(status, actix_web::http::StatusCode::BAD_REQUEST, "{bad}");
            assert_eq!(body["error"], "invalid MCP server name");
        }
        let (status, _) = post_json(
            &pool,
            "/api/todos/t1/conversation",
            serde_json::json!({"tool": "claude", "mcp_servers": ["a/b"]}),
        )
        .await;
        assert_eq!(status, actix_web::http::StatusCode::BAD_REQUEST);
        let (status, _) = crate::test_support::patch(
            &pool,
            "/api/computers/mac",
            serde_json::json!({"mcp_default": ["a b"]}),
        )
        .await;
        assert_eq!(status, actix_web::http::StatusCode::BAD_REQUEST);
    }

    #[actix_web::test]
    async fn computer_mcp_default_update_and_clear() {
        let (_db, pool) = crate::test_support::pool("mcp-computer");
        claude_on_mac(&pool).await;
        let patch = crate::test_support::patch;
        let (status, body) = patch(&pool, "/api/computers/mac", serde_json::json!({"mcp_default": ["grafana"]})).await;
        assert_eq!(status, actix_web::http::StatusCode::OK, "{body}");
        assert_eq!(body["mcp_default"], serde_json::json!(["grafana"]));
        let (_, body) = patch(&pool, "/api/computers/mac", serde_json::json!({"name": "Renamed"})).await;
        assert_eq!(body["mcp_default"], serde_json::json!(["grafana"]), "absent leaves it unchanged");
        let (_, body) = patch(&pool, "/api/computers/mac", serde_json::json!({"mcp_default": []})).await;
        assert_eq!(body["mcp_default"], serde_json::json!([]));
        let (_, body) = patch(&pool, "/api/computers/mac", serde_json::json!({"mcp_default": null})).await;
        assert!(body.get("mcp_default").is_none());
    }

    #[actix_web::test]
    async fn delete_one_leaves_the_other() {
        let (_db, pool) = crate::test_support::pool("dup-del");
        let source = claude_on_mac(&pool).await;
        let (status, created) = crate::test_support::post(
            &pool,
            "/api/todos/t1/conversations",
            serde_json::json!({"source_id": source["id"], "tool": "codex", "label": "duplicate"}),
        )
        .await;
        assert_eq!(status, actix_web::http::StatusCode::OK, "{created}");
        let (status, body) =
            crate::test_support::delete(&pool, &format!("/api/conversations/{}", created["id"].as_str().unwrap())).await;
        assert_eq!(status, actix_web::http::StatusCode::OK, "{body}");
        let (status, rows) = crate::test_support::get(&pool, "/api/todos/t1/conversations").await;
        assert_eq!(status, actix_web::http::StatusCode::OK, "{rows}");
        let rows = rows.as_array().unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0]["id"], source["id"]);
        let (status, todo) = crate::test_support::get(&pool, "/api/todos/t1").await;
        assert_eq!(status, actix_web::http::StatusCode::OK, "{todo}");
    }

    #[actix_web::test]
    async fn todo_scoped_delete_conflicts_when_two_exist() {
        let (_db, pool) = crate::test_support::pool("dup-409");
        let source = claude_on_mac(&pool).await;
        let (status, created) = crate::test_support::post(
            &pool,
            "/api/todos/t1/conversations",
            serde_json::json!({"source_id": source["id"], "tool": "codex", "label": "duplicate"}),
        )
        .await;
        assert_eq!(status, actix_web::http::StatusCode::OK, "{created}");
        let (status, body) = crate::test_support::delete(&pool, "/api/todos/t1/conversation").await;
        assert_eq!(status, actix_web::http::StatusCode::CONFLICT, "{body}");
        assert_eq!(body["error"], "conversation_id required");
        let n: i64 = pool.get().unwrap().query_row("SELECT COUNT(*) FROM conversations", [], |r| r.get(0)).unwrap();
        assert_eq!(n, 2);
    }

    #[test]
    fn open_creates_once_and_snapshots_mapping() {
        let (_db, pool) = pool();
        let conn = pool.get().unwrap();
        seed(&conn);

        let first = open_conversation_db(&conn, TODO, "claude", None, false).unwrap();
        assert_eq!(first.tmux_name, "ai/claude/todo-0f3a9c21");
        assert_eq!(first.cwd, "~/programming");
        assert_eq!(first.computer.id, "m1");
        assert_eq!(first.status, ConversationStatus::Unknown);
        assert!(Uuid::parse_str(first.claude_session_id.as_deref().unwrap()).is_ok());
        assert_eq!(first.claude_session_id.as_deref(), Some(first.session_id.as_str()));

        // Changing the section mapping does not move an existing conversation.
        conn.execute("UPDATE projects SET folder = '/elsewhere' WHERE id = 'p1'", []).unwrap();
        let again = open_conversation_db(&conn, TODO, "claude", None, false).unwrap();
        assert_eq!(again.claude_session_id, first.claude_session_id);
        assert_eq!(again.cwd, "~/programming");
    }

    fn several(agents: u32) -> OpenOptions<'static> {
        OpenOptions { worktrees: true, agents, ..Default::default() }
    }

    #[test]
    fn open_with_agents_stores_model_and_base() {
        let (_db, pool) = pool();
        let conn = pool.get().unwrap();
        seed(&conn);
        conn.execute("UPDATE projects SET repo_url = 'git@example.com:me/p.git' WHERE id = 'p1'", []).unwrap();
        let options = OpenOptions { model: Some("opus[1m]"), base_sha: Some("8f5a29c0"), ..several(3) };
        let conv = open_conversation_with(&conn, TODO, "claude", None, &options).unwrap();
        assert_eq!(conv.model.as_deref(), Some("opus[1m]"));
        assert_eq!(conv.worktree_base.as_deref(), Some("8f5a29c0"));
        assert_eq!(conv.worktree_source.as_deref(), Some("~/programming"));
    }

    #[test]
    fn open_with_agents_refused_without_worktrees() {
        let (_db, pool) = pool();
        let conn = pool.get().unwrap();
        seed(&conn);
        conn.execute("UPDATE projects SET repo_url = 'git@example.com:me/p.git' WHERE id = 'p1'", []).unwrap();
        let cases = [
            ("UPDATE projects SET worktrees = 0", several(2)),
            ("UPDATE projects SET worktrees = 1, repo_url = '  '", several(2)),
            ("UPDATE projects SET worktrees = 1, repo_url = 'git@x:a.git'", OpenOptions { worktrees: false, ..several(2) }),
        ];
        for (setup, options) in cases {
            conn.execute(setup, []).unwrap();
            let result = open_conversation_with(&conn, TODO, "claude", None, &options);
            assert!(matches!(result, Err(OpenError::Conflict(_))), "{setup}");
            let n: i64 = conn.query_row("SELECT COUNT(*) FROM conversations", [], |r| r.get(0)).unwrap();
            assert_eq!(n, 0, "{setup}");
        }
    }

    #[test]
    fn open_with_agents_refused_when_a_conversation_exists() {
        let (_db, pool) = pool();
        let conn = pool.get().unwrap();
        seed(&conn);
        conn.execute("UPDATE projects SET repo_url = 'git@example.com:me/p.git' WHERE id = 'p1'", []).unwrap();
        open_conversation_db(&conn, TODO, "claude", None, true).unwrap();
        let result = open_conversation_with(&conn, TODO, "claude", None, &several(2));
        assert!(matches!(result, Err(OpenError::Conflict(_))));
    }

    #[test]
    fn open_rejects_bad_agents_model_and_sha() {
        let (_db, pool) = pool();
        let conn = pool.get().unwrap();
        seed(&conn);
        for agents in [0, 11] {
            let result = open_conversation_with(&conn, TODO, "claude", None, &several(agents));
            assert!(matches!(result, Err(OpenError::BadRequest("agents must be 1 to 10"))), "{agents}");
        }
        let bad_model = OpenOptions { model: Some("a b"), ..several(1) };
        assert!(matches!(open_conversation_with(&conn, TODO, "claude", None, &bad_model), Err(OpenError::BadRequest(MODEL_RULE))));
        let bad_sha = OpenOptions { base_sha: Some("xyz"), ..several(1) };
        assert!(matches!(
            open_conversation_with(&conn, TODO, "claude", None, &bad_sha),
            Err(OpenError::BadRequest("base_sha must be a commit sha"))
        ));
        let n: i64 = conn.query_row("SELECT COUNT(*) FROM conversations", [], |r| r.get(0)).unwrap();
        assert_eq!(n, 0);
    }

    #[actix_web::test]
    async fn open_route_takes_agents_model_and_base() {
        let (_db, pool) = pool();
        seed(&pool.get().unwrap());
        pool.get().unwrap().execute("UPDATE projects SET repo_url = 'git@x:a.git'", []).unwrap();
        let (status, body) = crate::test_support::post(
            &pool,
            &format!("/api/todos/{TODO}/conversation"),
            serde_json::json!({"tool": "codex", "worktrees": true, "agents": 2, "model": "o3", "base_sha": "8f5a29c"}),
        )
        .await;
        assert_eq!(status, actix_web::http::StatusCode::OK, "{body}");
        assert_eq!((body["model"].as_str(), body["worktree_base"].as_str()), (Some("o3"), Some("8f5a29c")));
        assert_eq!(body["created"], true);
        // Opening again returns the same conversation, not one this call made.
        let (status, again) =
            crate::test_support::post(&pool, &format!("/api/todos/{TODO}/conversation"), serde_json::json!({"tool": "codex"})).await;
        assert_eq!(status, actix_web::http::StatusCode::OK, "{again}");
        assert_eq!((again["id"].clone(), again["created"].clone()), (body["id"].clone(), serde_json::json!(false)));
    }

    #[test]
    fn git_project_conversation_gets_its_own_worktree_when_the_app_can_make_one() {
        let (_db, pool) = pool();
        let conn = pool.get().unwrap();
        seed(&conn);
        conn.execute("UPDATE projects SET repo_url = 'git@example.com:me/p.git' WHERE id = 'p1'", []).unwrap();

        // An app that can't make worktrees gets the project folder, as before.
        let old_app = open_conversation_db(&conn, TODO, "claude", None, false).unwrap();
        assert_eq!((old_app.cwd.as_str(), old_app.worktree_source.as_deref()), ("~/programming", None));
        conn.execute("DELETE FROM conversations", []).unwrap();

        let conv = open_conversation_db(&conn, TODO, "claude", None, true).unwrap();
        assert_eq!(conv.cwd, format!("~/.ai-remote/worktrees/p1/{}", conv.id));
        assert_eq!(conv.worktree_source.as_deref(), Some("~/programming"));
        assert_eq!(conv.branch, Some(format!("ai/with-mapping-{}", &conv.id[..8])));
        assert_eq!(conv.project_id.as_deref(), Some("p1"));
        // Reopening keeps it.
        let again = open_conversation_db(&conn, TODO, "claude", None, true).unwrap();
        assert_eq!((again.id, again.cwd), (conv.id.clone(), conv.cwd.clone()));

        // A project switched off, or not a git repo (no repo URL), shares its folder.
        for setup in ["UPDATE projects SET worktrees = 0", "UPDATE projects SET worktrees = 1, repo_url = '  '"] {
            conn.execute("DELETE FROM conversations", []).unwrap();
            conn.execute(setup, []).unwrap();
            let conv = open_conversation_db(&conn, TODO, "claude", None, true).unwrap();
            assert_eq!((conv.cwd.as_str(), conv.worktree_source), ("~/programming", None), "{setup}");
        }
    }

    #[test]
    fn worktree_branch_is_a_short_slug_of_the_title() {
        let id = "0F3A9C21-aaaa-4bbb-8ccc-123456789abc";
        assert_eq!(worktree_branch("Fix: the login (again)!", id), "ai/fix-the-login-again-0f3a9c21");
        assert_eq!(worktree_branch("Ünïcode ✓", id), "ai/n-code-0f3a9c21");
        assert_eq!(worktree_branch("  ", id), "ai/0f3a9c21");
        let long = worktree_branch(&"word ".repeat(30), id);
        assert!(long.len() <= "ai/".len() + 41 + 9 && long.ends_with("-0f3a9c21"), "{long}");
        assert!(!long.contains("--"), "{long}");
    }

    #[test]
    fn open_errors_without_todo_or_project() {
        let (_db, pool) = pool();
        let conn = pool.get().unwrap();
        seed(&conn);
        assert!(matches!(open_conversation_db(&conn, "missing", "claude", None, false), Err(OpenError::TodoNotFound)));
        assert!(matches!(open_conversation_db(&conn, "t-p", "claude", None, false), Err(OpenError::NoProject)));
    }

    #[test]
    fn short_tmux_name_collision_falls_back_to_full_id() {
        let (_db, pool) = pool();
        let conn = pool.get().unwrap();
        seed(&conn);
        conn.execute(
            "INSERT INTO todos (id, title, project_id) VALUES ('0f3a9c21-ffff-4bbb-8ccc-000000000000', 'same prefix', 'p1')",
            [],
        )
        .unwrap();
        open_conversation_db(&conn, TODO, "claude", None, false).unwrap();
        let second = open_conversation_db(&conn, "0f3a9c21-ffff-4bbb-8ccc-000000000000", "claude", None, false).unwrap();
        assert_eq!(second.tmux_name, "ai/claude/todo-0f3a9c21-ffff-4bbb-8ccc-000000000000");
    }

    #[test]
    fn status_update_waits_for_a_concurrent_writer() {
        // Another connection holds the write lock while the hook's update reads the old status;
        // the update must wait for it rather than fail on a stale snapshot.
        let (_db, pool) = pool();
        let conn = pool.get().unwrap();
        seed(&conn);
        let conv = open_conversation_db(&conn, TODO, "claude", None, false).unwrap();
        let writer = pool.get().unwrap();
        writer.execute_batch("BEGIN IMMEDIATE; UPDATE todos SET title = 'renamed' WHERE id = 'nope';").unwrap();
        let handle = std::thread::spawn(move || {
            std::thread::sleep(std::time::Duration::from_millis(300));
            writer.execute_batch("UPDATE todos SET updated_at = datetime('now'); COMMIT;").unwrap();
        });
        let busy = ConversationStatusRequest { status: ConversationStatus::Busy, ..Default::default() };
        let change = set_status_db(&conn, "claude", &conv.session_id, &busy);
        handle.join().unwrap();
        assert!(change.unwrap().is_some());
    }

    #[test]
    fn a_limit_pause_lasts_until_the_status_changes_or_a_new_turn_starts() {
        let (_db, pool) = pool();
        let conn = pool.get().unwrap();
        seed(&conn);
        let conv = open_conversation_db(&conn, TODO, "claude", None, false).unwrap();
        let read = |conn: &Connection| load_conversation_by_id(conn, &conv.id).unwrap().unwrap().paused;
        let pause = LimitPause { kind: "session".into(), resets_at: Some("2026-11-06T22:40:00Z".into()), ..Default::default() };
        let status = |status, paused: Option<LimitPause>, turn: Option<i64>| ConversationStatusRequest {
            status, paused, turn_started_ns: turn, ..Default::default()
        };
        set_status_db(&conn, "claude", &conv.session_id, &status(ConversationStatus::Busy, None, Some(1))).unwrap();
        let change = set_status_db(&conn, "claude", &conv.session_id, &status(ConversationStatus::Idle, Some(pause.clone()), None))
            .unwrap()
            .unwrap();
        assert!(change.paused);
        assert_eq!(read(&conn), Some(pause.clone()));
        // A later idle report without the pause (a monitor heartbeat) keeps it.
        set_status_db(&conn, "claude", &conv.session_id, &status(ConversationStatus::Idle, None, None)).unwrap();
        assert_eq!(read(&conn), Some(pause.clone()));
        // A new turn clears it, even when the report is idle (a fast turn the monitor missed).
        set_status_db(&conn, "claude", &conv.session_id, &status(ConversationStatus::Idle, None, Some(2))).unwrap();
        assert_eq!(read(&conn), None);
        // So does any other status.
        set_status_db(&conn, "claude", &conv.session_id, &status(ConversationStatus::Idle, Some(pause.clone()), None)).unwrap();
        set_status_db(&conn, "claude", &conv.session_id, &status(ConversationStatus::Waiting, None, None)).unwrap();
        assert_eq!(read(&conn), None);
        // A pause is only taken with idle.
        let change = set_status_db(&conn, "claude", &conv.session_id, &status(ConversationStatus::Busy, Some(pause), None))
            .unwrap()
            .unwrap();
        assert!(!change.paused);
        assert_eq!(read(&conn), None);
    }

    #[test]
    fn a_status_post_replaces_the_workers() {
        let (_db, pool) = pool();
        let conn = pool.get().unwrap();
        seed(&conn);
        let conv = open_conversation_db(&conn, TODO, "claude", None, false).unwrap();
        let read = |conn: &Connection| load_conversation_by_id(conn, &conv.id).unwrap().unwrap().workers;
        let worker = |id: &str, state: &str, needs_you: bool| WorkerStatus {
            id: id.into(), state: state.into(), needs_you, message: needs_you.then(|| "Claude needs approval".into()),
        };
        let post = |workers: Option<Vec<WorkerStatus>>| ConversationStatusRequest {
            status: ConversationStatus::Busy, workers, ..Default::default()
        };
        let two = vec![worker("a1", "working", true), worker("a2", "done", false)];
        set_status_db(&conn, "claude", &conv.session_id, &post(Some(two.clone()))).unwrap();
        assert_eq!(read(&conn), Some(two));
        // A computer that reports none (or predates workers) clears them.
        set_status_db(&conn, "claude", &conv.session_id, &post(None)).unwrap();
        assert_eq!(read(&conn), None);
    }

    #[test]
    fn reported_workers_are_checked() {
        let worker = |id: &str, state: &str| WorkerStatus { id: id.into(), state: state.into(), ..Default::default() };
        assert_eq!(normalize_workers(&[]).unwrap(), None);
        assert!(normalize_workers(&[worker("a/1", "working")]).is_err());
        assert!(normalize_workers(&[worker("a1", "waiting")]).is_err());
        assert!(normalize_workers(&vec![worker("a1", "done"); 51]).is_err());
        let kept = normalize_workers(&[worker("a1", "done"), worker("a1", "working"),
            WorkerStatus { message: Some("ignored without needs_you".into()), ..worker("a2", "working") }]).unwrap().unwrap();
        assert_eq!(kept.len(), 2);
        assert_eq!(kept[1].message, None);
    }

    #[test]
    fn a_pause_needs_a_known_kind_and_an_rfc3339_time() {
        let pause = |kind: &str, at: Option<&str>| LimitPause { kind: kind.into(), resets_at: at.map(Into::into), ..Default::default() };
        assert_eq!(
            normalize_pause(&pause("weekly", Some("2026-11-07T01:00:00+02:00"))).unwrap().resets_at.as_deref(),
            Some("2026-11-06T23:00:00Z")
        );
        assert!(normalize_pause(&pause("limit", None)).is_ok());
        assert!(normalize_pause(&pause("monthly", None)).is_err());
        assert!(normalize_pause(&pause("session", Some("12:40am"))).is_err());
    }

    #[test]
    fn status_change_reports_old_status() {
        let (_db, pool) = pool();
        let conn = pool.get().unwrap();
        seed(&conn);
        let conv = open_conversation_db(&conn, TODO, "claude", None, false).unwrap();
        let busy = ConversationStatusRequest { status: ConversationStatus::Busy, ..Default::default() };
        let waiting = ConversationStatusRequest { status: ConversationStatus::Waiting, ..Default::default() };
        let first = set_status_db(&conn, "claude", &conv.session_id, &busy).unwrap().unwrap();
        assert_eq!(first, StatusChange { todo_id: TODO.into(), old: ConversationStatus::Unknown, applied: true, paused: false });
        let second = set_status_db(&conn, "claude", &conv.session_id, &waiting).unwrap().unwrap();
        assert_eq!(second.old, ConversationStatus::Busy);
        let repeat = set_status_db(&conn, "claude", &conv.session_id, &waiting).unwrap().unwrap();
        assert_eq!(repeat.old, ConversationStatus::Waiting);
    }

    #[test]
    fn delayed_codex_events_cannot_undo_completion_or_review() {
        let (_db, pool) = pool();
        let conn = pool.get().unwrap();
        seed(&conn);
        let conv = open_conversation_db(&conn, TODO, "codex", None, false).unwrap();
        set_session_on(&conn, &conv.id, "ordered-codex", None, None).unwrap();
        let event = |status, timestamp| ConversationStatusRequest {
            status, event_timestamp_ns: timestamp, ..Default::default()
        };
        set_status_db(&conn, "codex", "ordered-codex", &event(ConversationStatus::Busy, Some(100))).unwrap();
        set_status_db(&conn, "codex", "ordered-codex", &event(ConversationStatus::Idle, Some(300))).unwrap();
        let done = load_conversation_by_id(&conn, &conv.id).unwrap().unwrap();
        review_conversation(&conn, &conv.id, done.status_revision).unwrap();
        for timestamp in [Some(200), Some(300), None] {
            let late = set_status_db(&conn, "codex", "ordered-codex", &event(ConversationStatus::Waiting, timestamp)).unwrap().unwrap();
            assert!(!late.applied);
        }
        let read = load_conversation_by_id(&conn, &conv.id).unwrap().unwrap();
        assert!(read.reviewed);
        assert_eq!(read.status, ConversationStatus::Idle);
        assert_eq!(read.status_revision, done.status_revision);
        assert!(set_status_db(&conn, "codex", "ordered-codex", &event(ConversationStatus::Busy, Some(400))).unwrap().unwrap().applied);
    }

    #[test]
    fn delayed_claude_events_cannot_undo_completion_or_review() {
        let (_db, pool) = pool();
        let conn = pool.get().unwrap();
        seed(&conn);
        let conv = open_conversation_db(&conn, TODO, "claude", None, false).unwrap();
        set_session_on(&conn, &conv.id, "ordered-claude", None, None).unwrap();
        let event = |status, timestamp| ConversationStatusRequest {
            status, event_timestamp_ns: timestamp, ..Default::default()
        };
        set_status_db(&conn, "claude", "ordered-claude", &event(ConversationStatus::Busy, Some(100))).unwrap();
        set_status_db(&conn, "claude", "ordered-claude", &event(ConversationStatus::Idle, Some(300))).unwrap();
        let done = load_conversation_by_id(&conn, &conv.id).unwrap().unwrap();
        review_conversation(&conn, &conv.id, done.status_revision).unwrap();
        for timestamp in [Some(200), Some(300), None] {
            let late = set_status_db(&conn, "claude", "ordered-claude", &event(ConversationStatus::Waiting, timestamp)).unwrap().unwrap();
            assert!(!late.applied);
        }
        let read = load_conversation_by_id(&conn, &conv.id).unwrap().unwrap();
        assert!(read.reviewed);
        assert_eq!(read.status, ConversationStatus::Idle);
        assert_eq!(read.status_revision, done.status_revision);
        assert!(set_status_db(&conn, "claude", "ordered-claude", &event(ConversationStatus::Busy, Some(400))).unwrap().unwrap().applied);
    }

    #[test]
    fn coalesced_offline_turn_rearms_review_once_without_a_delivered_busy_event() {
        for tool in ["claude", "codex"] {
            let (_db, pool) = pool();
            let conn = pool.get().unwrap();
            seed(&conn);
            let conv = open_conversation_db(&conn, TODO, tool, None, false).unwrap();
            set_session_on(&conn, &conv.id, "offline-turn", None, None).unwrap();
            let event = |at, turn| ConversationStatusRequest {
                status: ConversationStatus::Idle, event_timestamp_ns: Some(at), turn_started_ns: Some(turn), ..Default::default()
            };
            set_status_db(&conn, tool, "offline-turn", &event(200, 100)).unwrap();
            let first = load_conversation_by_id(&conn, &conv.id).unwrap().unwrap();
            review_conversation(&conn, &conv.id, first.status_revision).unwrap();
            // Offline busy+idle were coalesced. The next delivered state is still idle.
            set_status_db(&conn, tool, "offline-turn", &event(400, 300)).unwrap();
            let next = load_conversation_by_id(&conn, &conv.id).unwrap().unwrap();
            assert!(!next.reviewed);
            assert_eq!(next.status_revision, first.status_revision + 1);
            review_conversation(&conn, &conv.id, next.status_revision).unwrap();
            for at in [400, 500] {
                set_status_db(&conn, tool, "offline-turn", &event(at, 300)).unwrap();
            }
            let repeated = load_conversation_by_id(&conn, &conv.id).unwrap().unwrap();
            assert!(repeated.reviewed);
            assert_eq!(repeated.status_revision, next.status_revision);
        }
    }

    #[test]
    fn a_status_blip_within_the_reviewed_turn_keeps_it_reviewed() {
        // Claude compacts an idle conversation on its own about an hour after the turn
        // (busy, then idle, no new prompt); a resumed tool reports unknown, then idle.
        // Neither is a new result, so neither puts it back in To review.
        for tool in ["claude", "codex"] {
            for blip in [ConversationStatus::Busy, ConversationStatus::Unknown] {
                let (_db, pool) = pool();
                let conn = pool.get().unwrap();
                seed(&conn);
                let conv = open_conversation_db(&conn, TODO, tool, None, false).unwrap();
                set_session_on(&conn, &conv.id, "blip", None, None).unwrap();
                let event = |status, at, turn| ConversationStatusRequest {
                    status, event_timestamp_ns: Some(at), turn_started_ns: Some(turn), ..Default::default()
                };
                set_status_db(&conn, tool, "blip", &event(ConversationStatus::Busy, 100, 100)).unwrap();
                set_status_db(&conn, tool, "blip", &event(ConversationStatus::Idle, 200, 100)).unwrap();
                let done = load_conversation_by_id(&conn, &conv.id).unwrap().unwrap();
                assert!(review_conversation(&conn, &conv.id, done.status_revision).unwrap().reviewed);

                set_status_db(&conn, tool, "blip", &event(blip, 300, 100)).unwrap();
                set_status_db(&conn, tool, "blip", &event(ConversationStatus::Idle, 400, 100)).unwrap();
                let after = load_conversation_by_id(&conn, &conv.id).unwrap().unwrap();
                assert!(after.reviewed, "{tool} {blip:?} within the same turn must stay reviewed");
                assert_eq!(after.status, ConversationStatus::Idle);
                assert_eq!(after.status_revision, done.status_revision + 2);

                // A question for the user in that turn is something new to look at.
                set_status_db(&conn, tool, "blip", &event(ConversationStatus::Waiting, 500, 100)).unwrap();
                set_status_db(&conn, tool, "blip", &event(ConversationStatus::Idle, 600, 100)).unwrap();
                let asked = load_conversation_by_id(&conn, &conv.id).unwrap().unwrap();
                assert!(!asked.reviewed, "{tool}: waiting re-arms review");
                assert!(review_conversation(&conn, &conv.id, asked.status_revision).unwrap().reviewed);

                // The next prompt is a new result.
                set_status_db(&conn, tool, "blip", &event(ConversationStatus::Busy, 700, 700)).unwrap();
                set_status_db(&conn, tool, "blip", &event(ConversationStatus::Idle, 800, 700)).unwrap();
                assert!(!load_conversation_by_id(&conn, &conv.id).unwrap().unwrap().reviewed, "{tool}: a new turn re-arms review");
            }
        }
    }

    #[test]
    fn review_acknowledges_only_the_displayed_result_and_rearms_on_next_turn() {
        let (_db, pool) = pool();
        let conn = pool.get().unwrap();
        seed(&conn);
        let conv = open_conversation_db(&conn, TODO, "claude", None, false).unwrap();
        let idle = ConversationStatusRequest { status: ConversationStatus::Idle, ..Default::default() };
        let busy = ConversationStatusRequest { status: ConversationStatus::Busy, ..Default::default() };
        set_status_db(&conn, "claude", &conv.session_id, &idle).unwrap();
        let first = load_conversation_by_id(&conn, &conv.id).unwrap().unwrap();
        assert!(!first.reviewed);
        assert!(review_conversation(&conn, &conv.id, first.status_revision).unwrap().reviewed);
        // Duplicate Stop/notify heartbeats must not make a read result unread again.
        set_status_db(&conn, "claude", &conv.session_id, &idle).unwrap();
        let repeated = load_conversation_by_id(&conn, &conv.id).unwrap().unwrap();
        assert!(repeated.reviewed);
        assert_eq!(repeated.status_revision, first.status_revision);
        assert_eq!(repeated.status_updated_at, first.status_updated_at);
        set_status_db(&conn, "claude", &conv.session_id, &busy).unwrap();
        assert!(!review_conversation(&conn, &conv.id, first.status_revision).unwrap().reviewed);
        set_status_db(&conn, "claude", &conv.session_id, &idle).unwrap();
        let second = review_conversation(&conn, &conv.id, first.status_revision).unwrap();
        assert!(!second.reviewed, "late acknowledgement must not clear a newer result");
        assert!(second.status_revision > first.status_revision);
        assert!(review_conversation(&conn, &conv.id, second.status_revision).unwrap().reviewed);
    }

    #[test]
    fn status_updates_and_reopen_resets_closed() {
        let (_db, pool) = pool();
        let conn = pool.get().unwrap();
        seed(&conn);
        let conv = open_conversation_db(&conn, TODO, "claude", None, false).unwrap();

        let req = ConversationStatusRequest {
            status: ConversationStatus::Waiting,
            message: Some("needs approval".into()),
            ..Default::default()
        };
        let change = set_status_db(&conn, "claude", &conv.session_id, &req).unwrap().unwrap();
        assert_eq!((change.todo_id.as_str(), change.old), (TODO, ConversationStatus::Unknown));
        let busy = ConversationStatusRequest { status: ConversationStatus::Busy, ..Default::default() };
        assert_eq!(set_status_db(&conn, "claude", "nope", &busy).unwrap(), None);
        assert_eq!(load_conversation(&conn, TODO).unwrap().unwrap().status, ConversationStatus::Waiting);

        conn.execute("UPDATE conversations SET status = 'closed' WHERE todo_id = ?1", params![TODO]).unwrap();
        // A late hook must not make a closed conversation look live again.
        let late = ConversationStatusRequest { status: ConversationStatus::Idle, ..Default::default() };
        assert_eq!(set_status_db(&conn, "claude", &conv.session_id, &late).unwrap(), None);
        assert_eq!(load_conversation(&conn, TODO).unwrap().unwrap().status, ConversationStatus::Closed);

        let reopened = open_conversation_db(&conn, TODO, "claude", None, false).unwrap();
        assert_eq!(reopened.status, ConversationStatus::Unknown);
        assert_eq!(reopened.claude_session_id, conv.claude_session_id);
    }

    #[test]
    fn deleting_todo_cascades_and_computer_in_use_is_protected() {
        let (_db, pool) = pool();
        let conn = pool.get().unwrap();
        seed(&conn);
        open_conversation_db(&conn, TODO, "claude", None, false).unwrap();

        let err = conn.execute("DELETE FROM computers WHERE id = 'm1'", []).unwrap_err();
        assert!(is_constraint_violation(&err));

        // A fresh pooled connection must also enforce foreign keys.
        let other = pool.get().unwrap();
        other.execute("DELETE FROM todos WHERE id = ?1", params![TODO]).unwrap();
        assert!(load_conversation(&conn, TODO).unwrap().is_none());
    }

    fn target<'a>(tool: &'a str, session_id: &'a str) -> LinkTarget<'a> {
        link_target("m1", tool, session_id, "~/Repositories/app").unwrap()
    }

    #[test]
    fn link_target_validates_fields() {
        assert!(link_target("m1", "vim", "abc", "~").is_err());
        assert!(link_target("m1", "codex", " ", "~").is_err());
        assert!(link_target("m1", "codex", "a b", "~").is_err());
        assert!(link_target("m1", "codex", "abc", " ").is_err());
        let t = link_target(" m1 ", " codex ", " abc ", " ~/x ").unwrap();
        assert_eq!((t.computer_id, t.tool, t.session_id, t.cwd), ("m1", "codex", "abc", "~/x"));
    }

    #[test]
    fn link_existing_codex_conversation() {
        let (_db, pool) = pool();
        let conn = pool.get().unwrap();
        seed(&conn);
        let conv = link_conversation_db(&conn, TODO, &target("codex", "019f8b4e-ff53"), false).unwrap();
        assert_eq!(conv.tool, "codex");
        assert_eq!(conv.session_id, "019f8b4e-ff53");
        assert_eq!(conv.claude_session_id, None, "older clients must not resume a Codex id with claude");
        assert_eq!(conv.tmux_name, "ai/codex/todo-0f3a9c21");
        assert_eq!(conv.cwd, "~/Repositories/app");

        // Linking the same conversation again is a no-op; opening keeps it.
        let again = link_conversation_db(&conn, TODO, &target("codex", "019f8b4e-ff53"), false).unwrap();
        assert_eq!(again.session_id, conv.session_id);
        assert_eq!(open_conversation_db(&conn, TODO, "claude", None, false).unwrap().tool, "codex");
    }

    #[test]
    fn link_refuses_a_second_conversation_unless_replace() {
        let (_db, pool) = pool();
        let conn = pool.get().unwrap();
        seed(&conn);
        let started = open_conversation_db(&conn, TODO, "claude", None, false).unwrap();
        assert!(matches!(
            link_conversation_db(&conn, TODO, &target("claude", "other-id"), false),
            Err(LinkError::TodoHasConversation)
        ));
        assert_eq!(load_conversation(&conn, TODO).unwrap().unwrap().session_id, started.session_id);

        let replaced = link_conversation_db(&conn, TODO, &target("claude", "other-id"), true).unwrap();
        assert_eq!(replaced.session_id, "other-id");
        // A new tmux name: the old conversation may still run under `ai/claude/todo-0f3a9c21`,
        // and opening the todo must not attach to it.
        assert_ne!(replaced.tmux_name, started.tmux_name);
        assert_eq!(replaced.tmux_name, "ai/claude/todo-0f3a9c21-other-id");

        let again = link_conversation_db(&conn, TODO, &target("codex", "019f8b4e-ff53"), true).unwrap();
        assert_eq!(again.tmux_name, "ai/codex/todo-0f3a9c21-019f8b4e");
        for name in [&started.tmux_name, &replaced.tmux_name, &again.tmux_name] {
            assert!(name.split('/').all(|seg| !seg.is_empty()
                && seg.chars().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-')));
        }
    }

    #[test]
    fn status_post_matches_one_tool_only() {
        let (_db, pool) = pool();
        let conn = pool.get().unwrap();
        seed(&conn);
        conn.execute("INSERT INTO todos (id, title) VALUES ('t-2', 'second')", []).unwrap();
        link_conversation_db(&conn, TODO, &target("claude", "shared"), false).unwrap();
        link_conversation_db(&conn, "t-2", &target("codex", "shared"), false).unwrap();

        // Older hooks send no tool: they are Claude hooks.
        let legacy: ConversationStatusRequest =
            serde_json::from_str(r#"{"claude_session_id":"shared","status":"busy"}"#).unwrap();
        assert_eq!(legacy.tool(), "claude");
        assert!(set_status_db(&conn, legacy.tool(), "shared", &legacy).unwrap().is_some());
        assert_eq!(load_conversation(&conn, TODO).unwrap().unwrap().status, ConversationStatus::Busy);
        assert_eq!(load_conversation(&conn, "t-2").unwrap().unwrap().status, ConversationStatus::Unknown);

        let codex: ConversationStatusRequest =
            serde_json::from_str(r#"{"session_id":"shared","tool":"codex","status":"idle"}"#).unwrap();
        assert!(set_status_db(&conn, codex.tool(), "shared", &codex).unwrap().is_some());
        assert_eq!(load_conversation(&conn, "t-2").unwrap().unwrap().status, ConversationStatus::Idle);
        assert_eq!(load_conversation(&conn, TODO).unwrap().unwrap().status, ConversationStatus::Busy);
    }

    #[test]
    fn failed_conversation_insert_reports_the_real_cause() {
        let (_db, pool) = pool();
        let conn = pool.get().unwrap();
        seed(&conn);
        conn.execute("INSERT INTO todos (id, title) VALUES ('t-2', 'second')", []).unwrap();
        link_conversation_db(&conn, TODO, &target("claude", "taken"), false).unwrap();

        // Insert the same (tool, session) for another todo, bypassing the pre-checks.
        let err = insert_conversation(&conn, "t-2", "m1", "~", "claude", Some("taken"), false, None, None).unwrap_err();
        assert!(matches!(
            link_insert_error(&conn, err, "t-2", &target("claude", "taken")),
            LinkError::SessionTaken(t) if t == TODO
        ));
        let err = insert_conversation(&conn, "t-2", "missing-computer", "~", "codex", Some("x"), false, None, None).unwrap_err();
        let nowhere = link_target("missing-computer", "codex", "x", "~").unwrap();
        assert!(matches!(link_insert_error(&conn, err, "t-2", &nowhere), LinkError::ComputerNotFound));
    }

    #[test]
    fn a_conversation_links_to_one_todo_only() {
        let (_db, pool) = pool();
        let conn = pool.get().unwrap();
        seed(&conn);
        conn.execute("INSERT INTO todos (id, title) VALUES ('t-2', 'second')", []).unwrap();
        link_conversation_db(&conn, TODO, &target("claude", "shared"), false).unwrap();
        assert!(matches!(
            link_conversation_db(&conn, "t-2", &target("claude", "shared"), true),
            Err(LinkError::SessionTaken(t)) if t == TODO
        ));
        // Same id under another tool is a different conversation.
        assert!(link_conversation_db(&conn, "t-2", &target("codex", "shared"), false).is_ok());
        assert!(matches!(
            todo_from_conversation_db(&conn, &new_todo("dup", "p1"), &target("claude", "shared")),
            Err(LinkError::SessionTaken(_))
        ));
    }

    #[test]
    fn link_errors_for_missing_todo_or_computer() {
        let (_db, pool) = pool();
        let conn = pool.get().unwrap();
        seed(&conn);
        assert!(matches!(
            link_conversation_db(&conn, "missing", &target("claude", "x"), false),
            Err(LinkError::TodoNotFound)
        ));
        let nowhere = link_target("nope", "claude", "x", "~").unwrap();
        assert!(matches!(link_conversation_db(&conn, TODO, &nowhere, false), Err(LinkError::ComputerNotFound)));
        assert!(matches!(
            todo_from_conversation_db(&conn, &new_todo("t", "p1"), &nowhere),
            Err(LinkError::ComputerNotFound)
        ));
        let todos: i64 = conn.query_row("SELECT COUNT(*) FROM todos", [], |r| r.get(0)).unwrap();
        assert_eq!(todos, 2, "a failed from-conversation must not leave a todo behind");
    }

    #[test]
    fn todo_from_conversation_creates_both() {
        let (_db, pool) = pool();
        let conn = pool.get().unwrap();
        seed(&conn);
        conn.execute(
            "INSERT INTO projects (id, name, computer_id, folder) VALUES ('p-sp', 'site', (SELECT id FROM computers WHERE id = 'fabrikam'), '~/site')",
            [],
        )
        .unwrap();
        let new = NewTodo {
            title: "Review PR 630",
            project_id: "p-sp",
            importance: Some(Importance::High),
            due_date: Some("2026-10-20"),
        };
        let created = todo_from_conversation_db(&conn, &new, &target("claude", "49e9880f")).unwrap();
        assert_eq!(created.todo.project_id.as_deref(), Some("p-sp"));
        assert_eq!(created.todo.importance, Importance::High);
        assert_eq!(created.todo.due_date.as_deref(), Some("2026-10-20"));
        assert_eq!(created.todo.title, "Review PR 630");
        assert_eq!(created.todo.conversation_status, Some(ConversationStatus::Unknown));
        assert_eq!(created.conversation.todo_id, created.todo.id);
        assert_eq!(created.conversation.session_id, "49e9880f");
        assert!(created.conversation.tmux_name.starts_with("ai/claude/todo-"));
    }

    #[test]
    fn todo_from_conversation_without_a_project_inserts_nothing() {
        let (_db, pool) = pool();
        let conn = pool.get().unwrap();
        seed(&conn);
        let before: i64 = conn.query_row("SELECT COUNT(*) FROM todos", [], |r| r.get(0)).unwrap();
        assert!(matches!(
            todo_from_conversation_db(&conn, &new_todo("from a chat", ""), &target("claude", "from-none")),
            Err(LinkError::ProjectRequired)
        ));
        assert!(matches!(
            todo_from_conversation_db(&conn, &new_todo("from a chat", "missing"), &target("claude", "from-missing")),
            Err(LinkError::ProjectNotFound)
        ));
        let after: i64 = conn.query_row("SELECT COUNT(*) FROM todos", [], |r| r.get(0)).unwrap();
        assert_eq!(before, after, "a from-conversation without a project inserts nothing");
        let conversations: i64 = conn.query_row("SELECT COUNT(*) FROM conversations", [], |r| r.get(0)).unwrap();
        assert_eq!(conversations, 0);
    }

    #[test]
    fn open_codex_stores_a_null_session_id() {
        let (_db, pool) = pool();
        let conn = pool.get().unwrap();
        seed(&conn);
        let conv = open_conversation_db(&conn, TODO, "codex", None, false).unwrap();
        assert_eq!(conv.tool, "codex");
        assert!(conv.session_id.is_empty());
        assert_eq!(conv.cwd, "~/programming");
        assert!(Uuid::parse_str(&conv.session_id).is_err());
        let stored: Option<String> = conn
            .query_row("SELECT session_id FROM conversations WHERE todo_id = ?1", [TODO], |r| r.get(0))
            .unwrap();
        assert_eq!(stored, None);
    }

    #[test]
    fn open_claude_stores_a_server_uuid() {
        let (_db, pool) = pool();
        let conn = pool.get().unwrap();
        seed(&conn);
        let conv = open_conversation_db(&conn, TODO, "claude", None, false).unwrap();
        assert!(Uuid::parse_str(&conv.session_id).is_ok());
    }

    #[test]
    fn set_session_id_then_reopen_keeps_it() {
        let (_db, pool) = pool();
        let conn = pool.get().unwrap();
        seed(&conn);
        open_conversation_db(&conn, TODO, "codex", None, false).unwrap();
        let set = set_conversation_session_db(&conn, TODO, "019f8b4e", None).unwrap();
        assert_eq!(set.session_id, "019f8b4e");
        let again = open_conversation_db(&conn, TODO, "claude", None, false).unwrap();
        assert_eq!(again.session_id, "019f8b4e");
        assert_eq!(again.tool, "codex");
        let rows: i64 = conn.query_row("SELECT COUNT(*) FROM conversations", [], |r| r.get(0)).unwrap();
        assert_eq!(rows, 1);
    }

    #[test]
    fn sessions_list_every_linked_session_with_the_current_first() {
        let (_db, pool) = pool();
        let conn = pool.get().unwrap();
        seed(&conn);
        let conversation = open_conversation_db(&conn, TODO, "codex", None, false).unwrap();
        let id = &conversation.id;
        set_session_on(&conn, id, "first", Some(""), None).unwrap();
        set_session_on(&conn, id, "after-clear", Some("first"), None).unwrap();
        set_session_on(&conn, id, "after-new", Some("after-clear"), None).unwrap();
        conn.execute(
            "INSERT INTO sessions (tool, session_id, computer_id, cwd, title, last_activity)
             SELECT 'codex', 'first', computer_id, cwd, 'Best theme', '2026-12-01T10:00:00Z' FROM conversations WHERE id = ?1",
            [id],
        ).unwrap();
        conn.execute(
            "INSERT INTO sessions (tool, session_id, computer_id, cwd, last_activity)
             SELECT 'codex', 'after-clear', computer_id, cwd, '2026-12-02T10:00:00Z' FROM conversations WHERE id = ?1",
            [id],
        ).unwrap();
        let listed = conversation_sessions_db(&conn, id).unwrap();
        let ids: Vec<_> = listed.iter().map(|s| (s.session_id.as_str(), s.current)).collect();
        assert_eq!(ids, [("after-new", true), ("after-clear", false), ("first", false)]);
        assert_eq!(listed[2].title.as_deref(), Some("Best theme"));
        assert!(conversation_sessions_db(&conn, "missing").unwrap().is_empty());
    }

    #[test]
    fn guarded_session_replacement_rejects_a_stale_link_and_allows_retries() {
        let (_db, pool) = pool();
        let conn = pool.get().unwrap();
        seed(&conn);
        let conversation = open_conversation_db(&conn, TODO, "codex", None, false).unwrap();
        let id = &conversation.id;
        set_session_on(&conn, id, "original", Some(""), None).unwrap();
        set_session_on(&conn, id, "replacement", Some("original"), None).unwrap();
        assert!(matches!(
            set_session_on(&conn, id, "different", Some("original"), None),
            Err(OpenError::Conflict(_))
        ));
        let replay = set_session_on(&conn, id, "replacement", Some("original"), None).unwrap();
        assert_eq!(replay.session_id, "replacement");
    }

    #[test]
    fn open_rejects_an_unknown_tool() {
        let (_db, pool) = pool();
        let conn = pool.get().unwrap();
        seed(&conn);
        assert!(matches!(open_conversation_db(&conn, TODO, "vim", None, false), Err(OpenError::UnsupportedTool)));
        assert!(matches!(open_conversation_db(&conn, TODO, "", None, false), Err(OpenError::UnsupportedTool)));
    }

    #[test]
    fn status_request_accepts_either_key() {
        let new: ConversationStatusRequest = serde_json::from_str(r#"{"session_id":"a","status":"busy"}"#).unwrap();
        assert_eq!(new.session_id(), Some("a"));
        let old: ConversationStatusRequest = serde_json::from_str(r#"{"claude_session_id":"b","status":"idle"}"#).unwrap();
        assert_eq!(old.session_id(), Some("b"));
        let both: ConversationStatusRequest =
            serde_json::from_str(r#"{"session_id":"a","claude_session_id":"b","status":"idle"}"#).unwrap();
        assert_eq!(both.session_id(), Some("a"));
        let none: ConversationStatusRequest = serde_json::from_str(r#"{"session_id":" ","status":"idle"}"#).unwrap();
        assert_eq!(none.session_id(), None);
    }

    #[actix_web::test]
    async fn live_activity_decision_matches_current_permission_and_is_consumed_once() {
        let (_db, pool) = crate::test_support::pool("activity-decision");
        let source = source_in_worktree(&pool).await;
        let id = source["id"].as_str().unwrap();
        let session_id = source["session_id"].as_str().unwrap();
        let route = format!("/api/conversations/{id}/permission-decision");
        let claim_id = uuid::Uuid::new_v4().to_string();
        let claim = |action: &str| serde_json::json!({
            "tool": "claude", "session_id": session_id, "supports_prompt_decisions": true,
            "claim_id": claim_id, "prompt_id": "tool-use-1", "pane_bound": true, "action": action
        });
        let permission = |message: &str, prompt_id: &str| serde_json::json!({
            "tool": "claude", "session_id": session_id, "status": "waiting", "message": message,
            "prompt_id": prompt_id
        });
        let revision = || pool.get().unwrap().query_row(
            "SELECT status_revision FROM conversations WHERE id = ?1", [id], |row| row.get::<_, i64>(0),
        ).unwrap();

        post_json(&pool, "/api/conversations/status", permission("Claude needs your answer", "question")).await;
        let question_revision = revision();
        let (status, _) = post_json(&pool, &route, serde_json::json!({"status_revision": question_revision, "reject": false})).await;
        assert_eq!(status, 409);

        post_json(&pool, "/api/conversations/status", permission("Claude needs approval", "tool-use-1")).await;
        let mut unidentified = permission("Claude needs approval", "tool-use-1");
        unidentified.as_object_mut().unwrap().remove("prompt_id");
        post_json(&pool, "/api/conversations/status", unidentified).await;
        let (status, _) = post_json(&pool, &route, serde_json::json!({
            "status_revision": revision(), "reject": false
        })).await;
        assert_eq!(status, 409);
        post_json(&pool, "/api/conversations/status", permission("Claude needs approval", "tool-use-1")).await;
        let current = revision();
        assert_ne!(question_revision, current);
        let (status, _) = post_json(&pool, &route, serde_json::json!({"status_revision": question_revision, "reject": false})).await;
        assert_eq!(status, 409);
        let decision = serde_json::json!({"status_revision": current, "reject": true});
        let (status, _) = post_json(&pool, &route, decision.clone()).await;
        assert_eq!(status, 200);
        let (_, legacy_claim) = post_json(&pool, "/api/conversations/approve",
            serde_json::json!({"tool": "claude", "session_id": session_id})).await;
        assert_eq!(legacy_claim["approved"], false);
        let (_, claimed) = post_json(&pool, "/api/conversations/approve", claim("claim")).await;
        assert_eq!(claimed["key"], "Escape");
        assert_eq!(claimed["status_revision"], current);
        assert_eq!(claimed["prompt_id"], "tool-use-1");
        assert_eq!(claimed["delivery_window_seconds"], 10);
        pool.get().unwrap().execute(
            "UPDATE conversations SET pending_approval = json_set(pending_approval, '$.approved_at', datetime('now', '-46 seconds')) WHERE id = ?1",
            [id],
        ).unwrap();
        let (status, _) = post_json(&pool, &route, decision.clone()).await;
        assert_eq!(status, 409, "an in-flight delivery keeps its lease after the queue expiry");

        post_json(&pool, "/api/conversations/approve", claim("release")).await;
        let (status, _) = post_json(&pool, &route, decision.clone()).await;
        assert_eq!(status, 200);
        let (_, claimed) = post_json(&pool, "/api/conversations/approve", claim("claim")).await;
        assert_eq!(claimed["approved"], true);
        post_json(&pool, "/api/conversations/approve", claim("sent")).await;
        let (_, claimed) = post_json(&pool, "/api/conversations/approve", claim("claim")).await;
        assert_eq!(claimed["approved"], false);
        let (status, _) = post_json(&pool, &route, decision).await;
        assert_eq!(status, 409);

        post_json(&pool, "/api/conversations/status", permission("Claude needs approval", "tool-use-2")).await;
        assert_ne!(revision(), current);
        let (status, _) = post_json(&pool, &route, serde_json::json!({"status_revision": current, "reject": false})).await;
        assert_eq!(status, 409);
    }

    #[actix_web::test]
    async fn approve_rejects_key_outside_allowlist() {
        let (_db, pool) = crate::test_support::pool("approve-bad-key");
        let source = source_in_worktree(&pool).await;
        let id = source["id"].as_str().unwrap();
        let (status, _) = post_json(
            &pool,
            "/api/conversations/status",
            serde_json::json!({"session_id": source["session_id"], "tool": "claude", "status": "waiting"}),
        )
        .await;
        assert_eq!(status, actix_web::http::StatusCode::NO_CONTENT);
        let (status, resp) = post_json(
            &pool,
            &format!("/api/conversations/{id}/approve"),
            serde_json::json!({"key": "custom-key"}),
        )
        .await;
        assert_eq!(status, actix_web::http::StatusCode::BAD_REQUEST, "{resp}");
    }

    #[actix_web::test]
    async fn approve_rejects_text_field() {
        let (_db, pool) = crate::test_support::pool("approve-text");
        let source = source_in_worktree(&pool).await;
        let id = source["id"].as_str().unwrap();
        let (status, _) = post_json(
            &pool,
            "/api/conversations/status",
            serde_json::json!({"session_id": source["session_id"], "tool": "claude", "status": "waiting"}),
        )
        .await;
        assert_eq!(status, actix_web::http::StatusCode::NO_CONTENT);
        let (status, resp) = post_json(
            &pool,
            &format!("/api/conversations/{id}/approve"),
            serde_json::json!({"text": "anything"}),
        )
        .await;
        assert_eq!(status, actix_web::http::StatusCode::BAD_REQUEST, "{resp}");
    }

    #[actix_web::test]
    async fn approve_accepts_allowlisted_key() {
        let (_db, pool) = crate::test_support::pool("approve-good-key");
        let source = source_in_worktree(&pool).await;
        let id = source["id"].as_str().unwrap();
        let (status, _) = post_json(
            &pool,
            "/api/conversations/status",
            serde_json::json!({"session_id": source["session_id"], "tool": "claude", "status": "waiting"}),
        )
        .await;
        assert_eq!(status, actix_web::http::StatusCode::NO_CONTENT);
        let (status, resp) = post_json(
            &pool,
            &format!("/api/conversations/{id}/approve"),
            serde_json::json!({"key": "2"}),
        )
        .await;
        assert_eq!(status, actix_web::http::StatusCode::OK, "{resp}");
        let (status, resp) = post_json(
            &pool,
            "/api/conversations/approve",
            serde_json::json!({"tool": "claude", "session_id": source["session_id"]}),
        )
        .await;
        assert_eq!(status, actix_web::http::StatusCode::OK, "{resp}");
        assert_eq!(resp["key"], "2");
    }

    #[actix_web::test]
    async fn conversation_approval_queue_and_claim() {
        let (_db, pool) = crate::test_support::pool("approve");
        let source = source_in_worktree(&pool).await;
        let id = source["id"].as_str().unwrap();
        let session_id = source["session_id"].as_str().unwrap();

        let (status, _) = post_json(
            &pool,
            &format!("/api/conversations/{id}/approve"),
            serde_json::json!({}),
        )
        .await;
        assert_eq!(status, actix_web::http::StatusCode::CONFLICT);

        // Put into waiting
        let (status, _) = post_json(
            &pool,
            "/api/conversations/status",
            serde_json::json!({
                "session_id": session_id,
                "tool": "claude",
                "status": "waiting"
            }),
        )
        .await;
        assert_eq!(status, actix_web::http::StatusCode::NO_CONTENT);

        // Queue approval by conversation id
        let (status, resp) = post_json(
            &pool,
            &format!("/api/conversations/{id}/approve"),
            serde_json::json!({}),
        )
        .await;
        assert_eq!(status, actix_web::http::StatusCode::OK, "{resp}");
        assert_eq!(resp["status"], "approved");
        assert_eq!(resp["key"], "1");

        // Poll without claiming
        let (status, resp) = post_json(
            &pool,
            "/api/conversations/approve",
            serde_json::json!({
                "tool": "claude",
                "session_id": session_id,
                "action": "poll"
            }),
        )
        .await;
        assert_eq!(status, actix_web::http::StatusCode::OK, "{resp}");
        assert_eq!(resp["approved"], true);
        assert_eq!(resp["key"], "1");

        // Claim clears pending approval
        let (status, resp) = post_json(
            &pool,
            "/api/conversations/approve",
            serde_json::json!({
                "tool": "claude",
                "session_id": session_id
            }),
        )
        .await;
        assert_eq!(status, actix_web::http::StatusCode::OK, "{resp}");
        assert_eq!(resp["approved"], true);
        assert_eq!(resp["key"], "1");

        // Subsequent claim sees false
        let (status, resp) = post_json(
            &pool,
            "/api/conversations/approve",
            serde_json::json!({
                "tool": "claude",
                "session_id": session_id
            }),
        )
        .await;
        assert_eq!(status, actix_web::http::StatusCode::OK, "{resp}");
        assert_eq!(resp["approved"], false);

        // Approve via todo id
        let (status, resp) = post_json(
            &pool,
            "/api/todos/t1/approve",
            serde_json::json!({"key": "2"}),
        )
        .await;
        assert_eq!(status, actix_web::http::StatusCode::OK, "{resp}");
        assert_eq!(resp["key"], "2");

        // Claim again
        let (status, resp) = post_json(
            &pool,
            "/api/conversations/approve",
            serde_json::json!({
                "tool": "claude",
                "session_id": session_id
            }),
        )
        .await;
        assert_eq!(status, actix_web::http::StatusCode::OK, "{resp}");
        assert_eq!(resp["approved"], true);
        assert_eq!(resp["key"], "2");
    }
}
