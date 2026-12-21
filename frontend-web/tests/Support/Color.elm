module Support.Color exposing (class)

{-| elm-ui encodes colours as `prefix-r-g-b-a` style classes with 0-255
channels, so tests can assert a palette token without hard-coding its RGB.
-}

import Element


class : String -> Element.Color -> String
class prefix color =
    let
        rgb : { red : Float, green : Float, blue : Float, alpha : Float }
        rgb =
            Element.toRgb color

        channel : Float -> String
        channel value =
            String.fromInt (round (value * 255))
    in
    String.join "-"
        [ prefix, channel rgb.red, channel rgb.green, channel rgb.blue, channel rgb.alpha ]
