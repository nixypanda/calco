module Data.Search exposing (completionIndex, nextCompletion, previousCompletion)

{-| Moving through a search field's suggestions with the arrow keys.
-}


completionIndex : String -> List String -> Maybe Int
completionIndex target options =
    options
        |> List.indexedMap Tuple.pair
        |> List.filter (\( _, candidate ) -> candidate == target)
        |> List.head
        |> Maybe.map Tuple.first


nextCompletion : Maybe String -> List String -> Maybe String
nextCompletion current options =
    case current of
        Nothing ->
            List.head options

        Just selected ->
            case completionIndex selected options of
                Nothing ->
                    List.head options

                Just index ->
                    List.drop (index + 1) options |> List.head |> Maybe.withDefault selected |> Just


previousCompletion : Maybe String -> List String -> Maybe String
previousCompletion current options =
    case current of
        Nothing ->
            List.head options

        Just selected ->
            case completionIndex selected options of
                Nothing ->
                    List.head options

                Just index ->
                    List.drop (max 0 (index - 1)) options
                        |> List.head
                        |> Maybe.withDefault selected
                        |> Just
