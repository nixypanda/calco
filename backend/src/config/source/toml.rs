use std::path::{Path, PathBuf};
use std::str::FromStr;

use axum::http::HeaderName;
use serde::Deserialize;
use url::Url;

use super::super::{
    AssistantAuth, AssistantConfig, AssistantModel, AssistantProviderConfig, ConfigError,
    SearchConfig,
};

/// Keeps a month of searches within Tavily's 1,000 free credits.
const DEFAULT_DAILY_SEARCH_LIMIT: u32 = 30;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct RawFileConfig {
    assistant: Option<RawAssistantConfig>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct RawAssistantConfig {
    enabled: bool,
    endpoint: Option<String>,
    model: Option<String>,
    #[serde(default)]
    supports_images: bool,
    authentication: Option<RawAuth>,
    search: Option<RawSearchConfig>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct RawSearchConfig {
    provider: RawSearchProvider,
    api_key_file: Option<PathBuf>,
    daily_limit: Option<u32>,
}

#[derive(Deserialize)]
#[serde(rename_all = "lowercase")]
enum RawSearchProvider {
    Tavily,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct RawAuth {
    kind: RawAuthKind,
    api_key_file: Option<PathBuf>,
    header_name: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "lowercase")]
enum RawAuthKind {
    None,
    Bearer,
    Header,
}

impl RawFileConfig {
    fn into_assistant_config(self) -> Result<AssistantConfig, &'static str> {
        let Some(assistant) = self.assistant else {
            return Ok(AssistantConfig::Disabled);
        };

        if !assistant.enabled {
            return Ok(AssistantConfig::Disabled);
        }

        let endpoint = assistant
            .endpoint
            .ok_or("assistant.endpoint is required when the assistant is enabled")
            .and_then(parse_endpoint)?;
        let model = assistant
            .model
            .ok_or("assistant.model is required when the assistant is enabled")
            .and_then(parse_model)?;
        let authentication = assistant
            .authentication
            .ok_or("assistant.authentication is required when the assistant is enabled")?
            .into_config()?;
        let search = assistant
            .search
            .map(RawSearchConfig::into_config)
            .transpose()?;

        Ok(AssistantConfig::Enabled(AssistantProviderConfig {
            endpoint,
            model,
            supports_images: assistant.supports_images,
            authentication,
            search,
        }))
    }
}

impl RawSearchConfig {
    fn into_config(self) -> Result<SearchConfig, &'static str> {
        let RawSearchProvider::Tavily = self.provider;
        let daily_limit = self.daily_limit.unwrap_or(DEFAULT_DAILY_SEARCH_LIMIT);
        if daily_limit == 0 {
            return Err("assistant.search.daily_limit must be positive");
        }
        Ok(SearchConfig {
            api_key_file: required_api_key_file(self.api_key_file)?,
            daily_limit,
        })
    }
}

fn parse_endpoint(value: String) -> Result<Url, &'static str> {
    let endpoint =
        Url::parse(&value).map_err(|_| "assistant.endpoint must be an HTTP(S) URL with a host")?;
    if matches!(endpoint.scheme(), "http" | "https") && endpoint.host().is_some() {
        Ok(endpoint)
    } else {
        Err("assistant.endpoint must be an HTTP(S) URL with a host")
    }
}

fn parse_model(value: String) -> Result<AssistantModel, &'static str> {
    let value = value.trim();
    if value.is_empty() {
        return Err("assistant.model must not be empty");
    }
    Ok(AssistantModel::new(value.to_owned()))
}

impl RawAuth {
    fn into_config(self) -> Result<AssistantAuth, &'static str> {
        match self.kind {
            RawAuthKind::None => {
                if self.api_key_file.is_some() || self.header_name.is_some() {
                    return Err("none authentication cannot include API-key settings");
                }
                Ok(AssistantAuth::None)
            }
            RawAuthKind::Bearer => {
                if self.header_name.is_some() {
                    return Err("bearer authentication cannot include a header name");
                }
                Ok(AssistantAuth::Bearer {
                    api_key_file: required_api_key_file(self.api_key_file)?,
                })
            }
            RawAuthKind::Header => {
                let header_name = self
                    .header_name
                    .ok_or("header authentication requires a header name")?;
                let header_name = HeaderName::from_str(header_name.trim())
                    .map_err(|_| "header authentication requires a valid header name")?;
                Ok(AssistantAuth::Header {
                    header_name,
                    api_key_file: required_api_key_file(self.api_key_file)?,
                })
            }
        }
    }
}

fn required_api_key_file(value: Option<PathBuf>) -> Result<PathBuf, &'static str> {
    let path = value.ok_or("authentication requires an API-key file path")?;
    if path.as_os_str().is_empty() {
        return Err("authentication requires a non-empty API-key file path");
    }
    Ok(path)
}

pub(in crate::config) fn load(path: Option<&Path>) -> Result<AssistantConfig, ConfigError> {
    let Some(path) = path else {
        return Ok(AssistantConfig::Disabled);
    };

    let raw = std::fs::read_to_string(path).map_err(|_| ConfigError::ConfigFileUnreadable)?;
    let raw: RawFileConfig = toml_edit::de::from_str(&raw).map_err(|_| ConfigError::InvalidToml)?;
    raw.into_assistant_config()
        .map_err(|_| ConfigError::InvalidToml)
}

#[cfg(test)]
mod tests {
    use std::fs;
    use std::path::{Path, PathBuf};
    use std::sync::atomic::{AtomicUsize, Ordering};

    use rstest::rstest;

    use super::super::super::{
        AssistantAuth, AssistantConfig, AssistantProviderConfig, ConfigError,
    };
    use super::{SearchConfig, load};

    static TEMP_FILE_COUNTER: AtomicUsize = AtomicUsize::new(0);

    struct TempFile(PathBuf);

    impl TempFile {
        fn new(contents: &str) -> Self {
            let number = TEMP_FILE_COUNTER.fetch_add(1, Ordering::Relaxed);
            let path = std::env::temp_dir().join(format!(
                "calco-toml-config-test-{}-{number}",
                std::process::id()
            ));
            fs::write(&path, contents).expect("write temporary test file");
            Self(path)
        }

        fn path(&self) -> &Path {
            &self.0
        }
    }

    impl Drop for TempFile {
        fn drop(&mut self) {
            let _ = fs::remove_file(&self.0);
        }
    }

    #[test]
    fn missing_path_disables_the_assistant() {
        assert_eq!(load(None), Ok(AssistantConfig::Disabled));
    }

    #[test]
    fn unreadable_paths_do_not_leak_path_contents() {
        let missing_path = std::env::temp_dir().join(format!(
            "calco-config-missing-contains-no-secret-{}",
            std::process::id()
        ));
        let error = load(Some(&missing_path)).err().unwrap();

        assert_eq!(error, ConfigError::ConfigFileUnreadable);
        assert!(!format!("{error:?} {error}").contains("contains-no-secret"));
    }

    #[test]
    fn malformed_toml_is_rejected() {
        let file = TempFile::new(
            r#"[assistant
enabled = true
"#,
        );
        assert_eq!(load(Some(file.path())), Err(ConfigError::InvalidToml));
    }

    #[rstest]
    #[case::comment_only(
        r#"# Assistant configuration is optional
"#
    )]
    #[case::explicitly_disabled(
        r#"[assistant]
enabled = false
"#
    )]
    #[case::disabled_with_unused_fields(
        r#"[assistant]
enabled = false
endpoint = ""
model = ""

[assistant.authentication]
kind = "none"
"#
    )]
    fn absent_and_explicitly_disabled_assistant_configs_are_disabled(#[case] contents: &str) {
        let file = TempFile::new(contents);
        assert_eq!(load(Some(file.path())), Ok(AssistantConfig::Disabled));
    }

    fn enabled(config: AssistantConfig) -> AssistantProviderConfig {
        match config {
            AssistantConfig::Enabled(settings) => settings,
            AssistantConfig::Disabled => panic!("assistant is disabled"),
        }
    }

    #[test]
    fn complete_enabled_config_is_runtime_ready() {
        let file = TempFile::new(
            r#"[assistant]
enabled = true
endpoint = "https://provider.example/v1/chat/completions"
model = "  vision-model  "
supports_images = true

[assistant.authentication]
kind = "header"
header_name = "api-key"
api_key_file = "/run/secrets/provider-key"
"#,
        );
        let loaded = load(Some(file.path())).unwrap();
        let settings = enabled(loaded);

        assert_eq!(
            settings.endpoint.as_str(),
            "https://provider.example/v1/chat/completions"
        );
        assert_eq!(settings.model.as_str(), "vision-model");
        assert!(settings.supports_images);
        assert_eq!(
            settings.authentication,
            AssistantAuth::Header {
                header_name: "api-key".parse().unwrap(),
                api_key_file: PathBuf::from("/run/secrets/provider-key"),
            }
        );
    }

    #[rstest]
    #[case::none(
        r#"[assistant]
enabled = true
endpoint = "http://provider.example"
model = "model"

[assistant.authentication]
kind = "none"
"#,
        AssistantAuth::None
    )]
    #[case::bearer(
        r#"[assistant]
enabled = true
endpoint = "http://provider.example"
model = "model"

[assistant.authentication]
kind = "bearer"
api_key_file = "/run/key"
"#,
        AssistantAuth::Bearer {
            api_key_file: PathBuf::from("/run/key"),
        }
    )]
    #[case::header(
        r#"[assistant]
enabled = true
endpoint = "http://provider.example"
model = "model"

[assistant.authentication]
kind = "header"
header_name = "api-key"
api_key_file = "/run/key"
"#,
        AssistantAuth::Header {
            header_name: "api-key".parse().unwrap(),
            api_key_file: PathBuf::from("/run/key"),
        }
    )]
    fn authentication_variants_are_supported(
        #[case] contents: &str,
        #[case] expected: AssistantAuth,
    ) {
        let file = TempFile::new(contents);
        let loaded = load(Some(file.path())).unwrap();
        assert_eq!(enabled(loaded).authentication, expected);
    }

    #[test]
    fn search_is_optional_and_has_a_default_daily_limit() {
        let base = r#"[assistant]
enabled = true
endpoint = "http://provider.example"
model = "model"

[assistant.authentication]
kind = "none"
"#;
        let search = |extra: &str| {
            let file = TempFile::new(&format!("{base}{extra}"));
            load(Some(file.path())).map(|config| enabled(config).search)
        };

        assert_eq!(search(""), Ok(None));
        assert_eq!(
            search("[assistant.search]\nprovider = \"tavily\"\napi_key_file = \"/run/tavily\"\n"),
            Ok(Some(SearchConfig {
                api_key_file: PathBuf::from("/run/tavily"),
                daily_limit: 30,
            }))
        );
        for invalid in [
            "[assistant.search]\nprovider = \"tavily\"\n",
            "[assistant.search]\nprovider = \"other\"\napi_key_file = \"/k\"\n",
            "[assistant.search]\nprovider = \"tavily\"\napi_key_file = \"/k\"\ndaily_limit = 0\n",
        ] {
            assert_eq!(search(invalid), Err(ConfigError::InvalidToml), "{invalid}");
        }
    }

    #[rstest]
    #[case::unknown_top_level_field(
        r#"unexpected = true
"#
    )]
    #[case::unknown_assistant_field(
        r#"[assistant]
enabled = false
unexpected = true
"#
    )]
    #[case::non_http_endpoint(
        r#"[assistant]
enabled = true
endpoint = "ftp://provider.example"
model = "model"

[assistant.authentication]
kind = "none"
"#
    )]
    #[case::blank_model(
        r#"[assistant]
enabled = true
endpoint = "http://provider.example"
model = "   "

[assistant.authentication]
kind = "none"
"#
    )]
    #[case::unparseable_endpoint(
        r#"[assistant]
enabled = true
endpoint = "not a URL"
model = "model"

[assistant.authentication]
kind = "none"
"#
    )]
    #[case::unsupported_authentication_kind(
        r#"[assistant]
enabled = true
endpoint = "http://provider.example"
model = "model"

[assistant.authentication]
kind = "other"
"#
    )]
    #[case::none_authentication_with_api_key(
        r#"[assistant]
enabled = true
endpoint = "http://provider.example"
model = "model"

[assistant.authentication]
kind = "none"
api_key_file = "/run/key"
"#
    )]
    #[case::bearer_authentication_without_api_key(
        r#"[assistant]
enabled = true
endpoint = "http://provider.example"
model = "model"

[assistant.authentication]
kind = "bearer"
"#
    )]
    #[case::bearer_authentication_with_empty_api_key(
        r#"[assistant]
enabled = true
endpoint = "http://provider.example"
model = "model"

[assistant.authentication]
kind = "bearer"
api_key_file = ""
"#
    )]
    #[case::bearer_authentication_with_header_name(
        r#"[assistant]
enabled = true
endpoint = "http://provider.example"
model = "model"

[assistant.authentication]
kind = "bearer"
api_key_file = "/run/key"
header_name = "api-key"
"#
    )]
    #[case::header_authentication_without_header_name(
        r#"[assistant]
enabled = true
endpoint = "http://provider.example"
model = "model"

[assistant.authentication]
kind = "header"
api_key_file = "/run/key"
"#
    )]
    #[case::header_authentication_with_invalid_name(
        r#"[assistant]
enabled = true
endpoint = "http://provider.example"
model = "model"

[assistant.authentication]
kind = "header"
header_name = "not a header"
api_key_file = "/run/key"
"#
    )]
    #[case::header_authentication_with_empty_api_key(
        r#"[assistant]
enabled = true
endpoint = "http://provider.example"
model = "model"

[assistant.authentication]
kind = "header"
header_name = "api-key"
api_key_file = ""
"#
    )]
    #[case::non_boolean_enabled(
        r#"[assistant]
enabled = "true"
"#
    )]
    #[case::missing_endpoint(
        r#"[assistant]
enabled = true
model = "model"

[assistant.authentication]
kind = "none"
"#
    )]
    #[case::missing_model(
        r#"[assistant]
enabled = true
endpoint = "http://provider.example"

[assistant.authentication]
kind = "none"
"#
    )]
    #[case::missing_authentication(
        r#"[assistant]
enabled = true
endpoint = "http://provider.example"
model = "model"
"#
    )]
    fn invalid_configs_are_rejected(#[case] contents: &str) {
        let file = TempFile::new(contents);
        assert_eq!(
            load(Some(file.path())),
            Err(ConfigError::InvalidToml),
            "{contents}"
        );
    }
}
