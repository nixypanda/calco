module Page.CustomFood.Create exposing
    ( Model
    , Msg(..)
    , OutMsg(..)
    , init
    , initWithAssistant
    , modalView
    , photoPreviewUrls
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
        , UnitItem
        )
import Component.FoodAssistant as Assistant
import Component.FoodEditor as Form
import Data.FoodAssistant exposing (Conversation, FoodDraftPurpose)
import Data.Route exposing (Route(..))
import Element exposing (Element)
import File exposing (File)
import I18n
import Lib.Ticket exposing (Ticket)
import Translations.Ids exposing (TranslationId(..))
import Ui.Button as Button
import Ui.Env exposing (Env)
import Ui.Feedback as Feedback
import Ui.Page as UiPage
import View.ApiProblem as ApiProblem



-- MODEL


type alias Model =
    { form : Form.FormModel
    , assistant : Assistant.Model
    , assistantOnly : Bool
    , nutrients : List NutrientItem
    , units : List UnitItem
    , catalogError : Maybe Client.ApiError
    }


init : ( Model, OutMsg )
init =
    ( { form = Form.emptyForm
      , assistant = Tuple.first Assistant.init
      , assistantOnly = False
      , nutrients = []
      , units = []
      , catalogError = Nothing
      }
    , NoOp
    )


initWithAssistant : ( Model, OutMsg )
initWithAssistant =
    ( { form = Form.emptyForm
      , assistant = Tuple.first Assistant.init
      , assistantOnly = True
      , nutrients = []
      , units = []
      , catalogError = Nothing
      }
    , RequestInitialData
    )


photoPreviewUrls : Model -> List String
photoPreviewUrls model =
    Assistant.previewUrls model.assistant



-- UPDATE


type Msg
    = NutrientsLoaded (Result Client.ApiError Foods.NutrientListResponse)
    | UnitsLoaded (Result Client.ApiError Foods.UnitListResponse)
    | FormMsg Form.Msg
    | AssistantMsg Assistant.Msg
    | CategorySuggestionsLoaded Ticket (Result Client.ApiError CategorySuggestionResponse)
    | SubmitClicked
    | SaveCompleted (Result Client.ApiError CreateFoodResponse)
    | BackClicked
    | RetryCatalogClicked


type OutMsg
    = NoOp
    | RequestInitialData
    | RequestCreateFood CreateFoodRequest
    | RequestCategorySuggestions Ticket Foods.CategorySuggestionRequest
    | RequestAssistantStatus
    | RequestFoodDraft FoodDraftPurpose Conversation (List File)
    | RevokePhotoPreviewUrls (List String)
    | Navigate Route
    | SessionExpired


update : Msg -> Model -> ( Model, Cmd Msg, OutMsg )
update msg model =
    case msg of
        RetryCatalogClicked ->
            ( { model | catalogError = Nothing }, Cmd.none, NoOp )

        NutrientsLoaded result ->
            case result of
                Ok response ->
                    ( { model
                        | nutrients = response.items
                        , form = Form.withNutrientCatalog response.items model.form
                        , catalogError = remainingError model.units model.catalogError
                      }
                    , Cmd.none
                    , NoOp
                    )

                Err error ->
                    failure error model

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
                    failure error model

        FormMsg subMsg ->
            let
                ( nextForm, subCmd, formOut ) =
                    Form.update subMsg model.form
            in
            ( { model | form = nextForm }
            , Cmd.map FormMsg subCmd
            , case formOut of
                Form.NoOutMsg ->
                    NoOp

                Form.RequestCategorySuggestions token request ->
                    RequestCategorySuggestions token request
            )

        AssistantMsg subMsg ->
            let
                ( nextAssistant, subCmd, assistantOut ) =
                    Assistant.update subMsg model.assistant
            in
            applyAssistantOutMsg assistantOut
                { model | assistant = nextAssistant }
                (Cmd.map AssistantMsg subCmd)

        CategorySuggestionsLoaded token result ->
            let
                ( nextForm, subCmd, _ ) =
                    Form.update (Form.CategorySuggestionsLoaded token (Result.map .items result))
                        model.form
            in
            ( { model | form = nextForm }, Cmd.map FormMsg subCmd, NoOp )

        BackClicked ->
            ( model, Cmd.none, Navigate CustomFoodList )

        SubmitClicked ->
            case Form.toInitialCreateFoodRequest model.form of
                Ok request ->
                    ( { model | form = withSubmit Form.Submitting model.form }
                    , Cmd.none
                    , RequestCreateFood request
                    )

                Err validationError ->
                    ( { model
                        | form =
                            withSubmit
                                (Form.SubmitFailed
                                    (Client.Literal (validationMessage validationError))
                                )
                                model.form
                      }
                    , Cmd.none
                    , NoOp
                    )

        SaveCompleted result ->
            case result of
                Ok response ->
                    ( model, Cmd.none, Navigate (CustomFoodShow response.id) )

                Err error ->
                    Client.failure
                        { noOp = NoOp
                        , sessionExpired = SessionExpired
                        , applyError =
                            \_ current ->
                                { current
                                    | form =
                                        withSubmit
                                            (Form.SubmitFailed
                                                (Client.FromApi error)
                                            )
                                            current.form
                                }
                        }
                        error
                        model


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


withSubmit : Form.SubmitState -> Form.FormModel -> Form.FormModel
withSubmit state form =
    { form | submit = state }


failure : Client.ApiError -> Model -> ( Model, Cmd Msg, OutMsg )
failure error =
    Client.failure
        { noOp = NoOp
        , sessionExpired = SessionExpired
        , applyError = \_ model -> { model | catalogError = Just error }
        }
        error


{-| Units and nutrients load separately, so one arriving only settles the
failure once the other is already here.
-}
remainingError : List item -> Maybe Client.ApiError -> Maybe Client.ApiError
remainingError other error =
    if List.isEmpty other then
        error

    else
        Nothing


applyAssistantOutMsg : Assistant.OutMsg -> Model -> Cmd Msg -> ( Model, Cmd Msg, OutMsg )
applyAssistantOutMsg assistantOut model command =
    case assistantOut of
        Assistant.NoOutMsg ->
            ( model, command, NoOp )

        Assistant.RequestStatus ->
            ( model, command, RequestAssistantStatus )

        Assistant.RequestDraft purpose conversation photos ->
            ( model, command, RequestFoodDraft purpose conversation photos )

        Assistant.RevokePhotoPreviewUrls urls ->
            ( model, command, RevokePhotoPreviewUrls urls )

        Assistant.ApplyDraft draft ->
            ( { model | form = Form.applyAiDraft draft model.form, assistantOnly = False }
            , command
            , NoOp
            )

        Assistant.CompleteDraft _ ->
            ( model, command, NoOp )

        Assistant.SessionExpired ->
            ( model, command, SessionExpired )



-- VIEW


view : Env -> Model -> Element Msg
view env model =
    let
        content : List (Element Msg)
        content =
            if model.assistantOnly then
                [ Element.map AssistantMsg (Assistant.view env False model.assistant) ]

            else
                [ Element.map FormMsg (Form.viewForCreate env model.nutrients model.form)
                , Button.textButton env.device
                    env.theme
                    { tone = Button.Primary
                    , width = Button.FullWidth
                    , label = I18n.t env.language TidTitleCreateFood
                    , onPress = SubmitClicked
                    , submitState =
                        Just (Button.submittingOrIdle (Form.isSubmitting model.form.submit))
                    , submittingLabel = Just (I18n.t env.language TidCommonCreating)
                    , trailing = Nothing
                    }
                ]
    in
    UiPage.pageContainer
        (UiPage.titledHeader env
            { back =
                Just
                    { title = I18n.t env.language TidNavBack
                    , onPress = BackClicked
                    }
            , title =
                I18n.t env.language
                    (if model.assistantOnly then
                        TidTitleCreateWithAi

                     else
                        TidTitleCreateFood
                    )
            , actions = []
            }
            :: catalogErrorView env model
            :: content
        )


{-| The assistant-only page already offers a retry when its status check failed,
and that one re-issues the catalog too.
-}
catalogErrorView : Env -> Model -> Element Msg
catalogErrorView env model =
    case ( model.catalogError, model.assistantOnly, model.assistant ) of
        ( Nothing, _, _ ) ->
            Element.none

        ( Just _, True, Assistant.StatusFailed _ ) ->
            Element.none

        ( Just error, _, _ ) ->
            Feedback.errorRetry env.theme
                env.language
                env.device
                { message = Client.displayError env.language error
                , pose = ApiProblem.pose error
                , title = ApiProblem.title env.language error
                , onRetry = RetryCatalogClicked
                }


modalView : Env -> Model -> Maybe (Element Msg)
modalView env model =
    Assistant.modalView env model.assistant |> Maybe.map (Element.map AssistantMsg)
