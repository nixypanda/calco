module View.QuantityInput exposing (dropdown, dropdownSkeleton, unitOptions)

import Core.Quantity exposing (Quantity)
import Core.QuickAmount exposing (QuickAmount)
import Core.UnitView exposing (UnitView)
import Element exposing (Element)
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
        , units : List UnitView
        , onUnitChange : String -> msg
        , unitOpen : Bool
        , onUnitToggle : msg
        , quickAmounts : List QuickAmount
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
                    , options = unitOptions config.units
                    , onChange = config.onUnitChange
                    , isOpen = config.unitOpen
                    , onToggle = config.onUnitToggle
                    }
                )
            ]

        quickAmounts : List (Element msg)
        quickAmounts =
            List.map
                (\quick ->
                    Button.textButton env.device
                        env.theme
                        { tone = Button.Soft
                        , width = Button.ContentWidth
                        , label = quick.label
                        , onPress = config.onQuickAmount quick.quantity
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


unitOptions : List UnitView -> List ( String, String )
unitOptions units =
    if List.isEmpty units then
        [ ( "g", "g" ) ]

    else
        List.map (\unit -> ( unit.code, unit.label )) units
