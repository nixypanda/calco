module Ui.Button exposing
    ( ButtonConfig
    , ButtonTone(..)
    , ButtonWidth(..)
    , SubmitState(..)
    , bottomActionButtons
    , floatingButton
    , iconButton
    , iconButtonWithAttributes
    , spinner
    , submittingOrIdle
    , textButton
    , textButtonWithAttributes
    , wrappingRow
    )

import Element exposing (Device, Element)
import Element.Background as Background
import Element.Border as Border
import Element.Font as Font
import Element.Input as Input
import Html.Attributes
import Ui.Common exposing (hoverEffect, isSmall, testId, uiClass)
import Ui.DesignTokens exposing (radiusPill, space12, space16, space4, space8)
import Ui.Icon as Icon exposing (Icon)
import Ui.Theme exposing (Theme, transparent)
import Ui.Typography as Typography


{-| Side-by-side full-width buttons that stack once a label would not fit.
-}
wrappingRow : List (Element msg) -> Element msg
wrappingRow buttons =
    Element.wrappedRow [ Element.width Element.fill, Element.spacing space12 ]
        (List.map
            (Element.el
                [ Element.width Element.fill
                , Element.htmlAttribute (Html.Attributes.style "min-width" "max-content")
                ]
            )
            buttons
        )


type SubmitState
    = Idle
    | Submitting
    | Disabled
    | Submitted


type ButtonTone
    = Primary
    | Soft
    | Ghost
    | Destructive
    | DestructiveGhost


type ButtonWidth
    = ContentWidth
    | ResponsiveWidth
    | FullWidth


type alias ButtonConfig msg =
    { tone : ButtonTone
    , width : ButtonWidth
    , label : String
    , onPress : msg
    , submitState : Maybe SubmitState
    , submittingLabel : Maybe String
    , trailing : Maybe (Element msg)
    }


submittingOrIdle : Bool -> SubmitState
submittingOrIdle isSubmitting =
    if isSubmitting then
        Submitting

    else
        Idle


textButton : Device -> Theme -> ButtonConfig msg -> Element msg
textButton device theme config =
    textButtonWithAttributes device theme [] config


{-| Centres the 15px label line in the 44px button.
-}
labelVerticalPadding : Int
labelVerticalPadding =
    13


{-| Same as `textButton`, with caller-supplied attributes on the actual button.
Useful for an accessible name that needs context the visible label omits.
-}
textButtonWithAttributes :
    Device
    -> Theme
    -> List (Element.Attribute msg)
    -> ButtonConfig msg
    -> Element msg
textButtonWithAttributes device theme extraAttrs config =
    let
        isActive : Bool
        isActive =
            case config.submitState of
                Nothing ->
                    True

                Just state ->
                    state == Idle

        label : String
        label =
            case ( config.submitState, config.submittingLabel ) of
                ( Just Submitting, Just subLabel ) ->
                    subLabel

                _ ->
                    config.label

        toneColors :
            { bg : Element.Color
            , fg : Element.Color
            , border : Element.Color
            , hoverBg : Element.Color
            , hoverFg : Element.Color
            , hoverBorder : Element.Color
            }
        toneColors =
            case config.tone of
                Primary ->
                    { bg =
                        if isActive then
                            theme.accent

                        else
                            theme.accentDisabled
                    , fg = theme.onAccent
                    , border =
                        if isActive then
                            theme.accent

                        else
                            theme.accentDisabled
                    , hoverBg = theme.accentPressed
                    , hoverFg = theme.onAccent
                    , hoverBorder = theme.accentPressed
                    }

                Soft ->
                    { bg = theme.accentSoft
                    , fg = theme.accentInk
                    , border = transparent
                    , hoverBg = theme.accentSoft
                    , hoverFg = theme.accentInk
                    , hoverBorder = transparent
                    }

                Ghost ->
                    { bg = transparent
                    , fg =
                        if isActive then
                            theme.accentInk

                        else
                            theme.muted
                    , border = theme.divider
                    , hoverBg = theme.accentSoft
                    , hoverFg = theme.accentInk
                    , hoverBorder = theme.divider
                    }

                Destructive ->
                    { bg = theme.dangerSolid
                    , fg = theme.onDanger
                    , border = theme.dangerSolid
                    , hoverBg = theme.dangerSolidPressed
                    , hoverFg = theme.onDanger
                    , hoverBorder = theme.dangerSolidPressed
                    }

                DestructiveGhost ->
                    { bg = theme.card
                    , fg = theme.dangerFg
                    , border = theme.dangerFg

                    -- The light danger tint drops the hover label below 4.5:1;
                    -- the pressed solid keeps the foreground accessible.
                    , hoverBg = theme.dangerSolidPressed
                    , hoverFg = theme.onDanger
                    , hoverBorder = theme.dangerSolidPressed
                    }

        widthAttr : Element.Attribute msg
        widthAttr =
            case config.width of
                FullWidth ->
                    Element.width Element.fill

                ContentWidth ->
                    Element.width Element.shrink

                ResponsiveWidth ->
                    if isSmall device then
                        Element.width Element.fill

                    else
                        Element.width Element.shrink

        borderAttrs : List (Element.Attribute msg)
        borderAttrs =
            case config.tone of
                Primary ->
                    []

                Soft ->
                    []

                Ghost ->
                    [ Border.width 1 ]

                Destructive ->
                    []

                DestructiveGhost ->
                    [ Border.width 1 ]

        isGhost : Bool
        isGhost =
            config.tone == Ghost || config.tone == Soft

        isOutline : Bool
        isOutline =
            config.tone == Ghost || config.tone == DestructiveGhost

        buttonAttrs : List (Element.Attribute msg)
        buttonAttrs =
            [ Background.color toneColors.bg
            , Font.color toneColors.fg
            , Border.rounded radiusPill
            , widthAttr
            , Element.height (Element.px 44)
            , Element.paddingEach
                { top = labelVerticalPadding
                , right = space16
                , bottom = labelVerticalPadding
                , left = space16
                }
            , Element.alpha
                (if isActive then
                    1

                 else
                    0.55
                )
            , uiClass "ui-motion ui-pressable"
            ]
                ++ Typography.buttonLabel
                ++ (if isActive then
                        [ hoverEffect device
                            [ Background.color toneColors.hoverBg, Font.color toneColors.hoverFg ]
                        ]

                    else
                        []
                   )
                ++ (if isGhost && config.width == ContentWidth then
                        -- Content-width link-style buttons keep their label at the
                        -- start; full-width ones center like every other button.
                        []

                    else
                        [ Font.center ]
                   )
                ++ borderAttrs
                ++ (if isOutline && isActive then
                        [ Border.color toneColors.border
                        , hoverEffect device
                            [ Background.color toneColors.hoverBg
                            , Font.color toneColors.hoverFg
                            , Border.color toneColors.hoverBorder
                            ]
                        ]

                    else if isOutline then
                        [ Border.color toneColors.border ]

                    else
                        []
                   )
                ++ extraAttrs

        isSubmitting : Bool
        isSubmitting =
            config.submitState == Just Submitting

        labelContent : Element msg
        labelContent =
            case config.trailing of
                Nothing ->
                    Element.text label

                Just trailingEl ->
                    Element.row [ Element.width Element.fill, Element.spacing space4 ]
                        [ Element.text label, Element.el [ Element.alignRight ] trailingEl ]

        labelElement : Element msg
        labelElement =
            if isSubmitting then
                Element.row [ Element.spacing space8 ]
                    [ spinner, labelContent ]

            else
                labelContent
    in
    if isActive then
        Input.button buttonAttrs { onPress = Just config.onPress, label = labelElement }

    else
        Element.el buttonAttrs labelElement


{-| The busy indicator from design-spec §6.3: a decorative ring next to the
verb. The animation lives in `main.css` (`.ui-spinner`) and stops under
reduced motion; the verb stays the accessible text.
-}
spinner : Element msg
spinner =
    Element.el
        [ Element.width (Element.px 14)
        , Element.height (Element.px 14)
        , uiClass "ui-spinner"
        , Element.htmlAttribute (Html.Attributes.attribute "aria-hidden" "true")
        ]
        Element.none


bottomActionButtons :
    Device
    -> Theme
    -> List { label : String, onPress : msg, tone : ButtonTone }
    -> Element msg
bottomActionButtons device theme buttons =
    let
        buttonView : { label : String, onPress : msg, tone : ButtonTone } -> Element msg
        buttonView config =
            Element.el [ Element.width Element.fill ]
                (textButtonWithAttributes device
                    theme
                    [ testId "bottom-action" ]
                    { tone = config.tone
                    , width = FullWidth
                    , label = config.label
                    , onPress = config.onPress
                    , submitState = Nothing
                    , submittingLabel = Nothing
                    , trailing = Nothing
                    }
                )

        buttonElements : List (Element msg)
        buttonElements =
            List.map buttonView buttons
    in
    case buttonElements of
        [] ->
            Element.none

        [ onlyButton ] ->
            Element.column [ Element.width Element.fill, Element.spacing space12 ] [ onlyButton ]

        [ firstButton, secondButton ] ->
            Element.row [ Element.width Element.fill, Element.spacing space12 ]
                [ firstButton, secondButton ]

        _ ->
            Element.column [ Element.width Element.fill, Element.spacing space12 ] buttonElements


{-| The one round button that stays in reach at the bottom right while its page
scrolls. It has no text, so `title` is its accessible name.
-}
floatingButton :
    Device
    -> Theme
    -> { icon : Icon, title : String, onPress : msg, testId : String }
    -> Element msg
floatingButton device theme config =
    Element.el
        [ Element.alignRight
        , uiClass
            (if isSmall device then
                "ui-floating ui-floating--above-nav"

             else
                "ui-floating"
            )
        ]
        (Input.button
            [ Element.width (Element.px floatingButtonSize)
            , Element.height (Element.px floatingButtonSize)
            , Background.color theme.accent
            , Border.rounded radiusPill
            , uiClass "ui-motion ui-pressable ui-floating-button"
            , hoverEffect device [ Background.color theme.accentPressed ]
            , Element.htmlAttribute (Html.Attributes.title config.title)
            , Element.htmlAttribute (Html.Attributes.attribute "aria-label" config.title)
            , testId config.testId
            ]
            { onPress = Just config.onPress
            , label =
                Element.el [ Element.centerX, Element.centerY ]
                    (Icon.view { icon = config.icon, size = 24, color = theme.onAccent })
            }
        )


floatingButtonSize : Int
floatingButtonSize =
    56


iconButton :
    Device
    -> Theme
    -> { icon : Icon, title : String, onPress : Maybe msg, tone : ButtonTone }
    -> Element msg
iconButton device theme config =
    iconButtonWithAttributes device theme [] config


{-| Same as `iconButton`, with caller-supplied attributes on the actual button.
Useful for trigger state such as `aria-expanded`, `aria-controls`, and focus ids.
-}
iconButtonWithAttributes :
    Device
    -> Theme
    -> List (Element.Attribute msg)
    -> { icon : Icon, title : String, onPress : Maybe msg, tone : ButtonTone }
    -> Element msg
iconButtonWithAttributes device theme extraAttrs config =
    let
        isActive : Bool
        isActive =
            config.onPress /= Nothing

        iconTone :
            { iconColor : Element.Color
            , bgColor : Element.Color
            , border : Element.Color
            , hoverBg : Element.Color
            , hoverBorder : Element.Color
            }
        iconTone =
            case config.tone of
                Destructive ->
                    { iconColor = theme.dangerFg
                    , bgColor = theme.card
                    , border = theme.dangerFg
                    , hoverBg = theme.dangerBg
                    , hoverBorder = theme.dangerFg
                    }

                DestructiveGhost ->
                    { iconColor = theme.dangerFg
                    , bgColor = theme.card
                    , border = theme.dangerFg
                    , hoverBg = theme.dangerBg
                    , hoverBorder = theme.dangerFg
                    }

                _ ->
                    { iconColor =
                        if isActive then
                            theme.text

                        else
                            theme.muted
                    , bgColor =
                        if isActive then
                            theme.card

                        else
                            theme.inset
                    , border = theme.divider
                    , hoverBg = theme.accentSoft
                    , hoverBorder = theme.accent
                    }

        iconSize : Int
        iconSize =
            case config.icon of
                Icon.Close ->
                    18

                _ ->
                    -- design-spec §6.3: a 44px icon button carries a 20px glyph.
                    20

        label : Element msg
        label =
            Element.el [ Element.centerX, Element.centerY ]
                (Icon.view { icon = config.icon, size = iconSize, color = iconTone.iconColor })

        visualAttrs : List (Element.Attribute msg)
        visualAttrs =
            [ Element.width (Element.px 44)
            , Element.height (Element.px 44)
            , Background.color iconTone.bgColor
            , Font.color iconTone.iconColor
            , Font.center
            , Border.rounded radiusPill
            , Border.width 1
            , Border.color iconTone.border
            ]

        interactiveAttrs : List (Element.Attribute msg)
        interactiveAttrs =
            [ uiClass "ui-motion ui-pressable"
            , hoverEffect device
                [ Background.color iconTone.hoverBg, Border.color iconTone.hoverBorder ]
            , Element.htmlAttribute (Html.Attributes.title config.title)
            ]
                ++ (if String.isEmpty config.title then
                        []

                    else
                        [ Element.htmlAttribute
                            (Html.Attributes.attribute "aria-label" config.title)
                        ]
                   )
                ++ extraAttrs
    in
    if isActive then
        Input.button (visualAttrs ++ interactiveAttrs)
            { onPress = config.onPress
            , label = label
            }

    else
        Element.el (visualAttrs ++ extraAttrs) label
