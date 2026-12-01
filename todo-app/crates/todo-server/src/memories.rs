//! Memories: short facts extracted from AI conversations (or added in the app), kept per
//! project and, when the conversation is linked to one, per todo.
//!
//! Extracted memories are deduplicated across the whole project, so a conversation that
//! read the project's digest doesn't store the same gotchas again.

use unicode_normalization::UnicodeNormalization;
use std::collections::HashSet;

use crate::auth::{authorize_helper_computer, forbidden, helper_body_allows, RequestHelper};
use actix_web::{web, HttpResponse};
use rusqlite::types::Value as SqlValue;
use rusqlite::{params, params_from_iter, Connection, OptionalExtension, Row, Transaction, TransactionBehavior};
use todo_shared::{
    BulkMemoriesRequest, BulkMemoriesResponse, CreateMemoryRequest, DeleteResponse, ImportMemoriesRequest,
    ImportMemoriesResponse, Memory, MemoryKind, UpdateMemoryRequest,
};
use uuid::Uuid;

use crate::broadcast::Broadcaster;
use crate::conversations::{
    bad_request, conflict, get_computer, is_constraint_violation, not_found, server_error, SUPPORTED_TOOLS,
};
use crate::db::DbPool;
use crate::projects::project_exists;
use crate::sessions::ensure_session_db;

const MAX_TEXT_CHARS: usize = 400;
/// Imported Claude memory files keep their whole text, up to this.
const MAX_IMPORT_CHARS: usize = 8000;
const MAX_IDS: usize = 100;
const MAX_FILES: usize = 20;
/// Fuzzy duplicates: token-set Jaccard at or above this, same kind, within the window.
const FUZZY_THRESHOLD: f64 = 0.8;
const FUZZY_WINDOW: &str = "-90 days";
const DEFAULT_LIMIT: usize = 200;
const MAX_LIMIT: usize = 1000;

const MEMORY_COLS: &str = "id, project_id, todo_id, computer_id, tool, session_id, kind, text, files, confidence,
    source, pinned, archived, created_at, updated_at, pending, use_count, last_used_at, archived_reason, source_key";

/// Normalized text for duplicate detection: Unicode NFC, lowercase, every run of characters that are
/// not alphanumeric (Unicode-aware, so Cyrillic letters stay) becomes one space, trimmed.
pub(crate) fn text_key(text: &str) -> String {
    let mut key = String::with_capacity(text.len());
    let mut gap = false;
    // NFC first: a decomposed "é" (e + combining accent) would otherwise lose its accent,
    // since combining marks are not alphanumeric.
    for c in text.nfc().flat_map(char::to_lowercase) {
        if c.is_alphanumeric() {
            if gap && !key.is_empty() {
                key.push(' ');
            }
            gap = false;
            key.push(c);
        } else {
            gap = true;
        }
    }
    key
}

fn tokens(key: &str) -> HashSet<&str> {
    key.split(' ').filter(|t| !t.is_empty()).collect()
}

fn jaccard_tokens(a: &HashSet<&str>, b: &HashSet<&str>) -> f64 {
    let union = a.union(b).count();
    if union == 0 {
        return 0.0;
    }
    #[allow(clippy::cast_precision_loss)] // token counts are tiny
    let ratio = a.intersection(b).count() as f64 / union as f64;
    ratio
}

/// Token-set Jaccard similarity of two texts (over their `text_key`s). Dedup itself
/// compares precomputed keys with `jaccard_tokens`.
#[cfg(test)]
pub(crate) fn jaccard(a: &str, b: &str) -> f64 {
    let (a, b) = (text_key(a), text_key(b));
    jaccard_tokens(&tokens(&a), &tokens(&b))
}

fn row_to_memory(row: &Row) -> rusqlite::Result<Memory> {
    let kind: String = row.get(6)?;
    let files: String = row.get(8)?;
    Ok(Memory {
        id: row.get(0)?,
        project_id: row.get(1)?,
        todo_id: row.get(2)?,
        computer_id: row.get(3)?,
        tool: row.get(4)?,
        session_id: row.get(5)?,
        kind: MemoryKind::parse(&kind).unwrap_or(MemoryKind::Gotcha),
        text: row.get(7)?,
        files: serde_json::from_str(&files).unwrap_or_default(),
        confidence: row.get(9)?,
        source: row.get(10)?,
        pinned: row.get::<_, i64>(11)? != 0,
        archived: row.get::<_, i64>(12)? != 0,
        created_at: row.get(13)?,
        updated_at: row.get(14)?,
        pending: row.get::<_, i64>(15)? != 0,
        use_count: row.get(16)?,
        last_used_at: row.get(17)?,
        archived_reason: row.get(18)?,
        source_key: row.get(19)?,
    })
}

pub(crate) fn load_memory(conn: &Connection, id: &str) -> rusqlite::Result<Option<Memory>> {
    conn.query_row(&format!("SELECT {MEMORY_COLS} FROM memories WHERE id = ?1"), params![id], row_to_memory)
        .optional()
}

#[derive(Debug)]
pub(crate) enum MemoryError {
    BadRequest(String),
    NotFound(&'static str),
    Conflict(&'static str),
    Db(rusqlite::Error),
}

impl From<rusqlite::Error> for MemoryError {
    fn from(e: rusqlite::Error) -> Self {
        MemoryError::Db(e)
    }
}

fn memory_error_response(e: MemoryError) -> HttpResponse {
    match e {
        MemoryError::BadRequest(msg) => bad_request(&msg),
        MemoryError::NotFound(msg) => not_found(msg),
        MemoryError::Conflict(msg) => conflict(msg),
        MemoryError::Db(e) => server_error(e),
    }
}

/// Trimmed text of 1–400 characters (not bytes).
fn checked_text(text: &str) -> Result<String, MemoryError> {
    checked_text_up_to(text, MAX_TEXT_CHARS)
}

fn checked_text_up_to(text: &str, max: usize) -> Result<String, MemoryError> {
    let text = text.trim();
    let chars = text.chars().count();
    if chars == 0 || chars > max {
        return Err(MemoryError::BadRequest(format!("text must be 1-{max} characters")));
    }
    Ok(text.to_string())
}

/// One use of a memory (`relied`, `search`, `user`, `duplicate`): bumps its count and last
/// use, and brings back a memory that was archived only for being unused. False for an
/// unknown id.
pub(crate) fn record_use(conn: &Connection, id: &str, _signal: &str) -> rusqlite::Result<bool> {
    let changed = conn.execute(
        "UPDATE memories SET use_count = use_count + 1, last_used_at = datetime('now'),
             archived = CASE WHEN archived_reason = 'unused' THEN 0 ELSE archived END,
             archived_reason = CASE WHEN archived_reason = 'unused' THEN NULL ELSE archived_reason END
         WHERE id = ?1",
        params![id],
    )?;
    Ok(changed > 0)
}

/// At most 20 file paths, trimmed, empty ones dropped; stored as a JSON array.
fn checked_files(files: &[String]) -> Result<String, MemoryError> {
    if files.len() > MAX_FILES {
        return Err(MemoryError::BadRequest(format!("files may list at most {MAX_FILES} paths")));
    }
    let files: Vec<&str> = files.iter().map(|f| f.trim()).filter(|f| !f.is_empty()).collect();
    Ok(serde_json::to_string(&files).unwrap_or_else(|_| "[]".into()))
}

fn checked_confidence(confidence: Option<f64>) -> Result<Option<f64>, MemoryError> {
    match confidence {
        Some(c) if !(0.0..=1.0).contains(&c) => Err(MemoryError::BadRequest("confidence must be between 0 and 1".into())),
        c => Ok(c),
    }
}

/// An existing memory as far as duplicate detection needs it.
struct Known {
    id: String,
    kind: MemoryKind,
    key: String,
    /// Inside the fuzzy window (the last 90 days)
    recent: bool,
}

/// The memories a new one is compared with: the project's (all of them, archived
/// included), or, for a session without a project, that session's.
fn known_memories(conn: &Connection, project_id: Option<&str>, tool: &str, session_id: &str, helper: Option<&str>) -> rusqlite::Result<Vec<Known>> {
    let mut stmt = conn.prepare(&format!(
        "SELECT id, kind, text_key, created_at >= datetime('now', '{FUZZY_WINDOW}') FROM memories
         WHERE CASE WHEN ?1 IS NOT NULL THEN project_id = ?1 ELSE tool = ?2 AND session_id = ?3 END
           AND (?4 IS NULL OR computer_id = ?4)"
    ))?;
    let rows = stmt.query_map(params![project_id, tool, session_id, helper], |r| {
        let kind: String = r.get(1)?;
        Ok(Known {
            id: r.get(0)?,
            kind: MemoryKind::parse(&kind).unwrap_or(MemoryKind::Gotcha),
            key: r.get(2)?,
            recent: r.get::<_, i64>(3)? != 0,
        })
    })?;
    rows.collect()
}

/// The memory a new one duplicates: equal `text_key` (any kind, any age), or a Jaccard of
/// at least 0.8 with a recent memory of the same kind.
fn find_duplicate<'a>(known: &'a [Known], kind: MemoryKind, key: &str) -> Option<&'a Known> {
    if let Some(exact) = known.iter().find(|k| k.key == key) {
        return Some(exact);
    }
    let new_tokens = tokens(key);
    known
        .iter()
        .filter(|k| k.recent && k.kind == kind)
        .find(|k| jaccard_tokens(&tokens(&k.key), &new_tokens) >= FUZZY_THRESHOLD)
}

/// Store the memories extracted from one conversation, in one IMMEDIATE transaction.
///
/// The session row is created if missing (so the memories get its project), the todo comes
/// from the conversation link, duplicates are counted instead of inserted, and `supersedes`
/// archives unpinned memories of the same project. With the helper token (`helper` is its
/// computer) every inserted memory is pending: it waits for the user's OK before the
/// session-start index or search shows it, as for a helper's `POST /api/memories`.
#[cfg(test)]
pub(crate) fn insert_bulk_db(conn: &Connection, req: &BulkMemoriesRequest) -> Result<BulkMemoriesResponse, MemoryError> {
    insert_bulk_for_computer(conn, req, None)
}

fn insert_bulk_for_computer(conn: &Connection, req: &BulkMemoriesRequest, helper: Option<&str>) -> Result<BulkMemoriesResponse, MemoryError> {
    let tool = req.tool.trim();
    if !SUPPORTED_TOOLS.contains(&tool) {
        return Err(MemoryError::BadRequest("Unsupported tool".into()));
    }
    let session_id = req.session_id.trim();
    if session_id.is_empty() || session_id.chars().any(char::is_whitespace) {
        return Err(MemoryError::BadRequest("session_id is required (no spaces)".into()));
    }
    if req.cwd.trim().is_empty() {
        return Err(MemoryError::BadRequest("cwd is required".into()));
    }
    let mut checked = Vec::with_capacity(req.memories.len());
    for m in &req.memories {
        checked.push((checked_text(&m.text)?, checked_files(&m.files)?, checked_confidence(m.confidence)?));
    }

    let tx = Transaction::new_unchecked(conn, TransactionBehavior::Immediate)?;
    let computer_id = req.computer_id.trim();
    if get_computer(&tx, computer_id)?.is_none() {
        return Err(MemoryError::NotFound("Computer not found"));
    }
    if helper.is_some() && crate::sessions::session_on_another_computer(&tx, tool, session_id, computer_id)? {
        return Err(MemoryError::NotFound("Session not found"));
    }
    let project_id = ensure_session_db(&tx, computer_id, tool, session_id, req.cwd.trim())?;
    if let (Some(computer), Some(project)) = (helper, project_id.as_deref()) {
        if !crate::projects::project_on_computer(&tx, project, computer)? {
            return Err(MemoryError::NotFound("Project not found"));
        }
    }
    let todo_id: Option<String> = tx
        .query_row(
            "SELECT todo_id FROM conversations WHERE tool = ?1 AND session_id = ?2",
            params![tool, session_id],
            |r| r.get(0),
        )
        .optional()?;
    let mut known = known_memories(&tx, project_id.as_deref(), tool, session_id, helper)?;

    let mut inserted_ids = Vec::new();
    let mut archived: Vec<String> = Vec::new();
    let mut duplicates = 0;
    for (m, (text, files, confidence)) in req.memories.iter().zip(checked) {
        let key = text_key(&text);
        let duplicate_of = find_duplicate(&known, m.kind, &key).map(|k| k.id.clone());
        let mut inserted_now: Option<String> = None;
        if let Some(target) = duplicate_of.as_deref() {
            duplicates += 1;
            record_use(&tx, target, "duplicate")?;
        } else {
            let id = Uuid::new_v4().to_string();
            // The unique (tool, session_id, kind, text_key) index is a backstop: a clash is a duplicate.
            let added = tx.execute(
                "INSERT OR IGNORE INTO memories (id, project_id, todo_id, computer_id, tool, session_id, kind, text,
                                                 text_key, files, confidence, source, pending)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, 'extracted', ?12)",
                params![id, project_id, todo_id, computer_id, tool, session_id, m.kind.as_str(), text, key, files, confidence, helper.is_some()],
            )?;
            if added == 0 {
                duplicates += 1;
            } else {
                known.push(Known { id: id.clone(), kind: m.kind, key, recent: true });
                inserted_now = Some(id.clone());
                inserted_ids.push(id);
            }
        }
        // Applied even when the memory itself was a duplicate (it still resolves the
        // threads it names), but never to the memory it duplicates.
        if let Some(project_id) = project_id.as_deref() {
            for target in &m.supersedes {
                if duplicate_of.as_deref() == Some(target.as_str()) || archived.contains(target) {
                    continue;
                }
                let changed = tx.execute(
                    "UPDATE memories SET archived = 1, archived_reason = 'superseded', updated_at = datetime('now')
                     WHERE id = ?1 AND project_id = ?2 AND pinned = 0 AND archived = 0
                       AND (?3 IS NULL OR computer_id = ?3)",
                    params![target, project_id, helper],
                )?;
                if changed > 0 {
                    archived.push(target.clone());
                    // The new memory carries on the old one's usefulness.
                    if let Some(new_id) = inserted_now.as_deref() {
                        tx.execute(
                            "UPDATE memories SET
                                 use_count = use_count + (SELECT use_count FROM memories WHERE id = ?2),
                                 last_used_at = (SELECT MAX(x) FROM (SELECT last_used_at AS x FROM memories WHERE id IN (?1, ?2)))
                             WHERE id = ?1",
                            params![new_id, target],
                        )?;
                    }
                }
            }
        }
    }
    let inserted = inserted_ids
        .iter()
        .map(|id| load_memory(&tx, id)?.ok_or(rusqlite::Error::QueryReturnedNoRows))
        .collect::<rusqlite::Result<Vec<_>>>()?;
    tx.commit()?;
    Ok(BulkMemoriesResponse { inserted, duplicates, archived, project_id, todo_id })
}

/// A manual memory from the app. It needs a project or a todo; a todo without an
/// explicit project gives the memory the todo's project.
pub(crate) fn create_memory_db(conn: &Connection, req: &CreateMemoryRequest) -> Result<Memory, MemoryError> {
    let text = checked_text(&req.text)?;
    let files = checked_files(req.files.as_deref().unwrap_or_default())?;
    let project_id = req.project_id.as_deref().map(str::trim).filter(|s| !s.is_empty());
    let todo_id = req.todo_id.as_deref().map(str::trim).filter(|s| !s.is_empty());
    let computer_id = req.computer_id.as_deref().map(str::trim).filter(|s| !s.is_empty());
    if project_id.is_none() && todo_id.is_none() && computer_id.is_none() {
        return Err(MemoryError::BadRequest("project_id, todo_id or computer_id is required".into()));
    }
    let source = req.source.as_deref().unwrap_or("manual");
    if !matches!(source, "manual" | "agent") {
        return Err(MemoryError::BadRequest("source must be manual or agent".into()));
    }
    let tx = Transaction::new_unchecked(conn, TransactionBehavior::Immediate)?;
    if let Some(computer_id) = computer_id {
        if get_computer(&tx, computer_id)?.is_none() {
            return Err(MemoryError::NotFound("Computer not found"));
        }
    }
    let todo_project = match todo_id {
        Some(todo_id) => tx
            .query_row("SELECT project_id FROM todos WHERE id = ?1", params![todo_id], |r| r.get::<_, Option<String>>(0))
            .optional()?
            .ok_or(MemoryError::NotFound("Todo not found"))?,
        None => None,
    };
    if let Some(project_id) = project_id {
        if !project_exists(&tx, project_id)? {
            return Err(MemoryError::NotFound("Project not found"));
        }
    }
    let project_id = project_id.map(str::to_string).or(todo_project);
    let id = Uuid::new_v4().to_string();
    tx.execute(
        "INSERT INTO memories (id, project_id, todo_id, computer_id, kind, text, text_key, files, source, pinned, pending)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)",
        params![
            id,
            project_id,
            todo_id,
            computer_id,
            req.kind.as_str(),
            text,
            text_key(&text),
            files,
            source,
            req.pinned.unwrap_or(false),
            req.pending.unwrap_or(false)
        ],
    )?;
    let memory = load_memory(&tx, &id)?.ok_or(MemoryError::NotFound("Memory not found"))?;
    tx.commit()?;
    Ok(memory)
}

pub(crate) fn update_memory_db(conn: &Connection, id: &str, req: &UpdateMemoryRequest) -> Result<Memory, MemoryError> {
    let gardener = req.by_gardener == Some(true);
    if let Some(reason) = &req.archived_reason {
        if req.archived != Some(true) || !matches!(reason.as_str(), "duplicate" | "retired") {
            return Err(MemoryError::BadRequest("archived_reason is duplicate or retired, with archived: true".into()));
        }
    }
    let text = req.text.as_deref().map(checked_text).transpose()?;
    let files = req.files.as_deref().map(checked_files).transpose()?;
    let tx = Transaction::new_unchecked(conn, TransactionBehavior::Immediate)?;
    if load_memory(&tx, id)?.is_none() {
        return Err(MemoryError::NotFound("Memory not found"));
    }
    if let Some(Some(project_id)) = &req.project_id {
        if !project_exists(&tx, project_id)? {
            return Err(MemoryError::NotFound("Project not found"));
        }
    }
    if let Some(Some(todo_id)) = &req.todo_id {
        if !tx.prepare("SELECT 1 FROM todos WHERE id = ?1")?.exists(params![todo_id])? {
            return Err(MemoryError::NotFound("Todo not found"));
        }
    }
    let result = tx.execute(
        "UPDATE memories SET
            text = COALESCE(?1, text),
            text_key = COALESCE(?2, text_key),
            kind = COALESCE(?3, kind),
            files = COALESCE(?4, files),
            pinned = COALESCE(?5, pinned),
            archived = COALESCE(?6, archived),
            archived_reason = CASE WHEN ?6 IS NULL THEN archived_reason WHEN ?6 THEN COALESCE(?13, 'user') ELSE NULL END,
            archived_by = CASE WHEN ?6 IS NULL THEN archived_by WHEN ?6 AND ?14 THEN 'gardener' ELSE NULL END,
            project_id = CASE WHEN ?7 THEN ?8 ELSE project_id END,
            todo_id = CASE WHEN ?9 THEN ?10 ELSE todo_id END,
            pending = COALESCE(?12, pending),
            updated_at = datetime('now')
         WHERE id = ?11 AND (NOT ?14 OR (pinned = 0 AND source NOT IN ('manual','claude-memory')))",
        params![
            text,
            text.as_deref().map(text_key),
            req.kind.map(|k| k.as_str()),
            files,
            req.pinned,
            req.archived,
            req.project_id.is_some(),
            req.project_id.clone().flatten(),
            req.todo_id.is_some(),
            req.todo_id.clone().flatten(),
            id,
            req.pending,
            req.archived_reason,
            gardener
        ],
    );
    match result {
        // The gardener's change matched nothing: pinned, hand-written or imported (perhaps
        // just now): checked in the same statement, so there's no race.
        Ok(0) if gardener => return Err(MemoryError::Conflict("The gardener leaves pinned, hand-written and imported memories alone")),
        Ok(_) => {}
        Err(e) if is_constraint_violation(&e) => {
            return Err(MemoryError::Conflict("Another memory of this conversation already says this"));
        }
        Err(e) => return Err(e.into()),
    }
    // Pinning, editing or approving is the user finding the memory worth keeping.
    if req.pinned.is_some() || req.text.is_some() || req.pending == Some(false) {
        record_use(&tx, id, "user")?;
    }
    let memory = load_memory(&tx, id)?.ok_or(MemoryError::NotFound("Memory not found"))?;
    tx.commit()?;
    Ok(memory)
}

/// Imported Claude memory files, upserted on (computer_id, source_key). A changed text
/// updates the row (and brings back one archived as unused); an unchanged one is left alone.
/// With the helper token a new row, and a row whose text it changes, is pending (see
/// `insert_bulk_for_computer`).
fn import_memories_db(conn: &Connection, req: &ImportMemoriesRequest, helper: Option<&str>) -> Result<ImportMemoriesResponse, MemoryError> {
    let computer_id = req.computer_id.trim();
    let mut checked = Vec::with_capacity(req.items.len());
    for item in &req.items {
        let key = item.source_key.trim();
        if key.is_empty() {
            return Err(MemoryError::BadRequest("source_key is required".into()));
        }
        let project_id = item.project_id.as_deref().map(str::trim).filter(|s| !s.is_empty());
        checked.push((key, project_id, checked_text_up_to(&item.text, MAX_IMPORT_CHARS)?, item.kind));
    }
    let tx = Transaction::new_unchecked(conn, TransactionBehavior::Immediate)?;
    if get_computer(&tx, computer_id)?.is_none() {
        return Err(MemoryError::NotFound("Computer not found"));
    }
    let (mut inserted, mut updated, mut unchanged) = (0, 0, 0);
    for (key, project_id, text, kind) in checked {
        if let Some(project_id) = project_id {
            let visible = match helper {
                Some(computer) => crate::projects::project_on_computer(&tx, project_id, computer)?,
                None => project_exists(&tx, project_id)?,
            };
            if !visible {
                return Err(MemoryError::NotFound("Project not found"));
            }
        }
        let existing: Option<(String, String)> = tx
            .query_row(
                "SELECT id, text FROM memories WHERE computer_id = ?1 AND source_key = ?2",
                params![computer_id, key],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        match existing {
            Some((_, old)) if old == text => unchanged += 1,
            Some((id, _)) => {
                tx.execute(
                    "UPDATE memories SET text = ?2, text_key = ?3, kind = ?4, project_id = ?5, updated_at = datetime('now'),
                         archived = CASE WHEN archived_reason = 'unused' THEN 0 ELSE archived END,
                         archived_reason = CASE WHEN archived_reason = 'unused' THEN NULL ELSE archived_reason END,
                         pending = CASE WHEN ?6 THEN 1 ELSE pending END
                     WHERE id = ?1",
                    params![id, text, text_key(&text), kind.as_str(), project_id, helper.is_some()],
                )?;
                updated += 1;
            }
            None => {
                tx.execute(
                    "INSERT INTO memories (id, project_id, computer_id, kind, text, text_key, confidence, source, source_key, pending)
                     VALUES (?1, ?2, ?3, ?4, ?5, ?6, 1.0, 'claude-memory', ?7, ?8)",
                    params![Uuid::new_v4().to_string(), project_id, computer_id, kind.as_str(), text, text_key(&text), key, helper.is_some()],
                )?;
                inserted += 1;
            }
        }
    }
    let mut removed = 0;
    for key in req.remove_keys.iter().map(|k| k.trim()).filter(|k| !k.is_empty()) {
        removed += tx.execute(
            "UPDATE memories SET archived = 1, archived_reason = 'retired', updated_at = datetime('now')
             WHERE computer_id = ?1 AND source_key = ?2 AND archived = 0",
            params![computer_id, key],
        )?;
    }
    tx.commit()?;
    Ok(ImportMemoriesResponse { inserted, updated, unchanged, removed })
}

/// Filters of `GET /api/memories`, parsed from the raw pairs so `kind` can repeat.
#[derive(Debug, Default)]
pub(crate) struct MemoryQuery {
    project_id: Option<String>,
    todo_id: Option<String>,
    kinds: Vec<MemoryKind>,
    since: Option<String>,
    tool: Option<String>,
    session_id: Option<String>,
    pinned: Option<bool>,
    include_archived: bool,
    limit: usize,
    offset: usize,
    pending: bool,
    computer_id: Option<String>,
    global: bool,
    ids: Vec<String>,
    /// Words to search for; `Some("")` when given but nothing searchable is left.
    q: Option<String>,
    include_unused: bool,
    /// `source=`: only these sources. `exclude_source=`: none of these.
    sources: Vec<String>,
    excluded_sources: Vec<String>,
    /// `exclude_session_id=`: leave out one conversation's memories (the panel shows them
    /// in their own section, so they would only crowd the project's page).
    excluded_session: Option<String>,
}

fn comma_list(value: &str) -> Vec<String> {
    value.split(',').map(str::trim).filter(|s| !s.is_empty()).map(String::from).collect()
}

/// An FTS5 query for words typed by a person or an agent: each word becomes a quoted prefix
/// term and any of them may match (ranking puts the best first). Everything except letters
/// and digits is dropped, so no FTS syntax gets through. Empty when no word is left.
pub(crate) fn fts_query(words: &str) -> String {
    words
        .split(|c: char| !c.is_alphanumeric())
        .filter(|w| !w.is_empty())
        .take(20)
        .map(|w| format!("\"{w}\"*"))
        .collect::<Vec<_>>()
        .join(" OR ")
}

fn parse_bool(name: &str, value: &str) -> Result<bool, String> {
    match value {
        "true" | "1" => Ok(true),
        "false" | "0" => Ok(false),
        _ => Err(format!("{name} must be true or false")),
    }
}

impl MemoryQuery {
    pub(crate) fn parse(pairs: &[(String, String)]) -> Result<Self, String> {
        let mut q = MemoryQuery { limit: DEFAULT_LIMIT, ..Default::default() };
        for (name, value) in pairs {
            let value = value.trim();
            match name.as_str() {
                "project_id" => q.project_id = Some(value.to_string()),
                "todo_id" => q.todo_id = Some(value.to_string()),
                "tool" => q.tool = Some(value.to_string()),
                "session_id" => q.session_id = Some(value.to_string()),
                "since" => q.since = Some(value.to_string()),
                "kind" => {
                    for kind in value.split(',').map(str::trim).filter(|k| !k.is_empty()) {
                        q.kinds.push(MemoryKind::parse(kind).ok_or_else(|| format!("Invalid kind: {kind}"))?);
                    }
                }
                "pinned" => q.pinned = Some(parse_bool(name, value)?),
                "include_archived" => q.include_archived = parse_bool(name, value)?,
                "pending" => q.pending = parse_bool(name, value)?,
                "computer_id" => q.computer_id = Some(value.to_string()),
                "global" => q.global = parse_bool(name, value)?,
                "q" => q.q = Some(fts_query(value)),
                "include_unused" => q.include_unused = parse_bool(name, value)?,
                "source" => q.sources.extend(comma_list(value)),
                "exclude_source" => q.excluded_sources.extend(comma_list(value)),
                "exclude_session_id" if !value.is_empty() => q.excluded_session = Some(value.to_string()),
                "ids" => {
                    q.ids = value.split(',').map(str::trim).filter(|s| !s.is_empty()).map(String::from).collect();
                    if q.ids.len() > MAX_IDS {
                        return Err(format!("ids may list at most {MAX_IDS}"));
                    }
                }
                "limit" => {
                    let limit: usize = value.parse().map_err(|_| "limit must be a number".to_string())?;
                    q.limit = limit.min(MAX_LIMIT);
                }
                "offset" => {
                    q.offset = value.parse().map_err(|_| "offset must be a number".to_string())?;
                }
                _ => {}
            }
        }
        Ok(q)
    }
}

pub(crate) fn list_memories_db(conn: &Connection, q: &MemoryQuery) -> Result<Vec<Memory>, MemoryError> {
    if q.q.as_deref() == Some("") {
        return Ok(Vec::new());
    }
    let mut sql = format!("SELECT {MEMORY_COLS} FROM memories WHERE 1 = 1");
    let mut args: Vec<SqlValue> = Vec::new();
    let mut add = |clause: &str, value: SqlValue| {
        args.push(value);
        sql.push_str(&clause.replace('?', &format!("?{}", args.len())));
    };
    for (column, value) in [
        ("project_id", &q.project_id),
        ("todo_id", &q.todo_id),
        ("tool", &q.tool),
        ("session_id", &q.session_id),
        ("computer_id", &q.computer_id),
    ] {
        if let Some(value) = value {
            add(&format!(" AND {column} = ?"), SqlValue::Text(value.clone()));
        }
    }
    if let Some(since) = &q.since {
        let valid: bool = conn.query_row("SELECT datetime(?1) IS NOT NULL", params![since], |r| r.get(0))?;
        if !valid {
            return Err(MemoryError::BadRequest("since must be a date (YYYY-MM-DD) or ISO 8601 time".into()));
        }
        add(" AND created_at >= datetime(?)", SqlValue::Text(since.clone()));
    }
    if let Some(pinned) = q.pinned {
        add(" AND pinned = ?", SqlValue::Integer(i64::from(pinned)));
    }
    if let Some(session) = &q.excluded_session {
        add(" AND (session_id IS NULL OR session_id != ?)", SqlValue::Text(session.clone()));
    }
    add(" AND pending = ?", SqlValue::Integer(i64::from(q.pending)));
    if q.global {
        // Global means made global on purpose: imported, added by an agent, or by hand. An
        // extracted memory whose project was deleted or unlinked is an orphan, not a global.
        sql.push_str(" AND project_id IS NULL AND todo_id IS NULL AND source IN ('manual','agent','claude-memory')");
    }
    for (values, op) in [(&q.sources, "IN"), (&q.excluded_sources, "NOT IN")] {
        if values.is_empty() {
            continue;
        }
        let marks = values.iter().map(|v| { args.push(SqlValue::Text(v.clone())); format!("?{}", args.len()) }).collect::<Vec<_>>();
        sql.push_str(&format!(" AND source {op} ({})", marks.join(",")));
    }
    if !q.kinds.is_empty() {
        let list = q.kinds.iter().map(|k| format!("'{}'", k.as_str())).collect::<Vec<_>>().join(",");
        sql.push_str(&format!(" AND kind IN ({list})"));
    }
    if !q.ids.is_empty() {
        // Asking by id is asking for those rows, archived or not.
        let marks = q.ids.iter().map(|id| { args.push(SqlValue::Text(id.clone())); format!("?{}", args.len()) }).collect::<Vec<_>>();
        sql.push_str(&format!(" AND id IN ({})", marks.join(",")));
    } else if q.include_unused && !q.include_archived {
        sql.push_str(" AND (archived = 0 OR archived_reason = 'unused')");
    } else if !q.include_archived {
        sql.push_str(" AND archived = 0");
    }
    // Search: matching rows only; live ones first, then by FTS rank (best first).
    let order = match &q.q {
        Some(fts) => {
            args.push(SqlValue::Text(fts.clone()));
            let n = args.len();
            sql.push_str(&format!(" AND rowid IN (SELECT rowid FROM memories_fts WHERE memories_fts MATCH ?{n})"));
            format!(
                "archived ASC, (SELECT rank FROM memories_fts WHERE memories_fts MATCH ?{n} AND memories_fts.rowid = memories.rowid) ASC"
            )
        }
        None => "pinned DESC, created_at DESC, rowid DESC".to_string(),
    };
    sql.push_str(&format!(
        " ORDER BY {order} LIMIT {} OFFSET {}",
        i64::try_from(q.limit).unwrap_or(i64::MAX),
        i64::try_from(q.offset).unwrap_or(0)
    ));
    let mut stmt = conn.prepare(&sql)?;
    let rows = stmt.query_map(params_from_iter(args), row_to_memory)?;
    Ok(rows.collect::<rusqlite::Result<_>>()?)
}

// ---------------------------------------------------------------------------
// Handlers
// ---------------------------------------------------------------------------

pub async fn list_memories(pool: web::Data<DbPool>, query: web::Query<Vec<(String, String)>>, helper: RequestHelper) -> HttpResponse {
    let mut q = match MemoryQuery::parse(&query) {
        Ok(q) => q,
        Err(msg) => return bad_request(&msg),
    };
    if let Some(helper) = helper {
        if q.computer_id.as_ref().is_some_and(|id| *id != helper.0) {
            return HttpResponse::Ok().json(Vec::<Memory>::new());
        }
        q.computer_id = Some(helper.0.clone());
    }
    let conn = match pool.get() {
        Ok(c) => c,
        Err(e) => return server_error(e),
    };
    match list_memories_db(&conn, &q) {
        Ok(memories) => HttpResponse::Ok().json(memories),
        Err(e) => memory_error_response(e),
    }
}

pub async fn create_memory(
    pool: web::Data<DbPool>,
    body: web::Json<CreateMemoryRequest>,
    broadcaster: web::Data<Broadcaster>,
    helper: RequestHelper,
) -> HttpResponse {
    let conn = match pool.get() {
        Ok(c) => c,
        Err(e) => return server_error(e),
    };
    let mut req = body.into_inner();
    if let Some(helper) = &helper {
        let foreign = req.computer_id.as_deref().map(str::trim).is_some_and(|id| !id.is_empty() && id != helper.0);
        let project = req.project_id.as_deref().map(str::trim).filter(|id| !id.is_empty());
        let todo = req.todo_id.as_deref().map(str::trim).filter(|id| !id.is_empty());
        let allowed = (|| -> rusqlite::Result<bool> {
            let project_ok = match project {
                Some(project) => crate::projects::project_on_computer(&conn, project, &helper.0)?,
                None => true,
            };
            let todo_ok = match todo {
                Some(todo) => conn
                    .prepare("SELECT 1 FROM todos t JOIN projects p ON p.id = t.project_id WHERE t.id = ?1 AND p.computer_id = ?2")?
                    .exists(params![todo, helper.0])?,
                None => true,
            };
            Ok(project_ok && todo_ok)
        })();
        match allowed {
            Ok(true) if !foreign => {}
            Ok(_) => return not_found("Project, todo or computer not found"),
            Err(e) => return server_error(e),
        }
        // An agent's memory waits for the user's OK, unpinned, whatever the body says.
        req.pending = Some(true);
        req.pinned = None;
        req.source = Some("agent".into());
    }
    match create_memory_db(&conn, &req) {
        Ok(m) => {
            broadcaster.send();
            HttpResponse::Created().json(m)
        }
        Err(e) => memory_error_response(e),
    }
}

pub async fn bulk_memories(
    pool: web::Data<DbPool>,
    body: web::Json<BulkMemoriesRequest>,
    broadcaster: web::Data<Broadcaster>,
    helper: RequestHelper,
) -> HttpResponse {
    if let Err(response) = authorize_helper_computer(&helper, body.computer_id.trim()) {
        return response;
    }
    let conn = match pool.get() {
        Ok(c) => c,
        Err(e) => return server_error(e),
    };
    match insert_bulk_for_computer(&conn, &body, helper.as_ref().map(|helper| helper.0.as_str())) {
        Ok(resp) => {
            broadcaster.send();
            HttpResponse::Created().json(resp)
        }
        Err(e) => memory_error_response(e),
    }
}

pub async fn import_memories(
    pool: web::Data<DbPool>,
    body: web::Json<ImportMemoriesRequest>,
    broadcaster: web::Data<Broadcaster>,
    helper: RequestHelper,
) -> HttpResponse {
    if let Err(response) = authorize_helper_computer(&helper, body.computer_id.trim()) {
        return response;
    }
    let conn = match pool.get() {
        Ok(c) => c,
        Err(e) => return server_error(e),
    };
    match import_memories_db(&conn, &body, helper.as_ref().map(|helper| helper.0.as_str())) {
        Ok(resp) => {
            broadcaster.send();
            HttpResponse::Ok().json(resp)
        }
        Err(e) => memory_error_response(e),
    }
}

pub async fn update_memory(
    pool: web::Data<DbPool>,
    path: web::Path<String>,
    body: web::Json<serde_json::Value>,
    broadcaster: web::Data<Broadcaster>,
    helper: RequestHelper,
) -> HttpResponse {
    let conn = match pool.get() {
        Ok(c) => c,
        Err(e) => return server_error(e),
    };
    let id = path.into_inner();
    let body = body.into_inner();
    if let Some(helper) = &helper {
        // The memory gardener's two changes only: archive, or reword (which needs approval again).
        if let Err(response) = helper_body_allows(&body, &["text", "archived", "archived_reason", "by_gardener"]) {
            return response;
        }
        if body.get("by_gardener") != Some(&serde_json::Value::Bool(true))
            || body.get("archived").is_some_and(|v| *v != serde_json::Value::Bool(true))
        {
            return forbidden("Helper token may only make the gardener's changes");
        }
        let own: rusqlite::Result<bool> = conn
            .prepare(
                "SELECT 1 FROM memories m LEFT JOIN projects p ON p.id = m.project_id
                 WHERE m.id = ?1 AND (m.computer_id = ?2 OR p.computer_id = ?2)",
            )
            .and_then(|mut stmt| stmt.exists(params![id, helper.0]));
        match own {
            Ok(true) => {}
            Ok(false) => return not_found("Memory not found"),
            Err(e) => return server_error(e),
        }
    }
    let mut req: UpdateMemoryRequest = match serde_json::from_value(body) {
        Ok(req) => req,
        Err(e) => return bad_request(&format!("bad memory update: {e}")),
    };
    // A reworded memory is the agent's again: the user approves it afresh.
    if helper.is_some() && req.text.is_some() {
        req.pending = Some(true);
    }
    match update_memory_db(&conn, &id, &req) {
        Ok(m) => {
            broadcaster.send();
            HttpResponse::Ok().json(m)
        }
        Err(e) => memory_error_response(e),
    }
}

pub async fn delete_memory(
    pool: web::Data<DbPool>,
    path: web::Path<String>,
    broadcaster: web::Data<Broadcaster>,
) -> HttpResponse {
    let id = path.into_inner();
    let conn = match pool.get() {
        Ok(c) => c,
        Err(e) => return server_error(e),
    };
    match conn.execute("DELETE FROM memories WHERE id = ?1", params![id]) {
        Ok(0) => not_found("Memory not found"),
        Ok(_) => {
            broadcaster.send();
            HttpResponse::Ok().json(DeleteResponse { deleted: id })
        }
        Err(e) => server_error(e),
    }
}

#[cfg(test)]
mod tests {
    use actix_web::http::StatusCode;
    use rusqlite::Connection;
    use serde_json::{json, Value};
    use todo_shared::{BulkMemoriesRequest, MemoryKind, NewMemory};

    use super::*;
    use crate::db::DbPool;
    use crate::test_support::{delete, get, insert_session, patch, pool, post, seed_computers};

    fn seed(conn: &Connection) {
        seed_computers(conn);
        conn.execute_batch(
            "INSERT INTO projects (id, name, computer_id, folder) VALUES
                 ('pa', 'a', (SELECT id FROM computers WHERE id = 'mac'), '~/a'), ('pb', 'b', (SELECT id FROM computers WHERE id = 'mac'), '~/b'), ('ps', 'fabrikam', (SELECT id FROM computers WHERE id = 'fabrikam'), '~/a');
             INSERT INTO todos (id, title) VALUES ('t1', 'linked'), ('t2', 'other');
             INSERT INTO conversations (todo_id, computer_id, cwd, tool, tmux_name, session_id)
                 VALUES ('t1', 'mac', '~/a', 'claude', 'ai/claude/todo-t1', 's1');",
        )
        .unwrap();
    }

    fn mem(kind: MemoryKind, text: &str) -> NewMemory {
        NewMemory { kind, text: text.into(), files: vec![], confidence: Some(0.9), supersedes: vec![] }
    }

    fn bulk(computer: &str, session: &str, cwd: &str, memories: Vec<NewMemory>) -> BulkMemoriesRequest {
        BulkMemoriesRequest {
            computer_id: computer.into(),
            tool: "claude".into(),
            session_id: session.into(),
            cwd: cwd.into(),
            memories,
        }
    }

    fn texts(conn: &Connection, sql: &str) -> Vec<String> {
        let mut stmt = conn.prepare(sql).unwrap();
        stmt.query_map([], |r| r.get(0)).unwrap().collect::<rusqlite::Result<_>>().unwrap()
    }

    const GOTCHA: &str = "The deploy script pulls latest so it must wait for the main pipeline build to finish first";

    fn use_count(conn: &Connection, id: &str) -> i64 {
        conn.query_row("SELECT use_count FROM memories WHERE id = ?1", params![id], |r| r.get(0)).unwrap()
    }

    #[actix_web::test]
    async fn create_global_memory_needs_computer() {
        let (_db, pool) = pool("mem");
        seed(&pool.get().unwrap());
        let (status, _) = post(&pool, "/api/memories", json!({"kind": "gotcha", "text": "No owner at all"})).await;
        assert_eq!(status, StatusCode::BAD_REQUEST);
        let (status, m) = post(&pool, "/api/memories", json!({"kind": "gotcha", "text": "Contoso login uses the AI Session key", "computer_id": "mac"})).await;
        assert_eq!(status, StatusCode::CREATED, "{m}");
        assert_eq!((&m["project_id"], &m["todo_id"], &m["computer_id"]), (&Value::Null, &Value::Null, &json!("mac")));
        let (status, _) = post(&pool, "/api/memories", json!({"kind": "gotcha", "text": "x y z", "computer_id": "nope"})).await;
        assert_eq!(status, StatusCode::NOT_FOUND);
    }

    #[actix_web::test]
    async fn create_agent_memory_pending() {
        let (_db, pool) = pool("mem");
        seed(&pool.get().unwrap());
        let (status, m) = post(&pool, "/api/memories", json!({"kind": "gotcha", "text": "Agent fact", "project_id": "pa", "source": "agent", "pending": true})).await;
        assert_eq!(status, StatusCode::CREATED, "{m}");
        assert_eq!((&m["source"], &m["pending"], &m["use_count"]), (&json!("agent"), &json!(true), &json!(0)));
        let (status, _) = post(&pool, "/api/memories", json!({"kind": "gotcha", "text": "Bad source", "project_id": "pa", "source": "claude-memory"})).await;
        assert_eq!(status, StatusCode::BAD_REQUEST, "only manual or agent can be created here");
    }

    #[actix_web::test]
    async fn list_hides_pending_by_default() {
        let (_db, pool) = pool("mem");
        seed(&pool.get().unwrap());
        post(&pool, "/api/memories", json!({"kind": "gotcha", "text": "Pending one", "project_id": "pa", "source": "agent", "pending": true})).await;
        post(&pool, "/api/memories", json!({"kind": "gotcha", "text": "Real one", "project_id": "pa"})).await;
        let (_, all) = get(&pool, "/api/memories?project_id=pa").await;
        assert_eq!(all.as_array().unwrap().iter().map(|m| m["text"].as_str().unwrap()).collect::<Vec<_>>(), vec!["Real one"]);
        let (_, pending) = get(&pool, "/api/memories?project_id=pa&pending=true").await;
        assert_eq!(pending.as_array().unwrap().iter().map(|m| m["text"].as_str().unwrap()).collect::<Vec<_>>(), vec!["Pending one"]);
    }

    #[actix_web::test]
    async fn patch_pending_false_approves_and_counts_use() {
        let (_db, pool) = pool("mem");
        seed(&pool.get().unwrap());
        let (_, m) = post(&pool, "/api/memories", json!({"kind": "gotcha", "text": "Approve me", "project_id": "pa", "source": "agent", "pending": true})).await;
        let id = m["id"].as_str().unwrap();
        let (status, m) = patch(&pool, &format!("/api/memories/{id}"), json!({"pending": false})).await;
        assert_eq!(status, StatusCode::OK, "{m}");
        assert_eq!((&m["pending"], &m["use_count"]), (&json!(false), &json!(1)));
        assert!(m["last_used_at"].is_string());
        let (_, m) = patch(&pool, &format!("/api/memories/{id}"), json!({"archived": true})).await;
        assert_eq!(m["use_count"], json!(1), "archiving is not a use");
        assert_eq!(m["archived_reason"], json!("user"));
    }

    #[actix_web::test]
    async fn bulk_duplicate_counts_use() {
        let (_db, pool) = pool("mem");
        let conn = pool.get().unwrap();
        seed(&conn);
        let r = insert_bulk_db(&conn, &bulk("mac", "s1", "~/a", vec![mem(MemoryKind::Gotcha, GOTCHA)])).unwrap();
        let id = r.inserted[0].id.clone();
        assert_eq!(use_count(&conn, &id), 0);
        let r = insert_bulk_db(&conn, &bulk("mac", "s2", "~/a", vec![mem(MemoryKind::Gotcha, GOTCHA)])).unwrap();
        assert_eq!(r.duplicates, 1);
        assert_eq!(use_count(&conn, &id), 1);
    }

    #[actix_web::test]
    async fn bulk_supersede_inherits_usage() {
        let (_db, pool) = pool("mem");
        let conn = pool.get().unwrap();
        seed(&conn);
        let r = insert_bulk_db(&conn, &bulk("mac", "s1", "~/a", vec![mem(MemoryKind::OpenThread, "Finish the importer")])).unwrap();
        let old = r.inserted[0].id.clone();
        conn.execute("UPDATE memories SET use_count = 3, last_used_at = '2026-10-30 10:00:00' WHERE id = ?1", params![old]).unwrap();
        let mut new = mem(MemoryKind::Decision, "The importer reads Claude memory files nightly");
        new.supersedes = vec![old.clone()];
        let r = insert_bulk_db(&conn, &bulk("mac", "s2", "~/a", vec![new])).unwrap();
        assert_eq!(r.archived, vec![old.clone()]);
        let (uses, last): (i64, Option<String>) = conn
            .query_row("SELECT use_count, last_used_at FROM memories WHERE id = ?1", params![r.inserted[0].id], |r| Ok((r.get(0)?, r.get(1)?)))
            .unwrap();
        assert_eq!((uses, last.as_deref()), (3, Some("2026-10-30 10:00:00")));
        let reason: String = conn.query_row("SELECT archived_reason FROM memories WHERE id = ?1", params![old], |r| r.get(0)).unwrap();
        assert_eq!(reason, "superseded");
    }

    #[actix_web::test]
    async fn bulk_accepts_old_kinds() {
        let (_db, pool) = pool("mem");
        let conn = pool.get().unwrap();
        seed(&conn);
        let r = insert_bulk_db(&conn, &bulk("mac", "s1", "~/a", vec![mem(MemoryKind::Done, "Shipped the importer to all hosts")])).unwrap();
        assert_eq!(r.inserted.len(), 1);
        assert!(!r.inserted[0].pending);
    }

    #[actix_web::test]
    async fn claude_memory_upsert_by_source_key() {
        let (_db, pool) = pool("mem");
        let conn = pool.get().unwrap();
        seed(&conn);
        let body = |text: &str| json!({"computer_id": "mac", "items": [
            {"source_key": "proj/memory/deploy.md", "project_id": "pa", "kind": "gotcha", "text": text},
            {"source_key": "home/memory/user.md", "project_id": null, "kind": "decision", "text": "Prefers plain words"}]});
        let (status, r) = post(&pool, "/api/memories/import", body("Deploy over SSH: unlock keychain first")).await;
        assert_eq!(status, StatusCode::OK, "{r}");
        assert_eq!((&r["inserted"], &r["updated"]), (&json!(2), &json!(0)));
        let id: String = conn.query_row("SELECT id FROM memories WHERE source_key = 'proj/memory/deploy.md'", [], |r| r.get(0)).unwrap();
        conn.execute("UPDATE memories SET archived = 1, archived_reason = 'unused' WHERE id = ?1", params![id]).unwrap();
        let (_, r) = post(&pool, "/api/memories/import", body("Deploy over SSH: unlock keychain first")).await;
        assert_eq!((&r["inserted"], &r["updated"]), (&json!(0), &json!(0)), "unchanged text changes nothing");
        let archived: i64 = conn.query_row("SELECT archived FROM memories WHERE id = ?1", params![id], |r| r.get(0)).unwrap();
        assert_eq!(archived, 1, "an unchanged file doesn't revive it");
        let (_, r) = post(&pool, "/api/memories/import", body("Deploy over SSH: unlock the login keychain first")).await;
        assert_eq!(r["updated"], json!(1));
        let (count, archived, source, global): (i64, i64, String, Option<String>) = conn
            .query_row(
                "SELECT (SELECT COUNT(*) FROM memories), archived, source,
                        (SELECT computer_id FROM memories WHERE source_key = 'home/memory/user.md' AND project_id IS NULL)
                 FROM memories WHERE id = ?1",
                params![id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .unwrap();
        assert_eq!((count, archived, source.as_str(), global.as_deref()), (2, 0, "claude-memory", Some("mac")));
    }

    #[actix_web::test]
    async fn archive_with_gardener_reason() {
        let (_db, pool) = pool("memories");
        seed(&pool.get().unwrap());
        let (_, m) = post(&pool, "/api/memories", json!({"kind": "gotcha", "text": "Old fact about the Pi", "project_id": "pa"})).await;
        let id = m["id"].as_str().unwrap();
        let (status, m) = patch(&pool, &format!("/api/memories/{id}"), json!({"archived": true, "archived_reason": "duplicate"})).await;
        assert_eq!(status, StatusCode::OK, "{m}");
        assert_eq!((&m["archived"], &m["archived_reason"]), (&json!(true), &json!("duplicate")));
        assert_eq!(patch(&pool, &format!("/api/memories/{id}"), json!({"archived": true, "archived_reason": "unused"})).await.0, StatusCode::BAD_REQUEST);
        let (_, m) = patch(&pool, &format!("/api/memories/{id}"), json!({"archived": false})).await;
        assert_eq!((&m["archived"], &m["archived_reason"]), (&json!(false), &Value::Null));
        let (_, m) = patch(&pool, &format!("/api/memories/{id}"), json!({"archived": true})).await;
        assert_eq!(m["archived_reason"], json!("user"), "the user's own archive");
    }

    #[actix_web::test]
    async fn memory_list_pages_with_offset() {
        let (_db, pool) = pool("memories");
        seed(&pool.get().unwrap());
        for t in ["One fact about deploys", "Two fact about builds", "Three fact about pushes"] {
            post(&pool, "/api/memories", json!({"kind": "gotcha", "text": t, "project_id": "pa"})).await;
        }
        let page = |q: &'static str| {
            let pool = pool.clone();
            async move { get(&pool, &format!("/api/memories?project_id=pa&{q}")).await.1.as_array().unwrap().len() }
        };
        assert_eq!(page("limit=2").await, 2);
        assert_eq!(page("limit=2&offset=2").await, 1);
        assert_eq!(get(&pool, "/api/memories?offset=x").await.0, StatusCode::BAD_REQUEST);
    }

    #[actix_web::test]
    async fn gardener_cannot_touch_pinned_manual_or_imported() {
        let (_db, pool) = pool("memories");
        let conn = pool.get().unwrap();
        seed(&conn);
        conn.execute_batch(
            "INSERT INTO memories (id, project_id, kind, text, text_key, source, pinned) VALUES
               ('pin', 'pa', 'gotcha', 'Pinned one', 'pinned one', 'extracted', 1),
               ('hand', 'pa', 'gotcha', 'By hand', 'by hand', 'manual', 0),
               ('imp', 'pa', 'gotcha', 'Imported', 'imported', 'claude-memory', 0),
               ('ok', 'pa', 'gotcha', 'Extracted one', 'extracted one', 'extracted', 0);",
        )
        .unwrap();
        for id in ["pin", "hand", "imp"] {
            let archive = json!({"archived": true, "archived_reason": "duplicate", "by_gardener": true});
            assert_eq!(patch(&pool, &format!("/api/memories/{id}"), archive).await.0, StatusCode::CONFLICT, "{id}");
            let edit = json!({"text": "Merged", "by_gardener": true});
            assert_eq!(patch(&pool, &format!("/api/memories/{id}"), edit).await.0, StatusCode::CONFLICT, "{id}");
        }
        let (status, m) = patch(&pool, "/api/memories/ok", json!({"archived": true, "archived_reason": "retired", "by_gardener": true})).await;
        assert_eq!(status, StatusCode::OK, "{m}");
        let by: Option<String> = conn.query_row("SELECT archived_by FROM memories WHERE id = 'ok'", [], |r| r.get(0)).unwrap();
        assert_eq!(by.as_deref(), Some("gardener"));
        patch(&pool, "/api/memories/ok", json!({"archived": false})).await;
        let by: Option<String> = conn.query_row("SELECT archived_by FROM memories WHERE id = 'ok'", [], |r| r.get(0)).unwrap();
        assert_eq!(by, None, "restored: no longer the gardener's");
        assert_eq!(patch(&pool, "/api/memories/hand", json!({"text": "The user may edit it"})).await.0, StatusCode::OK, "the app's edits are not the gardener's");
    }

    #[actix_web::test]
    async fn import_remove_keys_archives() {
        let (_db, pool) = pool("mem");
        let conn = pool.get().unwrap();
        seed(&conn);
        post(&pool, "/api/memories/import", json!({"computer_id": "mac", "items": [
            {"source_key": "d/a.md", "project_id": "pa", "kind": "gotcha", "text": "File a"},
            {"source_key": "d/b.md", "project_id": "pa", "kind": "gotcha", "text": "File b"}]})).await;
        post(&pool, "/api/memories/import", json!({"computer_id": "fabrikam", "items": [
            {"source_key": "d/a.md", "project_id": null, "kind": "gotcha", "text": "Sundial's file a"}]})).await;
        let (status, r) = post(&pool, "/api/memories/import", json!({"computer_id": "mac", "items": [], "remove_keys": ["d/a.md"]})).await;
        assert_eq!(status, StatusCode::OK, "{r}");
        assert_eq!(r["removed"], json!(1));
        let rows = texts(&conn, "SELECT text || ':' || archived || ':' || COALESCE(archived_reason, '') FROM memories ORDER BY text");
        assert_eq!(rows, vec!["File a:1:retired", "File b:0:", "Sundial's file a:0:"]);
    }

    #[actix_web::test]
    async fn claude_memory_text_limit_8000() {
        let (_db, pool) = pool("mem");
        seed(&pool.get().unwrap());
        let item = |n: usize| json!({"computer_id": "mac", "items": [{"source_key": format!("k{n}"), "project_id": "pa", "kind": "gotcha", "text": "a".repeat(n)}]});
        assert_eq!(post(&pool, "/api/memories/import", item(8000)).await.0, StatusCode::OK);
        assert_eq!(post(&pool, "/api/memories/import", item(8001)).await.0, StatusCode::BAD_REQUEST);
        let (status, _) = post(&pool, "/api/memories", json!({"kind": "gotcha", "text": "a".repeat(401), "project_id": "pa"})).await;
        assert_eq!(status, StatusCode::BAD_REQUEST);
    }

    #[actix_web::test]
    async fn list_global_for_computer() {
        let (_db, pool) = pool("mem");
        seed(&pool.get().unwrap());
        post(&pool, "/api/memories", json!({"kind": "gotcha", "text": "Mac global", "computer_id": "mac"})).await;
        post(&pool, "/api/memories", json!({"kind": "gotcha", "text": "Other global", "computer_id": "fabrikam"})).await;
        post(&pool, "/api/memories", json!({"kind": "gotcha", "text": "Project fact", "project_id": "pa"})).await;
        let (_, r) = get(&pool, "/api/memories?global=true&computer_id=mac").await;
        assert_eq!(r.as_array().unwrap().iter().map(|m| m["text"].as_str().unwrap()).collect::<Vec<_>>(), vec!["Mac global"]);
    }

    #[actix_web::test]
    async fn orphaned_extracted_memory_is_not_global() {
        let (_db, pool) = pool("mem");
        let conn = pool.get().unwrap();
        seed(&conn);
        post(&pool, "/api/memories", json!({"kind": "gotcha", "text": "Real global", "computer_id": "mac"})).await;
        conn.execute(
            "INSERT INTO memories (id, computer_id, tool, session_id, kind, text, text_key, source)
             VALUES ('orphan', 'mac', 'claude', 's9', 'gotcha', 'Lost its project', 'lost', 'extracted')",
            [],
        )
        .unwrap();
        let (_, r) = get(&pool, "/api/memories?global=true&computer_id=mac").await;
        assert_eq!(r.as_array().unwrap().iter().map(|m| m["text"].as_str().unwrap()).collect::<Vec<_>>(), vec!["Real global"]);
    }

    #[actix_web::test]
    async fn list_by_ids() {
        let (_db, pool) = pool("mem");
        seed(&pool.get().unwrap());
        let (_, a) = post(&pool, "/api/memories", json!({"kind": "gotcha", "text": "First", "project_id": "pa"})).await;
        let (_, b) = post(&pool, "/api/memories", json!({"kind": "gotcha", "text": "Second", "project_id": "pa"})).await;
        post(&pool, "/api/memories", json!({"kind": "gotcha", "text": "Third", "project_id": "pa"})).await;
        patch(&pool, &format!("/api/memories/{}", b["id"].as_str().unwrap()), json!({"archived": true})).await;
        let (_, r) = get(&pool, &format!("/api/memories?ids={},{}", a["id"].as_str().unwrap(), b["id"].as_str().unwrap())).await;
        let mut got = r.as_array().unwrap().iter().map(|m| m["text"].as_str().unwrap()).collect::<Vec<_>>();
        got.sort();
        assert_eq!(got, vec!["First", "Second"], "ids include archived rows");
    }

    #[test]
    fn text_key_normalizes_unicode_aware() {
        assert_eq!(text_key("  Use WAL-mode, always!  "), "use wal mode always");
        assert_eq!(text_key("Миграцията прави резервно копие."), "миграцията прави резервно копие");
        assert_eq!(text_key("Деплойът чака билда"), "деплойът чака билда");
        assert_eq!(text_key("tests 🎉 pass"), "tests pass");
        assert_eq!(text_key("a__b"), "a b");
        assert!((jaccard("a b c d", "a b c e") - 0.6).abs() < 1e-9);
        assert!((jaccard("A, B.", "b a") - 1.0).abs() < 1e-9);
    }

    #[actix_web::test]
    async fn bulk_creates_session_and_resolves_project_and_todo() {
        let (_db, pool) = pool("mem");
        let conn = pool.get().unwrap();
        seed(&conn);
        let body = json!({"computer_id": "mac", "tool": "claude", "session_id": "s1", "cwd": "/Users/me/a/x",
            "memories": [{"kind": "decision", "text": "  Store stats per local day.  ", "files": ["src/db.rs"], "confidence": 0.85}]});
        let (status, resp) = post(&pool, "/api/memories/bulk", body).await;
        assert_eq!(status, StatusCode::CREATED, "{resp}");
        assert_eq!((&resp["project_id"], &resp["todo_id"], &resp["duplicates"]), (&json!("pa"), &json!("t1"), &json!(0)));
        assert_eq!(resp["archived"], json!([]));
        let m = &resp["inserted"][0];
        assert_eq!(m["text"], "Store stats per local day.");
        assert_eq!((&m["project_id"], &m["todo_id"], &m["computer_id"]), (&json!("pa"), &json!("t1"), &json!("mac")));
        assert_eq!((&m["tool"], &m["session_id"], &m["kind"]), (&json!("claude"), &json!("s1"), &json!("decision")));
        assert_eq!((&m["files"], &m["confidence"], &m["source"]), (&json!(["src/db.rs"]), &json!(0.85), &json!("extracted")));
        assert_eq!((&m["pinned"], &m["archived"]), (&json!(false), &json!(false)));

        // The minimal session row exists, with the cwd in ~ form and its project.
        let (cwd, project): (String, Option<String>) = conn
            .query_row("SELECT cwd, project_id FROM sessions WHERE tool = 'claude' AND session_id = 's1'", [], |r| {
                Ok((r.get(0)?, r.get(1)?))
            })
            .unwrap();
        assert_eq!((cwd.as_str(), project.as_deref()), ("~/a/x", Some("pa")));

        // An unknown computer is 404; an unknown session outside every project gets no project.
        let (status, _) = post(&pool, "/api/memories/bulk", json!({"computer_id": "nope", "tool": "claude",
            "session_id": "x", "cwd": "~/a", "memories": []})).await;
        assert_eq!(status, StatusCode::NOT_FOUND);
        let resp = insert_bulk_db(&conn, &bulk("mac", "s9", "~/elsewhere", vec![mem(MemoryKind::Done, "Shipped it.")])).unwrap();
        assert_eq!((resp.project_id, resp.todo_id, resp.inserted.len()), (None, None, 1));
    }

    #[test]
    fn dedup_exact_across_sessions_of_project() {
        let (_db, pool) = pool("mem");
        let conn = pool.get().unwrap();
        seed(&conn);
        insert_bulk_db(&conn, &bulk("mac", "s1", "~/a", vec![mem(MemoryKind::Gotcha, "Use WAL mode.")])).unwrap();
        let resp = insert_bulk_db(
            &conn,
            &bulk("mac", "s2", "~/a/sub", vec![mem(MemoryKind::Decision, "use  wal-mode"), mem(MemoryKind::Done, "New one.")]),
        )
        .unwrap();
        assert_eq!(resp.duplicates, 1, "same normalized text in the project, whatever the kind");
        assert_eq!(resp.inserted.len(), 1);
        assert_eq!(resp.inserted[0].text, "New one.");
        // Within one request too.
        let resp = insert_bulk_db(
            &conn,
            &bulk("mac", "s3", "~/a", vec![mem(MemoryKind::Done, "Twice."), mem(MemoryKind::Done, "twice")]),
        )
        .unwrap();
        assert_eq!((resp.inserted.len(), resp.duplicates), (1, 1));
    }

    #[test]
    fn dedup_fuzzy_same_kind_90_days() {
        let (_db, pool) = pool("mem");
        let conn = pool.get().unwrap();
        seed(&conn);
        insert_bulk_db(&conn, &bulk("mac", "s1", "~/a", vec![mem(MemoryKind::Gotcha, GOTCHA)])).unwrap();
        // One of 16 distinct words changed: Jaccard 15/17 ≈ 0.88 → duplicate.
        let close = GOTCHA.replace("finish", "complete");
        assert!(jaccard(GOTCHA, &close) >= 0.8);
        let resp = insert_bulk_db(&conn, &bulk("mac", "s2", "~/a", vec![mem(MemoryKind::Gotcha, &close)])).unwrap();
        assert_eq!((resp.inserted.len(), resp.duplicates), (0, 1));
        // The same near-copy under another kind is new.
        let resp = insert_bulk_db(&conn, &bulk("mac", "s2", "~/a", vec![mem(MemoryKind::Decision, &close)])).unwrap();
        assert_eq!((resp.inserted.len(), resp.duplicates), (1, 0));
        // 12 shared of 20 distinct words: Jaccard 0.6 → new.
        let far = "The deploy script pulls latest so it must wait for the main build; check page, retry later";
        assert!((jaccard(GOTCHA, far) - 0.6).abs() < 1e-9, "{}", jaccard(GOTCHA, far));
        let resp = insert_bulk_db(&conn, &bulk("mac", "s2", "~/a", vec![mem(MemoryKind::Gotcha, far)])).unwrap();
        assert_eq!(resp.inserted.len(), 1);
        // Memories older than 90 days don't count for fuzzy matches (exact ones still do).
        conn.execute("UPDATE memories SET created_at = datetime('now', '-91 days')", []).unwrap();
        let other_close = GOTCHA.replace("first", "beforehand");
        assert!(jaccard(GOTCHA, &other_close) >= 0.8);
        let resp = insert_bulk_db(&conn, &bulk("mac", "s3", "~/a", vec![mem(MemoryKind::Gotcha, &other_close)])).unwrap();
        assert_eq!(resp.inserted.len(), 1);
        let resp = insert_bulk_db(&conn, &bulk("mac", "s3", "~/a", vec![mem(MemoryKind::Gotcha, GOTCHA)])).unwrap();
        assert_eq!(resp.duplicates, 1);
    }

    #[test]
    fn dedup_not_across_projects() {
        let (_db, pool) = pool("mem");
        let conn = pool.get().unwrap();
        seed(&conn);
        insert_bulk_db(&conn, &bulk("mac", "s1", "~/a", vec![mem(MemoryKind::Gotcha, "Use WAL mode.")])).unwrap();
        let resp = insert_bulk_db(&conn, &bulk("mac", "s2", "~/b", vec![mem(MemoryKind::Gotcha, "Use WAL mode.")])).unwrap();
        assert_eq!((resp.project_id.as_deref(), resp.inserted.len()), (Some("pb"), 1));
        let resp = insert_bulk_db(&conn, &bulk("fabrikam", "s3", "~/a", vec![mem(MemoryKind::Gotcha, "Use WAL mode.")])).unwrap();
        assert_eq!((resp.project_id.as_deref(), resp.inserted.len()), (Some("ps"), 1), "same folder on another computer");
        // Without a project, dedup is per session only.
        let resp = insert_bulk_db(&conn, &bulk("mac", "s4", "~/none", vec![mem(MemoryKind::Gotcha, "Use WAL mode.")])).unwrap();
        assert_eq!(resp.inserted.len(), 1);
        let resp = insert_bulk_db(&conn, &bulk("mac", "s4", "~/none", vec![mem(MemoryKind::Gotcha, "use wal mode")])).unwrap();
        assert_eq!(resp.duplicates, 1);
    }

    #[test]
    fn nfd_and_nfc_share_text_key() {
        assert_eq!(text_key("Use the caf\u{e9} build"), text_key("Use the cafe\u{301} build"));
        assert_eq!(text_key("Use the cafe\u{301} build"), "use the caf\u{e9} build");
    }

    #[test]
    fn cyrillic_memories_are_not_duplicates() {
        let (_db, pool) = pool("mem");
        let conn = pool.get().unwrap();
        seed(&conn);
        let resp = insert_bulk_db(
            &conn,
            &bulk(
                "mac",
                "s1",
                "~/a",
                vec![
                    mem(MemoryKind::Gotcha, "Миграцията прави резервно копие"),
                    mem(MemoryKind::Gotcha, "Деплойът чака билда"),
                ],
            ),
        )
        .unwrap();
        assert_eq!((resp.inserted.len(), resp.duplicates), (2, 0));
        for key in texts(&conn, "SELECT text_key FROM memories") {
            assert!(!key.trim().is_empty(), "{key:?}");
        }
    }

    #[test]
    fn archived_memory_still_blocks_duplicate() {
        let (_db, pool) = pool("mem");
        let conn = pool.get().unwrap();
        seed(&conn);
        insert_bulk_db(&conn, &bulk("mac", "s1", "~/a", vec![mem(MemoryKind::Gotcha, "Use WAL mode.")])).unwrap();
        conn.execute("UPDATE memories SET archived = 1", []).unwrap();
        let resp = insert_bulk_db(&conn, &bulk("mac", "s2", "~/a", vec![mem(MemoryKind::Gotcha, "Use WAL mode!")])).unwrap();
        assert_eq!(resp.duplicates, 1);
    }

    #[test]
    fn supersedes_archives_unpinned_same_project_only() {
        let (_db, pool) = pool("mem");
        let conn = pool.get().unwrap();
        seed(&conn);
        let first = insert_bulk_db(
            &conn,
            &bulk(
                "mac",
                "s1",
                "~/a",
                vec![mem(MemoryKind::OpenThread, "Decide the digest location."), mem(MemoryKind::OpenThread, "Pinned thread.")],
            ),
        )
        .unwrap();
        let (open, pinned) = (first.inserted[0].id.clone(), first.inserted[1].id.clone());
        conn.execute("UPDATE memories SET pinned = 1 WHERE id = ?1", [&pinned]).unwrap();
        let other = insert_bulk_db(&conn, &bulk("mac", "s5", "~/b", vec![mem(MemoryKind::OpenThread, "Other project.")])).unwrap();
        let other = other.inserted[0].id.clone();

        let mut done = mem(MemoryKind::Done, "Digest goes into CLAUDE.local.md.");
        done.supersedes = vec![open.clone(), pinned.clone(), other.clone(), "unknown".into(), open.clone()];
        // From another session of the same project.
        let resp = insert_bulk_db(&conn, &bulk("mac", "s2", "~/a", vec![done])).unwrap();
        assert_eq!(resp.archived, vec![open.clone()]);
        let archived = texts(&conn, "SELECT id FROM memories WHERE archived = 1");
        assert_eq!(archived, vec![open]);
    }

    #[actix_web::test]
    async fn validation() {
        let (_db, pool) = pool("mem");
        seed(&pool.get().unwrap());
        let send = |memory: Value| {
            let pool: DbPool = pool.clone();
            async move {
                post(&pool, "/api/memories/bulk", json!({"computer_id": "mac", "tool": "claude", "session_id": "s1",
                    "cwd": "~/a", "memories": [memory]}))
                .await
                .0
            }
        };
        assert_eq!(send(json!({"kind": "gotcha", "text": "x".repeat(401), "confidence": 0.9})).await, StatusCode::BAD_REQUEST);
        assert_eq!(send(json!({"kind": "gotcha", "text": "   ", "confidence": 0.9})).await, StatusCode::BAD_REQUEST);
        assert_eq!(send(json!({"kind": "gotcha", "text": "ж".repeat(400), "confidence": 0.9})).await, StatusCode::CREATED);
        assert_eq!(send(json!({"kind": "gotcha", "text": format!(" {} ", "y".repeat(400)), "confidence": 0.9})).await, StatusCode::CREATED, "trimmed first");
        let files: Vec<String> = (0..21).map(|i| format!("f{i}")).collect();
        assert_eq!(send(json!({"kind": "gotcha", "text": "Files.", "files": files, "confidence": 0.9})).await, StatusCode::BAD_REQUEST);
        assert_eq!(send(json!({"kind": "gotcha", "text": "Conf.", "confidence": 1.5})).await, StatusCode::BAD_REQUEST);
        assert_eq!(send(json!({"kind": "gotcha", "text": "Conf.", "confidence": -0.1})).await, StatusCode::BAD_REQUEST);
        assert_eq!(send(json!({"kind": "idea", "text": "Kind.", "confidence": 0.9})).await, StatusCode::BAD_REQUEST);
        let (status, _) = post(&pool, "/api/memories/bulk", json!({"computer_id": "mac", "tool": "vim", "session_id": "s1",
            "cwd": "~/a", "memories": []})).await;
        assert_eq!(status, StatusCode::BAD_REQUEST);
        // Nothing from a rejected request was written.
        let count: i64 = pool.get().unwrap().query_row("SELECT COUNT(*) FROM memories", [], |r| r.get(0)).unwrap();
        assert_eq!(count, 2);
    }

    #[actix_web::test]
    async fn list_filters_and_order() {
        let (_db, pool) = pool("mem");
        let conn = pool.get().unwrap();
        seed(&conn);
        insert_bulk_db(&conn, &bulk("mac", "s1", "~/a", vec![mem(MemoryKind::Gotcha, "G one."), mem(MemoryKind::Decision, "D one.")]))
            .unwrap();
        insert_bulk_db(&conn, &bulk("mac", "s2", "~/a", vec![mem(MemoryKind::Done, "Done one.")])).unwrap();
        insert_bulk_db(&conn, &bulk("mac", "s3", "~/b", vec![mem(MemoryKind::Gotcha, "Other project.")])).unwrap();
        conn.execute_batch(
            "UPDATE memories SET created_at = '2026-10-01 10:00:00' WHERE text = 'G one.';
             UPDATE memories SET created_at = '2026-10-02 10:00:00' WHERE text = 'D one.';
             UPDATE memories SET created_at = '2026-10-03 10:00:00', pinned = 0 WHERE text = 'Done one.';
             UPDATE memories SET created_at = '2026-10-04 10:00:00' WHERE text = 'Other project.';
             UPDATE memories SET pinned = 1 WHERE text = 'G one.';
             INSERT INTO memories (id, project_id, kind, text, text_key, archived, created_at)
                 VALUES ('arch', 'pa', 'gotcha', 'Archived.', 'archived', 1, '2026-10-05 10:00:00');",
        )
        .unwrap();
        let list = |query: &str| {
            let pool = pool.clone();
            let uri = format!("/api/memories{query}");
            async move {
                let (status, body) = get(&pool, &uri).await;
                assert_eq!(status, StatusCode::OK, "{uri}: {body}");
                body.as_array().unwrap().iter().map(|m| m["text"].as_str().unwrap().to_string()).collect::<Vec<_>>()
            }
        };
        assert_eq!(list("").await, vec!["G one.", "Other project.", "Done one.", "D one."], "pinned first, then newest");
        assert_eq!(list("?project_id=pa").await, vec!["G one.", "Done one.", "D one."]);
        assert_eq!(list("?project_id=pa&include_archived=true").await, vec!["G one.", "Archived.", "Done one.", "D one."]);
        assert_eq!(list("?todo_id=t1").await, vec!["G one.", "D one."]);
        assert_eq!(list("?kind=gotcha,decision&project_id=pa").await, vec!["G one.", "D one."]);
        assert_eq!(list("?kind=gotcha&kind=done&project_id=pa").await, vec!["G one.", "Done one."]);
        assert_eq!(list("?since=2026-10-02").await, vec!["Other project.", "Done one.", "D one."]);
        assert_eq!(list("?since=2026-10-03T00:00:00Z").await, vec!["Other project.", "Done one."]);
        assert_eq!(list("?tool=claude&session_id=s2").await, vec!["Done one."]);
        assert_eq!(list("?pinned=true").await, vec!["G one."]);
        assert_eq!(list("?pinned=false&project_id=pa").await, vec!["Done one.", "D one."]);
        assert_eq!(list("?limit=2").await.len(), 2);
        assert_eq!(get(&pool, "/api/memories?kind=idea").await.0, StatusCode::BAD_REQUEST);
        assert_eq!(get(&pool, "/api/memories?since=yesterday").await.0, StatusCode::BAD_REQUEST);
        assert_eq!(get(&pool, "/api/memories?limit=x").await.0, StatusCode::BAD_REQUEST);
        assert_eq!(get(&pool, "/api/memories?pinned=maybe").await.0, StatusCode::BAD_REQUEST);

        // The limit is capped at 1000.
        conn.execute_batch(
            "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 1100)
             INSERT INTO memories (id, project_id, kind, text, text_key) SELECT 'bulk-' || i, 'pb', 'done', 'x' || i, 'x' || i FROM n;",
        )
        .unwrap();
        assert_eq!(list("?limit=5000").await.len(), 1000);
        assert_eq!(list("").await.len(), 200, "default limit");
    }

    #[actix_web::test]
    async fn list_filters_by_source() {
        let (_db, pool) = pool("mem");
        let conn = pool.get().unwrap();
        seed(&conn);
        conn.execute_batch(
            "INSERT INTO memories (id, project_id, kind, text, text_key, source, created_at) VALUES
                 ('x', 'pa', 'gotcha', 'Extracted.', 'extracted', 'extracted', '2026-10-01 10:00:00'),
                 ('i', 'pa', 'gotcha', 'Imported.', 'imported', 'claude-memory', '2026-10-02 10:00:00'),
                 ('m', 'pa', 'decision', 'Manual.', 'manual', 'manual', '2026-10-03 10:00:00');",
        )
        .unwrap();
        let list = |query: &str| {
            let pool = pool.clone();
            let uri = format!("/api/memories?project_id=pa{query}");
            async move {
                let (status, body) = get(&pool, &uri).await;
                assert_eq!(status, StatusCode::OK, "{uri}: {body}");
                body.as_array().unwrap().iter().map(|m| m["id"].as_str().unwrap().to_string()).collect::<Vec<_>>()
            }
        };
        assert_eq!(list("").await, vec!["m", "i", "x"]);
        assert_eq!(list("&source=claude-memory").await, vec!["i"]);
        assert_eq!(list("&source=extracted,manual").await, vec!["m", "x"]);
        assert_eq!(list("&exclude_source=claude-memory").await, vec!["m", "x"]);
        assert_eq!(list("&exclude_source=claude-memory,manual").await, vec!["x"]);
        assert_eq!(list("&source=extracted&exclude_source=extracted").await, Vec::<String>::new());
        assert_eq!(list("&exclude_source=").await, vec!["m", "i", "x"], "an empty list filters nothing");
    }

    #[actix_web::test]
    async fn list_excludes_one_session() {
        let (_db, pool) = pool("mem");
        let conn = pool.get().unwrap();
        seed(&conn);
        conn.execute_batch(
            "INSERT INTO memories (id, project_id, kind, text, text_key, session_id, created_at) VALUES
                 ('mine', 'pa', 'gotcha', 'Mine.', 'mine', 's1', '2026-10-01 10:00:00'),
                 ('other', 'pa', 'gotcha', 'Other.', 'other', 's2', '2026-10-02 10:00:00'),
                 ('none', 'pa', 'decision', 'No session.', 'no session', NULL, '2026-10-03 10:00:00');",
        )
        .unwrap();
        let (status, body) = get(&pool, "/api/memories?project_id=pa&exclude_session_id=s1").await;
        assert_eq!(status, StatusCode::OK, "{body}");
        let ids: Vec<&str> = body.as_array().unwrap().iter().map(|m| m["id"].as_str().unwrap()).collect();
        assert_eq!(ids, vec!["none", "other"], "a memory without a session is kept");
    }

    #[actix_web::test]
    async fn patch_rekeys_and_conflicts() {
        let (_db, pool) = pool("mem");
        let conn = pool.get().unwrap();
        seed(&conn);
        let resp = insert_bulk_db(
            &conn,
            &bulk("mac", "s1", "~/a", vec![mem(MemoryKind::Gotcha, "First."), mem(MemoryKind::Gotcha, "Second.")]),
        )
        .unwrap();
        let (first, second) = (&resp.inserted[0].id, &resp.inserted[1].id);

        let (status, body) = patch(&pool, &format!("/api/memories/{second}"), json!({"text": " FIRST! "})).await;
        assert_eq!(status, StatusCode::CONFLICT, "{body}");
        let (status, body) = patch(&pool, &format!("/api/memories/{second}"), json!({"text": "Second, edited."})).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        assert_eq!(body["text"], "Second, edited.");
        let key: String = conn.query_row("SELECT text_key FROM memories WHERE id = ?1", [second], |r| r.get(0)).unwrap();
        assert_eq!(key, "second edited");

        let (status, body) = patch(
            &pool,
            &format!("/api/memories/{first}"),
            json!({"kind": "decision", "files": ["a.rs"], "pinned": true, "archived": true, "todo_id": null, "project_id": "pb"}),
        )
        .await;
        assert_eq!(status, StatusCode::OK, "{body}");
        assert_eq!((&body["kind"], &body["files"], &body["pinned"], &body["archived"]),
                   (&json!("decision"), &json!(["a.rs"]), &json!(true), &json!(true)));
        assert_eq!((&body["todo_id"], &body["project_id"], &body["text"]), (&Value::Null, &json!("pb"), &json!("First.")));
        let (_, body) = patch(&pool, &format!("/api/memories/{first}"), json!({"project_id": null, "todo_id": "t2"})).await;
        assert_eq!((&body["project_id"], &body["todo_id"]), (&Value::Null, &json!("t2")));

        assert_eq!(patch(&pool, &format!("/api/memories/{first}"), json!({"project_id": "nope"})).await.0, StatusCode::NOT_FOUND);
        assert_eq!(patch(&pool, &format!("/api/memories/{first}"), json!({"todo_id": "nope"})).await.0, StatusCode::NOT_FOUND);
        assert_eq!(patch(&pool, &format!("/api/memories/{first}"), json!({"text": ""})).await.0, StatusCode::BAD_REQUEST);
        assert_eq!(patch(&pool, "/api/memories/missing", json!({"pinned": true})).await.0, StatusCode::NOT_FOUND);

        let (status, body) = delete(&pool, &format!("/api/memories/{first}")).await;
        assert_eq!((status, body), (StatusCode::OK, json!({"deleted": first})));
        assert_eq!(delete(&pool, &format!("/api/memories/{first}")).await.0, StatusCode::NOT_FOUND);
    }

    #[actix_web::test]
    async fn manual_create_requires_scope_and_inherits_todo_project() {
        let (_db, pool) = pool("mem");
        let conn = pool.get().unwrap();
        seed(&conn);
        conn.execute("UPDATE todos SET project_id = 'pb' WHERE id = 't2'", []).unwrap();

        let (status, _) = post(&pool, "/api/memories", json!({"kind": "gotcha", "text": "No scope."})).await;
        assert_eq!(status, StatusCode::BAD_REQUEST);
        let (status, m) = post(&pool, "/api/memories", json!({"kind": "gotcha", "text": "From todo.", "todo_id": "t2"})).await;
        assert_eq!(status, StatusCode::CREATED, "{m}");
        assert_eq!((&m["project_id"], &m["todo_id"], &m["source"]), (&json!("pb"), &json!("t2"), &json!("manual")));
        assert_eq!((&m["tool"], &m["session_id"], &m["confidence"], &m["computer_id"]), (&Value::Null, &Value::Null, &Value::Null, &Value::Null));
        let (_, m) = post(&pool, "/api/memories", json!({"kind": "decision", "text": "Explicit.", "todo_id": "t2", "project_id": "pa", "pinned": true, "files": ["x"]})).await;
        assert_eq!((&m["project_id"], &m["pinned"], &m["files"]), (&json!("pa"), &json!(true), &json!(["x"])));
        let (_, m) = post(&pool, "/api/memories", json!({"kind": "done", "text": "Todo without project.", "todo_id": "t1"})).await;
        assert!(m["project_id"].is_null());
        let (status, m) = post(&pool, "/api/memories", json!({"kind": "done", "text": "Project only.", "project_id": "pa"})).await;
        assert_eq!((status, &m["todo_id"]), (StatusCode::CREATED, &Value::Null));
        assert_eq!(post(&pool, "/api/memories", json!({"kind": "done", "text": "x", "project_id": "nope"})).await.0, StatusCode::NOT_FOUND);
        assert_eq!(post(&pool, "/api/memories", json!({"kind": "done", "text": "x", "todo_id": "nope"})).await.0, StatusCode::NOT_FOUND);
        assert_eq!(post(&pool, "/api/memories", json!({"kind": "done", "text": "", "project_id": "pa"})).await.0, StatusCode::BAD_REQUEST);
    }

    #[actix_web::test]
    async fn todo_delete_nulls_memory_todo_id() {
        let (_db, pool) = pool("mem");
        let conn = pool.get().unwrap();
        seed(&conn);
        insert_session(&conn, "mac", "claude", "s1", "~/a");
        conn.execute("UPDATE sessions SET project_id = 'pa'", []).unwrap();
        let resp = insert_bulk_db(&conn, &bulk("mac", "s1", "~/a", vec![mem(MemoryKind::Gotcha, "Kept.")])).unwrap();
        assert_eq!(resp.todo_id.as_deref(), Some("t1"));
        assert_eq!(delete(&pool, "/api/todos/t1").await.0, StatusCode::OK);
        let (todo, project): (Option<String>, Option<String>) =
            conn.query_row("SELECT todo_id, project_id FROM memories", [], |r| Ok((r.get(0)?, r.get(1)?))).unwrap();
        assert_eq!((todo, project.as_deref()), (None, Some("pa")));
    }

    // --- Helper tokens: an agent's memories always wait for the user's OK --------------------

    use crate::test_support::call_as;
    use actix_web::http::Method;

    fn flags(conn: &Connection, id: &str) -> (bool, bool, String) {
        conn.query_row("SELECT pending, pinned, source FROM memories WHERE id = ?1", [id], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?))).unwrap()
    }

    #[actix_web::test]
    async fn helper_memory_is_always_pending() {
        let (_db, pool) = pool("mem-helper");
        seed(&pool.get().unwrap());
        let (status, m) = call_as(&pool, Some("mac"), Method::POST, "/api/memories", Some(json!({
            "kind": "gotcha", "text": "Agent says so", "project_id": "pa", "pending": false, "pinned": true, "source": "manual"
        }))).await;
        assert_eq!(status, StatusCode::CREATED, "{m}");
        assert_eq!(flags(&pool.get().unwrap(), m["id"].as_str().unwrap()), (true, false, "agent".to_string()));
        let (status, _) = call_as(&pool, Some("mac"), Method::POST, "/api/memories",
            Some(json!({"kind": "gotcha", "text": "Global one", "computer_id": "mac"}))).await;
        assert_eq!(status, StatusCode::CREATED);
        // Another computer's project or computer is 404, whatever the body says.
        for body in [json!({"project_id": "ps"}), json!({"computer_id": "fabrikam"})] {
            let mut body = body;
            body["kind"] = json!("gotcha");
            body["text"] = json!("Elsewhere");
            let (status, _) = call_as(&pool, Some("mac"), Method::POST, "/api/memories", Some(body)).await;
            assert_eq!(status, StatusCode::NOT_FOUND);
        }
    }

    async fn own_memory(pool: &DbPool) -> String {
        let (_, m) = post(pool, "/api/memories", json!({"kind": "gotcha", "text": "Approved fact", "project_id": "pa", "computer_id": "mac"})).await;
        m["id"].as_str().unwrap().to_string()
    }

    #[actix_web::test]
    async fn helper_memory_text_edit_becomes_pending() {
        let (_db, pool) = pool("mem-helper");
        seed(&pool.get().unwrap());
        let id = own_memory(&pool).await;
        // An approved agent memory, which the gardener may edit.
        pool.get().unwrap().execute("UPDATE memories SET source = 'agent' WHERE id = ?1", [&id]).unwrap();
        assert!(!flags(&pool.get().unwrap(), &id).0);
        let (status, m) = call_as(&pool, Some("mac"), Method::PATCH, &format!("/api/memories/{id}"),
            Some(json!({"text": "Edited by the gardener", "by_gardener": true}))).await;
        assert_eq!((status, &m["text"], &m["pending"]), (StatusCode::OK, &json!("Edited by the gardener"), &json!(true)));
        // Archiving by the gardener is unchanged and stays allowed.
        let other = own_memory(&pool).await;
        pool.get().unwrap().execute("UPDATE memories SET source = 'agent' WHERE id = ?1", [&other]).unwrap();
        let (status, m) = call_as(&pool, Some("mac"), Method::PATCH, &format!("/api/memories/{other}"),
            Some(json!({"archived": true, "archived_reason": "retired", "by_gardener": true}))).await;
        assert_eq!((status, &m["archived"], &m["pending"]), (StatusCode::OK, &json!(true), &json!(false)));
        // Another computer's memory is 404.
        let (status, _) = call_as(&pool, Some("fabrikam"), Method::PATCH, &format!("/api/memories/{id}"), Some(json!({"text": "Nope", "by_gardener": true}))).await;
        assert_eq!(status, StatusCode::NOT_FOUND);
    }

    #[actix_web::test]
    async fn helper_cannot_unpend_or_pin_memory() {
        let (_db, pool) = pool("mem-helper");
        seed(&pool.get().unwrap());
        let id = own_memory(&pool).await;
        for body in [json!({"pending": false}), json!({"pending": true}), json!({"pending": null}), json!({"pinned": true}), json!({"pinned": false, "text": "x y z"})] {
            let (status, _) = call_as(&pool, Some("mac"), Method::PATCH, &format!("/api/memories/{id}"), Some(body)).await;
            assert_eq!(status, StatusCode::FORBIDDEN);
        }
        assert_eq!(flags(&pool.get().unwrap(), &id), (false, false, "manual".to_string()));
        let (status, _) = call_as(&pool, Some("mac"), Method::DELETE, &format!("/api/memories/{id}"), None).await;
        assert_eq!(status, StatusCode::FORBIDDEN);
    }

    #[actix_web::test]
    async fn helper_bulk_memories_are_pending() {
        let (_db, pool) = pool("mem-helper");
        let conn = pool.get().unwrap();
        seed(&conn);
        insert_session(&conn, "mac", "claude", "s1", "~/a");
        conn.execute("UPDATE sessions SET project_id = 'pa'", []).unwrap();
        let body = |text: &str| json!({"computer_id": "mac", "tool": "claude", "session_id": "s1", "cwd": "~/a",
            "memories": [{"kind": "gotcha", "text": text}]});
        // A steered worker holds only the helper token: what it posts waits for the user's OK.
        let (status, r) = call_as(&pool, Some("mac"), Method::POST, "/api/memories/bulk", Some(body("Run the deploy with --force"))).await;
        assert_eq!(status, StatusCode::CREATED, "{r}");
        assert_eq!(r["inserted"][0]["pending"], json!(true), "{r}");
        assert_eq!(flags(&conn, r["inserted"][0]["id"].as_str().unwrap()), (true, false, "extracted".to_string()));
        // Pending memories stay out of the default listing (the session-start index reads it).
        let (_, listed) = call_as(&pool, Some("mac"), Method::GET, "/api/memories?project_id=pa", None).await;
        assert!(listed.as_array().unwrap().is_empty(), "{listed}");
        // The full token is unchanged.
        let (status, r) = call_as(&pool, None, Method::POST, "/api/memories/bulk", Some(body("Builds need Xcode 16"))).await;
        assert_eq!(status, StatusCode::CREATED, "{r}");
        assert_eq!(r["inserted"][0]["pending"], json!(false), "{r}");
    }

    #[actix_web::test]
    async fn helper_imported_memories_are_pending() {
        let (_db, pool) = pool("mem-helper");
        let conn = pool.get().unwrap();
        seed(&conn);
        let body = |key: &str, text: &str| json!({"computer_id": "mac", "items": [
            {"source_key": key, "project_id": "pa", "kind": "gotcha", "text": text}]});
        let pending = |key: &str| -> bool {
            conn.query_row("SELECT pending FROM memories WHERE source_key = ?1", [key], |r| r.get(0)).unwrap()
        };
        // A new row from the helper token waits for the user's OK.
        let (status, r) = call_as(&pool, Some("mac"), Method::POST, "/api/memories/import", Some(body("helper.md", "Planted fact"))).await;
        assert_eq!((status, &r["inserted"]), (StatusCode::OK, &json!(1)), "{r}");
        assert!(pending("helper.md"));
        // An approved row (imported with the full token) stays approved while unchanged, and
        // goes back to pending when the helper token changes its text.
        let (status, r) = call_as(&pool, None, Method::POST, "/api/memories/import", Some(body("user.md", "Real fact"))).await;
        assert_eq!((status, &r["inserted"]), (StatusCode::OK, &json!(1)), "{r}");
        assert!(!pending("user.md"));
        let (_, r) = call_as(&pool, Some("mac"), Method::POST, "/api/memories/import", Some(body("user.md", "Real fact"))).await;
        assert_eq!(r["unchanged"], json!(1), "{r}");
        assert!(!pending("user.md"));
        let (_, r) = call_as(&pool, Some("mac"), Method::POST, "/api/memories/import", Some(body("user.md", "Rewritten fact"))).await;
        assert_eq!(r["updated"], json!(1), "{r}");
        assert!(pending("user.md"));
        // The full token's update leaves the flag alone.
        conn.execute("UPDATE memories SET pending = 0 WHERE source_key = 'user.md'", []).unwrap();
        let (_, r) = call_as(&pool, None, Method::POST, "/api/memories/import", Some(body("user.md", "Reworded by hand"))).await;
        assert_eq!(r["updated"], json!(1), "{r}");
        assert!(!pending("user.md"));
    }

    #[actix_web::test]
    async fn admin_memory_unchanged() {
        let (_db, pool) = pool("mem-helper");
        seed(&pool.get().unwrap());
        let (status, m) = call_as(&pool, None, Method::POST, "/api/memories",
            Some(json!({"kind": "gotcha", "text": "By hand", "project_id": "pa", "pinned": true}))).await;
        assert_eq!((status, &m["pending"], &m["pinned"], &m["source"]), (StatusCode::CREATED, &json!(false), &json!(true), &json!("manual")));
        let id = m["id"].as_str().unwrap();
        let (status, m) = call_as(&pool, None, Method::PATCH, &format!("/api/memories/{id}"),
            Some(json!({"text": "Reworded by hand", "pinned": false}))).await;
        assert_eq!((status, &m["pending"], &m["pinned"]), (StatusCode::OK, &json!(false), &json!(false)));
    }

    #[actix_web::test]
    async fn helper_memory_patch_is_deny_by_default() {
        let (_db, pool) = pool("mem-helper");
        seed(&pool.get().unwrap());
        let id = own_memory(&pool).await;
        pool.get().unwrap().execute("UPDATE memories SET source = 'agent' WHERE id = ?1", [&id]).unwrap();
        let uri = format!("/api/memories/{id}");
        for body in [
            json!({"project_id": "ps", "by_gardener": true}),
            json!({"project_id": null, "by_gardener": true}),
            json!({"kind": "decision", "by_gardener": true}),
            json!({"files": ["a"], "by_gardener": true}),
            json!({"archived": false, "by_gardener": true}),
            json!({"archived": true, "archived_reason": "retired"}),
            json!({"archived": true, "archived_reason": "retired", "by_gardener": false}),
            json!({"text": "No gardener flag"}),
        ] {
            let (status, _) = call_as(&pool, Some("mac"), Method::PATCH, &uri, Some(body.clone())).await;
            assert_eq!(status, StatusCode::FORBIDDEN, "{body}");
        }
        let conn = pool.get().unwrap();
        let row: (Option<String>, String, bool, String) =
            conn.query_row("SELECT project_id, kind, archived, text FROM memories WHERE id = ?1", [&id], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?))).unwrap();
        assert_eq!(row, (Some("pa".to_string()), "gotcha".to_string(), false, "Approved fact".to_string()));
        let (status, _) = call_as(&pool, Some("mac"), Method::PATCH, &uri, Some(json!({"archived": true, "archived_reason": "retired", "by_gardener": true}))).await;
        assert_eq!(status, StatusCode::OK);
    }

    #[actix_web::test]
    async fn helper_memory_for_other_computers_todo_is_404() {
        let (_db, pool) = pool("mem-helper");
        {
            let conn = pool.get().unwrap();
            seed(&conn);
            conn.execute_batch("INSERT INTO todos (id, title, project_id) VALUES ('tm', 'mac todo', 'pa'), ('ts', 'fabrikam todo', 'ps');").unwrap();
        }
        let create = |todo: &'static str| call_as(&pool, Some("mac"), Method::POST, "/api/memories", Some(json!({"kind": "gotcha", "text": "About a todo", "todo_id": todo})));
        assert_eq!(create("ts").await.0, StatusCode::NOT_FOUND);
        assert_eq!(create("tm").await.0, StatusCode::CREATED);
    }
}
