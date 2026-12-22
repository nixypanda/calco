module Ui.Theme exposing
    ( Mode(..)
    , Preference(..)
    , State
    , Theme
    , forMode
    , forState
    , fromFlags
    , light
    , plateStroke
    , preferenceFromString
    , preferenceToString
    , savedPreference
    , selectPreference
    , setSystemPrefersDark
    , transparent
    , withAlpha
    )

import Element exposing (Color, rgb255, rgba, rgba255)


type Mode
    = Light
    | Dark


{-| The saved choice. `System` follows the operating-system color scheme;
`LightMode` and `DarkMode` override it. The names stay distinct from `Mode`'s
constructors because both types live in this module.
-}
type Preference
    = System
    | LightMode
    | DarkMode


{-| The saved choice plus the latest operating-system scheme. The effective
`Mode` is derived from both, so the resolved palette is never stored alongside
the inputs it came from.
-}
type State
    = State
        { preference : Preference
        , systemMode : Mode
        }


{-| A resolved palette. `mode` is the effective scheme, while `preference` is
carried for theme controls so they do not need a second source.
-}
type alias Theme =
    { mode : Mode
    , preference : Preference
    , paper : Color
    , card : Color
    , plate : Color
    , inset : Color
    , divider : Color
    , track : Color
    , text : Color
    , text2 : Color
    , muted : Color
    , scrim : Color
    , dangerFg : Color
    , dangerBg : Color
    , dangerSolid : Color
    , dangerSolidPressed : Color
    , onDanger : Color
    , warningFg : Color
    , warningBg : Color
    , successFg : Color
    , successBg : Color
    , accent : Color
    , accentInk : Color
    , accentSoft : Color
    , onAccent : Color
    , accentPressed : Color
    , accentDisabled : Color
    , protein : Color
    , carbs : Color
    , fat : Color
    , levelFar : Color
    , levelMid : Color
    , levelAlmost : Color
    , levelMet : Color
    , over1 : Color
    , over2 : Color
    , over3 : Color
    , overText : Color
    , mediaBackdrop : Color
    }


light : Theme
light =
    { mode = Light
    , preference = LightMode
    , paper = rgb255 244 242 237
    , card = rgb255 255 255 255
    , plate = rgb255 251 250 246
    , inset = rgb255 240 238 232
    , divider = rgb255 227 224 216
    , track = rgb255 230 227 220
    , text = rgb255 27 31 29
    , text2 = rgb255 74 80 76
    , muted = rgb255 98 104 98
    , scrim = rgba255 0 0 0 0.28
    , dangerFg = rgb255 190 40 50
    , dangerBg = rgb255 255 235 237
    , dangerSolid = rgb255 190 40 52
    , dangerSolidPressed = rgb255 165 34 44
    , onDanger = rgb255 255 255 255
    , warningFg = rgb255 122 79 0
    , warningBg = rgb255 255 246 224
    , successFg = rgb255 50 110 60
    , successBg = rgb255 227 242 229
    , accent = rgb255 19 122 114
    , accentInk = rgb255 16 106 99
    , accentSoft = rgb255 224 244 241
    , onAccent = rgb255 255 255 255
    , accentPressed = rgb255 14 94 88
    , accentDisabled = rgb255 156 201 196
    , protein = rgb255 255 107 142
    , carbs = rgb255 140 216 103
    , fat = rgb255 255 212 71
    , levelFar = rgb255 169 222 215
    , levelMid = rgb255 108 214 203
    , levelAlmost = rgb255 59 194 181
    , levelMet = rgb255 30 159 149
    , over1 = rgb255 242 166 94
    , over2 = rgb255 234 142 78
    , over3 = rgb255 221 120 69
    , overText = rgb255 143 74 18
    , mediaBackdrop = rgb255 0 0 0
    }


dark : Theme
dark =
    { mode = Dark
    , preference = DarkMode
    , paper = rgb255 18 22 20
    , card = rgb255 28 34 31
    , plate = rgb255 35 42 38
    , inset = rgb255 35 42 38
    , divider = rgb255 43 51 46
    , track = rgb255 47 56 51
    , text = rgb255 240 238 232
    , text2 = rgb255 196 201 196
    , muted = rgb255 166 173 166
    , scrim = rgba255 0 0 0 0.28
    , dangerFg = rgb255 255 138 152
    , dangerBg = rgb255 60 28 34
    , dangerSolid = rgb255 205 55 70
    , dangerSolidPressed = rgb255 224 82 95
    , onDanger = rgb255 255 255 255
    , warningFg = rgb255 245 200 120
    , warningBg = rgb255 60 48 22
    , successFg = rgb255 175 245 195
    , successBg = rgb255 30 58 38
    , accent = rgb255 79 209 197
    , accentInk = rgb255 111 221 210
    , accentSoft = rgb255 23 58 55
    , onAccent = rgb255 18 22 20
    , accentPressed = rgb255 122 226 216
    , accentDisabled = rgb255 46 107 102
    , protein = rgb255 255 107 142
    , carbs = rgb255 140 216 103
    , fat = rgb255 255 212 71
    , levelFar = rgb255 57 115 109
    , levelMid = rgb255 59 140 132
    , levelAlmost = rgb255 70 185 174
    , levelMet = rgb255 95 217 205
    , over1 = rgb255 242 166 94
    , over2 = rgb255 234 142 78
    , over3 = rgb255 221 120 69
    , overText = rgb255 245 178 122
    , mediaBackdrop = rgb255 0 0 0
    }


{-| Build a palette with its matching preference. Application state resolves
through `forState`; this constructor is for previews and tests, and still cannot
produce a palette whose `mode` and `preference` disagree.
-}
forMode : Mode -> Theme
forMode mode =
    case mode of
        Light ->
            light

        Dark ->
            dark


{-| Resolve the typed theme state into the palette that views consume. The
palette keeps the saved preference for theme controls, while its `mode` is the
effective light/dark choice.
-}
forState : State -> Theme
forState state =
    let
        palette : Theme
        palette =
            forMode (effectiveMode state)
    in
    { palette | preference = savedPreference state }


{-| Parse the two raw JavaScript flags at the transport boundary.
-}
fromFlags : String -> Bool -> State
fromFlags rawPreference systemPrefersDark =
    State
        { preference = preferenceFromString rawPreference
        , systemMode = modeFromBool systemPrefersDark
        }


savedPreference : State -> Preference
savedPreference (State state) =
    state.preference


selectPreference : Preference -> State -> State
selectPreference next (State state) =
    State { state | preference = next }


{-| Record the latest OS scheme even while a manual choice overrides it, so
selecting `System` later follows the current setting without another port
round trip.
-}
setSystemPrefersDark : Bool -> State -> State
setSystemPrefersDark systemPrefersDark (State state) =
    State { state | systemMode = modeFromBool systemPrefersDark }


effectiveMode : State -> Mode
effectiveMode state =
    case savedPreference state of
        System ->
            systemMode state

        LightMode ->
            Light

        DarkMode ->
            Dark


systemMode : State -> Mode
systemMode (State state) =
    state.systemMode


modeFromBool : Bool -> Mode
modeFromBool systemPrefersDark =
    if systemPrefersDark then
        Dark

    else
        Light


preferenceToString : Preference -> String
preferenceToString preference =
    case preference of
        System ->
            "system"

        LightMode ->
            "light"

        DarkMode ->
            "dark"


{-| The 0.5px inner hairline of the Plate. The Plate follows the mode's stage
colour, so the hairline is a subtle black edge on both the light and dark
fills.
-}
plateStroke : Color
plateStroke =
    rgba255 0 0 0 0.08


{-| A fully transparent colour, for controls that intentionally carry no fill.
-}
transparent : Color
transparent =
    rgba255 0 0 0 0


{-| Keep a colour's channels and replace its alpha. Used for tonal scrims that
must stay tied to a theme token instead of a literal colour.
-}
withAlpha : Float -> Color -> Color
withAlpha alpha color =
    let
        channels : { red : Float, green : Float, blue : Float, alpha : Float }
        channels =
            Element.toRgb color
    in
    rgba channels.red channels.green channels.blue alpha


{-| Old saved values were only "light" or "dark"; keep honoring them and treat
anything missing or unknown as the system preference.
-}
preferenceFromString : String -> Preference
preferenceFromString value =
    case value of
        "light" ->
            LightMode

        "dark" ->
            DarkMode

        _ ->
            System
