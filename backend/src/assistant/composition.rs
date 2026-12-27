use std::sync::Arc;

use axum::extract::FromRef;

use crate::AppState;
use crate::assistant::app::chat::ChatService;
use crate::assistant::app::{
    AssistantError, FoodDraftService, FoodImageSanitizer, FoodLookupService, SearchBudget,
};
use crate::assistant::infra::llm::{Auth, ChatError, OpenAiClient, OpenAiConfig};
use crate::assistant::infra::{
    AdmissionService, CatalogVocabularyAdapter, DEFAULT_MAX_CONCURRENT_REQUESTS,
    DEFAULT_MAX_TRACKED_USERS, DEFAULT_RATE_LIMIT_WINDOW, DEFAULT_REQUESTS_PER_WINDOW,
    FoodDraftLlmAdapter, JournalDiaryReader, LlmFactExtractor, SafeImageSanitizer, TavilySearch,
};
use crate::config::{AssistantAuth, AssistantConfig};
use crate::journal::module::JournalModule;

#[derive(Clone)]
pub struct AssistantComponents {
    food_draft_service: Option<Arc<FoodDraftService>>,
    food_lookup_service: Option<Arc<FoodLookupService>>,
    chat_service: Option<Arc<ChatService>>,
    pub(crate) request_admission: Arc<AdmissionService>,
}

impl AssistantComponents {
    pub fn from_config(
        config: &AssistantConfig,
        journal: &JournalModule,
    ) -> Result<Self, AssistantError> {
        let components = match config {
            AssistantConfig::Disabled => Self::disabled(),
            AssistantConfig::Enabled(config) => {
                let auth = match &config.authentication {
                    AssistantAuth::None => Auth::None,
                    AssistantAuth::Bearer { api_key_file } => {
                        Auth::BearerFile(api_key_file.clone())
                    }
                    AssistantAuth::Header {
                        header_name,
                        api_key_file,
                    } => Auth::HeaderFile {
                        name: header_name.clone(),
                        path: api_key_file.clone(),
                    },
                };
                let chat = Arc::new(
                    OpenAiClient::new(OpenAiConfig {
                        endpoint: config.endpoint.clone(),
                        model: config.model.as_str().to_owned(),
                        auth,
                    })
                    .map_err(map_chat_startup_error)?,
                );
                let model = Arc::new(FoodDraftLlmAdapter::new(chat.clone()));
                let vocabulary = Arc::new(CatalogVocabularyAdapter::new(
                    journal.catalog.services.clone(),
                ));
                let images = config
                    .supports_images
                    .then(|| Arc::new(SafeImageSanitizer::new()) as Arc<dyn FoodImageSanitizer>);
                let components = Self::new(Some(Arc::new(FoodDraftService::new(
                    model,
                    vocabulary.clone(),
                    vocabulary.clone(),
                    images,
                ))));
                let lookup = config
                    .search
                    .as_ref()
                    .map(|search| {
                        Ok(Arc::new(FoodLookupService::new(
                            Arc::new(
                                TavilySearch::new(&search.api_key_file)
                                    .map_err(map_chat_startup_error)?,
                            ),
                            Arc::new(LlmFactExtractor::new(chat.clone())),
                            vocabulary.clone(),
                            vocabulary.clone(),
                            SearchBudget::new(search.daily_limit),
                        )))
                    })
                    .transpose()?;
                let components = components.with_chat(Arc::new(ChatService::new(
                    chat,
                    Arc::new(JournalDiaryReader::new(journal)),
                    vocabulary,
                    lookup.clone(),
                )));
                match lookup {
                    None => components,
                    Some(lookup) => components.with_food_lookup(lookup),
                }
            }
        };
        Ok(components)
    }

    /// Dependency-injection seam for tests and alternate text-draft providers.
    pub fn from_food_draft_service(food_draft_service: Arc<FoodDraftService>) -> Self {
        Self::new(Some(food_draft_service))
    }

    pub fn with_food_lookup(mut self, service: Arc<FoodLookupService>) -> Self {
        self.food_lookup_service = Some(service);
        self
    }

    pub fn with_chat(mut self, service: Arc<ChatService>) -> Self {
        self.chat_service = Some(service);
        self
    }

    pub fn disabled() -> Self {
        Self::new(None)
    }

    fn new(food_draft_service: Option<Arc<FoodDraftService>>) -> Self {
        Self {
            food_draft_service,
            food_lookup_service: None,
            chat_service: None,
            request_admission: Arc::new(AdmissionService::new(
                DEFAULT_REQUESTS_PER_WINDOW,
                DEFAULT_RATE_LIMIT_WINDOW,
                DEFAULT_MAX_CONCURRENT_REQUESTS,
                DEFAULT_MAX_TRACKED_USERS,
            )),
        }
    }

    pub fn is_enabled(&self) -> bool {
        self.food_draft_service.is_some()
    }

    pub fn supports_images(&self) -> bool {
        self.food_draft_service
            .as_ref()
            .is_some_and(|service| service.image_limits().is_some())
    }

    pub(crate) fn food_lookup_service(&self) -> Option<Arc<FoodLookupService>> {
        self.food_lookup_service.clone()
    }

    pub(crate) fn chat_service(&self) -> Option<Arc<ChatService>> {
        self.chat_service.clone()
    }

    pub(crate) fn food_draft_service(&self) -> Option<Arc<FoodDraftService>> {
        self.food_draft_service.clone()
    }
}

fn map_chat_startup_error(_error: ChatError) -> AssistantError {
    AssistantError::Internal
}

impl FromRef<AppState> for AssistantComponents {
    fn from_ref(app: &AppState) -> Self {
        app.assistant.clone()
    }
}
