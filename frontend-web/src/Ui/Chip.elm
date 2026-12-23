module Ui.Chip exposing
    ( badge
    , chip
    , chips
    , coloredPill
    , countBadge
    , removableChip
    , statusBadge
    )

import Element exposing (Element)
import Element.Background as Background
import Element.Border as Border
import Element.Font as Font
import Element.Input as Input
import Element.Region as Region
import Html exposing (Html)
import Html.Attributes
import I18n
import Translations.Ids exposing (TranslationId(..))
import Translations.Util exposing (Language)
import Ui.Common exposing (uiClass)
import Ui.DesignTokens exposing (minimumTargetSize, radiusPill, space4, space8)
import Ui.Icon as Icon
import Ui.Theme exposing (Theme)
import Ui.Typography as Typography exposing (caption)


chipBackground : Theme -> Bool -> Element.Color
chipBackground theme selected =
    if selected then
        theme.accentSoft

    else
        theme.inset


chipForeground : Theme -> Bool -> Element.Color
chipForeground theme selected =
    if selected then
        theme.accentInk

    else
        theme.text


chip : Theme -> { label : String, selected : Bool } -> Element msg
chip theme config =
    Element.html (chipHtml theme config)


removableChip : Theme -> Language -> { label : String, onRemove : msg } -> Element msg
removableChip theme language config =
    let
        removeSize : Int
        removeSize =
            28
    in
    Element.row
        [ Background.color (chipBackground theme False)
        , Font.color (chipForeground theme False)
        , Border.rounded radiusPill
        , Element.paddingEach { top = 0, right = space4, bottom = 0, left = space8 }
        , Element.spacing space8
        , caption
        , Font.medium
        ]
        [ Element.text config.label
        , Input.button
            [ Element.width (Element.px minimumTargetSize)
            , Element.height (Element.px minimumTargetSize)
            , Font.color theme.dangerFg
            , Font.center
            , Border.rounded radiusPill
            , uiClass "ui-chip-remove-target ui-pressable"
            , Region.description (I18n.t language (TidUiRemoveNamed config.label))
            ]
            { onPress = Just config.onRemove
            , label =
                Element.el
                    [ Element.width (Element.px removeSize)
                    , Element.height (Element.px removeSize)
                    , Element.centerX
                    , Element.centerY
                    , Background.color theme.card
                    , Border.rounded radiusPill
                    , Border.width 1
                    , Border.color theme.dangerFg
                    , uiClass "ui-chip-remove-visual ui-motion"
                    ]
                    (Icon.view { icon = Icon.Close, size = 16, color = theme.dangerFg })
            }
        ]


chipHtml : Theme -> { label : String, selected : Bool } -> Html msg
chipHtml _ config =
    let
        chipClass : String
        chipClass =
            "ui-chip"
                ++ (if config.selected then
                        " ui-chip-selected"

                    else
                        ""
                   )
    in
    Html.span [ Html.Attributes.class chipClass ] [ Html.text config.label ]


chips : Theme -> List String -> Element msg
chips theme strings =
    if List.isEmpty strings then
        Element.none

    else
        Element.html
            (Html.div [ Html.Attributes.class "ui-chip-group" ]
                (List.map
                    (\c ->
                        chipHtml theme { label = c, selected = False }
                    )
                    strings
                )
            )


coloredPill : { label : String, bg : Element.Color, fg : Element.Color } -> Element msg
coloredPill config =
    pill Typography.sizeCaption config


pill : Int -> { label : String, bg : Element.Color, fg : Element.Color } -> Element msg
pill size config =
    Element.el
        [ Background.color config.bg
        , Font.color config.fg
        , Border.rounded radiusPill
        , Element.paddingEach
            { top = space4, right = space8, bottom = space4, left = space8 }
        , Font.size size
        , Font.medium
        ]
        (Element.text config.label)


badge : Theme -> String -> Element msg
badge theme label =
    pill Typography.sizeCaption { label = label, bg = theme.inset, fg = theme.text }


countBadge : Theme -> Int -> Element msg
countBadge theme count =
    pill Typography.sizeEyebrow
        { label = String.fromInt count, bg = theme.inset, fg = theme.text }


statusBadge : Theme -> String -> Element msg
statusBadge theme status =
    coloredPill
        { label = status
        , bg =
            if status == "active" then
                theme.successBg

            else
                theme.dangerBg
        , fg =
            if status == "active" then
                theme.successFg

            else
                theme.dangerFg
        }
