use axum::extract::FromRef;
use rmcp::{
    Json, RoleServer, handler::server::wrapper::Parameters, model::CallToolResult,
    service::RequestContext, tool, tool_router,
};
use schemars::JsonSchema;
use serde::Deserialize;
use uuid::Uuid;

use crate::catalog::api::dto::{
    ProductDetailResponse, SearchListResponse, product_to_detail_response,
    products_to_search_response,
};
use crate::catalog::domain::{ProductId, ProductSearchScope, ProductSearchSpec};
use crate::catalog::module::CatalogModule;
use crate::mcp::McpServer;
use crate::mcp::auth::read_user;
use crate::mcp::tool::{catalog_error_to_tool_error, tool_error};

const MAX_SEARCH_QUERY_CHARS: usize = 256;

#[derive(Debug, Clone, Copy, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum FoodSearchScopeParam {
    All,
    Custom,
    History,
}

impl From<FoodSearchScopeParam> for ProductSearchScope {
    fn from(scope: FoodSearchScopeParam) -> Self {
        match scope {
            FoodSearchScopeParam::All => ProductSearchScope::All,
            FoodSearchScopeParam::Custom => ProductSearchScope::Custom,
            FoodSearchScopeParam::History => ProductSearchScope::History,
        }
    }
}

#[derive(Debug, Deserialize, JsonSchema)]
pub struct SearchFoodsParams {
    /// Search text interpreted like the REST food search query.
    #[schemars(length(max = MAX_SEARCH_QUERY_CHARS))]
    pub query: String,
    /// Search scope. `history` is specific to the authenticated caller.
    pub scope: Option<FoodSearchScopeParam>,
}

#[derive(Debug, Deserialize, JsonSchema)]
pub struct GetFoodParams {
    /// Food product UUID.
    pub food_id: Uuid,
}

#[tool_router(router = catalog_tools, vis = "pub(crate)")]
impl McpServer {
    #[tool(
        description = "Search the shared food catalog with the same visibility rules as /api/foods/search. Results include per-100g nutrition. The history scope is specific to the caller.",
        annotations(read_only_hint = true)
    )]
    async fn search_foods(
        &self,
        Parameters(params): Parameters<SearchFoodsParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<Json<SearchListResponse>, CallToolResult> {
        let user = read_user(&context)?;
        if params.query.chars().count() > MAX_SEARCH_QUERY_CHARS {
            return Err(tool_error(format!(
                "query must be at most {MAX_SEARCH_QUERY_CHARS} characters"
            )));
        }
        let catalog = CatalogModule::from_ref(&self.state);
        let scope = params.scope.unwrap_or(FoodSearchScopeParam::All).into();
        let products = catalog
            .services
            .search(
                user.profile_id,
                ProductSearchSpec::parse(&params.query),
                scope,
            )
            .await
            .map_err(catalog_error_to_tool_error)?;

        Ok(Json(products_to_search_response(products)))
    }

    #[tool(
        description = "Read a food's details from the shared catalog, including nutrients per 100 g, servings, and allowed units.",
        annotations(read_only_hint = true)
    )]
    async fn get_food(
        &self,
        Parameters(params): Parameters<GetFoodParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<Json<ProductDetailResponse>, CallToolResult> {
        let user = read_user(&context)?;
        let catalog = CatalogModule::from_ref(&self.state);
        let product = catalog
            .services
            .get_product(user.profile_id, ProductId(params.food_id))
            .await
            .map_err(catalog_error_to_tool_error)?;
        let allowed_units = catalog
            .services
            .allowed_units(&product)
            .await
            .map_err(catalog_error_to_tool_error)?;

        Ok(Json(product_to_detail_response(&product, allowed_units)))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn food_search_scope_param_converts_to_product_search_scope() {
        assert_eq!(
            ProductSearchScope::from(FoodSearchScopeParam::All),
            ProductSearchScope::All
        );
        assert_eq!(
            ProductSearchScope::from(FoodSearchScopeParam::Custom),
            ProductSearchScope::Custom
        );
        assert_eq!(
            ProductSearchScope::from(FoodSearchScopeParam::History),
            ProductSearchScope::History
        );
    }

    #[test]
    fn search_foods_params_scope_is_optional() {
        let params: SearchFoodsParams =
            serde_json::from_str(r#"{"query":"chicken"}"#).expect("params should deserialize");

        assert_eq!(params.query, "chicken");
        assert!(params.scope.is_none());
    }

    #[test]
    fn search_foods_params_deserializes_snake_case_scopes() {
        for (value, expected) in [
            ("all", FoodSearchScopeParam::All),
            ("custom", FoodSearchScopeParam::Custom),
            ("history", FoodSearchScopeParam::History),
        ] {
            let json = format!(r#"{{"query":"chicken","scope":"{value}"}}"#);
            let params: SearchFoodsParams =
                serde_json::from_str(&json).expect("params should deserialize");

            let scope = params.scope.expect("scope should be present");
            assert!(
                matches!(
                    (scope, expected),
                    (FoodSearchScopeParam::All, FoodSearchScopeParam::All)
                        | (FoodSearchScopeParam::Custom, FoodSearchScopeParam::Custom)
                        | (FoodSearchScopeParam::History, FoodSearchScopeParam::History)
                ),
                "scope {value} should deserialize to {expected:?}, got {scope:?}"
            );
            assert_eq!(
                ProductSearchScope::from(scope),
                ProductSearchScope::from(expected)
            );
        }
    }

    #[test]
    fn search_foods_params_rejects_unknown_scope() {
        let result: Result<SearchFoodsParams, _> =
            serde_json::from_str(r#"{"query":"chicken","scope":"private"}"#);

        assert!(result.is_err());
    }
}
