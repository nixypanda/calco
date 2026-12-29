module Component.FoodLogForm exposing
    ( Model
    , Msg(..)
    , OpenDropdown(..)
    , SubmitFailure(..)
    , SubmitState(..)
    , ValidationError(..)
    , applyQuantityDefault
    , createProductLogRequest
    , createUpdateLogRequest
    , fieldSkeletons
    , fields
    , initLogFormFromFood
    , initLogFormFromLog
    , quickAmounts
    , setSubmitState
    , update
    )

import Api.Client as Client
import Api.Foods exposing (ProductDetail, UnitItem)
import Api.Logs exposing (CreateLogRequest, UpdateLogRequest)
import Data.FoodLog exposing (FoodLog)
import Data.ItemRef exposing (ItemType(..))
import Data.MealSlot as MealSlot exposing (MealSlot(..))
import Data.Nutrition as Nutrition exposing (Quantity, defaultCode)
import Element exposing (Element)
import I18n
import Lib.Date exposing (LocalDate)
import Lib.ListExtra as ListExtra
import Lib.Text as Text
import Translations.Ids exposing (TranslationId(..))
import Translations.Util exposing (Language)
import Ui.Env exposing (Env)
import Ui.Feedback as Feedback
import Ui.Input as UiInput
import Ui.Skeleton as Skeleton
import Ui.Theme exposing (Theme)
import View.QuantityInput


defaultQuantity : String
defaultQuantity =
    "100"


sourceForFood : Maybe ProductDetail -> List UnitItem -> List UnitItem
sourceForFood food units =
    case Maybe.map .allowedUnits food of
        Just allowed ->
            if List.isEmpty allowed then
                units

            else
                allowed

        Nothing ->
            units



-- MODEL


type alias Model =
    { amount : String
    , unit : String
    , mealSlot : Maybe MealSlot
    , notes : String
    , openDropdown : OpenDropdown
    , submitState : SubmitState
    }


type OpenDropdown
    = NoDropdownOpen
    | MealSlotDropdownOpen
    | UnitDropdownOpen


type SubmitState
    = SubmitIdle
    | SubmitSubmitting
    | SubmitFailed SubmitFailure


type SubmitFailure
    = AmountRequiredMessage
    | RequestFailed Client.ApiError


type ValidationError
    = AmountRequired


initLogFormFromFood : Maybe MealSlot -> ProductDetail -> Model
initLogFormFromFood mealSlot food =
    let
        fallback : ( String, String )
        fallback =
            List.head food.servings
                |> Maybe.map (\serving -> ( "1", serving.unit ))
                |> Maybe.withDefault ( defaultQuantity, defaultCode )

        portion : ( String, String )
        portion =
            Maybe.map2 Tuple.pair food.defaultQuantity food.defaultUnit
                |> Maybe.withDefault fallback
    in
    { amount = Tuple.first portion
    , unit = Tuple.second portion
    , mealSlot = mealSlot
    , notes = ""
    , openDropdown = NoDropdownOpen
    , submitState = SubmitIdle
    }


initLogFormFromLog : FoodLog -> Model
initLogFormFromLog log =
    { amount = log.quantity.amount
    , unit = log.quantity.unit
    , mealSlot = log.mealSlot
    , notes = log.notes |> Maybe.withDefault ""
    , openDropdown = NoDropdownOpen
    , submitState = SubmitIdle
    }


applyQuantityDefault : Quantity -> Model -> Model
applyQuantityDefault quantity model =
    { model | amount = quantity.amount, unit = quantity.unit }



-- UPDATE


type Msg
    = AmountChanged String
    | UnitChanged String
    | MealSlotChanged (Maybe MealSlot)
    | NotesChanged String
    | ToggleMealSlotDropdown
    | ToggleUnitDropdown
    | QuickAmountPicked Quantity


update : Msg -> Model -> Model
update msg model =
    case msg of
        AmountChanged value ->
            { model
                | amount = value
                , openDropdown = NoDropdownOpen
                , submitState = clearSubmitFailure model.submitState
            }

        UnitChanged value ->
            { model
                | unit = value
                , openDropdown = NoDropdownOpen
                , submitState = clearSubmitFailure model.submitState
            }

        MealSlotChanged value ->
            { model
                | mealSlot = value
                , openDropdown = NoDropdownOpen
                , submitState = clearSubmitFailure model.submitState
            }

        NotesChanged value ->
            { model
                | notes = value
                , openDropdown = NoDropdownOpen
                , submitState = clearSubmitFailure model.submitState
            }

        QuickAmountPicked quantity ->
            applyQuantityDefault quantity
                { model
                    | openDropdown = NoDropdownOpen
                    , submitState = clearSubmitFailure model.submitState
                }

        ToggleMealSlotDropdown ->
            { model
                | openDropdown =
                    if model.openDropdown == MealSlotDropdownOpen then
                        NoDropdownOpen

                    else
                        MealSlotDropdownOpen
            }

        ToggleUnitDropdown ->
            { model
                | openDropdown =
                    if model.openDropdown == UnitDropdownOpen then
                        NoDropdownOpen

                    else
                        UnitDropdownOpen
            }


{-| At most two portions to offer beside the amount: the ones logged most, or
the food's own portion before there is any history.
-}
quickAmounts : Maybe ProductDetail -> List Quantity -> List Quantity
quickAmounts maybeFood history =
    let
        isAllowed : Quantity -> Bool
        isAllowed quantity =
            case maybeFood of
                Just food ->
                    List.isEmpty food.allowedUnits
                        || List.any (\unit -> unit.code == quantity.unit) food.allowedUnits

                Nothing ->
                    True

        foodPortions : List Quantity
        foodPortions =
            case maybeFood of
                Just food ->
                    List.filterMap identity
                        [ Maybe.map2 Quantity food.defaultQuantity food.defaultUnit
                        , List.head food.servings
                            |> Maybe.map (\serving -> Quantity "1" serving.unit)
                        ]

                Nothing ->
                    []

        offered : List Quantity
        offered =
            case List.filter isAllowed history of
                [] ->
                    foodPortions

                used ->
                    used
    in
    offered
        |> ListExtra.uniqueBy Nutrition.displayQuantityText
        |> List.take 2


clearSubmitFailure : SubmitState -> SubmitState
clearSubmitFailure submitState =
    case submitState of
        SubmitFailed _ ->
            SubmitIdle

        _ ->
            submitState


createProductLogRequest :
    LocalDate
    -> Maybe String
    -> String
    -> Model
    -> Result ValidationError CreateLogRequest
createProductLogRequest logDate deviceTimezone productId model =
    if Text.isBlank model.amount then
        Err AmountRequired

    else
        Ok
            { logDate = logDate
            , deviceTimezone = deviceTimezone
            , mealSlot = model.mealSlot
            , item = { itemType = Product, id = productId }
            , quantity = Quantity model.amount model.unit
            , notes = Text.blankToMaybe model.notes
            }


createUpdateLogRequest : FoodLog -> Model -> Result ValidationError UpdateLogRequest
createUpdateLogRequest log model =
    if Text.isBlank model.amount then
        Err AmountRequired

    else
        Ok
            { mealSlot = model.mealSlot
            , quantity = Quantity model.amount model.unit
            , notes = Text.blankToMaybe model.notes
            , expectedUpdatedAt = log.updatedAt
            }


submitFailureMessage : Language -> SubmitFailure -> String
submitFailureMessage language failure =
    case failure of
        AmountRequiredMessage ->
            I18n.t language TidFoodLogAmountRequired

        RequestFailed error ->
            Client.displayError language error


setSubmitState : SubmitState -> Model -> Model
setSubmitState submitState model =
    { model | submitState = submitState }



-- VIEW


{-| The form controls as a flat list, so a page can place them inside its own
panel section instead of a standalone card.
-}
fields :
    Env
    -> Maybe ProductDetail
    -> List UnitItem
    -> List Quantity
    -> Model
    -> List (Element Msg)
fields env food units history model =
    (case model.submitState of
        SubmitFailed failure ->
            [ Feedback.errorBanner env.theme (submitFailureMessage env.language failure) ]

        SubmitIdle ->
            []

        SubmitSubmitting ->
            []
    )
        ++ [ mealSlotDropdown env model
           , View.QuantityInput.dropdown env
                { amountLabel = I18n.t env.language TidNutrientTableAmount
                , amount = model.amount
                , onAmountChange = AmountChanged
                , unitLabel = I18n.t env.language TidNutrientTableUnit
                , unit = model.unit
                , units = sourceForFood food units
                , onUnitChange = UnitChanged
                , unitOpen = model.openDropdown == UnitDropdownOpen
                , onUnitToggle = ToggleUnitDropdown
                , quickAmounts = quickAmounts food history
                , onQuickAmount = QuickAmountPicked
                }
           , UiInput.input env.theme
                { label = I18n.t env.language TidFoodLogNotes
                , value = model.notes
                , onChange = NotesChanged
                }
           ]


{-| Mirrors `fields`.
-}
fieldSkeletons : Theme -> List (Element msg)
fieldSkeletons theme =
    [ Skeleton.selectField theme { labelWidth = Element.px 80 }
    , View.QuantityInput.dropdownSkeleton theme
    , Skeleton.field theme { labelWidth = Element.px 80 }
    ]


mealSlotDropdown : Env -> Model -> Element Msg
mealSlotDropdown env model =
    UiInput.selectDropdown env.device
        env.theme
        env.language
        { label = I18n.t env.language TidTitleMeal
        , selected = model.mealSlot
        , options =
            [ ( Nothing, I18n.t env.language TidFoodEditorMealNone )
            , ( Just Breakfast, MealSlot.label env.language Breakfast )
            , ( Just Lunch, MealSlot.label env.language Lunch )
            , ( Just Dinner, MealSlot.label env.language Dinner )
            , ( Just Snack, MealSlot.label env.language Snack )
            , ( Just LateNightSnack, MealSlot.label env.language LateNightSnack )
            ]
        , onChange = MealSlotChanged
        , isOpen = model.openDropdown == MealSlotDropdownOpen
        , onToggle = ToggleMealSlotDropdown
        }
