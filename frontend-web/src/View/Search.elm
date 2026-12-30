module View.Search exposing
    ( resultRow
    , searchInput
    )

import Action exposing (Action(..))
import Core.Completion exposing (Completion)
import Core.ResultView exposing (ResultView)
import Data.Search as Search
import Element exposing (Device, Element)
import Html
import Html.Attributes
import Html.Events
import Json.Decode as Decode
import Lib.Text as Text
import Ui.CategoryTag as CategoryTag exposing (CategoryTag)
import Ui.Chip as Chip
import Ui.Common as UiCommon
import Ui.DesignTokens as DesignTokens
import Ui.Env exposing (Env)
import Ui.Input as UiInput
import Ui.Surface as Surface
import Ui.Theme exposing (Theme)
import Ui.Typography as Typography
import View.Nutrients


{-| A search field with its completions. `highlighted` is the one the arrow keys
are on.
-}
searchInput :
    Env
    ->
        { id : String
        , onChange : String -> event
        , text : String
        , label : UiInput.SearchLabel
        , completions : List Completion
        , highlighted : Maybe String
        , onComplete : String -> event
        }
    -> Element (Action event)
searchInput env config =
    let
        hasCompletions : Bool
        hasCompletions =
            not (List.isEmpty config.completions)

        options : List String
        options =
            List.map .text config.completions

        activeIndex : Maybe Int
        activeIndex =
            config.highlighted
                |> Maybe.andThen (\text -> Search.completionIndex text options)

        ariaAttributes : List (Element.Attribute (Action event))
        ariaAttributes =
            [ Element.htmlAttribute (Html.Attributes.attribute "role" "combobox")
            , Element.htmlAttribute
                (Html.Attributes.attribute "aria-expanded"
                    (if hasCompletions then
                        "true"

                     else
                        "false"
                    )
                )
            , Element.htmlAttribute (Html.Attributes.attribute "aria-controls" config.id)
            , Element.htmlAttribute (Html.Attributes.attribute "aria-autocomplete" "list")
            ]
                ++ (case activeIndex of
                        Just index ->
                            if hasCompletions then
                                [ Element.htmlAttribute
                                    (Html.Attributes.attribute
                                        "aria-activedescendant"
                                        (optionId config.id index)
                                    )
                                ]

                            else
                                []

                        Nothing ->
                            []
                   )
    in
    Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space4 ]
        [ UiInput.searchInput env.theme
            { onChange = Send << config.onChange
            , text = config.text
            , label = config.label
            , extraAttrs =
                ariaAttributes
                    ++ [ Element.htmlAttribute
                            (keydownHandler
                                { highlighted = config.highlighted
                                , options = options
                                , onComplete = config.onComplete
                                }
                            )
                       ]
            }
        , completionDropdown env
            { id = config.id
            , activeIndex = activeIndex
            , onSelect = Send << config.onComplete
            }
            config.completions
        ]


keydownHandler :
    { highlighted : Maybe String, options : List String, onComplete : String -> event }
    -> Html.Attribute (Action event)
keydownHandler { highlighted, options, onComplete } =
    let
        handled : Maybe (Action event) -> Decode.Decoder ( Action event, Bool )
        handled =
            Maybe.map (\action -> Decode.succeed ( action, True ))
                >> Maybe.withDefault (Decode.fail "not handled")
    in
    Html.Events.preventDefaultOn "keydown"
        (Decode.field "key" Decode.string
            |> Decode.andThen
                (\key ->
                    if List.isEmpty options then
                        handled Nothing

                    else
                        case key of
                            "Tab" ->
                                handled (Maybe.map (Send << onComplete) (List.head options))

                            "ArrowDown" ->
                                handled
                                    (Just (Highlight (Search.nextCompletion highlighted options)))

                            "ArrowUp" ->
                                handled
                                    (Just
                                        (Highlight (Search.previousCompletion highlighted options))
                                    )

                            "Enter" ->
                                handled (Maybe.map (Send << onComplete) highlighted)

                            "Escape" ->
                                handled (Just (Highlight Nothing))

                            _ ->
                                handled Nothing
                )
        )


completionDropdown :
    Env
    -> { id : String, activeIndex : Maybe Int, onSelect : String -> msg }
    -> List Completion
    -> Element msg
completionDropdown env config options =
    if List.isEmpty options then
        Element.none

    else
        Element.el
            [ Element.htmlAttribute (Html.Attributes.attribute "role" "listbox")
            , Element.htmlAttribute (Html.Attributes.attribute "id" config.id)
            ]
            (UiInput.completionDropdown env.theme
                { maxHeight = completionDropdownMaxHeight env.device
                , rows = List.indexedMap (completionRow env.theme config) options
                }
            )


optionId : String -> Int -> String
optionId listboxId index =
    listboxId ++ "-option-" ++ String.fromInt index


resultRow : Env -> { query : String, item : ResultView, onSelect : msg } -> Element msg
resultRow env config =
    let
        macroDot : Element msg
        macroDot =
            View.Nutrients.macroDot env config.item.dominant

        searchItem : Element msg
        searchItem =
            Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space4 ]
                [ if UiCommon.isSmall env.device then
                    Typography.wrappedListItemTitle env.theme config.item.name

                  else
                    Typography.truncatedListItemTitle env.theme config.item.name
                , Typography.mutedCaptionParagraph env.theme
                    (metaText config.query config.item)
                ]

        tagRows : List (List CategoryTag)
        tagRows =
            if UiCommon.isSmall env.device then
                []

            else
                CategoryTag.rows config.item.tags
    in
    Surface.listRow
        { onSelect = config.onSelect
        , leading = [ macroDot ]
        , title = searchItem
        , subtitle = []
        , trailing =
            if List.isEmpty tagRows then
                []

            else
                [ CategoryTag.view env.theme env.language tagRows ]
        }


{-| Both limits cut through a row, which shows that the list scrolls.
-}
completionDropdownMaxHeight : Device -> Int
completionDropdownMaxHeight device =
    if UiCommon.isSmall device then
        264

    else
        224


completionRow :
    Theme
    -> { id : String, activeIndex : Maybe Int, onSelect : String -> msg }
    -> Int
    -> Completion
    -> Element msg
completionRow theme config index completion =
    Element.el
        [ Element.htmlAttribute (Html.Attributes.attribute "role" "option")
        , Element.htmlAttribute (Html.Attributes.attribute "id" (optionId config.id index))
        , Element.htmlAttribute
            (Html.Attributes.attribute "aria-selected"
                (if Just index == config.activeIndex then
                    "true"

                 else
                    "false"
                )
            )
        ]
        (UiInput.completionRow theme
            { label = completion.text
            , trailing =
                Maybe.map (Chip.countBadge theme) completion.count
            , onPress = config.onSelect completion.text
            }
        )


metaText : String -> ResultView -> String
metaText query item =
    [ item.brand
    , item.ingredients
    , item.barcode |> Maybe.andThen (shownWhen (isNumeric (String.trim query)))
    , item.kcal
    ]
        |> Text.dotSeparated


shownWhen : Bool -> a -> Maybe a
shownWhen shown value =
    if shown then
        Just value

    else
        Nothing


isNumeric : String -> Bool
isNumeric value =
    not (String.isEmpty value) && String.all Char.isDigit value
