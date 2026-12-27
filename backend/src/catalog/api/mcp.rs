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
    CreateCustomFoodRequest, CustomFoodListResponse, UpdateCustomFoodRequest,
    custom_food_request_to_input, custom_foods_to_list_response,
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

#[derive(Debug, Deserialize, JsonSchema)]
pub struct ListCustomFoodsParams {}

#[derive(Debug, Deserialize, JsonSchema)]
pub struct UpdateCustomFoodParams {
    /// UUID of the caller's custom food to update.
    pub food_id: Uuid,
    /// Replacement food fields, identical to `create_custom_food`.
    #[serde(flatten)]
    pub food: UpdateCustomFoodRequest,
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
        // Loaded before the write so a lookup failure cannot follow a commit.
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
            custom_food_request_to_input(params.food.food).map_err(catalog_error_to_tool_error)?;
        // Loaded before the write so a lookup failure cannot follow a commit.
        let all_units = catalog
            .services
            .list_units()
            .await
            .map_err(catalog_error_to_tool_error)?;
        let product = catalog
            .services
            .update_custom_food(
                user.profile_id,
                ProductId(params.food_id),
                input,
                params.food.expected_updated_at,
            )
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
    use super::*;

    #[test]
    fn update_custom_food_schema_flattens_the_create_body() {
        let schema = schemars::schema_for!(UpdateCustomFoodParams).to_value();
        let mut properties: Vec<&str> = schema["properties"]
            .as_object()
            .expect("schema properties")
            .keys()
            .map(String::as_str)
            .collect();
        properties.sort_unstable();
        let mut required: Vec<&str> = schema["required"]
            .as_array()
            .expect("required properties")
            .iter()
            .filter_map(serde_json::Value::as_str)
            .collect();
        required.sort_unstable();

        assert_eq!(
            properties,
            [
                "barcode",
                "brand",
                "categories",
                "default_quantity",
                "default_unit",
                "expected_updated_at",
                "food_id",
                "name",
                "nutrients",
                "servings",
                "source_url"
            ]
        );
        assert_eq!(required, ["food_id", "name", "nutrients", "servings"]);
    }
}
