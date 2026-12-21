//! Saved guarded follow-up results have their own delivery queue.

use chrono::{DateTime, Duration, Utc};
use rusqlite::{params, Connection, OptionalExtension, Transaction, TransactionBehavior};

use crate::db::DbPool;

use super::apns::{Alert, PushKind};
use super::{policy, store, PushNotifier};

/// Called in the same transaction that stores the result. Reporting it again does not notify twice.
pub(crate) fn enqueue(conn: &Connection, run_id: &str, now: DateTime<Utc>) -> rusqlite::Result<()> {
    conn.execute(
        "INSERT INTO handoff_result_pushes (run_id, created_at, expires_at) VALUES (?1, ?2, ?3)
         ON CONFLICT(run_id) DO NOTHING",
        params![
            run_id,
            now.timestamp(),
            (now + Duration::days(1)).timestamp()
        ],
    )?;
    Ok(())
}

struct Delivery {
    run_id: String,
    device_token: String,
    alert: Alert,
}

enum Claim {
    Empty,
    Muted,
    Ready(Delivery),
}

fn claim(conn: &Connection, now: DateTime<Utc>) -> rusqlite::Result<Claim> {
    let tx = Transaction::new_unchecked(conn, TransactionBehavior::Immediate)?;
    // Keep the run-level deduplication record without retaining expired device tokens.
    tx.execute(
        "DELETE FROM handoff_result_push_deliveries WHERE run_id IN (
             SELECT run_id FROM handoff_result_pushes WHERE expires_at <= ?1
         )",
        [now.timestamp()],
    )?;
    // Snapshot the targets on the first attempt. If there are no registered devices, the
    // notification stays eligible for a later tick until it expires.
    tx.execute(
        "INSERT INTO handoff_result_push_deliveries (run_id, device_token, next_attempt_at)
         SELECT p.run_id, d.token, p.created_at
         FROM handoff_result_pushes p CROSS JOIN push_devices d
         WHERE p.expires_at > ?1 AND p.targets_selected = 0",
        [now.timestamp()],
    )?;
    tx.execute(
        "UPDATE handoff_result_pushes SET targets_selected = 1
         WHERE targets_selected = 0 AND expires_at > ?1
             AND EXISTS (SELECT 1 FROM push_devices)",
        [now.timestamp()],
    )?;
    let next = tx.query_row(
        "SELECT d.run_id, d.device_token, r.note, r.todo_id FROM handoff_result_push_deliveries d
         JOIN handoff_result_pushes p ON p.run_id = d.run_id
         JOIN job_runs r ON r.id = d.run_id
         WHERE d.finished_at IS NULL AND d.next_attempt_at <= ?1 AND p.expires_at > ?1
         ORDER BY d.next_attempt_at, d.rowid LIMIT 1",
        [now.timestamp()],
        |row| Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?,
                  row.get::<_, Option<String>>(2)?, row.get::<_, Option<String>>(3)?)),
    ).optional()?;
    let Some((run_id, device_token, note, followup_todo)) = next else {
        tx.commit()?;
        return Ok(Claim::Empty);
    };
    let source_todo =
        if let Some((source, ..)) = crate::runner_api::guarded_handoff(note.as_deref()) {
            tx.query_row(
                "SELECT todo_id FROM conversations WHERE id = ?1",
                [source],
                |row| row.get::<_, String>(0),
            )
            .optional()?
        } else {
            None
        };
    let todo_id = source_todo.or(followup_todo);
    if todo_id
        .as_deref()
        .map(|todo| store::is_muted(&tx, todo))
        .transpose()?
        .unwrap_or(false)
    {
        tx.execute(
            "UPDATE handoff_result_push_deliveries SET finished_at = ?2 WHERE run_id = ?1 AND finished_at IS NULL",
            params![run_id, now.timestamp()],
        )?;
        tx.commit()?;
        return Ok(Claim::Muted);
    }
    let passive = store::load_settings(&tx)?
        .quiet_hours
        .is_some_and(|hours| policy::in_quiet_hours(&hours, now));
    // Reserve only this device. A process exit makes it due again while completed devices
    // retain their delivery receipt.
    tx.execute(
        "UPDATE handoff_result_push_deliveries SET next_attempt_at = ?3 WHERE run_id = ?1 AND device_token = ?2",
        params![run_id, device_token, (now + Duration::minutes(5)).timestamp()],
    )?;
    tx.commit()?;
    Ok(Claim::Ready(Delivery {
        run_id,
        device_token,
        alert: Alert {
            todo_id,
            session_id: None,
            title: "Scrape-health fix result available".into(),
            subtitle: "Open the investigation to review the reported changes and tests.".into(),
            kind: PushKind::Scheduled,
            passive,
        },
    }))
}

async fn deliver_one(
    pool: &DbPool,
    notifier: &PushNotifier,
    now: DateTime<Utc>,
) -> Result<bool, String> {
    let pending = pool
        .get()
        .map_err(|error| error.to_string())
        .and_then(|conn| claim(&conn, now).map_err(|error| error.to_string()))?;
    let delivery = match pending {
        Claim::Empty => return Ok(false),
        Claim::Muted => return Ok(true),
        Claim::Ready(delivery) => delivery,
    };
    let outcome = tokio::time::timeout(
        std::time::Duration::from_secs(120),
        notifier.send_to_devices(pool, &delivery.alert, Some(&delivery.device_token)),
    )
    .await;
    if outcome.is_ok_and(|results| results.iter().any(|result| result.ok)) {
        pool.get().map_err(|error| error.to_string())?.execute(
            "UPDATE handoff_result_push_deliveries SET finished_at = ?3 WHERE run_id = ?1 AND device_token = ?2",
            params![delivery.run_id, delivery.device_token, now.timestamp()],
        ).map_err(|error| error.to_string())?;
    }
    Ok(true)
}

pub(super) async fn run(pool: DbPool, notifier: PushNotifier) {
    let mut timer = tokio::time::interval(std::time::Duration::from_secs(60));
    timer.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    loop {
        timer.tick().await;
        for _ in 0..16 {
            match deliver_one(&pool, &notifier, Utc::now()).await {
                Ok(true) => {}
                Ok(false) => break,
                Err(error) => {
                    println!("handoff notification: delivery queue error: {error}");
                    break;
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_support::pool;
    use crate::watch::tests::{running_check, seed_watch};

    use std::sync::Arc;
    use todo_shared::{ApnsEnvironment, PushDeviceRequest, PushPlatform};

    use super::super::apns::{
        tests::{test_config, FakeTransport},
        ApnsSender, JwtSigner,
    };

    fn register(conn: &Connection, token_char: &str) -> String {
        let token = token_char.repeat(64);
        store::upsert_device(
            conn,
            &PushDeviceRequest {
                token: token.clone(),
                platform: PushPlatform::Ios,
                environment: ApnsEnvironment::Sandbox,
                bundle_id: "com.example.app".into(),
                app_version: "1".into(),
                device_name: None,
                sound: None,
            },
        )
        .unwrap();
        token
    }

    #[actix_web::test]
    async fn muted_results_leave_the_next_alert_eligible_in_the_same_pass() {
        let (_db, pool) = pool("handoff-mute");
        let conn = pool.get().unwrap();
        let now = Utc::now();
        seed_watch(&conn, None);
        register(&conn, "a");
        conn.execute(
            "INSERT INTO todos (id, title) VALUES ('muted', 'Muted')",
            [],
        )
        .unwrap();
        store::set_todo_muted(&conn, "muted", true).unwrap();
        let muted = running_check(&conn, "muted-run");
        conn.execute(
            "UPDATE job_runs SET todo_id = 'muted' WHERE id = ?1",
            [&muted],
        )
        .unwrap();
        let next = running_check(&conn, "next-run");
        enqueue(&conn, &muted, now - Duration::seconds(1)).unwrap();
        enqueue(&conn, &next, now).unwrap();

        let notifier = PushNotifier {
            tx: None,
            sender: None,
        };
        assert!(deliver_one(&pool, &notifier, now).await.unwrap());
        let Claim::Ready(delivery) = claim(&conn, now).unwrap() else {
            panic!("the next alert should be ready immediately");
        };
        assert_eq!(delivery.run_id, next);
    }

    #[test]
    fn unregister_and_expiry_remove_tokens_without_reopening_the_notification() {
        let (_db, pool) = pool("handoff-token-cleanup");
        let conn = pool.get().unwrap();
        let now = Utc::now();
        seed_watch(&conn, None);
        let id = running_check(&conn, "fix");
        let token = register(&conn, "a");
        enqueue(&conn, &id, now).unwrap();
        assert!(matches!(claim(&conn, now).unwrap(), Claim::Ready(_)));
        assert!(store::delete_device(&conn, &token).unwrap());
        let count = || {
            conn.query_row(
                "SELECT count(*) FROM handoff_result_push_deliveries",
                [],
                |row| row.get::<_, i64>(0),
            )
            .unwrap()
        };
        assert_eq!(count(), 0);

        register(&conn, "a");
        assert!(matches!(
            claim(&conn, now + Duration::minutes(5)).unwrap(),
            Claim::Empty
        ));
        let next = running_check(&conn, "next-fix");
        enqueue(&conn, &next, now).unwrap();
        assert!(matches!(claim(&conn, now).unwrap(), Claim::Ready(_)));
        let expired = now + Duration::days(1);
        assert!(matches!(claim(&conn, expired).unwrap(), Claim::Empty));
        assert_eq!(count(), 0);
        enqueue(&conn, &next, expired).unwrap();
        assert!(matches!(claim(&conn, expired).unwrap(), Claim::Empty));
    }

    #[actix_web::test]
    async fn only_the_pending_device_retries_after_failure_and_interruption() {
        let (_db, pool) = pool("handoff-notification");
        let now = Utc::now();
        let conn = pool.get().unwrap();
        seed_watch(&conn, None);
        let id = running_check(&conn, "fix");
        let result = r#"{"test_status":"passed","tests":"fixture"}"#;
        conn.execute(
            "INSERT INTO todos (id, title) VALUES ('source', 'Investigation')",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO conversations (id, todo_id, computer_id, cwd, tool, tmux_name, status)
             VALUES ('source-conversation', 'source', 'mac', '~/example', 'claude', 'ai/claude/source', 'closed')",
            [],
        ).unwrap();
        conn.execute(
            "UPDATE job_runs SET state = 'done', handoff_result = ?2, note = ?3 WHERE id = ?1",
            params![
                id,
                result,
                "guarded-handoff:source-conversation\nps\n\nPrepare a fix"
            ],
        )
        .unwrap();
        register(&conn, "a");
        register(&conn, "b");
        let transport = FakeTransport::scripted(vec![
            Ok(FakeTransport::ok()),
            Ok(FakeTransport::reason(400, "BadTopic")),
            Ok(FakeTransport::ok()),
        ]);
        let notifier = PushNotifier {
            tx: None,
            sender: Some(Arc::new(ApnsSender::new(
                transport.clone(),
                JwtSigner::new(&test_config()).unwrap(),
            ))),
        };
        enqueue(&conn, &id, now).unwrap();
        assert!(deliver_one(&pool, &notifier, now).await.unwrap());
        assert!(deliver_one(&pool, &notifier, now).await.unwrap());
        assert!(!deliver_one(&pool, &notifier, now + Duration::minutes(1))
            .await
            .unwrap());

        let retry = now + Duration::minutes(5);
        let Claim::Ready(interrupted) = claim(&conn, retry).unwrap() else {
            panic!("the failed device should be eligible for retry");
        };
        assert_eq!(interrupted.run_id, id);
        assert_eq!(interrupted.alert.todo_id.as_deref(), Some("source"));
        drop(conn); // Simulate exit after claiming the retry but before sending it.
        assert!(!deliver_one(&pool, &notifier, retry + Duration::minutes(1))
            .await
            .unwrap());

        let recovered = retry + Duration::minutes(5);
        assert!(deliver_one(&pool, &notifier, recovered).await.unwrap());
        let conn = pool.get().unwrap();
        enqueue(&conn, &id, recovered).unwrap();
        assert!(
            !deliver_one(&pool, &notifier, recovered + Duration::minutes(5))
                .await
                .unwrap()
        );
        {
            let calls = transport.calls.lock().unwrap();
            assert_eq!(calls.len(), 3);
            assert_ne!(calls[0].1, calls[1].1);
            assert_eq!(calls[1].1, interrupted.device_token);
            assert_eq!(calls[1].1, calls[2].1);
        }
        let saved: (String, String, i64) = conn.query_row(
            "SELECT state, handoff_result, (SELECT count(*) FROM job_runs) FROM job_runs WHERE id = ?1",
            [&id], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
        ).unwrap();
        assert_eq!(saved, ("done".into(), result.into(), 1));
    }
}
