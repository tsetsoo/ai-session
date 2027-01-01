use r2d2::Pool;
use r2d2_sqlite::SqliteConnectionManager;
use rusqlite::{params, Connection, OptionalExtension};
use std::path::Path;

pub type DbPool = Pool<SqliteConnectionManager>;

/// Per-connection settings, so every pooled connection gets them:
/// - foreign_keys on.
/// - busy_timeout 15 s (rusqlite's default is 5 s): on the Pi's SD card a writer can hold
///   the lock past 5 s, and the scheduler tick and GET /api/runner/due then failed with
///   "database is locked" (several times a day, 2026-11-05/06).
/// - synchronous=NORMAL: with WAL a commit no longer waits for an fsync of the log (the
///   checkpoint still syncs), so writers hold the lock far shorter. Safe against corruption;
///   a power cut can lose only the last commits.
pub(crate) fn init_connection(c: &mut Connection) -> rusqlite::Result<()> {
    c.execute_batch("PRAGMA foreign_keys=ON; PRAGMA busy_timeout=15000; PRAGMA synchronous=NORMAL;")
}

pub fn init_pool(db_path: &str) -> DbPool {
    init_pool_through(db_path, SCHEMA_VERSION)
}

fn init_pool_through(db_path: &str, target_version: i64) -> DbPool {
    // Ensure parent directory exists
    if let Some(parent) = Path::new(db_path).parent() {
        if !parent.as_os_str().is_empty() {
            std::fs::create_dir_all(parent).expect("Failed to create database directory");
        }
    }

    let manager = SqliteConnectionManager::file(db_path).with_init(init_connection);
    let pool = Pool::builder()
        .max_size(8)
        .build(manager)
        .expect("Failed to create connection pool");

    // Enable WAL mode and create schema
    let conn = pool.get().expect("Failed to get connection from pool");

    conn.execute_batch("PRAGMA journal_mode=WAL;")
        .expect("Failed to enable WAL mode");

    conn.execute(
        "CREATE TABLE IF NOT EXISTS todos (
            id         TEXT PRIMARY KEY,
            section    TEXT NOT NULL CHECK(section IN ('Sp','I','Si','P')),
            title      TEXT NOT NULL,
            completed  INTEGER NOT NULL DEFAULT 0,
            on_hold    INTEGER NOT NULL DEFAULT 0 CHECK(on_hold IN (0,1)),
            importance TEXT NOT NULL DEFAULT 'medium' CHECK(importance IN ('low','medium','high','critical')),
            due_date   TEXT,
            created_at TEXT NOT NULL DEFAULT (datetime('now')),
            updated_at TEXT NOT NULL DEFAULT (datetime('now')),
            completed_at TEXT
        )",
        params![],
    )
    .expect("Failed to create todos table");

    // Migrate: add columns if they don't exist (for existing databases)
    let cols: Vec<String> = conn
        .prepare("PRAGMA table_info(todos)")
        .unwrap()
        .query_map([], |row| row.get::<_, String>(1))
        .unwrap()
        .filter_map(std::result::Result::ok)
        .collect();

    if !cols.iter().any(|c| c == "importance") {
        conn.execute("ALTER TABLE todos ADD COLUMN importance TEXT NOT NULL DEFAULT 'medium'", [])
            .expect("Failed to add importance column");
    }
    if !cols.iter().any(|c| c == "due_date") {
        conn.execute("ALTER TABLE todos ADD COLUMN due_date TEXT", [])
            .expect("Failed to add due_date column");
    }
    if !cols.iter().any(|c| c == "completed_at") {
        conn.execute("ALTER TABLE todos ADD COLUMN completed_at TEXT", [])
            .expect("Failed to add completed_at column");
        conn.execute("UPDATE todos SET completed_at = updated_at WHERE completed = 1 AND completed_at IS NULL", [])
            .expect("Failed to backfill completed_at");
    }
    if !cols.iter().any(|c| c == "daily_date") {
        conn.execute("ALTER TABLE todos ADD COLUMN daily_date TEXT", [])
            .expect("Failed to add daily_date column");
    }
    if !cols.iter().any(|c| c == "carried_from") {
        conn.execute("ALTER TABLE todos ADD COLUMN carried_from TEXT", [])
            .expect("Failed to add carried_from column");
    }

    conn.execute_batch(
        "CREATE TABLE IF NOT EXISTS focus_plans (
            date TEXT PRIMARY KEY,
            plan TEXT NOT NULL
        );",
    )
    .expect("Failed to create focus_plans table");

    conn.execute(
        "CREATE TABLE IF NOT EXISTS daily_days (
            date TEXT PRIMARY KEY
        )",
        params![],
    )
    .expect("Failed to create daily_days table");

    conn.execute_batch(
        "CREATE TABLE IF NOT EXISTS computers (
            id         TEXT PRIMARY KEY,
            name       TEXT NOT NULL,
            hostname   TEXT NOT NULL,
            port       INTEGER NOT NULL DEFAULT 22,
            username   TEXT NOT NULL,
            created_at TEXT NOT NULL DEFAULT (datetime('now')),
            updated_at TEXT NOT NULL DEFAULT (datetime('now')),
            mcp_default TEXT
        );",
    )
    .expect("Failed to create computers table");

    migrate(&conn, db_path).expect("Failed to migrate the database schema");

    let starting_version = schema_version(&conn).expect("Failed to read the schema version");
    if starting_version < 41 {
        conn.execute_batch(&section_computers_ddl("section_computers"))
            .expect("Failed to create historical computer mappings");
    }
    conn.execute_batch(&format!(
        "{};\n{};\n{};\n{};",
        conversations_ddl("conversations"),
        "CREATE INDEX IF NOT EXISTS conversations_todo ON conversations(todo_id)",
        "CREATE INDEX IF NOT EXISTS conversations_session_id ON conversations(session_id)",
        "CREATE UNIQUE INDEX IF NOT EXISTS conversations_tool_session ON conversations(tool, session_id) WHERE session_id IS NOT NULL"
    ))
    .expect("Failed to create conversation tables");

    // A fresh database gets the v3 objects here; existing ones got them in `migrate`.
    create_v3_objects(&conn).expect("Failed to create project, session and memory tables");
    create_v4_objects(&conn).expect("Failed to create push notification tables");
    create_v12_objects(&conn).expect("Failed to create memory usage and search objects");
    create_v13_objects(&conn).expect("Failed to create scheduler objects");
    create_v14_objects(&conn).expect("Failed to create idea objects");
    create_v15_objects(&conn).expect("Failed to create watch objects");
    create_v16_objects(&conn).expect("Failed to add watch columns");
    create_v17_objects(&conn).expect("Failed to create today objects");
    create_v18_objects(&conn).expect("Failed to add job templates");
    create_v19_objects(&conn).expect("Failed to create daily update objects");
    create_v20_objects(&conn).expect("Failed to add the failed-summary column");
    create_v21_objects(&conn).expect("Failed to create weekly recap objects");
    create_v22_objects(&conn).expect("Failed to create the untallied-runs index");
    create_v23_objects(&conn).expect("Failed to add the usage-limit pause columns");
    create_v24_objects(&conn).expect("Failed to add worktree columns");
    conn.execute_batch(crate::health::V25_OBJECTS).expect("Failed to create the computer health table");
    create_v26_objects(&conn).expect("Failed to create the worker and model usage tables");
    create_v27_objects(&conn).expect("Failed to add the resume-after-limit columns");
    conn.execute_batch(crate::usage::V28_OBJECTS).expect("Failed to create the session history table");
    create_v29_objects(&conn).expect("Failed to add the pull request columns");
    conn.execute_batch(crate::reviews::V30_OBJECTS).expect("Failed to create the review tables");
    create_v31_objects(&conn).expect("Failed to add the competing-agents columns");
    crate::reviews::create_v32_objects(&conn).expect("Failed to add the published column");
    create_v33_objects(&conn).expect("Failed to add the workers column");
    create_v34_objects(&conn).expect("Failed to create the research group objects");
    if !column_exists(&conn, "today_settings", "last_reminder_digest_on").expect("Failed to inspect Today settings") {
        conn.execute_batch("ALTER TABLE today_settings ADD COLUMN last_reminder_digest_on TEXT;")
            .expect("Failed to add the reminder digest date");
    }

    let version = schema_version(&conn).expect("Failed to read the schema version");
    if !column_exists(&conn, "todos", "waiting").expect("Failed to inspect todo status") {
        conn.execute_batch("ALTER TABLE todos ADD COLUMN waiting INTEGER NOT NULL DEFAULT 0 CHECK(waiting IN (0,1));")
            .expect("Failed to add Waiting status");
    }
    if version < 41 {
        migrate_project_computers(&conn, db_path, version).expect("Failed to assign computers to projects");
        migrate_project_mutes(&conn, db_path, version).expect("Failed to migrate project mutes");
        migrate_retired_section_settings(&conn, db_path, version).expect("Failed to migrate retired section settings");
        if target_version >= 41 {
            migrate_remove_sections(&conn, db_path, version).expect("Failed to remove sections");
        }
    }
    if target_version >= 42 {
        if !column_exists(&conn, "job_runs", "handoff_nudged_at").expect("Failed to inspect job runs") {
            conn.execute_batch("ALTER TABLE job_runs ADD COLUMN handoff_nudged_at TEXT;")
                .expect("Failed to add the watch handoff nudge timestamp");
        }
        for (table, column, definition) in [
            ("watch_issues", "investigation_eligible", "INTEGER NOT NULL DEFAULT 1"),
            ("watch_issues", "investigation_group", "TEXT NOT NULL DEFAULT ''"),
            ("job_runs", "watch_investigation_group", "TEXT NOT NULL DEFAULT ''"),
            ("watch_issues", "incident_generation", "TEXT"),
            ("watch_issues", "investigation_expires_at", "INTEGER"),
        ] {
            if !column_exists(&conn, table, column).expect("Failed to inspect watch investigation metadata") {
                conn.execute_batch(&format!("ALTER TABLE {table} ADD COLUMN {column} {definition};"))
                    .expect("Failed to add watch investigation metadata");
            }
        }
    }
    if target_version >= 52 && !column_exists(&conn, "watch_issues", "retry_requested_at").expect("Failed to inspect watch issues") {
        conn.execute_batch("ALTER TABLE watch_issues ADD COLUMN retry_requested_at TEXT;")
            .expect("Failed to add the watch issue retry timestamp");
    }
    if version < 43 && target_version >= 43 {
        migrate_antigravity_tools(&conn, db_path, version).expect("Failed to add Antigravity conversations");
    }
    if target_version >= 44 && !column_exists(&conn, "push_devices", "sound").expect("Failed to inspect push devices") {
        conn.execute_batch("ALTER TABLE push_devices ADD COLUMN sound TEXT;")
            .expect("Failed to add the push sound column");
    }
    if target_version >= 45 && !column_exists(&conn, "conversations", "pending_approval").expect("Failed to inspect conversations") {
        conn.execute_batch("ALTER TABLE conversations ADD COLUMN pending_approval TEXT;")
            .expect("Failed to add the pending_approval column");
    }
    if target_version >= 46 {
        if !column_exists(&conn, "conversations", "status_prompt_id").expect("Failed to inspect conversations") {
            conn.execute_batch("ALTER TABLE conversations ADD COLUMN status_prompt_id TEXT;")
                .expect("Failed to add the prompt ID column");
        }
        conn.execute_batch(
            "CREATE TABLE IF NOT EXISTS live_activities (
                id TEXT PRIMARY KEY, conversation_id TEXT NOT NULL,
                token TEXT NOT NULL, environment TEXT NOT NULL, expires_at INTEGER NOT NULL
            );",
        ).expect("Failed to create the Live Activity registry");
    }
    if target_version >= 47 && !column_exists(&conn, "job_runs", "attempt_effort").expect("Failed to inspect job runs") {
        conn.execute_batch("ALTER TABLE job_runs ADD COLUMN attempt_effort TEXT;")
            .expect("Failed to add research effort");
    }
    if target_version >= 49 && !column_exists(&conn, "job_runs", "handoff_result").expect("Failed to inspect job runs") {
        conn.execute_batch("ALTER TABLE job_runs ADD COLUMN handoff_result TEXT;")
            .expect("Failed to add guarded handoff results");
    }
    if target_version >= 49 && !column_exists(&conn, "job_runs", "handoff_result_token").expect("Failed to inspect job runs") {
        conn.execute_batch("ALTER TABLE job_runs ADD COLUMN handoff_result_token TEXT;")
            .expect("Failed to add guarded handoff result credentials");
    }
    if target_version >= 48 {
        conn.execute_batch(
            "CREATE TABLE IF NOT EXISTS sentry_merge_requests (
                run_id TEXT PRIMARY KEY REFERENCES job_runs(id) ON DELETE CASCADE,
                sha TEXT NOT NULL, tests TEXT NOT NULL,
                state TEXT NOT NULL CHECK(state IN ('queued', 'opened', 'failed')),
                message TEXT NOT NULL DEFAULT ''
            );",
        ).expect("Failed to create the Sentry merge request queue");
    }
    if target_version >= 50 {
        create_watch_investigation_history(&conn).expect("Failed to create scrape investigation history");
    }
    if target_version >= 53 {
        create_chains(&conn).expect("Failed to create the chained steps");
    }
    if target_version >= 51 {
        conn.execute_batch(
            "CREATE TABLE IF NOT EXISTS handoff_result_pushes (
                run_id TEXT PRIMARY KEY REFERENCES job_runs(id) ON DELETE CASCADE,
                created_at INTEGER NOT NULL,
                expires_at INTEGER NOT NULL,
                targets_selected INTEGER NOT NULL DEFAULT 0
            );
            CREATE TABLE IF NOT EXISTS handoff_result_push_deliveries (
                run_id TEXT NOT NULL REFERENCES handoff_result_pushes(run_id) ON DELETE CASCADE,
                device_token TEXT NOT NULL REFERENCES push_devices(token) ON DELETE CASCADE,
                next_attempt_at INTEGER NOT NULL,
                finished_at INTEGER,
                PRIMARY KEY (run_id, device_token)
            );
            CREATE INDEX IF NOT EXISTS handoff_result_push_deliveries_due
                ON handoff_result_push_deliveries(next_attempt_at) WHERE finished_at IS NULL;
            CREATE INDEX IF NOT EXISTS handoff_result_push_deliveries_device
                ON handoff_result_push_deliveries(device_token);"
        ).expect("Failed to create guarded result notification queue");
    }
    if version <= target_version {
        conn.pragma_update(None, "user_version", target_version)
            .expect("Failed to record the schema version");
    } else {
        println!("Database schema v{version} is newer than this binary (v{target_version}); leaving it as is");
    }

    pool
}

/// v53: a todo's chained steps, and the mark of the hidden job whose runs start them.
fn create_chains(conn: &Connection) -> rusqlite::Result<()> {
    if !column_exists(conn, "jobs", "steps_project_id")? {
        conn.execute_batch("ALTER TABLE jobs ADD COLUMN steps_project_id TEXT;")?;
    }
    conn.execute_batch(
        "CREATE TABLE IF NOT EXISTS chains (
            id          TEXT PRIMARY KEY,
            todo_id     TEXT NOT NULL UNIQUE REFERENCES todos(id) ON DELETE CASCADE,
            computer_id TEXT NOT NULL REFERENCES computers(id) ON DELETE CASCADE,
            state       TEXT NOT NULL DEFAULT 'draft' CHECK(state IN ('draft','running','done','cancelled')),
            cwd         TEXT,
            branch      TEXT,
            finished_at TEXT,
            created_at  TEXT NOT NULL DEFAULT (datetime('now')),
            updated_at  TEXT NOT NULL DEFAULT (datetime('now'))
        );
        CREATE TABLE IF NOT EXISTS chain_steps (
            id              TEXT PRIMARY KEY,
            chain_id        TEXT NOT NULL REFERENCES chains(id) ON DELETE CASCADE,
            position        INTEGER NOT NULL,
            tool            TEXT NOT NULL,
            model           TEXT,
            effort          TEXT,
            prompt          TEXT NOT NULL,
            state           TEXT NOT NULL DEFAULT 'pending'
                            CHECK(state IN ('pending','queued','running','blocked','stopped','failed','done','skipped')),
            note            TEXT,
            reason          TEXT,
            run_id          TEXT,
            conversation_id TEXT REFERENCES conversations(id) ON DELETE SET NULL,
            parked_turn_ns  INTEGER,
            attempts        INTEGER NOT NULL DEFAULT 0,
            started_at      TEXT,
            finished_at     TEXT
        );
        CREATE INDEX IF NOT EXISTS chain_steps_chain ON chain_steps(chain_id, position);
        CREATE INDEX IF NOT EXISTS chain_steps_run ON chain_steps(run_id);",
    )
}

fn create_watch_investigation_history(conn: &Connection) -> rusqlite::Result<()> {
    // Capture the last saved evidence in the same transaction that detaches an investigation.
    conn.execute_batch(
        "CREATE TABLE IF NOT EXISTS watch_investigation_history (
            issue_id TEXT NOT NULL, run_id TEXT NOT NULL, title TEXT NOT NULL,
            evidence TEXT NOT NULL, summary TEXT NOT NULL, updated_at TEXT NOT NULL,
            PRIMARY KEY (issue_id, run_id)
        );
        CREATE INDEX IF NOT EXISTS watch_investigation_history_run ON watch_investigation_history(run_id);
        CREATE TRIGGER IF NOT EXISTS archive_scrape_investigation
        BEFORE UPDATE OF taken_run_id ON watch_issues
        WHEN OLD.watcher = 'scrape-health' AND OLD.taken_run_id IS NOT NULL
             AND NEW.taken_run_id IS NOT OLD.taken_run_id AND length(trim(OLD.outcome_note)) > 0
        BEGIN
            INSERT INTO watch_investigation_history (issue_id, run_id, title, evidence, summary, updated_at)
            VALUES (OLD.id, OLD.taken_run_id, OLD.title, OLD.key || char(10) || OLD.details, OLD.outcome_note, OLD.updated_at)
            ON CONFLICT(issue_id, run_id) DO UPDATE SET title = excluded.title, evidence = excluded.evidence,
                summary = excluded.summary, updated_at = excluded.updated_at;
        END;"
    )
}

/// Extend the provider checks while preserving existing rows, indexes, and foreign keys.
fn migrate_antigravity_tools(conn: &Connection, db_path: &str, version: i64) -> rusqlite::Result<()> {
    let old = "('claude','codex','cursor')";
    let mut tables = Vec::new();
    for name in ["conversations", "sessions"] {
        let ddl = table_sql(conn, name)?.ok_or(rusqlite::Error::InvalidQuery)?;
        if ddl.contains(old) {
            tables.push((name, ddl.replace(old, TOOLS_SQL)));
        }
    }
    if tables.is_empty() {
        return Ok(());
    }
    if version >= 41 {
        backup_before_migration(conn, db_path, 43)?;
    }
    conn.execute_batch("PRAGMA foreign_keys=OFF; PRAGMA legacy_alter_table=ON;")?;
    let result = (|| -> rusqlite::Result<()> {
        let tx = conn.unchecked_transaction()?;
        for (name, ddl) in tables {
            let objects = {
                let mut stmt = tx.prepare(
                    "SELECT sql FROM sqlite_master WHERE tbl_name = ?1
                     AND type IN ('index','trigger') AND sql IS NOT NULL ORDER BY type",
                )?;
                let rows = stmt.query_map([name], |row| row.get::<_, String>(0))?;
                rows.collect::<rusqlite::Result<Vec<_>>>()?
            };
            tx.execute_batch(&format!(
                "ALTER TABLE {name} RENAME TO {name}_v42; {ddl};
                 INSERT INTO {name} SELECT * FROM {name}_v42; DROP TABLE {name}_v42;"
            ))?;
            for sql in objects {
                tx.execute_batch(&sql)?;
            }
        }
        tx.commit()
    })();
    conn.execute_batch("PRAGMA legacy_alter_table=OFF; PRAGMA foreign_keys=ON;")?;
    result
}

/// Keep projects, todos, and all their relationships while dropping the section model.
fn migrate_remove_sections(conn: &Connection, db_path: &str, version: i64) -> rusqlite::Result<()> {
    if version == 40 {
        backup_before_migration(conn, db_path, 41)?;
    }
    let ddl = table_sql(conn, "projects")?.ok_or(rusqlite::Error::InvalidQuery)?;
    let (_, definition) = ddl.split_once('(').ok_or(rusqlite::Error::InvalidQuery)?;
    let columns = {
        let mut stmt = conn.prepare("SELECT name FROM pragma_table_info('projects') WHERE name <> 'section' ORDER BY cid")?;
        let rows = stmt.query_map([], |row| row.get::<_, String>(0))?;
        rows.collect::<rusqlite::Result<Vec<_>>>()?.join(", ")
    };
    let definition = definition.lines()
        .filter(|line| !line.trim_start().starts_with("section "))
        .collect::<Vec<_>>().join("\n");
    let (before_unique, after_unique) = definition.split_once("UNIQUE(section, folder, computer_id)")
        .ok_or(rusqlite::Error::InvalidQuery)?;
    let definition = format!("{}{}", before_unique.trim_end().trim_end_matches(','), after_unique);
    conn.execute_batch("PRAGMA foreign_keys=OFF; PRAGMA legacy_alter_table=ON;")?;
    let result = (|| -> rusqlite::Result<()> {
        let tx = conn.unchecked_transaction()?;
        tx.execute_batch(&format!(
            "UPDATE projects SET computer_id = (SELECT computer_id FROM section_computers WHERE section = projects.section)
                 WHERE computer_id IS NULL;
             DROP VIEW project_computers;
             CREATE TABLE projects_new ({definition};
             INSERT INTO projects_new ({columns}) SELECT {columns} FROM projects;
             DROP TABLE projects;
             ALTER TABLE projects_new RENAME TO projects;
             ALTER TABLE todos DROP COLUMN section;
             DROP TABLE section_computers;
             CREATE INDEX projects_computer ON projects(computer_id);
             CREATE VIEW project_computers AS SELECT id AS project_id, computer_id FROM projects;"
        ))?;
        if tx.prepare("PRAGMA foreign_key_check")?.exists([])? {
            return Err(rusqlite::Error::InvalidQuery);
        }
        tx.commit()
    })();
    conn.execute_batch("PRAGMA legacy_alter_table=OFF; PRAGMA foreign_keys=ON;")?;
    result
}

/// Retire the old mute table and preserve the default computer for the assistant.
fn migrate_retired_section_settings(conn: &Connection, db_path: &str, version: i64) -> rusqlite::Result<()> {
    if column_exists(conn, "today_settings", "assistant_computer_id")? {
        return Ok(());
    }
    if version == 39 {
        backup_before_migration(conn, db_path, 40)?;
    }
    let tx = conn.unchecked_transaction()?;
    tx.execute_batch(
        "ALTER TABLE today_settings ADD COLUMN assistant_computer_id TEXT REFERENCES computers(id) ON DELETE SET NULL;
         INSERT INTO today_settings (id, assistant_computer_id)
             SELECT 1, computer_id FROM section_computers WHERE section = 'P'
             ON CONFLICT(id) DO UPDATE SET assistant_computer_id = excluded.assistant_computer_id;
         DROP TABLE IF EXISTS push_muted_sections;",
    )?;
    tx.commit()
}

/// Carry section mutes over to their existing projects and to any projectless todos.
fn migrate_project_mutes(conn: &Connection, db_path: &str, version: i64) -> rusqlite::Result<()> {
    if table_sql(conn, "push_muted_projects")?.is_some() {
        return Ok(());
    }
    if version == 38 {
        backup_before_migration(conn, db_path, 39)?;
    }
    let tx = conn.unchecked_transaction()?;
    tx.execute_batch(
        "CREATE TABLE push_muted_projects (
             project_id TEXT PRIMARY KEY REFERENCES projects(id) ON DELETE CASCADE
         );
         INSERT INTO push_muted_projects (project_id)
             SELECT p.id FROM projects p JOIN push_muted_sections m ON m.section = p.section;
         INSERT OR IGNORE INTO push_muted_todos (todo_id)
             SELECT t.id FROM todos t JOIN push_muted_sections m ON m.section = t.section
             WHERE t.project_id IS NULL;",
    )?;
    tx.commit()
}

/// Preserve the computer selected by each legacy section when upgrading.
fn migrate_project_computers(conn: &Connection, db_path: &str, version: i64) -> rusqlite::Result<()> {
    if !column_exists(conn, "projects", "computer_id")? {
        if version == 36 {
            backup_before_migration(conn, db_path, 37)?;
        }
        let tx = conn.unchecked_transaction()?;
        tx.execute_batch(
            "ALTER TABLE projects ADD COLUMN computer_id TEXT REFERENCES computers(id) ON DELETE RESTRICT;
             UPDATE projects SET computer_id = (
                 SELECT computer_id FROM section_computers WHERE section = projects.section
             );",
        )?;
        tx.commit()?;
    }
    let ddl = table_sql(conn, "projects")?.ok_or(rusqlite::Error::InvalidQuery)?;
    if let Some((_, columns)) = ddl.split_once('(') {
        if columns.contains("UNIQUE(section, folder)") {
            if version == 37 {
                backup_before_migration(conn, db_path, 38)?;
            }
            conn.execute_batch("PRAGMA foreign_keys=OFF;")?;
            let rebuild = (|| -> rusqlite::Result<()> {
                let tx = conn.unchecked_transaction()?;
                let columns = columns.replace("UNIQUE(section, folder)", "UNIQUE(section, folder, computer_id)");
                tx.execute_batch(&format!(
                    "DROP VIEW IF EXISTS project_computers;
                     CREATE TABLE projects_new ({columns};
                     INSERT INTO projects_new SELECT * FROM projects;
                     DROP TABLE projects;
                     ALTER TABLE projects_new RENAME TO projects;"
                ))?;
                tx.commit()
            })();
            conn.execute_batch("PRAGMA foreign_keys=ON;")?;
            rebuild?;
        }
    }
    conn.execute_batch(
        "CREATE INDEX IF NOT EXISTS projects_computer ON projects(computer_id);
         CREATE VIEW IF NOT EXISTS project_computers AS
         SELECT p.id AS project_id, COALESCE(p.computer_id, sc.computer_id) AS computer_id
         FROM projects p LEFT JOIN section_computers sc ON sc.section = p.section;",
    )
}

/// Tools whose conversations can be stored. New conversations started from a todo are
/// Claude-only; the others can only be linked (see conversations.rs).
pub const TOOLS_SQL: &str = "('claude','codex','cursor','antigravity')";

fn section_computers_ddl(table: &str) -> String {
    format!(
        "CREATE TABLE IF NOT EXISTS {table} (
            section     TEXT PRIMARY KEY CHECK(section IN ('Sp','I','Si','P')),
            computer_id TEXT NOT NULL REFERENCES computers(id) ON DELETE RESTRICT
        )"
    )
}

/// v2 shape, kept only so the v1 → v2 rebuild still copies cwd and tool for v5 to retire.
fn section_computers_v2_ddl(table: &str) -> String {
    format!(
        "CREATE TABLE {table} (
            section     TEXT PRIMARY KEY CHECK(section IN ('Sp','I','Si','P')),
            computer_id TEXT NOT NULL REFERENCES computers(id) ON DELETE RESTRICT,
            cwd         TEXT NOT NULL,
            tool        TEXT NOT NULL DEFAULT 'claude' CHECK(tool IN {TOOLS_SQL})
        )"
    )
}

/// The conversation table before v6: one row per todo, no `id` or `label`.
/// v1→v2 and the v5 session-id rebuild insert into this shape. v6 is `conversations_ddl`.
fn conversations_pre_v6_ddl(table: &str) -> String {
    format!(
        "CREATE TABLE {table} (
            todo_id           TEXT PRIMARY KEY REFERENCES todos(id) ON DELETE CASCADE,
            computer_id       TEXT NOT NULL REFERENCES computers(id) ON DELETE RESTRICT,
            cwd               TEXT NOT NULL,
            tool              TEXT NOT NULL CHECK(tool IN {TOOLS_SQL}),
            tmux_name         TEXT NOT NULL UNIQUE,
            session_id        TEXT,
            status            TEXT NOT NULL DEFAULT 'unknown'
                              CHECK(status IN ('busy','waiting','idle','unknown','closed')),
            status_message    TEXT,
            status_updated_at TEXT,
            created_at        TEXT NOT NULL DEFAULT (datetime('now'))
        )"
    )
}

fn conversations_ddl(table: &str) -> String {
    format!(
        "CREATE TABLE IF NOT EXISTS {table} (
            id                TEXT PRIMARY KEY NOT NULL DEFAULT (lower(hex(randomblob(16)))),
            todo_id           TEXT NOT NULL REFERENCES todos(id) ON DELETE CASCADE,
            computer_id       TEXT NOT NULL REFERENCES computers(id) ON DELETE RESTRICT,
            cwd               TEXT NOT NULL,
            tool              TEXT NOT NULL CHECK(tool IN {TOOLS_SQL}),
            tmux_name         TEXT NOT NULL UNIQUE,
            session_id        TEXT,
            status            TEXT NOT NULL DEFAULT 'unknown'
                              CHECK(status IN ('busy','waiting','idle','unknown','closed')),
            status_message    TEXT,
            status_updated_at TEXT,
            created_at        TEXT NOT NULL DEFAULT (datetime('now')),
            label             TEXT,
            mcp_servers       TEXT,
            status_revision   INTEGER NOT NULL DEFAULT 0,
            reviewed          INTEGER NOT NULL DEFAULT 0,
            status_event_ns   INTEGER,
            status_turn_ns    INTEGER,
            paused_kind       TEXT,
            paused_until      TEXT,
            resume_on_reset   INTEGER NOT NULL DEFAULT 0,
            resume_off_reason TEXT,
            resume_attempts   TEXT,
            resume_last_at    TEXT,
            resume_at         TEXT,
            resume_offer      INTEGER NOT NULL DEFAULT 0,
            resume_token      TEXT,
            resume_lease_until TEXT,
            pending_approval  TEXT
        )"
    )
}

pub(crate) fn projects_ddl() -> &'static str {
        "CREATE TABLE IF NOT EXISTS projects (
        id             TEXT PRIMARY KEY,
        name           TEXT NOT NULL,
        section        TEXT NOT NULL CHECK(section IN ('Sp','I','Si','P')),
        folder         TEXT NOT NULL,
        repo_url       TEXT,
        digest_enabled INTEGER NOT NULL DEFAULT 1,
        created_at     TEXT NOT NULL DEFAULT (datetime('now')),
        updated_at     TEXT NOT NULL DEFAULT (datetime('now')),
        mcp_default    TEXT,
        UNIQUE(section, folder)
    )"
}

/// A Claude/Codex conversation known from a computer's transcripts (linked to a todo or not).
pub(crate) fn sessions_ddl() -> String {
    format!(
        "CREATE TABLE IF NOT EXISTS sessions (
            tool                  TEXT NOT NULL CHECK(tool IN {TOOLS_SQL}),
            session_id            TEXT NOT NULL,
            computer_id           TEXT NOT NULL REFERENCES computers(id) ON DELETE CASCADE,
            cwd                   TEXT NOT NULL,
            title                 TEXT,
            repo_root             TEXT,
            repo_url              TEXT,
            project_id            TEXT REFERENCES projects(id) ON DELETE SET NULL,
            project_override      INTEGER NOT NULL DEFAULT 0,
            prompts               INTEGER NOT NULL DEFAULT 0,
            assistant_turns       INTEGER NOT NULL DEFAULT 0,
            input_tokens          INTEGER,
            output_tokens         INTEGER,
            cache_read_tokens     INTEGER,
            cache_creation_tokens INTEGER,
            active_seconds        INTEGER NOT NULL DEFAULT 0,
            first_activity        TEXT,
            last_activity         TEXT,
            files_touched         TEXT NOT NULL DEFAULT '[]',
            models                TEXT NOT NULL DEFAULT '[]',
            stats_updated_at      TEXT,
            created_at            TEXT NOT NULL DEFAULT (datetime('now')),
            PRIMARY KEY (tool, session_id)
        )"
    )
}

pub(crate) fn session_days_ddl() -> &'static str {
    "CREATE TABLE IF NOT EXISTS session_days (
        tool                  TEXT NOT NULL,
        session_id            TEXT NOT NULL,
        day                   TEXT NOT NULL,
        prompts               INTEGER NOT NULL DEFAULT 0,
        assistant_turns       INTEGER NOT NULL DEFAULT 0,
        input_tokens          INTEGER,
        output_tokens         INTEGER,
        cache_read_tokens     INTEGER,
        cache_creation_tokens INTEGER,
        active_seconds        INTEGER NOT NULL DEFAULT 0,
        files_touched         INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY (tool, session_id, day),
        FOREIGN KEY (tool, session_id) REFERENCES sessions(tool, session_id) ON DELETE CASCADE
    )"
}

pub(crate) fn memories_ddl() -> &'static str {
    memories_ddl_named("memories")
}

/// The memories table under any name (the v12 step builds `memories_new` and renames it).
fn memories_ddl_named(table: &str) -> &'static str {
    match table {
        "memories_new" => MEMORIES_NEW_DDL,
        _ => MEMORIES_DDL,
    }
}

const MEMORIES_DDL: &str = "CREATE TABLE IF NOT EXISTS memories (
        id          TEXT PRIMARY KEY,
        project_id  TEXT REFERENCES projects(id) ON DELETE SET NULL,
        todo_id     TEXT REFERENCES todos(id) ON DELETE SET NULL,
        computer_id TEXT REFERENCES computers(id) ON DELETE SET NULL,
        tool        TEXT,
        session_id  TEXT,
        kind        TEXT NOT NULL CHECK(kind IN ('decision','gotcha','open_thread','done','files_changed')),
        text        TEXT NOT NULL,
        text_key    TEXT NOT NULL,
        files       TEXT NOT NULL DEFAULT '[]',
        confidence  REAL,
        source      TEXT NOT NULL DEFAULT 'extracted' CHECK(source IN ('extracted','manual','claude-memory','agent')),
        pinned      INTEGER NOT NULL DEFAULT 0,
        archived    INTEGER NOT NULL DEFAULT 0,
        created_at  TEXT NOT NULL DEFAULT (datetime('now')),
        updated_at  TEXT NOT NULL DEFAULT (datetime('now')),
        pending     INTEGER NOT NULL DEFAULT 0,
        use_count   INTEGER NOT NULL DEFAULT 0,
        last_used_at TEXT,
        aged_from   TEXT NOT NULL DEFAULT (date('now')),
        archived_reason TEXT CHECK(archived_reason IN ('unused','duplicate','superseded','retired','user')),
        source_key  TEXT
    )";

/// Same columns as `MEMORIES_DDL`, for the v12 rebuild.
const MEMORIES_NEW_DDL: &str = "CREATE TABLE memories_new (
        id          TEXT PRIMARY KEY,
        project_id  TEXT REFERENCES projects(id) ON DELETE SET NULL,
        todo_id     TEXT REFERENCES todos(id) ON DELETE SET NULL,
        computer_id TEXT REFERENCES computers(id) ON DELETE SET NULL,
        tool        TEXT,
        session_id  TEXT,
        kind        TEXT NOT NULL CHECK(kind IN ('decision','gotcha','open_thread','done','files_changed')),
        text        TEXT NOT NULL,
        text_key    TEXT NOT NULL,
        files       TEXT NOT NULL DEFAULT '[]',
        confidence  REAL,
        source      TEXT NOT NULL DEFAULT 'extracted' CHECK(source IN ('extracted','manual','claude-memory','agent')),
        pinned      INTEGER NOT NULL DEFAULT 0,
        archived    INTEGER NOT NULL DEFAULT 0,
        created_at  TEXT NOT NULL DEFAULT (datetime('now')),
        updated_at  TEXT NOT NULL DEFAULT (datetime('now')),
        pending     INTEGER NOT NULL DEFAULT 0,
        use_count   INTEGER NOT NULL DEFAULT 0,
        last_used_at TEXT,
        aged_from   TEXT NOT NULL DEFAULT (date('now')),
        archived_reason TEXT CHECK(archived_reason IN ('unused','duplicate','superseded','retired','user')),
        source_key  TEXT
    )";

/// v12 memory objects: active days, the import key index and the full-text index with
/// its triggers. Only adds, so it is safe to run on every start.
const V12_OBJECTS: &str = "
    CREATE TABLE IF NOT EXISTS memory_active_days (
        scope TEXT NOT NULL,
        day   TEXT NOT NULL,
        PRIMARY KEY (scope, day)
    );
    CREATE UNIQUE INDEX IF NOT EXISTS memories_source_key ON memories(computer_id, source_key)
        WHERE source_key IS NOT NULL;
    CREATE VIRTUAL TABLE IF NOT EXISTS memories_fts USING fts5(text, content='memories', content_rowid='rowid');
    CREATE TRIGGER IF NOT EXISTS memories_fts_ai AFTER INSERT ON memories BEGIN
        INSERT INTO memories_fts(rowid, text) VALUES (new.rowid, new.text);
    END;
    CREATE TRIGGER IF NOT EXISTS memories_fts_ad AFTER DELETE ON memories BEGIN
        INSERT INTO memories_fts(memories_fts, rowid, text) VALUES ('delete', old.rowid, old.text);
    END;
    CREATE TRIGGER IF NOT EXISTS memories_fts_au AFTER UPDATE OF text ON memories BEGIN
        INSERT INTO memories_fts(memories_fts, rowid, text) VALUES ('delete', old.rowid, old.text);
        INSERT INTO memories_fts(rowid, text) VALUES (new.rowid, new.text);
    END;";

fn create_v12_objects(conn: &Connection) -> rusqlite::Result<()> {
    conn.execute_batch(V12_OBJECTS)
}

/// v13: scheduler jobs, their runs, the global limit-guard settings and the scheduled
/// marker on todos. Only adds, so it is safe to run on every start.
const V13_OBJECTS: &str = "
    CREATE TABLE IF NOT EXISTS jobs (
        id               TEXT PRIMARY KEY,
        name             TEXT NOT NULL,
        enabled          INTEGER NOT NULL DEFAULT 1,
        trigger          TEXT NOT NULL,
        action           TEXT NOT NULL,
        max_runs_per_day INTEGER NOT NULL DEFAULT 4,
        last_slot_at     TEXT,
        created_at       TEXT NOT NULL DEFAULT (datetime('now')),
        updated_at       TEXT NOT NULL DEFAULT (datetime('now'))
    );
    CREATE TABLE IF NOT EXISTS job_runs (
        id             TEXT PRIMARY KEY,
        job_id         TEXT NOT NULL REFERENCES jobs(id) ON DELETE CASCADE,
        due_at         TEXT NOT NULL,
        state          TEXT NOT NULL CHECK(state IN ('due','waiting','running','done','failed','skipped','missed')),
        computer_id    TEXT,
        todo_id        TEXT REFERENCES todos(id) ON DELETE SET NULL,
        tool           TEXT,
        limit_mode     TEXT,
        waiting_reason TEXT,
        result         TEXT,
        started_at     TEXT,
        created_at     TEXT NOT NULL DEFAULT (datetime('now')),
        updated_at     TEXT NOT NULL DEFAULT (datetime('now'))
    );
    CREATE INDEX IF NOT EXISTS job_runs_job ON job_runs(job_id, due_at);
    CREATE INDEX IF NOT EXISTS job_runs_state ON job_runs(state);
    CREATE TABLE IF NOT EXISTS scheduler_settings (
        id            INTEGER PRIMARY KEY CHECK(id = 1),
        five_hour     INTEGER NOT NULL DEFAULT 60,
        weekly        INTEGER NOT NULL DEFAULT 80,
        pause_waiting INTEGER NOT NULL DEFAULT 0
    );
    INSERT OR IGNORE INTO scheduler_settings (id) VALUES (1);";

/// v14: ideas per project and a note on runs. Only adds, so it is safe on every start.
const V14_OBJECTS: &str = "
    CREATE TABLE IF NOT EXISTS ideas (
        id         TEXT PRIMARY KEY,
        project_id TEXT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
        title      TEXT NOT NULL,
        notes      TEXT NOT NULL DEFAULT '',
        status     TEXT NOT NULL DEFAULT 'new' CHECK(status IN ('new','researching','researched','dropped')),
        starred    INTEGER NOT NULL DEFAULT 0,
        pending    INTEGER NOT NULL DEFAULT 0,
        findings   TEXT,
        todo_id    TEXT REFERENCES todos(id) ON DELETE SET NULL,
        run_id     TEXT,
        source     TEXT NOT NULL DEFAULT 'manual' CHECK(source IN ('manual','agent')),
        created_at TEXT NOT NULL DEFAULT (datetime('now')),
        updated_at TEXT NOT NULL DEFAULT (datetime('now'))
    );
    CREATE INDEX IF NOT EXISTS ideas_project ON ideas(project_id, status);";

fn create_v14_objects(conn: &Connection) -> rusqlite::Result<()> {
    conn.execute_batch(V14_OBJECTS)?;
    if table_sql(conn, "job_runs")?.is_some() && !column_exists(conn, "job_runs", "note")? {
        conn.execute_batch("ALTER TABLE job_runs ADD COLUMN note TEXT;")?;
    }
    Ok(())
}

/// v15: watcher problems and the once-a-day "overwhelmed" marker. Only adds.
const V15_OBJECTS: &str = "
    CREATE TABLE IF NOT EXISTS watch_issues (
        id                   TEXT PRIMARY KEY,
        watcher              TEXT NOT NULL,
        key                  TEXT NOT NULL,
        job_id               TEXT REFERENCES jobs(id) ON DELETE SET NULL,
        project_id           TEXT NOT NULL,
        title                TEXT NOT NULL,
        details              TEXT NOT NULL DEFAULT '',
        url                  TEXT NOT NULL DEFAULT '',
        folder               TEXT,
        state                TEXT NOT NULL DEFAULT 'open' CHECK(state IN ('open','resolving','cleared')),
        taken_run_id         TEXT,
        takes                INTEGER NOT NULL DEFAULT 0,
        outcome              TEXT CHECK(outcome IS NULL OR outcome IN ('fixed','needs_you','cant_fix')),
        outcome_note         TEXT,
        resolve_error        TEXT,
        resolve_requested_at TEXT,
        resolved_at          TEXT,
        first_seen           TEXT NOT NULL DEFAULT (datetime('now')),
        last_seen            TEXT NOT NULL DEFAULT (datetime('now')),
        cleared_at           TEXT,
        updated_at           TEXT NOT NULL DEFAULT (datetime('now')),
        UNIQUE(watcher, key)
    );
    CREATE INDEX IF NOT EXISTS watch_issues_state ON watch_issues(watcher, state);
    CREATE TABLE IF NOT EXISTS watch_alerts (
        job_id TEXT NOT NULL,
        day    TEXT NOT NULL,
        PRIMARY KEY (job_id, day)
    );";

/// v17: reminders, people and their pushes, today settings, a run's chosen tool. Only adds.
const V17_OBJECTS: &str = "
    CREATE TABLE IF NOT EXISTS reminders (
        id           TEXT PRIMARY KEY,
        title        TEXT NOT NULL,
        notes        TEXT NOT NULL DEFAULT '',
        local_at     TEXT NOT NULL,
        anchor_day   INTEGER NOT NULL,
        anchor_month INTEGER NOT NULL,
        next_at      TEXT NOT NULL,
        repeat       TEXT NOT NULL DEFAULT 'none' CHECK(repeat IN ('none','daily','weekdays','weekly','monthly','yearly')),
        state        TEXT NOT NULL DEFAULT 'upcoming' CHECK(state IN ('upcoming','due','done')),
        pushed_at    TEXT,
        source       TEXT NOT NULL DEFAULT 'manual' CHECK(source IN ('manual','agent')),
        created_at   TEXT NOT NULL DEFAULT (datetime('now')),
        updated_at   TEXT NOT NULL DEFAULT (datetime('now'))
    );
    CREATE INDEX IF NOT EXISTS reminders_next ON reminders(state, next_at);
    CREATE TABLE IF NOT EXISTS people (
        id         TEXT PRIMARY KEY,
        name       TEXT NOT NULL,
        kind       TEXT NOT NULL DEFAULT 'birthday' CHECK(kind IN ('birthday','anniversary','other')),
        month      INTEGER NOT NULL,
        day        INTEGER NOT NULL,
        year       INTEGER,
        notes      TEXT NOT NULL DEFAULT '',
        source     TEXT NOT NULL DEFAULT 'manual' CHECK(source IN ('manual','agent')),
        created_at TEXT NOT NULL DEFAULT (datetime('now')),
        updated_at TEXT NOT NULL DEFAULT (datetime('now'))
    );
    CREATE TABLE IF NOT EXISTS people_pushes (
        person_id TEXT NOT NULL REFERENCES people(id) ON DELETE CASCADE,
        date      TEXT NOT NULL,
        kind      TEXT NOT NULL CHECK(kind IN ('eve','day')),
        sent_at   TEXT NOT NULL DEFAULT (datetime('now')),
        PRIMARY KEY (person_id, date, kind)
    );
    CREATE TABLE IF NOT EXISTS today_settings (
        id               INTEGER PRIMARY KEY CHECK(id = 1),
        briefing_enabled INTEGER NOT NULL DEFAULT 1,
        briefing_time    TEXT NOT NULL DEFAULT '08:00',
        assistant_model  TEXT NOT NULL DEFAULT 'auto' CHECK(assistant_model IN ('auto','claude','codex')),
        claude_model     TEXT NOT NULL DEFAULT 'haiku',
        codex_model      TEXT NOT NULL DEFAULT 'gpt-6.1-terra',
        last_briefing_on TEXT,
        last_briefing_at TEXT
    );
    INSERT OR IGNORE INTO today_settings (id) VALUES (1);";

/// v18: the job plugins each computer reported. Only adds.
/// v19: daily updates per project: the per-conversation summaries each Mac writes, which
/// computers reported which day, and the project updates written from them.
const V19_OBJECTS: &str = "
    CREATE TABLE IF NOT EXISTS update_summaries (
        id          TEXT PRIMARY KEY,
        project_id  TEXT NOT NULL,
        day         TEXT NOT NULL,
        computer_id TEXT NOT NULL,
        tool        TEXT NOT NULL,
        session_id  TEXT NOT NULL,
        todo_id     TEXT,
        title       TEXT NOT NULL DEFAULT '',
        summary     TEXT NOT NULL,
        jira_keys   TEXT NOT NULL DEFAULT '[]',
        model       TEXT NOT NULL DEFAULT '',
        seq         INTEGER NOT NULL DEFAULT 0,
        created_at  TEXT NOT NULL DEFAULT (datetime('now')),
        UNIQUE (project_id, day, tool, session_id)
    );
    CREATE INDEX IF NOT EXISTS update_summaries_project_day ON update_summaries(project_id, day);
    CREATE TABLE IF NOT EXISTS update_reports (
        computer_id TEXT NOT NULL,
        day         TEXT NOT NULL,
        reported_at TEXT NOT NULL DEFAULT (datetime('now')),
        PRIMARY KEY (computer_id, day)
    );
    CREATE TABLE IF NOT EXISTS project_updates (
        project_id        TEXT NOT NULL,
        day               TEXT NOT NULL,
        text              TEXT NOT NULL,
        commits           INTEGER NOT NULL DEFAULT 0,
        waiting_on        TEXT NOT NULL DEFAULT '[]',
        written_at        TEXT NOT NULL DEFAULT (datetime('now')),
        rewrite_requested INTEGER NOT NULL DEFAULT 0,
        stale             INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY (project_id, day)
    );
    CREATE INDEX IF NOT EXISTS project_updates_day ON project_updates(day);
";

const V21_OBJECTS: &str = "
    CREATE TABLE IF NOT EXISTS weekly_job_tallies (
        week                  TEXT NOT NULL,
        job_id                TEXT NOT NULL,
        job_name              TEXT NOT NULL DEFAULT '',
        project_name          TEXT NOT NULL DEFAULT '',
        is_watch              INTEGER NOT NULL DEFAULT 0,
        runs                  INTEGER NOT NULL DEFAULT 0,
        done                  INTEGER NOT NULL DEFAULT 0,
        failed                INTEGER NOT NULL DEFAULT 0,
        skipped               INTEGER NOT NULL DEFAULT 0,
        checks                INTEGER NOT NULL DEFAULT 0,
        findings              INTEGER NOT NULL DEFAULT 0,
        todos_created         INTEGER NOT NULL DEFAULT 0,
        conversations_started INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY (week, job_id)
    );
    CREATE TABLE IF NOT EXISTS weekly_jobs (
        week     TEXT PRIMARY KEY,
        snapshot TEXT NOT NULL,
        taken_at TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS weekly_recaps (
        week              TEXT NOT NULL,
        project_id        TEXT NOT NULL,
        project_name      TEXT NOT NULL DEFAULT '',
        headline          TEXT NOT NULL DEFAULT '',
        wins              TEXT NOT NULL DEFAULT '',
        failed            INTEGER NOT NULL DEFAULT 0,
        days              TEXT NOT NULL DEFAULT '[]',
        commits           INTEGER NOT NULL DEFAULT 0,
        conversations     INTEGER NOT NULL DEFAULT 0,
        days_with_work    INTEGER NOT NULL DEFAULT 0,
        written_at        TEXT NOT NULL,
        rewrite_requested INTEGER NOT NULL DEFAULT 0,
        stale             INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY (week, project_id)
    );
";

/// v21: weekly recap tables, and `job_runs.tallied` so each settled run is counted once.
/// Runs already settled before the column existed count as tallied, except those due in the
/// current week, which the tally job counts, so the current week starts complete.
fn create_v21_objects(conn: &Connection) -> rusqlite::Result<()> {
    conn.execute_batch(V21_OBJECTS)?;
    if table_sql(conn, "job_runs")?.is_some() && !column_exists(conn, "job_runs", "tallied")? {
        conn.execute_batch("ALTER TABLE job_runs ADD COLUMN tallied INTEGER NOT NULL DEFAULT 0;")?;
        let week = crate::weekly::week_of_time(chrono::Utc::now());
        if let Some((start, _)) = crate::updates::day_window(&week) {
            conn.execute(
                "UPDATE job_runs SET tallied = 1
                 WHERE state IN ('done','failed','skipped','missed') AND due_at < ?1",
                params![crate::scheduler::sql_time(start)],
            )?;
        }
    }
    Ok(())
}

/// The v27 conversation columns: resume after a usage limit resets.
const V27_COLUMNS: &[(&str, &str)] = &[
    ("resume_on_reset", "INTEGER NOT NULL DEFAULT 0"),
    ("resume_off_reason", "TEXT"),
    ("resume_attempts", "TEXT"),
    ("resume_last_at", "TEXT"),
    ("resume_at", "TEXT"),
    ("resume_offer", "INTEGER NOT NULL DEFAULT 0"),
    ("resume_token", "TEXT"),
    ("resume_lease_until", "TEXT"),
];

/// v27: resume after a usage limit: the per-conversation toggle, the attempt count, the
/// planned time, the one-tap offer and the lease.
fn create_v27_objects(conn: &Connection) -> rusqlite::Result<()> {
    if table_sql(conn, "conversations")?.is_none() {
        return Ok(());
    }
    for (column, ty) in V27_COLUMNS {
        if !column_exists(conn, "conversations", column)? {
            conn.execute_batch(&format!("ALTER TABLE conversations ADD COLUMN {column} {ty};"))?;
        }
    }
    Ok(())
}

/// v23: a conversation paused by a usage limit: its kind and when the limit resets.
fn create_v23_objects(conn: &Connection) -> rusqlite::Result<()> {
    for column in ["paused_kind", "paused_until"] {
        if table_sql(conn, "conversations")?.is_some() && !column_exists(conn, "conversations", column)? {
            conn.execute_batch(&format!("ALTER TABLE conversations ADD COLUMN {column} TEXT;"))?;
        }
    }
    Ok(())
}

/// v22: a partial index over the runs the weekly tally hasn't counted yet, so each tick reads
/// only those instead of every settled run.
fn create_v22_objects(conn: &Connection) -> rusqlite::Result<()> {
    if table_sql(conn, "job_runs")?.is_some() && column_exists(conn, "job_runs", "tallied")? {
        conn.execute_batch("CREATE INDEX IF NOT EXISTS job_runs_untallied ON job_runs(id) WHERE tallied = 0;")?;
    }
    Ok(())
}

/// v24: a project's worktree setting (on by default) and a conversation's worktree source
/// and branch. Only adds.
/// v26: workers and per-model tokens of sessions (additive).
fn create_v26_objects(conn: &Connection) -> rusqlite::Result<()> {
    conn.execute_batch(crate::sessions::V26_OBJECTS)?;
    if !column_exists(conn, "sessions", "copied_entries_skipped")? {
        conn.execute_batch("ALTER TABLE sessions ADD COLUMN copied_entries_skipped INTEGER;")?;
    }
    Ok(())
}

/// v29: the pull/merge request of a conversation's worktree branch (additive).
fn create_v29_objects(conn: &Connection) -> rusqlite::Result<()> {
    for column in ["pr_url", "pr_state"] {
        if table_sql(conn, "conversations")?.is_some() && !column_exists(conn, "conversations", column)? {
            conn.execute_batch(&format!("ALTER TABLE conversations ADD COLUMN {column} TEXT;"))?;
        }
    }
    Ok(())
}

fn create_v24_objects(conn: &Connection) -> rusqlite::Result<()> {
    for (table, column, ddl) in [
        ("projects", "worktrees", "INTEGER NOT NULL DEFAULT 1"),
        ("conversations", "worktree_source", "TEXT"),
        ("conversations", "branch", "TEXT"),
    ] {
        if table_sql(conn, table)?.is_some() && !column_exists(conn, table, column)? {
            conn.execute_batch(&format!("ALTER TABLE {table} ADD COLUMN {column} {ddl};"))?;
        }
    }
    Ok(())
}

/// v33: `conversations.workers`, the delegated workers its computer last reported (JSON; additive).
fn create_v33_objects(conn: &Connection) -> rusqlite::Result<()> {
    if table_sql(conn, "conversations")?.is_some() && !column_exists(conn, "conversations", "workers")? {
        conn.execute_batch("ALTER TABLE conversations ADD COLUMN workers TEXT;")?;
    }
    Ok(())
}

/// v34: Research Now with several agents. `run_groups` ties an idea's attempts together (its
/// todo, computer, shared base commit and the attempt the user continued with); each attempt
/// is a run with its own tool and model; `idea_findings` holds each attempt's findings;
/// `computers.tools` is the tools a runner reported installed (JSON; additive).
fn create_v34_objects(conn: &Connection) -> rusqlite::Result<()> {
    if table_sql(conn, "job_runs")?.is_none() || table_sql(conn, "ideas")?.is_none() {
        return Ok(());
    }
    conn.execute_batch(
        "CREATE TABLE IF NOT EXISTS run_groups (
             id TEXT PRIMARY KEY,
             idea_id TEXT REFERENCES ideas(id) ON DELETE SET NULL,
             todo_id TEXT,
             computer_id TEXT,
             base_sha TEXT,
             chosen_run_id TEXT,
             created_at TEXT NOT NULL DEFAULT (datetime('now'))
         );
         CREATE TABLE IF NOT EXISTS idea_findings (
             run_id TEXT PRIMARY KEY REFERENCES job_runs(id) ON DELETE CASCADE,
             idea_id TEXT NOT NULL REFERENCES ideas(id) ON DELETE CASCADE,
             findings TEXT NOT NULL,
             created_at TEXT NOT NULL DEFAULT (datetime('now')),
             updated_at TEXT NOT NULL DEFAULT (datetime('now'))
         );",
    )?;
    for (table, column) in [
        ("job_runs", "group_id"),
        ("job_runs", "attempt_tool"),
        ("job_runs", "attempt_model"),
        ("job_runs", "conversation_id"),
        ("job_runs", "retry_of"),
        ("ideas", "group_id"),
        ("computers", "tools"),
        ("computers", "tools_at"),
    ] {
        if table_sql(conn, table)?.is_some() && !column_exists(conn, table, column)? {
            conn.execute_batch(&format!("ALTER TABLE {table} ADD COLUMN {column} TEXT;"))?;
        }
    }
    conn.execute_batch("CREATE INDEX IF NOT EXISTS job_runs_group ON job_runs (group_id) WHERE group_id IS NOT NULL;")?;
    Ok(())
}

/// v31: several agents on one todo. `conversations.model` (the tool's model, when chosen),
/// `conversations.worktree_base` (the commit an added agent's worktree starts from) and
/// `todos.main_conversation_id` (the conversation the user continued with).
fn create_v31_objects(conn: &Connection) -> rusqlite::Result<()> {
    for (table, column) in [("conversations", "model"), ("conversations", "worktree_base"), ("todos", "main_conversation_id")] {
        if table_sql(conn, table)?.is_some() && !column_exists(conn, table, column)? {
            conn.execute_batch(&format!("ALTER TABLE {table} ADD COLUMN {column} TEXT;"))?;
        }
    }
    Ok(())
}

fn index_exists(conn: &Connection, index: &str) -> rusqlite::Result<bool> {
    conn.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'index' AND name = ?1)",
        params![index],
        |r| r.get(0),
    )
}

/// v20: a conversation that couldn't be summarized is stored as such, so its day says so.
fn create_v20_objects(conn: &Connection) -> rusqlite::Result<()> {
    if table_sql(conn, "update_summaries")?.is_some() && !column_exists(conn, "update_summaries", "failed")? {
        conn.execute_batch("ALTER TABLE update_summaries ADD COLUMN failed INTEGER NOT NULL DEFAULT 0;")?;
    }
    Ok(())
}

fn create_v19_objects(conn: &Connection) -> rusqlite::Result<()> {
    conn.execute_batch(V19_OBJECTS)?;
    for (table, column, ddl) in [
        ("projects", "daily_updates", "INTEGER NOT NULL DEFAULT 0"),
        ("projects", "update_style", "TEXT NOT NULL DEFAULT ''"),
        ("projects", "daily_updates_since", "TEXT"),
        ("computers", "runner_seen_at", "TEXT"),
    ] {
        if table_sql(conn, table)?.is_some() && !column_exists(conn, table, column)? {
            conn.execute_batch(&format!("ALTER TABLE {table} ADD COLUMN {column} {ddl};"))?;
        }
    }
    Ok(())
}

fn create_v18_objects(conn: &Connection) -> rusqlite::Result<()> {
    for column in ["job_templates", "job_templates_at"] {
        if table_sql(conn, "computers")?.is_some() && !column_exists(conn, "computers", column)? {
            conn.execute_batch(&format!("ALTER TABLE computers ADD COLUMN {column} TEXT;"))?;
        }
    }
    // Who archived a memory, when it was the memory gardener (so a bad run can be undone).
    if table_sql(conn, "memories")?.is_some() && !column_exists(conn, "memories", "archived_by")? {
        conn.execute_batch("ALTER TABLE memories ADD COLUMN archived_by TEXT;")?;
    }
    Ok(())
}

fn create_v17_objects(conn: &Connection) -> rusqlite::Result<()> {
    conn.execute_batch(V17_OBJECTS)?;
    if table_sql(conn, "job_runs")?.is_some() && !column_exists(conn, "job_runs", "chosen_tool")? {
        conn.execute_batch("ALTER TABLE job_runs ADD COLUMN chosen_tool TEXT;")?;
    }
    Ok(())
}

/// v16: a run's branch, an issue's commits, a computer's installed watchers. Only adds.
fn create_v16_objects(conn: &Connection) -> rusqlite::Result<()> {
    for (table, column) in [("job_runs", "branch"), ("watch_issues", "commits"), ("computers", "watchers")] {
        if table_sql(conn, table)?.is_some() && !column_exists(conn, table, column)? {
            conn.execute_batch(&format!("ALTER TABLE {table} ADD COLUMN {column} TEXT;"))?;
        }
    }
    Ok(())
}

fn create_v15_objects(conn: &Connection) -> rusqlite::Result<()> {
    conn.execute_batch(V15_OBJECTS)?;
    // A watcher's hidden "Debug" job: the watcher it serves (not its name, which can change).
    if table_sql(conn, "jobs")?.is_some() && !column_exists(conn, "jobs", "watch_debug_for")? {
        conn.execute_batch("ALTER TABLE jobs ADD COLUMN watch_debug_for TEXT;")?;
    }
    Ok(())
}

fn create_v13_objects(conn: &Connection) -> rusqlite::Result<()> {
    conn.execute_batch(V13_OBJECTS)?;
    for column in ["scheduled_job_id", "scheduled_run_id"] {
        if !column_exists(conn, "todos", column)? {
            conn.execute_batch(&format!("ALTER TABLE todos ADD COLUMN {column} TEXT;"))?;
        }
    }
    Ok(())
}

/// v11 → v12. SQLite can't change a CHECK, so the memories table is rebuilt with the
/// usage, pending and import columns. Existing memories age from today (no backfill),
/// retired kinds are archived, and rows already archived are marked as duplicates.
fn migrate_v11_to_v12(conn: &Connection) -> rusqlite::Result<()> {
    if table_sql(conn, "memories")?.is_none() || column_exists(conn, "memories", "use_count")? {
        return Ok(());
    }
    // Renaming re-checks every table's references unless legacy mode is on, and a test or
    // half-migrated database may lack some of them; the rebuild changes no references.
    conn.execute_batch("PRAGMA foreign_keys=OFF; PRAGMA legacy_alter_table=ON;")?;
    let result = migrate_v11_to_v12_in(conn);
    conn.execute_batch("PRAGMA legacy_alter_table=OFF; PRAGMA foreign_keys=ON;")?;
    result
}

fn migrate_v11_to_v12_in(conn: &Connection) -> rusqlite::Result<()> {
    let cols = "id, project_id, todo_id, computer_id, tool, session_id, kind, text, text_key, files, confidence, \
                source, pinned, archived, created_at, updated_at";
    let tx = conn.unchecked_transaction()?;
    tx.execute_batch(&format!(
        "{new};
         INSERT INTO memories_new ({cols}, aged_from) SELECT {cols}, date('now','localtime') FROM memories;
         DROP TABLE memories;
         ALTER TABLE memories_new RENAME TO memories;
         UPDATE memories SET archived_reason = 'duplicate' WHERE archived = 1;
         UPDATE memories SET archived = 1, archived_reason = 'retired'
             WHERE kind IN ('done','files_changed') AND archived = 0;",
        new = memories_ddl_named("memories_new"),
    ))?;
    tx.execute_batch(MEMORY_INDEXES)?;
    tx.execute_batch(V12_OBJECTS)?;
    tx.execute_batch("INSERT INTO memories_fts(memories_fts) VALUES ('rebuild');")?;
    tx.commit()
}

const V3_INDEXES: &str = "
    CREATE INDEX IF NOT EXISTS todos_project ON todos(project_id);
    CREATE INDEX IF NOT EXISTS sessions_project ON sessions(project_id);
    CREATE INDEX IF NOT EXISTS sessions_computer ON sessions(computer_id);
    CREATE INDEX IF NOT EXISTS session_days_day ON session_days(day);
    CREATE INDEX IF NOT EXISTS memories_project ON memories(project_id, archived, created_at);
    CREATE INDEX IF NOT EXISTS memories_session ON memories(tool, session_id);
    CREATE INDEX IF NOT EXISTS memories_todo ON memories(todo_id);
    CREATE UNIQUE INDEX IF NOT EXISTS memories_dedup ON memories(tool, session_id, kind, text_key)
        WHERE session_id IS NOT NULL;";

/// The memories table's own indexes (also in `V3_INDEXES`), recreated by the v12 rebuild.
const MEMORY_INDEXES: &str = "
    CREATE INDEX IF NOT EXISTS memories_project ON memories(project_id, archived, created_at);
    CREATE INDEX IF NOT EXISTS memories_session ON memories(tool, session_id);
    CREATE INDEX IF NOT EXISTS memories_todo ON memories(todo_id);
    CREATE UNIQUE INDEX IF NOT EXISTS memories_dedup ON memories(tool, session_id, kind, text_key)
        WHERE session_id IS NOT NULL;";

/// Everything v3 adds: `todos.project_id`, four tables and their indexes. Only adds,
/// so it is safe to run on every start.
fn create_v3_objects(conn: &Connection) -> rusqlite::Result<()> {
    let has_project_id = conn
        .prepare("SELECT 1 FROM pragma_table_info('todos') WHERE name = 'project_id'")?
        .exists([])?;
    let tx = conn.unchecked_transaction()?;
    tx.execute_batch(&format!(
        "{};\n{};\n{};\n{};",
        projects_ddl(),
        sessions_ddl(),
        session_days_ddl(),
        memories_ddl()
    ))?;
    if !has_project_id {
        tx.execute_batch("ALTER TABLE todos ADD COLUMN project_id TEXT REFERENCES projects(id) ON DELETE SET NULL;")?;
    }
    tx.execute_batch(V3_INDEXES)?;
    tx.commit()
}

fn table_sql(conn: &Connection, table: &str) -> rusqlite::Result<Option<String>> {
    conn.query_row(
        "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = ?1",
        params![table],
        |r| r.get(0),
    )
    .optional()
}

/// Schema version recorded in `PRAGMA user_version` after startup.
///
/// - v0: no conversation tables (fresh database, or one from before todo-app #1)
/// - v1: todo-app #1: Claude-only `tool` CHECK, conversations keyed by `claude_session_id`
/// - v2: `tool` in claude/codex/cursor, `session_id`, UNIQUE(tool, session_id)
/// - v3: `projects`, `sessions`, `session_days`, `memories`, `todos.project_id` (additive)
/// - v4: `push_devices`, `push_settings`, `push_muted_sections`, `push_muted_todos` (additive)
/// - v5: a project belongs to a section; section folder and tool are dropped; conversation
///   session ids may be null until Codex or Cursor reports one; every todo has a project
/// - v6: a conversation has its own `id`; `todo_id` is no longer the primary key; `label`
///   is an optional name for a duplicate
/// - v7: `conversations.mcp_servers`, `projects.mcp_default`, `computers.mcp_default`: JSON
///   arrays of MCP server names, NULL when nothing was chosen (additive)
/// - v8: an idle result's reviewed flag and status revision (additive)
/// - v9: reporter event time, rejecting delayed/retried Codex statuses (additive)
/// - v10: user-turn identity, preserving unread results across offline coalescing (additive)
/// - v11: todos can be put on hold (additive)
/// - v14: `ideas`; `job_runs.note` (additive)
/// - v15: `watch_issues`, `watch_alerts` (additive)
/// - v16: `job_runs.branch`, `watch_issues.commits`, `computers.watchers` (additive)
/// - v17: `reminders`, `people`, `people_pushes`, `today_settings`, `job_runs.chosen_tool` (additive)
/// - v18: `computers.job_templates`, `computers.job_templates_at`, `memories.archived_by` (additive)
/// - v13: scheduler `jobs`, `job_runs`, `scheduler_settings`; `todos.scheduled_job_id` and
///   `scheduled_run_id` (additive)
/// - v19..v22: daily updates, weekly recap (additive)
/// - v24: `projects.worktrees`, `conversations.worktree_source`, `conversations.branch` (additive)
/// - v12: memories gain usage, pending, import key and archive reason; `memory_active_days`;
///   `memories_fts` (the memories table is rebuilt for its new CHECKs)
/// - v19..v22: daily updates, failed summaries, weekly recaps, the untallied-runs index (additive)
/// - v25: `computer_health`, each computer's last doctor report (additive)
/// - v26: `session_workers`, `session_worker_days`, `session_models`,
///   `sessions.copied_entries_skipped` (additive)
/// - v27: conversations gain resume after a usage limit (toggle, plan, offer, lease; additive)
/// - v28: `session_todos` and its triggers on `conversations`: each session's last todo (additive)
/// - v29: `conversations.pr_url`, `conversations.pr_state` (additive)
/// - v30: `reviews`, `review_items`: reviewer runs and review comments per conversation (additive)
/// - v31: `conversations.model`, `conversations.worktree_base`, `todos.main_conversation_id` (additive)
/// - v32: `review_items.published_at` (additive)
/// - v33: `conversations.workers` (additive)
/// - v34: `run_groups`, `idea_findings`, `job_runs` attempt columns, `ideas.group_id`,
///   `computers.tools` (additive)
/// - v35: `today_settings.last_reminder_digest_on` (additive)
/// - v36: `todos.waiting` (additive)
///
/// Add a new version by bumping this and adding a numbered step to `migrate`.
/// - v42: scrape-health investigation and handoff metadata (additive).
/// - v43: Antigravity conversation and session provider checks.
/// - v44: `push_devices.sound`, the app skin's push sound (additive).
/// - v45: `conversations.pending_approval` for remote/lock-screen approvals (additive).
/// - v46: Live Activity token registrations and prompt identity.
/// - v47: `job_runs.attempt_effort` for Research Now (additive).
/// - v48: Sentry merge request submissions and results.
/// - v49: guarded handoff review results.
/// - v50: scrape-health investigation snapshots.
/// - v51: guarded fix-result notification queue.
/// - v52: `watch_issues.retry_requested_at`, a "Try again" still waiting for its conversation (additive).
/// - v53: `chains`, `chain_steps`, `jobs.steps_project_id` (additive).
pub const SCHEMA_VERSION: i64 = 53;

/// The database's schema version. Databases written before versioning (user_version 0)
/// are classified once by their table definitions; after startup the number is stored.
fn schema_version(conn: &Connection) -> rusqlite::Result<i64> {
    let stored: i64 = conn.query_row("PRAGMA user_version", [], |r| r.get(0))?;
    if stored != 0 {
        return Ok(stored);
    }
    if table_sql(conn, "projects")?.is_some() && !column_exists(conn, "projects", "section")? {
        return Ok(if table_sql(conn, "watch_issues")?.is_some()
            && column_exists(conn, "watch_issues", "investigation_expires_at")? { 42 } else { 41 });
    }
    let sections = table_sql(conn, "section_computers")?;
    let conversations = table_sql(conn, "conversations")?;
    if sections.is_none() && conversations.is_none() {
        return Ok(0);
    }
    if table_sql(conn, "reminders")?.is_some() {
        if table_sql(conn, "project_updates")?.is_some() {
            if table_sql(conn, "weekly_recaps")?.is_some() {
                if column_exists(conn, "conversations", "worktree_source")? {
                    if table_sql(conn, "computer_health")?.is_some() {
                        if table_sql(conn, "session_workers")?.is_some() {
                            if column_exists(conn, "conversations", "resume_lease_until")? {
                                if table_sql(conn, "session_todos")?.is_some() {
                                    if column_exists(conn, "conversations", "pr_url")? {
                                        if table_sql(conn, "review_items")?.is_some() {
                                            if column_exists(conn, "conversations", "worktree_base")? {
                                                if column_exists(conn, "review_items", "published_at")? {
                                                    if column_exists(conn, "conversations", "workers")? {
                                                        if table_sql(conn, "run_groups")?.is_some() {
                                                            if !column_exists(conn, "today_settings", "last_reminder_digest_on")? {
                                                                return Ok(34);
                                                            }
                                                            return Ok(if column_exists(conn, "projects", "computer_id")? {
                                                                if column_exists(conn, "today_settings", "assistant_computer_id")? {
                                                                    40
                                                                } else if table_sql(conn, "push_muted_projects")?.is_some() {
                                                                    39
                                                                } else if table_sql(conn, "projects")?.is_some_and(|sql| sql.contains("UNIQUE(section, folder, computer_id)")) {
                                                                    38
                                                                } else {
                                                                    37
                                                                }
                                                            } else if column_exists(conn, "todos", "waiting")? {
                                                                36
                                                            } else {
                                                                35
                                                            });
                                                        }
                                                        return Ok(33);
                                                    }
                                                    return Ok(32);
                                                }
                                                return Ok(31);
                                            }
                                            return Ok(30);
                                        }
                                        return Ok(29);
                                    }
                                    return Ok(28);
                                }
                                return Ok(27);
                            }
                            return Ok(26);
                        }
                        return Ok(25);
                    }
                    return Ok(24);
                }
                if column_exists(conn, "conversations", "paused_until")? {
                    return Ok(23);
                }
                if index_exists(conn, "job_runs_untallied")? {
                    return Ok(22);
                }
                return Ok(21);
            }
            if column_exists(conn, "update_summaries", "failed")? {
                return Ok(20);
            }
            return Ok(19);
        }
        if column_exists(conn, "computers", "job_templates")? {
            return Ok(18);
        }
        return Ok(17);
    }
    if table_sql(conn, "watch_issues")?.is_some() {
        if column_exists(conn, "computers", "watchers")? {
            return Ok(16);
        }
        return Ok(15);
    }
    if table_sql(conn, "ideas")?.is_some() {
        return Ok(14);
    }
    if table_sql(conn, "jobs")?.is_some() {
        return Ok(13);
    }
    if table_sql(conn, "memories")?.is_some_and(|sql| sql.contains("use_count")) {
        return Ok(12);
    }
    if column_exists(conn, "todos", "on_hold")? {
        return Ok(11);
    }
    if conversations.as_deref().is_some_and(|sql| sql.contains("status_turn_ns")) {
        return Ok(10);
    }
    if conversations.as_deref().is_some_and(|sql| sql.contains("status_event_ns")) {
        return Ok(9);
    }
    if conversations.as_deref().is_some_and(|sql| sql.contains("reviewed")) {
        return Ok(8);
    }
    if conversations.as_deref().is_some_and(|sql| sql.contains("mcp_servers")) {
        return Ok(7);
    }
    if conversations.as_deref().is_some_and(|sql| sql.contains("label")) {
        return Ok(6);
    }
    if table_sql(conn, "projects")?.is_some_and(|sql| sql.contains("section") && !sql.contains("computer_id")) {
        return Ok(5);
    }
    if table_sql(conn, "push_devices")?.is_some() {
        return Ok(4);
    }
    if table_sql(conn, "projects")?.is_some() {
        return Ok(3);
    }
    let v1 = sections.as_deref().is_some_and(|sql| !sql.contains("'codex'"))
        || conversations.as_deref().is_some_and(|sql| sql.contains("claude_session_id"));
    Ok(if v1 { 1 } else { 2 })
}

/// Bring an existing database up to `SCHEMA_VERSION`, one numbered step at a time.
/// Each step that rewrites tables first copies the database next to itself, because the
/// Pi's updater can roll back to an older binary that wouldn't understand the new schema.
/// v0 needs no step: `init_pool` creates the current tables directly.
///
/// One backup per start is enough: it holds the database exactly as the older binary
/// left it, so a v1 database that goes through v2 to v3 is copied once, before v1 → v2.
fn migrate(conn: &Connection, db_path: &str) -> rusqlite::Result<()> {
    let mut version = schema_version(conn)?;
    let mut backed_up = false;
    if version == 0 && !column_exists(conn, "todos", "on_hold")? {
        conn.execute_batch("ALTER TABLE todos ADD COLUMN on_hold INTEGER NOT NULL DEFAULT 0 CHECK(on_hold IN (0,1));")?;
    }
    if version == 1 {
        backup_before_migration(conn, db_path, 2)?;
        backed_up = true;
        migrate_v1_to_v2(conn)?;
        version = 2;
    }
    if version == 2 {
        if !backed_up {
            backup_before_migration(conn, db_path, 3)?;
            backed_up = true;
        }
        migrate_v2_to_v3(conn)?;
        version = 3;
    }
    if version == 3 {
        if !backed_up {
            backup_before_migration(conn, db_path, 4)?;
            backed_up = true;
        }
        create_v4_objects(conn)?;
        version = 4;
    }
    if version == 4 {
        if !backed_up {
            backup_before_migration(conn, db_path, 5)?;
            backed_up = true;
        }
        migrate_v4_to_v5(conn)?;
        version = 5;
    }
    if version == 5 {
        if !backed_up {
            backup_before_migration(conn, db_path, 6)?;
            backed_up = true;
        }
        migrate_v5_to_v6(conn)?;
        version = 6;
    }
    if version == 6 {
        if !backed_up {
            backup_before_migration(conn, db_path, 7)?;
            backed_up = true;
        }
        migrate_v6_to_v7(conn)?;
        version = 7;
    }
    if version == 7 {
        if !backed_up {
            backup_before_migration(conn, db_path, 8)?;
            backed_up = true;
        }
        let tx = conn.unchecked_transaction()?;
        if !column_exists(&tx, "conversations", "status_revision")? {
            tx.execute_batch("ALTER TABLE conversations ADD COLUMN status_revision INTEGER NOT NULL DEFAULT 0;")?;
        }
        if !column_exists(&tx, "conversations", "reviewed")? {
            tx.execute_batch("ALTER TABLE conversations ADD COLUMN reviewed INTEGER NOT NULL DEFAULT 0;")?;
        }
        tx.commit()?;
        version = 8;
    }
    if version == 8 {
        if !backed_up {
            backup_before_migration(conn, db_path, 9)?;
            backed_up = true;
        }
        if !column_exists(conn, "conversations", "status_event_ns")? {
            conn.execute_batch("ALTER TABLE conversations ADD COLUMN status_event_ns INTEGER;")?;
        }
        version = 9;
    }
    if version == 9 {
        if !backed_up {
            backup_before_migration(conn, db_path, 10)?;
            backed_up = true;
        }
        if !column_exists(conn, "conversations", "status_turn_ns")? {
            conn.execute_batch("ALTER TABLE conversations ADD COLUMN status_turn_ns INTEGER;")?;
        }
        version = 10;
    }
    if version == 10 {
        if !backed_up {
            backup_before_migration(conn, db_path, 11)?;
            backed_up = true;
        }
        if !column_exists(conn, "todos", "on_hold")? {
            conn.execute_batch("ALTER TABLE todos ADD COLUMN on_hold INTEGER NOT NULL DEFAULT 0 CHECK(on_hold IN (0,1));")?;
        }
        version = 11;
    }
    if version == 11 {
        if !backed_up {
            backup_before_migration(conn, db_path, 12)?;
            backed_up = true;
        }
        migrate_v11_to_v12(conn)?;
        version = 12;
    }
    if version == 12 {
        if !backed_up {
            backup_before_migration(conn, db_path, 13)?;
            backed_up = true;
        }
        create_v13_objects(conn)?;
        version = 13;
    }
    if version == 13 {
        if !backed_up {
            backup_before_migration(conn, db_path, 14)?;
            backed_up = true;
        }
        create_v14_objects(conn)?;
        version = 14;
    }
    if version == 14 {
        if !backed_up {
            backup_before_migration(conn, db_path, 15)?;
            backed_up = true;
        }
        create_v15_objects(conn)?;
        version = 15;
    }
    if version == 15 {
        if !backed_up {
            backup_before_migration(conn, db_path, 16)?;
            backed_up = true;
        }
        create_v16_objects(conn)?;
        version = 16;
    }
    if version == 16 {
        if !backed_up {
            backup_before_migration(conn, db_path, 17)?;
            backed_up = true;
        }
        create_v17_objects(conn)?;
        version = 17;
    }
    if version == 17 {
        if !backed_up {
            backup_before_migration(conn, db_path, 18)?;
        }
        create_v18_objects(conn)?;
    }
    Ok(())
}

/// v6 → v7. MCP server selections: three nullable JSON columns. A step that rebuilt a
/// table from the current DDL may already have a column, so each is added only if missing.
fn migrate_v6_to_v7(conn: &Connection) -> rusqlite::Result<()> {
    let tx = conn.unchecked_transaction()?;
    for (table, column) in [("conversations", "mcp_servers"), ("projects", "mcp_default"), ("computers", "mcp_default")] {
        if !column_exists(&tx, table, column)? {
            tx.execute_batch(&format!("ALTER TABLE {table} ADD COLUMN {column} TEXT;"))?;
        }
    }
    tx.commit()
}

/// v5 → v6. A todo can have many conversations. Each row gets its own id. Existing
/// rows have no label.
fn migrate_v5_to_v6(conn: &Connection) -> rusqlite::Result<()> {
    if column_exists(conn, "conversations", "id")? {
        return Ok(());
    }
    conn.execute_batch("PRAGMA foreign_keys=OFF;")?;
    let result = migrate_v5_to_v6_in(conn);
    conn.execute_batch("PRAGMA foreign_keys=ON;")?;
    result
}

fn migrate_v5_to_v6_in(conn: &Connection) -> rusqlite::Result<()> {
    let tx = conn.unchecked_transaction()?;
    type Row = (
        String,
        String,
        String,
        String,
        String,
        Option<String>,
        String,
        Option<String>,
        Option<String>,
        String,
    );
    let rows: Vec<Row> = {
        let mut stmt = tx.prepare(
            "SELECT todo_id, computer_id, cwd, tool, tmux_name, session_id, status,
                    status_message, status_updated_at, created_at FROM conversations",
        )?;
        let mapped = stmt.query_map([], |r| {
            Ok((
                r.get(0)?,
                r.get(1)?,
                r.get(2)?,
                r.get(3)?,
                r.get(4)?,
                r.get(5)?,
                r.get(6)?,
                r.get(7)?,
                r.get(8)?,
                r.get(9)?,
            ))
        })?;
        mapped.collect::<rusqlite::Result<Vec<_>>>()?
    };
    tx.execute_batch(&format!(
        "{};
         DROP TABLE conversations;
         ALTER TABLE conversations_new RENAME TO conversations;
         CREATE INDEX IF NOT EXISTS conversations_todo ON conversations(todo_id);
         CREATE INDEX IF NOT EXISTS conversations_session_id ON conversations(session_id);
         CREATE UNIQUE INDEX IF NOT EXISTS conversations_tool_session
             ON conversations(tool, session_id) WHERE session_id IS NOT NULL;",
        conversations_ddl("conversations_new").replace("CREATE TABLE IF NOT EXISTS", "CREATE TABLE")
    ))?;
    for (todo_id, computer_id, cwd, tool, tmux_name, session_id, status, status_message, status_updated_at, created_at) in
        rows
    {
        tx.execute(
            "INSERT INTO conversations (id, todo_id, computer_id, cwd, tool, tmux_name, session_id,
                                         status, status_message, status_updated_at, created_at, label)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, NULL)",
            params![
                uuid::Uuid::new_v4().to_string(),
                todo_id,
                computer_id,
                cwd,
                tool,
                tmux_name,
                session_id,
                status,
                status_message,
                status_updated_at,
                created_at
            ],
        )?;
    }
    tx.commit()
}

/// Everything v4 adds: the push notification tables (see push/store.rs). Only creates,
/// so it is safe to run on every start and an older binary after a rollback ignores them.
fn create_v4_objects(conn: &Connection) -> rusqlite::Result<()> {
    if table_sql(conn, "push_muted_projects")?.is_none() {
        conn.execute_batch(
            "CREATE TABLE IF NOT EXISTS push_muted_sections (
                 section TEXT PRIMARY KEY CHECK(section IN ('Sp','I','Si','P'))
             );",
        )?;
    }
    conn.execute_batch(
        "CREATE TABLE IF NOT EXISTS push_devices (
            token        TEXT PRIMARY KEY,
            platform     TEXT NOT NULL CHECK(platform IN ('ios','macos')),
            environment  TEXT NOT NULL CHECK(environment IN ('sandbox','production')),
            bundle_id    TEXT NOT NULL,
            app_version  TEXT NOT NULL,
            device_name  TEXT,
            created_at   TEXT NOT NULL DEFAULT (datetime('now')),
            updated_at   TEXT NOT NULL DEFAULT (datetime('now')),
            last_sent_at TEXT,
            last_error   TEXT,
            sound        TEXT
        );
        CREATE TABLE IF NOT EXISTS push_settings (
            id                 INTEGER PRIMARY KEY CHECK(id = 1),
            notify_waiting     INTEGER NOT NULL DEFAULT 1,
            done_after_minutes INTEGER,
            grace_seconds      INTEGER NOT NULL DEFAULT 20,
            quiet_start        TEXT,
            quiet_end          TEXT,
            quiet_tz           TEXT
        );
        CREATE TABLE IF NOT EXISTS push_muted_todos (
            todo_id    TEXT PRIMARY KEY REFERENCES todos(id) ON DELETE CASCADE,
            created_at TEXT NOT NULL DEFAULT (datetime('now'))
        );",
    )
}

/// v2 → v3. Nothing is rewritten: new tables, a new nullable column and indexes.
fn migrate_v2_to_v3(conn: &Connection) -> rusqlite::Result<()> {
    create_v3_objects(conn)
}

/// Copy the database to `<db>.pre-v<N>-<unix seconds>` with `VACUUM INTO`.
fn backup_before_migration(conn: &Connection, db_path: &str, to_version: i64) -> rusqlite::Result<Option<String>> {
    if db_path.is_empty() || db_path == ":memory:" {
        return Ok(None);
    }
    let seconds = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| d.as_secs());
    let backup = format!("{db_path}.pre-v{to_version}-{seconds}");
    conn.execute("VACUUM INTO ?1", params![backup])?;
    println!("Backed up the database to {backup} before migrating to schema v{to_version}");
    Ok(Some(backup))
}

const SECTION_ORDER: [&str; 4] = ["Sp", "I", "Si", "P"];

fn section_rank(section: &str) -> usize {
    SECTION_ORDER.iter().position(|s| *s == section).unwrap_or(SECTION_ORDER.len())
}

fn last_path_segment(path: &str) -> String {
    let trimmed = path.trim().trim_end_matches('/');
    let segment = trimmed.rsplit('/').next().unwrap_or(trimmed);
    if segment.is_empty() || segment == "~" { "inbox".into() } else { segment.into() }
}

fn column_exists(conn: &Connection, table: &str, column: &str) -> rusqlite::Result<bool> {
    conn.prepare(&format!("SELECT 1 FROM pragma_table_info('{table}') WHERE name = ?1"))?
        .exists(params![column])
}

/// v4 → v5. Projects belong to a section. Section cwd and tool are copied onto projects
/// where a todo still needs a folder, then dropped.
fn migrate_v4_to_v5(conn: &Connection) -> rusqlite::Result<()> {
    conn.execute_batch("PRAGMA foreign_keys=OFF;")?;
    let result = migrate_v4_to_v5_in(conn);
    conn.execute_batch("PRAGMA foreign_keys=ON;")?;
    result
}

fn migrate_v4_to_v5_in(conn: &Connection) -> rusqlite::Result<()> {
    let tx = conn.unchecked_transaction()?;
    let has_computer = column_exists(&tx, "projects", "computer_id")?;
    let mut sections: Vec<(String, String, Option<String>)> = {
        let cwd = column_exists(&tx, "section_computers", "cwd")?;
        let sql = if cwd {
            "SELECT section, computer_id, cwd FROM section_computers"
        } else {
            "SELECT section, computer_id, NULL FROM section_computers"
        };
        let mut stmt = tx.prepare(sql)?;
        let rows = stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?;
        rows.collect::<rusqlite::Result<Vec<_>>>()?
    };

    #[derive(Clone)]
    struct NewProject {
        id: String,
        name: String,
        section: String,
        folder: String,
        repo_url: Option<String>,
        digest_enabled: i64,
        created_at: String,
        updated_at: String,
    }
    let mut projects: Vec<NewProject> = Vec::new();
    let mut todo_project: Vec<(String, String)> = Vec::new();

    if has_computer {
        type OldProjectRow = (String, String, String, String, Option<String>, i64, String, String);
        let old: Vec<OldProjectRow> = {
            let mut stmt = tx.prepare(
                "SELECT id, name, computer_id, folder, repo_url, digest_enabled, created_at, updated_at FROM projects",
            )?;
            let rows = stmt.query_map([], |r| {
                Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?, r.get(6)?, r.get(7)?))
            })?;
            rows.collect::<rusqlite::Result<Vec<_>>>()?
        };
        let linked: Vec<(String, String, String)> = {
            let mut stmt = tx.prepare("SELECT id, section, project_id FROM todos WHERE project_id IS NOT NULL")?;
            let rows = stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?;
            rows.collect::<rusqlite::Result<Vec<_>>>()?
        };
        for (id, name, computer_id, folder, repo_url, digest, created_at, updated_at) in old {
            let mut used: Vec<String> = linked
                .iter()
                .filter(|(_, _, project_id)| project_id == &id)
                .map(|(_, section, _)| section.clone())
                .collect();
            used.sort_by_key(|s| section_rank(s));
            used.dedup();
            if used.is_empty() {
                if let Some(section) = section_for_computer(&sections, &computer_id, &folder) {
                    used.push(section);
                } else if let Some(section) = claim_unassigned_section(&tx, &mut sections, &computer_id)? {
                    used.push(section);
                } else {
                    return Err(rusqlite::Error::SqliteFailure(
                        rusqlite::ffi::Error::new(rusqlite::ffi::SQLITE_CONSTRAINT),
                        Some(format!(
                            "project {name} is on computer {computer_id}, which is not on a section"
                        )),
                    ));
                }
            }
            for (i, section) in used.iter().enumerate() {
                let new_id = if i == 0 { id.clone() } else { uuid::Uuid::new_v4().to_string() };
                projects.push(NewProject {
                    id: new_id.clone(),
                    name: name.clone(),
                    section: section.clone(),
                    folder: folder.clone(),
                    repo_url: repo_url.clone(),
                    digest_enabled: digest,
                    created_at: created_at.clone(),
                    updated_at: updated_at.clone(),
                });
                for (todo_id, todo_section, project_id) in &linked {
                    if project_id == &id && todo_section == section {
                        todo_project.push((todo_id.clone(), new_id.clone()));
                    }
                }
            }
        }
    } else {
        let mut stmt = tx.prepare(
            "SELECT id, name, section, folder, repo_url, digest_enabled, created_at, updated_at FROM projects",
        )?;
        let rows = stmt.query_map([], |r| {
            Ok(NewProject {
                id: r.get(0)?,
                name: r.get(1)?,
                section: r.get(2)?,
                folder: r.get(3)?,
                repo_url: r.get(4)?,
                digest_enabled: r.get(5)?,
                created_at: r.get(6)?,
                updated_at: r.get(7)?,
            })
        })?;
        projects = rows.collect::<rusqlite::Result<Vec<_>>>()?;
    }

    let loose: Vec<(String, String)> = {
        let mut stmt = tx.prepare("SELECT id, section FROM todos WHERE project_id IS NULL")?;
        let rows = stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?;
        rows.collect::<rusqlite::Result<Vec<_>>>()?
    };
    for (todo_id, section) in loose {
        let folder = sections
            .iter()
            .find(|(s, _, _)| s == &section)
            .and_then(|(_, _, cwd)| cwd.clone())
            .unwrap_or_else(|| "~".into());
        let name = last_path_segment(&folder);
        let existing = projects.iter().find(|p| p.section == section && p.folder == folder);
        let id = if let Some(existing) = existing {
            existing.id.clone()
        } else {
            let id = uuid::Uuid::new_v4().to_string();
            projects.push(NewProject {
                id: id.clone(),
                name,
                section: section.clone(),
                folder,
                repo_url: None,
                digest_enabled: 1,
                created_at: String::new(),
                updated_at: String::new(),
            });
            id
        };
        todo_project.push((todo_id, id));
    }

    if has_computer {
        tx.execute_batch("DROP TABLE projects;")?;
        tx.execute_batch(projects_ddl())?;
    }
    for project in &projects {
        let already: bool = tx
            .query_row("SELECT 1 FROM projects WHERE id = ?1", params![project.id], |_| Ok(()))
            .optional()?
            .is_some();
        if already {
            continue;
        }
        tx.execute(
            "INSERT INTO projects (id, name, section, folder, repo_url, digest_enabled, created_at, updated_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, COALESCE(NULLIF(?7, ''), datetime('now')), COALESCE(NULLIF(?8, ''), datetime('now')))",
            params![
                project.id,
                project.name,
                project.section,
                project.folder,
                project.repo_url,
                project.digest_enabled,
                project.created_at,
                project.updated_at
            ],
        )?;
    }
    for (todo_id, project_id) in &todo_project {
        tx.execute("UPDATE todos SET project_id = ?1 WHERE id = ?2", params![project_id, todo_id])?;
    }
    if column_exists(&tx, "memories", "id")? {
        tx.execute(
            "UPDATE memories SET project_id = (
                SELECT project_id FROM todos WHERE todos.id = memories.todo_id
             ) WHERE todo_id IS NOT NULL",
            [],
        )?;
    }
    let project_keys: Vec<(String, String, String)> = projects
        .iter()
        .map(|p| (p.id.clone(), p.section.clone(), p.folder.clone()))
        .collect();
    rematch_migrated_sessions(&tx, &project_keys, &sections)?;

    if column_exists(&tx, "section_computers", "cwd")? {
        tx.execute_batch(&format!(
            "{};
             INSERT INTO section_computers_new (section, computer_id)
                 SELECT section, computer_id FROM section_computers;
             DROP TABLE section_computers;
             ALTER TABLE section_computers_new RENAME TO section_computers;",
            section_computers_ddl("section_computers_new").replace("CREATE TABLE IF NOT EXISTS", "CREATE TABLE")
        ))?;
    }
    if column_not_null(&tx, "conversations", "session_id")? {
        tx.execute_batch(&format!(
            "{};
             INSERT INTO conversations_new (todo_id, computer_id, cwd, tool, tmux_name, session_id,
                                            status, status_message, status_updated_at, created_at)
                 SELECT todo_id, computer_id, cwd, tool, tmux_name, session_id,
                        status, status_message, status_updated_at, created_at FROM conversations;
             DROP TABLE conversations;
             ALTER TABLE conversations_new RENAME TO conversations;
             CREATE UNIQUE INDEX IF NOT EXISTS conversations_tool_session
                 ON conversations(tool, session_id) WHERE session_id IS NOT NULL;",
            conversations_pre_v6_ddl("conversations_new")
        ))?;
    }
    // Every todo now has a project. Rebuild so the column cannot go back to null.
    if !column_not_null(&tx, "todos", "project_id")? {
        let nulls: i64 = tx.query_row("SELECT COUNT(*) FROM todos WHERE project_id IS NULL", [], |r| r.get(0))?;
        if nulls > 0 {
            return Err(rusqlite::Error::SqliteFailure(
                rusqlite::ffi::Error::new(rusqlite::ffi::SQLITE_CONSTRAINT),
                Some(format!("{nulls} todos still have no project")),
            ));
        }
        tx.execute_batch(
            "CREATE TABLE todos_new (
                id         TEXT PRIMARY KEY,
                section    TEXT NOT NULL CHECK(section IN ('Sp','I','Si','P')),
                title      TEXT NOT NULL,
                completed  INTEGER NOT NULL DEFAULT 0,
                importance TEXT NOT NULL DEFAULT 'medium' CHECK(importance IN ('low','medium','high','critical')),
                due_date   TEXT,
                created_at TEXT NOT NULL DEFAULT (datetime('now')),
                updated_at TEXT NOT NULL DEFAULT (datetime('now')),
                completed_at TEXT,
                daily_date TEXT,
                carried_from TEXT,
                project_id TEXT NOT NULL REFERENCES projects(id) ON DELETE RESTRICT
            );
            INSERT INTO todos_new (id, section, title, completed, importance, due_date, created_at, updated_at,
                                   completed_at, daily_date, carried_from, project_id)
                SELECT id, section, title, completed, importance, due_date, created_at, updated_at,
                       completed_at, daily_date, carried_from, project_id FROM todos;
            DROP TABLE todos;
            ALTER TABLE todos_new RENAME TO todos;
            CREATE INDEX IF NOT EXISTS todos_project ON todos(project_id);",
        )?;
    }
    let violations: i64 = tx.query_row("SELECT COUNT(*) FROM pragma_foreign_key_check", [], |r| r.get(0))?;
    if violations > 0 {
        return Err(rusqlite::Error::SqliteFailure(
            rusqlite::ffi::Error::new(rusqlite::ffi::SQLITE_CONSTRAINT),
            Some(format!("{violations} foreign key violations after migration")),
        ));
    }
    tx.commit()
}

fn column_not_null(conn: &Connection, table: &str, column: &str) -> rusqlite::Result<bool> {
    let notnull: Option<i64> = conn
        .query_row(
            &format!("SELECT \"notnull\" FROM pragma_table_info('{table}') WHERE name = ?1"),
            params![column],
            |r| r.get(0),
        )
        .optional()?;
    Ok(notnull == Some(1))
}

fn section_for_computer(sections: &[(String, String, Option<String>)], computer_id: &str, folder: &str) -> Option<String> {
    let on: Vec<_> = sections.iter().filter(|(_, computer, _)| computer == computer_id).collect();
    if on.is_empty() {
        return None;
    }
    if on.len() == 1 {
        return Some(on[0].0.clone());
    }
    let mut best: Option<(&str, usize)> = None;
    for (section, _, cwd) in &on {
        let Some(cwd) = cwd else { continue };
        if crate::paths::is_within(folder, cwd) {
            let len = cwd.split('/').filter(|s| !s.is_empty()).count();
            if best.map(|(_, n)| len > n).unwrap_or(true) {
                best = Some((section, len));
            }
        }
    }
    if let Some((section, _)) = best {
        return Some(section.into());
    }
    on.into_iter()
        .min_by_key(|(section, _, _)| section_rank(section))
        .map(|(section, _, _)| section.clone())
}

/// Give `computer_id` a section that has no computer yet, in section order. None when every
/// section already has a computer: the project must not move onto a different machine.
fn claim_unassigned_section(
    tx: &Connection,
    sections: &mut Vec<(String, String, Option<String>)>,
    computer_id: &str,
) -> rusqlite::Result<Option<String>> {
    let Some(section) = SECTION_ORDER.iter().copied().find(|code| !sections.iter().any(|(s, _, _)| s == code)) else {
        return Ok(None);
    };
    if column_exists(tx, "section_computers", "cwd")? {
        tx.execute(
            "INSERT INTO section_computers (section, computer_id, cwd, tool) VALUES (?1, ?2, '~', 'claude')",
            params![section, computer_id],
        )?;
    } else {
        tx.execute(
            "INSERT INTO section_computers (section, computer_id) VALUES (?1, ?2)",
            params![section, computer_id],
        )?;
    }
    sections.push((section.to_string(), computer_id.to_string(), Some("~".into())));
    Ok(Some(section.to_string()))
}

fn rematch_migrated_sessions(
    conn: &Connection,
    projects: &[(String, String, String)],
    sections: &[(String, String, Option<String>)],
) -> rusqlite::Result<()> {
    let has_sessions: i64 = conn.query_row(
        "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'sessions'",
        [],
        |r| r.get(0),
    )?;
    if has_sessions == 0 {
        return Ok(());
    }
    let usernames: Vec<(String, String)> = {
        let mut stmt = conn.prepare("SELECT id, username FROM computers")?;
        let rows = stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?;
        rows.collect::<rusqlite::Result<Vec<_>>>()?
    };
    let sessions: Vec<(String, String, String, String, Option<String>, i64)> = {
        let mut stmt = conn.prepare(
            "SELECT tool, session_id, computer_id, cwd, project_id, project_override FROM sessions",
        )?;
        let rows = stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?)))?;
        rows.collect::<rusqlite::Result<Vec<_>>>()?
    };
    for (tool, session_id, computer_id, cwd, current, override_flag) in sessions {
        if override_flag == 1 && current.as_ref().is_some_and(|id| projects.iter().any(|(pid, _, _)| pid == id)) {
            continue;
        }
        let username = usernames.iter().find(|(id, _)| id == &computer_id).map(|(_, name)| name.as_str()).unwrap_or("");
        let cwd = crate::paths::normalize(&cwd, username);
        let on_computer: Vec<&(String, String, String)> = projects
            .iter()
            .filter(|(_, section, folder)| {
                sections.iter().any(|(s, computer, _)| s == section && computer == &computer_id)
                    && crate::paths::is_within(&cwd, folder)
            })
            .collect();
        let longest = on_computer
            .iter()
            .map(|(_, _, folder)| folder.split('/').filter(|s| !s.is_empty()).count())
            .max()
            .unwrap_or(0);
        let mut matches: Vec<(String, String)> = on_computer
            .iter()
            .filter(|(_, _, folder)| folder.split('/').filter(|s| !s.is_empty()).count() == longest)
            .map(|(id, section, _)| ((*id).clone(), (*section).clone()))
            .collect();
        let chosen = if longest == 0 {
            None
        } else if let Some(todo_project) = session_todo_project(conn, &tool, &session_id)? {
            if matches.iter().any(|(id, _)| id == &todo_project) {
                Some(todo_project)
            } else {
                pick_session_project(&mut matches, current.as_deref())
            }
        } else {
            pick_session_project(&mut matches, current.as_deref())
        };
        if chosen != current {
            conn.execute(
                "UPDATE sessions SET project_id = ?1 WHERE tool = ?2 AND session_id = ?3",
                params![chosen, tool, session_id],
            )?;
        }
    }
    if column_exists(conn, "memories", "session_id")? {
        conn.execute(
            "UPDATE memories SET project_id = (
                SELECT sessions.project_id FROM sessions
                WHERE sessions.tool = memories.tool AND sessions.session_id = memories.session_id
             )
             WHERE todo_id IS NULL AND tool IS NOT NULL AND session_id IS NOT NULL
               AND EXISTS (
                   SELECT 1 FROM sessions
                   WHERE sessions.tool = memories.tool AND sessions.session_id = memories.session_id
                     AND sessions.project_id IS NOT NULL
               )",
            [],
        )?;
    }
    Ok(())
}

fn session_todo_project(conn: &Connection, tool: &str, session_id: &str) -> rusqlite::Result<Option<String>> {
    conn.query_row(
        "SELECT todos.project_id FROM conversations
         JOIN todos ON todos.id = conversations.todo_id
         WHERE conversations.tool = ?1 AND conversations.session_id = ?2",
        params![tool, session_id],
        |r| r.get::<_, Option<String>>(0),
    )
    .optional()
    .map(Option::flatten)
}

fn pick_session_project(matches: &mut [(String, String)], current: Option<&str>) -> Option<String> {
    if let Some(current) = current {
        if let Some((id, _)) = matches.iter().find(|(id, _)| id == current) {
            return Some(id.clone());
        }
    }
    matches.sort_by_key(|(_, section)| section_rank(section));
    matches.first().map(|(id, _)| id.clone())
}

/// v1 → v2. SQLite can't alter a CHECK constraint or rename a column's meaning in place,
/// so rebuild both conversation tables, keeping every row.
fn migrate_v1_to_v2(conn: &Connection) -> rusqlite::Result<()> {
    let sections_old = table_sql(conn, "section_computers")?.is_some_and(|sql| !sql.contains("'codex'"));
    let conversations_old = table_sql(conn, "conversations")?.is_some_and(|sql| sql.contains("claude_session_id"));
    if !sections_old && !conversations_old {
        return Ok(());
    }

    // Dropping a table that rows reference would trip foreign keys mid-rebuild. The pragma
    // is ignored inside a transaction, so switch it off first and verify before committing.
    conn.execute_batch("PRAGMA foreign_keys=OFF;")?;
    let result = (|| {
        let tx = conn.unchecked_transaction()?;
        if sections_old {
            tx.execute_batch(&format!(
                "{};
                 INSERT INTO section_computers_new (section, computer_id, cwd, tool)
                     SELECT section, computer_id, cwd, tool FROM section_computers;
                 DROP TABLE section_computers;
                 ALTER TABLE section_computers_new RENAME TO section_computers;",
                section_computers_v2_ddl("section_computers_new")
            ))?;
        }
        if conversations_old {
            tx.execute_batch(&format!(
                "{};
                 INSERT INTO conversations_new (todo_id, computer_id, cwd, tool, tmux_name, session_id,
                                                status, status_message, status_updated_at, created_at)
                     SELECT todo_id, computer_id, cwd, tool, tmux_name, claude_session_id,
                            status, status_message, status_updated_at, created_at FROM conversations;
                 DROP TABLE conversations;
                 ALTER TABLE conversations_new RENAME TO conversations;",
                conversations_pre_v6_ddl("conversations_new")
            ))?;
        }
        let violations: i64 = tx.query_row("SELECT COUNT(*) FROM pragma_foreign_key_check", [], |r| r.get(0))?;
        if violations > 0 {
            return Err(rusqlite::Error::SqliteFailure(
                rusqlite::ffi::Error::new(rusqlite::ffi::SQLITE_CONSTRAINT),
                Some(format!("{violations} foreign key violations after migration")),
            ));
        }
        tx.commit()
    })();
    conn.execute_batch("PRAGMA foreign_keys=ON;")?;
    result
}

/// A database file for one test, removed (with its WAL/SHM files and any migration
/// backups) when dropped. Declare it before the pool so the pool closes first.
#[cfg(test)]
pub(crate) struct TestDb {
    pub path: String,
}

#[cfg(test)]
impl TestDb {
    pub fn new(name: &str) -> Self {
        let dir = std::env::temp_dir();
        Self { path: format!("{}/todo-{name}-test-{}.db", dir.display(), uuid::Uuid::new_v4()) }
    }

    pub fn pool(&self) -> DbPool {
        init_pool(&self.path)
    }

    /// Migration backups written next to this database.
    pub fn backups(&self) -> Vec<std::path::PathBuf> {
        let path = Path::new(&self.path);
        let prefix = format!("{}.pre-v", path.file_name().unwrap().to_string_lossy());
        std::fs::read_dir(path.parent().unwrap())
            .map(|entries| {
                entries
                    .filter_map(Result::ok)
                    .map(|e| e.path())
                    .filter(|p| p.file_name().is_some_and(|n| n.to_string_lossy().starts_with(&prefix)))
                    .collect()
            })
            .unwrap_or_default()
    }
}

#[cfg(test)]
impl Drop for TestDb {
    fn drop(&mut self) {
        for backup in self.backups() {
            let _ = std::fs::remove_file(backup);
        }
        for suffix in ["", "-wal", "-shm"] {
            let _ = std::fs::remove_file(format!("{}{suffix}", self.path));
        }
    }
}

#[cfg(test)]
mod tests {
    fn historical_pool(db: &TestDb) -> DbPool {
        init_pool_through(&db.path, 40)
    }

    use super::*;

    #[test]
    fn every_pooled_connection_waits_for_the_lock_and_syncs_normally() {
        let db = TestDb::new("pragmas");
        let pool = historical_pool(&db);
        // Hold one connection so the next comes from a fresh connect.
        let (a, b) = (pool.get().unwrap(), pool.get().unwrap());
        for c in [&a, &b] {
            let timeout: i64 = c.query_row("PRAGMA busy_timeout", [], |r| r.get(0)).unwrap();
            let sync: i64 = c.query_row("PRAGMA synchronous", [], |r| r.get(0)).unwrap();
            let fk: i64 = c.query_row("PRAGMA foreign_keys", [], |r| r.get(0)).unwrap();
            assert_eq!((timeout, sync, fk), (15000, 1, 1));
        }
    }

    /// The conversation schema as shipped in todo-app #1 (what the Pi runs today).
    const V1_SCHEMA: &str = "
        CREATE TABLE todos (
            id TEXT PRIMARY KEY,
            section TEXT NOT NULL CHECK(section IN ('Sp','I','Si','P')),
            title TEXT NOT NULL,
            completed INTEGER NOT NULL DEFAULT 0,
            importance TEXT NOT NULL DEFAULT 'medium' CHECK(importance IN ('low','medium','high','critical')),
            due_date TEXT,
            created_at TEXT NOT NULL DEFAULT (datetime('now')),
            updated_at TEXT NOT NULL DEFAULT (datetime('now')),
            completed_at TEXT,
            daily_date TEXT,
            carried_from TEXT
        );
        CREATE TABLE daily_days (date TEXT PRIMARY KEY);
        CREATE TABLE computers (
            id TEXT PRIMARY KEY, name TEXT NOT NULL, hostname TEXT NOT NULL,
            port INTEGER NOT NULL DEFAULT 22, username TEXT NOT NULL,
            created_at TEXT NOT NULL DEFAULT (datetime('now')),
            updated_at TEXT NOT NULL DEFAULT (datetime('now'))
        );
        CREATE TABLE section_computers (
            section     TEXT PRIMARY KEY CHECK(section IN ('Sp','I','Si','P')),
            computer_id TEXT NOT NULL REFERENCES computers(id) ON DELETE RESTRICT,
            cwd         TEXT NOT NULL,
            tool        TEXT NOT NULL DEFAULT 'claude' CHECK(tool IN ('claude'))
        );
        CREATE TABLE conversations (
            todo_id           TEXT PRIMARY KEY REFERENCES todos(id) ON DELETE CASCADE,
            computer_id       TEXT NOT NULL REFERENCES computers(id) ON DELETE RESTRICT,
            cwd               TEXT NOT NULL,
            tool              TEXT NOT NULL,
            tmux_name         TEXT NOT NULL UNIQUE,
            claude_session_id TEXT NOT NULL UNIQUE,
            status            TEXT NOT NULL DEFAULT 'unknown'
                              CHECK(status IN ('busy','waiting','idle','unknown','closed')),
            status_message    TEXT,
            status_updated_at TEXT,
            created_at        TEXT NOT NULL DEFAULT (datetime('now'))
        );
        INSERT INTO computers (id, name, hostname, username) VALUES
            ('mac', 'this Mac', '192.0.2.40', 'me'),
            ('contoso', 'contoso', '192.0.2.20', '<user>'),
            ('fabrikam', 'fabrikam', '192.0.2.30', 'me');
        INSERT INTO section_computers (section, computer_id, cwd) VALUES
            ('Sp', 'fabrikam', '~/Sundial/Repository'), ('I', 'contoso', '~/Repositories'),
            ('Si', 'mac', '~/programming'), ('P', 'mac', '~/programming');
        INSERT INTO todos (id, section, title) VALUES ('t1', 'Si', 'linked'), ('t2', 'P', 'plain');
        INSERT INTO conversations (todo_id, computer_id, cwd, tool, tmux_name, claude_session_id, status, status_message)
            VALUES ('t1', 'mac', '~/programming', 'claude', 'ai/claude/todo-t1', 'sess-1', 'waiting', 'needs ok');
    ";

    /// Schema v2 as the Pi runs it before this change (todo-app #2), with rows.
    const V2_SCHEMA: &str = "
        CREATE TABLE todos (
            id TEXT PRIMARY KEY,
            section TEXT NOT NULL CHECK(section IN ('Sp','I','Si','P')),
            title TEXT NOT NULL,
            completed INTEGER NOT NULL DEFAULT 0,
            importance TEXT NOT NULL DEFAULT 'medium' CHECK(importance IN ('low','medium','high','critical')),
            due_date TEXT,
            created_at TEXT NOT NULL DEFAULT (datetime('now')),
            updated_at TEXT NOT NULL DEFAULT (datetime('now')),
            completed_at TEXT,
            daily_date TEXT,
            carried_from TEXT
        );
        CREATE TABLE daily_days (date TEXT PRIMARY KEY);
        CREATE TABLE computers (
            id TEXT PRIMARY KEY, name TEXT NOT NULL, hostname TEXT NOT NULL,
            port INTEGER NOT NULL DEFAULT 22, username TEXT NOT NULL,
            created_at TEXT NOT NULL DEFAULT (datetime('now')),
            updated_at TEXT NOT NULL DEFAULT (datetime('now'))
        );
        CREATE TABLE section_computers (
            section     TEXT PRIMARY KEY CHECK(section IN ('Sp','I','Si','P')),
            computer_id TEXT NOT NULL REFERENCES computers(id) ON DELETE RESTRICT,
            cwd         TEXT NOT NULL,
            tool        TEXT NOT NULL DEFAULT 'claude' CHECK(tool IN ('claude','codex','cursor'))
        );
        CREATE TABLE conversations (
            todo_id           TEXT PRIMARY KEY REFERENCES todos(id) ON DELETE CASCADE,
            computer_id       TEXT NOT NULL REFERENCES computers(id) ON DELETE RESTRICT,
            cwd               TEXT NOT NULL,
            tool              TEXT NOT NULL CHECK(tool IN ('claude','codex','cursor')),
            tmux_name         TEXT NOT NULL UNIQUE,
            session_id        TEXT NOT NULL,
            status            TEXT NOT NULL DEFAULT 'unknown'
                              CHECK(status IN ('busy','waiting','idle','unknown','closed')),
            status_message    TEXT,
            status_updated_at TEXT,
            created_at        TEXT NOT NULL DEFAULT (datetime('now')),
            UNIQUE(tool, session_id)
        );
        CREATE INDEX conversations_session_id ON conversations(session_id);
        INSERT INTO computers (id, name, hostname, username) VALUES
            ('mac', 'this Mac', '192.0.2.40', 'me'),
            ('contoso', 'contoso', '192.0.2.20', '<user>');
        INSERT INTO section_computers (section, computer_id, cwd, tool) VALUES
            ('I', 'contoso', '~/Repositories', 'codex'), ('Si', 'mac', '~/programming', 'claude');
        INSERT INTO todos (id, section, title, due_date) VALUES
            ('t1', 'Si', 'linked', '2026-10-20'), ('t2', 'I', 'plain', NULL), ('t3', 'P', 'third', NULL);
        INSERT INTO daily_days (date) VALUES ('2026-10-16');
        INSERT INTO conversations (todo_id, computer_id, cwd, tool, tmux_name, session_id, status)
            VALUES ('t1', 'mac', '~/programming', 'claude', 'ai/claude/todo-t1', 'sess-1', 'idle'),
                   ('t2', 'contoso', '~/Repositories', 'codex', 'ai/codex/todo-t2', 'sess-2', 'busy');
        PRAGMA user_version = 2;
    ";

    const V3_TABLES: [&str; 4] = ["projects", "sessions", "session_days", "memories"];
    const V4_TABLES: [&str; 3] = ["push_devices", "push_settings", "push_muted_todos"];

    /// A v3 database as the projects/memories release leaves it: the v2 fixture plus the v3
    /// objects, one project, and user_version 3.
    fn v3_db() -> TestDb {
        let db = TestDb::new("migrate");
        let conn = Connection::open(&db.path).unwrap();
        conn.execute_batch(V2_SCHEMA).unwrap();
        create_v3_objects(&conn).unwrap();
        conn.execute_batch(
            "PRAGMA foreign_keys = OFF;
             DROP TABLE projects;
             CREATE TABLE projects (
                 id TEXT PRIMARY KEY,
                 name TEXT NOT NULL,
                 computer_id TEXT NOT NULL REFERENCES computers(id),
                 folder TEXT NOT NULL,
                 repo_url TEXT,
                 digest_enabled INTEGER NOT NULL DEFAULT 1,
                 created_at TEXT NOT NULL DEFAULT (datetime('now')),
                 updated_at TEXT NOT NULL DEFAULT (datetime('now')),
                 UNIQUE(computer_id, folder)
             );
             INSERT INTO projects (id, name, computer_id, folder) VALUES ('p1', 'todo-app', 'mac', '~/programming/todo-app');
             UPDATE todos SET project_id = 'p1' WHERE id = 't1';
             PRAGMA user_version = 3;",
        )
        .unwrap();
        db
    }

    #[test]
    fn migrates_v3_to_v4_keeping_rows() {
        let db = v3_db();
        let pool = historical_pool(&db);
        assert_eq!(db.backups().len(), 1, "one backup before the v4 step");
        assert!(db.backups()[0].to_string_lossy().contains(".pre-v4-"), "{:?}", db.backups());
        let conn = pool.get().unwrap();
        assert_eq!(user_version(&conn), 40);
        for table in V4_TABLES {
            assert!(table_sql(&conn, table).unwrap().is_some(), "{table} exists");
        }
        assert_eq!(count(&conn, "SELECT COUNT(*) FROM todos"), 3);
        assert_eq!(count(&conn, "SELECT COUNT(*) FROM conversations"), 2);
        assert_eq!(count(&conn, "SELECT COUNT(*) FROM projects"), 3);
        assert_eq!(count(&conn, "SELECT COUNT(*) FROM todos WHERE project_id = 'p1'"), 1);
        let backup = Connection::open(&db.backups()[0]).unwrap();
        assert_eq!(user_version(&backup), 3);
        assert!(table_sql(&backup, "push_devices").unwrap().is_none());
        drop(conn);
        drop(pool);
        drop(historical_pool(&db));
        assert_eq!(db.backups().len(), 1, "re-opening a v4 database takes no new backup");
    }

    #[test]
    fn migrates_v4_to_v5_splits_projects_and_places_loose_todos() {
        let db = TestDb::new("migrate-v5");
        let conn = Connection::open(&db.path).unwrap();
        conn.execute_batch(V2_SCHEMA).unwrap();
        create_v4_objects(&conn).unwrap();
        conn.execute_batch(
            "ALTER TABLE todos ADD COLUMN project_id TEXT;
             CREATE TABLE projects (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                computer_id TEXT NOT NULL,
                folder TEXT NOT NULL,
                repo_url TEXT,
                digest_enabled INTEGER NOT NULL DEFAULT 1,
                created_at TEXT NOT NULL DEFAULT (datetime('now')),
                updated_at TEXT NOT NULL DEFAULT (datetime('now')),
                UNIQUE(computer_id, folder)
             );
             CREATE TABLE memories (
                id TEXT PRIMARY KEY,
                project_id TEXT,
                todo_id TEXT,
                computer_id TEXT,
                tool TEXT,
                session_id TEXT,
                kind TEXT NOT NULL,
                text TEXT NOT NULL,
                text_key TEXT NOT NULL,
                files TEXT NOT NULL DEFAULT '[]',
                confidence REAL,
                source TEXT NOT NULL DEFAULT 'extracted',
                pinned INTEGER NOT NULL DEFAULT 0,
                archived INTEGER NOT NULL DEFAULT 0,
                created_at TEXT NOT NULL DEFAULT (datetime('now')),
                updated_at TEXT NOT NULL DEFAULT (datetime('now'))
             );
             DELETE FROM section_computers WHERE section = 'I';
             INSERT INTO section_computers (section, computer_id, cwd, tool)
                 VALUES ('P', 'mac', '~/programming', 'claude');
             INSERT INTO projects (id, name, computer_id, folder)
                 VALUES ('p1', 'globex', 'mac', '~/programming/globex-revenue');
             UPDATE todos SET project_id = 'p1' WHERE id = 't1';
             UPDATE todos SET section = 'P', project_id = 'p1' WHERE id = 't3';
             INSERT INTO todos (id, section, title) VALUES ('t-loose', 'Si', 'loose');
             INSERT INTO memories (id, project_id, todo_id, kind, text, text_key)
                 VALUES ('m1', 'p1', 't1', 'decision', 'Keep', 'keep');
             PRAGMA user_version = 4;",
        )
        .unwrap();
        drop(conn);

        let pool = historical_pool(&db);
        let conn = pool.get().unwrap();
        assert_eq!(user_version(&conn), 40);
        let project_cols = column_names(&conn, "projects");
        assert!(project_cols.iter().any(|c| c == "computer_id"));
        assert!(project_cols.iter().any(|c| c == "section"));
        let section_cols = column_names(&conn, "section_computers");
        assert!(!section_cols.iter().any(|c| c == "cwd" || c == "tool"));

        let pieces: Vec<(String, String)> = conn
            .prepare("SELECT section, folder FROM projects WHERE name = 'globex' ORDER BY section")
            .unwrap()
            .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))
            .unwrap()
            .collect::<rusqlite::Result<_>>()
            .unwrap();
        assert_eq!(
            pieces,
            vec![
                ("P".into(), "~/programming/globex-revenue".into()),
                ("Si".into(), "~/programming/globex-revenue".into()),
            ]
        );
        let t1_section: String = conn
            .query_row(
                "SELECT p.section FROM todos t JOIN projects p ON p.id = t.project_id WHERE t.id = 't1'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(t1_section, "Si");
        let t3_section: String = conn
            .query_row(
                "SELECT p.section FROM todos t JOIN projects p ON p.id = t.project_id WHERE t.id = 't3'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(t3_section, "P");
        let loose: (String, String, String) = conn
            .query_row(
                "SELECT p.section, p.folder, p.name FROM todos t JOIN projects p ON p.id = t.project_id WHERE t.id = 't-loose'",
                [],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .unwrap();
        assert_eq!(loose, ("Si".into(), "~/programming".into(), "programming".into()));
        let proj_on_si: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM projects WHERE section = 'Si' AND folder = '~/programming/globex-revenue'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(proj_on_si, 1, "the nested project still exists under the section folder");
        let session: String = conn
            .query_row("SELECT session_id FROM conversations WHERE todo_id = 't1'", [], |r| r.get(0))
            .unwrap();
        assert_eq!(session, "sess-1");
        let memory_section: String = conn
            .query_row(
                "SELECT p.section FROM memories m JOIN projects p ON p.id = m.project_id WHERE m.id = 'm1'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(memory_section, "Si");
    }

    fn v4_ready(name: &str) -> (TestDb, Connection) {
        let db = TestDb::new(name);
        let conn = Connection::open(&db.path).unwrap();
        conn.execute_batch(V2_SCHEMA).unwrap();
        create_v4_objects(&conn).unwrap();
        conn.execute_batch(
            "ALTER TABLE todos ADD COLUMN project_id TEXT;
             CREATE TABLE projects (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                computer_id TEXT NOT NULL,
                folder TEXT NOT NULL,
                repo_url TEXT,
                digest_enabled INTEGER NOT NULL DEFAULT 1,
                created_at TEXT NOT NULL DEFAULT (datetime('now')),
                updated_at TEXT NOT NULL DEFAULT (datetime('now'))
             );
             INSERT INTO computers (id, name, hostname, username) VALUES ('pi', 'pi', 'pi.local', 'me');
             INSERT INTO projects (id, name, computer_id, folder) VALUES ('p-orphan', 'orphan', 'pi', '~/orphan');
             PRAGMA user_version = 4;",
        )
        .unwrap();
        (db, conn)
    }

    #[test]
    fn migration_refuses_a_project_whose_computer_is_on_no_section() {
        let (_db, conn) = v4_ready("migrate-orphan");
        conn.execute_batch(
            "INSERT INTO section_computers (section, computer_id, cwd, tool) VALUES
                ('Sp', 'mac', '~', 'claude'), ('P', 'mac', '~', 'claude');",
        )
        .unwrap();
        let err = migrate_v4_to_v5(&conn).unwrap_err().to_string();
        assert!(err.contains("not on a section"), "{err}");
        let computer: String = conn
            .query_row("SELECT computer_id FROM projects WHERE id = 'p-orphan'", [], |r| r.get(0))
            .unwrap();
        assert_eq!(computer, "pi", "the project stays on its own computer");
        let stolen: i64 = conn
            .query_row("SELECT COUNT(*) FROM section_computers WHERE computer_id = 'pi'", [], |r| r.get(0))
            .unwrap();
        assert_eq!(stolen, 0);
    }

    #[test]
    fn migration_gives_an_unassigned_section_to_the_projects_computer() {
        let (_db, conn) = v4_ready("migrate-claim");
        conn.execute_batch(
            "DELETE FROM section_computers WHERE section = 'I';
             INSERT INTO section_computers (section, computer_id, cwd, tool) VALUES
                ('Sp', 'mac', '~', 'claude'), ('P', 'mac', '~', 'claude');",
        )
        .unwrap();
        migrate_v4_to_v5(&conn).unwrap();
        let section: String = conn.query_row("SELECT section FROM projects WHERE id = 'p-orphan'", [], |r| r.get(0)).unwrap();
        assert_eq!(section, "I");
        let computer: String = conn
            .query_row("SELECT computer_id FROM section_computers WHERE section = 'I'", [], |r| r.get(0))
            .unwrap();
        assert_eq!(computer, "pi");
    }

    #[test]
    fn migrates_v2_through_v4_with_one_backup() {
        let db = TestDb::new("migrate");
        Connection::open(&db.path).unwrap().execute_batch(V2_SCHEMA).unwrap();
        let pool = historical_pool(&db);
        assert_eq!(db.backups().len(), 1);
        assert!(db.backups()[0].to_string_lossy().contains(".pre-v3-"));
        let conn = pool.get().unwrap();
        assert_eq!(user_version(&conn), 40);
        for table in V3_TABLES.iter().chain(V4_TABLES.iter()) {
            assert!(table_sql(&conn, table).unwrap().is_some(), "{table} exists");
        }
    }

    #[test]
    fn migrates_v5_to_v6_allows_a_second_conversation() {
        let db = TestDb::new("migrate-v6");
        let conn = Connection::open(&db.path).unwrap();
        conn.execute_batch(V2_SCHEMA).unwrap();
        create_v4_objects(&conn).unwrap();
        conn.execute_batch(
            "ALTER TABLE todos ADD COLUMN project_id TEXT;
             CREATE TABLE projects (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                computer_id TEXT NOT NULL,
                folder TEXT NOT NULL,
                repo_url TEXT,
                digest_enabled INTEGER NOT NULL DEFAULT 1,
                created_at TEXT NOT NULL DEFAULT (datetime('now')),
                updated_at TEXT NOT NULL DEFAULT (datetime('now'))
             );
             CREATE TABLE memories (
                id TEXT PRIMARY KEY,
                project_id TEXT,
                todo_id TEXT,
                computer_id TEXT,
                tool TEXT,
                session_id TEXT,
                kind TEXT NOT NULL,
                text TEXT NOT NULL,
                text_key TEXT NOT NULL,
                files TEXT NOT NULL DEFAULT '[]',
                confidence REAL,
                source TEXT NOT NULL DEFAULT 'extracted',
                pinned INTEGER NOT NULL DEFAULT 0,
                archived INTEGER NOT NULL DEFAULT 0,
                created_at TEXT NOT NULL DEFAULT (datetime('now')),
                updated_at TEXT NOT NULL DEFAULT (datetime('now'))
             );
             DELETE FROM section_computers WHERE section = 'I';
             INSERT INTO section_computers (section, computer_id, cwd, tool)
                 VALUES ('P', 'mac', '~/programming', 'claude');
             INSERT INTO projects (id, name, computer_id, folder)
                 VALUES ('p1', 'globex', 'mac', '~/programming/globex-revenue');
             UPDATE todos SET project_id = 'p1' WHERE id = 't1';
             UPDATE todos SET section = 'P', project_id = 'p1' WHERE id = 't3';
             INSERT INTO todos (id, section, title) VALUES ('t-loose', 'Si', 'loose');
             INSERT INTO memories (id, project_id, todo_id, kind, text, text_key)
                 VALUES ('m1', 'p1', 't1', 'decision', 'Keep', 'keep');
             PRAGMA user_version = 4;",
        )
        .unwrap();
        drop(conn);

        let pool = historical_pool(&db);
        let conn = pool.get().unwrap();
        assert_eq!(user_version(&conn), 40);
        let row: (String, String, String, Option<String>, String) = conn
            .query_row(
                "SELECT todo_id, tool, tmux_name, label, id FROM conversations WHERE session_id = 'sess-1'",
                [],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
            )
            .unwrap();
        assert_eq!(row.0, "t1");
        assert_eq!(row.1, "claude");
        assert_eq!(row.2, "ai/claude/todo-t1");
        assert_eq!(row.3, None);
        assert!(!row.4.is_empty());
        conn.execute(
            "INSERT INTO conversations (id, todo_id, computer_id, cwd, tool, tmux_name, session_id, label)
             VALUES ('c2', 't1', 'mac', '~/programming', 'codex', 'ai/codex/todo-t1-b', 'sess-9', 'duplicate')",
            [],
        )
        .unwrap();
        let count: i64 = conn
            .query_row("SELECT COUNT(*) FROM conversations WHERE todo_id = 't1'", [], |r| r.get(0))
            .unwrap();
        assert_eq!(count, 2);
    }

    #[test]
    fn migrates_v6_to_v7_adds_null_mcp_columns() {
        let db = TestDb::new("migrate-v7");
        drop(historical_pool(&db));
        let conn = Connection::open(&db.path).unwrap();
        // A v6 database: the current tables without the v7 columns.
        conn.execute_batch(
            "ALTER TABLE conversations DROP COLUMN mcp_servers;
             ALTER TABLE projects DROP COLUMN mcp_default;
             ALTER TABLE computers DROP COLUMN mcp_default;
             INSERT INTO computers (id, name, hostname, username) VALUES ('mac', 'Mac', 'mac.tailnet', 'me');
             INSERT INTO projects (id, name, section, folder) VALUES ('p1', 'prog', 'I', '~/programming');
             INSERT INTO todos (id, section, title, project_id) VALUES ('t1', 'I', 'todo', 'p1');
             INSERT INTO conversations (id, todo_id, computer_id, cwd, tool, tmux_name, session_id)
                 VALUES ('c1', 't1', 'mac', '~/programming', 'claude', 'ai/claude/todo-t1', 's1');
             PRAGMA user_version = 6;",
        )
        .unwrap();
        drop(conn);

        let pool = historical_pool(&db);
        let conn = pool.get().unwrap();
        assert_eq!(user_version(&conn), 40);
        assert_eq!(db.backups().len(), 1, "migrating backs up first");
        let read = |sql: &str| -> Option<String> { conn.query_row(sql, [], |r| r.get(0)).unwrap() };
        assert_eq!(read("SELECT mcp_servers FROM conversations WHERE id = 'c1'"), None);
        assert_eq!(read("SELECT mcp_default FROM projects WHERE id = 'p1'"), None);
        assert_eq!(read("SELECT mcp_default FROM computers WHERE id = 'mac'"), None);
    }

    #[test]
    fn fresh_database_is_v4_without_backup() {
        let db = TestDb::new("migrate");
        let pool = historical_pool(&db);
        let conn = pool.get().unwrap();
        assert_eq!(user_version(&conn), 40);
        assert!(db.backups().is_empty());
        for table in V4_TABLES {
            assert!(table_sql(&conn, table).unwrap().is_some(), "{table} exists");
        }
    }

    #[test]
    fn schema_version_sniffs_push_devices_as_4() {
        let db = TestDb::new("migrate");
        drop(historical_pool(&db));
        let conn = Connection::open(&db.path).unwrap();
        conn.pragma_update(None, "user_version", 0).unwrap();
        assert_eq!(schema_version(&conn).unwrap(), 40);
    }

    fn column_names(conn: &Connection, table: &str) -> Vec<String> {
        conn.prepare(&format!("PRAGMA table_info({table})"))
            .unwrap()
            .query_map([], |r| r.get::<_, String>(1))
            .unwrap()
            .collect::<rusqlite::Result<_>>()
            .unwrap()
    }

    fn count(conn: &Connection, sql: &str) -> i64 {
        conn.query_row(sql, [], |r| r.get(0)).unwrap()
    }

    #[test]
    fn migrates_v2_to_v3_keeping_rows() {
        let db = TestDb::new("migrate");
        Connection::open(&db.path).unwrap().execute_batch(V2_SCHEMA).unwrap();
        let pool = historical_pool(&db);
        assert_eq!(db.backups().len(), 1, "one backup before the v3 step");
        assert!(db.backups()[0].to_string_lossy().contains(".pre-v3-"), "{:?}", db.backups());
        drop(pool);
        let pool = historical_pool(&db);
        assert_eq!(db.backups().len(), 1, "re-opening a v3 database takes no new backup");

        let conn = pool.get().unwrap();
        assert_eq!(user_version(&conn), 40);
        assert_eq!(count(&conn, "SELECT COUNT(*) FROM todos"), 3);
        assert_eq!(count(&conn, "SELECT COUNT(*) FROM conversations"), 2);
        assert_eq!(count(&conn, "SELECT COUNT(*) FROM section_computers"), 2);
        assert_eq!(count(&conn, "SELECT COUNT(*) FROM daily_days"), 1);
        assert!(column_names(&conn, "todos").contains(&"project_id".to_string()));
        assert_eq!(count(&conn, "SELECT COUNT(*) FROM todos WHERE project_id IS NOT NULL"), 3);
        for table in V3_TABLES {
            assert!(table_sql(&conn, table).unwrap().is_some(), "{table} exists");
        }
        // The backup is the untouched v2 database.
        let backup = Connection::open(&db.backups()[0]).unwrap();
        assert!(!column_names(&backup, "todos").contains(&"project_id".to_string()));
        assert_eq!(user_version(&backup), 2);

        // A loose todo from v2 now belongs to a project on its section.
        let todo = conn
            .query_row(
                &format!("SELECT {} FROM todos WHERE id = 't1'", crate::handlers::SELECT_COLS),
                [],
                crate::models::row_to_todo,
            )
            .unwrap();
        assert_eq!((todo.title.as_str(), todo.due_date.as_deref()), ("linked", Some("2026-10-20")));
        assert!(todo.project_id.is_some());
    }

    #[test]
    fn fresh_database_is_v3_without_backup() {
        let db = TestDb::new("migrate");
        let pool = historical_pool(&db);
        let conn = pool.get().unwrap();
        assert_eq!(user_version(&conn), 40);
        assert!(db.backups().is_empty());
        assert!(column_names(&conn, "todos").contains(&"project_id".to_string()));
        for table in V3_TABLES {
            assert!(table_sql(&conn, table).unwrap().is_some(), "{table} exists");
        }
        for index in ["todos_project", "sessions_project", "sessions_computer", "session_days_day",
                      "memories_project", "memories_session", "memories_todo", "memories_dedup"] {
            let n = count(&conn, &format!("SELECT COUNT(*) FROM sqlite_master WHERE type = 'index' AND name = '{index}'"));
            assert_eq!(n, 1, "{index}");
        }
    }

    #[test]
    fn schema_version_reads_stored_3() {
        let db = TestDb::new("migrate");
        drop(historical_pool(&db));
        let conn = Connection::open(&db.path).unwrap();
        conn.pragma_update(None, "user_version", 3).unwrap();
        assert_eq!(schema_version(&conn).unwrap(), 3);
        // An unversioned database whose projects already belong to a section is v5.
        conn.execute_batch(&V4_TABLES.map(|t| format!("DROP TABLE {t};")).concat()).unwrap();
        conn.pragma_update(None, "user_version", 0).unwrap();
        assert_eq!(schema_version(&conn).unwrap(), 40);
    }

    #[test]
    fn unversioned_v2_database_migrates_to_v3() {
        let db = TestDb::new("migrate");
        let conn = Connection::open(&db.path).unwrap();
        conn.execute_batch(V2_SCHEMA).unwrap();
        conn.pragma_update(None, "user_version", 0).unwrap();
        drop(conn);
        let pool = historical_pool(&db);
        assert_eq!(db.backups().len(), 1);
        assert_eq!(user_version(&pool.get().unwrap()), 40);
    }

    fn v1_db() -> TestDb {
        let db = TestDb::new("migrate");
        Connection::open(&db.path).unwrap().execute_batch(V1_SCHEMA).unwrap();
        db
    }

    fn user_version(conn: &Connection) -> i64 {
        conn.query_row("PRAGMA user_version", [], |r| r.get(0)).unwrap()
    }

    #[test]
    fn migrates_v1_conversation_tables_keeping_rows() {
        let db = v1_db();
        let pool = historical_pool(&db);
        assert_eq!(db.backups().len(), 1, "one backup (of the untouched v1 file) before rewriting the tables");
        // Running it again on the migrated file must be a no-op (and take no second backup).
        drop(pool);
        let pool = historical_pool(&db);
        assert_eq!(db.backups().len(), 1);
        let conn = pool.get().unwrap();
        assert_eq!(user_version(&conn), 40);
        assert!(column_names(&conn, "todos").contains(&"project_id".to_string()), "v1 goes all the way to v3");

        // The backup is the untouched v1 database.
        let backup = Connection::open(&db.backups()[0]).unwrap();
        assert!(table_sql(&backup, "conversations").unwrap().unwrap().contains("claude_session_id"));

        let mappings: i64 = conn.query_row("SELECT COUNT(*) FROM section_computers", [], |r| r.get(0)).unwrap();
        assert_eq!(mappings, 4);
        let (session, status, message, tmux): (String, String, String, String) = conn
            .query_row(
                "SELECT session_id, status, status_message, tmux_name FROM conversations WHERE todo_id = 't1'",
                [],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .unwrap();
        assert_eq!((session.as_str(), status.as_str(), message.as_str(), tmux.as_str()),
                   ("sess-1", "waiting", "needs ok", "ai/claude/todo-t1"));

        // Unknown tools are still rejected. A section no longer stores one.
        assert!(conn.execute("UPDATE conversations SET tool = 'vim' WHERE todo_id = 't1'", []).is_err());
        conn.execute(
            "INSERT INTO conversations (todo_id, computer_id, cwd, tool, tmux_name, session_id)
             VALUES ('t2', 'contoso', '~/Repositories', 'codex', 'ai/codex/todo-t2', 'sess-1')",
            [],
        )
        .unwrap();

        // Foreign keys still hold on the rebuilt tables.
        assert!(conn.execute("DELETE FROM computers WHERE id = 'mac'", []).is_err());
        conn.execute("DELETE FROM todos WHERE id = 't1'", []).unwrap();
        let left: i64 = conn.query_row("SELECT COUNT(*) FROM conversations", [], |r| r.get(0)).unwrap();
        assert_eq!(left, 1, "deleting a todo still cascades to its conversation");
        let fk_on: i64 = conn.query_row("PRAGMA foreign_keys", [], |r| r.get(0)).unwrap();
        assert_eq!(fk_on, 1);
    }

    #[test]
    fn migrates_v7_results_as_unreviewed_and_preserves_conversations() {
        let db = TestDb::new("migrate-v8");
        {
            let pool = historical_pool(&db);
            let conn = pool.get().unwrap();
            conn.execute_batch(
                "INSERT INTO computers (id, name, hostname, username) VALUES ('mac', 'Mac', 'mac.local', 'me');
                 INSERT INTO todos (id, section, title) VALUES ('t', 'Sp', 'Existing result');
                 INSERT INTO conversations (id, todo_id, computer_id, cwd, tool, tmux_name, session_id, status)
                     VALUES ('c', 't', 'mac', '~/code', 'claude', 'ai/claude/todo-t', 's', 'idle');
                 ALTER TABLE conversations DROP COLUMN status_revision;
                 ALTER TABLE conversations DROP COLUMN reviewed;
                 PRAGMA user_version = 7;",
            ).unwrap();
        }
        let pool = historical_pool(&db);
        let conn = pool.get().unwrap();
        assert_eq!(user_version(&conn), 40);
        let result: (String, i64, bool) = conn.query_row(
            "SELECT status, status_revision, reviewed FROM conversations WHERE id = 'c'", [],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
        ).unwrap();
        assert_eq!(result, ("idle".into(), 0, false));
        assert_eq!(db.backups().len(), 1);
        let backup = Connection::open(&db.backups()[0]).unwrap();
        assert_eq!(user_version(&backup), 7);
        assert!(!column_exists(&backup, "conversations", "reviewed").unwrap());
        drop(conn);
        drop(pool);
        drop(historical_pool(&db));
        assert_eq!(db.backups().len(), 1, "reopening must not migrate again");
    }

    #[test]
    fn migrates_v8_event_ordering_without_resetting_reviewed_results() {
        let db = TestDb::new("migrate-v9");
        {
            let pool = historical_pool(&db);
            let conn = pool.get().unwrap();
            conn.execute_batch(
                "INSERT INTO computers (id, name, hostname, username) VALUES ('mac', 'Mac', 'mac.local', 'me');
                 INSERT INTO todos (id, section, title) VALUES ('t', 'Sp', 'Read result');
                 INSERT INTO conversations (id, todo_id, computer_id, cwd, tool, tmux_name, session_id, status, status_revision, reviewed)
                     VALUES ('c', 't', 'mac', '~/code', 'codex', 'ai/codex/todo-t', 's', 'idle', 7, 1);
                 ALTER TABLE conversations DROP COLUMN status_event_ns;
                 PRAGMA user_version = 8;",
            ).unwrap();
        }
        let pool = historical_pool(&db);
        let conn = pool.get().unwrap();
        assert_eq!(user_version(&conn), 40);
        let row: (i64, bool, Option<i64>) = conn.query_row(
            "SELECT status_revision, reviewed, status_event_ns FROM conversations WHERE id = 'c'", [],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        ).unwrap();
        assert_eq!(row, (7, true, None));
        assert_eq!(db.backups().len(), 1);
    }

    #[test]
    fn migrates_v9_turn_identity_without_resetting_reviewed_results() {
        let db = TestDb::new("migrate-v10");
        {
            let pool = historical_pool(&db);
            let conn = pool.get().unwrap();
            conn.execute_batch(
                "INSERT INTO computers (id, name, hostname, username) VALUES ('mac', 'Mac', 'mac.local', 'me');
                 INSERT INTO todos (id, section, title) VALUES ('t', 'Sp', 'Read result');
                 INSERT INTO conversations (id, todo_id, computer_id, cwd, tool, tmux_name, session_id, status, status_revision, reviewed, status_event_ns)
                     VALUES ('c', 't', 'mac', '~/code', 'claude', 'ai/claude/todo-t', 's', 'idle', 7, 1, 123);
                 ALTER TABLE conversations DROP COLUMN status_turn_ns;
                 PRAGMA user_version = 9;",
            ).unwrap();
        }
        let pool = historical_pool(&db);
        let conn = pool.get().unwrap();
        let row: (i64, bool, Option<i64>, Option<i64>) = conn.query_row(
            "SELECT status_revision, reviewed, status_event_ns, status_turn_ns FROM conversations WHERE id = 'c'", [],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
        ).unwrap();
        assert_eq!(row, (7, true, Some(123), None));
        assert_eq!(user_version(&conn), 40);
        assert_eq!(db.backups().len(), 1);
    }

    #[test]
    fn migrates_v10_todos_as_active_and_preserves_holds_on_restart() {
        let db = TestDb::new("migrate-v11");
        {
            let pool = historical_pool(&db);
            let conn = pool.get().unwrap();
            conn.execute_batch(
                "INSERT INTO todos (id, section, title, completed) VALUES ('t', 'Sp', 'Later', 0), ('done', 'I', 'Done', 1);
                 ALTER TABLE todos DROP COLUMN on_hold;
                 ALTER TABLE todos DROP COLUMN waiting;
                 PRAGMA user_version = 10;",
            ).unwrap();
        }
        {
            let pool = historical_pool(&db);
            let conn = pool.get().unwrap();
            let active: i64 = conn.query_row("SELECT COUNT(*) FROM todos WHERE on_hold = 0 AND waiting = 0", [], |r| r.get(0)).unwrap();
            assert_eq!(active, 2);
            assert_eq!(user_version(&conn), 40);
            assert_eq!(db.backups().len(), 1);
            conn.execute("UPDATE todos SET on_hold = 1 WHERE id = 't'", []).unwrap();
        }
        let pool = historical_pool(&db);
        let conn = pool.get().unwrap();
        let held: bool = conn.query_row("SELECT on_hold FROM todos WHERE id = 't'", [], |r| r.get(0)).unwrap();
        assert!(held);
        assert_eq!(db.backups().len(), 1);
    }

    #[test]
    fn fresh_database_gets_the_current_schema_without_a_backup() {
        let db = TestDb::new("migrate");
        let pool = historical_pool(&db);
        let conn = pool.get().unwrap();
        assert_eq!(user_version(&conn), 40);
        assert!(db.backups().is_empty());
        let sql = table_sql(&conn, "conversations").unwrap().unwrap();
        assert!(sql.contains("session_id") && !sql.contains("claude_session_id"), "{sql}");
        let sections = table_sql(&conn, "section_computers").unwrap().unwrap();
        assert!(!sections.contains("cwd") && !sections.contains("tool"), "{sections}");
        assert!(sql.contains("'codex'"), "{sql}");
        let index: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM sqlite_master WHERE type = 'index' AND name = 'conversations_session_id'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(index, 1);
    }

    #[test]
    fn unversioned_current_database_is_recognised_without_migrating() {
        // A database with the current tables but user_version 0.
        let db = TestDb::new("migrate");
        drop(historical_pool(&db));
        Connection::open(&db.path).unwrap().pragma_update(None, "user_version", 0).unwrap();
        let pool = historical_pool(&db);
        assert!(db.backups().is_empty());
        assert_eq!(user_version(&pool.get().unwrap()), 40);
    }

    /// The v11 memories table: no usage, pending or import columns, two sources.
    const V11_MEMORIES: &str = "CREATE TABLE memories (
        id TEXT PRIMARY KEY, project_id TEXT, todo_id TEXT, computer_id TEXT, tool TEXT, session_id TEXT,
        kind TEXT NOT NULL CHECK(kind IN ('decision','gotcha','open_thread','done','files_changed')),
        text TEXT NOT NULL, text_key TEXT NOT NULL, files TEXT NOT NULL DEFAULT '[]', confidence REAL,
        source TEXT NOT NULL DEFAULT 'extracted' CHECK(source IN ('extracted','manual')),
        pinned INTEGER NOT NULL DEFAULT 0, archived INTEGER NOT NULL DEFAULT 0,
        created_at TEXT NOT NULL DEFAULT (datetime('now')), updated_at TEXT NOT NULL DEFAULT (datetime('now')))";

    #[test]
    fn migrates_v11_to_v12_rebuilds_memories() {
        let db = TestDb::new("migrate");
        drop(historical_pool(&db));
        let conn = Connection::open(&db.path).unwrap();
        conn.execute_batch(&format!(
            "DROP TRIGGER IF EXISTS memories_fts_ai; DROP TRIGGER IF EXISTS memories_fts_ad; DROP TRIGGER IF EXISTS memories_fts_au;
             DROP TABLE IF EXISTS memories_fts; DROP TABLE IF EXISTS memory_active_days; DROP TABLE memories; {V11_MEMORIES};
             INSERT INTO memories (id, kind, text, text_key) VALUES ('m-done', 'done', 'Shipped the thing', 'shipped thing');
             INSERT INTO memories (id, kind, text, text_key, archived) VALUES ('m-old', 'gotcha', 'Old gotcha', 'old gotcha', 1);
             INSERT INTO memories (id, kind, text, text_key, created_at) VALUES ('m-live', 'decision', 'Use the zebrafish layout', 'zebrafish', '2026-10-01 10:00:00');
             PRAGMA user_version = 11;"
        ))
        .unwrap();
        drop(conn);

        let pool = historical_pool(&db);
        let conn = pool.get().unwrap();
        assert_eq!(user_version(&conn), 40);
        assert_eq!(db.backups().len(), 1, "migrating backs up first");
        let row = |id: &str| -> (i64, Option<String>) {
            conn.query_row("SELECT archived, archived_reason FROM memories WHERE id = ?1", params![id], |r| Ok((r.get(0)?, r.get(1)?)))
                .unwrap()
        };
        assert_eq!(row("m-done"), (1, Some("retired".into())));
        assert_eq!(row("m-old"), (1, Some("duplicate".into())));
        assert_eq!(row("m-live"), (0, None));
        let (aged_from, uses, today): (String, i64, String) = conn
            .query_row("SELECT aged_from, use_count, date('now','localtime') FROM memories WHERE id = 'm-live'", [], |r| {
                Ok((r.get(0)?, r.get(1)?, r.get(2)?))
            })
            .unwrap();
        assert_eq!(aged_from, today, "existing memories age from the migration day");
        assert_eq!(uses, 0);
        conn.execute("INSERT INTO memories (id, kind, text, text_key, source) VALUES ('m-imp', 'gotcha', 'x', 'x', 'claude-memory')", [])
            .unwrap();
        let hit: String = conn
            .query_row("SELECT m.id FROM memories_fts f JOIN memories m ON m.rowid = f.rowid WHERE memories_fts MATCH 'zebrafish'", [], |r| r.get(0))
            .unwrap();
        assert_eq!(hit, "m-live");
    }

    #[test]
    fn fresh_database_has_v12_memory_objects() {
        let db = TestDb::new("migrate");
        let pool = historical_pool(&db);
        let conn = pool.get().unwrap();
        assert!(table_sql(&conn, "memory_active_days").unwrap().is_some());
        assert!(table_sql(&conn, "memories_fts").unwrap().is_some());
        assert!(column_exists(&conn, "memories", "pending").unwrap());
        conn.execute("INSERT INTO memories (id, kind, text, text_key) VALUES ('a', 'gotcha', 'keychain prompt again', 'k')", []).unwrap();
        conn.execute("UPDATE memories SET text = 'signing team changed' WHERE id = 'a'", []).unwrap();
        let n: i64 = conn.query_row("SELECT COUNT(*) FROM memories_fts WHERE memories_fts MATCH 'signing'", [], |r| r.get(0)).unwrap();
        assert_eq!(n, 1, "the FTS index follows updates");
        let n: i64 = conn.query_row("SELECT COUNT(*) FROM memories_fts WHERE memories_fts MATCH 'keychain'", [], |r| r.get(0)).unwrap();
        assert_eq!(n, 0);
    }

    #[test]
    fn migrates_v12_to_v13_adds_scheduler_tables() {
        let db = TestDb::new("migrate");
        drop(historical_pool(&db));
        let conn = Connection::open(&db.path).unwrap();
        conn.execute_batch(
            "DROP TABLE IF EXISTS job_runs; DROP TABLE IF EXISTS jobs; DROP TABLE IF EXISTS scheduler_settings;
             PRAGMA user_version = 12;",
        )
        .unwrap();
        // A v12 todos table has no scheduled columns.
        if column_exists(&conn, "todos", "scheduled_job_id").unwrap() {
            conn.execute_batch("ALTER TABLE todos DROP COLUMN scheduled_job_id; ALTER TABLE todos DROP COLUMN scheduled_run_id;").unwrap();
        }
        drop(conn);
        let pool = historical_pool(&db);
        let conn = pool.get().unwrap();
        assert_eq!(user_version(&conn), 40);
        assert_eq!(db.backups().len(), 1, "migrating backs up first");
        for table in ["jobs", "job_runs", "scheduler_settings"] {
            assert!(table_sql(&conn, table).unwrap().is_some(), "{table}");
        }
        let settings: (i64, i64, i64) = conn
            .query_row("SELECT five_hour, weekly, pause_waiting FROM scheduler_settings WHERE id = 1", [], |r| {
                Ok((r.get(0)?, r.get(1)?, r.get(2)?))
            })
            .unwrap();
        assert_eq!(settings, (60, 80, 0));
        assert!(column_exists(&conn, "todos", "scheduled_job_id").unwrap());
        assert!(column_exists(&conn, "todos", "scheduled_run_id").unwrap());
    }

    #[test]
    fn fresh_database_has_v13_objects() {
        let db = TestDb::new("migrate");
        let pool = historical_pool(&db);
        let conn = pool.get().unwrap();
        assert_eq!(user_version(&conn), 40);
        assert!(table_sql(&conn, "jobs").unwrap().is_some());
        assert!(table_sql(&conn, "job_runs").unwrap().is_some());
        let n: i64 = conn.query_row("SELECT COUNT(*) FROM scheduler_settings", [], |r| r.get(0)).unwrap();
        assert_eq!(n, 1);
        assert!(column_exists(&conn, "todos", "scheduled_run_id").unwrap());
    }

    #[test]
    fn migrates_v13_to_v14_adds_ideas() {
        let db = TestDb::new("migrate");
        drop(historical_pool(&db));
        let conn = Connection::open(&db.path).unwrap();
        conn.execute_batch("DROP TABLE IF EXISTS ideas; PRAGMA user_version = 13;").unwrap();
        if column_exists(&conn, "job_runs", "note").unwrap() {
            conn.execute_batch("ALTER TABLE job_runs DROP COLUMN note;").unwrap();
        }
        drop(conn);
        let pool = historical_pool(&db);
        let conn = pool.get().unwrap();
        assert_eq!(user_version(&conn), 40);
        assert_eq!(db.backups().len(), 1);
        assert!(table_sql(&conn, "ideas").unwrap().is_some());
        assert!(column_exists(&conn, "job_runs", "note").unwrap());
    }

    #[test]
    fn v14_database_migrates_to_v15_with_watch_tables() {
        let db = TestDb::new("migrate");
        drop(historical_pool(&db));
        let conn = Connection::open(&db.path).unwrap();
        conn.execute_batch("DROP TABLE IF EXISTS watch_issues; DROP TABLE IF EXISTS watch_alerts; PRAGMA user_version = 14;").unwrap();
        drop(conn);
        let pool = historical_pool(&db);
        let conn = pool.get().unwrap();
        assert_eq!(user_version(&conn), 40);
        assert!(table_sql(&conn, "watch_issues").unwrap().is_some());
        assert!(table_sql(&conn, "watch_alerts").unwrap().is_some());
    }

    #[test]
    fn v15_migrates_to_v16_adding_columns() {
        let db = TestDb::new("migrate");
        drop(historical_pool(&db));
        let conn = Connection::open(&db.path).unwrap();
        conn.execute_batch("ALTER TABLE job_runs DROP COLUMN branch; ALTER TABLE watch_issues DROP COLUMN commits;
             ALTER TABLE computers DROP COLUMN watchers; PRAGMA user_version = 15;").unwrap();
        drop(conn);
        let pool = historical_pool(&db);
        let conn = pool.get().unwrap();
        assert_eq!(user_version(&conn), 40);
        assert!(column_exists(&conn, "job_runs", "branch").unwrap());
        assert!(column_exists(&conn, "watch_issues", "commits").unwrap());
        assert!(column_exists(&conn, "computers", "watchers").unwrap());
    }

    #[test]
    fn v16_migrates_to_v17_with_today_tables() {
        let db = TestDb::new("migrate");
        drop(historical_pool(&db));
        let conn = Connection::open(&db.path).unwrap();
        conn.execute_batch("DROP TABLE reminders; DROP TABLE people_pushes; DROP TABLE people; DROP TABLE today_settings;
             ALTER TABLE job_runs DROP COLUMN chosen_tool; PRAGMA user_version = 16;").unwrap();
        drop(conn);
        let pool = historical_pool(&db);
        let conn = pool.get().unwrap();
        assert_eq!(user_version(&conn), 40);
        for t in ["reminders", "people", "people_pushes", "today_settings"] {
            assert!(table_sql(&conn, t).unwrap().is_some(), "{t}");
        }
        assert!(column_exists(&conn, "job_runs", "chosen_tool").unwrap());
    }

    #[test]
    fn v17_migrates_to_v18_with_job_templates() {
        let db = TestDb::new("migrate");
        drop(historical_pool(&db));
        let conn = Connection::open(&db.path).unwrap();
        conn.execute_batch("ALTER TABLE computers DROP COLUMN job_templates; ALTER TABLE computers DROP COLUMN job_templates_at; PRAGMA user_version = 17;").unwrap();
        drop(conn);
        let pool = historical_pool(&db);
        let conn = pool.get().unwrap();
        assert_eq!(user_version(&conn), 40);
        assert!(column_exists(&conn, "computers", "job_templates").unwrap());
    }

    #[test]
    fn v18_migrates_to_v19_with_daily_updates() {
        let db = TestDb::new("migrate");
        drop(historical_pool(&db));
        let conn = Connection::open(&db.path).unwrap();
        conn.execute_batch(
            "DROP TABLE update_summaries; DROP TABLE update_reports; DROP TABLE project_updates;
             ALTER TABLE projects DROP COLUMN daily_updates; ALTER TABLE projects DROP COLUMN update_style;
             ALTER TABLE projects DROP COLUMN daily_updates_since; ALTER TABLE computers DROP COLUMN runner_seen_at;
             PRAGMA user_version = 18;",
        )
        .unwrap();
        drop(conn);
        let pool = historical_pool(&db);
        let conn = pool.get().unwrap();
        assert_eq!(user_version(&conn), 40);
        for t in ["update_summaries", "update_reports", "project_updates"] {
            assert!(table_sql(&conn, t).unwrap().is_some(), "{t}");
        }
        for (t, c) in [("projects", "daily_updates"), ("projects", "update_style"), ("projects", "daily_updates_since"), ("computers", "runner_seen_at")] {
            assert!(column_exists(&conn, t, c).unwrap(), "{t}.{c}");
        }
    }

    #[test]
    fn migrates_to_v21() {
        let db = TestDb::new("migrate");
        drop(historical_pool(&db));
        let conn = Connection::open(&db.path).unwrap();
        conn.execute_batch(
            "DROP TABLE weekly_job_tallies; DROP TABLE weekly_jobs; DROP TABLE weekly_recaps;
             DROP INDEX job_runs_untallied; ALTER TABLE job_runs DROP COLUMN tallied; PRAGMA user_version = 20;",
        )
        .unwrap();
        drop(conn);
        let pool = historical_pool(&db);
        let conn = pool.get().unwrap();
        assert_eq!(user_version(&conn), 40);
        for t in ["weekly_job_tallies", "weekly_jobs", "weekly_recaps"] {
            assert!(table_sql(&conn, t).unwrap().is_some(), "{t}");
        }
        assert!(column_exists(&conn, "job_runs", "tallied").unwrap());
        assert!(column_exists(&conn, "weekly_recaps", "project_name").unwrap());
        conn.execute("INSERT INTO weekly_recaps (week, project_id, written_at) VALUES ('w', 'p', 't')", []).unwrap();
        let (rw, stale): (i64, i64) = conn
            .query_row("SELECT rewrite_requested, stale FROM weekly_recaps", [], |r| Ok((r.get(0)?, r.get(1)?)))
            .unwrap();
        assert_eq!((rw, stale), (0, 0));
    }

    #[test]
    fn migrates_to_v22() {
        let db = TestDb::new("migrate");
        drop(historical_pool(&db));
        let conn = Connection::open(&db.path).unwrap();
        conn.execute_batch("DROP INDEX IF EXISTS job_runs_untallied; PRAGMA user_version = 21;").unwrap();
        drop(conn);
        let pool = historical_pool(&db);
        let conn = pool.get().unwrap();
        assert_eq!(user_version(&conn), 40);
        let sql: String = conn
            .query_row("SELECT sql FROM sqlite_master WHERE type = 'index' AND name = 'job_runs_untallied'", [], |r| r.get(0))
            .unwrap();
        assert!(sql.contains("WHERE tallied = 0"), "{sql}");
        // The tally's scan of unsettled runs uses it.
        let plan: Vec<String> = conn
            .prepare("EXPLAIN QUERY PLAN SELECT id FROM job_runs WHERE tallied = 0")
            .unwrap()
            .query_map([], |r| r.get(3))
            .unwrap()
            .collect::<rusqlite::Result<_>>()
            .unwrap();
        assert!(plan.iter().any(|p| p.contains("job_runs_untallied")), "{plan:?}");
    }

    #[test]
    fn migrates_to_v23() {
        let db = TestDb::new("migrate");
        drop(historical_pool(&db));
        let conn = Connection::open(&db.path).unwrap();
        conn.execute_batch(
            "ALTER TABLE projects DROP COLUMN worktrees; ALTER TABLE conversations DROP COLUMN worktree_source;
             ALTER TABLE conversations DROP COLUMN branch;
             ALTER TABLE conversations DROP COLUMN paused_kind; ALTER TABLE conversations DROP COLUMN paused_until; PRAGMA user_version = 22;",
        )
        .unwrap();
        drop(conn);
        let pool = historical_pool(&db);
        let conn = pool.get().unwrap();
        assert_eq!(user_version(&conn), 40);
        assert!(column_exists(&conn, "conversations", "paused_kind").unwrap());
        assert!(column_exists(&conn, "conversations", "paused_until").unwrap());
    }

    #[test]
    fn migrates_v23_adds_worktree_columns_with_worktrees_on() {
        let db = TestDb::new("migrate");
        drop(historical_pool(&db));
        let conn = Connection::open(&db.path).unwrap();
        conn.execute_batch(
            "ALTER TABLE projects DROP COLUMN worktrees; ALTER TABLE conversations DROP COLUMN worktree_source;
             ALTER TABLE conversations DROP COLUMN branch; PRAGMA user_version = 23;
             INSERT INTO projects (id, name, section, folder) VALUES ('p', 'p', 'P', '~/p');",
        )
        .unwrap();
        drop(conn);
        let pool = historical_pool(&db);
        let conn = pool.get().unwrap();
        assert_eq!(user_version(&conn), 40);
        assert!(column_exists(&conn, "conversations", "worktree_source").unwrap());
        assert!(column_exists(&conn, "conversations", "branch").unwrap());
        let on: i64 = conn.query_row("SELECT worktrees FROM projects WHERE id = 'p'", [], |r| r.get(0)).unwrap();
        assert_eq!(on, 1);
    }

    #[test]
    fn v41_removes_sections_and_preserves_project_relationships() {
        let db = TestDb::new("remove-sections");
        {
            let pool = historical_pool(&db);
            let conn = pool.get().unwrap();
            conn.execute_batch(
                "INSERT INTO computers (id, name, hostname, username) VALUES ('host', 'Host', 'host', 'me');
                 INSERT INTO section_computers (section, computer_id) VALUES ('P', 'host');
                 INSERT INTO projects (id, name, section, folder) VALUES ('project', 'App', 'P', '~/app');
                 INSERT INTO todos (id, section, title, project_id) VALUES ('todo', 'P', 'Task', 'project');
                 INSERT INTO push_muted_projects (project_id) VALUES ('project');",
            ).unwrap();
        }
        for _ in 0..2 {
            let pool = db.pool();
            let conn = pool.get().unwrap();
            assert_eq!(user_version(&conn), SCHEMA_VERSION);
            assert!(column_exists(&conn, "watch_issues", "investigation_expires_at").unwrap());
            assert!(!column_exists(&conn, "projects", "section").unwrap());
            assert!(!column_exists(&conn, "todos", "section").unwrap());
            assert!(table_sql(&conn, "section_computers").unwrap().is_none());
            assert!(!conn.prepare("PRAGMA foreign_key_check").unwrap().exists([]).unwrap());
            let computer: String = conn.query_row(
                "SELECT computer_id FROM project_computers WHERE project_id = 'project'", [], |row| row.get(0),
            ).unwrap();
            assert_eq!(computer, "host");
            assert!(crate::push::store::is_muted(&conn, "todo").unwrap());
        }
        assert_eq!(db.backups().len(), 1);
    }

    #[test]
    fn v43_extends_agent_checks_and_preserves_rows_and_indexes() {
        let db = TestDb::new("antigravity-tools");
        drop(init_pool_through(&db.path, 42));
        {
            let conn = Connection::open(&db.path).unwrap();
            crate::test_support::seed_computers(&conn);
            conn.execute_batch(
                "INSERT INTO todos (id, title) VALUES ('task', 'Task');
                 INSERT INTO conversations (id, todo_id, computer_id, cwd, tool, tmux_name, session_id)
                    VALUES ('prior', 'task', 'mac', '~/app', 'codex', 'ai/codex/todo-prior', 'prior');
                 INSERT INTO sessions (tool, session_id, computer_id, cwd)
                    VALUES ('codex', 'prior', 'mac', '~/app');
                 CREATE INDEX v43_fixture_index ON conversations(cwd);
                 PRAGMA writable_schema=ON;",
            ).unwrap();
            conn.execute(
                "UPDATE sqlite_master SET sql=replace(sql, ?1, ?2) WHERE name IN ('conversations', 'sessions')",
                params![TOOLS_SQL, "('claude','codex','cursor')"],
            ).unwrap();
            conn.execute_batch("PRAGMA writable_schema=OFF;").unwrap();
        }
        let pool = db.pool();
        let conn = pool.get().unwrap();
        assert_eq!(user_version(&conn), SCHEMA_VERSION);
        conn.execute_batch(
            "INSERT INTO conversations (id, todo_id, computer_id, cwd, tool, tmux_name, session_id)
                VALUES ('new', 'task', 'mac', '~/app', 'antigravity', 'ai/antigravity/todo-new', 'new');
             INSERT INTO sessions (tool, session_id, computer_id, cwd)
                VALUES ('antigravity', 'new', 'mac', '~/app');",
        ).unwrap();
        for name in ["conversations", "sessions"] {
            let count: i64 = conn.query_row(&format!("SELECT COUNT(*) FROM {name}"), [], |r| r.get(0)).unwrap();
            assert_eq!(count, 2);
        }
        assert!(conn.prepare("SELECT 1 FROM sqlite_master WHERE name='v43_fixture_index'").unwrap().exists([]).unwrap());
        assert!(!conn.prepare("PRAGMA foreign_key_check").unwrap().exists([]).unwrap());
    }

    #[test]
    fn v39_preserves_section_mutes_for_existing_projects_and_projectless_todos() {
        let db = TestDb::new("migrate");
        drop(historical_pool(&db));
        let conn = Connection::open(&db.path).unwrap();
        crate::test_support::seed_computers(&conn);
        conn.execute("INSERT INTO section_computers (section, computer_id) VALUES ('P', 'mac')", []).unwrap();
        conn.execute_batch(
            "DROP TABLE push_muted_projects;
             ALTER TABLE today_settings DROP COLUMN assistant_computer_id;
             CREATE TABLE push_muted_sections (section TEXT PRIMARY KEY);
             PRAGMA user_version = 38;
             INSERT INTO projects (id, name, section, folder) VALUES
                 ('muted', 'App', 'Si', '~/app'), ('unmuted', 'Other', 'P', '~/other');
             INSERT INTO todos (id, title, section, project_id) VALUES
                 ('project-todo', 'Task', 'Si', 'muted'), ('loose-todo', 'Loose task', 'Si', NULL);
             INSERT INTO push_muted_sections (section) VALUES ('Si');",
        ).unwrap();
        drop(conn);

        let pool = historical_pool(&db);
        let conn = pool.get().unwrap();
        assert_eq!(user_version(&conn), 40);
        assert!(table_sql(&conn, "push_muted_sections").unwrap().is_none());
        let computer: String = conn.query_row(
            "SELECT assistant_computer_id FROM today_settings WHERE id = 1", [], |row| row.get(0),
        ).unwrap();
        assert_eq!(computer, "mac");
        let settings = crate::push::store::load_settings(&conn).unwrap();
        assert_eq!(settings.muted_project_ids, vec!["muted"]);
        assert_eq!(settings.muted_todo_ids, vec!["loose-todo"]);
        assert!(crate::push::store::is_muted(&conn, "project-todo").unwrap());
        assert!(crate::push::store::is_muted(&conn, "loose-todo").unwrap());
    }

    #[test]
    fn v37_preserves_project_computers_from_legacy_sections() {
        let db = TestDb::new("migrate");
        drop(historical_pool(&db));
        let conn = Connection::open(&db.path).unwrap();
        conn.execute_batch(
            "DROP VIEW project_computers;
             DROP INDEX projects_computer;
             DROP TABLE projects;
             CREATE TABLE projects (
                 id TEXT PRIMARY KEY, name TEXT NOT NULL, section TEXT NOT NULL, folder TEXT NOT NULL,
                 UNIQUE(section, folder)
             );
             PRAGMA user_version = 36;",
        ).unwrap();
        crate::test_support::seed_computers(&conn);
        conn.execute("INSERT INTO section_computers (section, computer_id) VALUES ('Si', 'mac')", []).unwrap();
        conn.execute("INSERT INTO projects (id, name, section, folder) VALUES ('p', 'app', 'Si', '~/app')", []).unwrap();
        drop(conn);

        let pool = historical_pool(&db);
        let conn = pool.get().unwrap();
        assert_eq!(user_version(&conn), 40);
        let stored: String = conn.query_row("SELECT computer_id FROM projects WHERE id = 'p'", [], |r| r.get(0)).unwrap();
        assert_eq!(stored, "mac");
        conn.execute("DELETE FROM section_computers WHERE section = 'Si'", []).unwrap();
        let routed: String = conn.query_row("SELECT computer_id FROM project_computers WHERE project_id = 'p'", [], |r| r.get(0)).unwrap();
        assert_eq!(routed, stored);
    }

    #[test]
    fn migrates_to_v27() {
        let db = TestDb::new("migrate");
        drop(historical_pool(&db));
        let conn = Connection::open(&db.path).unwrap();
        for (column, _) in V27_COLUMNS {
            conn.execute_batch(&format!("ALTER TABLE conversations DROP COLUMN {column};")).unwrap();
        }
        conn.execute_batch("PRAGMA user_version = 26;").unwrap();
        drop(conn);
        let pool = historical_pool(&db);
        let conn = pool.get().unwrap();
        assert_eq!(user_version(&conn), 40);
        for (column, _) in V27_COLUMNS {
            assert!(column_exists(&conn, "conversations", column).unwrap(), "{column}");
        }
    }

    #[test]
    fn schema_version_sniffs_v22() {
        let db = TestDb::new("migrate");
        drop(historical_pool(&db));
        let conn = Connection::open(&db.path).unwrap();
        conn.execute_batch("PRAGMA user_version = 0;").unwrap();
        assert_eq!(schema_version(&conn).unwrap(), 40);
        conn.execute_batch("ALTER TABLE review_items DROP COLUMN published_at;").unwrap();
        assert_eq!(schema_version(&conn).unwrap(), 31);
        conn.execute_batch("ALTER TABLE conversations DROP COLUMN worktree_base;").unwrap();
        assert_eq!(schema_version(&conn).unwrap(), 30);
        conn.execute_batch("DROP TABLE review_items; DROP TABLE reviews;").unwrap();
        assert_eq!(schema_version(&conn).unwrap(), 29);
        conn.execute_batch("ALTER TABLE conversations DROP COLUMN pr_url;").unwrap();
        assert_eq!(schema_version(&conn).unwrap(), 28);
        conn.execute_batch(
            "DROP TRIGGER conversations_session_todo_ai; DROP TRIGGER conversations_session_todo_au; DROP TABLE session_todos;",
        )
        .unwrap();
        assert_eq!(schema_version(&conn).unwrap(), 27);
        conn.execute_batch("ALTER TABLE conversations DROP COLUMN resume_lease_until;").unwrap();
        assert_eq!(schema_version(&conn).unwrap(), 26);
        conn.execute_batch("DROP TABLE session_worker_days; DROP TABLE session_workers;").unwrap();
        assert_eq!(schema_version(&conn).unwrap(), 25);
        conn.execute_batch("DROP TABLE computer_health;").unwrap();
        assert_eq!(schema_version(&conn).unwrap(), 24);
        conn.execute_batch("ALTER TABLE conversations DROP COLUMN worktree_source;").unwrap();
        assert_eq!(schema_version(&conn).unwrap(), 23);
        conn.execute_batch("ALTER TABLE conversations DROP COLUMN paused_until;").unwrap();
        assert_eq!(schema_version(&conn).unwrap(), 22);
        conn.execute_batch("DROP INDEX job_runs_untallied;").unwrap();
        assert_eq!(schema_version(&conn).unwrap(), 21);
    }

    #[test]
    fn migrates_to_v30() {
        let db = TestDb::new("migrate");
        drop(historical_pool(&db));
        let conn = Connection::open(&db.path).unwrap();
        conn.execute_batch("DROP TABLE review_items; DROP TABLE reviews; PRAGMA user_version = 29;").unwrap();
        drop(conn);
        let pool = historical_pool(&db);
        let conn = pool.get().unwrap();
        assert_eq!(user_version(&conn), 40);
        assert!(column_exists(&conn, "review_items", "published_at").unwrap());
        assert!(table_sql(&conn, "reviews").unwrap().is_some());
        assert!(table_sql(&conn, "review_items").unwrap().is_some());
    }

    #[test]
    fn migrates_to_v25() {
        let db = TestDb::new("migrate");
        drop(historical_pool(&db));
        let conn = Connection::open(&db.path).unwrap();
        conn.execute_batch("DROP TABLE computer_health; PRAGMA user_version = 24;").unwrap();
        drop(conn);
        let pool = historical_pool(&db);
        let conn = pool.get().unwrap();
        assert_eq!(user_version(&conn), 40);
        assert!(table_sql(&conn, "computer_health").unwrap().is_some());
    }

    #[test]
    fn migrates_to_v28_records_linked_sessions() {
        let db = TestDb::new("migrate");
        drop(historical_pool(&db));
        let conn = Connection::open(&db.path).unwrap();
        conn.execute_batch(
            "DROP TRIGGER conversations_session_todo_ai; DROP TRIGGER conversations_session_todo_au;
             DROP TABLE session_todos;
             INSERT INTO computers (id, name, hostname, username) VALUES ('m', 'm', 'h', 'u');
             INSERT INTO todos (id, section, title) VALUES ('t', 'Si', 'x');
             INSERT INTO conversations (id, todo_id, computer_id, cwd, tool, tmux_name, session_id) VALUES
                 ('c1', 't', 'm', '~', 'claude', 'a', 's1'), ('c2', 't', 'm', '~', 'codex', 'b', NULL);
             PRAGMA user_version = 27;",
        )
        .unwrap();
        drop(conn);
        let pool = historical_pool(&db);
        let conn = pool.get().unwrap();
        assert_eq!(user_version(&conn), 40);
        let rows: Vec<(String, String)> = conn
            .prepare("SELECT session_id, conversation_id FROM session_todos")
            .unwrap()
            .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))
            .unwrap()
            .collect::<rusqlite::Result<_>>()
            .unwrap();
        assert_eq!(rows, vec![("s1".to_string(), "c1".to_string())]);
    }

    #[test]
    fn migrates_to_v26() {
        let db = TestDb::new("migrate");
        drop(historical_pool(&db));
        let conn = Connection::open(&db.path).unwrap();
        conn.execute_batch(
            "DROP TABLE session_models; DROP TABLE session_worker_days; DROP TABLE session_workers;
             ALTER TABLE sessions DROP COLUMN copied_entries_skipped; PRAGMA user_version = 25;",
        )
        .unwrap();
        drop(conn);
        let pool = historical_pool(&db);
        let conn = pool.get().unwrap();
        assert_eq!(user_version(&conn), 40);
        for table in ["session_workers", "session_worker_days", "session_models"] {
            assert!(table_sql(&conn, table).unwrap().is_some(), "{table}");
        }
        assert!(column_exists(&conn, "sessions", "copied_entries_skipped").unwrap());
        drop(conn);
        drop(pool);
        // A second start changes nothing.
        assert_eq!(user_version(&historical_pool(&db).get().unwrap()), 40);
    }

    #[test]
    fn migrates_to_v29() {
        let db = TestDb::new("migrate");
        drop(historical_pool(&db));
        let conn = Connection::open(&db.path).unwrap();
        conn.execute_batch(
            "ALTER TABLE conversations DROP COLUMN pr_url; ALTER TABLE conversations DROP COLUMN pr_state;
             PRAGMA user_version = 0;",
        )
        .unwrap();
        assert_eq!(schema_version(&conn).unwrap(), 28, "sniffed without the PR columns");
        conn.execute_batch("PRAGMA user_version = 28;").unwrap();
        drop(conn);
        let pool = historical_pool(&db);
        let conn = pool.get().unwrap();
        assert_eq!(user_version(&conn), 40);
        for column in ["pr_url", "pr_state"] {
            assert!(column_exists(&conn, "conversations", column).unwrap(), "{column}");
        }
        conn.execute_batch("PRAGMA user_version = 0;").unwrap();
        assert_eq!(schema_version(&conn).unwrap(), 40);
    }

    #[test]
    fn migrates_to_v31() {
        let db = TestDb::new("migrate");
        drop(historical_pool(&db));
        let conn = Connection::open(&db.path).unwrap();
        conn.execute_batch(
            "ALTER TABLE conversations DROP COLUMN model; ALTER TABLE conversations DROP COLUMN worktree_base;
             ALTER TABLE todos DROP COLUMN main_conversation_id; PRAGMA user_version = 30;",
        )
        .unwrap();
        drop(conn);
        let pool = historical_pool(&db);
        let conn = pool.get().unwrap();
        assert_eq!(user_version(&conn), 40);
        for (table, column) in [("conversations", "model"), ("conversations", "worktree_base"), ("todos", "main_conversation_id")] {
            assert!(column_exists(&conn, table, column).unwrap(), "{table}.{column}");
        }
        conn.execute_batch("PRAGMA user_version = 0;").unwrap();
        assert_eq!(schema_version(&conn).unwrap(), 40);
    }

    #[test]
    fn migrates_to_v33() {
        let db = TestDb::new("migrate");
        drop(historical_pool(&db));
        let conn = Connection::open(&db.path).unwrap();
        conn.execute_batch("ALTER TABLE conversations DROP COLUMN workers; PRAGMA user_version = 0;").unwrap();
        assert_eq!(schema_version(&conn).unwrap(), 32, "sniffed without the workers column");
        conn.execute_batch("PRAGMA user_version = 32;").unwrap();
        drop(conn);
        let pool = historical_pool(&db);
        let conn = pool.get().unwrap();
        assert_eq!(user_version(&conn), 40);
        assert!(column_exists(&conn, "conversations", "workers").unwrap());
    }

    #[test]
    fn migrates_v43_to_v44_adds_push_sound() {
        let db = TestDb::new("migrate");
        drop(init_pool_through(&db.path, 43));
        let conn = Connection::open(&db.path).unwrap();
        if column_exists(&conn, "push_devices", "sound").unwrap() {
            conn.execute_batch("ALTER TABLE push_devices DROP COLUMN sound;").unwrap();
        }
        conn.execute_batch("PRAGMA user_version = 43;").unwrap();
        drop(conn);
        let pool = init_pool_through(&db.path, 44);
        let conn = pool.get().unwrap();
        assert_eq!(user_version(&conn), 44);
        assert!(column_exists(&conn, "push_devices", "sound").unwrap());
    }

    #[test]
    fn migrates_v44_to_v45_adds_pending_approval() {
        let db = TestDb::new("migrate-45");
        drop(init_pool_through(&db.path, 44));
        let conn = Connection::open(&db.path).unwrap();
        if column_exists(&conn, "conversations", "pending_approval").unwrap() {
            conn.execute_batch("ALTER TABLE conversations DROP COLUMN pending_approval;").unwrap();
        }
        conn.execute_batch("PRAGMA user_version = 44;").unwrap();
        drop(conn);
        let pool = init_pool_through(&db.path, 45);
        let conn = pool.get().unwrap();
        assert_eq!(user_version(&conn), 45);
        assert!(column_exists(&conn, "conversations", "pending_approval").unwrap());
    }

    #[test]
    fn migrates_v33_to_v34() {
        let db = TestDb::new("migrate");
        drop(historical_pool(&db));
        let conn = Connection::open(&db.path).unwrap();
        conn.execute_batch(
            "PRAGMA foreign_keys=OFF; INSERT INTO job_runs (id, job_id, due_at, state) VALUES ('old', 'j', datetime('now'), 'done');
             DROP INDEX job_runs_group; DROP TABLE idea_findings; DROP TABLE run_groups;
             ALTER TABLE job_runs DROP COLUMN group_id; ALTER TABLE job_runs DROP COLUMN attempt_tool;
             ALTER TABLE job_runs DROP COLUMN attempt_model; ALTER TABLE job_runs DROP COLUMN conversation_id;
             ALTER TABLE job_runs DROP COLUMN retry_of; ALTER TABLE ideas DROP COLUMN group_id;
             ALTER TABLE computers DROP COLUMN tools; ALTER TABLE computers DROP COLUMN tools_at;
             PRAGMA user_version = 0;",
        )
        .unwrap();
        assert_eq!(schema_version(&conn).unwrap(), 33, "sniffed without the research groups");
        conn.execute_batch("PRAGMA user_version = 33;").unwrap();
        drop(conn);
        let pool = historical_pool(&db);
        let conn = pool.get().unwrap();
        assert_eq!(user_version(&conn), 40);
        for (table, column) in [
            ("job_runs", "group_id"),
            ("job_runs", "attempt_tool"),
            ("job_runs", "attempt_model"),
            ("job_runs", "conversation_id"),
            ("job_runs", "retry_of"),
            ("ideas", "group_id"),
            ("computers", "tools"),
            ("computers", "tools_at"),
        ] {
            assert!(column_exists(&conn, table, column).unwrap(), "{table}.{column}");
        }
        assert!(table_sql(&conn, "run_groups").unwrap().is_some() && table_sql(&conn, "idea_findings").unwrap().is_some());
        let state: String = conn.query_row("SELECT state FROM job_runs WHERE id = 'old'", [], |r| r.get(0)).unwrap();
        assert_eq!(state, "done");
    }

    #[test]
    fn v21_marks_old_settled_runs_tallied_but_not_this_weeks() {
        let db = TestDb::new("migrate");
        drop(historical_pool(&db));
        let conn = Connection::open(&db.path).unwrap();
        conn.execute_batch(
            "PRAGMA foreign_keys=OFF; DROP INDEX job_runs_untallied; ALTER TABLE job_runs DROP COLUMN tallied; PRAGMA user_version = 20;",
        )
        .unwrap();
        let now = chrono::Utc::now();
        let old = crate::scheduler::sql_time(now - chrono::Duration::days(20));
        let recent = crate::scheduler::sql_time(now);
        for (id, due, state) in [("a", &old, "done"), ("b", &recent, "done"), ("c", &old, "due")] {
            conn.execute(
                "INSERT INTO job_runs (id, job_id, due_at, state) VALUES (?1, 'j', ?2, ?3)",
                params![id, due, state],
            )
            .unwrap();
        }
        drop(conn);
        let pool = historical_pool(&db);
        let conn = pool.get().unwrap();
        let tallied = |id: &str| -> i64 {
            conn.query_row("SELECT tallied FROM job_runs WHERE id = ?1", params![id], |r| r.get(0)).unwrap()
        };
        assert_eq!((tallied("a"), tallied("b"), tallied("c")), (1, 0, 0));
    }

    #[test]
    fn fresh_database_has_v14_objects() {
        let db = TestDb::new("migrate");
        let pool = historical_pool(&db);
        let conn = pool.get().unwrap();
        assert_eq!(user_version(&conn), 40);
        assert!(table_sql(&conn, "ideas").unwrap().is_some());
        assert!(column_exists(&conn, "job_runs", "note").unwrap());
    }

    #[test]
    fn schema_version_classifies_unversioned_databases() {
        let conn = Connection::open_in_memory().unwrap();
        assert_eq!(schema_version(&conn).unwrap(), 0);
        conn.execute_batch(V1_SCHEMA).unwrap();
        assert_eq!(schema_version(&conn).unwrap(), 1);
        conn.pragma_update(None, "user_version", 5).unwrap();
        assert_eq!(schema_version(&conn).unwrap(), 5, "a stored version wins over sniffing");
    }
}
