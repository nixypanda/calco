module Page.Meal.Show exposing (modalView, view)

import Action exposing (Action(..))
import Core.ComponentView exposing (ComponentView)
import Core.FormEvent as FormEvent exposing (FormEvent)
import Core.FormView exposing (FormView)
import Core.MealEvent as MealEvent exposing (MealEvent)
import Core.MealView exposing (MealView)
import Core.Status as Status
import Data.Route as Route
import Element exposing (Element)
import Element.Font as Font
import I18n
import Lib.Text as Text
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
import View.DeleteModal as DeleteModal
import View.Nutrients as Nutrients
import View.Problem as Problem
import View.QuantityInput as QuantityInput


view : Env -> Maybe String -> MealView -> Element (Action MealEvent)
view env menu page =
    UiPage.pageContainer
        (headerView env
            :: (case page.status of
                    Status.Ready ->
                        [ nameCard env page, loadedView env menu page ]

                    Status.Failed problem ->
                        [ Problem.retry env problem ]

                    Status.Loading ->
                        [ Skeleton.busy
                            { label = I18n.t env.language TidCommonLoading }
                            [ skeletonView env ]
                        ]
               )
        )


modalView : Env -> MealView -> Maybe (Element (Action MealEvent))
modalView env page =
    if page.confirmingDelete || page.deleting then
        Just
            (DeleteModal.confirmModalView env
                { title = I18n.t env.language TidMealDeleteConfirmTitle
                , description = I18n.t env.language TidMealDeleteConfirmDescription
                , confirmLabel = I18n.t env.language TidCustomFoodConfirmDelete
                , pendingLabel = I18n.t env.language TidCustomFoodDeleting
                , onCancel = Send MealEvent.CancelDelete
                , onConfirm = Send MealEvent.ConfirmDelete
                }
                { pending = page.deleting, error = Nothing }
            )

    else
        Nothing


headerView : Env -> Element (Action MealEvent)
headerView env =
    UiPage.titledHeader env
        { back = Just { title = I18n.t env.language TidNavBack, onPress = Open Route.MealList }
        , title = I18n.t env.language TidTitleMeal
        , actions = []
        }


nameCard : Env -> MealView -> Element msg
nameCard env page =
    Surface.section env.theme
        { header =
            Just
                (UiPage.pageHeader env.theme
                    { leading =
                        Maybe.map (.dominant >> Nutrients.macroDot env) page.recipe
                    , title = Typography.truncatedHeader env.theme page.name
                    , subtitle = Nothing
                    , actions = []
                    }
                )
        , body =
            case page.notes of
                Just notes ->
                    [ Typography.mutedParagraph env.theme notes ]

                Nothing ->
                    []
        , footer = Nothing
        }


loadedView : Env -> Maybe String -> MealView -> Element (Action MealEvent)
loadedView env menu page =
    UiCommon.stableColumn [ Element.width Element.fill, Element.spacing DesignTokens.space16 ]
        [ Feedback.maybeErrorBanner env.theme page.deleteError
        , Surface.section env.theme
            { header =
                Just (Typography.subsectionTitle env.theme (I18n.t env.language TidMealComponents))
            , body =
                List.intersperse (Surface.hairline env.theme)
                    (List.map (componentView env) page.components)
            , footer = Nothing
            }
        , nutritionView env menu page
        , bottomActionsView env
        ]


componentView : Env -> ComponentView -> Element msg
componentView env component =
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
            (if component.kcal == Nothing then
                Element.none

             else
                Nutrients.macroDot env component.dominant
            )
        , Element.column
            [ Element.width Element.fill
            , Element.spacing DesignTokens.space4
            , Element.alignTop
            , UiCommon.minWidthZero
            ]
            [ componentName env.theme component.name
            , Element.el [ Font.color env.theme.muted ]
                (Element.text (Text.dotSeparated [ Just component.quantity, component.kcal ]))
            ]
        ]


{-| Empty until the food it names has loaded.
-}
componentName : Theme -> String -> Element msg
componentName theme name =
    if name == "" then
        Skeleton.bar theme

    else
        Element.paragraph
            [ Typography.body, Font.color theme.text, UiCommon.uiClass "ui-text-wrap" ]
            [ Element.text name ]


nutritionView : Env -> Maybe String -> MealView -> Element (Action MealEvent)
nutritionView env menu page =
    Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space16 ]
        [ page.form
            |> Maybe.map (Element.map (Action.map MealEvent.Form) << portionView env menu)
            |> Maybe.withDefault Element.none
        , Nutrients.preview env page
        ]


portionView : Env -> Maybe String -> FormView -> Element (Action FormEvent)
portionView env menu form =
    Surface.formSection env.theme
        (I18n.t env.language TidFoodShowPortion)
        [ QuantityInput.dropdown env
            { amountLabel = I18n.t env.language TidNutrientTableAmount
            , amount = form.amount
            , onAmountChange = Send << FormEvent.Amount
            , unitLabel = I18n.t env.language TidNutrientTableUnit
            , unit = form.unit
            , units = form.units
            , onUnitChange = Choose << FormEvent.Unit
            , unitOpen = Action.isOpen "unit" menu
            , onUnitToggle = ToggleMenu "unit"
            , quickAmounts = []
            , onQuickAmount = Send << FormEvent.Quantity
            }
        ]


bottomActionsView : Env -> Element (Action MealEvent)
bottomActionsView env =
    Button.bottomActionButtons env.device
        env.theme
        [ { label = I18n.t env.language TidTitleEditMeal
          , onPress = Send MealEvent.Edit
          , tone = Button.Primary
          }
        , { label = I18n.t env.language TidMealDelete
          , onPress = Send MealEvent.Delete
          , tone = Button.Destructive
          }
        ]


{-| The page body below `UiPage.pageContainer`. `Page.bootstrapView` calls the
same function, so the date-gate and page-local loading frames cannot drift.

The name card has no body, mirroring the loaded page when the meal has no notes.
A meal with notes grows the body by paragraph lines, which pushes the components
section down; notes are variable content, so the components section top is only
asserted for a no-notes seed.

-}
skeletonView : Env -> Element msg
skeletonView env =
    Element.column
        [ Element.width Element.fill
        , Element.spacing DesignTokens.space16
        ]
        [ Surface.section env.theme
            { header = Just (headerSkeleton env.theme)
            , body = []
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
            [ Element.width Element.fill, Element.spacing DesignTokens.space16 ]
            [ Surface.formSection env.theme
                (I18n.t env.language TidFoodShowPortion)
                [ QuantityInput.dropdownSkeleton env.theme ]
            , Nutrients.skeletonCard env
            ]
        , Skeleton.bottomActions env.theme { count = 2 }
        ]


{-| Mirrors `nameCard`: a 4x24 macro dot and a 23px title line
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
