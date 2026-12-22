module Page.FoodLog.CreateAdHoc exposing
    ( Model
    , Msg(..)
    , OutMsg(..)
    , SubmitState(..)
    , init
    , update
    , view
    , viewForAi
    )

import Api.Client as Client
import Api.Foods
    exposing
        ( CategorySuggestionResponse
        , CreateFoodRequest
        , CreateFoodResponse
        , NutrientItem
        , UnitItem
        )
import Api.Logs exposing (CreateAdHocLogRequest, CreateLogRequest)
import Component.FoodEditor as Editor
import Data.FoodLog exposing (FoodLog)
import Data.LocalCtx exposing (LocalCtx)
import Data.MealSlot exposing (MealSlot)
import Data.Route as Route
import Element exposing (Element)
import I18n
import Lib.Date as LocalDate exposing (LocalDate)
import Lib.Ticket exposing (Ticket)
import Translations.Ids exposing (TranslationId(..))
import Ui.Button as Button
import Ui.Env exposing (Env)
import Ui.Feedback as Feedback
import Ui.Page as UiPage
import View.ApiProblem as ApiProblem


type alias Model =
    { form : Editor.FormModel
    , units : List UnitItem
    , nutrients : List NutrientItem
    , deviceTimezone : Maybe String
    , submit : SubmitState
    , catalogError : Maybe Client.ApiError
    }


type SubmitState
    = SubmitIdle
    | AwaitingLocalCtx
    | LoggingAdHoc
    | SavingCustomFood
    | LoggingSavedFood String
    | SubmitFailed Client.Message
    | LogFailedAfterFoodSaved { productId : String, message : String }


init : Maybe LocalDate -> Maybe MealSlot -> Model
init date mealSlot =
    { form = Editor.emptyLogForm date mealSlot
    , units = []
    , nutrients = []
    , deviceTimezone = Nothing
    , submit = SubmitIdle
    , catalogError = Nothing
    }


type Msg
    = UnitsLoaded (Result Client.ApiError Api.Foods.UnitListResponse)
    | NutrientsLoaded (Result Client.ApiError Api.Foods.NutrientListResponse)
    | FormMsg Editor.Msg
    | CategorySuggestionsLoaded Ticket (Result Client.ApiError CategorySuggestionResponse)
    | SubmitClicked
    | LocalCtxReceived LocalCtx
    | AdHocLogCompleted (Result Client.ApiError FoodLog)
    | CustomFoodCompleted (Result Client.ApiError CreateFoodResponse)
    | ProductLogCompleted (Result Client.ApiError FoodLog)
    | RetryCatalogClicked


type OutMsg
    = NoOp
    | RequestLocalCtx
    | RequestAdHocLog CreateAdHocLogRequest
    | RequestCreateFood CreateFoodRequest
    | RequestCategorySuggestions Ticket Api.Foods.CategorySuggestionRequest
    | RequestProductLog CreateLogRequest
    | LogCreated FoodLog
    | SessionExpired


update : Msg -> Model -> ( Model, Cmd Msg, OutMsg )
update msg model =
    case msg of
        UnitsLoaded result ->
            case result of
                Ok response ->
                    ( { model
                        | units = response.items
                        , catalogError = remainingError model.nutrients model.catalogError
                      }
                    , Cmd.none
                    , NoOp
                    )

                Err error ->
                    catalogFailure error model

        NutrientsLoaded result ->
            case result of
                Ok response ->
                    ( { model
                        | nutrients = response.items
                        , form = Editor.withNutrientCatalog response.items model.form
                        , catalogError = remainingError model.units model.catalogError
                      }
                    , Cmd.none
                    , NoOp
                    )

                Err error ->
                    catalogFailure error model

        RetryCatalogClicked ->
            ( { model | catalogError = Nothing }, Cmd.none, NoOp )

        FormMsg subMsg ->
            applyFormMsg subMsg model

        CategorySuggestionsLoaded token result ->
            applyFormMsg (Editor.CategorySuggestionsLoaded token (Result.map .items result)) model

        SubmitClicked ->
            submit model

        LocalCtxReceived ctx ->
            if model.submit == AwaitingLocalCtx then
                startSubmission
                    { model
                        | form = setDateIfBlank ctx.date model.form
                        , deviceTimezone = Just ctx.timezone
                    }

            else
                ( model, Cmd.none, NoOp )

        AdHocLogCompleted result ->
            case result of
                Ok log ->
                    ( { model | submit = SubmitIdle }, Cmd.none, LogCreated log )

                Err error ->
                    failure error model

        CustomFoodCompleted result ->
            case result of
                Ok response ->
                    requestProductLog response.id model

                Err error ->
                    failure error model

        ProductLogCompleted result ->
            case result of
                Ok log ->
                    ( { model | submit = SubmitIdle }, Cmd.none, LogCreated log )

                Err error ->
                    productLogFailure error model


applyFormMsg : Editor.Msg -> Model -> ( Model, Cmd Msg, OutMsg )
applyFormMsg subMsg model =
    let
        ( form, command, formOutMsg ) =
            Editor.update subMsg model.form
    in
    ( { model | form = form, submit = clearFailure model.submit }
    , Cmd.map FormMsg command
    , case formOutMsg of
        Editor.NoOutMsg ->
            NoOp

        Editor.RequestCategorySuggestions token request ->
            RequestCategorySuggestions token request
    )


clearFailure : SubmitState -> SubmitState
clearFailure state =
    case state of
        SubmitFailed _ ->
            SubmitIdle

        LogFailedAfterFoodSaved saved ->
            LogFailedAfterFoodSaved saved

        _ ->
            state


submit : Model -> ( Model, Cmd Msg, OutMsg )
submit model =
    case model.submit of
        LogFailedAfterFoodSaved saved ->
            requestProductLog saved.productId model

        SubmitIdle ->
            submitWithCtx model

        SubmitFailed _ ->
            submitWithCtx model

        _ ->
            ( model, Cmd.none, NoOp )


submitWithCtx : Model -> ( Model, Cmd Msg, OutMsg )
submitWithCtx model =
    case model.form.ctx of
        Editor.FoodLogCtx logFields _ ->
            if String.isEmpty (String.trim logFields.date) then
                ( { model | submit = AwaitingLocalCtx }, Cmd.none, RequestLocalCtx )

            else
                startSubmission model

        Editor.CustomFoodCtx ->
            validationFailure (Client.Literal (I18n.en TidFoodEditorErrorNotConfigured)) model


startSubmission : Model -> ( Model, Cmd Msg, OutMsg )
startSubmission model =
    case model.form.ctx of
        Editor.FoodLogCtx _ Editor.LogAdHocOnly ->
            case Editor.toAdHocLogRequest model.deviceTimezone model.form of
                Ok request ->
                    ( { model | submit = LoggingAdHoc }, Cmd.none, RequestAdHocLog request )

                Err message ->
                    validationFailure (Client.Literal message) model

        Editor.FoodLogCtx _ (Editor.SaveCustomFoodThenLog _) ->
            case Editor.toCustomFoodFromLogRequest model.form of
                Ok request ->
                    ( { model | submit = SavingCustomFood }, Cmd.none, RequestCreateFood request )

                Err message ->
                    validationFailure (Client.Literal message) model

        Editor.CustomFoodCtx ->
            validationFailure (Client.Literal (I18n.en TidFoodEditorErrorNotConfigured)) model


requestProductLog : String -> Model -> ( Model, Cmd Msg, OutMsg )
requestProductLog productId model =
    case Editor.toProductLogRequest model.deviceTimezone productId model.form of
        Ok request ->
            ( { model | submit = LoggingSavedFood productId }, Cmd.none, RequestProductLog request )

        Err message ->
            validationFailure (Client.Literal message) model


setDateIfBlank : LocalDate -> Editor.FormModel -> Editor.FormModel
setDateIfBlank date form =
    case form.ctx of
        Editor.FoodLogCtx logFields persistence ->
            if String.isEmpty (String.trim logFields.date) then
                { form
                    | ctx =
                        Editor.FoodLogCtx { logFields | date = LocalDate.format date } persistence
                }

            else
                form

        Editor.CustomFoodCtx ->
            form


productLogFailure : Client.ApiError -> Model -> ( Model, Cmd Msg, OutMsg )
productLogFailure error model =
    if Client.isUnauthorized error then
        ( model, Cmd.none, SessionExpired )

    else
        case savedProductId model.submit of
            Just productId ->
                ( { model
                    | submit =
                        LogFailedAfterFoodSaved
                            { productId = productId, message = I18n.en TidFoodLogSavedNotLogged }
                  }
                , Cmd.none
                , NoOp
                )

            Nothing ->
                failure error model


savedProductId : SubmitState -> Maybe String
savedProductId state =
    case state of
        LoggingSavedFood productId ->
            Just productId

        LogFailedAfterFoodSaved saved ->
            Just saved.productId

        _ ->
            Nothing


validationFailure : Client.Message -> Model -> ( Model, Cmd Msg, OutMsg )
validationFailure message model =
    ( { model | submit = SubmitFailed message }, Cmd.none, NoOp )


catalogFailure : Client.ApiError -> Model -> ( Model, Cmd Msg, OutMsg )
catalogFailure error model =
    if Client.isUnauthorized error then
        ( model, Cmd.none, SessionExpired )

    else
        ( { model | catalogError = Just error }, Cmd.none, NoOp )


{-| Units and nutrients load separately, so one arriving only settles the
failure once the other is already here.
-}
remainingError : List item -> Maybe Client.ApiError -> Maybe Client.ApiError
remainingError other error =
    if List.isEmpty other then
        error

    else
        Nothing


failure : Client.ApiError -> Model -> ( Model, Cmd Msg, OutMsg )
failure error model =
    if Client.isUnauthorized error then
        ( model, Cmd.none, SessionExpired )

    else
        validationFailure (Client.FromApi error) model


view : Env -> Model -> Element Msg
view env model =
    viewForAiWithHeader env True (Just (I18n.t env.language TidTitleManualFoodLog)) model


viewForAi : Env -> Bool -> Model -> Element Msg
viewForAi env showOptional model =
    viewForAiWithHeader env showOptional Nothing model


viewForAiWithHeader : Env -> Bool -> Maybe String -> Model -> Element Msg
viewForAiWithHeader env showOptional header model =
    let
        visibility : Editor.NutrientVisibility
        visibility =
            if showOptional then
                Editor.AllNutrients

            else
                Editor.CoreNutrientsOnly
    in
    UiPage.pageContainer
        ((case header of
            Just title ->
                [ UiPage.titledHeaderLink env
                    { backHref = Route.routeToPath (Route.FoodSearch Nothing Nothing)
                    , backTitle = I18n.t env.language TidNavBack
                    , title = title
                    , actions = []
                    }
                ]

            Nothing ->
                []
         )
            ++ [ case model.catalogError of
                    Just error ->
                        Feedback.errorRetry env.theme
                            env.language
                            env.device
                            { message = Client.displayError env.language error
                            , pose = ApiProblem.pose error
                            , title = ApiProblem.title env.language error
                            , onRetry = RetryCatalogClicked
                            }

                    Nothing ->
                        Element.none
               , case model.submit of
                    SubmitFailed message ->
                        Feedback.errorBanner env.theme (Client.messageText env.language message)

                    LogFailedAfterFoodSaved saved ->
                        Feedback.errorBanner env.theme saved.message

                    SubmitIdle ->
                        Element.none

                    AwaitingLocalCtx ->
                        Element.none

                    LoggingAdHoc ->
                        Element.none

                    SavingCustomFood ->
                        Element.none

                    LoggingSavedFood _ ->
                        Element.none
               , Element.map FormMsg
                    (Editor.viewForLog env visibility model.nutrients model.units model.form)
               , Button.textButton env.device
                    env.theme
                    { tone = Button.Primary
                    , width = Button.FullWidth
                    , label =
                        case model.submit of
                            LogFailedAfterFoodSaved _ ->
                                I18n.t env.language TidFoodLogRetryLogging

                            _ ->
                                I18n.t env.language TidTitleLogFood
                    , onPress = SubmitClicked
                    , submitState = Just (Button.submittingOrIdle (isSubmitting model.submit))
                    , submittingLabel = Just (I18n.t env.language TidFoodShowLogging)
                    , trailing = Nothing
                    }
               ]
        )


isSubmitting : SubmitState -> Bool
isSubmitting state =
    case state of
        AwaitingLocalCtx ->
            True

        LoggingAdHoc ->
            True

        SavingCustomFood ->
            True

        LoggingSavedFood _ ->
            True

        _ ->
            False
