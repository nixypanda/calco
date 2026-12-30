module Page.Meal.Editor exposing (view)

import Action exposing (Action(..))
import Core.MealEditorEvent as MealEditorEvent exposing (MealEditorEvent)
import Core.MealEditorRowView exposing (MealEditorRowView)
import Core.MealEditorView exposing (MealEditorView)
import Core.Status as Status
import Data.Route as Route exposing (Route)
import Element exposing (Element)
import I18n
import Translations.Ids exposing (TranslationId(..))
import Ui.Button as Button
import Ui.Common as UiCommon
import Ui.DesignTokens as DesignTokens
import Ui.Env exposing (Env)
import Ui.Feedback as Feedback
import Ui.Icon as Icon
import Ui.Input as UiInput
import Ui.Page as UiPage
import Ui.Skeleton as Skeleton
import Ui.Surface as Surface
import Ui.Theme exposing (Theme)
import Ui.Typography as Typography
import View.EditConflict as EditConflict
import View.Nutrients as Nutrients
import View.Problem as Problem
import View.QuantityInput as QuantityInput
import View.Search as SearchView


view : Env -> Maybe String -> MealEditorView -> Element (Action MealEditorEvent)
view env menu page =
    UiPage.pageContainer
        (headerView env page
            :: (case page.status of
                    Status.Loading ->
                        [ Skeleton.busy
                            { label = I18n.t env.language TidCommonLoading }
                            [ skeletonView env ]
                        ]

                    Status.Failed problem ->
                        [ Problem.retry env problem ]

                    Status.Ready ->
                        formView env menu page
               )
        )


headerView : Env -> MealEditorView -> Element (Action event)
headerView env page =
    UiPage.titledHeader env
        { back = Just { title = I18n.t env.language TidNavBack, onPress = Open (backRoute page) }
        , title =
            I18n.t env.language
                (case page.id of
                    Nothing ->
                        TidTitleCreateMeal

                    Just _ ->
                        TidTitleEditMeal
                )
        , actions = []
        }


backRoute : MealEditorView -> Route
backRoute page =
    case page.id of
        Just id ->
            Route.MealShow id

        Nothing ->
            Route.MealList


formView : Env -> Maybe String -> MealEditorView -> List (Element (Action MealEditorEvent))
formView env menu page =
    [ Feedback.maybeErrorBanner env.theme page.error
    , fieldsView env menu page
    ]
        ++ (case page.id of
                Nothing ->
                    [ Button.textButton env.device
                        env.theme
                        (submitButton env page { label = TidTitleCreateMeal })
                    ]

                Just _ ->
                    [ Element.column
                        [ Element.width Element.fill, Element.spacing DesignTokens.space12 ]
                        [ Nutrients.preview env page ]
                    , EditConflict.reloadButton env page.conflict (Send MealEditorEvent.Reload)
                    , Button.textButtonWithAttributes env.device
                        env.theme
                        [ UiCommon.testId "action-primary" ]
                        (submitButton env page { label = TidMealUpdate })
                    ]
           )


submitButton :
    Env
    -> MealEditorView
    -> { label : TranslationId }
    -> Button.ButtonConfig (Action MealEditorEvent)
submitButton env page { label } =
    { tone = Button.Primary
    , width = Button.FullWidth
    , label = I18n.t env.language label
    , onPress = Send MealEditorEvent.Submit
    , submitState = Just (Button.submittingOrIdle page.busy)
    , submittingLabel = Just (I18n.t env.language TidCommonSaving)
    , trailing = Nothing
    }


fieldsView : Env -> Maybe String -> MealEditorView -> Element (Action MealEditorEvent)
fieldsView env menu page =
    Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space16 ]
        [ Surface.formSection env.theme
            (I18n.t env.language TidFoodEditorBasicInfo)
            [ UiInput.input env.theme
                { label = I18n.t env.language TidFoodEditorName
                , value = page.name
                , onChange = Send << MealEditorEvent.Name
                }
            , UiInput.input env.theme
                { label = I18n.t env.language TidMealNotes
                , value = page.notes
                , onChange = Send << MealEditorEvent.Notes
                }
            ]
        , Surface.formSection env.theme
            (I18n.t env.language TidMealTotal)
            [ UiInput.numericInput env.theme
                { label = I18n.t env.language TidMealTotalQuantity
                , value = page.totalAmount
                , onChange = Send << MealEditorEvent.TotalAmount
                }
            , UiInput.selectDropdown env.device
                env.theme
                env.language
                { label = I18n.t env.language TidMealTotalUnit
                , selected = page.totalUnit
                , options = QuantityInput.unitOptions page.totalUnits
                , onChange = Choose << MealEditorEvent.TotalUnit
                , isOpen = Action.isOpen "total-unit" menu
                , onToggle = ToggleMenu "total-unit"
                }
            ]
        , Surface.section env.theme
            { header =
                Just (Typography.subsectionTitle env.theme (I18n.t env.language TidMealComponents))
            , body =
                List.intersperse (Surface.hairline env.theme)
                    (List.map (componentRowView env menu) page.rows)
            , footer =
                Just
                    (Button.textButton env.device
                        env.theme
                        { tone = Button.Ghost
                        , width = Button.FullWidth
                        , label = I18n.t env.language TidMealAddComponent
                        , onPress = Send MealEditorEvent.AddRow
                        , submitState = Nothing
                        , submittingLabel = Nothing
                        , trailing = Nothing
                        }
                    )
            }
        ]


componentRowView :
    Env
    -> Maybe String
    -> MealEditorRowView
    -> Element (Action MealEditorEvent)
componentRowView env menu row =
    let
        completionsId : String
        completionsId =
            "meal-component-completions-" ++ String.fromInt row.key

        unitMenu : String
        unitMenu =
            "unit-" ++ String.fromInt row.key

        searchText : String
        searchText =
            Maybe.withDefault row.query row.picked
    in
    Element.column
        [ Element.width Element.fill
        , Element.spacing DesignTokens.space12
        , UiCommon.testId "component-row"
        ]
        [ Element.map (withRowHighlight completionsId)
            (SearchView.searchInput env
                { id = completionsId
                , onChange = \query -> MealEditorEvent.Query { key = row.key, query = query }
                , text = searchText
                , label = UiInput.LabelAbove (I18n.t env.language TidMealSearchProduct)
                , completions = row.completions
                , highlighted = rowHighlight completionsId menu
                , onComplete =
                    \completion ->
                        MealEditorEvent.Complete { key = row.key, completion = completion }
                }
            )
        , resultsView env row
        , Element.row [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
            [ UiInput.numericInput env.theme
                { label = I18n.t env.language TidMealQty
                , value = row.amount
                , onChange =
                    \amount ->
                        Send
                            (MealEditorEvent.Amount
                                { key = row.key, amount = amount }
                            )
                }
            , UiInput.selectDropdown env.device
                env.theme
                env.language
                { label = I18n.t env.language TidNutrientTableUnit
                , selected = row.unit
                , options = QuantityInput.unitOptions row.units
                , onChange = \unit -> Choose (MealEditorEvent.Unit { key = row.key, unit = unit })
                , isOpen = Action.isOpen unitMenu menu
                , onToggle = ToggleMenu unitMenu
                }
            , Element.el [ Element.alignBottom ]
                (Button.iconButton env.device
                    env.theme
                    { icon = Icon.Close
                    , title = I18n.t env.language TidFoodEditorRemove
                    , onPress = Just (Send (MealEditorEvent.RemoveRow row.key))
                    , tone = Button.Destructive
                    }
                )
            ]
        ]


{-| Every row has its own search field, so the pane's one highlight names its row.
-}
withRowHighlight : String -> Action event -> Action event
withRowHighlight rowId action =
    case action of
        Highlight (Just suggestion) ->
            Highlight (Just (rowId ++ ":" ++ suggestion))

        _ ->
            action


rowHighlight : String -> Maybe String -> Maybe String
rowHighlight rowId menu =
    menu
        |> Maybe.andThen
            (\id ->
                if String.startsWith (rowId ++ ":") id then
                    Just (String.dropLeft (String.length rowId + 1) id)

                else
                    Nothing
            )


resultsView : Env -> MealEditorRowView -> Element (Action MealEditorEvent)
resultsView env row =
    case ( row.message, row.results ) of
        ( Just message, _ ) ->
            if row.searching then
                Feedback.loading env.theme message

            else if row.failed then
                Feedback.errorBanner env.theme message

            else
                Typography.mutedParagraph env.theme message

        ( Nothing, [] ) ->
            Element.none

        ( Nothing, results ) ->
            Element.column [ Element.width Element.fill, Element.spacing 0 ]
                (List.map
                    (\item ->
                        SearchView.resultRow env
                            { query = row.query
                            , item = item
                            , onSelect =
                                Send (MealEditorEvent.Pick { key = row.key, id = item.id })
                            }
                    )
                    results
                )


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
        [ fieldsSkeleton env
        , Element.column
            [ Element.width Element.fill, Element.spacing DesignTokens.space12 ]
            [ Nutrients.skeletonCard env ]
        , Skeleton.buttonWithAttributes env.theme [ UiCommon.testId "action-primary" ]
        ]


fieldsSkeleton : Env -> Element msg
fieldsSkeleton env =
    Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space16 ]
        [ Surface.formSection env.theme
            (I18n.t env.language TidFoodEditorBasicInfo)
            [ Skeleton.field env.theme { labelWidth = Element.px 80 }
            , Skeleton.field env.theme { labelWidth = Element.px 80 }
            ]
        , Surface.formSection env.theme
            (I18n.t env.language TidMealTotal)
            [ Skeleton.field env.theme { labelWidth = Element.px 80 }
            , Skeleton.selectField env.theme { labelWidth = Element.px 80 }
            ]
        , Surface.section env.theme
            { header =
                Just
                    (Typography.subsectionTitle env.theme
                        (I18n.t env.language TidMealComponents)
                    )
            , body =
                List.intersperse (Surface.hairline env.theme)
                    (List.repeat 2 (componentRowSkeleton env.theme))
            , footer = Just (Skeleton.button env.theme)
            }
        ]


{-| Mirrors `componentRowView`: the search field, then the quantity/unit/remove
row. Search results are not reserved because they are absent until the user
types.
-}
componentRowSkeleton : Theme -> Element msg
componentRowSkeleton theme =
    Element.column
        [ Element.width Element.fill
        , Element.spacing DesignTokens.space12
        , UiCommon.testId "component-row"
        , UiCommon.skeletonRegion
        ]
        [ Skeleton.searchField theme
        , Element.row
            [ Element.width Element.fill
            , Element.spacing DesignTokens.space8
            ]
            [ Skeleton.field theme { labelWidth = Element.px 80 }
            , Skeleton.selectField theme { labelWidth = Element.px 80 }
            , Element.el [ Element.alignBottom ] (Skeleton.icon theme)
            ]
        ]
