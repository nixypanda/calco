module Page.Meal.Show exposing
    ( LoadedModel
    , LoadingModel
    , Model(..)
    , Msg(..)
    , OutMsg(..)
    , init
    , isBusy
    , loadId
    , modalView
    , modelId
    , skeletonView
    , update
    , view
    )

import Api.Client as Client
import Api.Foods as Foods exposing (ProductDetail, UnitItem)
import Api.Meals as MealsApi exposing (Meal, MealNutritionResponse)
import Data.ItemNameLookup as ItemNameLookup
import Data.ItemRef as ItemRef
import Data.Nutrition as Nutrition exposing (defaultCode)
import Data.Route exposing (Route(..))
import Element exposing (Element)
import Element.Font as Font
import I18n
import Translations.Ids exposing (TranslationId(..))
import Ui.Button as Button
import Ui.Common as UiCommon
import Ui.DesignTokens as DesignTokens
import Ui.Env exposing (Env)
import Ui.Feedback as Feedback
import Ui.Icon as Icon
import Ui.Page as UiPage
import Ui.Skeleton as Skeleton
import Ui.Surface as Surface
import Ui.Theme exposing (Theme)
import Ui.Typography as Typography
import View.ApiProblem as ApiProblem
import View.DeleteModal exposing (DeleteState(..))
import View.Nutrients exposing (NutritionInput, NutritionState(..), defaultNutritionInput)
import View.QuantityInput



-- MODEL


type Model
    = Loading LoadingModel
    | LoadFailed { mealId : String, error : Client.ApiError }
    | Loaded LoadedModel


type alias LoadingModel =
    { mealId : String, units : List UnitItem, nutrition : NutritionState }


type alias LoadedModel =
    { mealId : String
    , meal : Meal
    , productNames : ItemNameLookup.Names
    , units : List UnitItem
    , nutrition : NutritionState
    , delete : DeleteState
    }


type OutMsg
    = NoOp
    | RequestInitialData String
    | RequestProductDetail String
    | RequestNutrientPreview String String String
    | RequestDeleteMeal String
    | Navigate Route
    | SessionExpired


init : String -> ( Model, OutMsg )
init mealId =
    ( Loading
        { mealId = mealId
        , units = fallbackUnits
        , nutrition = NutritionLoading defaultNutritionInput
        }
    , RequestInitialData mealId
    )


{-| Only the initial fetch is busy; `LoadFailed` is a settled error state.
-}
isBusy : Model -> Bool
isBusy model =
    case model of
        Loading _ ->
            True

        _ ->
            False



-- UPDATE


type Msg
    = MealLoaded String (Result Client.ApiError Meal)
    | ProductDetailLoaded String (Result Client.ApiError ProductDetail)
    | UnitsLoaded (Result Client.ApiError Foods.UnitListResponse)
    | AmountChanged String
    | UnitChanged String
    | ToggleUnitDropdown
    | NutrientPreviewLoaded String (Result Client.ApiError MealNutritionResponse)
    | DeleteClicked
    | CancelDeleteClicked
    | ConfirmDeleteClicked
    | DeleteCompleted (Result Client.ApiError ())
    | EditClicked
    | BackClicked
    | RetryClicked


modelId : Model -> String
modelId model =
    case model of
        Loading loading ->
            loading.mealId

        Loaded loaded ->
            loaded.mealId

        LoadFailed failed ->
            failed.mealId


{-| A load or preview response is applied only when it names this pane and the
pane has not already failed. A failed pane stays failed until an explicit
retry, matching `Food/Show`.
-}
acceptsLoad : String -> Model -> Bool
acceptsLoad incomingId model =
    case model of
        Loading loading ->
            loading.mealId == incomingId

        Loaded loaded ->
            loaded.mealId == incomingId

        LoadFailed _ ->
            False


loadId : Msg -> Maybe String
loadId msg =
    case msg of
        MealLoaded mealId _ ->
            Just mealId

        NutrientPreviewLoaded mealId _ ->
            Just mealId

        _ ->
            Nothing


update : Msg -> Model -> ( Model, Cmd Msg, OutMsg )
update msg model =
    case msg of
        MealLoaded incomingId result ->
            if not (acceptsLoad incomingId model) then
                ( model, Cmd.none, NoOp )

            else
                case result of
                    Ok meal ->
                        let
                            loaded : LoadedModel
                            loaded =
                                loadedFromMeal meal model
                        in
                        ( Loaded loaded, Cmd.none, requestProductNames (uniqueProductIds meal) )

                    Err error ->
                        failure error model

        ProductDetailLoaded productId result ->
            case model of
                Loaded loaded ->
                    let
                        name : String
                        name =
                            case result of
                                Ok product ->
                                    product.name

                                Err _ ->
                                    I18n.en TidMealUnknownFood

                        nextLoaded : LoadedModel
                        nextLoaded =
                            { loaded
                                | productNames =
                                    ItemNameLookup.insertProduct productId name loaded.productNames
                            }
                    in
                    ( Loaded nextLoaded, Cmd.none, nextProductNameRequest productId nextLoaded )

                _ ->
                    ( model, Cmd.none, NoOp )

        UnitsLoaded result ->
            case result of
                Ok response ->
                    ( mapUnits (unitsOrFallback response.items) model, Cmd.none, NoOp )

                Err _ ->
                    ( mapUnits fallbackUnits model, Cmd.none, NoOp )

        AmountChanged value ->
            case model of
                Loaded loaded ->
                    requestNutritionFor
                        { loaded
                            | nutrition =
                                mapNutritionInput
                                    (\input -> { input | amount = value, unitOpen = False })
                                    loaded.nutrition
                        }

                _ ->
                    ( model, Cmd.none, NoOp )

        UnitChanged value ->
            case model of
                Loaded loaded ->
                    requestNutritionFor
                        { loaded
                            | nutrition =
                                mapNutritionInput
                                    (\input -> { input | unit = value, unitOpen = False })
                                    loaded.nutrition
                        }

                _ ->
                    ( model, Cmd.none, NoOp )

        ToggleUnitDropdown ->
            case model of
                Loaded loaded ->
                    ( Loaded
                        { loaded
                            | nutrition =
                                mapNutritionInput
                                    (\input -> { input | unitOpen = not input.unitOpen })
                                    loaded.nutrition
                        }
                    , Cmd.none
                    , NoOp
                    )

                _ ->
                    ( model, Cmd.none, NoOp )

        NutrientPreviewLoaded incomingId result ->
            if not (acceptsLoad incomingId model) then
                ( model, Cmd.none, NoOp )

            else
                applyNutritionResult result model

        DeleteClicked ->
            case model of
                Loaded loaded ->
                    ( Loaded { loaded | delete = DeleteConfirming }, Cmd.none, NoOp )

                _ ->
                    ( model, Cmd.none, NoOp )

        CancelDeleteClicked ->
            case model of
                Loaded loaded ->
                    ( Loaded { loaded | delete = DeleteIdle }, Cmd.none, NoOp )

                _ ->
                    ( model, Cmd.none, NoOp )

        ConfirmDeleteClicked ->
            case model of
                Loaded loaded ->
                    case loaded.delete of
                        DeleteConfirming ->
                            ( Loaded { loaded | delete = Deleting }
                            , Cmd.none
                            , RequestDeleteMeal loaded.mealId
                            )

                        DeleteFailed _ ->
                            ( Loaded { loaded | delete = Deleting }
                            , Cmd.none
                            , RequestDeleteMeal loaded.mealId
                            )

                        _ ->
                            ( model, Cmd.none, NoOp )

                _ ->
                    ( model, Cmd.none, NoOp )

        DeleteCompleted result ->
            case model of
                Loaded loaded ->
                    if loaded.delete == Deleting then
                        case result of
                            Ok _ ->
                                ( model, Cmd.none, Navigate MealList )

                            Err error ->
                                Client.failure
                                    { noOp = NoOp
                                    , sessionExpired = SessionExpired
                                    , applyError = applyDeleteError
                                    }
                                    error
                                    model

                    else
                        ( model, Cmd.none, NoOp )

                _ ->
                    ( model, Cmd.none, NoOp )

        BackClicked ->
            ( model, Cmd.none, Navigate MealList )

        RetryClicked ->
            case model of
                LoadFailed failed ->
                    let
                        ( loading, outMsg ) =
                            init failed.mealId
                    in
                    ( loading, Cmd.none, outMsg )

                _ ->
                    ( model, Cmd.none, NoOp )

        EditClicked ->
            case model of
                Loaded loaded ->
                    ( model, Cmd.none, Navigate (MealEdit loaded.mealId) )

                _ ->
                    ( model, Cmd.none, NoOp )


uniqueProductIds : Meal -> List String
uniqueProductIds meal =
    meal.components
        |> List.filterMap
            (\component ->
                case component.item.itemType of
                    ItemRef.Product ->
                        Just component.item.id

                    ItemRef.Meal ->
                        Nothing
            )
        |> ItemNameLookup.uniqueProductIds


requestProductNames : List String -> OutMsg
requestProductNames ids =
    ItemNameLookup.nextMissingProductId Nothing ids ItemNameLookup.empty
        |> Maybe.map RequestProductDetail
        |> Maybe.withDefault NoOp


nextProductNameRequest : String -> LoadedModel -> OutMsg
nextProductNameRequest completedId loaded =
    uniqueProductIds loaded.meal
        |> (\ids ->
                ItemNameLookup.nextMissingProductId (Just completedId) ids loaded.productNames
           )
        |> Maybe.map RequestProductDetail
        |> Maybe.withDefault NoOp


componentNameView : Theme -> LoadedModel -> String -> Element Msg
componentNameView theme loaded id =
    if ItemNameLookup.isLoaded (ItemNameLookup.productRef id) loaded.productNames then
        Element.el [ Typography.body, Font.color theme.text ]
            (Element.text
                (ItemNameLookup.nameFor "" (ItemNameLookup.productRef id) loaded.productNames)
            )

    else
        Skeleton.bar theme


requestNutritionFor : LoadedModel -> ( Model, Cmd Msg, OutMsg )
requestNutritionFor loaded =
    let
        input : NutritionInput
        input =
            nutritionInput loaded.nutrition
    in
    case String.toFloat input.amount of
        Just amount ->
            if amount > 0 then
                ( Loaded { loaded | nutrition = NutritionLoading input }
                , Cmd.none
                , RequestNutrientPreview loaded.mealId input.amount input.unit
                )

            else
                clearNutritionPreview loaded

        Nothing ->
            clearNutritionPreview loaded


clearNutritionPreview : LoadedModel -> ( Model, Cmd Msg, OutMsg )
clearNutritionPreview loaded =
    ( Loaded { loaded | nutrition = NutritionUnavailable (nutritionInput loaded.nutrition) }
    , Cmd.none
    , NoOp
    )


nutritionInput : NutritionState -> NutritionInput
nutritionInput =
    View.Nutrients.nutritionInput


mapNutritionInput : (NutritionInput -> NutritionInput) -> NutritionState -> NutritionState
mapNutritionInput =
    View.Nutrients.mapNutritionInput


loadedFromMeal : Meal -> Model -> LoadedModel
loadedFromMeal meal model =
    case model of
        Loading loading ->
            { mealId = loading.mealId
            , meal = meal
            , productNames = ItemNameLookup.empty
            , units = loading.units
            , nutrition = loading.nutrition
            , delete = DeleteIdle
            }

        Loaded loaded ->
            { loaded | meal = meal, productNames = ItemNameLookup.empty, delete = DeleteIdle }

        LoadFailed _ ->
            { mealId = meal.id
            , meal = meal
            , productNames = ItemNameLookup.empty
            , units = fallbackUnits
            , nutrition = NutritionLoading defaultNutritionInput
            , delete = DeleteIdle
            }


mapUnits : List UnitItem -> Model -> Model
mapUnits units model =
    case model of
        Loading loading ->
            Loading { loading | units = units }

        Loaded loaded ->
            Loaded { loaded | units = units }

        LoadFailed _ ->
            model


unitsOrFallback : List UnitItem -> List UnitItem
unitsOrFallback units =
    if List.isEmpty units then
        fallbackUnits

    else
        units


applyNutritionResult :
    Result Client.ApiError MealNutritionResponse
    -> Model
    -> ( Model, Cmd Msg, OutMsg )
applyNutritionResult result model =
    case result of
        Ok response ->
            ( mapNutrition
                (\nutrition ->
                    let
                        input : NutritionInput
                        input =
                            nutritionInput nutrition
                    in
                    if
                        response.quantity.amount
                            == input.amount
                            && response.quantity.unit
                            == input.unit
                    then
                        NutritionLoaded input response.nutrients

                    else
                        nutrition
                )
                model
            , Cmd.none
            , NoOp
            )

        Err error ->
            Client.failure
                { noOp = NoOp
                , sessionExpired = SessionExpired
                , applyError =
                    \_ current ->
                        mapNutrition
                            (\nutrition -> NutritionFailed (nutritionInput nutrition) error)
                            current
                }
                error
                model


mapNutrition : (NutritionState -> NutritionState) -> Model -> Model
mapNutrition transform model =
    case model of
        Loading loading ->
            Loading { loading | nutrition = transform loading.nutrition }

        Loaded loaded ->
            Loaded { loaded | nutrition = transform loaded.nutrition }

        LoadFailed _ ->
            model


applyDeleteError : Client.ApiError -> Model -> Model
applyDeleteError error model =
    case model of
        Loaded loaded ->
            Loaded { loaded | delete = DeleteFailed error }

        _ ->
            model


fallbackUnits : List UnitItem
fallbackUnits =
    [ { code = defaultCode, name = defaultCode, kind = "mass" } ]


failure : Client.ApiError -> Model -> ( Model, Cmd Msg, OutMsg )
failure error =
    Client.failure
        { noOp = NoOp
        , sessionExpired = SessionExpired
        , applyError =
            \_ current -> LoadFailed { mealId = modelId current, error = error }
        }
        error



-- VIEW


view : Env -> Model -> Element Msg
view env model =
    UiPage.pageContainer
        (case model of
            Loaded loaded ->
                [ Surface.section env.theme
                    { header = Just (headerView env model)
                    , body =
                        [ case loaded.meal.notes of
                            Just notes ->
                                Typography.mutedParagraph env.theme notes

                            Nothing ->
                                Element.none
                        ]
                    , footer = Nothing
                    }
                , loadedView env loaded
                ]

            LoadFailed failed ->
                [ Surface.section env.theme
                    { header = Just (headerView env model)
                    , body = []
                    , footer = Nothing
                    }
                , Feedback.errorRetry env.theme
                    env.language
                    env.device
                    { message = Client.displayError env.language failed.error
                    , pose = ApiProblem.pose failed.error
                    , title = ApiProblem.title env.language failed.error
                    , onRetry = RetryClicked
                    }
                ]

            Loading _ ->
                [ Skeleton.busy
                    { label = I18n.t env.language TidCommonLoading }
                    [ skeletonView env ]
                ]
        )


modalView : Env -> Model -> Maybe (Element Msg)
modalView env model =
    case model of
        Loaded loaded ->
            deleteModalView env loaded

        _ ->
            Nothing


headerView : Env -> Model -> Element Msg
headerView env model =
    case model of
        Loaded loaded ->
            UiPage.pageHeader env.theme
                { leading =
                    Just
                        (Element.row [ Element.spacing DesignTokens.space8 ]
                            [ backButton env
                            , loaded.meal.nutritionSummary
                                |> Maybe.map
                                    (View.Nutrients.macroDot env << Nutrition.summaryToNutrients)
                                |> Maybe.withDefault Element.none
                            ]
                        )
                , title = responsiveTitle env loaded.meal.name
                , subtitle = Nothing
                , actions = []
                }

        _ ->
            UiPage.pageHeader env.theme
                { leading = Just (backButton env)
                , title =
                    if UiCommon.isSmall env.device then
                        Element.none

                    else
                        Typography.pageTitle env.theme (I18n.t env.language TidTitleMeal)
                , subtitle = Nothing
                , actions = []
                }


{-| The Phone top bar already names the page, so the meal name drops to the
section level there instead of a second h1.
-}
responsiveTitle : Env -> String -> Element msg
responsiveTitle env title =
    if UiCommon.isSmall env.device then
        Typography.sectionTitle env.theme title

    else
        Typography.pageTitle env.theme title


backButton : Env -> Element Msg
backButton env =
    Button.iconButton env.device
        env.theme
        { icon = Icon.ChevronLeft
        , title = I18n.t env.language TidNavBack
        , onPress = Just BackClicked
        , tone = Button.Primary
        }


loadedView : Env -> LoadedModel -> Element Msg
loadedView env loaded =
    Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space16 ]
        [ Surface.section env.theme
            { header =
                Just (Typography.subsectionTitle env.theme (I18n.t env.language TidMealComponents))
            , body =
                List.intersperse (Surface.hairline env.theme)
                    (List.map (componentView env loaded) loaded.meal.components)
            , footer = Nothing
            }
        , nutritionView env loaded
        , bottomActionsView env
        ]


componentView : Env -> LoadedModel -> MealsApi.MealComponent -> Element Msg
componentView env loaded component =
    let
        summaryText : String
        summaryText =
            component.nutritionSummary
                |> Maybe.andThen .energyKcal
                |> Maybe.map
                    (\kcal ->
                        " ⋅ "
                            ++ I18n.t env.language
                                (TidDiaryKcal (String.fromInt (round (Nutrition.safeAmount kcal))))
                    )
                |> Maybe.withDefault ""

        macroDot : Element msg
        macroDot =
            Maybe.withDefault Element.none
                (Maybe.map
                    (View.Nutrients.macroDot env << Nutrition.summaryToNutrients)
                    component.nutritionSummary
                )

        quantityText : String
        quantityText =
            Nutrition.displayQuantityText component.quantity ++ summaryText
    in
    Element.row
        [ Element.width Element.fill
        , Element.spacing DesignTokens.space12
        , UiCommon.testId "component-row"
        ]
        [ Element.el
            [ Element.width (Element.px 12)
            , Element.paddingEach { top = DesignTokens.space2, right = 0, bottom = 0, left = 0 }
            , Element.alignTop
            ]
            macroDot
        , Element.column
            [ Element.width Element.fill, Element.spacing DesignTokens.space4, Element.alignTop ]
            [ componentNameView env.theme loaded component.item.id
            , Element.el [ Font.color env.theme.muted ] (Element.text quantityText)
            ]
        ]


nutritionView : Env -> LoadedModel -> Element Msg
nutritionView env loaded =
    let
        input : NutritionInput
        input =
            nutritionInput loaded.nutrition
    in
    Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space12 ]
        [ Surface.formSection env.theme
            (I18n.t env.language TidFoodShowPortion)
            [ View.QuantityInput.dropdown env
                { amountLabel = I18n.t env.language TidNutrientTableAmount
                , amount = input.amount
                , onAmountChange = AmountChanged
                , unitLabel = I18n.t env.language TidNutrientTableUnit
                , unit = input.unit
                , units = loaded.units
                , onUnitChange = UnitChanged
                , unitOpen = input.unitOpen
                , onUnitToggle = ToggleUnitDropdown
                }
            ]
        , View.Nutrients.preview env loaded.nutrition
        ]


bottomActionsView : Env -> Element Msg
bottomActionsView env =
    Button.bottomActionButtons env.device
        env.theme
        [ { label = I18n.t env.language TidTitleEditMeal
          , onPress = EditClicked
          , tone = Button.Primary
          }
        , { label = I18n.t env.language TidMealDelete
          , onPress = DeleteClicked
          , tone = Button.Destructive
          }
        ]


deleteModalView : Env -> LoadedModel -> Maybe (Element Msg)
deleteModalView env loaded =
    View.DeleteModal.deleteModalView env
        { title = I18n.t env.language TidMealDeleteConfirmTitle
        , description = I18n.t env.language TidMealDeleteConfirmDescription
        , confirmLabel = I18n.t env.language TidCustomFoodConfirmDelete
        , pendingLabel = I18n.t env.language TidCustomFoodDeleting
        , onCancel = CancelDeleteClicked
        , onConfirm = ConfirmDeleteClicked
        }
        loaded.delete


{-| The page body below `UiPage.pageContainer`. `Page.bootstrapView` calls the
same function, so the date-gate and page-local loading frames cannot drift.

The header body is `Element.none`, mirroring the loaded page when the meal has no
notes. A meal with notes grows the body by paragraph lines, which pushes the
components section down; notes are variable content, so the components section
top is only asserted for a no-notes seed.

-}
skeletonView : Env -> Element msg
skeletonView env =
    Element.column
        [ Element.width Element.fill
        , Element.spacing DesignTokens.space16
        ]
        [ Surface.section env.theme
            { header = Just (headerSkeleton env.theme)
            , body = [ Element.none ]
            , footer = Nothing
            }
        , Surface.section env.theme
            { header =
                Just
                    (Skeleton.elLine env.theme
                        { size = Typography.sizeCardTitle, width = Element.fill }
                    )
            , body =
                List.intersperse (Surface.hairline env.theme)
                    [ componentSkeleton env.theme, componentSkeleton env.theme ]
            , footer = Nothing
            }
        , Element.column
            [ Element.width Element.fill, Element.spacing DesignTokens.space12 ]
            [ Surface.formSection env.theme
                (I18n.t env.language TidFoodShowPortion)
                [ quantitySkeleton env.theme ]
            , View.Nutrients.skeletonCard env
            ]
        , Skeleton.bottomActions env.theme { count = 2 }
        ]


{-| Mirrors `headerView`: a 4x24 macro dot and a 23px title line
(`Typography.truncatedHeader` measures 23px for its 22px paragraph). The loaded
header has no subtitle or actions. The dot is data-derived in the loaded page
(only shown when a nutrition summary exists); the skeleton renders the common
dot-present case as a 4px-wide over-approximation.
-}
headerSkeleton : Theme -> Element msg
headerSkeleton theme =
    Skeleton.pageHeader
        { leading = Just (Skeleton.dot theme)
        , title =
            Skeleton.elLine theme
                { size = Skeleton.lineBox Typography.sizeSectionTitle
                , width = Element.fill
                }
        , subtitle = []
        , actions = []
        }


{-| Mirrors `componentView`: a 12px leading slot with a 4x24 macro dot, then a
column with the item name and quantity lines. The loaded name and quantity are
16px el lines, so the skeleton uses `elLine 16` to keep the row height stable.
-}
componentSkeleton : Theme -> Element msg
componentSkeleton theme =
    Element.row
        [ Element.width Element.fill
        , Element.spacing DesignTokens.space12
        , UiCommon.testId "component-row"
        ]
        [ Element.el
            [ Element.width (Element.px 12)
            , Element.paddingEach
                { top = DesignTokens.space2, right = 0, bottom = 0, left = 0 }
            , Element.alignTop
            ]
            (Skeleton.dot theme)
        , Element.column
            [ Element.width Element.fill
            , Element.spacing DesignTokens.space4
            , Element.alignTop
            ]
            [ Skeleton.elLine theme { size = Typography.sizeBody, width = Element.fill }
            , Skeleton.elLine theme { size = Typography.sizeBody, width = Element.fill }
            ]
        ]


{-| Mirrors `View.QuantityInput.dropdown`: an amount text field above a unit
dropdown, separated by the same 12px column spacing.
-}
quantitySkeleton : Theme -> Element msg
quantitySkeleton theme =
    Element.column
        [ Element.width Element.fill
        , Element.spacing DesignTokens.space12
        ]
        [ Skeleton.field theme { labelWidth = Element.px 80 }
        , Skeleton.selectField theme { labelWidth = Element.px 80 }
        ]
