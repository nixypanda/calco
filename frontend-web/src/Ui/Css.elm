module Ui.Css exposing (themeCssVariables)

import Ui.Common exposing (toCssColor)
import Ui.Theme exposing (Theme)


{-| The theme as CSS custom properties. Names mirror the `Theme` field names so
Elm and the stylesheet cannot drift apart.
-}
themeCssVariables : Theme -> String
themeCssVariables theme =
    String.join "; "
        [ "--ui-paper: " ++ toCssColor theme.paper
        , "--ui-card: " ++ toCssColor theme.card
        , "--ui-plate: " ++ toCssColor theme.plate
        , "--ui-inset: " ++ toCssColor theme.inset
        , "--ui-divider: " ++ toCssColor theme.divider
        , "--ui-track: " ++ toCssColor theme.track
        , "--ui-text: " ++ toCssColor theme.text
        , "--ui-text-2: " ++ toCssColor theme.text2
        , "--ui-muted: " ++ toCssColor theme.muted
        , "--ui-scrim: " ++ toCssColor theme.scrim
        , "--ui-danger-fg: " ++ toCssColor theme.dangerFg
        , "--ui-danger-bg: " ++ toCssColor theme.dangerBg
        , "--ui-danger-solid: " ++ toCssColor theme.dangerSolid
        , "--ui-danger-solid-pressed: " ++ toCssColor theme.dangerSolidPressed
        , "--ui-warning-fg: " ++ toCssColor theme.warningFg
        , "--ui-warning-bg: " ++ toCssColor theme.warningBg
        , "--ui-success-fg: " ++ toCssColor theme.successFg
        , "--ui-success-bg: " ++ toCssColor theme.successBg
        , "--ui-accent: " ++ toCssColor theme.accent
        , "--ui-accent-ink: " ++ toCssColor theme.accentInk
        , "--ui-accent-soft: " ++ toCssColor theme.accentSoft
        , "--ui-on-accent: " ++ toCssColor theme.onAccent
        , "--ui-accent-pressed: " ++ toCssColor theme.accentPressed
        , "--ui-accent-disabled: " ++ toCssColor theme.accentDisabled
        , "--ui-macro-protein: " ++ toCssColor theme.protein
        , "--ui-macro-carbs: " ++ toCssColor theme.carbs
        , "--ui-macro-fat: " ++ toCssColor theme.fat
        , "--ui-level-far: " ++ toCssColor theme.levelFar
        , "--ui-level-mid: " ++ toCssColor theme.levelMid
        , "--ui-level-almost: " ++ toCssColor theme.levelAlmost
        , "--ui-level-met: " ++ toCssColor theme.levelMet
        , "--ui-over-1: " ++ toCssColor theme.over1
        , "--ui-over-2: " ++ toCssColor theme.over2
        , "--ui-over-3: " ++ toCssColor theme.over3
        , "--ui-over-text: " ++ toCssColor theme.overText
        , "--ui-media-backdrop: " ++ toCssColor theme.mediaBackdrop
        ]
