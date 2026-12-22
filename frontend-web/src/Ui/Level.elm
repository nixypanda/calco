module Ui.Level exposing
    ( CalorieStatus(..)
    , Level(..)
    , calorieStatus
    , calorieTolerance
    , fill
    , isStuffed
    , level
    , ringoFat
    )

{-| Shared progress levels and calorie-over math. This is a generic primitive:
it knows nothing about diary pages, nutrients or API data.
-}

import Element exposing (Color)
import Ui.Theme exposing (Theme)


{-| How close a value is to its target.
-}
type Level
    = Far
    | Mid
    | Almost
    | Met


{-| Classify `value / target` against the shared thresholds.

A missing target (zero, negative or non-finite) is `Far`, so an unset goal never
looks complete. `NaN` values are also `Far`; an infinite value against a real
target is `Met`.

-}
level : { value : Float, target : Float } -> Level
level config =
    if not (isFinite config.target) || config.target <= 0 || isNaN config.value then
        Far

    else
        let
            fraction : Float
            fraction =
                -- Logs that add up exactly to a threshold can sum a hair below
                -- it (1.1 + 72.6 + 46.3 < 120), which would read as not met.
                config.value / config.target + 1.0e-9
        in
        if fraction < 0.5 then
            Far

        else if fraction < 0.9 then
            Mid

        else if fraction < 1 then
            Almost

        else
            Met


{-| The CalCo calm ramp fill for a level.
-}
fill : Theme -> Level -> Color
fill theme levelValue =
    case levelValue of
        Far ->
            theme.levelFar

        Mid ->
            theme.levelMid

        Almost ->
            theme.levelAlmost

        Met ->
            theme.levelMet


{-| The calorie summary for one day.

`Under level remaining` means below the tolerance band, with `remaining` the
kcal still to eat (never negative). `OnTarget` is inside `target ± tolerance`.
`Over band overKcal` is above the band, with `band` 1, 2 or 3 and `overKcal`
counted from `target + tolerance`, not from the target.

-}
type CalorieStatus
    = Under Level Float
    | OnTarget
    | Over Int Float


{-| The unchanged web tolerance: 2.5% of the target, clamped to 30–75 kcal.
Non-finite targets fall back to the minimum band.
-}
calorieTolerance : Float -> Float
calorieTolerance target =
    if isNaN target || isInfinite target then
        30

    else
        clamp 30 75 (0.025 * target)


{-| Classify calories against a target.

A missing or non-finite target, and a non-finite calorie count, are the safe
`Under Far 0`: there is nothing meaningful to render, and the one state that
must never be guessed is "over". `NaN` can otherwise slip past both bounds
comparisons and land in the over branch.

-}
calorieStatus : Float -> Float -> CalorieStatus
calorieStatus calories target =
    if not (isFinite calories) || not (isFinite target) || target <= 0 then
        Under Far 0

    else
        let
            tolerance : Float
            tolerance =
                calorieTolerance target

            upperBound : Float
            upperBound =
                target + tolerance

            lowerBound : Float
            lowerBound =
                target - tolerance
        in
        if calories < lowerBound then
            Under (level { value = calories, target = target })
                (max (target - calories) 0)

        else if calories <= upperBound then
            OnTarget

        else
            let
                overKcal : Float
                overKcal =
                    calories - upperBound

                band : Int
                band =
                    if overKcal < 400 then
                        1

                    else if overKcal < 800 then
                        2

                    else
                        3
            in
            Over band overKcal


{-| Ringo's body fat fraction for a day's over-kcal amount, clamped to 0–1.
`NaN` is 0; positive infinity saturates at 1 and negative infinity at 0.
-}
ringoFat : Float -> Float
ringoFat overKcal =
    if isNaN overKcal then
        0

    else
        clamp 0 1 (overKcal / 1000)


{-| Ringo naps from 1,000 kcal past the band. `NaN` is False.
-}
isStuffed : Float -> Bool
isStuffed overKcal =
    overKcal >= 1000


isFinite : Float -> Bool
isFinite value =
    not (isNaN value || isInfinite value)
