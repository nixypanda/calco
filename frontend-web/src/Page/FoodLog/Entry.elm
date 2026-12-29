module Page.FoodLog.Entry exposing
    ( ItemDetail(..)
    , LoadFailedModel
    , LoadedItem(..)
    , LoadedModel
    , LoadingModel
    , Model(..)
    , Msg(..)
    , OutMsg(..)
    , ProductState
    , contentView
    , init
    , isBusy
    , loadId
    , modalView
    , modelId
    , skeletonView
    , update
    )

import Api.Client as Client
import Api.Foods as Foods exposing (ProductDetail, UnitItem)
import Api.Logs exposing (RecentItemsResponse, UpdateLogRequest)
import Component.FoodLogForm as FoodLogForm
import Data.FoodLog as FoodLog exposing (FoodLog)
import Data.Nutrition as Nutrition
import Data.Route exposing (Route(..))
import Element exposing (Element)
import I18n
import Lib.Date as LocalDate exposing (LocalDate)
import Lib.Number as Number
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
import View.DeleteModal exposing (DeleteState(..))
import View.EditConflict as EditConflict
import View.Nutrients



-- MODEL


type Model
    = Loading LoadingModel
    | Loaded LoadedModel
    | LoadFailed LoadFailedModel


type alias LoadingModel =
    { logId : String
    , log : Maybe FoodLog
    , units : Maybe (List UnitItem)
    , history : List Nutrition.Quantity
    }


type alias LoadedModel =
    { logId : String
    , log : FoodLog
    , item : LoadedItem
    , units : List UnitItem
    , form : FoodLogForm.Model
    , history : List Nutrition.Quantity
    , delete : DeleteState
    }


type LoadedItem
    = ProductItem ProductState
    | MealItem FoodLog.LogItem
    | AdHocItem FoodLog.LogItem


type ItemDetail a
    = DetailLoading FoodLog.LogItem
    | DetailLoaded a
    | DetailUnavailable FoodLog.LogItem


type alias ProductState =
    ItemDetail ProductDetail


isSubmitting : FoodLogForm.Model -> Bool
isSubmitting form =
    form.submitState == FoodLogForm.SubmitSubmitting


type alias LoadFailedModel =
    { logId : String, error : Client.ApiError }


init : String -> ( Model, OutMsg )
init logId =
    ( Loading { logId = logId, log = Nothing, units = Nothing, history = [] }
    , RequestInitialData logId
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
    = LogLoaded String (Result Client.ApiError FoodLog)
    | UnitsLoaded (Result Client.ApiError Foods.UnitListResponse)
    | LastUsedLoaded String (Result Client.ApiError RecentItemsResponse)
    | ProductDetailLoaded (Result Client.ApiError ProductDetail)
    | FormMsg FoodLogForm.Msg
    | SubmitClicked
    | UpdateCompleted (Result Client.ApiError FoodLog)
    | DeleteClicked
    | CancelDeleteClicked
    | ConfirmDeleteClicked
    | DeleteCompleted (Result Client.ApiError ())
    | RetryClicked
    | ReloadClicked


modelId : Model -> String
modelId model =
    case model of
        Loading loading ->
            loading.logId

        Loaded loaded ->
            loaded.logId

        LoadFailed failed ->
            failed.logId


loadId : Msg -> Maybe String
loadId msg =
    case msg of
        LogLoaded logId _ ->
            Just logId

        LastUsedLoaded logId _ ->
            Just logId

        _ ->
            Nothing


type OutMsg
    = NoOp
    | RequestInitialData String
    | RequestProductDetail FoodLog String
    | RequestUpdateLog String UpdateLogRequest
    | RequestDeleteLog String
    | LogUpdated LocalDate
    | LogDeleted LocalDate Route
    | SessionExpired


update : Msg -> Model -> ( Model, Cmd Msg, OutMsg )
update msg model =
    case msg of
        LogLoaded incomingId result ->
            if modelId model /= incomingId then
                ( model, Cmd.none, NoOp )

            else
                case result of
                    Ok log ->
                        ( setLoadedLog log model, Cmd.none, itemResolutionOutMsg log )

                    Err error ->
                        loadFailure error model

        UnitsLoaded result ->
            case result of
                Ok response ->
                    ( setLoadedUnits response.items model, Cmd.none, NoOp )

                Err error ->
                    loadFailure error model

        LastUsedLoaded _ result ->
            case result of
                Ok response ->
                    ( setHistory
                        (List.concatMap .topQuantities response.items |> List.map .quantity)
                        model
                    , Cmd.none
                    , NoOp
                    )

                Err error ->
                    if Client.isUnauthorized error then
                        ( model, Cmd.none, SessionExpired )

                    else
                        ( model, Cmd.none, NoOp )

        ProductDetailLoaded result ->
            ( updateLoadedItem (applyProductDetail result) model, Cmd.none, NoOp )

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
                    if not (isSubmitting loaded.form) then
                        submitLoaded loaded

                    else
                        ( model, Cmd.none, NoOp )

                _ ->
                    ( model, Cmd.none, NoOp )

        UpdateCompleted result ->
            case result of
                Ok log ->
                    ( updateLoadedLog log model, Cmd.none, LogUpdated log.logDate )

                Err error ->
                    Client.failure
                        { noOp = NoOp
                        , sessionExpired = SessionExpired
                        , applyError = applyLoadedError
                        }
                        error
                        model

        DeleteClicked ->
            case model of
                Loaded loaded ->
                    if not (isSubmitting loaded.form) then
                        ( Loaded { loaded | delete = DeleteConfirming }, Cmd.none, NoOp )

                    else
                        ( model, Cmd.none, NoOp )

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
                    if not (isSubmitting loaded.form) then
                        case loaded.delete of
                            DeleteConfirming ->
                                ( Loaded { loaded | delete = Deleting }
                                , Cmd.none
                                , RequestDeleteLog loaded.logId
                                )

                            DeleteFailed _ ->
                                ( Loaded { loaded | delete = Deleting }
                                , Cmd.none
                                , RequestDeleteLog loaded.logId
                                )

                            _ ->
                                ( model, Cmd.none, NoOp )

                    else
                        ( model, Cmd.none, NoOp )

                _ ->
                    ( model, Cmd.none, NoOp )

        DeleteCompleted result ->
            case model of
                Loaded loaded ->
                    if loaded.delete == Deleting then
                        case result of
                            Ok _ ->
                                ( model
                                , Cmd.none
                                , LogDeleted loaded.log.logDate (DiaryDay Nothing Nothing)
                                )

                            Err error ->
                                Client.failure
                                    { noOp = NoOp
                                    , sessionExpired = SessionExpired
                                    , applyError = applyLoadedDeleteError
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
                            init failed.logId
                    in
                    ( loading, Cmd.none, outMsg )

                _ ->
                    ( model, Cmd.none, NoOp )

        ReloadClicked ->
            let
                ( loading, outMsg ) =
                    init (modelId model)
            in
            ( loading, Cmd.none, outMsg )


submitLoaded : LoadedModel -> ( Model, Cmd Msg, OutMsg )
submitLoaded loaded =
    case FoodLogForm.createUpdateLogRequest loaded.log loaded.form of
        Ok request ->
            ( Loaded
                { loaded
                    | form =
                        FoodLogForm.setSubmitState FoodLogForm.SubmitSubmitting loaded.form
                }
            , Cmd.none
            , RequestUpdateLog loaded.logId request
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


setLoadedLog : FoodLog -> Model -> Model
setLoadedLog log model =
    case model of
        Loading loading ->
            completeLoading { loading | log = Just log }

        Loaded loaded ->
            Loaded
                { loaded
                    | log = log
                    , item = nextLoadedItem loaded log
                    , form = FoodLogForm.initLogFormFromLog log
                    , delete = DeleteIdle
                }

        LoadFailed _ ->
            model


setLoadedUnits : List UnitItem -> Model -> Model
setLoadedUnits units model =
    case model of
        Loading loading ->
            completeLoading { loading | units = Just units }

        Loaded loaded ->
            Loaded { loaded | units = units, delete = DeleteIdle }

        LoadFailed _ ->
            model


setHistory : List Nutrition.Quantity -> Model -> Model
setHistory history model =
    case model of
        Loading loading ->
            Loading { loading | history = history }

        Loaded loaded ->
            Loaded { loaded | history = history }

        LoadFailed _ ->
            model


completeLoading : LoadingModel -> Model
completeLoading loading =
    case ( loading.log, loading.units ) of
        ( Just log, Just units ) ->
            Loaded
                { logId = loading.logId
                , log = log
                , item = initialLoadedItem log
                , units = units
                , form = FoodLogForm.initLogFormFromLog log
                , history = loading.history
                , delete = DeleteIdle
                }

        _ ->
            Loading loading


updateLoadedLog : FoodLog -> Model -> Model
updateLoadedLog log model =
    case model of
        Loaded loaded ->
            Loaded
                { loaded
                    | log = log
                    , item = nextLoadedItem loaded log
                    , form = FoodLogForm.initLogFormFromLog log
                    , delete = DeleteIdle
                }

        _ ->
            model


nextLoadedItem : LoadedModel -> FoodLog -> LoadedItem
nextLoadedItem loaded log =
    if sameLogItem loaded.log.item log.item then
        loaded.item

    else
        initialLoadedItem log


sameLogItem : FoodLog.LogItem -> FoodLog.LogItem -> Bool
sameLogItem left right =
    left == right


initialLoadedItem : FoodLog -> LoadedItem
initialLoadedItem log =
    case log.item of
        FoodLog.ProductLogItem _ ->
            ProductItem (DetailLoading log.item)

        FoodLog.MealLogItem _ ->
            MealItem log.item

        FoodLog.AdHocLogItem _ ->
            AdHocItem log.item


updateLoadedItem : (LoadedItem -> LoadedItem) -> Model -> Model
updateLoadedItem transform model =
    case model of
        Loaded loaded ->
            Loaded { loaded | item = transform loaded.item }

        _ ->
            model


applyProductDetail : Result Client.ApiError ProductDetail -> LoadedItem -> LoadedItem
applyProductDetail result item =
    case item of
        ProductItem productState ->
            case result of
                Ok food ->
                    if productStateId productState == food.id then
                        ProductItem (DetailLoaded food)

                    else
                        item

                Err _ ->
                    ProductItem (DetailUnavailable (productStateItem productState))

        _ ->
            item


productStateId : ProductState -> String
productStateId state =
    productStateItem state |> FoodLog.itemRef |> Maybe.map .id |> Maybe.withDefault ""


productStateItem : ProductState -> FoodLog.LogItem
productStateItem state =
    case state of
        DetailLoading item ->
            item

        DetailLoaded food ->
            FoodLog.ProductLogItem { id = food.id, name = food.name, brand = food.brand }

        DetailUnavailable item ->
            item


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
                    , delete = DeleteIdle
                }

        _ ->
            model


applyLoadedDeleteError : Client.ApiError -> Model -> Model
applyLoadedDeleteError error model =
    case model of
        Loaded loaded ->
            Loaded { loaded | delete = DeleteFailed error }

        _ ->
            model


itemResolutionOutMsg : FoodLog -> OutMsg
itemResolutionOutMsg log =
    case log.item of
        FoodLog.ProductLogItem product ->
            RequestProductDetail log product.id

        -- Products need servings, nutrients and allowed units the log lacks. A
        -- meal log already carries everything its view renders.
        FoodLog.MealLogItem _ ->
            NoOp

        FoodLog.AdHocLogItem _ ->
            NoOp


loadFailure : Client.ApiError -> Model -> ( Model, Cmd Msg, OutMsg )
loadFailure error =
    Client.failure
        { noOp = NoOp
        , sessionExpired = SessionExpired
        , applyError =
            \_ current -> LoadFailed { logId = modelId current, error = error }
        }
        error



-- VIEW


contentView : Env -> Model -> Element Msg
contentView env model =
    Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space16 ]
        [ UiPage.titledHeaderLink env
            { backHref = Data.Route.routeToPath (DiaryDay Nothing Nothing)
            , backTitle = I18n.t env.language TidNavBack
            , title = I18n.t env.language TidTitleEditLog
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

            Loading _ ->
                Element.none

            Loaded _ ->
                Element.none
        , bodyView env model
        ]


modalView : Env -> Model -> Maybe (Element Msg)
modalView env model =
    case model of
        Loaded loaded ->
            deleteModalView env loaded

        _ ->
            Nothing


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
                [ skeletonView env loading.log ]


loadedView : Env -> LoadedModel -> Element Msg
loadedView env model =
    let
        maybeFood : Maybe ProductDetail
        maybeFood =
            case model.item of
                ProductItem (DetailLoaded food) ->
                    Just food

                ProductItem (DetailLoading _) ->
                    Nothing

                ProductItem (DetailUnavailable _) ->
                    Nothing

                MealItem _ ->
                    Nothing

                AdHocItem _ ->
                    Nothing

        maybeNutrients : Maybe (List Nutrition.NutrientAmount)
        maybeNutrients =
            nutrientsForDisplay model.item model.log model.form
    in
    Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space16 ]
        [ itemHeaderElement env model
        , Surface.section env.theme
            { header = Nothing
            , body =
                List.map (Element.map FormMsg)
                    (FoodLogForm.fields env
                        maybeFood
                        (unitsForItem model)
                        model.history
                        model.form
                    )
            , footer = Nothing
            }
        , maybeNutrients
            |> Maybe.map (View.Nutrients.compositionCard env)
            |> Maybe.withDefault (View.Nutrients.unavailableCard env)
        , EditConflict.reloadButton env (saveError model.form) ReloadClicked
        , saveButton env model
        , maybeNutrients
            |> Maybe.map (View.Nutrients.otherNutrientsCard env)
            |> Maybe.withDefault Element.none
        , Button.bottomActionButtons env.device
            env.theme
            [ { label = I18n.t env.language TidFoodLogDelete
              , onPress = DeleteClicked
              , tone = Button.Destructive
              }
            ]
        ]


saveError : FoodLogForm.Model -> Maybe Client.ApiError
saveError form =
    case form.submitState of
        FoodLogForm.SubmitFailed (FoodLogForm.RequestFailed error) ->
            Just error

        _ ->
            Nothing


submitState : LoadedModel -> Button.SubmitState
submitState model =
    if isSubmitting model.form then
        Button.Submitting

    else if formHasChanges model.log model.form then
        Button.Idle

    else
        Button.Disabled


formHasChanges : FoodLog -> FoodLogForm.Model -> Bool
formHasChanges log form =
    let
        original : FoodLogForm.Model
        original =
            FoodLogForm.initLogFormFromLog log
    in
    (form.amount /= original.amount)
        || (form.unit /= original.unit)
        || (form.mealSlot /= original.mealSlot)
        || (form.notes /= original.notes)


{-| Nothing when the form's quantity cannot be related to any known totals, so
that totals for another quantity are never shown as current. The server keeps the
saved totals until the quantity changes, then recalculates from the food's current
nutrition.
-}
nutrientsForDisplay :
    LoadedItem
    -> FoodLog
    -> FoodLogForm.Model
    -> Maybe (List Nutrition.NutrientAmount)
nutrientsForDisplay item log form =
    let
        currentQuantity : { amount : String, unit : String }
        currentQuantity =
            { amount = form.amount, unit = form.unit }

        scaledSaved : Maybe (List Nutrition.NutrientAmount)
        scaledSaved =
            Nutrition.scaledSnapshotForQuantity log.quantity currentQuantity log.nutrients

        isSameQuantity : Bool
        isSameQuantity =
            (form.unit == log.quantity.unit)
                && (String.toFloat (Number.normalizeDecimalSeparator form.amount)
                        == String.toFloat log.quantity.amount
                   )
    in
    if isSameQuantity then
        Just log.nutrients

    else
        case item of
            ProductItem (DetailLoaded food) ->
                case
                    Nutrition.nutrientsForQuantity currentQuantity food.servings food.nutrients
                of
                    Just nutrients ->
                        Just nutrients

                    Nothing ->
                        scaledSaved

            ProductItem (DetailLoading _) ->
                scaledSaved

            ProductItem (DetailUnavailable _) ->
                scaledSaved

            MealItem _ ->
                scaledSaved

            AdHocItem _ ->
                scaledSaved


itemHeaderElement : Env -> LoadedModel -> Element Msg
itemHeaderElement env model =
    UiPage.pageHeader env.theme
        { leading = Just (View.Nutrients.macroDot env model.log.nutrients)
        , title = itemTitle env.theme model.item
        , subtitle = Just (metaSubtitle env model.log)
        , actions = []
        }


itemTitle : Theme -> LoadedItem -> Element msg
itemTitle theme item =
    case item of
        ProductItem productState ->
            case productState of
                DetailLoading snapshot ->
                    Typography.truncatedHeader theme (FoodLog.itemName snapshot)

                DetailLoaded food ->
                    Typography.truncatedHeader theme food.name

                DetailUnavailable fallback ->
                    Typography.truncatedHeader theme (FoodLog.itemName fallback)

        MealItem meal ->
            Typography.truncatedHeader theme (FoodLog.itemName meal)

        AdHocItem adHoc ->
            Typography.truncatedHeader theme (FoodLog.itemName adHoc)


{-| The subtitle is derived from the log snapshot's brand plus the logged date for
every item state. The product flavor, the loading snapshot and the unavailable
fallback all produce the same line count, so the header band cannot collapse
while `/api/foods/:id` is in flight. On Phone a brand becomes its own line above
the logged line; without a brand the logged line is the only line.
-}
metaSubtitle : Env -> FoodLog -> UiPage.PageHeaderSubtitle
metaSubtitle env log =
    let
        loggedMeta : String
        loggedMeta =
            I18n.t env.language
                (TidFoodLogLogged (LocalDate.display env.language log.logDate))

        brandMeta : List String
        brandMeta =
            [ FoodLog.itemBrand log.item ] |> List.filterMap identity
    in
    if UiCommon.isSmall env.device then
        UiPage.SubtitleMetaLines
            { lines =
                [ brandMeta, [ loggedMeta ] ] |> List.filter (not << List.isEmpty)
            , separator = " ⋅ "
            }

    else
        UiPage.SubtitleMeta { items = brandMeta ++ [ loggedMeta ], separator = " ⋅ " }


unitsForItem : LoadedModel -> List UnitItem
unitsForItem model =
    case model.log.item of
        FoodLog.AdHocLogItem _ ->
            List.filter (\unit -> unit.code == model.log.quantity.unit) model.units

        _ ->
            model.units


saveButton : Env -> LoadedModel -> Element Msg
saveButton env model =
    Button.textButtonWithAttributes env.device
        env.theme
        [ UiCommon.testId "action-primary" ]
        { tone = Button.Primary
        , width = Button.FullWidth
        , label = I18n.t env.language TidCommonSave
        , onPress = SubmitClicked
        , submitState = Just (submitState model)
        , submittingLabel = Just (I18n.t env.language TidCommonSaving)
        , trailing = Nothing
        }


deleteModalView : Env -> LoadedModel -> Maybe (Element Msg)
deleteModalView env loaded =
    View.DeleteModal.deleteModalView env
        { title = I18n.t env.language TidFoodLogDeleteConfirmTitle
        , description = I18n.t env.language TidFoodLogDeleteConfirmDescription
        , confirmLabel = I18n.t env.language TidCustomFoodConfirmDelete
        , pendingLabel = I18n.t env.language TidCustomFoodDeleting
        , onCancel = CancelDeleteClicked
        , onConfirm = ConfirmDeleteClicked
        }
        loaded.delete


{-| The page body below `contentView`'s column. `Page.bootstrapView` calls the
same function, so the date-gate and page-local loading frames cannot drift.

The subtitle line count comes from the loaded log snapshot when available:
branded logs reserve two Phone lines, unbranded logs one. The boot path has no log
snapshot yet and uses the two-line product-with-brand over-approximation; this
route is not date-gated, so boot normally hands off before a user sees it.

-}
skeletonView : Env -> Maybe FoodLog -> Element msg
skeletonView env maybeLog =
    Element.column
        [ Element.width Element.fill
        , Element.spacing DesignTokens.space16
        ]
        [ responsiveHeaderSkeleton env
        , panelHeaderSkeleton env maybeLog
        , Surface.section env.theme
            { header = Nothing, body = FoodLogForm.fieldSkeletons env.theme, footer = Nothing }
        , View.Nutrients.compositionSkeletonCard env
        , Skeleton.button env.theme
        , Skeleton.bottomActions env.theme { count = 1 }
        ]


{-| Mirrors `itemHeaderElement`: a 4x24 macro dot, a 23px title line
(`Typography.truncatedHeader` measures 23px for its 22px paragraph) and a muted
subtitle whose Phone line count follows the log's brand. The title uses the
snapshot name so the page never collapses to a 16px bar while product detail
loads.
-}
panelHeaderSkeleton : Env -> Maybe FoodLog -> Element msg
panelHeaderSkeleton env maybeLog =
    Skeleton.pageHeader
        { leading = Just (Skeleton.dot env.theme)
        , title =
            Skeleton.elLine env.theme
                { size = Skeleton.lineBox Typography.sizeSectionTitle
                , width = Element.fill
                }
        , subtitle = subtitlePlaceholders env (phoneSubtitleLines maybeLog)
        , actions = []
        }


{-| A branded log has a brand line and a logged-date line on Phone; an unbranded
log has only the logged line. The boot path has no snapshot and over-reserves two
lines.
-}
phoneSubtitleLines : Maybe FoodLog -> Int
phoneSubtitleLines maybeLog =
    case maybeLog of
        Just log ->
            if FoodLog.itemBrand log.item == Nothing then
                1

            else
                2

        Nothing ->
            2


subtitlePlaceholders : Env -> Int -> List (Element msg)
subtitlePlaceholders env lineCount =
    let
        line : Element msg
        line =
            Skeleton.elLine env.theme
                { size = Skeleton.lineBox Typography.sizeBody
                , width = Element.fill
                }
    in
    if UiCommon.isSmall env.device && lineCount >= 2 then
        [ Element.column
            [ Element.width Element.fill, Element.spacing DesignTokens.space2 ]
            [ line, line ]
        ]

    else
        [ line ]


responsiveHeaderSkeleton : Env -> Element msg
responsiveHeaderSkeleton env =
    if UiCommon.isSmall env.device then
        Skeleton.icon env.theme

    else
        Skeleton.elLine env.theme { size = Typography.sizePageTitle, width = Element.px 180 }
