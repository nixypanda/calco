#[cfg(all(feature = "engine-postgres", feature = "engine-sqlite"))]
compile_error!("database engine features engine-postgres and engine-sqlite are mutually exclusive");

#[cfg(not(any(feature = "engine-postgres", feature = "engine-sqlite")))]
compile_error!(
    "no database engine feature enabled; enable exactly one of engine-postgres or engine-sqlite"
);

#[cfg(all(feature = "engine-sqlite", not(feature = "engine-postgres")))]
compile_error!("engine-sqlite not implemented yet (Phase 3)");

pub mod assistant;
pub mod auth;
pub mod catalog;
pub mod config;
pub mod db;
pub mod import;
pub mod journal;
pub mod mcp;
pub mod shared;

use axum::http::{HeaderName, HeaderValue, Method, header};
use axum::{Router, routing::get};
use tower_http::cors::{AllowOrigin, CorsLayer};

use crate::assistant::api::http::assistant_routes;
use crate::assistant::composition::AssistantComponents;
use crate::auth::api::SessionCookieConfig;
use crate::auth::api::http::auth_routes;
use crate::auth::domain::SessionPolicy;
use crate::auth::module::AuthModule;
use crate::catalog::api::http::catalog_routes;
use crate::catalog::module::CatalogModule;
use crate::config::{AppConfig, ServerConfig};
use crate::db::DbPool;
use crate::import::api::http::import_routes;
use crate::import::module::ImportModule;
use crate::journal::diary_prefs::api::http::diary_prefs_routes;
use crate::journal::food_log::api::http::food_log_routes;
use crate::journal::goals::api::http::goal_target_routes;
use crate::journal::guidance::api::http::nutrition_details_routes;
use crate::journal::meal::api::http::meal_routes;
use crate::journal::module::JournalModule;
use crate::mcp::McpConfig;
pub type BoxError = Box<dyn std::error::Error + Send + Sync>;

/// The composition root: one bounded-context module per top-level domain.
///
/// Handlers extract the module they need via [`FromRef`], so each context stays
/// decoupled from the others while sharing a single router state.
#[derive(Clone)]
pub struct AppState {
    pub auth: AuthModule,
    pub catalog: CatalogModule,
    pub journal: JournalModule,
    pub import: ImportModule,
    pub assistant: AssistantComponents,
    pub mcp: McpConfig,
}

pub async fn build_app_state(pool: DbPool, config: AppConfig) -> Result<AppState, BoxError> {
    let mcp = McpConfig::from_server(&config.server);
    let auth = AuthModule::build(
        &pool,
        SessionCookieConfig {
            cookie_name: config.session.cookie_name.clone(),
            cookie_secure: config.session.cookie_secure,
        },
        SessionPolicy::new(chrono::Duration::seconds(config.session.ttl_seconds))?,
    );
    let catalog = CatalogModule::build(&pool).await?;
    let journal = JournalModule::build(&pool, &catalog).await?;
    let import = ImportModule::build(&pool, catalog.services.clone(), catalog.services.clone());
    let assistant = AssistantComponents::from_config(&config.assistant, &catalog)?;

    Ok(AppState {
        auth,
        catalog,
        journal,
        import,
        assistant,
        mcp,
    })
}

pub async fn build_router(pool: DbPool, config: AppConfig) -> Result<Router, BoxError> {
    let cors = build_cors_layer(&config.server);
    let auth_state = build_app_state(pool, config).await?;

    Ok(build_router_from_state(auth_state).layer(cors))
}

/// Builds the HTTP surface from an already-composed state. This keeps provider
/// substitution available to black-box tests without changing production
/// composition.
pub fn build_router_from_state(auth_state: AppState) -> Router {
    let api = Router::new()
        .route("/health", get(health))
        .route("/version", get(version))
        .merge(auth_routes(auth_state.auth.clone()))
        .merge(catalog_routes(auth_state.clone()))
        .merge(food_log_routes(auth_state.clone()))
        .merge(diary_prefs_routes(auth_state.clone()))
        .merge(nutrition_details_routes(auth_state.clone()))
        .merge(meal_routes(auth_state.clone()))
        .merge(goal_target_routes(auth_state.clone()))
        .merge(import_routes(auth_state.clone()))
        .merge(crate::mcp::http::mcp_routes(auth_state.clone()))
        .merge(assistant_routes(auth_state));

    Router::new().nest("/api", api)
}

fn build_cors_layer(config: &ServerConfig) -> CorsLayer {
    let methods = [
        Method::GET,
        Method::POST,
        Method::PUT,
        Method::DELETE,
        Method::PATCH,
        Method::OPTIONS,
    ];
    let headers = [
        header::CONTENT_TYPE,
        header::ACCEPT,
        header::AUTHORIZATION,
        HeaderName::from_static("last-event-id"),
        HeaderName::from_static("mcp-protocol-version"),
        HeaderName::from_static("mcp-session-id"),
        HeaderName::from_static("mcp-method"),
        HeaderName::from_static("mcp-name"),
    ];

    if config.cors_allowed_origins.is_empty() {
        return CorsLayer::new()
            .allow_methods(methods)
            .allow_headers(headers);
    }

    let origins: Vec<HeaderValue> = config.cors_allowed_origins.clone();

    CorsLayer::new()
        .allow_origin(AllowOrigin::list(origins))
        .allow_credentials(true)
        .allow_methods(methods)
        .allow_headers(headers)
}

async fn health() -> &'static str {
    "ok"
}

async fn version() -> &'static str {
    env!("CARGO_PKG_VERSION")
}

#[cfg(test)]
mod architecture_tests {
    use std::fs;
    use std::path::Path;

    #[test]
    fn api_directories_have_http_entrypoints() {
        let src = Path::new(env!("CARGO_MANIFEST_DIR")).join("src");
        let mut violations = Vec::new();
        inspect(&src, &mut violations);
        violations.sort();
        assert!(
            violations.is_empty(),
            "api layout violations:\n{}",
            violations.join("\n")
        );
    }

    fn inspect(dir: &Path, violations: &mut Vec<String>) {
        for entry in fs::read_dir(dir).expect("read src tree") {
            let path = entry.expect("read src entry").path();
            let file_name = path.file_name().and_then(|name| name.to_str());

            if path.is_dir() {
                if file_name == Some("api") {
                    check_api_dir(&path, violations);
                }
                inspect(&path, violations);
            } else if file_name == Some("api.rs") {
                violations.push(format!(
                    "{}: api must be a directory, not a file",
                    path.display()
                ));
            }
        }
    }

    /// Engine-specific *types* must only be named in `src/db.rs`.
    ///
    /// This scan covers `src/` and `tests/`. It does NOT claim all
    /// engine-specific SQL is gone: table locking, row locking clauses,
    /// row-value distinctness comparisons, and engine-specific expression
    /// helpers remain in the repositories and are deferred to the later
    /// engine-switch work. This test only keeps the type aliases (and the
    /// query-builder constant) defined in one module.
    #[test]
    fn engine_alias_types_live_in_db_module() {
        // Tokens are assembled so this test does not trip its own scan.
        // The pool-options type is covered by the `DbPoolOptions` alias in
        // `db.rs`, so `main.rs` needs no exception; the word-boundary
        // check would also allow the long options name.
        let forbidden = [
            format!("Pg{}", "Pool"),
            format!("Pg{}", "Row"),
            format!("Pg{}", "Connection"),
            format!("Post{}", "gres"),
            format!("Post{}Query{}", "gres", "Builder"),
            format!("sqlx::{}", "postgres"),
        ];
        let root = Path::new(env!("CARGO_MANIFEST_DIR"));
        let allowed = root.join("src").join("db.rs");
        let mut violations = Vec::new();
        scan_for_engine_tokens(&root.join("src"), &allowed, &forbidden, &mut violations);
        scan_for_engine_tokens(&root.join("tests"), &allowed, &forbidden, &mut violations);
        violations.sort();
        assert!(
            violations.is_empty(),
            "engine-specific type violations (use the aliases in src/db.rs):\n{}",
            violations.join("\n")
        );
    }

    /// Production code must not read the database-side clock: timestamps
    /// are bound from Rust (`DbTimestamp`) so the same code runs on any
    /// engine. Test modules are excluded (inline `#[cfg(test)]` modules
    /// and `tests.rs`/`test_support.rs` files may seed with SQL clocks).
    #[test]
    fn production_code_has_no_sql_clocks() {
        // Assembled so this test does not trip its own scan if the
        // exclusion logic ever misses it.
        let now_token = format!("{}()", "now");
        let current_token = format!("current_{}", "timestamp");
        let src = Path::new(env!("CARGO_MANIFEST_DIR")).join("src");
        let mut violations = Vec::new();
        scan_for_sql_clocks(&src, &now_token, &current_token, &mut violations);
        violations.sort();
        assert!(
            violations.is_empty(),
            "SQL clock violations in production code (bind DbTimestamp from Rust):\n{}",
            violations.join("\n")
        );
    }

    fn scan_for_engine_tokens(
        dir: &Path,
        allowed: &Path,
        forbidden: &[String],
        violations: &mut Vec<String>,
    ) {
        for entry in fs::read_dir(dir).expect("read tree") {
            let path = entry.expect("read entry").path();
            if path.is_dir() {
                scan_for_engine_tokens(&path, allowed, forbidden, violations);
            } else if path.extension().and_then(|ext| ext.to_str()) == Some("rs") && path != allowed
            {
                let text = fs::read_to_string(&path).expect("read source file");
                for (line_no, line) in text.lines().enumerate() {
                    // Comments may legitimately discuss engines; code may not
                    // name the concrete types.
                    let code = strip_line_comment(line);
                    for token in forbidden {
                        if contains_token(code, token) {
                            violations.push(format!(
                                "{}:{}: forbidden engine-specific token `{token}`",
                                path.display(),
                                line_no + 1
                            ));
                        }
                    }
                }
            }
        }
    }

    fn scan_for_sql_clocks(
        dir: &Path,
        now_token: &str,
        current_token: &str,
        violations: &mut Vec<String>,
    ) {
        for entry in fs::read_dir(dir).expect("read tree") {
            let path = entry.expect("read entry").path();
            if path.is_dir() {
                scan_for_sql_clocks(&path, now_token, current_token, violations);
            } else if path.extension().and_then(|ext| ext.to_str()) == Some("rs") {
                let file_name = path.file_name().and_then(|n| n.to_str()).unwrap_or("");
                if file_name == "tests.rs" || file_name == "test_support.rs" {
                    continue;
                }
                let text = fs::read_to_string(&path).expect("read source file");
                for (line_no, line) in production_lines(&text) {
                    let code = strip_line_comment(&line);
                    let lower = code.to_ascii_lowercase();
                    let mut found: Option<String> = None;
                    if lower.contains(current_token) {
                        found = Some(current_token.to_owned());
                    } else if lower.contains("clock_timestamp") {
                        found = Some(format!("clock_{}", "timestamp"));
                    } else if contains_sql_now(code, now_token) {
                        found = Some(now_token.to_owned());
                    }
                    if let Some(found) = found {
                        violations.push(format!(
                            "{}:{}: forbidden SQL clock `{found}` in production code",
                            path.display(),
                            line_no + 1
                        ));
                    }
                }
            }
        }
    }

    /// Lines outside inline `#[cfg(test)] mod ... { ... }` blocks.
    /// A `#[cfg(test)] mod tests;` declaration does not start a block.
    fn production_lines(text: &str) -> Vec<(usize, String)> {
        let lines: Vec<&str> = text.lines().collect();
        let mut kept = Vec::new();
        let mut skipping = false;
        let mut depth: i32 = 0;
        let mut index = 0;
        while index < lines.len() {
            let line = lines[index];
            if skipping {
                depth += brace_delta(line);
                if depth <= 0 {
                    skipping = false;
                }
                index += 1;
                continue;
            }
            if line.contains("#[cfg(test)]") {
                let next = lines.get(index + 1).copied().unwrap_or("");
                if next.contains("mod ") && next.contains('{') {
                    skipping = true;
                    depth = brace_delta(line) + brace_delta(next);
                    if depth <= 0 {
                        skipping = false;
                    }
                    index += 2;
                    continue;
                }
            }
            kept.push((index + 1, line.to_owned()));
            index += 1;
        }
        kept
    }

    fn brace_delta(line: &str) -> i32 {
        let mut delta = 0;
        for ch in line.chars() {
            match ch {
                '{' => delta += 1,
                '}' => delta -= 1,
                _ => {}
            }
        }
        delta
    }

    /// Whether a line calls the SQL `now()` function, as opposed to a
    /// Rust-side `::now()`/` .now()` clock read.
    fn contains_sql_now(line: &str, now_token: &str) -> bool {
        let lower = line.to_ascii_lowercase();
        let mut start = 0;
        while let Some(pos) = lower[start..].find(now_token) {
            let pos = start + pos;
            let before_ok = (pos == 0
                || !matches!(
                    line.as_bytes()[pos - 1],
                    b':' | b'.' | b'0'..=b'9' | b'A'..=b'Z' | b'a'..=b'z' | b'_'
                ))
                && !line[..pos].trim_end().ends_with("fn");
            if before_ok {
                return true;
            }
            start = pos + now_token.len();
        }
        false
    }

    /// Truncate a line at a `//` comment that starts outside a string
    /// literal (simple per-line state; sufficient for this codebase).
    fn strip_line_comment(line: &str) -> &str {
        let bytes = line.as_bytes();
        let mut in_string = false;
        let mut escaped = false;
        let mut i = 0;
        while i < bytes.len() {
            let b = bytes[i];
            if in_string {
                if escaped {
                    escaped = false;
                } else if b == b'\\' {
                    escaped = true;
                } else if b == b'"' {
                    in_string = false;
                }
            } else if b == b'"' {
                in_string = true;
            } else if b == b'/' && bytes.get(i + 1) == Some(&b'/') {
                return &line[..i];
            }
            i += 1;
        }
        line
    }

    fn contains_token(line: &str, token: &str) -> bool {
        let bytes = line.as_bytes();
        let mut start = 0;
        while let Some(pos) = line[start..].find(token) {
            let pos = start + pos;
            let before_ok =
                pos == 0 || !(bytes[pos - 1].is_ascii_alphanumeric() || bytes[pos - 1] == b'_');
            let after = pos + token.len();
            let after_ok = after >= bytes.len()
                || !(bytes[after].is_ascii_alphanumeric() || bytes[after] == b'_');
            if before_ok && after_ok {
                return true;
            }
            start = pos + token.len();
        }
        false
    }

    fn check_api_dir(dir: &Path, violations: &mut Vec<String>) {
        if !dir.join("mod.rs").is_file() {
            violations.push(format!(
                "{}: api directory must contain mod.rs",
                dir.display()
            ));
        }

        let has_http_file = dir.join("http.rs").is_file();
        let has_http_dir = dir.join("http").join("mod.rs").is_file();
        if has_http_file == has_http_dir {
            violations.push(format!(
                "{}: api directory must contain exactly one of http.rs or http/mod.rs",
                dir.display()
            ));
        }
    }
}
