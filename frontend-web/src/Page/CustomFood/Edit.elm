module Page.CustomFood.Edit exposing
    ( LoadedModel
    , LoadingModel
    , Model(..)
    , Msg(..)
    , OutMsg(..)
    , init
    , isBusy
    , loadId
    , modelId
    , skeletonView
    , update
    , view
    )

import Api.Client as Client
import Api.Foods as Foods
    exposing
        ( CategorySuggestionResponse
        , CreateFoodRequest
        , CreateFoodResponse
        , NutrientItem
        , ProductDetail
        , UnitItem
        )
import Component.FoodEditor as Form
import Data.Route exposing (Route(..))
import Element exposing (Element)
import I18n
import Lib.Ticket exposing (Ticket)
import Translations.Ids exposing (TranslationId(..))
import Ui.Button as Button
import Ui.Common as UiCommon
import Ui.DesignTokens as DesignTokens
import Ui.Env exposing (Env)
import Ui.Feedback as Feedback
import Ui.Page as UiPage
import Ui.Skeleton as Skeleton
import View.ApiProblem as ApiProblem
import View.EditConflict as EditConflict



-- MODEL


type Model
    = Loading LoadingModel
    | Loaded LoadedModel
    | LoadFailed { productId : String, error : Client.ApiError }


type alias LoadingModel =
    { productId : String
    , food : Maybe ProductDetail
    , nutrients : Maybe (List NutrientItem)
    , units : Maybe (List UnitItem)
    }


type alias LoadedModel =
    { productId : String
    , updatedAt : String
    , form : Form.FormModel
    , nutrients : List NutrientItem
    , units : List UnitItem
    }


type OutMsg
    = NoOp
    | RequestInitialData String
    | RequestUpdateFood String CreateFoodRequest
    | RequestCategorySuggestions Ticket Foods.CategorySuggestionRequest
    | Navigate Route
    | SessionExpired


init : String -> ( Model, OutMsg )
init productId =
    ( Loading { productId = productId, food = Nothing, nutrients = Nothing, units = Nothing }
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
    | NutrientsLoaded (Result Client.ApiError Foods.NutrientListResponse)
    | UnitsLoaded (Result Client.ApiError Foods.UnitListResponse)
    | FormMsg Form.Msg
    | CategorySuggestionsLoaded Ticket (Result Client.ApiError CategorySuggestionResponse)
    | SubmitClicked
    | SaveCompleted (Result Client.ApiError CreateFoodResponse)
    | RetryClicked
    | ReloadClicked
    | BackClicked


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

        _ ->
            Nothing


update : Msg -> Model -> ( Model, Cmd Msg, OutMsg )
update msg model =
    case msg of
        FoodLoaded incomingId result ->
            if modelId model /= incomingId then
                ( model, Cmd.none, NoOp )

            else
                case result of
                    Ok food ->
                        ( setLoadedFood food model, Cmd.none, NoOp )

                    Err error ->
                        failure error model

        NutrientsLoaded result ->
            case result of
                Ok response ->
                    case model of
                        Loaded loaded ->
                            ( Loaded
                                { loaded
                                    | form = Form.withNutrientCatalog response.items loaded.form
                                    , nutrients = response.items
                                }
                            , Cmd.none
                            , NoOp
                            )

                        _ ->
                            ( setLoadedNutrients response.items model, Cmd.none, NoOp )

                Err error ->
                    failure error model

        UnitsLoaded result ->
            case result of
                Ok response ->
                    ( setLoadedUnits response.items model, Cmd.none, NoOp )

                Err error ->
                    failure error model

        FormMsg subMsg ->
            case model of
                Loaded loaded ->
                    let
                        ( nextForm, subCmd, formOut ) =
                            Form.update subMsg loaded.form
                    in
                    ( Loaded { loaded | form = nextForm }
                    , Cmd.map FormMsg subCmd
                    , case formOut of
                        Form.NoOutMsg ->
                            NoOp

                        Form.RequestCategorySuggestions token request ->
                            RequestCategorySuggestions token request
                    )

                _ ->
                    ( model, Cmd.none, NoOp )

        CategorySuggestionsLoaded token result ->
            case model of
                Loaded loaded ->
                    let
                        ( nextForm, subCmd, _ ) =
                            Form.update
                                (Form.CategorySuggestionsLoaded token (Result.map .items result))
                                loaded.form
                    in
                    ( Loaded { loaded | form = nextForm }, Cmd.map FormMsg subCmd, NoOp )

                _ ->
                    ( model, Cmd.none, NoOp )

        SubmitClicked ->
            case model of
                Loaded loaded ->
                    submitLoaded loaded

                _ ->
                    ( model, Cmd.none, NoOp )

        SaveCompleted result ->
            case model of
                Loaded loaded ->
                    if Form.isSubmitting loaded.form.submit then
                        completeSave result model

                    else
                        ( model, Cmd.none, NoOp )

                _ ->
                    ( model, Cmd.none, NoOp )

        BackClicked ->
            ( model, Cmd.none, Navigate (CustomFoodShow (modelId model)) )

        RetryClicked ->
            case model of
                LoadFailed failed ->
                    ( Loading
                        { productId = failed.productId
                        , food = Nothing
                        , nutrients = Nothing
                        , units = Nothing
                        }
                    , Cmd.none
                    , RequestInitialData failed.productId
                    )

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
    case Form.toCreateFoodRequest loaded.form of
        Ok request ->
            ( Loaded { loaded | form = withSubmit Form.Submitting loaded.form }
            , Cmd.none
            , RequestUpdateFood loaded.productId
                { request | expectedUpdatedAt = Just loaded.updatedAt }
            )

        Err validationError ->
            ( Loaded
                { loaded
                    | form =
                        withSubmit
                            (Form.SubmitFailed
                                (Client.Literal (validationMessage validationError))
                            )
                            loaded.form
                }
            , Cmd.none
            , NoOp
            )


withSubmit : Form.SubmitState -> Form.FormModel -> Form.FormModel
withSubmit state form =
    { form | submit = state }


validationMessage : Form.ValidationError -> String
validationMessage err =
    case err of
        Form.NameRequired ->
            I18n.en TidCustomFoodNameRequired

        Form.InvalidNutrientAmount value ->
            I18n.en (TidCustomFoodInvalidNutrientAmount value)

        Form.InvalidServingGrams value ->
            I18n.en (TidCustomFoodInvalidServingGrams value)

        Form.DuplicateServingUnit unit ->
            I18n.en (TidCustomFoodDuplicateServingUnit unit)

        Form.InvalidDefaultPortion ->
            I18n.en TidCustomFoodInvalidDefaultPortion


completeSave : Result Client.ApiError CreateFoodResponse -> Model -> ( Model, Cmd Msg, OutMsg )
completeSave result model =
    case result of
        Ok response ->
            ( model, Cmd.none, Navigate (CustomFoodShow response.id) )

        Err error ->
            Client.failure
                { noOp = NoOp
                , sessionExpired = SessionExpired
                , applyError =
                    applySubmitError
                }
                error
                model


setLoadedFood : ProductDetail -> Model -> Model
setLoadedFood food model =
    case model of
        Loading loading ->
            completeLoading { loading | food = Just food }

        Loaded loaded ->
            Loaded
                { loaded
                    | updatedAt = food.updatedAt
                    , form =
                        Form.fromProductDetail food |> Form.withNutrientCatalog loaded.nutrients
                }

        LoadFailed _ ->
            model


setLoadedNutrients : List NutrientItem -> Model -> Model
setLoadedNutrients nutrients model =
    case model of
        Loading loading ->
            completeLoading { loading | nutrients = Just nutrients }

        Loaded loaded ->
            Loaded
                { loaded
                    | nutrients = nutrients
                    , form = Form.withNutrientCatalog nutrients loaded.form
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
    case ( loading.food, loading.nutrients, loading.units ) of
        ( Just food, Just nutrients, Just units ) ->
            Loaded
                { productId = loading.productId
                , updatedAt = food.updatedAt
                , form =
                    Form.fromProductDetail food |> Form.withNutrientCatalog nutrients
                , nutrients = nutrients
                , units = units
                }

        _ ->
            Loading loading


applySubmitError : Client.ApiError -> Model -> Model
applySubmitError error model =
    case model of
        Loaded loaded ->
            Loaded
                { loaded
                    | form =
                        withSubmit (Form.SubmitFailed (Client.FromApi error))
                            loaded.form
                }

        _ ->
            model


failure : Client.ApiError -> Model -> ( Model, Cmd Msg, OutMsg )
failure error model =
    Client.failure
        { noOp = NoOp
        , sessionExpired = SessionExpired
        , applyError =
            \_ current ->
                case current of
                    Loading loading ->
                        LoadFailed
                            { productId = loading.productId, error = error }

                    Loaded loaded ->
                        LoadFailed
                            { productId = loaded.productId, error = error }

                    LoadFailed _ ->
                        current
        }
        error
        model



-- VIEW


view : Env -> Model -> Element Msg
view env model =
    UiPage.pageContainer
        [ UiPage.titledHeader env
            { back =
                Just
                    { title = I18n.t env.language TidNavBack
                    , onPress = BackClicked
                    }
            , title = I18n.t env.language TidTitleEditFood
            , actions = []
            }
        , bodyView env model
        ]


saveError : Form.SubmitState -> Maybe Client.ApiError
saveError submit =
    case submit of
        Form.SubmitFailed (Client.FromApi error) ->
            Just error

        _ ->
            Nothing


bodyView : Env -> Model -> Element Msg
bodyView env model =
    case model of
        Loaded loaded ->
            Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space16 ]
                [ Element.map FormMsg (Form.view env loaded.nutrients loaded.units loaded.form)
                , EditConflict.reloadButton env (saveError loaded.form.submit) ReloadClicked
                , Button.textButtonWithAttributes env.device
                    env.theme
                    [ UiCommon.testId "action-primary" ]
                    { tone = Button.Primary
                    , width = Button.FullWidth
                    , label = I18n.t env.language TidCustomFoodSave
                    , onPress = SubmitClicked
                    , submitState =
                        Just (Button.submittingOrIdle (Form.isSubmitting loaded.form.submit))
                    , submittingLabel = Just (I18n.t env.language TidCommonSaving)
                    , trailing = Nothing
                    }
                ]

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
            Skeleton.busy
                { label = I18n.t env.language TidCommonLoading }
                [ skeletonView env ]


{-| The page body below `UiPage.pageContainer`. `Page.bootstrapView` wraps this
same body in the plan's page container; the page's own `view` already supplies
one, so this function must not add another.
-}
skeletonView : Env -> Element msg
skeletonView env =
    Element.column
        [ Element.width Element.fill
        , Element.spacing DesignTokens.space16
        ]
        [ Form.skeletonView env
        , Skeleton.buttonWithAttributes env.theme [ UiCommon.testId "action-primary" ]
        ]
