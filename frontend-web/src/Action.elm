module Action exposing (Action(..), isOpen, map)

{-| What a page asks for. Everything the app decides goes to the core as an
event; the rest only moves around or changes what is drawn.
-}

import Data.Route exposing (Route)
import Json.Decode as Decode


type Action event
    = Send event
    | Open Route
    | ToggleMenu String
      -- An option in an open menu: sends the event and closes the menu.
    | Choose event
      -- The suggestion the arrow keys are on.
    | Highlight (Maybe String)
    | Retry
      -- The files a picker holds, then the event about them.
    | KeepFiles Decode.Value event


map : (a -> b) -> Action a -> Action b
map toEvent action =
    case action of
        Send event ->
            Send (toEvent event)

        Open route ->
            Open route

        ToggleMenu id ->
            ToggleMenu id

        Choose event ->
            Choose (toEvent event)

        Highlight suggestion ->
            Highlight suggestion

        Retry ->
            Retry

        KeepFiles files event ->
            KeepFiles files (toEvent event)


isOpen : String -> Maybe String -> Bool
isOpen id menu =
    menu == Just id
