module Lib.EnterKey exposing (enterInField, onEnterInField)

import Browser.Events
import Json.Decode as Decode exposing (Decoder)


{-| elm-ui cannot wrap inputs in a `<form>`, so credential pages listen for Enter
while mounted.
-}
onEnterInField : msg -> Sub msg
onEnterInField submit =
    Browser.Events.onKeyDown (enterInField submit)


{-| Text fields only, since a focused button already handles its own Enter. While
an input method is composing (Hindi, for example), Enter confirms the word.
Safari has already cleared `isComposing` by then and only reports key code 229.
-}
enterInField : msg -> Decoder msg
enterInField submit =
    Decode.map4
        (\key tagName isComposing keyCode ->
            key == "Enter" && tagName == "INPUT" && not isComposing && keyCode /= 229
        )
        (Decode.field "key" Decode.string)
        (Decode.at [ "target", "tagName" ] Decode.string)
        (Decode.field "isComposing" Decode.bool)
        (Decode.field "keyCode" Decode.int)
        |> Decode.andThen
            (\submits ->
                if submits then
                    Decode.succeed submit

                else
                    Decode.fail "not Enter in a text field"
            )
