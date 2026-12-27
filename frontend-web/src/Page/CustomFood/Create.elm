module Page.CustomFood.Create exposing
    ( Model
    , Msg(..)
    , OutMsg(..)
    , init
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
import Component.FoodEditor as Form
import Data.Route exposing (Route(..))
import Element exposing (Element)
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
    , nutrients : List NutrientItem
    , units : List UnitItem
    , catalogError : Maybe Client.ApiError
    }


init : ( Model, OutMsg )
init =
    ( { form = Form.emptyForm
      , nutrients = []
      , units = []
      , catalogError = Nothing
      }
    , NoOp
    )



-- UPDATE


type Msg
    = NutrientsLoaded (Result Client.ApiError Foods.NutrientListResponse)
    | UnitsLoaded (Result Client.ApiError Foods.UnitListResponse)
    | FormMsg Form.Msg
    | CategorySuggestionsLoaded Ticket (Result Client.ApiError CategorySuggestionResponse)
    | SubmitClicked
    | SaveCompleted (Result Client.ApiError CreateFoodResponse)
    | BackClicked
    | RetryCatalogClicked


type OutMsg
    = NoOp
    | RequestCreateFood CreateFoodRequest
    | RequestCategorySuggestions Ticket Foods.CategorySuggestionRequest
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



-- VIEW


view : Env -> Model -> Element Msg
view env model =
    let
        content : List (Element Msg)
        content =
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
                I18n.t env.language TidTitleCreateFood
            , actions = []
            }
            :: catalogErrorView env model
            :: content
        )


catalogErrorView : Env -> Model -> Element Msg
catalogErrorView env model =
    case model.catalogError of
        Nothing ->
            Element.none

        Just error ->
            Feedback.errorRetry env.theme
                env.language
                env.device
                { message = Client.displayError env.language error
                , pose = ApiProblem.pose error
                , title = ApiProblem.title env.language error
                , onRetry = RetryCatalogClicked
                }
