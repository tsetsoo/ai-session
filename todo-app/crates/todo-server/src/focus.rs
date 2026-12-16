use std::{collections::HashSet, error::Error};

use actix_web::{web, HttpResponse};
use rusqlite::{params, Connection, OptionalExtension, TransactionBehavior};
use serde::{Deserialize, Serialize};
use serde_json::json;

use crate::{
    auth::{forbidden, RequestScope, ResourceScope},
    broadcast::Broadcaster,
    daily::valid_date,
    db::DbPool,
};

type FocusResult<T> = Result<T, Box<dyn Error>>;

#[derive(Clone, Copy, Deserialize, Serialize, PartialEq)]
#[serde(rename_all = "snake_case")]
enum Size {
    Small,
    Medium,
    Big,
}

impl Size {
    fn points(self) -> u32 {
        match self {
            Self::Small => 3,
            Self::Medium => 4,
            Self::Big => 6,
        }
    }
}

#[derive(Clone, Deserialize, Serialize)]
struct Entry {
    todo_id: String,
    outcome: String,
    size: Size,
    next_action: String,
    done: bool,
    #[serde(default)]
    deferred: bool,
}

#[derive(Default, Deserialize, Serialize)]
pub struct Plan {
    day: String,
    revision: u64,
    entries: Vec<Entry>,
    main_todo_id: Option<String>,
    active_todo_id: Option<String>,
    closed: bool,
    #[serde(skip_deserializing, skip_serializing_if = "std::ops::Not::not")]
    scoped: bool,
}

fn read_plan(conn: &Connection, date: &str, previous: bool) -> FocusResult<Plan> {
    let sql = if previous {
        "SELECT plan FROM focus_plans
         WHERE date < ?1 AND json_array_length(plan, '$.entries') > 0
         ORDER BY date DESC LIMIT 1"
    } else {
        "SELECT plan FROM focus_plans WHERE date = ?1"
    };
    let data: Option<String> = conn.query_row(sql, [date], |row| row.get(0)).optional()?;
    Ok(data
        .map(|data| serde_json::from_str(&data))
        .transpose()?
        .unwrap_or_else(|| Plan {
            day: date.to_owned(),
            ..Plan::default()
        }))
}

fn valid_day(date: &str) -> bool {
    date.is_ascii() && valid_date(date)
}

fn can_access(conn: &Connection, scope: &ResourceScope, id: &str) -> rusqlite::Result<bool> {
    let project: Option<Option<String>> = conn
        .query_row("SELECT project_id FROM todos WHERE id = ?1", [id], |row| {
            row.get(0)
        })
        .optional()?;
    Ok(project.is_some_and(|project| scope.allows_todo(id, project.as_deref())))
}

fn partition_entries(
    conn: &Connection,
    scope: &ResourceScope,
    entries: Vec<Entry>,
) -> rusqlite::Result<(Vec<Entry>, Vec<Entry>)> {
    let mut visible = Vec::new();
    let mut hidden = Vec::new();
    for entry in entries {
        if can_access(conn, scope, &entry.todo_id)? {
            visible.push(entry);
        } else {
            hidden.push(entry);
        }
    }
    Ok((visible, hidden))
}

fn clear_unavailable_selections(plan: &mut Plan) {
    if !plan
        .entries
        .iter()
        .any(|entry| Some(&entry.todo_id) == plan.main_todo_id.as_ref() && !entry.deferred)
    {
        plan.main_todo_id = None;
    }
    if !plan.entries.iter().any(|entry| {
        Some(&entry.todo_id) == plan.active_todo_id.as_ref() && !entry.deferred && !entry.done
    }) {
        plan.active_todo_id = None;
    }
}

fn visible_plan(
    conn: &Connection,
    scope: Option<&ResourceScope>,
    mut plan: Plan,
) -> rusqlite::Result<Plan> {
    if let Some(scope) = scope {
        plan.entries = partition_entries(conn, scope, plan.entries)?.0;
        clear_unavailable_selections(&mut plan);
        plan.scoped = true;
    }
    Ok(plan)
}

pub async fn list_days(pool: web::Data<DbPool>, scope: RequestScope) -> HttpResponse {
    let result = (|| -> FocusResult<Vec<String>> {
        let mut conn = pool.get()?;
        let tx = conn.transaction()?;
        if let Some(scope) = scope {
            let scope = scope.resolve_projects(&tx)?;
            let mut stmt = tx.prepare("SELECT plan FROM focus_plans ORDER BY date DESC")?;
            let plans = stmt.query_map([], |row| row.get::<_, String>(0))?;
            let mut dates = Vec::new();
            for plan in plans {
                let plan = visible_plan(&tx, Some(&scope), serde_json::from_str(&plan?)?)?;
                if !plan.entries.is_empty() {
                    dates.push(plan.day);
                }
            }
            Ok(dates)
        } else {
            let mut stmt = tx.prepare("SELECT date FROM focus_plans ORDER BY date DESC")?;
            let dates = stmt.query_map([], |row| row.get::<_, String>(0))?;
            Ok(dates.collect::<rusqlite::Result<_>>()?)
        }
    })();
    match result {
        Ok(dates) => HttpResponse::Ok().json(dates),
        Err(error) => server_error(error),
    }
}

pub async fn get(
    pool: web::Data<DbPool>,
    date: web::Path<String>,
    scope: RequestScope,
) -> HttpResponse {
    if !valid_day(&date) {
        return HttpResponse::BadRequest().json(json!({"error": "Invalid focus date."}));
    }

    let result = (|| -> FocusResult<_> {
        let mut conn = pool.get()?;
        let tx = conn.transaction()?;
        let scope = scope.map(|scope| scope.resolve_projects(&tx)).transpose()?;
        let plan = visible_plan(&tx, scope.as_ref(), read_plan(&tx, &date, false)?)?;
        let previous = visible_plan(&tx, scope.as_ref(), read_plan(&tx, &date, true)?)?;
        let candidates: Vec<_> = previous
            .entries
            .into_iter()
            .filter(|entry| !entry.done)
            .collect();
        Ok(json!({"plan": plan, "candidates": candidates}))
    })();
    match result {
        Ok(response) => HttpResponse::Ok().json(response),
        Err(error) => server_error(error),
    }
}

fn server_error(error: Box<dyn Error>) -> HttpResponse {
    eprintln!("Focus plan: {error:#}");
    HttpResponse::InternalServerError()
        .json(json!({"error": "Could not read or save the focus plan."}))
}

fn invalid_plan(plan: &Plan) -> bool {
    let mut ids = HashSet::new();
    plan.entries.iter().any(|entry| {
        (entry.done && entry.deferred)
            || !ids.insert(&entry.todo_id)
            || entry.outcome.trim().is_empty()
            || entry.outcome.chars().count() > 500
            || entry.next_action.chars().count() > 500
    }) || plan
        .entries
        .iter()
        .filter(|entry| !entry.deferred)
        .map(|entry| entry.size.points())
        .sum::<u32>()
        > 36
        || plan.main_todo_id.as_ref().is_some_and(|id| {
            !plan
                .entries
                .iter()
                .any(|entry| &entry.todo_id == id && !entry.deferred)
        })
        || plan.active_todo_id.as_ref().is_some_and(|id| {
            plan.closed
                || !plan
                    .entries
                    .iter()
                    .any(|entry| &entry.todo_id == id && !entry.done && !entry.deferred)
        })
}

pub async fn put(
    pool: web::Data<DbPool>,
    date: web::Path<String>,
    body: web::Json<Plan>,
    broadcaster: web::Data<Broadcaster>,
    scope: RequestScope,
) -> HttpResponse {
    let mut plan = body.into_inner();
    if !valid_day(&date) || plan.day != date.as_str() || invalid_plan(&plan) {
        return HttpResponse::BadRequest()
            .json(json!({"error": "Invalid focus plan or capacity above 36 points."}));
    }

    let result = (|| -> FocusResult<_> {
        let mut conn = pool.get()?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let saved = read_plan(&tx, &date, false)?;
        let scope = scope.map(|scope| scope.resolve_projects(&tx)).transpose()?;
        if plan.revision != saved.revision {
            return Ok(HttpResponse::Conflict().json(json!({
                "error": "The plan changed on another device. Review the refreshed plan and try again."
            })));
        }

        if let Some(scope) = &scope {
            if saved.closed {
                return Ok(
                    HttpResponse::Conflict().json(json!({"error": "The focus plan is closed."}))
                );
            }
            for entry in &plan.entries {
                if !can_access(&tx, scope, &entry.todo_id)? {
                    return Ok(forbidden(
                        "The plan includes a todo outside this account's grants.",
                    ));
                }
            }
            // A scoped client replaces only the entries it can see. Day-level controls
            // belong to the full-access account, even when their selected todo is visible.
            let mut requested = std::mem::take(&mut plan.entries);
            for entry in &saved.entries {
                if !can_access(&tx, scope, &entry.todo_id)? {
                    plan.entries.push(entry.clone());
                } else if let Some(index) = requested
                    .iter()
                    .position(|updated| updated.todo_id == entry.todo_id)
                {
                    plan.entries.push(requested.remove(index));
                }
            }
            plan.entries.append(&mut requested);
            plan.closed = saved.closed;
            plan.main_todo_id = saved.main_todo_id.clone();
            plan.active_todo_id = saved.active_todo_id.clone();
            clear_unavailable_selections(&mut plan);
            if invalid_plan(&plan) {
                return Ok(HttpResponse::BadRequest().json(
                    json!({"error": "The shared focus plan exceeds its 36-point capacity."}),
                ));
            }
        }

        for entry in saved.entries.iter().filter(|entry| entry.done) {
            if !plan.entries.iter().any(|updated| {
                updated.todo_id == entry.todo_id && updated.done && updated.size == entry.size
            }) {
                return Ok(HttpResponse::BadRequest().json(json!({
                    "error": "Finished work still counts toward today's capacity."
                })));
            }
        }

        for entry in &plan.entries {
            if saved.entries.iter().any(|old| old.todo_id == entry.todo_id) {
                continue;
            }
            let eligible: bool = tx.query_row(
                "SELECT EXISTS(SELECT 1 FROM todos WHERE id = ?1 AND completed = 0)",
                [&entry.todo_id],
                |row| row.get(0),
            )?;
            if !eligible {
                return Ok(HttpResponse::BadRequest().json(json!({
                    "error": "Only existing, unfinished todos can be added to the plan."
                })));
            }
        }

        plan.revision += 1;
        tx.execute(
            "INSERT INTO focus_plans (date, plan) VALUES (?1, ?2)
             ON CONFLICT(date) DO UPDATE SET plan = excluded.plan",
            params![date.as_str(), serde_json::to_string(&plan)?],
        )?;
        let response = visible_plan(&tx, scope.as_ref(), plan)?;
        tx.commit()?;
        broadcaster.send();
        Ok(HttpResponse::Ok().json(response))
    })();

    result.unwrap_or_else(server_error)
}

#[cfg(test)]
mod tests {
    use actix_web::http::StatusCode;
    use serde_json::json;

    use crate::test_support::{get, pool, put};

    #[actix_web::test]
    async fn capacity_carryover_and_concurrent_changes() {
        let (_db, pool) = pool("daily-focus");
        let conn = pool.get().unwrap();
        for index in 0..7 {
            conn.execute(
                "INSERT INTO todos (id, title) VALUES (?1, 'Focus test')",
                [index.to_string()],
            )
            .unwrap();
        }

        let today = "/api/today/focus/2026-12-15";
        let tomorrow = "/api/today/focus/2026-12-16";
        let (_, empty) = get(&pool, today).await;
        assert_eq!(empty["plan"]["revision"], 0);
        assert_eq!(empty["plan"]["day"], "2026-12-15");

        let mut plan = empty["plan"].clone();
        plan["entries"] = json!((0..7)
            .map(|id| json!({
                "todo_id": id.to_string(),
                "outcome": "Ship part of the project",
                "size": "big",
                "next_action": "Open the draft",
                "done": id == 0,
                "deferred": false
            }))
            .collect::<Vec<_>>());

        assert_eq!(
            put(&pool, today, plan.clone()).await.0,
            StatusCode::BAD_REQUEST
        );
        plan["entries"][6]["deferred"] = json!(true);
        let (status, saved) = put(&pool, today, plan.clone()).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(saved["revision"], 1);
        assert_eq!(put(&pool, today, plan).await.0, StatusCode::CONFLICT);

        let mut changed = saved.clone();
        let entries = changed["entries"].as_array_mut().unwrap();
        entries.remove(0);
        entries[5]["deferred"] = json!(false);
        assert_eq!(put(&pool, today, changed).await.0, StatusCode::BAD_REQUEST);
        assert_eq!(get(&pool, today).await.1["plan"], saved);

        assert_eq!(put(&pool, tomorrow, saved).await.0, StatusCode::BAD_REQUEST);
        let (_, next) = get(&pool, tomorrow).await;
        assert_eq!(next["plan"]["entries"], json!([]));
        assert_eq!(next["candidates"].as_array().unwrap().len(), 6);
        assert_eq!(next["candidates"][0]["next_action"], "Open the draft");
        assert_eq!(
            get(&pool, "/api/today/focus").await,
            (StatusCode::OK, json!(["2026-12-15"]))
        );

        let mut future = next["plan"].clone();
        assert_eq!(put(&pool, tomorrow, future.clone()).await.0, StatusCode::OK);
        assert_eq!(
            get(&pool, "/api/today/focus").await.1,
            json!(["2026-12-16", "2026-12-15"])
        );
        let (_, after_empty_day) = get(&pool, "/api/today/focus/2026-12-17").await;
        assert_eq!(after_empty_day["candidates"], next["candidates"]);

        future["revision"] = json!(1);
        future["entries"] = json!([next["candidates"][0].clone()]);
        assert_eq!(put(&pool, tomorrow, future).await.0, StatusCode::OK);
        assert_eq!(
            get(&pool, "/api/today/focus").await.1,
            json!(["2026-12-16", "2026-12-15"])
        );
    }
    #[actix_web::test]
    async fn scoped_today_hides_private_entries_and_preserves_them_on_save() {
        use crate::auth::{require_token, ApiToken, ScopedTokens};
        use crate::broadcast::Broadcaster;
        use actix_web::{http::Method, middleware::from_fn, test, web, App};

        const TOKEN: &str = "test-focus-plan-scoped-token-0000000000";
        let (_db, pool) = pool("scoped-focus");
        pool.get().unwrap().execute_batch(
            "INSERT INTO todos (id, title) VALUES ('granted', 'Shared'), ('private', 'Private');"
        ).unwrap();

        let entry = |id, size| {
            json!({
                "todo_id": id, "outcome": "Outcome", "size": size,
                "next_action": "Next action", "done": false, "deferred": false
            })
        };
        let yesterday = "/api/today/focus/2026-12-14";
        let today = "/api/today/focus/2026-12-15";
        let mut plan = get(&pool, yesterday).await.1["plan"].clone();
        plan["entries"] = json!([entry("private", "big")]);
        assert_eq!(put(&pool, yesterday, plan).await.0, StatusCode::OK);

        let mut plan = get(&pool, today).await.1["plan"].clone();
        plan["main_todo_id"] = json!("private");
        plan["active_todo_id"] = json!("private");
        plan["entries"] = json!([entry("private", "big"), entry("granted", "small")]);
        assert_eq!(put(&pool, today, plan).await.0, StatusCode::OK);

        let admin = ApiToken(Some("admin".into()));
        let config = json!({ (TOKEN): {"todo_ids": ["granted"], "include_focus_plans": true} });
        let scopes = ScopedTokens::parse(config.to_string().as_bytes(), &admin).unwrap();
        let app = test::init_service(
            App::new()
                .wrap(from_fn(require_token))
                .app_data(web::Data::new(admin))
                .app_data(web::Data::new(scopes))
                .app_data(web::Data::new(pool.clone()))
                .app_data(web::Data::new(Broadcaster::new()))
                .configure(crate::api_routes),
        )
        .await;
        let request = |method: Method, path: &str| {
            test::TestRequest::default()
                .method(method)
                .uri(path)
                .insert_header(("Authorization", format!("Bearer {TOKEN}")))
        };

        let days: Vec<String> = test::call_and_read_body_json(
            &app,
            request(Method::GET, "/api/today/focus").to_request(),
        )
        .await;
        assert_eq!(days, ["2026-12-15"]);
        let view: serde_json::Value =
            test::call_and_read_body_json(&app, request(Method::GET, today).to_request()).await;
        assert_eq!(view["candidates"], json!([]));
        assert_eq!(view["plan"]["scoped"], true);
        assert!(view["plan"]["main_todo_id"].is_null());
        assert!(view["plan"]["active_todo_id"].is_null());
        assert_eq!(view["plan"]["entries"], json!([entry("granted", "small")]));

        let mut attempted = view["plan"].clone();
        attempted["entries"] = json!([entry("private", "small")]);
        let denied = test::call_service(
            &app,
            request(Method::PUT, today).set_json(attempted).to_request(),
        )
        .await;
        assert_eq!(denied.status(), StatusCode::FORBIDDEN);

        let mut updated = view["plan"].clone();
        updated["entries"][0]["size"] = json!("medium");
        updated["main_todo_id"] = json!("granted");
        updated["closed"] = json!(true);
        let saved: serde_json::Value = test::call_and_read_body_json(
            &app,
            request(Method::PUT, today).set_json(updated).to_request(),
        )
        .await;
        assert_eq!(saved["entries"], json!([entry("granted", "medium")]));
        assert_eq!(saved["closed"], false);
        assert!(saved["main_todo_id"].is_null());

        let full = get(&pool, today).await.1["plan"].clone();
        assert_eq!(
            full["entries"],
            json!([entry("private", "big"), entry("granted", "medium")])
        );
        assert_eq!(full["main_todo_id"], "private");
        assert_eq!(full["active_todo_id"], "private");
        assert_eq!(full["closed"], false);

        let mut closed = full;
        closed["closed"] = json!(true);
        closed["active_todo_id"] = serde_json::Value::Null;
        assert_eq!(put(&pool, today, closed).await.0, StatusCode::OK);
        let view: serde_json::Value =
            test::call_and_read_body_json(&app, request(Method::GET, today).to_request()).await;
        let denied = test::call_service(
            &app,
            request(Method::PUT, today)
                .set_json(&view["plan"])
                .to_request(),
        )
        .await;
        assert_eq!(denied.status(), StatusCode::CONFLICT);
    }
}
