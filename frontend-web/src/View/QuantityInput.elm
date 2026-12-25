module View.QuantityInput exposing (dropdown, dropdownSkeleton, unitOptions)

import Data.Food exposing (UnitItem)
import Data.Nutrition as Nutrition exposing (Quantity, defaultCode)
import Element exposing (Element)
import I18n
import Translations.Ids exposing (TranslationId(..))
import Translations.Util exposing (Language)
import Ui.Button as Button
import Ui.Common as UiCommon
import Ui.DesignTokens as DesignTokens
import Ui.Env exposing (Env)
import Ui.Input as UiInput
import Ui.Skeleton as Skeleton
import Ui.Theme exposing (Theme)


{-| Amount and unit on one row. The amounts the user reaches for most sit beside
them, or below them on a phone.
-}
dropdown :
    Env
    ->
        { amountLabel : String
        , amount : String
        , onAmountChange : String -> msg
        , unitLabel : String
        , unit : String
        , units : List UnitItem
        , onUnitChange : String -> msg
        , unitOpen : Bool
        , onUnitToggle : msg
        , quickAmounts : List Quantity
        , onQuickAmount : Quantity -> msg
        }
    -> Element msg
dropdown env config =
    let
        amountAndUnit : List (Element msg)
        amountAndUnit =
            [ Element.el [ Element.width Element.fill, Element.alignTop ]
                (UiInput.numericInputBesideSelect env.theme
                    { label = config.amountLabel
                    , value = config.amount
                    , onChange = config.onAmountChange
                    }
                )
            , Element.el [ Element.width Element.fill, Element.alignTop ]
                (UiInput.selectDropdown env.device
                    env.theme
                    env.language
                    { label = config.unitLabel
                    , selected = config.unit
                    , options = unitOptions env.language config.unit config.units
                    , onChange = config.onUnitChange
                    , isOpen = config.unitOpen
                    , onToggle = config.onUnitToggle
                    }
                )
            ]

        quickAmounts : List (Element msg)
        quickAmounts =
            List.map
                (\quantity ->
                    Button.textButton env.device
                        env.theme
                        { tone = Button.Soft
                        , width = Button.ContentWidth
                        , label = Nutrition.displayQuantityText quantity
                        , onPress = config.onQuickAmount quantity
                        , submitState = Nothing
                        , submittingLabel = Nothing
                        , trailing = Nothing
                        }
                )
                config.quickAmounts
    in
    if List.isEmpty quickAmounts then
        inputRow amountAndUnit

    else if UiCommon.isSmall env.device then
        Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space12 ]
            [ inputRow amountAndUnit
            , Element.wrappedRow [ Element.spacing DesignTokens.space8 ] quickAmounts
            ]

    else
        inputRow
            (amountAndUnit
                ++ [ Element.row [ Element.spacing DesignTokens.space8, Element.alignBottom ]
                        quickAmounts
                   ]
            )


inputRow : List (Element msg) -> Element msg
inputRow =
    Element.row [ Element.width Element.fill, Element.spacing DesignTokens.space12 ]


{-| Quick amounts depend on the user's history, so only the inputs are promised.
-}
dropdownSkeleton : Theme -> Element msg
dropdownSkeleton theme =
    inputRow
        [ Element.el [ Element.width Element.fill, Element.alignTop ]
            (Skeleton.suffixField theme { labelWidth = Element.px 80 })
        , Element.el [ Element.width Element.fill, Element.alignTop ]
            (Skeleton.selectField theme { labelWidth = Element.px 80 })
        ]


unitOptions : Language -> String -> List UnitItem -> List ( String, String )
unitOptions language selected units =
    units |> ensureSelected selected |> options language


ensureSelected : String -> List UnitItem -> List UnitItem
ensureSelected selectedUnit units =
    if String.isEmpty selectedUnit || List.any (\unit -> unit.code == selectedUnit) units then
        units

    else
        { code = selectedUnit, name = selectedUnit, kind = "" } :: units


options : Language -> List UnitItem -> List ( String, String )
options language units =
    case units of
        [] ->
            [ ( defaultCode, defaultCode ) ]

        _ ->
            List.map (\unit -> ( unit.code, label language unit )) units


label : Language -> UnitItem -> String
label language unit =
    if unit.name == unit.code then
        unit.code

    else
        I18n.t language (TidUiUnitWithCode unit.name unit.code)
