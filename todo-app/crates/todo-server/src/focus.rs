use std::{collections::HashSet, error::Error};

use actix_web::{web, HttpResponse};
use rusqlite::{params, Connection, OptionalExtension, TransactionBehavior};
use serde::{Deserialize, Serialize};
use serde_json::json;

use crate::{broadcast::Broadcaster, daily::valid_date, db::DbPool};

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
}

fn read_plan(conn: &Connection, date: &str, previous: bool) -> FocusResult<Plan> {
    let sql = if previous {
        "SELECT plan FROM focus_plans WHERE date < ?1 ORDER BY date DESC LIMIT 1"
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

pub async fn list_days(pool: web::Data<DbPool>) -> HttpResponse {
    let result = (|| -> FocusResult<Vec<String>> {
        let conn = pool.get()?;
        let mut stmt = conn.prepare("SELECT date FROM focus_plans ORDER BY date DESC")?;
        let dates = stmt.query_map([], |row| row.get::<_, String>(0))?;
        Ok(dates.collect::<rusqlite::Result<_>>()?)
    })();
    match result {
        Ok(dates) => HttpResponse::Ok().json(dates),
        Err(error) => server_error(error),
    }
}

pub async fn get(pool: web::Data<DbPool>, date: web::Path<String>) -> HttpResponse {
    if !valid_day(&date) {
        return HttpResponse::BadRequest().json(json!({"error": "Invalid focus date."}));
    }

    let result = (|| -> FocusResult<_> {
        let conn = pool.get()?;
        let plan = read_plan(&conn, &date, false)?;
        let candidates: Vec<_> = read_plan(&conn, &date, true)?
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
        if plan.revision != saved.revision {
            return Ok(HttpResponse::Conflict().json(json!({
                "error": "The plan changed on another device. Review the refreshed plan and try again."
            })));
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
        tx.commit()?;
        broadcaster.send();
        Ok(HttpResponse::Ok().json(plan))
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
        future["entries"] = json!([next["candidates"][0].clone()]);
        assert_eq!(put(&pool, tomorrow, future).await.0, StatusCode::OK);
        assert_eq!(
            get(&pool, "/api/today/focus").await.1,
            json!(["2026-12-16", "2026-12-15"])
        );
    }
}
