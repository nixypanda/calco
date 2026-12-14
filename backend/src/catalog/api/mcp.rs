use axum::extract::FromRef;
use rmcp::{
    Json, RoleServer, handler::server::wrapper::Parameters, model::CallToolResult,
    service::RequestContext, tool, tool_router,
};
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::catalog::api::dto::{
    ProductDetailResponse, SearchListResponse, product_to_detail_response,
    products_to_search_response,
};
use crate::catalog::api::http::{
    CreateCustomFoodRequest, CustomFoodListResponse, custom_food_request_to_input,
    custom_foods_to_list_response,
};
use crate::catalog::domain::{Product, ProductId, ProductSearchScope, ProductSearchSpec};
use crate::catalog::module::CatalogModule;
use crate::mcp::McpServer;
use crate::mcp::auth::{read_user, write_user};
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

/// Custom-food listing takes no arguments; results follow the shared catalog
/// visibility rules.
#[derive(Debug, Deserialize, JsonSchema)]
pub struct ListCustomFoodsParams {}

/// Same body as REST custom-food create, with the target `food_id` at the top
/// level. `#[serde(flatten)]` keeps the field list identical to
/// `CreateCustomFoodRequest` and schemars renders those fields as top-level
/// properties of the tool input schema.
#[derive(Debug, Deserialize, JsonSchema)]
pub struct UpdateCustomFoodParams {
    /// UUID of the caller's custom food to update.
    pub food_id: Uuid,
    /// Replacement food fields, identical to `create_custom_food`.
    #[serde(flatten)]
    pub food: CreateCustomFoodRequest,
}

#[derive(Debug, Deserialize, JsonSchema)]
pub struct DeleteCustomFoodParams {
    /// UUID of the caller's custom food to delete.
    pub food_id: Uuid,
}

#[derive(Debug, Serialize, JsonSchema)]
pub struct DeleteCustomFoodResponse {
    pub deleted: bool,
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

        Ok(Json(
            product_detail_with_allowed_units(&catalog, &product).await?,
        ))
    }

    #[tool(
        description = "List all custom foods in the shared catalog, matching GET /api/foods/custom. Custom foods are globally visible to authenticated users, while create, update, and delete remain creator-only. Items include per-100 g nutrients, servings, and allowed units.",
        annotations(read_only_hint = true)
    )]
    async fn list_custom_foods(
        &self,
        Parameters(_params): Parameters<ListCustomFoodsParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<Json<CustomFoodListResponse>, CallToolResult> {
        let user = read_user(&context)?;
        let catalog = CatalogModule::from_ref(&self.state);
        let products = catalog
            .services
            .list_custom_foods(user.profile_id)
            .await
            .map_err(catalog_error_to_tool_error)?;
        let response = custom_foods_to_list_response(&catalog, &products)
            .await
            .map_err(catalog_error_to_tool_error)?;

        Ok(Json(response))
    }

    #[tool(
        description = "Create a custom food owned by the authenticated profile. Custom-food writes are creator-only, so only the owner can later update or delete it. Accepts the same fields as POST /api/foods/custom and returns the full food detail, including allowed units. Required per 100 g: ENERGY_KCAL, PROTEIN_G, CARBS_G, and FAT_G.",
        annotations(read_only_hint = false, destructive_hint = false)
    )]
    async fn create_custom_food(
        &self,
        Parameters(params): Parameters<CreateCustomFoodRequest>,
        context: RequestContext<RoleServer>,
    ) -> Result<Json<ProductDetailResponse>, CallToolResult> {
        let user = write_user(&context)?;
        let catalog = CatalogModule::from_ref(&self.state);
        let input = custom_food_request_to_input(params).map_err(catalog_error_to_tool_error)?;
        // Load units before the write so a unit lookup failure cannot leave a
        // committed food behind with no tool response.
        let all_units = catalog
            .services
            .list_units()
            .await
            .map_err(catalog_error_to_tool_error)?;
        let product = catalog
            .services
            .create_custom_food(user.profile_id, input)
            .await
            .map_err(catalog_error_to_tool_error)?;
        let allowed_units = catalog.services.filter_allowed_units(&product, &all_units);

        Ok(Json(product_to_detail_response(&product, allowed_units)))
    }

    #[tool(
        description = "Replace one of the authenticated profile's custom foods. Accepts food_id plus the same fields as create_custom_food and returns the full food detail, including allowed units. Only the owner may update the food; foreign or unknown food ids return `food not found`.",
        annotations(read_only_hint = false, destructive_hint = false)
    )]
    async fn update_custom_food(
        &self,
        Parameters(params): Parameters<UpdateCustomFoodParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<Json<ProductDetailResponse>, CallToolResult> {
        let user = write_user(&context)?;
        let catalog = CatalogModule::from_ref(&self.state);
        let input =
            custom_food_request_to_input(params.food).map_err(catalog_error_to_tool_error)?;
        // Load units before the write so a unit lookup failure cannot leave a
        // committed food behind with no tool response.
        let all_units = catalog
            .services
            .list_units()
            .await
            .map_err(catalog_error_to_tool_error)?;
        let product = catalog
            .services
            .update_custom_food(user.profile_id, ProductId(params.food_id), input)
            .await
            .map_err(catalog_error_to_tool_error)?;
        let allowed_units = catalog.services.filter_allowed_units(&product, &all_units);

        Ok(Json(product_to_detail_response(&product, allowed_units)))
    }

    #[tool(
        description = "Delete one of the authenticated profile's custom foods, removing it from the catalog. The food disappears from listings and can no longer be read or logged. Only the owner may delete it; foreign or unknown food ids return `food not found`.",
        annotations(read_only_hint = false, destructive_hint = true)
    )]
    async fn delete_custom_food(
        &self,
        Parameters(params): Parameters<DeleteCustomFoodParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<Json<DeleteCustomFoodResponse>, CallToolResult> {
        let user = write_user(&context)?;
        let catalog = CatalogModule::from_ref(&self.state);
        catalog
            .services
            .delete_custom_food(user.profile_id, ProductId(params.food_id))
            .await
            .map_err(catalog_error_to_tool_error)?;

        Ok(Json(DeleteCustomFoodResponse { deleted: true }))
    }
}

// ─── Helpers ───────────────────────────────────────────────────

async fn product_detail_with_allowed_units(
    catalog: &CatalogModule,
    product: &Product,
) -> Result<ProductDetailResponse, CallToolResult> {
    let allowed_units = catalog
        .services
        .allowed_units(product)
        .await
        .map_err(catalog_error_to_tool_error)?;

    Ok(product_to_detail_response(product, allowed_units))
}

#[cfg(test)]
mod tests {
    use rust_decimal::Decimal;
    use serde_json::{Map, Value};

    use super::*;
    use crate::catalog::error::CatalogError;

    const SAMPLE_FOOD_ID: &str = "22222222-2222-2222-2222-222222222222";

    fn sample_food_id() -> Uuid {
        Uuid::parse_str(SAMPLE_FOOD_ID).expect("sample food id should parse")
    }

    fn error_text(result: &CallToolResult) -> String {
        assert_eq!(result.is_error, Some(true));
        result
            .content
            .first()
            .and_then(|content| content.as_text())
            .map(|text| text.text.clone())
            .expect("tool error should contain a text content block")
    }

    /// Root schema with `$defs` resolved, which is what the MCP transport
    /// advertises for a tool's input schema.
    fn root_schema<T: JsonSchema>() -> Value {
        schemars::SchemaGenerator::default()
            .into_root_schema_for::<T>()
            .to_value()
    }

    fn schema_properties<T: JsonSchema>() -> Map<String, Value> {
        root_schema::<T>()
            .get("properties")
            .and_then(Value::as_object)
            .cloned()
            .unwrap_or_default()
    }

    fn required_properties<T: JsonSchema>() -> Vec<String> {
        root_schema::<T>()
            .get("required")
            .and_then(Value::as_array)
            .map(|required| {
                required
                    .iter()
                    .filter_map(Value::as_str)
                    .map(str::to_owned)
                    .collect()
            })
            .unwrap_or_default()
    }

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

    #[test]
    fn list_custom_foods_params_schema_takes_no_arguments() {
        assert!(schema_properties::<ListCustomFoodsParams>().is_empty());
        assert!(required_properties::<ListCustomFoodsParams>().is_empty());
    }

    #[test]
    fn create_custom_food_params_deserialize_like_the_rest_body() {
        let params: CreateCustomFoodRequest = serde_json::from_str(
            r#"{
                "name": "Overnight oats",
                "brand": "Home",
                "categories": ["breakfast"],
                "default_quantity": "1",
                "default_unit": "serving",
                "nutrients": [
                    {
                        "code": "ENERGY_KCAL",
                        "amount_per_100g": "350",
                        "source": "user",
                        "confidence": "approved"
                    },
                    {
                        "code": "PROTEIN_G",
                        "amount_per_100g": "12.5"
                    }
                ],
                "servings": [{"unit": "serving", "grams_per_unit": "80"}]
            }"#,
        )
        .expect("create params should deserialize");

        assert_eq!(params.name, "Overnight oats");
        assert_eq!(params.brand.as_deref(), Some("Home"));
        assert_eq!(params.categories, vec!["breakfast".to_string()]);
        assert_eq!(params.default_quantity, Some(Decimal::new(1, 0)));
        assert_eq!(params.default_unit.as_deref(), Some("serving"));
        assert_eq!(params.nutrients.len(), 2);
        assert_eq!(params.nutrients[0].code, "ENERGY_KCAL");
        assert_eq!(params.nutrients[0].amount_per_100g, Decimal::new(350, 0));
        assert_eq!(params.nutrients[0].source.as_deref(), Some("user"));
        assert_eq!(params.nutrients[0].confidence.as_deref(), Some("approved"));
        assert_eq!(params.nutrients[1].source, None);
        assert_eq!(params.nutrients[1].confidence, None);
        assert_eq!(params.servings.len(), 1);
        assert_eq!(params.servings[0].unit, "serving");
        assert_eq!(params.servings[0].grams_per_unit, Decimal::new(80, 0));
    }

    #[test]
    fn create_custom_food_params_default_optional_fields() {
        let params: CreateCustomFoodRequest =
            serde_json::from_str(r#"{"name":"Oats","nutrients":[],"servings":[]}"#)
                .expect("minimal create params should deserialize");

        assert_eq!(params.name, "Oats");
        assert!(params.brand.is_none());
        assert!(params.categories.is_empty());
        assert!(params.default_quantity.is_none());
        assert!(params.default_unit.is_none());
        assert!(params.nutrients.is_empty());
        assert!(params.servings.is_empty());
    }

    #[test]
    fn create_custom_food_params_require_body_arrays() {
        let result: Result<CreateCustomFoodRequest, _> = serde_json::from_str(r#"{"name":"Oats"}"#);

        assert!(result.is_err());
    }

    #[test]
    fn update_custom_food_params_deserialize_food_id_and_flattened_body() {
        let json = format!(
            r#"{{
                "food_id": "{SAMPLE_FOOD_ID}",
                "name": "Overnight oats",
                "brand": "Home",
                "categories": ["breakfast"],
                "default_quantity": 1,
                "default_unit": "serving",
                "nutrients": [{{"code": "PROTEIN_G", "amount_per_100g": 12.5}}],
                "servings": [{{"unit": "serving", "grams_per_unit": 80}}]
            }}"#
        );
        let params: UpdateCustomFoodParams =
            serde_json::from_str(&json).expect("update params should deserialize");

        assert_eq!(params.food_id, sample_food_id());
        assert_eq!(params.food.name, "Overnight oats");
        assert_eq!(params.food.brand.as_deref(), Some("Home"));
        assert_eq!(params.food.categories, vec!["breakfast".to_string()]);
        assert_eq!(params.food.default_quantity, Some(Decimal::new(1, 0)));
        assert_eq!(params.food.default_unit.as_deref(), Some("serving"));
        assert_eq!(params.food.nutrients.len(), 1);
        assert_eq!(params.food.nutrients[0].code, "PROTEIN_G");
        assert_eq!(params.food.servings.len(), 1);
        assert!(
            custom_food_request_to_input(params.food).is_ok(),
            "flattened update body should reuse the REST conversion path"
        );
    }

    #[test]
    fn update_custom_food_params_require_food_id_and_body_fields() {
        let missing_body: Result<UpdateCustomFoodParams, _> = serde_json::from_str(&format!(
            r#"{{"food_id":"{SAMPLE_FOOD_ID}","name":"Oats"}}"#
        ));
        assert!(missing_body.is_err());

        let missing_food_id: Result<UpdateCustomFoodParams, _> =
            serde_json::from_str(r#"{"name":"Oats","nutrients":[],"servings":[]}"#);
        assert!(missing_food_id.is_err());
    }

    #[test]
    fn update_custom_food_params_schema_flattens_body_fields_to_top_level() {
        let properties = schema_properties::<UpdateCustomFoodParams>();

        for name in [
            "food_id",
            "name",
            "brand",
            "categories",
            "default_quantity",
            "default_unit",
            "nutrients",
            "servings",
        ] {
            assert!(
                properties.contains_key(name),
                "update schema should expose top-level {name}, got {:?}",
                properties.keys().collect::<Vec<_>>()
            );
        }
        assert!(
            !properties.contains_key("food"),
            "flattened body must not appear as a nested `food` object"
        );

        let required = required_properties::<UpdateCustomFoodParams>();
        for name in ["food_id", "name", "nutrients", "servings"] {
            assert!(
                required.contains(&name.to_string()),
                "update schema should require {name}, got {required:?}"
            );
        }
    }

    #[test]
    fn create_custom_food_params_schema_matches_the_rest_body() {
        let properties = schema_properties::<CreateCustomFoodRequest>();

        for name in [
            "name",
            "brand",
            "categories",
            "default_quantity",
            "default_unit",
            "nutrients",
            "servings",
        ] {
            assert!(
                properties.contains_key(name),
                "create schema should expose {name}, got {:?}",
                properties.keys().collect::<Vec<_>>()
            );
        }
        assert!(!properties.contains_key("food_id"));
    }

    #[test]
    fn delete_custom_food_params_deserialize_food_id() {
        let json = format!(r#"{{"food_id":"{SAMPLE_FOOD_ID}"}}"#);
        let params: DeleteCustomFoodParams =
            serde_json::from_str(&json).expect("delete params should deserialize");

        assert_eq!(params.food_id, sample_food_id());
    }

    #[test]
    fn delete_custom_food_params_schema_only_requires_food_id() {
        let properties = schema_properties::<DeleteCustomFoodParams>();

        assert_eq!(properties.keys().collect::<Vec<_>>(), vec!["food_id"]);
        assert_eq!(
            required_properties::<DeleteCustomFoodParams>(),
            vec!["food_id".to_string()]
        );
    }

    #[test]
    fn custom_food_request_to_input_rejects_half_a_default_portion() {
        let request = CreateCustomFoodRequest {
            name: "Oats".to_string(),
            brand: None,
            categories: Vec::new(),
            default_quantity: Some(Decimal::new(1, 0)),
            default_unit: None,
            nutrients: Vec::new(),
            servings: Vec::new(),
        };

        let error = custom_food_request_to_input(request)
            .expect_err("half a default portion should be rejected");

        assert!(matches!(
            error,
            CatalogError::Validation(message)
                if message == "default quantity and default unit must be provided together"
        ));
    }

    #[test]
    fn foreign_or_missing_foods_map_to_food_not_found() {
        for error in [
            CatalogError::NotFound(format!("product {SAMPLE_FOOD_ID} not found")),
            CatalogError::Forbidden("product belongs to another profile".to_string()),
        ] {
            let original = error.to_string();
            let result = catalog_error_to_tool_error(error);
            let text = error_text(&result);

            assert_eq!(text, "food not found");
            assert!(
                !text.contains(&original),
                "underlying message must not leak"
            );
        }
    }
}
