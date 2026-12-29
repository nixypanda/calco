module Component.ChatRowEditor exposing (view)

{-| Edits one row of the AI chat's card in place.
-}

import Action exposing (Action(..))
import Component.FoodLogForm as FoodLogForm
import Core.ChatEditorEvent as ChatEditorEvent exposing (ChatEditorEvent)
import Core.ChatEditorView exposing (ChatEditorView)
import Core.Choice exposing (Choice)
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
import Ui.Surface as Surface
import Ui.Typography as Typography


view : Env -> Maybe String -> ChatEditorView -> Element (Action ChatEditorEvent)
view env menu page =
    let
        ( title, body ) =
            if page.isFood then
                ( TidChatEditFood
                , identityFields env page
                    ++ detailFields env page
                    ++ servingFields env menu page
                    ++ nutrientFields env TidChatPer100g page
                    ++ addNutrientField env menu page
                )

            else
                ( TidChatEditEntry
                , (if page.canEditValues then
                    identityFields env page

                   else
                    [ Typography.subsectionTitle env.theme page.name ]
                  )
                    ++ portionFields env menu page
                    ++ nutrientFields env TidChatTotal page
                    ++ (if page.canEditValues then
                            addNutrientField env menu page

                        else
                            []
                       )
                )
    in
    Element.el [ Element.width Element.fill, UiCommon.testId "chat-row-editor" ]
        (Surface.section env.theme
            { header = Just (Typography.sectionTitle env.theme (I18n.t env.language title))
            , body = Feedback.maybeErrorBanner env.theme page.error :: body
            , footer = Just (actionsView env)
            }
        )


identityFields : Env -> ChatEditorView -> List (Element (Action ChatEditorEvent))
identityFields env page =
    [ UiInput.input env.theme
        { label = I18n.t env.language TidFoodEditorName
        , value = page.name
        , onChange = Send << ChatEditorEvent.Name
        }
    , UiInput.input env.theme
        { label = I18n.t env.language TidFoodEditorBrand
        , value = page.brand
        , onChange = Send << ChatEditorEvent.Brand
        }
    ]


portionFields :
    Env
    -> Maybe String
    -> ChatEditorView
    -> List (Element (Action ChatEditorEvent))
portionFields env menu page =
    [ UiInput.numericInput env.theme
        { label = labelWithUnit (I18n.t env.language TidNutrientTableAmount) page.amountUnit
        , value = page.amount
        , onChange = Send << ChatEditorEvent.Amount
        }
    , FoodLogForm.mealSlotDropdown env
        { menu = menu
        , slot = page.slot
        , slots = page.slots
        , onChange = ChatEditorEvent.Slot
        }
    , UiInput.input env.theme
        { label = I18n.t env.language TidFoodEditorDateLabel
        , value = page.date
        , onChange = Send << ChatEditorEvent.Date
        }
    ]


detailFields : Env -> ChatEditorView -> List (Element (Action ChatEditorEvent))
detailFields env page =
    [ UiInput.input env.theme
        { label = I18n.t env.language TidFoodEditorCategories
        , value = page.categories
        , onChange = Send << ChatEditorEvent.Categories
        }
    , UiInput.numericInput env.theme
        { label = I18n.t env.language TidChatBarcode
        , value = page.barcode
        , onChange = Send << ChatEditorEvent.Barcode
        }
    ]


servingFields :
    Env
    -> Maybe String
    -> ChatEditorView
    -> List (Element (Action ChatEditorEvent))
servingFields env menu page =
    Typography.subsectionTitle env.theme (I18n.t env.language TidFoodEditorServings)
        :: List.indexedMap (servingField env) page.servings
        ++ [ button env Button.Ghost TidFoodEditorAddServing ChatEditorEvent.AddServing
           , fieldGrid
                [ UiInput.numericInput env.theme
                    { label = I18n.t env.language TidFoodEditorDefaultPortion
                    , value = page.defaultQuantity
                    , onChange = Send << ChatEditorEvent.DefaultQuantity
                    }
                , UiInput.selectDropdown env.device
                    env.theme
                    env.language
                    { label = I18n.t env.language TidChatPortionUnit
                    , selected = page.defaultUnit
                    , options = List.map (\unit -> ( unit, unit )) page.portionUnits
                    , onChange = Choose << ChatEditorEvent.DefaultUnit
                    , isOpen = Action.isOpen "portion-unit" menu
                    , onToggle = ToggleMenu "portion-unit"
                    }
                ]
           ]


servingField : Env -> Int -> Choice -> Element (Action ChatEditorEvent)
servingField env index serving =
    Element.row [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
        [ Element.el [ Element.width Element.fill ]
            (UiInput.input env.theme
                { label = I18n.t env.language TidChatServingName
                , value = serving.code
                , onChange =
                    \unit ->
                        Send
                            (ChatEditorEvent.ServingUnit
                                { index = index, unit = unit }
                            )
                }
            )
        , Element.el [ Element.width Element.fill ]
            (UiInput.numericInput env.theme
                { label = I18n.t env.language TidChatServingGrams
                , value = serving.label
                , onChange =
                    \grams ->
                        Send
                            (ChatEditorEvent.ServingGrams
                                { index = index, grams = grams }
                            )
                }
            )
        , Element.el [ Element.alignBottom ]
            (Button.iconButton env.device
                env.theme
                { icon = Icon.Close
                , title = I18n.t env.language (TidChatRemoveServing serving.code)
                , onPress = Just (Send (ChatEditorEvent.RemoveServing index))
                , tone = Button.Ghost
                }
            )
        ]


addNutrientField :
    Env
    -> Maybe String
    -> ChatEditorView
    -> List (Element (Action ChatEditorEvent))
addNutrientField env menu page =
    if List.isEmpty page.nutrientChoices then
        []

    else
        [ UiInput.selectDropdown env.device
            env.theme
            env.language
            { label = I18n.t env.language TidFoodEditorAddNutrient
            , selected = ""
            , options =
                ( "", "—" )
                    :: List.map (\choice -> ( choice.code, choice.label )) page.nutrientChoices
            , onChange =
                \code ->
                    if String.isEmpty code then
                        ToggleMenu "nutrient"

                    else
                        Choose (ChatEditorEvent.AddNutrient code)
            , isOpen = Action.isOpen "nutrient" menu
            , onToggle = ToggleMenu "nutrient"
            }
        ]


nutrientFields : Env -> TranslationId -> ChatEditorView -> List (Element (Action ChatEditorEvent))
nutrientFields env title page =
    [ Typography.subsectionTitle env.theme (I18n.t env.language title)
    , if page.canEditValues then
        fieldGrid
            (List.map
                (\field ->
                    UiInput.numericInput env.theme
                        { label = labelWithUnit field.label field.unit
                        , value = field.text
                        , onChange =
                            \text ->
                                Send
                                    (ChatEditorEvent.Nutrient
                                        { code = field.code, text = text }
                                    )
                        }
                )
                page.nutrients
            )

      else
        Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
            (List.map
                (\field ->
                    Element.row [ Element.width Element.fill, Element.spacing DesignTokens.space12 ]
                        [ Element.paragraph [ Element.width Element.fill ]
                            [ Element.text (labelWithUnit field.label field.unit) ]
                        , Element.el (Element.alignRight :: Typography.numeral Typography.sizeBody)
                            (Element.text field.text)
                        ]
                )
                page.nutrients
            )
    ]


{-| Some nutrient names already end in their unit.
-}
labelWithUnit : String -> String -> String
labelWithUnit label unit =
    if String.isEmpty unit || String.endsWith ("(" ++ unit ++ ")") label then
        label

    else
        label ++ " (" ++ unit ++ ")"


fieldGrid : List (Element msg) -> Element msg
fieldGrid fields =
    Element.wrappedRow [ Element.width Element.fill, Element.spacing DesignTokens.space12 ]
        (List.map
            (Element.el [ Element.width (Element.fill |> Element.minimum fieldMinimumWidth) ])
            fields
        )


{-| Two amount fields fit side by side on the smallest phone.
-}
fieldMinimumWidth : Int
fieldMinimumWidth =
    136


actionsView : Env -> Element (Action ChatEditorEvent)
actionsView env =
    Element.wrappedRow [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
        [ button env Button.Primary TidChatDone ChatEditorEvent.Done
        , button env Button.Ghost TidCommonCancel ChatEditorEvent.Cancel
        , button env Button.DestructiveGhost TidChatRemoveFromCard ChatEditorEvent.Remove
        ]


button :
    Env
    -> Button.ButtonTone
    -> TranslationId
    -> ChatEditorEvent
    -> Element (Action ChatEditorEvent)
button env tone label onPress =
    Button.textButton env.device
        env.theme
        { tone = tone
        , width = Button.ContentWidth
        , label = I18n.t env.language label
        , onPress = Send onPress
        , submitState = Nothing
        , submittingLabel = Nothing
        , trailing = Nothing
        }
