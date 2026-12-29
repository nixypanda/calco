module Page.FoodEditor exposing (view)

import Action exposing (Action(..))
import Component.FoodLogForm as FoodLogForm
import Core.Choice exposing (Choice)
import Core.FoodEditorEvent as FoodEditorEvent exposing (FoodEditorEvent)
import Core.FoodEditorRowView exposing (FoodEditorRowView)
import Core.FoodEditorView exposing (FoodEditorView)
import Core.LogView exposing (LogView)
import Core.Status as Status
import Core.UnitView exposing (UnitView)
import Data.Route as Route exposing (Route)
import Element exposing (Element)
import I18n
import Translations.Ids exposing (TranslationId(..))
import Translations.Util exposing (Language)
import Ui.Button as Button
import Ui.Chip as Chip
import Ui.Common as UiCommon
import Ui.DesignTokens as DesignTokens
import Ui.Env exposing (Env)
import Ui.Feedback as Feedback
import Ui.Icon as Icon exposing (Icon)
import Ui.Input as UiInput
import Ui.Page as UiPage
import Ui.Skeleton as Skeleton
import Ui.Surface as Surface
import Ui.Theme exposing (Theme)
import Ui.Typography as Typography
import View.EditConflict as EditConflict
import View.Problem as Problem
import View.QuantityInput as QuantityInput


type NutrientBasis
    = Per100Grams
    | PerLoggedPortion


{-| Creating or editing a food, or logging one by hand: which one is in the path.
-}
view : Env -> Maybe String -> Route -> FoodEditorView -> Element (Action FoodEditorEvent)
view env menu route page =
    UiPage.pageContainer
        (case page.log of
            Just log ->
                logView env menu page log

            Nothing ->
                case route of
                    Route.CustomFoodEdit id ->
                        editView env menu id page

                    _ ->
                        createView env menu page
        )


createView :
    Env
    -> Maybe String
    -> FoodEditorView
    -> List (Element (Action FoodEditorEvent))
createView env menu page =
    [ headerView env { title = TidTitleCreateFood, back = Route.CustomFoodList }
    , catalogProblemView env page
    , UiCommon.stableColumn
        [ Element.width Element.fill, Element.spacing DesignTokens.space16 ]
        [ Feedback.maybeErrorBanner env.theme page.error
        , basicInfoCard env True page
        , nutrientsCard env menu Per100Grams page
        ]
    , Button.textButton env.device
        env.theme
        { tone = Button.Primary
        , width = Button.FullWidth
        , label = I18n.t env.language TidTitleCreateFood
        , onPress = Send FoodEditorEvent.Submit
        , submitState = Just (Button.submittingOrIdle page.busy)
        , submittingLabel = Just (I18n.t env.language TidCommonCreating)
        , trailing = Nothing
        }
    ]


editView :
    Env
    -> Maybe String
    -> String
    -> FoodEditorView
    -> List (Element (Action FoodEditorEvent))
editView env menu id page =
    [ headerView env { title = TidTitleEditFood, back = Route.CustomFoodShow id }
    , case page.status of
        Status.Loading ->
            Skeleton.busy
                { label = I18n.t env.language TidCommonLoading }
                [ skeletonView env ]

        Status.Failed problem ->
            Problem.retry env problem

        Status.Ready ->
            Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space16 ]
                [ UiCommon.stableColumn
                    [ Element.width Element.fill, Element.spacing DesignTokens.space16 ]
                    [ Feedback.maybeErrorBanner env.theme page.error
                    , basicInfoCard env True page
                    , nutrientsCard env menu Per100Grams page
                    , servingsCard env menu page
                    , defaultPortionCard env menu page
                    ]
                , EditConflict.reloadButton env page.conflict (Send FoodEditorEvent.Reload)
                , Button.textButtonWithAttributes env.device
                    env.theme
                    [ UiCommon.testId "action-primary" ]
                    { tone = Button.Primary
                    , width = Button.FullWidth
                    , label = I18n.t env.language TidCustomFoodSave
                    , onPress = Send FoodEditorEvent.Submit
                    , submitState = Just (Button.submittingOrIdle page.busy)
                    , submittingLabel = Just (I18n.t env.language TidCommonSaving)
                    , trailing = Nothing
                    }
                ]
    ]


logView :
    Env
    -> Maybe String
    -> FoodEditorView
    -> LogView
    -> List (Element (Action FoodEditorEvent))
logView env menu page log =
    [ UiPage.titledHeaderLink env
        { backHref = Route.routeToPath (Route.FoodSearch Nothing Nothing)
        , backTitle = I18n.t env.language TidNavBack
        , title = I18n.t env.language TidTitleManualFoodLog
        , actions = []
        }
    , catalogProblemView env page
    , Feedback.maybeErrorBanner env.theme page.error
    , Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space12 ]
        (if page.foodLocked then
            [ Surface.formSection env.theme
                (I18n.t env.language TidFoodEditorBasicInfo)
                [ Typography.wrappedListItemTitle env.theme page.name ]
            , loggedPortionCard env menu page log
            , logDetailsCard env menu log
            ]

         else
            [ basicInfoCard env log.keepFood page
            , loggedPortionCard env menu page log
            , nutrientsCard env menu PerLoggedPortion page
            , logDetailsCard env menu log
            , saveToFoodsCard env page.barcode log
            ]
                ++ (if log.keepFood then
                        [ servingsCard env menu page ]

                    else
                        []
                   )
        )
    , Button.textButton env.device
        env.theme
        { tone = Button.Primary
        , width = Button.FullWidth
        , label =
            I18n.t env.language
                (if page.foodLocked && page.error /= Nothing then
                    TidFoodLogRetryLogging

                 else
                    TidTitleLogFood
                )
        , onPress = Send FoodEditorEvent.Submit
        , submitState = Just (Button.submittingOrIdle page.busy)
        , submittingLabel = Just (I18n.t env.language TidFoodShowLogging)
        , trailing = Nothing
        }
    ]


headerView : Env -> { title : TranslationId, back : Route } -> Element (Action event)
headerView env { title, back } =
    UiPage.titledHeader env
        { back = Just { title = I18n.t env.language TidNavBack, onPress = Open back }
        , title = I18n.t env.language title
        , actions = []
        }


catalogProblemView : Env -> FoodEditorView -> Element (Action event)
catalogProblemView env page =
    page.catalogProblem
        |> Maybe.map (Problem.retry env)
        |> Maybe.withDefault Element.none


basicInfoCard : Env -> Bool -> FoodEditorView -> Element (Action FoodEditorEvent)
basicInfoCard env showCategories page =
    Surface.formSection env.theme
        (I18n.t env.language TidFoodEditorBasicInfo)
        [ UiInput.input env.theme
            { label = I18n.t env.language TidFoodEditorName
            , value = page.name
            , onChange = Send << FoodEditorEvent.Name
            }
        , UiInput.input env.theme
            { label = I18n.t env.language TidFoodEditorBrand
            , value = page.brand
            , onChange = Send << FoodEditorEvent.Brand
            }
        , if showCategories then
            categoryInputView env page

          else
            Element.none
        ]


loggedPortionCard :
    Env
    -> Maybe String
    -> FoodEditorView
    -> LogView
    -> Element (Action FoodEditorEvent)
loggedPortionCard env menu page log =
    Surface.formSection env.theme
        (I18n.t env.language TidFoodEditorLoggedPortion)
        [ Typography.mutedParagraph env.theme (I18n.t env.language TidFoodEditorLoggedPortionHint)
        , UiInput.numericInput env.theme
            { label = I18n.t env.language TidNutrientTableAmount
            , value = log.amount
            , onChange = Send << FoodEditorEvent.LogAmount
            }
        , UiInput.selectDropdown env.device
            env.theme
            env.language
            { label = I18n.t env.language TidFoodEditorPortionUnit
            , selected = log.unit
            , options = List.map (\unit -> ( unit.code, unit.name )) page.units
            , onChange = Choose << FoodEditorEvent.LogUnit
            , isOpen = Action.isOpen "log-unit" menu
            , onToggle = ToggleMenu "log-unit"
            }
        ]


logDetailsCard : Env -> Maybe String -> LogView -> Element (Action FoodEditorEvent)
logDetailsCard env menu log =
    Surface.formSection env.theme
        (I18n.t env.language TidFoodEditorLogDetails)
        [ UiInput.input env.theme
            { label = I18n.t env.language TidFoodEditorDateLabel
            , value = log.date
            , onChange = Send << FoodEditorEvent.LogDate
            }
        , FoodLogForm.mealSlotDropdown env
            { menu = menu
            , slot = log.slot
            , slots = log.slots
            , onChange = FoodEditorEvent.LogSlot
            }
        , UiInput.input env.theme
            { label = I18n.t env.language TidFoodEditorNotes
            , value = log.notes
            , onChange = Send << FoodEditorEvent.LogNotes
            }
        ]


saveToFoodsCard : Env -> Maybe String -> LogView -> Element (Action FoodEditorEvent)
saveToFoodsCard env barcode log =
    Surface.section env.theme
        { header =
            Just
                (Surface.sectionHeader
                    { title =
                        Typography.sectionTitle env.theme
                            (I18n.t env.language TidFoodEditorSaveToFoods)
                    , description =
                        Just
                            (Typography.mutedParagraph env.theme
                                (I18n.t env.language TidFoodEditorSaveToFoodsDescription)
                            )
                    , trailing =
                        Just
                            (UiInput.toggleSwitch env.theme
                                { label = I18n.t env.language TidFoodEditorSaveToFoods
                                , isActive = log.keepFood
                                , onToggle = Send (FoodEditorEvent.KeepFood (not log.keepFood))
                                }
                            )
                    }
                )
        , body =
            (case barcode of
                Just code ->
                    [ Typography.mutedParagraph env.theme
                        (I18n.t env.language (TidFoodEditorKeepsBarcode code))
                    ]

                Nothing ->
                    []
            )
                ++ (if log.keepFood then
                        [ UiInput.numericInput env.theme
                            { label = I18n.t env.language TidFoodEditorPortionWeightLabel
                            , value = log.portionWeight
                            , onChange = Send << FoodEditorEvent.PortionWeight
                            }
                        ]

                    else
                        []
                   )
        , footer = Nothing
        }


defaultPortionCard : Env -> Maybe String -> FoodEditorView -> Element (Action FoodEditorEvent)
defaultPortionCard env menu page =
    Surface.formSection env.theme
        (I18n.t env.language TidFoodEditorDefaultPortion)
        [ defaultPortionFields env menu page
        , Typography.mutedCaptionParagraph env.theme
            (if page.defaultUnit == "" then
                if List.isEmpty page.servings then
                    I18n.t env.language TidFoodEditorDefaultPortionHint100g

                else
                    I18n.t env.language TidFoodEditorDefaultPortionHintServing

             else if page.defaultUnit == "g" then
                I18n.t env.language TidFoodEditorDefaultPortionHintGrams

             else
                I18n.t env.language TidFoodEditorDefaultPortionHintCount
            )
        ]


defaultPortionFields : Env -> Maybe String -> FoodEditorView -> Element (Action FoodEditorEvent)
defaultPortionFields env menu page =
    let
        unitSelector : Element (Action FoodEditorEvent)
        unitSelector =
            UiInput.selectDropdown env.device
                env.theme
                env.language
                { label = I18n.t env.language TidFoodEditorDefaultUnit
                , selected = page.defaultUnit
                , options = List.map (\choice -> ( choice.code, choice.label )) page.defaultUnits
                , onChange = Choose << FoodEditorEvent.DefaultUnit
                , isOpen = Action.isOpen "default-unit" menu
                , onToggle = ToggleMenu "default-unit"
                }

        quantityInput : Element (Action FoodEditorEvent)
        quantityInput =
            if String.isEmpty page.defaultUnit then
                Element.none

            else
                UiInput.numericInput env.theme
                    { label = I18n.t env.language TidFoodEditorDefaultQuantity
                    , value = page.defaultQuantity
                    , onChange = Send << FoodEditorEvent.DefaultQuantity
                    }

        attributes : List (Element.Attribute (Action FoodEditorEvent))
        attributes =
            [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
    in
    if UiCommon.isSmall env.device then
        Element.column attributes [ unitSelector, quantityInput ]

    else
        Element.row attributes [ unitSelector, quantityInput ]


nutrientsCard :
    Env
    -> Maybe String
    -> NutrientBasis
    -> FoodEditorView
    -> Element (Action FoodEditorEvent)
nutrientsCard env menu basis page =
    Surface.section env.theme
        { header =
            Just
                (Element.column
                    [ Element.width Element.fill
                    , UiCommon.minWidthZero
                    , Element.spacing DesignTokens.space8
                    ]
                    [ Typography.subsectionTitle env.theme
                        (case basis of
                            Per100Grams ->
                                I18n.t env.language TidFoodEditorNutrientsTitle

                            PerLoggedPortion ->
                                I18n.t env.language TidFoodEditorPortionNutrition
                        )
                    , nutrientHint env basis
                    ]
                )
        , body =
            [ Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
                (page.nutrients
                    |> List.indexedMap Tuple.pair
                    |> List.map
                        (\( index, row ) ->
                            nutrientRowView env menu basis page.nutrientChoices index row
                        )
                )
            ]
        , footer =
            Just
                (Button.textButton env.device
                    env.theme
                    { tone = Button.Ghost
                    , width = Button.FullWidth
                    , label = I18n.t env.language TidFoodEditorAddNutrient
                    , onPress = Send FoodEditorEvent.AddNutrient
                    , submitState = Nothing
                    , submittingLabel = Nothing
                    , trailing = Nothing
                    }
                )
        }


servingsCard : Env -> Maybe String -> FoodEditorView -> Element (Action FoodEditorEvent)
servingsCard env menu page =
    Surface.section env.theme
        { header =
            Just (Typography.subsectionTitle env.theme (I18n.t env.language TidFoodEditorServings))
        , body =
            [ Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space12 ]
                (if List.isEmpty page.servings then
                    [ Typography.mutedParagraph env.theme
                        (I18n.t env.language TidFoodEditorServingsEmpty)
                    ]

                 else
                    List.indexedMap (servingRowView env menu page.units) page.servings
                )
            ]
        , footer =
            Just
                (Button.textButton env.device
                    env.theme
                    { tone = Button.Ghost
                    , width = Button.FullWidth
                    , label = I18n.t env.language TidFoodEditorAddServing
                    , onPress = Send FoodEditorEvent.AddServing
                    , submitState = Nothing
                    , submittingLabel = Nothing
                    , trailing = Nothing
                    }
                )
        }


categoryInputView : Env -> FoodEditorView -> Element (Action FoodEditorEvent)
categoryInputView env page =
    Element.column [ Element.width Element.fill ]
        [ Element.column
            [ Element.width Element.fill
            , Element.spacing DesignTokens.space4
            ]
            [ UiInput.fieldLabel env.theme (I18n.t env.language TidFoodEditorCategories)
            , Typography.mutedCaptionParagraph env.theme
                (I18n.t env.language TidFoodEditorCategoriesHint)
            ]
        , Element.row [ Element.width Element.fill ]
            [ Element.el [ Element.width Element.fill ]
                (UiInput.input env.theme
                    { label = ""
                    , value = page.categoryQuery
                    , onChange = Send << FoodEditorEvent.CategoryQuery
                    }
                )
            , Element.el
                [ Element.paddingEach
                    { top = DesignTokens.space4, left = DesignTokens.space4, bottom = 0, right = 0 }
                ]
                (addCategoryButton env page.categoryQuery)
            ]
        , suggestionRowView env page.categorySuggestions
        , chipRowView env page.categories
        ]


addCategoryButton : Env -> String -> Element (Action FoodEditorEvent)
addCategoryButton env query =
    Button.iconButton env.device
        env.theme
        { icon = Icon.Plus
        , title = I18n.t env.language TidFoodEditorAddCategory
        , onPress = Just (Send (FoodEditorEvent.AddCategory query))
        , tone = Button.Primary
        }


chipRowView : Env -> List String -> Element (Action FoodEditorEvent)
chipRowView env tags =
    if List.isEmpty tags then
        Typography.mutedCaptionParagraph env.theme (I18n.t env.language TidFoodEditorNoCategories)

    else
        Element.wrappedRow
            [ Element.width Element.fill
            , Element.paddingXY 0 DesignTokens.space4
            , Element.spacing DesignTokens.space8
            ]
            (List.map (chipView env) tags)


chipView : Env -> String -> Element (Action FoodEditorEvent)
chipView env tag =
    Chip.removableChip env.theme
        env.language
        { label = tag, onRemove = Send (FoodEditorEvent.RemoveCategory tag) }


suggestionRowView : Env -> List Choice -> Element (Action FoodEditorEvent)
suggestionRowView env suggestions =
    if List.isEmpty suggestions then
        Element.none

    else
        UiInput.suggestionList env.theme (List.map (suggestionRow env) suggestions)


suggestionRow : Env -> Choice -> Element (Action FoodEditorEvent)
suggestionRow env suggestion =
    UiInput.optionRow env.theme
        { label = suggestion.code
        , trailing = Just (Typography.mutedCaption env.theme suggestion.label)
        , selected = False
        , onPress = Send (FoodEditorEvent.AddCategory suggestion.code)
        }


nutrientRowView :
    Env
    -> Maybe String
    -> NutrientBasis
    -> List Choice
    -> Int
    -> FoodEditorRowView
    -> Element (Action FoodEditorEvent)
nutrientRowView env menu basis choices index row =
    let
        menuId : String
        menuId =
            "nutrient-" ++ String.fromInt index

        chosen : List ( String, String )
        chosen =
            if String.isEmpty row.key then
                []

            else
                [ ( row.key, row.label ) ]

        selector : Element (Action FoodEditorEvent)
        selector =
            UiInput.selectDropdown env.device
                env.theme
                env.language
                { label = I18n.t env.language TidNutrientTableNutrient
                , selected = row.key
                , options =
                    ( "", I18n.t env.language TidFoodEditorSelectNutrient )
                        :: chosen
                        ++ List.map (\choice -> ( choice.code, choice.label )) choices
                , onChange =
                    \code ->
                        Choose
                            (FoodEditorEvent.NutrientCode
                                { index = index, code = code }
                            )
                , isOpen = Action.isOpen menuId menu
                , onToggle = ToggleMenu menuId
                }

        removeButton : Element (Action FoodEditorEvent)
        removeButton =
            rowActionButton env
                { icon = Icon.Close
                , title = I18n.t env.language TidFoodEditorRemove
                , onPress = Send (FoodEditorEvent.RemoveNutrient index)
                }
    in
    if UiCommon.isSmall env.device then
        Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
            [ selector
            , Element.row [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
                [ amountInputWithUnit env basis index row, removeButton ]
            ]

    else
        Element.row [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
            [ selector, amountInputWithUnit env basis index row, removeButton ]


amountInputWithUnit :
    Env
    -> NutrientBasis
    -> Int
    -> FoodEditorRowView
    -> Element (Action FoodEditorEvent)
amountInputWithUnit env basis index row =
    UiInput.decimalInputWithSuffix env.theme
        { label =
            case basis of
                Per100Grams ->
                    I18n.t env.language TidFoodEditorAmountPer100g

                PerLoggedPortion ->
                    I18n.t env.language TidFoodEditorAmountForPortion
        , text = row.amount
        , suffix = unitGhostText env.language row.unit
        , onChange =
            \amount ->
                Send
                    (FoodEditorEvent.NutrientAmount
                        { index = index, amount = amount }
                    )
        }


{-| Muted unit text shown inside the amount input. Empty units fall back to a
neutral placeholder so the field still communicates that the suffix depends on
the selected nutrient.
-}
unitGhostText : Language -> String -> String
unitGhostText language unit =
    if String.isEmpty (String.trim unit) then
        I18n.t language TidFoodEditorUnitPlaceholder

    else
        unit


servingRowView :
    Env
    -> Maybe String
    -> List UnitView
    -> Int
    -> FoodEditorRowView
    -> Element (Action FoodEditorEvent)
servingRowView env menu units index row =
    let
        menuId : String
        menuId =
            "serving-" ++ String.fromInt index

        selector : Element (Action FoodEditorEvent)
        selector =
            UiInput.selectDropdown env.device
                env.theme
                env.language
                { label = I18n.t env.language TidNutrientTableUnit
                , selected = row.key
                , options = QuantityInput.unitOptions units
                , onChange =
                    \unit ->
                        Choose
                            (FoodEditorEvent.ServingUnit
                                { index = index, unit = unit }
                            )
                , isOpen = Action.isOpen menuId menu
                , onToggle = ToggleMenu menuId
                }

        gramsInput : Element (Action FoodEditorEvent)
        gramsInput =
            UiInput.decimalInputWithSuffix env.theme
                { label = I18n.t env.language TidFoodEditorGramsPerUnit
                , text = row.amount
                , suffix = "g"
                , onChange =
                    \grams ->
                        Send
                            (FoodEditorEvent.ServingGrams
                                { index = index, grams = grams }
                            )
                }

        removeButton : Element (Action FoodEditorEvent)
        removeButton =
            rowActionButton env
                { icon = Icon.Close
                , title = I18n.t env.language TidFoodEditorRemove
                , onPress = Send (FoodEditorEvent.RemoveServing index)
                }
    in
    if UiCommon.isSmall env.device then
        Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
            [ selector
            , Element.row [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
                [ gramsInput, removeButton ]
            ]

    else
        Element.row [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
            [ selector, gramsInput, removeButton ]


rowActionButton : Env -> { icon : Icon, title : String, onPress : msg } -> Element msg
rowActionButton env config =
    Element.el
        [ Element.width (Element.px 44)
        , Element.paddingEach { top = DesignTokens.space16, right = 0, bottom = 0, left = 0 }
        ]
        (Button.iconButton env.device
            env.theme
            { icon = config.icon
            , title = config.title
            , onPress = Just config.onPress
            , tone = Button.Destructive
            }
        )


addRowHint : Env -> Element msg
addRowHint env =
    Typography.mutedCaptionParagraph env.theme (I18n.t env.language TidFoodEditorAddRowHint)


nutrientHint : Env -> NutrientBasis -> Element msg
nutrientHint env basis =
    case basis of
        Per100Grams ->
            addRowHint env

        PerLoggedPortion ->
            Typography.mutedCaptionParagraph env.theme
                (I18n.t env.language TidFoodEditorPortionHint)


skeletonView : Env -> Element msg
skeletonView env =
    Element.column
        [ Element.width Element.fill
        , Element.spacing DesignTokens.space16
        ]
        [ fieldsSkeleton env
        , Skeleton.buttonWithAttributes env.theme [ UiCommon.testId "action-primary" ]
        ]


fieldsSkeleton : Env -> Element msg
fieldsSkeleton env =
    Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space16 ]
        [ basicInfoSkeleton env
        , nutrientsSkeleton env
        , servingsSkeleton env
        , defaultPortionSkeleton env
        ]


basicInfoSkeleton : Env -> Element msg
basicInfoSkeleton env =
    Surface.formSection env.theme
        (I18n.t env.language TidFoodEditorBasicInfo)
        [ Skeleton.field env.theme { labelWidth = Element.px 80 }
        , Skeleton.field env.theme { labelWidth = Element.px 80 }
        , categorySkeleton env
        ]


{-| The category block is a representative populated case, not a stable
fresh-food state: a fresh food has no suggestion list or chips, so the loaded
block is shorter; a food with tags renders the removable chip row. Everything
below the first basic-info field is explicitly variable in the page contract.
-}
categorySkeleton : Env -> Element msg
categorySkeleton env =
    Element.column [ Element.width Element.fill ]
        [ Element.row
            [ Element.width Element.fill
            , UiCommon.minWidthZero
            , Element.spacing DesignTokens.space4
            ]
            [ Skeleton.elLine env.theme { size = Typography.sizeCaption, width = Element.px 90 }
            , Skeleton.elLine env.theme
                { size = Skeleton.lineBox Typography.sizeCaption
                , width = Element.px 150
                }
            ]
        , Element.row [ Element.width Element.fill ]
            [ Element.el [ Element.width Element.fill ]
                (Skeleton.fieldWithoutLabel env.theme)
            , Element.el
                [ Element.paddingEach
                    { top = DesignTokens.space4
                    , right = 0
                    , bottom = 0
                    , left = DesignTokens.space4
                    }
                ]
                (Skeleton.icon env.theme)
            ]
        , Skeleton.elLine env.theme { size = Typography.sizeCaption, width = Element.px 120 }
        , Skeleton.chipRow env.theme { count = 2 }
        ]


nutrientsSkeleton : Env -> Element msg
nutrientsSkeleton env =
    Surface.section env.theme
        { header =
            Just
                (Element.column
                    [ Element.width Element.fill
                    , UiCommon.minWidthZero
                    , Element.spacing DesignTokens.space8
                    ]
                    [ Skeleton.elLine env.theme
                        { size = Typography.sizeCardTitle
                        , width = Element.fill
                        }
                    , Skeleton.elLine env.theme
                        { size = Skeleton.lineBox Typography.sizeCaption
                        , width = Element.fill
                        }
                    ]
                )
        , body =
            [ Element.column
                [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
                (List.repeat 5 (editorRowSkeleton env))
            ]
        , footer = Just (Skeleton.button env.theme)
        }


servingsSkeleton : Env -> Element msg
servingsSkeleton env =
    Surface.section env.theme
        { header =
            Just
                (Skeleton.elLine env.theme
                    { size = Typography.sizeCardTitle
                    , width = Element.px 120
                    }
                )
        , body =
            [ Element.column
                [ Element.width Element.fill, Element.spacing DesignTokens.space12 ]
                (List.repeat 2 (editorRowSkeleton env))
            ]
        , footer = Just (Skeleton.button env.theme)
        }


{-| Represents the populated default portion: the loaded quantity field is
omitted while no default unit is set, so a fresh food renders shorter. This is
an intentional populated-case over-approximation.
-}
defaultPortionSkeleton : Env -> Element msg
defaultPortionSkeleton env =
    Surface.formSection env.theme
        (I18n.t env.language TidFoodEditorDefaultPortion)
        [ defaultPortionFieldsSkeleton env
        , Skeleton.elLine env.theme
            { size = Skeleton.lineBox Typography.sizeCaption
            , width = Element.fill
            }
        ]


{-| Nutrient and serving rows share the same responsive shell: a column of
select plus amount/action on Phone, one row on wider screens.
-}
editorRowSkeleton : Env -> Element msg
editorRowSkeleton env =
    let
        selectField : Element msg
        selectField =
            Skeleton.selectField env.theme { labelWidth = Element.px 80 }

        amountField : Element msg
        amountField =
            Skeleton.suffixField env.theme { labelWidth = Element.px 80 }

        action : Element msg
        action =
            rowActionSkeleton env.theme
    in
    if UiCommon.isSmall env.device then
        Element.column
            [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
            [ selectField
            , Element.row
                [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
                [ amountField, action ]
            ]

    else
        Element.row
            [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
            [ selectField, amountField, action ]


rowActionSkeleton : Theme -> Element msg
rowActionSkeleton theme =
    Element.el
        [ Element.width (Element.px 44)
        , Element.paddingEach
            { top = DesignTokens.space16
            , right = 0
            , bottom = 0
            , left = 0
            }
        ]
        (Skeleton.icon theme)


defaultPortionFieldsSkeleton : Env -> Element msg
defaultPortionFieldsSkeleton env =
    let
        attributes : List (Element.Attribute msg)
        attributes =
            [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]

        unitField : Element msg
        unitField =
            Skeleton.selectField env.theme { labelWidth = Element.px 80 }

        quantityField : Element msg
        quantityField =
            Skeleton.field env.theme { labelWidth = Element.px 80 }
    in
    if UiCommon.isSmall env.device then
        Element.column attributes [ unitField, quantityField ]

    else
        Element.row attributes [ unitField, quantityField ]
