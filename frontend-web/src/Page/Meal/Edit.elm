module Page.Meal.Edit exposing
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
import Api.Foods as Foods exposing (UnitItem)
import Api.Meals exposing (Meal, MealNutritionResponse, UpdateMealRequest)
import Component.Meal.Form as Common
import Data.ItemRef as ItemRef
import Data.Nutrition exposing (NutrientAmount, defaultCode)
import Data.Route exposing (Route(..))
import Element exposing (Element)
import I18n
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
import View.Nutrients
    exposing
        ( NutritionState(..)
        , defaultNutritionInput
        , nutritionInput
        )



-- MODEL


type alias LoadingModel =
    { mealId : String, nutrition : NutritionState, units : List UnitItem }


type alias LoadedModel =
    { mealId : String, meal : Meal, fields : Common.FormFields, nutrition : NutritionState }


type Model
    = LoadingEdit LoadingModel
    | EditLoadFailed { mealId : String, error : Client.ApiError }
    | Editing LoadedModel


type OutMsg
    = NoOp
    | FormOutMsg Common.FormFieldOutMsg
    | RequestMeal String
    | RequestMealFromList String
    | RequestUpdateMeal String UpdateMealRequest
    | Navigate Route
    | SessionExpired


init : String -> ( Model, OutMsg )
init mealId =
    ( LoadingEdit
        { mealId = mealId, nutrition = NutritionLoading defaultNutritionInput, units = [] }
    , RequestMeal mealId
    )


{-| Only the initial fetch is busy; `EditLoadFailed` is a settled error state.
-}
isBusy : Model -> Bool
isBusy model =
    case model of
        LoadingEdit _ ->
            True

        _ ->
            False



-- UPDATE


type Msg
    = FormMsg Common.FormFieldMsg
    | MealLoaded String (Result Client.ApiError Meal)
    | NutrientPreviewLoaded String (Result Client.ApiError MealNutritionResponse)
    | SubmitClicked
    | SaveCompleted (Result Client.ApiError Meal)
    | RetryClicked
    | ReloadClicked
    | UnitsLoaded (Result Client.ApiError Foods.UnitListResponse)
    | BackClicked


modelId : Model -> String
modelId model =
    case model of
        LoadingEdit loading ->
            loading.mealId

        EditLoadFailed failed ->
            failed.mealId

        Editing loaded ->
            loaded.mealId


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
        FormMsg formMsg ->
            case model of
                Editing loaded ->
                    let
                        ( nextFields, cmd, formOutMsg ) =
                            Common.updateFormField formMsg loaded.fields
                    in
                    ( Editing { loaded | fields = nextFields }
                    , Cmd.map FormMsg cmd
                    , mapFormOutMsg formOutMsg
                    )

                _ ->
                    ( model, Cmd.none, NoOp )

        MealLoaded incomingId result ->
            if modelId model /= incomingId then
                ( model, Cmd.none, NoOp )

            else
                case result of
                    Ok meal ->
                        let
                            loaded : LoadedModel
                            loaded =
                                case model of
                                    LoadingEdit loading ->
                                        loadedFromMeal meal loading

                                    _ ->
                                        loadedFromMealFresh meal
                        in
                        ( Editing loaded, Cmd.none, requestFirstProductName meal )

                    Err error ->
                        if Client.isMissingComponents error then
                            ( model, Cmd.none, RequestMealFromList incomingId )

                        else
                            Client.failure
                                { noOp = NoOp
                                , sessionExpired = SessionExpired
                                , applyError =
                                    \_ current ->
                                        case current of
                                            LoadingEdit loading ->
                                                EditLoadFailed
                                                    { mealId = loading.mealId
                                                    , error = error
                                                    }

                                            Editing loaded ->
                                                EditLoadFailed
                                                    { mealId = loaded.mealId
                                                    , error = error
                                                    }

                                            EditLoadFailed _ ->
                                                current
                                }
                                error
                                model

        NutrientPreviewLoaded incomingId result ->
            if modelId model /= incomingId then
                ( model, Cmd.none, NoOp )

            else
                case result of
                    Ok response ->
                        ( applyNutritionOk response.nutrients model, Cmd.none, NoOp )

                    Err error ->
                        Client.failure
                            { noOp = NoOp
                            , sessionExpired = SessionExpired
                            , applyError = applyNutritionError
                            }
                            error
                            model

        SubmitClicked ->
            case model of
                Editing loaded ->
                    case Common.toMealRequest loaded.fields of
                        Ok request ->
                            ( Editing
                                { loaded | fields = withSubmit Common.Submitting loaded.fields }
                            , Cmd.none
                            , RequestUpdateMeal loaded.mealId
                                { meal = request, expectedUpdatedAt = loaded.meal.updatedAt }
                            )

                        Err Common.MealNameRequired ->
                            ( Editing
                                { loaded
                                    | fields =
                                        withSubmit
                                            (Common.SubmitFailed
                                                (Client.Literal (I18n.en TidCustomFoodNameRequired))
                                            )
                                            loaded.fields
                                }
                            , Cmd.none
                            , NoOp
                            )

                        Err Common.ComponentRequired ->
                            ( Editing
                                { loaded
                                    | fields =
                                        withSubmit
                                            (Common.SubmitFailed
                                                (Client.Literal componentRequiredMessage)
                                            )
                                            loaded.fields
                                }
                            , Cmd.none
                            , NoOp
                            )

                _ ->
                    ( model, Cmd.none, NoOp )

        SaveCompleted result ->
            case model of
                Editing loaded ->
                    case result of
                        Ok meal ->
                            ( Editing
                                { loaded
                                    | fields = withSubmit Common.Idle loaded.fields
                                    , meal = meal
                                }
                            , Cmd.none
                            , Navigate (MealShow meal.id)
                            )

                        Err error ->
                            let
                                ( newLoaded, _, outMsg ) =
                                    Client.failure
                                        { noOp = NoOp
                                        , sessionExpired = SessionExpired
                                        , applyError =
                                            \_ current ->
                                                { current
                                                    | fields =
                                                        withSubmit
                                                            (Common.SubmitFailed
                                                                (Client.FromApi error)
                                                            )
                                                            current.fields
                                                }
                                        }
                                        error
                                        loaded
                            in
                            ( Editing newLoaded, Cmd.none, outMsg )

                _ ->
                    ( model, Cmd.none, NoOp )

        BackClicked ->
            ( model, Cmd.none, Navigate (MealShow (modelId model)) )

        RetryClicked ->
            case model of
                EditLoadFailed failed ->
                    ( LoadingEdit
                        { mealId = failed.mealId
                        , nutrition = NutritionLoading defaultNutritionInput
                        , units = []
                        }
                    , Cmd.none
                    , RequestMeal failed.mealId
                    )

                _ ->
                    ( model, Cmd.none, NoOp )

        ReloadClicked ->
            case model of
                Editing loaded ->
                    ( LoadingEdit
                        { mealId = loaded.mealId
                        , nutrition = NutritionLoading defaultNutritionInput
                        , units = loaded.fields.units
                        }
                    , Cmd.none
                    , RequestMeal loaded.mealId
                    )

                _ ->
                    ( model, Cmd.none, NoOp )

        UnitsLoaded result ->
            case result of
                Ok response ->
                    ( setUnits response.items model, Cmd.none, NoOp )

                Err _ ->
                    ( model, Cmd.none, NoOp )


setUnits : List UnitItem -> Model -> Model
setUnits units model =
    case model of
        LoadingEdit loading ->
            LoadingEdit { loading | units = units }

        Editing loaded ->
            let
                fields : Common.FormFields
                fields =
                    loaded.fields
            in
            Editing { loaded | fields = { fields | units = units } }

        EditLoadFailed _ ->
            model


withSubmit : Common.SubmitState -> Common.FormFields -> Common.FormFields
withSubmit state fields =
    { fields | submit = state }


componentRequiredMessage : String
componentRequiredMessage =
    I18n.en TidMealComponentRequired


applyNutritionOk : List NutrientAmount -> Model -> Model
applyNutritionOk nutrients model =
    case model of
        Editing loaded ->
            Editing
                { loaded
                    | nutrition =
                        NutritionLoaded (nutritionInput loaded.nutrition) nutrients
                }

        LoadingEdit loading ->
            LoadingEdit
                { loading
                    | nutrition =
                        NutritionLoaded (nutritionInput loading.nutrition) nutrients
                }

        EditLoadFailed _ ->
            model


applyNutritionError : Client.ApiError -> Model -> Model
applyNutritionError error model =
    case model of
        Editing loaded ->
            Editing
                { loaded
                    | nutrition =
                        NutritionFailed (nutritionInput loaded.nutrition) error
                }

        LoadingEdit loading ->
            LoadingEdit
                { loading
                    | nutrition =
                        NutritionFailed (nutritionInput loading.nutrition) error
                }

        EditLoadFailed _ ->
            model


loadedFromMeal : Meal -> LoadingModel -> LoadedModel
loadedFromMeal meal loading =
    let
        fields : Common.FormFields
        fields =
            editFormFromMeal meal
    in
    { mealId = loading.mealId
    , meal = meal
    , fields = { fields | units = loading.units }
    , nutrition = loading.nutrition
    }


loadedFromMealFresh : Meal -> LoadedModel
loadedFromMealFresh meal =
    { mealId = meal.id
    , meal = meal
    , fields = editFormFromMeal meal
    , nutrition = NutritionLoading defaultNutritionInput
    }


editFormFromMeal : Meal -> Common.FormFields
editFormFromMeal meal =
    let
        empty : Common.FormFields
        empty =
            Common.emptyFormFields

        rows : List Common.ComponentRow
        rows =
            List.indexedMap
                (\index component ->
                    let
                        row : Common.ComponentRow
                        row =
                            Common.emptyComponentRow (index + 1)
                    in
                    { row
                        | productId = component.item.id
                        , quantity = component.quantity.amount
                        , unit = component.quantity.unit
                    }
                )
                meal.components
    in
    { empty
        | name = meal.name
        , notes = Maybe.withDefault "" meal.notes
        , totalQuantity =
            Maybe.map .amount meal.totalQuantity |> Maybe.withDefault ""
        , totalUnit =
            Maybe.map .unit meal.totalQuantity |> Maybe.withDefault defaultCode
        , components =
            if List.isEmpty rows then
                empty.components

            else
                rows
        , nextRowId = List.length rows + 1
    }


requestFirstProductName : Meal -> OutMsg
requestFirstProductName meal =
    meal.components
        |> List.filterMap
            (\component ->
                case component.item.itemType of
                    ItemRef.Product ->
                        Just component.item.id

                    ItemRef.Meal ->
                        Nothing
            )
        |> List.filter (String.trim >> String.isEmpty >> not)
        |> List.head
        |> Maybe.map (FormOutMsg << Common.RequestProductName)
        |> Maybe.withDefault NoOp


mapFormOutMsg : Maybe Common.FormFieldOutMsg -> OutMsg
mapFormOutMsg maybeOutMsg =
    case maybeOutMsg of
        Nothing ->
            NoOp

        Just (Common.RequestProductName productId) ->
            FormOutMsg (Common.RequestProductName productId)

        Just (Common.RequestProductSearch rowId token request) ->
            FormOutMsg (Common.RequestProductSearch rowId token request)

        Just (Common.RequestCategorySuggestions rowId token request) ->
            FormOutMsg (Common.RequestCategorySuggestions rowId token request)

        Just (Common.RequestProductAndCats requests) ->
            FormOutMsg (Common.RequestProductAndCats requests)

        Just Common.FormSessionExpired ->
            SessionExpired



-- VIEW


view : Env -> Model -> Element Msg
view env model =
    case model of
        LoadingEdit _ ->
            UiPage.pageContainer
                [ header env
                , Skeleton.busy
                    { label = I18n.t env.language TidCommonLoading }
                    [ skeletonView env ]
                ]

        EditLoadFailed failed ->
            UiPage.pageContainer
                [ header env
                , Feedback.errorRetry env.theme
                    env.language
                    env.device
                    { message = Client.displayError env.language failed.error
                    , pose = ApiProblem.pose failed.error
                    , title = ApiProblem.title env.language failed.error
                    , onRetry = RetryClicked
                    }
                ]

        Editing loaded ->
            UiPage.pageContainer
                [ header env
                , Common.submitErrorBanner env loaded.fields.submit
                , Common.viewFormFields env FormMsg loaded.fields
                , nutritionView env loaded
                , EditConflict.reloadButton env (saveError loaded.fields.submit) ReloadClicked
                , Button.textButtonWithAttributes env.device
                    env.theme
                    [ UiCommon.testId "action-primary" ]
                    { tone = Button.Primary
                    , width = Button.FullWidth
                    , label = I18n.t env.language TidMealUpdate
                    , onPress = SubmitClicked
                    , submitState =
                        Just (Button.submittingOrIdle (Common.isSubmitting loaded.fields.submit))
                    , submittingLabel = Just (I18n.t env.language TidCommonSaving)
                    , trailing = Nothing
                    }
                ]


saveError : Common.SubmitState -> Maybe Client.ApiError
saveError submit =
    case submit of
        Common.SubmitFailed (Client.FromApi error) ->
            Just error

        _ ->
            Nothing


header : Env -> Element Msg
header env =
    UiPage.titledHeader env
        { back =
            Just
                { title = I18n.t env.language TidNavBack
                , onPress = BackClicked
                }
        , title = I18n.t env.language TidTitleEditMeal
        , actions = []
        }


nutritionView : Env -> LoadedModel -> Element Msg
nutritionView env loaded =
    Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space12 ]
        [ View.Nutrients.preview env loaded.nutrition ]


{-| The page body below `UiPage.pageContainer`. The caller owns the single
`Skeleton.busy` wrapper so the page view and `Page.bootstrapView` cannot nest
status regions.
-}
skeletonView : Env -> Element msg
skeletonView env =
    Element.column
        [ Element.width Element.fill
        , Element.spacing DesignTokens.space16
        ]
        [ Common.skeletonView env
        , Element.column
            [ Element.width Element.fill, Element.spacing DesignTokens.space12 ]
            [ View.Nutrients.skeletonCard env ]
        , Skeleton.buttonWithAttributes env.theme [ UiCommon.testId "action-primary" ]
        ]
