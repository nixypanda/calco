module Component.FoodLogForm exposing (fieldSkeletons, fields, mealSlotDropdown)

import Action exposing (Action(..))
import Core.Choice exposing (Choice)
import Core.FormEvent as FormEvent exposing (FormEvent)
import Core.FormView exposing (FormView)
import Core.MealSlot exposing (MealSlot(..))
import Element exposing (Element)
import I18n
import Translations.Ids exposing (TranslationId(..))
import Ui.Env exposing (Env)
import Ui.Feedback as Feedback
import Ui.Input as UiInput
import Ui.Skeleton as Skeleton
import Ui.Theme exposing (Theme)
import View.QuantityInput


{-| The form controls as a flat list, so a page can place them inside its own
panel section instead of a standalone card.
-}
fields : Env -> Maybe String -> FormView -> List (Element (Action FormEvent))
fields env menu form =
    [ Feedback.maybeErrorBanner env.theme form.error
    , mealSlotDropdown env
        { menu = menu
        , slot = form.slot
        , slots = form.slots
        , onChange = FormEvent.Slot
        }
    , View.QuantityInput.dropdown env
        { amountLabel = I18n.t env.language TidNutrientTableAmount
        , amount = form.amount
        , onAmountChange = Send << FormEvent.Amount
        , unitLabel = I18n.t env.language TidNutrientTableUnit
        , unit = form.unit
        , units = form.units
        , onUnitChange = Choose << FormEvent.Unit
        , unitOpen = Action.isOpen "unit" menu
        , onUnitToggle = ToggleMenu "unit"
        , quickAmounts = form.quick
        , onQuickAmount = Send << FormEvent.Quantity
        }
    , UiInput.input env.theme
        { label = I18n.t env.language TidFoodLogNotes
        , value = form.notes
        , onChange = Send << FormEvent.Notes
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


{-| `slots` are the core's labels, in `MealSlot` order.
-}
mealSlotDropdown :
    Env
    ->
        { menu : Maybe String
        , slot : Maybe MealSlot
        , slots : List Choice
        , onChange : Maybe MealSlot -> event
        }
    -> Element (Action event)
mealSlotDropdown env config =
    UiInput.selectDropdown env.device
        env.theme
        env.language
        { label = I18n.t env.language TidTitleMeal
        , selected = config.slot
        , options =
            ( Nothing, I18n.t env.language TidFoodEditorMealNone )
                :: List.map2 (\slot choice -> ( Just slot, choice.label ))
                    [ Breakfast, Lunch, Dinner, Snack, LateNightSnack ]
                    config.slots
        , onChange = Choose << config.onChange
        , isOpen = Action.isOpen "slot" config.menu
        , onToggle = ToggleMenu "slot"
        }
