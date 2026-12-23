module Page.Food.Show exposing
    ( LoadFailedModel
    , LoadedModel
    , LoadingModel
    , Model(..)
    , Msg(..)
    , OutMsg(..)
    , contentView
    , init
    , isBusy
    , loadId
    , modelId
    , skeletonView
    , update
    )

import Api.Client as Client
import Api.Foods as Foods exposing (ProductDetail, UnitItem)
import Api.Logs exposing (CreateLogRequest, RecentItemsResponse)
import Component.FoodLogForm as FoodLogForm
import Data.FoodLog exposing (FoodLog)
import Data.LocalCtx exposing (LocalCtx)
import Data.MealSlot exposing (MealSlot)
import Data.Nutrition as Nutrition
import Data.Route exposing (Route(..))
import Element exposing (Element)
import I18n
import Lib.Date exposing (LocalDate)
import Translations.Ids exposing (TranslationId(..))
import Ui.Button as Button
import Ui.Common as UiCommon
import Ui.DesignTokens as DesignTokens
import Ui.Env exposing (Env)
import Ui.Feedback as Feedback
import Ui.Page as UiPage
import Ui.Skeleton as Skeleton
import Ui.Surface as Surface
import Ui.Theme exposing (Theme)
import Ui.Typography as Typography
import View.ApiProblem as ApiProblem
import View.Nutrients
import View.Product



-- MODEL


type Model
    = Loading LoadingModel
    | Loaded LoadedModel
    | LoadFailed LoadFailedModel


type alias LoadFailedModel =
    { productId : String
    , logDate : Maybe LocalDate
    , mealSlot : Maybe MealSlot
    , lookupNote : Maybe String
    , error : Client.ApiError
    }


type alias LoadingModel =
    { productId : String
    , logDate : Maybe LocalDate
    , mealSlot : Maybe MealSlot
    , food : Maybe ProductDetail
    , units : Maybe (List UnitItem)
    , lastUsedDefault : Maybe Nutrition.Quantity
    , lookupNote : Maybe String
    }


type alias LoadedModel =
    { productId : String
    , logDate : Maybe LocalDate
    , mealSlot : Maybe MealSlot
    , food : ProductDetail
    , units : List UnitItem
    , form : FoodLogForm.Model
    , lastUsedDefault : Maybe Nutrition.Quantity
    , lookupNote : Maybe String
    }


isSubmitting : FoodLogForm.Model -> Bool
isSubmitting form =
    form.submitState == FoodLogForm.SubmitSubmitting


type OutMsg
    = NoOp
    | RequestInitialData String
    | RequestLocalCtx
    | RequestCreateLog CreateLogRequest
    | LogCreated FoodLog Route
    | SessionExpired


init : String -> Maybe LocalDate -> Maybe MealSlot -> Maybe String -> ( Model, OutMsg )
init productId logDate mealSlot lookupNote =
    ( Loading
        { productId = productId
        , logDate = logDate
        , mealSlot = mealSlot
        , food = Nothing
        , units = Nothing
        , lastUsedDefault = Nothing
        , lookupNote = lookupNote
        }
    , RequestInitialData productId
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
    = FoodLoaded String (Result Client.ApiError ProductDetail)
    | UnitsLoaded (Result Client.ApiError Foods.UnitListResponse)
    | LastUsedLoaded String (Result Client.ApiError RecentItemsResponse)
    | FormMsg FoodLogForm.Msg
    | SubmitClicked
    | LocalCtxReceived LocalCtx
    | LogCompleted (Result Client.ApiError FoodLog)
    | RetryClicked


modelId : Model -> String
modelId model =
    case model of
        Loading loading ->
            loading.productId

        Loaded loaded ->
            loaded.productId

        LoadFailed failed ->
            failed.productId


loadId : Msg -> Maybe String
loadId msg =
    case msg of
        FoodLoaded productId _ ->
            Just productId

        LastUsedLoaded productId _ ->
            Just productId

        _ ->
            Nothing


isCurrent : String -> Model -> Bool
isCurrent incomingId model =
    modelId model == incomingId


update : Msg -> Model -> ( Model, Cmd Msg, OutMsg )
update msg model =
    case msg of
        FoodLoaded incomingId result ->
            if not (isCurrent incomingId model) then
                ( model, Cmd.none, NoOp )

            else
                case result of
                    Ok food ->
                        ( setLoadedFood food model, Cmd.none, NoOp )

                    Err error ->
                        failure error model

        UnitsLoaded result ->
            case result of
                Ok response ->
                    ( setLoadedUnits response.items model, Cmd.none, NoOp )

                Err error ->
                    failure error model

        LastUsedLoaded incomingId result ->
            if not (isCurrent incomingId model) then
                ( model, Cmd.none, NoOp )

            else
                case result of
                    Ok response ->
                        ( applyLastUsedDefault (List.head response.items |> Maybe.map .quantity)
                            model
                        , Cmd.none
                        , NoOp
                        )

                    Err error ->
                        if Client.isUnauthorized error then
                            ( model, Cmd.none, SessionExpired )

                        else
                            ( model, Cmd.none, NoOp )

        FormMsg subMsg ->
            case model of
                Loaded loaded ->
                    ( Loaded { loaded | form = FoodLogForm.update subMsg loaded.form }
                    , Cmd.none
                    , NoOp
                    )

                _ ->
                    ( model, Cmd.none, NoOp )

        SubmitClicked ->
            case model of
                Loaded loaded ->
                    if isSubmitting loaded.form then
                        ( model, Cmd.none, NoOp )

                    else if String.trim loaded.form.amount == "" then
                        ( Loaded
                            { loaded
                                | form =
                                    FoodLogForm.setSubmitState
                                        (FoodLogForm.SubmitFailed FoodLogForm.AmountRequiredMessage)
                                        loaded.form
                            }
                        , Cmd.none
                        , NoOp
                        )

                    else
                        ( Loaded
                            { loaded
                                | form =
                                    FoodLogForm.setSubmitState FoodLogForm.SubmitSubmitting
                                        loaded.form
                            }
                        , Cmd.none
                        , RequestLocalCtx
                        )

                _ ->
                    ( model, Cmd.none, NoOp )

        LocalCtxReceived context ->
            case model of
                Loaded loaded ->
                    if isSubmitting loaded.form then
                        createLogFromLocalCtx context loaded

                    else
                        ( model, Cmd.none, NoOp )

                _ ->
                    ( model, Cmd.none, NoOp )

        LogCompleted result ->
            case model of
                Loaded loaded ->
                    if isSubmitting loaded.form then
                        case result of
                            Ok log ->
                                ( model
                                , Cmd.none
                                , LogCreated log (FoodSearch loaded.logDate loaded.mealSlot)
                                )

                            Err error ->
                                Client.failure
                                    { noOp = NoOp
                                    , sessionExpired = SessionExpired
                                    , applyError = applyLoadedError
                                    }
                                    error
                                    model

                    else
                        ( model, Cmd.none, NoOp )

                _ ->
                    ( model, Cmd.none, NoOp )

        RetryClicked ->
            case model of
                LoadFailed failed ->
                    let
                        ( loading, outMsg ) =
                            init failed.productId failed.logDate failed.mealSlot failed.lookupNote
                    in
                    ( loading, Cmd.none, outMsg )

                _ ->
                    ( model, Cmd.none, NoOp )


createLogFromLocalCtx : LocalCtx -> LoadedModel -> ( Model, Cmd Msg, OutMsg )
createLogFromLocalCtx context loaded =
    case
        FoodLogForm.createProductLogRequest (Maybe.withDefault context.date loaded.logDate)
            (Just context.timezone)
            loaded.productId
            loaded.form
    of
        Ok request ->
            ( Loaded
                { loaded
                    | form =
                        FoodLogForm.setSubmitState FoodLogForm.SubmitSubmitting loaded.form
                }
            , Cmd.none
            , RequestCreateLog request
            )

        Err FoodLogForm.AmountRequired ->
            ( Loaded
                { loaded
                    | form =
                        FoodLogForm.setSubmitState
                            (FoodLogForm.SubmitFailed FoodLogForm.AmountRequiredMessage)
                            loaded.form
                }
            , Cmd.none
            , NoOp
            )


setLoadedFood : ProductDetail -> Model -> Model
setLoadedFood food model =
    case model of
        Loading loading ->
            completeLoading { loading | food = Just food }

        Loaded loaded ->
            Loaded
                { loaded
                    | food = food
                    , form =
                        formWithLastUsedDefault loaded.lastUsedDefault
                            (FoodLogForm.initLogFormFromFood loaded.mealSlot food)
                }

        LoadFailed _ ->
            model


setLoadedUnits : List UnitItem -> Model -> Model
setLoadedUnits units model =
    case model of
        Loading loading ->
            completeLoading { loading | units = Just units }

        Loaded loaded ->
            Loaded { loaded | units = units }

        LoadFailed _ ->
            model


completeLoading : LoadingModel -> Model
completeLoading loading =
    case ( loading.food, loading.units ) of
        ( Just food, Just units ) ->
            Loaded
                { productId = loading.productId
                , logDate = loading.logDate
                , mealSlot = loading.mealSlot
                , food = food
                , units = units
                , form =
                    formWithLastUsedDefault loading.lastUsedDefault
                        (FoodLogForm.initLogFormFromFood loading.mealSlot food)
                , lastUsedDefault = loading.lastUsedDefault
                , lookupNote = loading.lookupNote
                }

        _ ->
            Loading loading


applyLastUsedDefault : Maybe Nutrition.Quantity -> Model -> Model
applyLastUsedDefault maybeQuantity model =
    case maybeQuantity of
        Nothing ->
            model

        Just quantity ->
            case model of
                Loading loading ->
                    Loading { loading | lastUsedDefault = Just quantity }

                Loaded loaded ->
                    Loaded
                        { loaded
                            | lastUsedDefault = Just quantity
                            , form = FoodLogForm.applyQuantityDefault quantity loaded.form
                        }

                LoadFailed _ ->
                    model


formWithLastUsedDefault : Maybe Nutrition.Quantity -> FoodLogForm.Model -> FoodLogForm.Model
formWithLastUsedDefault maybeQuantity form =
    case maybeQuantity of
        Just quantity ->
            FoodLogForm.applyQuantityDefault quantity form

        Nothing ->
            form


failure : Client.ApiError -> Model -> ( Model, Cmd Msg, OutMsg )
failure error =
    Client.failure
        { noOp = NoOp
        , sessionExpired = SessionExpired
        , applyError = \_ current -> loadFailed error current
        }
        error


loadFailed : Client.ApiError -> Model -> Model
loadFailed error model =
    case model of
        Loading loading ->
            LoadFailed
                { productId = loading.productId
                , logDate = loading.logDate
                , mealSlot = loading.mealSlot
                , lookupNote = loading.lookupNote
                , error = error
                }

        Loaded loaded ->
            LoadFailed
                { productId = loaded.productId
                , logDate = loaded.logDate
                , mealSlot = loaded.mealSlot
                , lookupNote = loaded.lookupNote
                , error = error
                }

        LoadFailed failed ->
            LoadFailed { failed | error = error }


applyLoadedError : Client.ApiError -> Model -> Model
applyLoadedError error model =
    case model of
        Loaded loaded ->
            Loaded
                { loaded
                    | form =
                        FoodLogForm.setSubmitState
                            (FoodLogForm.SubmitFailed (FoodLogForm.RequestFailed error))
                            loaded.form
                }

        _ ->
            model



-- VIEW


contentView : Env -> Model -> Element Msg
contentView env model =
    Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space16 ]
        [ UiPage.titledHeaderLink env
            { backHref = Data.Route.routeToPath (FoodSearch Nothing Nothing)
            , backTitle = I18n.t env.language TidNavBack
            , title = I18n.t env.language TidTitleLogFood
            , actions = []
            }
        , case model of
            LoadFailed failed ->
                Feedback.errorRetry env.theme
                    env.language
                    env.device
                    { message = Client.displayError env.language failed.error
                    , pose = ApiProblem.pose failed.error
                    , title = ApiProblem.title env.language failed.error
                    , onRetry = RetryClicked
                    }

            Loaded _ ->
                Element.none

            Loading _ ->
                Element.none
        , bodyView env model
        ]


bodyView : Env -> Model -> Element Msg
bodyView env model =
    case model of
        Loaded loaded ->
            loadedView env loaded

        LoadFailed _ ->
            Element.none

        Loading loading ->
            Skeleton.busy
                { label = I18n.t env.language TidCommonLoading }
                [ skeletonView env loading.lookupNote ]


loadedView : Env -> LoadedModel -> Element Msg
loadedView env loaded =
    let
        food : ProductDetail
        food =
            loaded.food

        form : FoodLogForm.Model
        form =
            loaded.form

        nutrients : List Nutrition.NutrientAmount
        nutrients =
            foodNutrientsForDisplay food form

        categories : List (Element Msg)
        categories =
            View.Product.foodCategories env.theme food
    in
    Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space16 ]
        [ Maybe.withDefault Element.none
            (Maybe.map (Feedback.infoBanner env.theme) loaded.lookupNote)
        , Surface.panel env.theme
            { header =
                Just (View.Product.foodHeaderElement env food [])
            , sections =
                (if List.isEmpty categories then
                    []

                 else
                    [ { title = Nothing, body = categories } ]
                )
                    ++ [ { title =
                            Just
                                (Typography.subsectionTitle env.theme
                                    (I18n.t env.language TidFoodShowPortion)
                                )
                         , body =
                            List.map (Element.map FormMsg)
                                (FoodLogForm.fields env (Just food) loaded.units form)
                         }
                       ]
            , footer = Just (submitActionView env form)
            }
        , View.Nutrients.nutritionCard env nutrients
        ]


submitActionView : Env -> FoodLogForm.Model -> Element Msg
submitActionView env form =
    Button.textButton env.device
        env.theme
        { tone = Button.Primary
        , width = Button.FullWidth
        , label = I18n.t env.language TidTitleLogFood
        , onPress = SubmitClicked
        , submitState = Just (Button.submittingOrIdle (isSubmitting form))
        , submittingLabel = Just (I18n.t env.language TidFoodShowLogging)
        , trailing = Nothing
        }


foodNutrientsForDisplay : ProductDetail -> FoodLogForm.Model -> List Nutrition.NutrientAmount
foodNutrientsForDisplay food form =
    Nutrition.nutrientsForQuantity { amount = form.amount, unit = form.unit }
        food.servings
        food.nutrients
        |> Maybe.withDefault (View.Product.foodNutrientsPer100g food)


{-| The page body below `contentView`'s column. `Page.bootstrapView` calls the
same function with the route-known `lookup_note`, so the banner is present in
both the initial skeleton and the page's own loading state.

The skeleton represents the no-category food: the optional category section is
not invented while loading. A food with categories pushes the portion section
and everything below it down; that shift is documented as variable content.

-}
skeletonView : Env -> Maybe String -> Element msg
skeletonView env lookupNote =
    Element.column
        [ Element.width Element.fill
        , Element.spacing DesignTokens.space16
        ]
        [ responsiveHeaderSkeleton env
        , Maybe.withDefault Element.none
            (Maybe.map (Feedback.infoBanner env.theme) lookupNote)
        , Surface.panel env.theme
            { header = Just (foodHeaderSkeleton env.theme)
            , sections =
                [ { title =
                        Just
                            (Skeleton.elLine env.theme
                                { size = Typography.sizeCardTitle, width = Element.fill }
                            )
                  , body =
                        [ Skeleton.selectField env.theme { labelWidth = Element.px 80 }
                        , quantitySkeleton env.theme
                        , Skeleton.field env.theme { labelWidth = Element.px 80 }
                        ]
                  }
                ]
            , footer = Just (Skeleton.button env.theme)
            }
        , View.Nutrients.skeletonCard env
        ]


{-| Mirrors `View.Product.foodHeaderElement`: a 4x24 macro dot, a 23px title
line (`Typography.truncatedHeader` is a 22px paragraph with elm-ui's 1.05
line-height, measured at 23px) and a 17px single-line meta subtitle.
-}
foodHeaderSkeleton : Theme -> Element msg
foodHeaderSkeleton theme =
    Skeleton.pageHeader
        { leading = Just (Skeleton.dot theme)
        , title =
            Skeleton.elLine theme
                { size = Skeleton.lineBox Typography.sizeSectionTitle
                , width = Element.fill
                }
        , subtitle =
            [ Skeleton.elLine theme
                { size = Skeleton.lineBox Typography.sizeBody
                , width = Element.fill
                }
            ]
        , actions = []
        }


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


responsiveHeaderSkeleton : Env -> Element msg
responsiveHeaderSkeleton env =
    if UiCommon.isSmall env.device then
        Skeleton.icon env.theme

    else
        Skeleton.elLine env.theme { size = Typography.sizePageTitle, width = Element.px 180 }
