// The self-describing API in describe.rs is one large json! literal.
#![recursion_limit = "256"]

mod auth;
mod broadcast;
mod chains;
mod conversations;
mod cron;
mod daily;
mod focus;
mod db;
mod describe;
mod handlers;
mod health;
mod ideas;
mod reviews;
mod jobs;
mod limits;
mod memories;
mod memory_usage;
mod models;
mod paths;
mod projects;
mod push;
mod resume;
mod runner_api;
mod scheduler;
mod sessions;
mod today;
mod updates;
mod usage;
mod watch;
mod weekly;
#[cfg(test)]
mod test_support;

use actix_web::{web, App, HttpServer, middleware};
use clap::Parser;

#[derive(Parser)]
#[command(name = "todo-server")]
struct Args {
    /// Database file path
    #[arg(long, default_value = "./data/todos.db")]
    db: String,

    /// Listen address
    #[arg(long, default_value = "0.0.0.0:8080")]
    addr: String,

    /// Serve every route without authentication (local development only)
    #[arg(long)]
    insecure_no_auth: bool,
}

/// The server holds every todo, conversation and memory, so it won't start open by accident.
fn check_auth_configured(has_token: bool, insecure: bool) -> Result<(), String> {
    if has_token || insecure {
        Ok(())
    } else {
        Err("TODO_API_TOKEN is not set, so the API would be open to anyone who can reach it. \
             Set TODO_API_TOKEN, or pass --insecure-no-auth to run without authentication."
            .to_string())
    }
}

/// Every `/api` route. Order matters where a literal segment shares a position with a
/// `{id}`: the literal route is registered first.
pub(crate) fn api_routes(cfg: &mut web::ServiceConfig) {
    cfg
        .route("/api/health", web::get().to(auth::health))
        .route("/api/ws", web::get().to(handlers::ws_handler))
        .route("/api/describe", web::get().to(describe::describe))
        .route("/api/todos", web::get().to(handlers::list_todos))
        .route("/api/todos", web::post().to(handlers::create_todo))
        // Before /api/todos/{id}, which would otherwise match this path (and answer 405).
        .route("/api/todos/from-conversation", web::post().to(conversations::todo_from_conversation))
        .route("/api/todos/{id}", web::get().to(handlers::get_todo))
        .route("/api/todos/{id}", web::patch().to(handlers::update_todo))
        .route("/api/todos/{id}", web::delete().to(handlers::delete_todo))
        .route("/api/todos/{id}/toggle", web::post().to(handlers::toggle_todo))
        .route("/api/todos/{id}/daily", web::post().to(daily::set_todo_daily))
        .route("/api/daily/status", web::get().to(daily::daily_status))
        .route("/api/daily", web::get().to(daily::list_daily))
        .route("/api/daily/create", web::post().to(daily::create_daily))
        // AI conversations
        .route("/api/computers", web::get().to(conversations::list_computers))
        .route("/api/computers", web::post().to(conversations::create_computer))
        .route("/api/computers/{id}/watchers", web::get().to(watch::get_watchers))
        .route("/api/computers/{id}/job-templates", web::put().to(watch::put_job_templates))
        .route("/api/job-templates", web::get().to(watch::list_job_templates))
        .route("/api/computers/{id}/watchers", web::put().to(watch::put_watchers))
        .route("/api/computers/{id}/tools", web::put().to(watch::put_tools))
        .route("/api/computers/{id}/health", web::get().to(health::get_health))
        .route("/api/computers/{id}/health", web::put().to(health::put_health))
        .route("/api/computers/{id}", web::patch().to(conversations::update_computer))
        .route("/api/computers/{id}", web::delete().to(conversations::delete_computer))
        .route("/api/conversations", web::get().to(conversations::list_conversations))
        .route("/api/conversations/approve", web::post().to(conversations::claim_conversation_approval))
        .route("/api/conversations/status", web::post().to(conversations::post_conversation_status))
        .route("/api/conversations/mcp", web::post().to(conversations::report_conversation_mcp))
        .route("/api/conversations/{id}/mcp", web::put().to(conversations::set_conversation_mcp_by_id))
        .route("/api/conversations/resume", web::post().to(resume::post_conversation_resume))
        .route("/api/conversations/{id}/resume", web::put().to(resume::set_conversation_resume_by_id))
        .route("/api/conversations/{id}/approve", web::post().to(conversations::approve_conversation_by_id))
        .route("/api/conversations/{id}/permission-decision", web::post().to(conversations::decide_permission_by_id))
        .route("/api/conversations/{id}/close", web::post().to(conversations::close_conversation_by_id))
        .route("/api/conversations/{id}/continue", web::post().to(conversations::continue_with_conversation))
        .route("/api/conversations/{id}/reopen", web::post().to(conversations::reopen_conversation))
        .route("/api/conversations/{id}/review", web::post().to(conversations::review_conversation_by_id))
        .route("/api/conversations/{id}/session", web::put().to(conversations::set_conversation_session_by_id))
        .route("/api/conversations/{id}/sessions", web::get().to(conversations::conversation_sessions))
        .route("/api/conversations/{id}", web::delete().to(conversations::delete_conversation_by_id))
        .route("/api/todos/{id}/approve", web::post().to(conversations::approve_todo_conversation))
        .route("/api/todos/{id}/conversation", web::get().to(conversations::get_conversation))
        .route("/api/todos/{id}/conversations", web::get().to(conversations::list_todo_conversations))
        .route("/api/todos/{id}/conversations", web::post().to(conversations::duplicate_conversation))
        .route("/api/todos/{id}/conversation", web::post().to(conversations::open_conversation))
        .route("/api/todos/{id}/conversation/session", web::put().to(conversations::set_conversation_session))
        .route("/api/todos/{id}/conversation", web::delete().to(conversations::delete_conversation))
        .route("/api/todos/{id}/conversation/link", web::post().to(conversations::link_conversation))
        // Chained steps
        .route("/api/todos/{id}/chain", web::get().to(chains::get_chain))
        .route("/api/todos/{id}/chain", web::put().to(chains::put_chain))
        .route("/api/todos/{id}/chain", web::delete().to(chains::delete_chain))
        .route("/api/todos/{id}/chain/{action}", web::post().to(chains::act_on_chain))
        .route("/api/runs/{id}/handover", web::post().to(chains::handover))
        // Push notifications
        .route("/api/push/live-activities/{id}", web::put().to(push::live::register))
        .route("/api/push/live-activities/{id}", web::delete().to(push::live::unregister))
        .route("/api/push/devices", web::put().to(push::handlers::put_device))
        .route("/api/push/devices", web::get().to(push::handlers::list_devices))
        .route("/api/push/devices/unregister", web::post().to(push::handlers::delete_device))
        .route("/api/push/settings", web::get().to(push::handlers::get_settings))
        .route("/api/push/settings", web::put().to(push::handlers::put_settings))
        .route("/api/push/presence", web::post().to(push::handlers::post_presence))
        .route("/api/push/status", web::get().to(push::handlers::get_status))
        .route("/api/push/test", web::post().to(push::handlers::post_test))
        .route("/api/todos/{id}/push-mute", web::put().to(push::handlers::mute_todo))
        .route("/api/todos/{id}/push-mute", web::delete().to(push::handlers::unmute_todo))
        // Projects
        .route("/api/projects", web::get().to(projects::list_projects))
        .route("/api/projects", web::post().to(projects::create_project))
        // Before /api/projects/{id}, which would otherwise match this path.
        .route("/api/projects/suggestions", web::get().to(projects::project_suggestions))
        .route("/api/projects/{id}", web::get().to(projects::get_project))
        .route("/api/projects/{id}", web::patch().to(projects::update_project))
        .route("/api/projects/{id}", web::delete().to(projects::delete_project))
        // Memories
        .route("/api/memories", web::get().to(memories::list_memories))
        .route("/api/memories", web::post().to(memories::create_memory))
        // Before /api/memories/{id}.
        .route("/api/memories/bulk", web::post().to(memories::bulk_memories))
        .route("/api/memories/import", web::post().to(memories::import_memories))
        .route("/api/memories/uses", web::post().to(memory_usage::record_uses))
        .route("/api/jobs", web::get().to(jobs::list_jobs))
        .route("/api/jobs", web::post().to(jobs::create_job))
        .route("/api/jobs/{id}", web::patch().to(jobs::update_job))
        .route("/api/jobs/{id}", web::delete().to(jobs::delete_job))
        .route("/api/jobs/{id}/run", web::post().to(jobs::run_job))
        .route("/api/jobs/{id}/runs", web::get().to(jobs::job_runs))
        .route("/api/runs", web::get().to(jobs::recent_runs))
        .route("/api/scheduler/settings", web::get().to(jobs::get_settings))
        .route("/api/scheduler/settings", web::put().to(jobs::put_settings))
        .route("/api/ideas", web::get().to(ideas::list_ideas))
        .route("/api/ideas", web::post().to(ideas::create_idea))
        .route("/api/ideas/shape", web::post().to(ideas::shape_idea))
        .route("/api/ideas/{id}", web::patch().to(ideas::update_idea))
        .route("/api/ideas/{id}", web::delete().to(ideas::delete_idea))
        .route("/api/ideas/{id}/todo", web::post().to(ideas::idea_to_todo))
        .route("/api/ideas/{id}/research", web::post().to(ideas::research_idea))
        .route("/api/reviews", web::get().to(reviews::list_reviews))
        .route("/api/reviews", web::post().to(reviews::put_review))
        // Before /api/reviews/{id}.
        .route("/api/reviews/summary", web::get().to(reviews::review_summaries))
        .route("/api/reviews/batch", web::post().to(reviews::batch))
        .route("/api/reviews/{id}", web::delete().to(reviews::delete_review))
        .route("/api/review-items", web::post().to(reviews::put_item))
        .route("/api/review-items/{id}", web::patch().to(reviews::update_item))
        .route("/api/review-items/{id}", web::delete().to(reviews::delete_item))
        .route("/api/reminders", web::get().to(today::list_reminders))
        .route("/api/reminders", web::post().to(today::create_reminder))
        .route("/api/reminders/{id}", web::patch().to(today::update_reminder))
        .route("/api/reminders/{id}", web::delete().to(today::delete_reminder))
        .route("/api/reminders/{id}/done", web::post().to(today::done_reminder))
        .route("/api/reminders/{id}/snooze", web::post().to(today::snooze_reminder))
        .route("/api/reminders/{id}/notification-action", web::post().to(today::reminder_action))
        .route("/api/people", web::get().to(today::list_people))
        .route("/api/people", web::post().to(today::create_person))
        .route("/api/people/{id}", web::patch().to(today::update_person))
        .route("/api/people/{id}", web::delete().to(today::delete_person))
        .route("/api/today", web::get().to(today::today_view))
        .route("/api/today/assistant", web::post().to(today::assistant))
        .route("/api/today/focus", web::get().to(focus::list_days))
        .route("/api/today/focus/{date}", web::get().to(focus::get))
        .route("/api/today/focus/{date}", web::put().to(focus::put))
        .route("/api/today/settings", web::get().to(today::get_settings))
        .route("/api/today/settings", web::put().to(today::put_settings))
        .route("/api/runner/due", web::get().to(runner_api::due))
        .route("/api/runner/pull-requests", web::post().to(runner_api::pull_requests))
        .route("/api/updates/match", web::post().to(updates::match_sessions))
        .route("/api/updates/summaries", web::post().to(updates::post_summaries))
        .route("/api/updates/reports", web::post().to(updates::post_report))
        .route("/api/updates/runner", web::get().to(updates::runner_work))
        .route("/api/projects/{id}/updates", web::get().to(updates::list_updates))
        .route("/api/projects/{id}/updates/{day}", web::put().to(updates::put_update))
        .route("/api/projects/{id}/updates/{day}/summaries", web::get().to(updates::day_summaries))
        .route("/api/projects/{id}/updates/{day}/rewrite", web::post().to(updates::rewrite))
        .route("/api/weekly", web::get().to(weekly::list_weekly))
        .route("/api/projects/{id}/weekly/{week}", web::put().to(weekly::put_weekly))
        .route("/api/projects/{id}/weekly/{week}/rewrite", web::post().to(weekly::rewrite_weekly))
        .route("/api/runs/{id}/claim", web::post().to(runner_api::claim))
        .route("/api/runs/{id}/wait", web::post().to(runner_api::wait))
        .route("/api/runs/{id}/start", web::post().to(runner_api::start))
        .route("/api/runs/{id}/finish", web::post().to(runner_api::finish))
        .route("/api/runs/{id}/retry", web::post().to(runner_api::retry))
        // A check can list up to 1000 issues with 4000 characters of details each.
        .service(
            web::resource("/api/runs/{id}/report")
                .app_data(web::JsonConfig::default().limit(16 << 20))
                .route(web::post().to(watch::report)),
        )
        .route("/api/watch/issues", web::get().to(watch::list_issues))
        .route("/api/watch/investigations/search", web::get().to(watch::search_investigations))
        .route("/api/watch/issues/{id}/resolve", web::post().to(watch::resolve_issue))
        .route("/api/conversations/{id}/guarded-handoff", web::post().to(watch::approve_handoff))
        .route("/api/conversations/{id}/guarded-handoff", web::get().to(watch::handoff_status))
        .route("/api/watch/issues/{id}/retry", web::post().to(watch::retry_issue))
        .route("/api/watch/issues/{id}/resolve-result", web::post().to(watch::resolve_result))
        .route("/api/watch/runs/{id}/handoff-nudge", web::post().to(watch::run_handoff_nudge))
        .route("/api/watch/runs/{id}/checkpoint", web::post().to(watch::run_checkpoint))
        .route("/api/watch/runs/{id}/handoff-result", web::post().to(watch::submit_handoff_result))
        .route("/api/watch/runs/{id}/context", web::post().to(watch::run_sentry_context))
        .route("/api/watch/runs/{id}/resolve", web::post().to(watch::run_sentry_resolve))
        .route("/api/watch/runs/{id}/merge-request", web::post().to(watch::run_sentry_merge_request))
        .route("/api/watch/runs/{id}/merge-request-result", web::post().to(watch::sentry_merge_request_result))
        .route("/api/watch/runs/{id}/outcome", web::post().to(watch::run_outcome))
        .route("/api/watch/runs/{id}/release", web::post().to(watch::run_release))
        .route("/api/watch/runs/{id}/overwhelmed", web::post().to(watch::run_overwhelmed))
        .route("/api/memories/{id}", web::patch().to(memories::update_memory))
        .route("/api/memories/{id}", web::delete().to(memories::delete_memory))
        // Sessions and stats
        .route("/api/sessions", web::get().to(sessions::list_sessions))
        .route("/api/sessions/stats", web::post().to(sessions::upload_stats))
        .route("/api/sessions/{tool}/{session_id}/project", web::put().to(sessions::set_session_project))
        .route("/api/stats/weekly", web::get().to(sessions::weekly_stats))
        .route("/api/stats/heaviest", web::get().to(usage::heaviest))
        .route("/api/todos/{id}/usage", web::get().to(usage::todo_usage))
        .route("/api/jobs/{id}/usage", web::get().to(usage::job_usage))
        // Usage limits shared per tool account
        .route("/api/limits/{key}/claim", web::post().to(limits::claim_limits))
        .route("/api/limits/{key}", web::put().to(limits::report_limits));
}

#[actix_web::main]
async fn main() -> std::io::Result<()> {
    let args = Args::parse();

    let api_token = auth::ApiToken::from_env();
    let scoped_tokens = auth::ScopedTokens::from_env(&api_token)?;
    let has_token = api_token.0.is_some() || scoped_tokens.is_configured();
    if let Err(message) = check_auth_configured(has_token, args.insecure_no_auth) {
        eprintln!("{message}");
        std::process::exit(2);
    }

    println!("Initializing database at: {}", args.db);
    let pool = db::init_pool(&args.db);
    let broadcaster = broadcast::Broadcaster::new();
    println!(
        "API token auth: {}",
        if has_token { "enabled" } else { "disabled (--insecure-no-auth)" }
    );

    // Push notifications. The only outbound calls this server makes: HTTPS to Apple's APNs.
    let presence = push::Presence::default();
    let shared_limits = limits::SharedLimits::default();
    let apns = match push::apns::ApnsConfig::from_env() {
        Ok(Some(config)) => match push::apns::JwtSigner::new(&config) {
            Ok(signer) => {
                println!("Push notifications: enabled (APNs key {})", config.key_id);
                Some(push::apns::ApnsSender::new(std::sync::Arc::new(push::apns::HttpTransport::apple()), signer))
            }
            Err(e) => {
                println!("Push notifications: disabled ({e})");
                None
            }
        },
        Ok(None) => {
            println!("Push notifications: not configured (set APNS_KEY_PATH, APNS_KEY_ID, APNS_TEAM_ID)");
            None
        }
        Err(e) => {
            println!("Push notifications: disabled ({e})");
            None
        }
    };
    let notifier = push::PushNotifier::start(pool.clone(), apns, presence.clone());

    // The scheduler clock: one tick a minute (cron runs, push and todo jobs, missed runs).
    {
        let (pool, broadcaster, notifier) = (pool.clone(), broadcaster.clone(), notifier.clone());
        actix_web::rt::spawn(async move {
            let mut every = tokio::time::interval(std::time::Duration::from_secs(60));
            loop {
                every.tick().await;
                scheduler::run_tick(&pool, &broadcaster, &notifier).await;
            }
        });
    }

    println!("Starting server at http://{}", args.addr);

    let broadcaster_clone = broadcaster.clone();

    HttpServer::new(move || {
        // Like the default format, but with the path (%U) instead of the request
        // line (%r), so `/api/ws?token=…` never reaches the logs.
        let logger = middleware::Logger::new(r#"%a "%{method}xi %U" %s %b "%{User-Agent}i" %T"#)
            .custom_request_replace("method", |req| req.method().to_string());

        // API only (the web UI was retired; clients are the native apps and host scripts).
        // No CORS, so other sites can't call the API from the browser.
        App::new()
            .wrap(middleware::from_fn(auth::require_token))
            .wrap(logger)
            .app_data(web::Data::new(pool.clone()))
            .app_data(web::Data::new(broadcaster_clone.clone()))
            .app_data(web::Data::new(api_token.clone()))
            .app_data(web::Data::new(scoped_tokens.clone()))
            .app_data(web::Data::new(notifier.clone()))
            .app_data(web::Data::new(presence.clone()))
            .app_data(web::Data::new(shared_limits.clone()))
            .configure(api_routes)
    })
    .bind(&args.addr)?
    .run()
    .await
}

#[cfg(test)]
mod startup_tests {
    use super::check_auth_configured;

    #[test]
    fn refuses_to_start_without_a_token() {
        let err = check_auth_configured(false, false).unwrap_err();
        assert!(err.contains("TODO_API_TOKEN"), "{err}");
    }

    #[test]
    fn starts_with_a_token_or_the_explicit_opt_out() {
        assert!(check_auth_configured(false, true).is_ok());
        assert!(check_auth_configured(true, false).is_ok());
    }
}
