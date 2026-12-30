module Ui.Stepper exposing (Direction(..), Size(..), compactWidth, heroHeight, stepper)

import Element exposing (Device, Element)
import Element.Background as Background
import Element.Border as Border
import Element.Font as Font
import Element.Input
import Html.Attributes
import Lib.Number as Number
import Ui.Button as Button
import Ui.Common exposing (minWidthZero, testId, uiClass)
import Ui.DesignTokens exposing (minimumTargetSize, radiusControl, space12, space8)
import Ui.Icon as Icon exposing (Icon)
import Ui.Input as Input
import Ui.Theme exposing (Theme)
import Ui.Typography as Typography


type Direction
    = Down
    | Up


type Size
    = Hero
    | Compact


{-| A number that can be typed or nudged. The value stays a real text field, so
the label is its accessible name and the buttons need labels of their own.
-}
stepper :
    Device
    -> Theme
    ->
        { size : Size
        , label : String
        , decreaseLabel : String
        , increaseLabel : String
        , value : String
        , onChange : String -> msg
        , onStep : Direction -> msg
        }
    -> Element msg
stepper device theme config =
    let
        button : Icon -> String -> Direction -> Element msg
        button icon title direction =
            Button.iconButton device
                theme
                { icon = icon
                , title = title
                , onPress = Just (config.onStep direction)
                , tone = Button.Soft
                }
    in
    Element.row
        [ Element.width
            (case config.size of
                Hero ->
                    Element.fill |> Element.maximum heroWidth

                Compact ->
                    Element.shrink
            )
        , Element.spacing space8
        , Element.centerX
        ]
        [ button Icon.Minus config.decreaseLabel Down
        , field theme config
        , button Icon.Plus config.increaseLabel Up
        ]


heroWidth : Int
heroWidth =
    320


{-| Fits four digits and a decimal without the row shifting as they are typed.
-}
compactFieldWidth : Int
compactFieldWidth =
    76


compactWidth : Int
compactWidth =
    compactFieldWidth + 2 * (minimumTargetSize + space8)


{-| The 52px numeral, its padding and its border.
-}
heroHeight : Int
heroHeight =
    Typography.sizeHeroNumeral + 2 * space8 + 2


field :
    Theme
    -> { config | size : Size, label : String, value : String, onChange : String -> msg }
    -> Element msg
field theme config =
    let
        sizeAttrs : List (Element.Attribute msg)
        sizeAttrs =
            case config.size of
                Hero ->
                    [ Element.width Element.fill
                    , minWidthZero
                    , Element.paddingXY 0 space8
                    , Font.bold
                    ]
                        ++ Typography.numeral Typography.sizeHeroNumeral

                Compact ->
                    [ Element.width (Element.px compactFieldWidth)
                    , Element.paddingXY space8 space12
                    , Font.semiBold
                    ]
                        ++ Typography.numeral Typography.sizeCardTitle
    in
    Element.Input.text
        ([ Background.color theme.card
         , Border.width 1
         , Border.color theme.divider
         , Border.rounded radiusControl
         , Font.center
         , Font.color theme.text
         , Element.htmlAttribute (Html.Attributes.attribute "inputmode" "decimal")
         , uiClass "ui-motion"
         , testId "field-control"
         , Input.onInput (config.onChange << Number.normalizeDecimalSeparator)
         ]
            ++ sizeAttrs
        )
        { onChange = config.onChange << Number.normalizeDecimalSeparator
        , text = config.value
        , placeholder = Nothing
        , label = Element.Input.labelHidden config.label
        }
